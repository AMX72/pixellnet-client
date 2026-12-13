import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/model/environment.dart';
import 'package:hiddify/core/model/region.dart';
import 'package:hiddify/core/preferences/actions_at_closing.dart';

import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/utils/preferences_utils.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_proxy_mode.dart';
import 'package:hiddify/features/window/notifier/window_notifier.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart' show ProviderContainer;
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'general_preferences.g.dart';

bool _debugIntroPage = false;

abstract class Preferences {
  static final introCompleted = PreferencesNotifier.create(
    "intro_completed",
    false,
    overrideValue: _debugIntroPage && kDebugMode ? false : null,
  );

  // Null means that auto selection has not been performed yet.
  static final autoAppsSelectionRegion = PreferencesNotifier.create<Region?, String?>(
    "auto_apps_selection_region",
    null,
    mapFrom: (value) => value == null || value.isEmpty ? null : Region.values.byName(value),
    mapTo: (value) => value == null ? '' : value.name,
  );

  static final autoAppsSelectionUpdateInterval = PreferencesNotifier.create<double, double>(
    "auto_apps_selection_update_interval",
    1.0,
  );

  static final autoAppsSelectionLastUpdate = PreferencesNotifier.create<DateTime?, String?>(
    "auto_apps_selection_last_update",
    null,
    mapFrom: (value) => value == null ? null : DateTime.tryParse(value),
    mapTo: (value) => value?.toIso8601String(),
  );

  static final includeApps = PreferencesNotifier.create<List<String>, List<String>>(
    "per_app_proxy_include_list",
    <String>[],
  );

  static final excludeApps = PreferencesNotifier.create<List<String>, List<String>>(
    "per_app_proxy_exclude_list",
    <String>[],
  );

  static final windowMaximized = PreferencesNotifier.create<bool, bool>("window_maximized", false);

  static final windowPosition = PreferencesNotifier.create<Offset?, String?>(
    "window_position",
    null,
    mapFrom: (value) {
      if (value == null) return null;
      final list = value.split(',').map((e) => double.tryParse(e)).toList();
      return Offset(list[0]!, list[1]!);
    },
    mapTo: (value) {
      if (value == null) return null;
      return "${value.dx},${value.dy}";
    },
  );

  static final windowSize = PreferencesNotifier.create<Size, String>(
    "window_size",
    defaultWindowSize,
    mapFrom: (value) {
      final list = value.split(',').map((e) => double.tryParse(e)).toList();
      return Size(list[0]!, list[1]!);
    },
    mapTo: (value) => "${value.width},${value.height}",
  );

  static final silentStart = PreferencesNotifier.create<bool, bool>("silent_start", false);

  static final disableMemoryLimit = PreferencesNotifier.create<bool, bool>(
    "disable_memory_limit",
    // disable memory limit on desktop by default
    PlatformUtils.isDesktop,
  );

  static final perAppProxyMode = PreferencesNotifier.create<PerAppProxyMode, String>(
    "per_app_proxy_mode",
    PerAppProxyMode.off,
    mapFrom: PerAppProxyMode.values.byName,
    mapTo: (value) => value.name,
  );

  static final markNewProfileActive = PreferencesNotifier.create<bool, bool>("mark_new_profile_active", true);

  static final dynamicNotification = PreferencesNotifier.create<bool, bool>("dynamic_notification", true);

  static final autoCheckIp = PreferencesNotifier.create<bool, bool>("auto_check_ip", true);

  // Максимальный размер файла логов в мегабайтах.
  // Юзер выбирает: 5 / 20 / 50 / 100 / 500. Дефолт 20 МБ — достаточно для
  // 1-2 сутки диагностики без обрезки, не съедает диск на слабых устройствах.
  static final logMaxSizeMb = PreferencesNotifier.create<int, int>("log_max_size_mb", 20);

  // Adblock — DNS-фильтр рекламы/трекеров.
  // Дефолт ON (value-driver, юзер видит «работает» с первого дня).
  // v1: preference + toggle. v2 (позже): DNS-rule в singbox template с
  // whitelist топ-50 РФ (ozon/wb/sber/gosuslugi чтобы не ломать capchа).
  static final adBlockEnabled = PreferencesNotifier.create<bool, bool>("ad_block_enabled", true);

