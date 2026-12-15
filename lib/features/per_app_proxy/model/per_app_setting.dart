import 'package:flutter/foundation.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_proxy_mode.dart';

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
  factory PerAppSetting.of({
    required PerAppProxyMode mode,
    required Iterable<String> include,
    required Iterable<String> exclude,
  }) {
    final source = switch (mode) {
      PerAppProxyMode.off => const <String>[],
      PerAppProxyMode.include => include,
      PerAppProxyMode.exclude => exclude,
    };
    final apps = {for (final pkg in source) if (pkg.isNotEmpty) pkg};
    if (mode == PerAppProxyMode.exclude && apps.isEmpty) return const PerAppSetting(PerAppProxyMode.off, {});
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
