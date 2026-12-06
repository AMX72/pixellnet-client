// T-027, шаг 3 (А2.7) — подключение чистой логики моста к телефону: канал Kotlin, скачивание обновлятором, провайдеры экранов.
// Тут решений нет: каждый метод — один вызов Kotlin или обновлятора. Проверяется на устройстве (шаг 7).
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hiddify/core/utils/preferences_utils.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';
import 'package:hiddify/features/migration/bridge/bridge_flow.dart';
import 'package:hiddify/features/migration/bridge/bridge_manifest.dart';
import 'package:hiddify/features/migration/bridge/bridge_schedule.dart';
import 'package:hiddify/features/migration/migration_contract.dart';
import 'package:hiddify/features/updater/updater_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:open_file/open_file.dart';

const _platformChannel = MethodChannel('com.hiddify.app/platform');
const _migrationChannel = MethodChannel(MigrationContract.channel);

Future<Map<String, Object?>> _call(MethodChannel ch, String method, [Object? args]) async {
  try {
    final raw = await ch.invokeMethod<Object?>(method, args);
    if (raw is Map) return {for (final e in raw.entries) '${e.key}': e.value};
  } catch (e) {
    if (kDebugMode) debugPrint('[Bridge] $method failed: $e');
  }
  return const {'ok': false};
}

/// Телефон для [BridgeFlow]: всё через каналы Kotlin и обновлятор.
class ChannelBridgePlatform implements BridgeFlowPlatform {
  const ChannelBridgePlatform();

  @override
  Future<bool> canInstallPackages() => UpdaterService.instance.canRequestPackageInstalls();

  @override
  Future<void> openInstallSettings() => openInstallUnknownAppsSettings();

  @override
  Future<bool> alwaysOnBlocking() async => (await _call(_migrationChannel, 'always_on_info'))['blocking'] == true;

  @override
  Future<void> openVpnSettings() async {
    await _call(_migrationChannel, 'open_vpn_settings');
  }

  @override
  Future<String> downloadDir() async => (await UpdaterService.instance.updatesDir()).path;

  @override
  Future<int?> freeBytes(String dir) async {
    final r = await _call(_migrationChannel, 'free_space', {'path': dir});
    final v = r['free_bytes'];
    return r['ok'] == true && v is int ? v : null;
  }

  @override
  Future<ApkCheck> verifyApk(String path) async {
    final r = await _call(_platformChannel, 'verify_apk', {'path': path, 'target': 'peer'});
    final v = r['version_name'];
    return ApkCheck(ok: r['ok'] == true, verdict: '${r['verdict'] ?? ''}', versionName: v is String ? v : null);
  }

  @override
  Future<bool> fileExists(String path) => File(path).exists();

  @override
  Future<void> deleteFile(String path) async {
    final f = File(path);
    if (await f.exists()) await f.delete();
  }

