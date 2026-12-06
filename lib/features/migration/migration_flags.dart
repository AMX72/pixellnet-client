/// T-027, шаг 4 — что новое приложение помнит о переносе ключа от моста (SharedPreferences, ключи `pixellnet.migration.*`).
///
/// Секреты (ссылки подписки, `install_id`, прежний `hw_id`) лежат здесь так же, как и остальные данные приложения
/// (`pixellnet.trial.subscription_url`, `pixellnet.install_id`): в приватном каталоге, без резервных копий. В журнал и
/// диагностику значения не попадают — только числа и коды.
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Ссылка, которую ещё предстоит скачать (профиль с адресом, который не удалось загрузить сразу).
final class PendingProfile {
  const PendingProfile({required this.url, required this.name, required this.active});

  final String url;
  final String name;
  final bool active;

  Map<String, Object?> toJson() => {'url': url, 'name': name, 'active': active};

  static PendingProfile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final url = raw['url'];
    final name = raw['name'];
    final active = raw['active'];
    if (url is! String || url.isEmpty || name is! String || active is! bool) return null;
    return PendingProfile(url: url, name: name, active: active);
  }

  @override
  String toString() => 'PendingProfile(active: $active)'; // имя и ссылка — не в журнал
}

/// Ключи SharedPreferences. Один набор имён — для кода и тестов.
abstract final class MigrationKeys {
  /// Пакет применён у себя (профили записаны или стоят в очереди, `install_id` записан).
  static const done = 'pixellnet.migration.done';

  /// Момент применения (мс с эпохи).
  static const doneAtMs = 'pixellnet.migration.done_at_ms';

  /// `ack` мосту ещё не дошёл: повторить при следующем запуске.
  static const ackPending = 'pixellnet.migration.ack_pending';

  /// Версия моста, от которого перенесли (для подсказок).
  static const bridgeVersion = 'pixellnet.migration.bridge_version';

  /// Сколько профилей принято / не перенесено (файл без ссылки — мост считает сам; чужой адрес — считаем мы).
  static const imported = 'pixellnet.migration.imported';
  static const skippedLocal = 'pixellnet.migration.skipped_local';
  static const skippedOther = 'pixellnet.migration.skipped_other';

  /// Экран «Ключ доступа перенесён» ещё не пройден.
  static const screenPending = 'pixellnet.migration.screen_pending';

  /// Первое подключение после переноса удалось: теперь можно предлагать удалить старое.
  static const connectedOnce = 'pixellnet.migration.connected_once';

  /// Человек сказал «Позже» на предложении удалить старое; сколько раз показан баннер; закрыт ли баннер совсем.
  static const removeDeferred = 'pixellnet.migration.remove_deferred';
  static const bannerShown = 'pixellnet.migration.banner_shown';
  static const bannerClosed = 'pixellnet.migration.banner_closed';

  /// Сервер ответил 200 на `POST /api/trial/link`: новый `hw_id` связан с прежней записью, повторять не нужно.
  static const linkDone = 'pixellnet.migration.link_done';

  /// Адрес подписки из перенесённого профиля — для `sub_token` в `POST /api/trial/link`. Секрет: стирается после ответа 200.
  static const linkSubUrl = 'pixellnet.migration.link_sub_url';

  /// Старое приложение удалено (или его уже нет).
  static const oldRemoved = 'pixellnet.migration.old_removed';

  /// Прежний `hw_id` (хеш `ANDROID_ID` старого пакета) — служебное значение для сервера, пока он не подтвердил связь.
  static const legacyHwId = 'pixellnet.migration.legacy_hw_id';

  /// Очередь ссылок, которые не удалось скачать сразу (JSON-список).
  static const pending = 'pixellnet.migration.pending';

  /// Ссылка автоматического пробного профиля нового приложения на момент переноса (чтобы заменить его профилем из моста).
  static const ownTrialUrl = 'pixellnet.migration.own_trial_url';

  /// Ключи, которые лежат вне `pixellnet.migration.*`, но пишутся переносом.
  static const installId = 'pixellnet.install_id';
  static const welcomeShown = 'pixellnet.welcome.shown';
  static const trialUrl = 'pixellnet.trial.subscription_url';
}

/// Чтение и запись состояния переноса. Тонкая обёртка над SharedPreferences: так тесты работают с настоящим
/// хранилищем (`SharedPreferences.setMockInitialValues`).
class MigrationFlags {
  MigrationFlags(this._prefs, {DateTime Function()? now}) : _now = now ?? DateTime.now;

  final SharedPreferences _prefs;
  final DateTime Function() _now;

  static Future<MigrationFlags> open({DateTime Function()? now}) async =>
      MigrationFlags(await SharedPreferences.getInstance(), now: now);

