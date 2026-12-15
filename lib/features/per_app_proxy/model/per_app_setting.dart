import 'package:flutter/foundation.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_proxy_mode.dart';
import 'package:hiddify/features/per_app_proxy/model/windows_process_name.dart';

/// То, что служба Android действительно читает при открытии туннеля («Отключить для приложений»):
/// режим и список ТОЛЬКО этого режима (`VPNService.openTun`: `Settings.perAppProxyMode` и `Settings.perAppProxyList`).
/// Служба читает их один раз — при включении связи. Поэтому правка, сделанная при включённой связи, до переподключения
/// ничего не меняет: приложение остаётся в туннеле (или остаётся снаружи). Сравнение двух таких значений отвечает на вопрос
/// «изменилось ли то, что увидит туннель» — список другого режима, порядок и повторы туда не входят.
@immutable
class PerAppSetting {
  const PerAppSetting(this.mode, this.apps);

  /// Значение из сохранённых настроек: [include] и [exclude] — два списка Dart (`a;b;c`), из них берётся один.
  /// Пустые строки отбрасываются: пустой список сохраняется как `''`, а читается обратно как `['']`.
  ///
  /// «Исключить» с пустым списком равно «Выключено»: туннель открывается так же (исключается только само приложение;
  /// пакеты из настроек ядра в приложении не задаются). Это нужно, потому что экран «Отключить для приложений» при
  /// открытии сам переключает «Выключено» на «Исключить» (`per_app_proxy_page.dart`) — человек ещё ничего не менял,
  /// и связь из-за одного открытия экрана рвать не надо. «Только эти» с пустым списком от «Выключено» отличается
  /// (Kotlin не исключает само приложение), поэтому остаётся отдельным значением.
  ///
  /// [byProcess] — Windows (T-035): список — имена процессов (`chrome.exe`), а не пакеты. Берутся только настоящие имена
  /// программ Windows, а «Только эти» с пустым списком тоже равно «Выключено»: правила для ядра нет, всё идёт через туннель
  /// (у Android «Только эти» без пакетов от «Выключено» отличается — Kotlin не исключает само приложение).
  factory PerAppSetting.of({
    required PerAppProxyMode mode,
    required Iterable<String> include,
    required Iterable<String> exclude,
    bool byProcess = false,
  }) {
    final source = switch (mode) {
      PerAppProxyMode.off => const <String>[],
      PerAppProxyMode.include => include,
      PerAppProxyMode.exclude => exclude,
    };
    final apps = byProcess
        ? windowsProcessNames(source).toSet()
        : {for (final pkg in source) if (pkg.isNotEmpty) pkg};
    if (apps.isEmpty && (mode == PerAppProxyMode.exclude || (byProcess && mode == PerAppProxyMode.include))) {
      return const PerAppSetting(PerAppProxyMode.off, {});
    }
    return PerAppSetting(mode, apps);
  }

  final PerAppProxyMode mode;
  final Set<String> apps;

  @override
  bool operator ==(Object other) => other is PerAppSetting && other.mode == mode && setEquals(other.apps, apps);

  @override
  int get hashCode => Object.hash(mode, Object.hashAllUnordered(apps));

  @override
  String toString() => 'PerAppSetting(${mode.name}, ${apps.length} apps)';
}
