import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/diagnostics/diagnostics_service.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_by_process.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_setting.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Сколько ждать после ПОСЛЕДНЕЙ правки «Отключить для приложений», прежде чем переподключить связь.
/// Человек отмечает несколько приложений подряд (каждое касание — правка): отсчёт начинается заново, связь рвётся один раз.
const Duration kPerAppReconnectDelay = Duration(seconds: 2);

/// Работает ли переподключение. Android: список читает служба `VPNService` (Kotlin) при открытии туннеля. Windows (T-035): список
/// входит в настройки ядра (`per-app-process`), а ядро читает настройки при запуске — как и на Android, правка при включённой связи
/// до переподключения ничего не меняет. На остальных системах списка, который читает связь, нет. Подменяется в тестах.
final perAppReconnectEnabledProvider = Provider<bool>((ref) => PlatformUtils.isAndroid || PlatformUtils.isWindows);

/// Подменяется в тестах.
final perAppReconnectDelayProvider = Provider<Duration>((ref) => kPerAppReconnectDelay);

/// Что сейчас выбрано в «Отключить для приложений» (режим и список этого режима). Уведомляет только при настоящей смене:
/// тот же набор, записанный заново (служба `PerAppProxyService` пишет список при каждом возвращении в приложение),
/// слушателей не будит.
final perAppSettingProvider = Provider<PerAppSetting>((ref) {
  return PerAppSetting.of(
    mode: ref.watch(Preferences.perAppProxyMode),
    include: ref.watch(Preferences.includeApps),
    exclude: ref.watch(Preferences.excludeApps),
    byProcess: ref.watch(perAppByProcessProvider),
  );
});

/// Переподключение связи после правки «Отключить для приложений» (Android, Windows). Включается в `app.dart` рядом с
/// `perAppProxyServiceProvider` (Android) и `windowsPerAppServiceProvider` (Windows).
///
/// Зачем: служба читает режим и список один раз, при включении связи (`VPNService.openTun`). Приложение, добавленное при
/// включённой связи, до переподключения оставалось в туннеле (случай Max, 15.12). Теперь, когда связь включена и то, что
/// увидит туннель, отличается от того, с чем он был открыт, — через [kPerAppReconnectDelay] после последней правки связь
/// переподключается ОДИН раз штатным способом ([ConnectionNotifier.reconnect]: стоп → пауза → запуск, окно в это время
/// пишет «Переподключаемся»). Связь выключена — ничего не делаем: при следующем включении служба прочитает свежие значения.
///
/// «С чем открыт туннель» запоминается в момент, когда связь пошла (`Connecting`/`Connected`); если приложение запущено
/// заново при уже работающей службе — по первому увиденному состоянию. Вернули список к прежнему — переподключения нет.
/// Службу запускать из фона Android 12+ может не дать, поэтому: человек ушёл из приложения до конца отсчёта — переподключаем
/// сразу, пока приложение ещё считается передним; правка пришла уже в фоне (ночное обновление автоподбора) — ждём возвращения.
class PerAppReconnect with AppLogger, WidgetsBindingObserver {
  PerAppReconnect(this._ref, {required this.delay}) {
    _lifecycle = WidgetsBinding.instance.lifecycleState;
    WidgetsBinding.instance.addObserver(this);
    _ref.onDispose(() {
      WidgetsBinding.instance.removeObserver(this);
      _timer?.cancel();
    });
    _ref.listen<PerAppSetting>(perAppSettingProvider, (_, _) => _evaluate());
    _ref.listen<AsyncValue<ConnectionStatus>>(connectionNotifierProvider, (_, _) => _evaluate(), fireImmediately: true);
  }

  final Ref _ref;
  final Duration delay;

  Timer? _timer;
  AppLifecycleState? _lifecycle;

  /// То, с чем открыт нынешний туннель. `null` — связь не идёт.
  PerAppSetting? _applied;

  bool get _inBackground => switch (_lifecycle) {
    AppLifecycleState.hidden || AppLifecycleState.paused || AppLifecycleState.detached => true,
    _ => false,
  };

  /// Есть ли отсчёт до переподключения (для тестов).
  @visibleForTesting
  bool get pending => _timer?.isActive ?? false;

  void _evaluate() {
    _timer?.cancel();
    _timer = null;
    final status = _ref.read(connectionNotifierProvider).valueOrNull;
    if (status is! Connected && status is! Connecting) {
      _applied = null;
      return;
    }
    final current = _ref.read(perAppSettingProvider);
    _applied ??= current;
    // Пока идёт запуск, служба прочитает то, что сохранено сейчас; сравнивать будем, когда связь дойдёт до «Подключено».
    if (status is! Connected || current == _applied) return;
    if (_inBackground) return; // вернёмся в приложение — didChangeAppLifecycleState запустит отсчёт
    _timer = Timer(delay, () {
      _timer = null;
      unawaited(_reconnect());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycle = state;
    switch (state) {
      case AppLifecycleState.resumed:
        _evaluate();
      case AppLifecycleState.hidden || AppLifecycleState.paused || AppLifecycleState.detached:
        if (pending) {
          _timer?.cancel();
          _timer = null;
          unawaited(_reconnect());
        }
      case AppLifecycleState.inactive:
    }
  }

  Future<void> _reconnect() async {
    try {
      if (_ref.read(connectionNotifierProvider).valueOrNull is! Connected) return;
      final current = _ref.read(perAppSettingProvider);
      if (current == _applied) return;
      final profile = await _ref.read(activeProfileProvider.future);
      // пока ждали профиль, человек мог отключить связь или вернуть список
      if (profile == null || _ref.read(connectionNotifierProvider).valueOrNull is! Connected) return;
      if (_ref.read(perAppSettingProvider) != current) return; // новая правка — _evaluate уже взвёл свой отсчёт
      _applied = current;
      loggy.info("per-app list changed while connected, reconnecting ($current)");
      DiagnosticsService.instance.event('vpn.per_app_reconnect', {'mode': current.mode.name, 'apps': current.apps.length});
      await _ref.read(connectionNotifierProvider.notifier).reconnect(profile);
    } catch (e, st) {
      loggy.warning("per-app reconnect failed", e, st);
    }
  }
}

final perAppReconnectProvider = Provider<PerAppReconnect?>((ref) {
  if (!ref.watch(perAppReconnectEnabledProvider)) return null;
  return PerAppReconnect(ref, delay: ref.watch(perAppReconnectDelayProvider));
});
