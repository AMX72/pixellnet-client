/// T-027, шаг 4 — провайдеры переноса ключа от моста: ворота запуска, профили, раздельное подключение.
///
/// Главное: `migrationGateProvider` — единственный вход в перенос. Приветствие, автоматический пробный период и
/// автоподключение ждут его (`await ref.watch(migrationGateProvider.future)`), поэтому гонки «пробный создался, пока ключ
/// ещё переносится» нет. Ворота никогда не бросают исключение: любой сбой — `MigrationFailed`.
library;

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/http_client/redirect_rules.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/features/diagnostics/diagnostics_service.dart';
import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';
import 'package:hiddify/features/migration/migration_channel_peer.dart';
import 'package:hiddify/features/migration/migration_date.dart';
import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hiddify/features/migration/migration_importer.dart';
import 'package:hiddify/features/migration/migration_link.dart';
import 'package:hiddify/features/migration/migration_policy.dart';
import 'package:hiddify/features/migration/redirect_guard.dart';
import 'package:hiddify/features/per_app_proxy/data/selected_data_provider.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_proxy_backup.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_proxy_mode.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:meta/meta.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Хранилище флагов переноса. Подменяется в тестах.
final migrationFlagsProvider = FutureProvider<MigrationFlags>((ref) => MigrationFlags.open());

/// Это новое приложение (`com.pxllnet.app`), а не мост, не Windows? Решает имя пакета, которое называет система.
final migrationIsNewAppProvider = FutureProvider<bool>((ref) async {
  if (!ref.watch(migrationEnabledProvider)) return false;
  try {
    return (await BuildInfo.read()).isApp; // режим сборки задаёт Gradle; другим источникам не верим
  } catch (_) {
    return false;
  }
});

/// Данные дат `intl` для строки «Доступ до …».
final migrationDateReadyProvider = FutureProvider<bool>((ref) => initMigrationDateFormats());

/// Подпись значка старого приложения так, как её показывает телефон (`getApplicationLabel`); `null` — не прочиталась.
final migrationOldLabelProvider = FutureProvider.autoDispose<String?>((ref) async {
  try {
    return await ref.read(migrationPeerProvider).oldAppLabel();
  } catch (_) {
    return null;
  }
});

/// Канал к мосту. Подменяется в тестах.
final migrationPeerProvider = Provider<ChannelMigrationPeer>((ref) => ChannelMigrationPeer());

/// Профили приложения для переноса: список, добавление по ссылке, выбор активного.
class RepoMigrationProfiles implements MigrationProfiles {
  /// [probe] — только для тестов: подставной пробный запрос вместо настоящего.
  RepoMigrationProfiles(this._ref, {RedirectProbe? probe}) : _probeOverride = probe;

  final Ref _ref;
  final RedirectProbe? _probeOverride;

  /// R-6: сам загрузчик подписок отказался идти за перенаправлением на чужой адрес (общий клиент проверяет каждый переход,
  /// `RedirectBlockedException`). Это тот же исход, что и отказ пробного запроса: ссылку не качаем, из очереди убираем,
  /// считаем — иначе между пробой и загрузкой (сервер мог ответить иначе) она сидела бы в очереди и пробовалась снова.
  @visibleForTesting
  static bool isRedirectBlocked(Object? failure) =>
      failure is ProfileUnexpectedFailure && failure.error is RedirectBlockedException;

  @override
  Future<List<ExistingProfile>> list() async {
    final repo = await _ref.read(profileRepositoryProvider.future);
    final result = await repo.watchAll().first;
    return result.fold(
      (_) => const <ExistingProfile>[],
      (all) => [
        for (final p in all)
          if (p is RemoteProfileEntity) ExistingProfile(url: p.url, active: p.active),
      ],
    );
  }

  @override
  Future<AddRemoteResult> addRemote(String url, {required Duration timeout}) async {
    try {
      // R-6: перенаправление на чужой адрес обошло бы список адресов — такую ссылку не качаем.
      final stays = await RedirectGuard(_probeOverride ?? _probe).staysOnOurHosts(url);
      if (stays == false) return AddRemoteResult.blocked;
      final repo = await _ref.read(profileRepositoryProvider.future);
      final token = CancelToken();
      final timer = Timer(timeout, () => token.cancel('timeout'));
      try {
        final result = await repo.upsertRemote(url, cancelToken: token).run();
        if (result.isRight() && !token.isCancelled) return AddRemoteResult.stored;
        return result.fold(isRedirectBlocked, (_) => false) ? AddRemoteResult.blocked : AddRemoteResult.failed;
      } finally {
        timer.cancel();
      }
    } catch (_) {
      return AddRemoteResult.failed; // подробности (в них может быть ссылка) в журнал не уходят
    }
  }