  // v0.1.26: как обновлять приложение.
  // 0 = "auto"   — тихо скачает и поставит в предпочитаемое время
  // 1 = "ask"    — покажет banner, юзер решает
  // 2 = "manual" — только когда сам нажмёт «Проверить обновления»
  // Дефолт "ask" (безопасно для домохозяек, не автоставит без спроса).
  static final updateMode = PreferencesNotifier.create<int, int>("update_mode", 1);

  // v0.1.38: как обновлять список прокси-каналов (подписку Marzban).
  // 0 = "auto"   — тихо скачает новый список при запуске (если прошло 20h)
  // 1 = "ask"    — спросит «Обновить прокси-каналы?» при запуске
  // 2 = "manual" — только когда сам нажмёт «Обновить прокси сейчас»
  // Дефолт "auto" — юзер всегда получает свежий список без усилий.
  static final profileRefreshMode = PreferencesNotifier.create<int, int>("profile_refresh_mode", 0);

  // v0.1.38: предпочитаемый час для тихого обновления прокси-каналов (0-23).
  // Обновление при запуске если now.hour >= profileRefreshHour и прошло 20h.
  // 24 = «в любое время». Дефолт 3 (ночью).
  static final profileRefreshHour = PreferencesNotifier.create<int, int>("profile_refresh_hour", 3);

  // v0.1.26: предпочитаемый час для тихой проверки автообновлений (0-23).
  // Проверка при запуске приложения если now.hour >= updateCheckHour
  // и прошло больше 20 часов с последней проверки.
  // Дефолт 3 (ночью пока юзер спит).
  static final updateCheckHour = PreferencesNotifier.create<int, int>("update_check_hour", 3);

  // v0.1.26: timestamp последней успешной установки для post-update banner
  // «Обновлено до X · Что нового →». Показывается 3 дня после install.
  static final lastInstalledAt = PreferencesNotifier.create<int, int>("update_last_installed_at", 0);

  // v0.1.26: последняя установленная версия (для post-update banner).
  static final lastInstalledVersion = PreferencesNotifier.create<String, String>("update_last_installed_version", "");

  static final startedByUser = PreferencesNotifier.create<bool, bool>("started_by_user", false);

  static final storeReviewedByUser = PreferencesNotifier.create<bool, bool>("store_reviewed_by_user", false);

  // v0.1.78: default hide-to-tray (вместо модального 'ask'). VPN продолжает
  // работать в фоне, ярлык остаётся в tray. Поведение Mullvad/WireGuard/Tailscale.
  static final actionAtClose = PreferencesNotifier.create<ActionsAtClosing, String>(
    "action_at_close",
    ActionsAtClosing.hide,
    mapFrom: ActionsAtClosing.values.byName,
    mapTo: (value) => value.name,
  );

  static final warpConsentGiven = PreferencesNotifier.create<bool, bool>("warp-consent-given", false);

  static final psiphonConsentGiven = PreferencesNotifier.create<bool, bool>("psiphon-consent-given", false);

  static final showRouteGeneralOptions = PreferencesNotifier.create<bool, bool>("show-route-general-options", true);
}

/// T-027, 7в: у сборки для профиля ядра (`Environment.pprof`) отладка ядра включена ВСЕГДА, как бы ни стояла сохранённая настройка:
/// иначе ядро не откроет pprof на 127.0.0.1:6060. У обычной сборки не делает ничего (`pprofBuild` — параметр, чтобы тест
/// проверил оба случая без пересборки).
Future<void> enforceDebugModeForPprof(ProviderContainer container, {bool pprofBuild = Environment.pprof}) async {
  if (!pprofBuild) return;
  if (!container.read(debugModeNotifierProvider)) {
    await container.read(debugModeNotifierProvider.notifier).update(true);
  }
}

@Riverpod(keepAlive: true)
class DebugModeNotifier extends _$DebugModeNotifier {
  late final _pref = PreferencesEntry(
    preferences: ref.watch(sharedPreferencesProvider).requireValue,
    key: "debug_mode",
    defaultValue: Environment.debugModeDefault(ref.read(environmentProvider)),
  );

  @override
  bool build() => _pref.read();

  Future<void> update(bool value) {
    state = value;
    return _pref.write(value);
  }
}
