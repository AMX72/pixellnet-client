import 'package:dartx/dartx.dart';

enum Environment {
  prod,
  dev;

  static const sentryDSN = String.fromEnvironment("sentry_dsn");
  // This environment variable is set in the 'windows-release-zip' command
  static const isPortable = bool.fromEnvironment("portable");

  /// T-027, 7в: сборка для профиля ядра (`--dart-define=PIXELLNET_PPROF=true`). Её делает ТОЛЬКО ручной запуск CI со входом `pprof`
  /// (пакет `.prof`, метка «… prof», без выпуска): отладка ядра включена, а с ней ядро открывает `pprof` на 127.0.0.1:6060.
  /// Обычные сборки (ветки, теги, RC) без неё; точка входа у обеих — `lib/main_prod.dart`.
  static const pprof = bool.fromEnvironment("PIXELLNET_PPROF");

  /// Метка для CI (`scripts/ci_check_pprof.sh`): строка лежит в `libapp.so` только у сборки с `pprof`. Без него константа пустая,
  /// и строки в снимке нет (условие считается при сборке) — так «обычная сборка без pprof» проверяется по самому файлу.
  static const pprofMarker = pprof ? "PIXELLNET-PPROF-BUILD" : "";

  /// Отладка ядра по умолчанию: режим разработки или сборка для профиля. Параметр — чтобы тест проверил оба значения без пересборки.
  static bool debugModeDefault(Environment env, {bool pprofBuild = pprof}) => env == Environment.dev || pprofBuild;
}

enum Release {
  general("general"),
  // This environment variable is set in the 'android-release-aab' command
  googlePlay("google-play");

  const Release(this.key);

  final String key;

  bool get allowCustomUpdateChecker => this == general;

  static Release read() =>
      Release.values.firstOrNullWhere((e) => e.key == const String.fromEnvironment("release")) ?? Release.general;
}