  /// Пробный запрос к ссылке без перехода по перенаправлениям; тело не читается (соединение закрывается по получении заголовков).
  Future<({int status, String? location})> _probe(Uri url) async {
    final ua = _ref.read(appInfoProvider).valueOrNull?.userAgent;
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 10),
        followRedirects: false,
        validateStatus: (_) => true,
        responseType: ResponseType.stream,
        headers: {if (ua != null) 'User-Agent': ua},
      ),
    );
    final token = CancelToken();
    try {
      final r = await dio.getUri<ResponseBody>(url, cancelToken: token);
      final location = r.headers.value('location');
      token.cancel('headers only');
      return (status: r.statusCode ?? 0, location: location);
    } finally {
      dio.close(force: true);
    }
  }

  @override
  Future<void> activate(String url) async {
    try {
      final repo = await _ref.read(profileRepositoryProvider.future);
      final all = (await repo.watchAll().first).getOrElse((_) => const <ProfileEntity>[]);
      for (final p in all) {
        if (p is RemoteProfileEntity && p.url == url) {
          if (!p.active) await repo.setAsActive(p.id).run();
          return;
        }
      }
    } catch (_) {}
  }
}

/// Раздельное подключение переносится как есть (решение 3 брифа, решение владельца 06.12 по R-10): списки пакетов
/// добавляются как «выбрано вручную», режим из пакета (`exclude` и `include`) включается сразу, без подтверждения — если у
/// человека в новом приложении режим ещё «выключен» (собственный выбор в новом приложении не затираем).
class AppPerAppWriter implements MigrationPerAppWriter {
  AppPerAppWriter(this._ref);

  final Ref _ref;

  @override
  Future<void> apply(MigrationPerApp perApp) async {
    final mode = switch (MigrationPolicy.perAppModeToEnable(perApp.mode)) {
      'exclude' => PerAppProxyMode.exclude,
      'include' => PerAppProxyMode.include,
      _ => PerAppProxyMode.off,
    };
    if (perApp.include.isNotEmpty || perApp.exclude.isNotEmpty) {
      await _ref
          .read(appProxyDataSourceProvider)
          .importPkgs(
            backup: PerAppProxyBackup(
              include: PerAppProxyBackupMode(selected: perApp.include),
              exclude: PerAppProxyBackupMode(selected: perApp.exclude),
            ),
          );
    }
    if (mode != PerAppProxyMode.off && _ref.read(Preferences.perAppProxyMode) == PerAppProxyMode.off) {
      await _ref.read(Preferences.perAppProxyMode.notifier).update(mode);
    }
  }
}

final migrationImporterProvider = FutureProvider<MigrationImporter>((ref) async {
  final prefs = await SharedPreferences.getInstance();
  final info = await PackageInfo.fromPlatform();
  final build = await BuildInfo.read();
  return MigrationImporter(
    peer: ref.read(migrationPeerProvider),
    prefs: prefs,
    flags: MigrationFlags(prefs),
    profiles: RepoMigrationProfiles(ref),
    perApp: AppPerAppWriter(ref),
    // Не новое приложение (мост, Windows, нет ответа) — пустой пакет: перенос не начинается.
    ownPackage: build.isApp ? build.applicationId : '',
    appVersion: info.version.split('+').first,
    onEvent: (name, [data]) => DiagnosticsService.instance.event(name, data),
    afterPrefsWritten: () async {
      // Уже прочитанные значения держит Riverpod: сбрасываем, чтобы взялись только что записанные.
      for (final p in [
        ConfigOptions.region,
        ConfigOptions.serviceMode,
        Preferences.updateMode,
        Preferences.updateCheckHour,
        Preferences.profileRefreshMode,
        Preferences.profileRefreshHour,
      ]) {
        ref.invalidate(p);
      }
    },
  );
});

/// Перенос включён: только Android. В тестах подменяется (тесты идут на ПК).
final migrationEnabledProvider = Provider<bool>((ref) => Platform.isAndroid);

/// Ворота запуска: перенос ключа от моста. Пока ворота не открылись, приветствие, автоматический пробный период и
/// автоподключение не стартуют. Вне Android и в приложениях, которые не «новое», открываются сразу.
final migrationGateProvider = FutureProvider<MigrationOutcome>((ref) async {
  if (!ref.watch(migrationEnabledProvider)) return const MigrationNotApplicable('not_android');
  try {
    final importer = await ref.watch(migrationImporterProvider.future);
    final outcome = await importer.run().timeout(
      const Duration(seconds: 120),
      onTimeout: () => const MigrationFailed('timeout', retryable: true),
    );
    if (outcome is MigrationImported && !outcome.ackSent) unawaited(importer.retryAck());
    if (importer.flags.pending.isNotEmpty) {
      unawaited(MigrationPendingRunner(importer: importer).run());
    }
    // Перенос дал профиль — один раз связываем новый hw_id со старой записью (`POST /api/trial/link`). Не `/api/trial`.
    unawaited(
      MigrationLinker(
        flags: importer.flags,
        link: (subUrl) => ref.read(trialServiceProvider).linkMigratedDevice(subUrl: subUrl),
        onEvent: (name, [data]) => DiagnosticsService.instance.event(name, data),
      ).run(),
    );
    return outcome;
  } catch (_) {
    return const MigrationFailed('internal', retryable: false);
  }
});