  bool get done => _prefs.getBool(MigrationKeys.done) ?? false;
  bool get ackPending => _prefs.getBool(MigrationKeys.ackPending) ?? false;
  bool get screenPending => _prefs.getBool(MigrationKeys.screenPending) ?? false;
  bool get connectedOnce => _prefs.getBool(MigrationKeys.connectedOnce) ?? false;
  bool get removeDeferred => _prefs.getBool(MigrationKeys.removeDeferred) ?? false;
  bool get bannerClosed => _prefs.getBool(MigrationKeys.bannerClosed) ?? false;
  bool get oldRemoved => _prefs.getBool(MigrationKeys.oldRemoved) ?? false;
  bool get linkDone => _prefs.getBool(MigrationKeys.linkDone) ?? false;
  int get bannerShown => _prefs.getInt(MigrationKeys.bannerShown) ?? 0;
  int get imported => _prefs.getInt(MigrationKeys.imported) ?? 0;
  int get skippedLocal => _prefs.getInt(MigrationKeys.skippedLocal) ?? 0;
  int get skippedOther => _prefs.getInt(MigrationKeys.skippedOther) ?? 0;
  String? get bridgeVersion => _prefs.getString(MigrationKeys.bridgeVersion);
  String? get legacyHwId {
    final v = _prefs.getString(MigrationKeys.legacyHwId);
    return v == null || v.isEmpty ? null : v;
  }

  String? get ownTrialUrl => _prefs.getString(MigrationKeys.ownTrialUrl);

  /// Адрес подписки перенесённого профиля для сервера (`sub_token`); нет — `null`.
  String? get linkSubUrl {
    final v = _prefs.getString(MigrationKeys.linkSubUrl);
    return v == null || v.isEmpty ? null : v;
  }

  Future<void> setLinkSubUrl(String? value) async {
    if (value == null) {
      await _prefs.remove(MigrationKeys.linkSubUrl);
    } else {
      await _prefs.setString(MigrationKeys.linkSubUrl, value);
    }
  }

  DateTime? get doneAt {
    final ms = _prefs.getInt(MigrationKeys.doneAtMs);
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// Что-то не перенеслось: старое приложение удалять не предлагаем (Н10).
  bool get hasSkipped => skippedLocal > 0 || skippedOther > 0;

  Future<void> setBool(String key, bool value) => _prefs.setBool(key, value);

  Future<void> markDone({
    required String? bridgeVersion,
    required int imported,
    required int skippedLocal,
    required int skippedOther,
    required bool ackPending,
    required bool screen,
  }) async {
    await _prefs.setInt(MigrationKeys.doneAtMs, _now().millisecondsSinceEpoch);
    await _prefs.setInt(MigrationKeys.imported, imported);
    await _prefs.setInt(MigrationKeys.skippedLocal, skippedLocal);
    await _prefs.setInt(MigrationKeys.skippedOther, skippedOther);
    if (bridgeVersion != null) await _prefs.setString(MigrationKeys.bridgeVersion, bridgeVersion);
    await _prefs.setBool(MigrationKeys.ackPending, ackPending);
    await _prefs.setBool(MigrationKeys.screenPending, screen);
    // `done` — последним: если процесс убьют посреди записи, при следующем запуске перенос повторится целиком.
    await _prefs.setBool(MigrationKeys.done, true);
  }

  /// Ссылка из очереди не прошла проверку (перенаправление на чужой адрес) — считается как «не перенеслось».
  Future<void> bumpSkippedOther() => _prefs.setInt(MigrationKeys.skippedOther, skippedOther + 1);

  Future<void> setLegacyHwId(String? value) async {
    if (value == null) {
      await _prefs.remove(MigrationKeys.legacyHwId);
    } else {
      await _prefs.setString(MigrationKeys.legacyHwId, value);
    }
  }

  Future<void> setOwnTrialUrl(String? value) async {
    if (value == null) {
      await _prefs.remove(MigrationKeys.ownTrialUrl);
    } else {
      await _prefs.setString(MigrationKeys.ownTrialUrl, value);
    }
  }

  // ------------------------------------------------------------- очередь ссылок

  List<PendingProfile> get pending {
    final raw = _prefs.getString(MigrationKeys.pending);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final e in decoded)
          if (PendingProfile.fromJson(e) case final p?) p,
      ];
    } on FormatException {
      return const [];
    }
  }

  Future<void> setPending(List<PendingProfile> items) async {
    if (items.isEmpty) {
      await _prefs.remove(MigrationKeys.pending);
    } else {
      await _prefs.setString(MigrationKeys.pending, jsonEncode([for (final p in items) p.toJson()]));
    }
  }

  /// Есть перенесённые ссылки, которые ещё ждут загрузки. Пока так, `POST /api/trial` не вызывается ВООБЩЕ: профиль из
  /// моста уже есть (просто не скачан), и новый пробный период у платного или «ручного» человека — лишний (К-7, граница
  /// на стороне клиента). Очередь разбирается при каждом запуске; ключ, который так и не скачивается, человек может
  /// заменить сам («Добавить ключ»).
  bool get hasPending => pending.isNotEmpty;

  // ------------------------------------------------------------- баннер «старое осталось» (не больше 3 показов)

  static const int maxBannerShows = 3;

  /// Можно ли показать баннер «старое можно удалить»: перенос завершён, первое подключение удалось, человек отложил
  /// удаление, ничего не осталось неперенесённым, баннер показан меньше трёх раз и не закрыт.
  bool get bannerAllowed =>
      done &&
      connectedOnce &&
      removeDeferred &&
      !oldRemoved &&
      !hasSkipped &&
      !bannerClosed &&
      bannerShown < maxBannerShows;

  Future<void> countBannerShown() => _prefs.setInt(MigrationKeys.bannerShown, bannerShown + 1);
}
