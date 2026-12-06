// T-027, шаг 3 (А2.7) — живая сторона записи пакета передачи: слушает профили и жизненный цикл приложения и зовёт BridgeBundlePublisher.
// Только в мосте. Отдельный файл от публикатора: тот чистый и проверяется тестами без генерируемого кода.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';
import 'package:hiddify/features/migration/bridge/bridge_bundle_builder.dart';
import 'package:hiddify/features/migration/bridge/bridge_bundle_publisher.dart';
import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// Живая сторона: слушает профили и жизненный цикл приложения.
class BridgeBundleSync with WidgetsBindingObserver {
  BridgeBundleSync(this._container, {BridgeBundlePublisher? publisher})
    : _publisher = publisher ?? BridgeBundlePublisher(sink: const ChannelBundleSink());

  final ProviderContainer _container;
  final BridgeBundlePublisher _publisher;
  StreamSubscription<Object?>? _sub;
  Timer? _debounce;
  List<BridgeProfileInput> _profiles = const [];
  bool _started = false;

  /// Пока база профилей не ответила, пакет НЕ пишем: пустой список затёр бы хороший пакет, лежащий с прошлого запуска.
  bool _profilesLoaded = false;

  /// Только в мосте. Вызывается из bootstrap после инициализации профилей; не ждёт и не роняет запуск.
  Future<void> start() async {
    if (_started || !(await BuildInfo.read()).isBridge) return;
    _started = true;
    try {
      final repo = await _container.read(profileRepositoryProvider.future);
      _sub = repo.watchAll().listen((either) {
        either.fold((_) {}, (list) {
          _profilesLoaded = true;
          _profiles = [
            for (final p in list)
              switch (p) {
                RemoteProfileEntity(:final name, :final url, :final active) => BridgeProfileInput(name: name, url: url, active: active),
                LocalProfileEntity(:final name, :final active) => BridgeProfileInput(name: name, url: null, active: active),
              },
          ];
          _schedule();
        });
      });
    } catch (e) {
      if (kDebugMode) debugPrint('[Bridge] profile stream failed: ${e.runtimeType}');
    }
    WidgetsBinding.instance.addObserver(this);
    // первая запись — когда придёт первый снимок профилей (см. слушатель выше)
  }

  void _schedule({bool immediately = false}) {
    _debounce?.cancel();
    _debounce = Timer(immediately ? Duration.zero : const Duration(seconds: 1), () => unawaited(publishNow()));
  }

  /// Настройки могли смениться, пока человек был в приложении: при уходе из него пишем заново.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _schedule(immediately: true);
  }

  Future<bool> publishNow() async {
    if (!_profilesLoaded) return false;
    try {
      final prefs = _container.read(sharedPreferencesProvider).requireValue;
      await prefs.reload();
      final info = await BuildInfo.read();
      final version = (await PackageInfo.fromPlatform()).version;
      final androidId = await _androidId();
      final values = <String, Object?>{for (final s in MigrationPrefs.whitelist) s.key: prefs.get(s.key)};
      final ok = await _publisher.publish(
        BridgeBundleInputs(
          bridgePackage: info.applicationId,
          bridgeVersion: version,
          profiles: _profiles,
          prefs: values,
          installId: prefs.getString('pixellnet.install_id'),
          androidId: androidId,
          perAppMode: prefs.getString('per_app_proxy_mode'),
          perAppIncludeList: prefs.getString('per_app_proxy_include_list'),
          perAppExcludeList: prefs.getString('per_app_proxy_exclude_list'),
        ),
      );
      if (!ok && kDebugMode) debugPrint('[Bridge] bundle not published: ${_publisher.lastError}');
      return ok;
    } catch (e) {
      if (kDebugMode) debugPrint('[Bridge] publish failed: ${e.runtimeType}');
      return false;
    }
  }

  Future<String?> _androidId() async {
    try {
      return await const MethodChannel('com.hiddify.app/platform')
          .invokeMethod<String>('getAndroidId')
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      return null;
    }
  }

  Future<void> dispose() async {
    _debounce?.cancel();
    await _sub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
  }
}
