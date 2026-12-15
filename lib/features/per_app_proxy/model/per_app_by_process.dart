import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_setting.dart';
import 'package:hiddify/features/per_app_proxy/model/windows_process_name.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

// T-035 (15.12): «Отключить для приложений» на Windows — по имени процесса (`chrome.exe`), а не по пакету, как на Android.
//
// На Android список читает служба VPN при открытии туннеля (по пакетам). Туннель Windows общий для всех процессов,
// поэтому программы различает ядро: правило «имя процесса → напрямую» (`per-app-process` в настройках ядра, патч
// `hiddify-core-pixellnet.patch`, `pixellnet_per_app.go`). Здесь — что и когда в это правило попадает.
// Ничего в самой Windows не меняется: ни параметров системы, ни файлов, ни реестра.

/// Работает ли «Отключить для приложений» по имени процесса (программы Windows), а не по пакету (Android).
/// Подменяется в тестах.
final perAppByProcessProvider = Provider<bool>((ref) => PlatformUtils.isWindows);

/// Что отдать ядру: режим и имена программ. `null` — правила нет: связь идёт как без списка («Выключено», «Исключить» без
/// программ, «Только эти» без программ — у ядра для этих трёх случаев один и тот же результат: всё через туннель).
SingboxPerAppProcess? perAppProcessOption(PerAppSetting setting) {
  if (!setting.mode.enabled) return null;
  final names = windowsProcessNames(setting.apps);
  if (names.isEmpty) return null;
  return SingboxPerAppProcess(mode: setting.mode.name, names: names);
}

/// Выбор человека на Windows в том виде, в каком его читает ядро. Читает те же настройки, что и `perAppSettingProvider`
/// (их пишет `WindowsPerAppService` из базы), поэтому в настройки ядра попадает ровно то, что сравнивает переподключение.
final perAppProcessOptionProvider = Provider<SingboxPerAppProcess?>((ref) {
  if (!ref.watch(perAppByProcessProvider)) return null;
  return perAppProcessOption(
    PerAppSetting.of(
      mode: ref.watch(Preferences.perAppProxyMode),
      include: ref.watch(Preferences.includeApps),
      exclude: ref.watch(Preferences.excludeApps),
      byProcess: true,
    ),
  );
});
