import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_displaymode/flutter_displaymode.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:hiddify/core/analytics/analytics_controller.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/logger/logger.dart';
import 'package:hiddify/core/logger/logger_controller.dart';
import 'package:hiddify/core/model/environment.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/preferences/preferences_migration.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/app/widget/app.dart';
import 'package:hiddify/features/auto_start/notifier/auto_start_notifier.dart';
import 'package:hiddify/features/auto_start/windows_autostart.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/connection/windows_dns_guard.dart';
import 'package:hiddify/features/chain/model/chain_enum.dart';
import 'package:hiddify/features/chain/notifier/chain_profile_notifier.dart';

import 'package:hiddify/features/log/data/log_data_providers.dart';
import 'package:hiddify/features/migration/migration_autoconnect.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/migration/bridge/bridge_bundle_sync.dart';
import 'package:hiddify/features/migration/bridge/bridge_services.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/features/system_tray/notifier/system_tray_notifier.dart';
import 'package:hiddify/features/window/notifier/window_notifier.dart';
import 'package:hiddify/hiddifycore/core_ports.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hiddify/riverpod_observer.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

Future<void> lazyBootstrap(WidgetsBinding widgetsBinding, Environment env, {List<String> args = const []}) async {
  if (!kIsWeb) {
    FlutterNativeSplash.preserve(widgetsBinding: widgetsBinding);
  }
  LoggerController.preInit();
  FlutterError.onError = Logger.logFlutterError;
  WidgetsBinding.instance.platformDispatcher.onError = Logger.logPlatformDispatcherError;

  final stopWatch = Stopwatch()..start();

  final container = ProviderContainer(overrides: [environmentProvider.overrideWithValue(env)]);

  // T-027 (шаг 4): порты ядра зависят от режима сборки (новое приложение — свои, мост и ПК — прежние). Самым первым делом: от набора
  // зависят значения по умолчанию в настройках (`ConfigOptions`) и порты gRPC; ни то ни другое не должно успеть прочитаться раньше.
  await _safeInit("core ports", () async {
    final ports = await CorePorts.resolve();
    Logger.bootstrap.info("core ports: $ports");
  });

  await _init("directories", () => container.read(appDirectoriesProvider.future));
  LoggerController.init(container.read(logPathResolverProvider).appFile().path);

  final appInfo = await _init("app info", () => container.read(appInfoProvider.future));
  await _init("preferences", () => container.read(sharedPreferencesProvider.future));

  final enableAnalytics = await container.read(analyticsControllerProvider.future);
  if (enableAnalytics) {
    await _init("analytics", () => container.read(analyticsControllerProvider.notifier).enableAnalytics());
  }

  await _init("preferences migration", () async {
    try {
      await PreferencesMigration(sharedPreferences: container.read(sharedPreferencesProvider).requireValue).migrate();
    } catch (e, stackTrace) {
      Logger.bootstrap.error("preferences migration failed", e, stackTrace);
      if (env == Environment.dev) rethrow;
      // T-027 (А2.7, «в»): не стираем ключ доступа и идентификатор установки (иначе второй пробный период, риск R-20)
      Logger.bootstrap.info("clearing preferences, keeping the identity and the trial key");
      await PreferencesMigration.clearKeepingIdentity(container.read(sharedPreferencesProvider).requireValue);
    }
  });

  // T-027, 7в: сборка для профиля ядра (вход CI `pprof`, пакет `.prof`) — отладка ядра включена всегда, как бы ни стояла настройка:
  // иначе ядро не откроет pprof на 127.0.0.1:6060. В обычной сборке (`Environment.pprof` — константа `false`) не делает ничего.
  await enforceDebugModeForPprof(container);
  final debug = container.read(debugModeNotifierProvider) || kDebugMode || Environment.pprof;

  if (PlatformUtils.isDesktop) {
    await _init("window controller", () => container.read(windowNotifierProvider.future));

    final silentStart = container.read(Preferences.silentStart);
    Logger.bootstrap.debug("silent start [${silentStart ? "Enabled" : "Disabled"}]");
    if (!silentStart) {
      await container.read(windowNotifierProvider.notifier).show(focus: false);
    } else {
      Logger.bootstrap.debug("silent start, remain hidden accessible via tray");
    }
  }
  await _init("logs repository", () => container.read(logRepositoryProvider.future));
  await _init("logger controller", () => LoggerController.postInit(debug));

  Logger.bootstrap.info(appInfo.format());
  if (Environment.pprof) {
    // Журнал такой сборки не пересылать: при отладке ядро пишет в него весь собранный конфиг каналов (start.go:202-208).
    Logger.bootstrap.warning("${Environment.pprofMarker}: measurement build, core debug mode on, pprof on 127.0.0.1:6060");
  }

  await _init("profile repository", () => container.read(profileRepositoryProvider.future));

  // T-027 (А2.7): мост — «надгробие» или обычное приложение (читаем ДО первого экрана и до автоподключения); пакет передачи ключа —
  // в файл при запуске и при каждом изменении профилей. В новом приложении и на ПК это пустые вызовы.
  if (PlatformUtils.isAndroid) {
    await _safeInit("bridge state", () => container.read(bridgeStateProvider.notifier).load(), timeout: 2000);
    unawaited(BridgeBundleSync(container).start());
  }

  await _init("translations", () => container.read(translationsProvider.future));

  await _safeInit("active profile", () => container.read(activeProfileProvider.future), timeout: 1000);
  await _init(
    "chain profile extra security",
    () => container.read(chainProfileNotifierProvider(ChainType.extraSecurity).future),
  );
  await _init(
    "chain profile backup route",
    () => container.read(chainProfileNotifierProvider(ChainType.unblocker).future),
  );
  await _safeInit("hiddify-core", () => container.read(hiddifyCoreServiceProvider).init());

  // Eagerly listen to activeProxyNotifierProvider to force synchronous evaluation in microtasks,
  // avoiding lazy build-phase flushes and sibling dependency collisions on the Home page.
  container.listen(activeProxyNotifierProvider, (previous, next) {});

  // T-027: перенос ключа от моста (только Android) начинается сразу после запуска ядра и профилей и идёт раньше
  // приветствия, автоматического пробного периода и автоподключения (все трое ждут `migrationGateProvider`).
  if (PlatformUtils.isAndroid) {
    container.listen(migrationGateProvider, (previous, next) {});
  }

  // v0.1.102 Windows: DNS только через VPN, пока VPN включён (NRPT) — иначе при IPv6 от роутера
  // каждый новый сайт ждёт ~11 с. Заодно снимает правило, оставшееся от прошлого запуска.
  if (PlatformUtils.isWindows) {
    container.listen(windowsDnsGuardProvider, (previous, next) {});
  }

  if (!kIsWeb) {
    // await _safeInit(
    //   "deep link service",
    //   () => container.read(deepLinkNotifierProvider.future),
    //   timeout: 1000,
    // );

    if (PlatformUtils.isDesktop) {
      await _safeInit("system tray", () => container.read(systemTrayNotifierProvider.future), timeout: 1000);
    }

    if (PlatformUtils.isAndroid) {
      await _safeInit("android display mode", () async {
        await FlutterDisplayMode.setHighRefreshRate();
      });
    }
  }

  // Mobile auto-connect: if user enabled "Автоподключение при запуске",
  // start the VPN once providers are ready and there is an active profile.
  if (PlatformUtils.isMobile) {
    final autoConnect = await AutoStartNotifier.isMobileAutoConnectEnabled();
    // T-027: «надгробие» связь не поднимает (служба и сама откажется, но не гоняем зря)
    if (autoConnect && !container.read(bridgeTombstoneProvider)) {
      Future.delayed(const Duration(milliseconds: 800), () async {
        try {
          // T-027 (п. 7 §3.4): автоподключение — только после завершения переноса ключа от моста (не дольше 30 с).
          await connectAfterMigration(
            gate: container.read(migrationGateProvider.future),
            connect: () async {
              final activeProfile = await container.read(activeProfileProvider.future);
              if (activeProfile != null) {
                Logger.bootstrap.info("mobile auto-connect: starting VPN for ${activeProfile.name}");
                await container.read(connectionNotifierProvider.notifier).mayConnect();
              }
            },
          );
        } catch (e, st) {
          Logger.bootstrap.warning("mobile auto-connect failed", e, st);
        }
      });
    }
  }

  // v0.1.100 Windows: запуск задачей Планировщика при входе (--autostart) →
  // подключаемся сами («Автоподключение при запуске»). Ручной запуск не трогаем.
  if (PlatformUtils.isWindows && args.contains(WindowsAutostart.launchArg)) {
    Logger.bootstrap.info("desktop autostart launch: auto-connect scheduled");
    unawaited(_autostartConnect(container));
  }

  Logger.bootstrap.info("bootstrap took [${stopWatch.elapsedMilliseconds}ms]");
  stopWatch.stop();

  runApp(
    ProviderScope(
      parent: container,
      observers: [RiverpodObserver()],
      child: SentryUserInteractionWidget(child: const App()),
    ),
  );

  if (!kIsWeb) {
    FlutterNativeSplash.remove();
  }

  // T-040: проверка автозапуска (несколько запусков reg и schtasks) — после показа окна и без ожидания: на слабом ПК она задерживала
  // первый экран. v0.1.100: необязательный сервис не должен ронять запуск (v0.1.99 падал на свежем профиле Windows без
  // StartupApproved\Run — CHANGELOG 2026-11-17 part 34). Порядок с журналом прежний: после logs repository, тот обнуляет app.log.
  if (PlatformUtils.isDesktop) {
    unawaited(_safeInit("auto start service", () => container.read(autoStartNotifierProvider.future)));
  }
  // SentryFlutter.s(DateTime.now().toUtc());
}

