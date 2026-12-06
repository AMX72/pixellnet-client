/// T-027, шаг 4, п. 7 §3.4 — автоподключение при запуске только после завершения переноса ключа.
///
/// Иначе ядро нового приложения стартовало бы, пока ядро моста ещё работает и пока профили ещё записываются.
/// Ждём не дольше 30 секунд (договор §6.3): сбой или зависание переноса не должны лишать человека связи.
library;

import 'dart:async';

import 'package:hiddify/features/migration/migration_importer.dart';

/// Ждёт [gate] (но не дольше [maxWait]) и только потом вызывает [connect]. Возвращает, чем кончились ворота:
/// `null` — не дождались.
Future<MigrationOutcome?> connectAfterMigration({
  required Future<MigrationOutcome> gate,
  required Future<void> Function() connect,
  Duration maxWait = const Duration(seconds: 30),
}) async {
  MigrationOutcome? outcome;
  try {
    outcome = await gate.timeout(maxWait);
  } on TimeoutException {
    outcome = null;
  } catch (_) {
    outcome = null;
  }
  await connect();
  return outcome;
}
