import 'package:flutter/services.dart' show PlatformException;
import 'package:hiddify/gen/translations.g.dart' show Translations;
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-027, Б-1, мелочи проверки на POCO (#228): почему окно не смогло поднять передний вход ядра, если причину можно объяснить человеку.
///
/// Передний порт (17078 у моста, 17088 у нового) может занять чужая программа, пока окно свёрнуто. Ядро на `Setup` отвечает
/// «port N is already in use», Kotlin передаёт это как `PlatformException(setup_failed, …)`, и раньше человек видел только «Не подключено».
/// Здесь причина узнаётся по ответу, а текст для человека берётся из переводов (`errors.connectivity.otherAppBusy`) — без номера порта,
/// без слов «порт» и «gRPC», без пароля.
enum CoreSetupProblem {
  /// Передний порт занят чужим: до его ухода связь из окна не поднимается.
  portBusy,
}

/// Узнаёт причину по исключению платформы (`setup_failed`) или по его тексту (так отказ приходит из `TaskEither`: строкой;
/// у настольного ядра — строкой ответа `Setup`). `null` — причина не из тех, что мы объясняем человеку.
CoreSetupProblem? classifyCoreSetupError(Object? error) {
  if (error == null) return null;
  final text = error is PlatformException ? '${error.code} ${error.message ?? ''}' : error.toString();
  return text.contains(_portBusyMarker) ? CoreSetupProblem.portBusy : null;
}

/// Так ядро (hcore/grpc_server.go: `port %d is already in use`) сообщает, что порт держит не оно.
const _portBusyMarker = 'is already in use';

/// Что сейчас мешает окну поднять передний вход. `null` — ничего (или причину мы не объясняем): главный экран ничего не добавляет.
/// Пишет `HiddifyCoreService.setup()`: отказ с известной причиной — ставит, успех — снимает.
final coreSetupProblemProvider = StateProvider<CoreSetupProblem?>((ref) => null);

extension CoreSetupProblemText on CoreSetupProblem {
  /// Короткое объяснение для человека (одна строка под «Не подключено», тост).
  String message(Translations t) => switch (this) {
    CoreSetupProblem.portBusy => t.errors.connectivity.otherAppBusy,
  };

  /// Заголовок окна с ошибкой при нажатии «Подключить».
  String title(Translations t) => switch (this) {
    CoreSetupProblem.portBusy => t.errors.connectivity.otherAppBusyTitle,
  };
}