/// Подключение после автозапуска при входе в Windows. Сеть (Wi-Fi) в этот момент
/// может ещё подниматься — до 6 попыток с паузой 15 с, пока не Connected.
/// v0.1.102: если идёт подключение — ждём, чем оно кончится (до 30 с), а не выходим из цикла.
/// Раньше цикл сдавался на статусе Connecting: после убийства подключённого приложения
/// (установщик, сбой) ядро не может сразу создать TUN («Cannot create a file when that file
/// already exists»), ошибка приходила ровно к следующей попытке — и VPN оставался выключенным
/// (ноутбук пенсионеров 2026-11-18, бета на ПК 2026-11-24).
/// W-1 (15.12.2026): это не таймаут цикла и не «адаптер освобождается за 1–2 мин». От убитого приложения в Windows остаётся скрытое
/// устройство `SWD\WINTUN\{GUID}`; Wintun ждёт его 15 с внутри самого запуска ядра и отвечает «already exists»; следующий запуск
/// проходит за доли секунды (подробно — `TunCleanupService`). Теперь остаток снимается до первого запуска ядра, а при такой ошибке
/// ядро запускается ещё раз сразу (`HiddifyCoreService._interceptStaleTunFailure`); паузы цикла (1 с опроса) на это не влияют.
Future<void> _autostartConnect(ProviderContainer container) async {
  await Future<void>.delayed(const Duration(seconds: 2));
  for (var attempt = 1; attempt <= 6; attempt++) {
    try {
      final activeProfile = await container.read(activeProfileProvider.future);
      if (activeProfile == null) {
        Logger.bootstrap.info("autostart auto-connect: no active profile, skip");
        return;
      }
      for (var i = 0; i < 30; i++) {
        if (container.read(connectionNotifierProvider) case AsyncData(value: Connecting())) {
          await Future<void>.delayed(const Duration(seconds: 1));
        } else {
          break;
        }
      }
      final status = container.read(connectionNotifierProvider);
      if (status case AsyncData(value: Connected())) {
        Logger.bootstrap.info("autostart auto-connect: connected");
        return;
      }
      if (status case AsyncData(value: Connecting())) {
        Logger.bootstrap.info("autostart auto-connect: still connecting after 30 s, waiting");
        await Future<void>.delayed(const Duration(seconds: 15));
        continue;
      }
      Logger.bootstrap.info("autostart auto-connect: attempt $attempt");
      if (status is AsyncError) {
        await container.read(connectionNotifierProvider.notifier).toggleConnection();
      } else {
        await container.read(connectionNotifierProvider.notifier).mayConnect();
      }
    } catch (e, st) {
      Logger.bootstrap.warning("autostart auto-connect attempt $attempt failed", e, st);
    }
    await Future<void>.delayed(const Duration(seconds: 15));
    if (container.read(connectionNotifierProvider) case AsyncData(value: Connected())) {
      Logger.bootstrap.info("autostart auto-connect: connected");
      return;
    }
  }
  Logger.bootstrap.warning("autostart auto-connect: gave up after 6 attempts");
}

Future<T> _init<T>(String name, Future<T> Function() initializer, {int? timeout}) async {
  final stopWatch = Stopwatch()..start();
  Logger.bootstrap.info("initializing [$name]");
  Future<T> func() => timeout != null ? initializer().timeout(Duration(milliseconds: timeout)) : initializer();
  try {
    final result = await func();
    Logger.bootstrap.debug("[$name] initialized in ${stopWatch.elapsedMilliseconds}ms");
    return result;
  } catch (e, stackTrace) {
    Logger.bootstrap.error("[$name] error initializing", e, stackTrace);
    rethrow;
  } finally {
    stopWatch.stop();
  }
}

Future<T?> _safeInit<T>(String name, Future<T> Function() initializer, {int? timeout}) async {
  try {
    return await _init(name, initializer, timeout: timeout);
  } catch (e) {
    return null;
  }
}
