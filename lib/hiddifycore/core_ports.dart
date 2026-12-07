// T-027, шаг 4 (находка шага 7 от 07.12; план переезда §2.2 п. 1): порты ядра на самом телефоне.
//
// Мост (com.pixellnet.vpn) и новое приложение (com.pxllnet.app) стоят на одном телефоне и до удаления старого работают
// одновременно. Ядро слушает порты на 127.0.0.1, и если порты одни, то новое приложение при запуске находит ядро моста
// («core is already started!»), пишет в него свои настройки, а своё поднять не может. Поэтому у нового приложения порты свои:
//
//   gRPC (окно приложения ↔ ядро, служба ↔ ядро):  17078 / 17079  →  17088 / 17089
//   порты ядра (mixed, tproxy, redirect, direct):  12334…12337     →  12344…12347
//   Clash API:                                     16756           →  16766
//   «Делиться по сети» (ядро держит сам):          12338           →  12348
//
// Какой набор — решает РЕЖИМ СБОРКИ, а не константа. Одни и те же исходники собираются и как мост, и как новое приложение
// (`pixellnetMode` в android/app/build.gradle; пара β собирается из одной ветки), а на ПК и в iOS пакета не меняют вовсе.
// Режим говорит Kotlin (BuildConfig.PIXELLNET_MODE) методом `build_info`; другим источникам («по имени пакета», `--dart-define`)
// не верим — так же, как везде в переносе (`BuildInfo`).
//
//   новое приложение (`app`)             → [app]
//   мост, прежние сборки, ПК, iOS         → [legacy] (как было всегда; мост НЕ трогаем)
//
// Значения Kotlin (`bg/CorePorts.kt`: gRPC-порты по умолчанию в `Settings.kt`) сверяет тест `CorePortsTest`.
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';

@immutable
final class CorePorts {
  const CorePorts._({
    required this.grpcFront,
    required this.grpcBack,
    required this.mixed,
    required this.tproxy,
    required this.redirect,
    required this.direct,
    required this.clashApi,
    this.lanSharing,
  });

  /// Окно приложения (Flutter) ↔ ядро.
  final int grpcFront;

  /// Служба (VPNService) ↔ ядро.
  final int grpcBack;

  final int mixed;
  final int tproxy;
  final int redirect;
  final int direct;
  final int clashApi;

  /// Порт «Делиться по сети». Его держит само ядро (по умолчанию 12338, Dart его никогда не присылал). `null` — как раньше: не
  /// посылаем, ядро берёт своё. У нового приложения — свой, иначе два приложения с включённым «Делиться по сети» дерутся за 12338.
  final int? lanSharing;

  /// Прежний набор: мост, все прежние сборки, ПК и iOS. Менять нельзя: ровно эти порты занимает рабочее приложение у людей.
  static const CorePorts legacy = CorePorts._(
    grpcFront: 17078,
    grpcBack: 17079,
    mixed: 12334,
    tproxy: 12335,
    redirect: 12336,
    direct: 12337,
    clashApi: 16756,
  );

  /// Набор нового приложения (`com.pxllnet.app`): прежний +10 по всем, ни одного общего порта с [legacy].
  static const CorePorts app = CorePorts._(
    grpcFront: 17088,
    grpcBack: 17089,
    mixed: 12344,
    tproxy: 12345,
    redirect: 12346,
    direct: 12347,
    clashApi: 16766,
    lanSharing: 12348,
  );

  /// Набор по режиму сборки Gradle: `app` → [app]; всё остальное (`bridge`, `none`, неизвестное) → [legacy].
  static CorePorts forMode(String mode) => mode == BuildInfo.modeApp ? app : legacy;

  /// Все порты набора (для проверки «наборы не пересекаются»).
  List<int> get all => [grpcFront, grpcBack, mixed, tproxy, redirect, direct, clashApi, if (lanSharing != null) lanSharing!];

  /// Дописывает в настройки, уходящие ядру, то, чего нет в `SingboxConfigOption`: порт «Делиться по сети» (ключ ядра
  /// `lan-sharing-port`). Если [lanSharing] пуст — ничего не добавляет, и ядро берёт свой прежний (12338).
  void applyTo(Map<String, dynamic> settings) {
    final lan = lanSharing;
    if (lan != null) settings.putIfAbsent('lan-sharing-port', () => lan);
  }

  // ---------------------------------------------------------------------------------------------------------------------
  // Набор этого запуска. Определяется один раз в начале bootstrap (до чтения настроек и до запуска ядра).
  // ---------------------------------------------------------------------------------------------------------------------

  static CorePorts _current = legacy;
  static bool _resolved = false;

  /// Набор этого запуска. До [resolve] — [legacy].
  static CorePorts get current => _current;

  /// Узнаёт режим сборки и запоминает набор. Повторный вызов ничего не спрашивает.
  ///
  /// Не Android (ПК, iOS) — [legacy] сразу. Android: режим спрашивается у Kotlin; не ответил (`BuildInfo.none`) — до [attempts]
  /// попыток, потом остаётся [legacy] и набор НЕ считается определённым, так что следующий вызов (например, из `setup()` ядра)
  /// спросит снова. Единственный сбой, который это не закрывает: настройки, уже прочитанные с прежними значениями по умолчанию, —
  /// для этого bootstrap и ставит вызов самым первым.
  static Future<CorePorts> resolve({
    bool? android,
    Future<BuildInfo> Function({required bool force})? read,
    int attempts = 3,
    Duration pause = const Duration(milliseconds: 300),
  }) async {
    if (_resolved) return _current;
    final onAndroid = android ?? (!kIsWeb && Platform.isAndroid);
    if (!onAndroid) {
      _current = legacy;
      _resolved = true;
      return _current;
    }
    final ask = read ?? ({required bool force}) => BuildInfo.read(force: force);
    for (var i = 0; i < attempts; i++) {
      final info = await ask(force: i > 0);
      if (info.mode != BuildInfo.modeNone) {
        _current = forMode(info.mode);
        _resolved = true;
        return _current;
      }
      if (i + 1 < attempts) await Future<void>.delayed(pause);
    }
    return _current;
  }

  /// Только для тестов: вернуть начальное состояние.
  @visibleForTesting
  static void debugReset() {
    _current = legacy;
    _resolved = false;
  }

  /// Только для тестов: подставить набор (и считать его определённым).
  @visibleForTesting
  static void debugUse(CorePorts ports) {
    _current = ports;
    _resolved = true;
  }

  @override
  String toString() => 'CorePorts(grpc $grpcFront/$grpcBack, mixed $mixed, clash $clashApi)';
}