  @override
  Future<bool> launchInstaller(String path) async {
    try {
      final result = await OpenFile.open(path, type: 'application/vnd.android.package-archive');
      return result.type == ResultType.done;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<BridgePeer> peer() async {
    final r = await _call(_migrationChannel, 'peer_info');
    return BridgePeer(installed: r['installed'] == true, trusted: r['trusted'] == true);
  }

  @override
  Future<bool> openPeer() async => (await _call(_migrationChannel, 'open_peer'))['ok'] == true;
}

/// Скачивание — тем же обновлятором (зеркала, докачка, сторож скорости, SHA-256).
class UpdaterBridgeDownloader implements BridgeDownloader {
  const UpdaterBridgeDownloader();

  @override
  Future<String> download(
    BridgeOffer offer, {
    required String dir,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final sources = offer.sources(UpdaterService.downloadBases);
    final info = UpdateInfo(
      version: offer.version,
      downloadUrl: sources.first,
      changelog: '',
      mirrors: sources.skip(1).toList(),
      sha256: offer.sha256,
    );
    try {
      final file = await UpdaterService.instance.downloadApkOnly(
        info,
        fileName: 'pxllnet-${offer.version}.apk',
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
      return file.path;
    } on UpdateCancelled {
      throw const BridgeDownloadCancelled();
    }
  }
}

// ── Провайдеры ─────────────────────────────────────────────────────────────────────────────────────────────

/// Что мост сам помнит о переходе (Kotlin: `migration_state`).
@immutable
class BridgeNativeState {
  const BridgeNativeState({this.loaded = false, this.migrated = false, this.tombstone = false, this.peerInstalled = false});

  /// Пока не прочитано, мост ведёт себя как обычное приложение.
  final bool loaded;
  final bool migrated;
  final bool tombstone;
  final bool peerInstalled;
}

class BridgeStateNotifier extends StateNotifier<BridgeNativeState> {
  BridgeStateNotifier() : super(const BridgeNativeState());

  /// Читает состояние; ошибка — «не надгробие» (мост работает, как раньше). Вызывается из bootstrap до первого экрана.
  Future<void> load() async {
    final info = await BuildInfo.read();
    if (!info.isBridge) {
      if (mounted) state = const BridgeNativeState(loaded: true);
      return;
    }
    final r = await _call(_migrationChannel, MigrationContract.chMigrationState);
    if (!mounted) return;
    state = BridgeNativeState(
      loaded: true,
      migrated: r['migrated'] == true,
      tombstone: r['ok'] == true && r['tombstone'] == true,
      peerInstalled: r['peer_installed'] == true,
    );
  }

  /// «Вернуться в это приложение» (малая ссылка на экране надгробия).
  Future<void> release() async {
    await _call(_migrationChannel, MigrationContract.chTombstoneRelease);
    await load();
  }
}

final bridgeStateProvider = StateNotifierProvider<BridgeStateNotifier, BridgeNativeState>((ref) => BridgeStateNotifier());

/// Только «надгробие»: роутер следит за этим значением.
final bridgeTombstoneProvider = Provider<bool>((ref) => ref.watch(bridgeStateProvider.select((s) => s.tombstone)));

/// `latest.json` → предложение (секция `android_app` для этого телефона) и выключатель/срок (`migration`).
final bridgeManifestProvider = FutureProvider<BridgeManifest>((ref) async {
  const empty = BridgeManifest(offer: null, notice: MigrationNotice.off);
  final info = await ref.watch(buildInfoProvider.future);
  if (!info.isBridge) return empty;
  final json = await UpdaterService.instance.fetchLatestJson();
  if (json == null) return empty;
  final abi = await UpdaterService.instance.androidAbiKey();
  return BridgeManifest.parse(json, abiKey: abi, peerPackage: info.peerAppId);
});

// Расписание: сколько раз экран открывался сам, когда, и до какого часа спрятан баннер (К-2).
final bridgeOfferAutoCount = PreferencesNotifier.create<int, int>('bridge_offer_auto_count', 0);
final bridgeOfferAutoAt = PreferencesNotifier.create<int, int>('bridge_offer_auto_at', 0);
final bridgeBannerSnoozeUntil = PreferencesNotifier.create<int, int>('bridge_banner_snooze_until', 0);

final bridgeScheduleStateProvider = Provider<BridgeScheduleState>((ref) {
  return BridgeScheduleState(
    autoCount: ref.watch(bridgeOfferAutoCount),
    lastAutoAtMs: ref.watch(bridgeOfferAutoAt),
    bannerSnoozeUntilMs: ref.watch(bridgeBannerSnoozeUntil),
  );
});

/// Что сделать с предложением прямо сейчас.
final bridgeOfferActionProvider = Provider<BridgeOfferAction>((ref) {
  final manifest = ref.watch(bridgeManifestProvider).valueOrNull;
  if (manifest == null) return BridgeOfferAction.none;
  return BridgeSchedule.decide(
    now: DateTime.now(),
    manifest: manifest,
    state: ref.watch(bridgeScheduleStateProvider),
    tombstone: ref.watch(bridgeTombstoneProvider),
  );
});

/// Один поток на предложение (версия и файл): скачивание не обрывается, если экран закрыли.
final bridgeFlowProvider = StateNotifierProvider.family<BridgeFlow, BridgeFlowState, BridgeOffer>((ref, offer) {
  return BridgeFlow(offer: offer, platform: const ChannelBridgePlatform(), downloader: const UpdaterBridgeDownloader());
});

/// Экран открывался в этом запуске (срок К-2: «при каждом запуске», не при каждой перерисовке).
bool bridgeScreenShownThisLaunch = false;

/// Записать «экран открылся сам» (считаем при открытии).
Future<void> bridgeMarkAutoShown(WidgetRef ref) async {
  final s = BridgeSchedule.afterAutoShow(ref.read(bridgeScheduleStateProvider), DateTime.now());
  await ref.read(bridgeOfferAutoCount.notifier).update(s.autoCount);
  await ref.read(bridgeOfferAutoAt.notifier).update(s.lastAutoAtMs);
}

/// Спрятать баннер на 3 дня (крестик).
Future<void> bridgeSnoozeBanner(WidgetRef ref) async {
  await ref
      .read(bridgeBannerSnoozeUntil.notifier)
      .update(DateTime.now().add(BridgeSchedule.bannerSnooze).millisecondsSinceEpoch);
}
