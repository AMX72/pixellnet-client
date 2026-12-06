/// T-027, шаг 4 — после переноса ключа новое приложение связывает свой новый `hw_id` со старой записью пробного периода.
///
/// Договорённость с серверной частью (T-027_shag-5-server.md, §4):
///  - если перенос дал профиль — ровно один запрос `POST /api/trial/link` (`install_id`, новый `hw_id`, `legacy_hw_id`);
///    он ничего не создаёт и подписку не отдаёт; `POST /api/trial` в этом случае НЕ вызывается;
///  - ответ 200 (в том числе `found:false`) — готово; нет ответа 200 — повторить при следующем запуске;
///  - на экран исход не влияет, ошибка человеку не показывается.
/// `POST /api/trial` зовёт только автоматический пробный период, и только когда профиля нет (`auto_trial_provider.dart`).
library;

import 'dart:async';

import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hiddify/features/migration/migration_importer.dart';

class MigrationLinker {
  MigrationLinker({required this.flags, required this.link, MigrationDelay? delay, MigrationEvent? onEvent})
    : _delay = delay ?? Future<void>.delayed,
      _event = onEvent ?? ((_, [_]) {});

  final MigrationFlags flags;

  /// Один запрос `POST /api/trial/link` (с адресом подписки перенесённого профиля для `sub_token`); `true` — получен
  /// ответ 200. Не бросает исключений. Адрес — секрет: в журнал, отчёты и события он не попадает.
  final Future<bool> Function(String? subUrl) link;
  final MigrationDelay _delay;
  final MigrationEvent _event;

  /// Повторы в этом запуске (на мобильной сети адрес бывает недоступен); дальше — при следующем запуске.
  static const List<Duration> pauses = [Duration(seconds: 5), Duration(seconds: 30)];

  /// Звонить нужно, если перенос дал профиль и ответа 200 ещё не было.
  bool get needed => flags.done && flags.imported > 0 && !flags.linkDone;

  /// `true` — сервер ответил 200 (связь учтена).
  Future<bool> run() async {
    if (!needed) return false;
    for (var i = 0;; i++) {
      bool ok;
      try {
        ok = await link(flags.linkSubUrl);
      } catch (_) {
        ok = false;
      }
      if (ok) {
        await flags.setBool(MigrationKeys.linkDone, true);
        await flags.setLinkSubUrl(null);
        _event('migration.link', {'ok': true});
        return true;
      }
      if (i >= pauses.length) {
        _event('migration.link', {'ok': false});
        return false;
      }
      await _delay(pauses[i]);
    }
  }
}
