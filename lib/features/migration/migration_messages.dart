/// T-027, шаг 2 — запросы и ответы между новым приложением и мостом (`docs/kontrakt-perenosa.md`, раздел 4).
///
/// Звонит новое приложение (Kotlin: `ContentResolver.call` к провайдеру моста), мост только отвечает. Dart получает от Kotlin
/// готовые словари (`ok:true` + поля или `ok:false` + `error`) и разбирает их здесь СТРОГО: чужой тип поля — `bad_reply`.
library;

import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/migration/migration_contract.dart';

/// Ошибка протокола с кодом из `MigrationErrors` (в тексте — только код).
final class MigrationException implements Exception {
  const MigrationException(this.code);

  final String code;

  @override
  String toString() => 'MigrationException($code)';
}

final RegExp _remoteCode = RegExp(r'^[a-z][a-z0-9_]{0,39}$');

/// Общий разбор ответа.
abstract final class MigrationReply {
  /// `ok:true` → словарь как есть. `ok:false` → [MigrationException] с кодом ответа (код неизвестной нам формы — `bad_reply`).
  /// Всё остальное (не словарь, нет `ok`, `ok` не булево) — `bad_reply`.
  static Map<String, Object?> unwrap(Object? raw) {
    if (raw is! Map) throw const MigrationException(MigrationErrors.badReply);
    final ok = raw[MigrationContract.keyOk];
    if (ok == true) {
      return {for (final e in raw.entries) e.key as String: e.value};
    }
    if (ok == false) {
      final err = raw[MigrationContract.keyError];
      if (err is String && _remoteCode.hasMatch(err)) throw MigrationException(err);
      throw const MigrationException(MigrationErrors.badReply);
    }
    throw const MigrationException(MigrationErrors.badReply);
  }

  static int _int(Map<String, Object?> m, String key) {
    final v = m[key];
    if (v is! int) throw const MigrationException(MigrationErrors.badReply);
    return v;
  }

  static bool _bool(Map<String, Object?> m, String key) {
    final v = m[key];
    if (v is! bool) throw const MigrationException(MigrationErrors.badReply);
    return v;
  }

  static String _string(Map<String, Object?> m, String key) {
    final v = m[key];
    if (v is! String) throw const MigrationException(MigrationErrors.badReply);
    return v;
  }
}

/// Ответ на `hello`.
final class MigrationHello {
  const MigrationHello({required this.proto, required this.schema, required this.bridgeVersion, required this.hasBundle, required this.migrated});

  final int proto;
  final int schema;
  final String bridgeVersion;
  final bool hasBundle;
  final bool migrated;

  /// Запрос: наибольшая версия вызовов, которую понимает новое приложение.
  static Map<String, Object?> request() => {MigrationContract.keyProto: MigrationContract.proto};

  /// Разбор ответа. Мост ответил версией вызовов, которой мы не знаем, — `proto_mismatch`; схемой пакета, которой не знаем, —
  /// `unsupported_schema` (до `get_bundle`, чтобы не тянуть то, что не разберём).
  factory MigrationHello.fromReply(Object? raw) {
    final m = MigrationReply.unwrap(raw);
    final proto = MigrationReply._int(m, MigrationContract.keyProto);
    final schema = MigrationReply._int(m, MigrationContract.keySchema);
    final version = MigrationReply._string(m, MigrationContract.keyBridgeVersion);
    final hasBundle = MigrationReply._bool(m, MigrationContract.keyHasBundle);
    final migrated = MigrationReply._bool(m, MigrationContract.keyMigrated);
    if (!MigrationRules.isVersion(version)) throw const MigrationException(MigrationErrors.badReply);
    if (proto != MigrationContract.proto) throw const MigrationException(MigrationErrors.protoMismatch);
    if (schema != MigrationContract.schema) throw const MigrationException(MigrationErrors.unsupportedSchema);
    return MigrationHello(proto: proto, schema: schema, bridgeVersion: version, hasBundle: hasBundle, migrated: migrated);
  }
}

/// Ответ на `get_bundle`: строка JSON; разбирать её — `MigrationBundle.parse`.
abstract final class MigrationGetBundle {
  static String jsonFromReply(Object? raw) {
    final m = MigrationReply.unwrap(raw);
    final json = MigrationReply._string(m, MigrationContract.keyJson);
    if (json.isEmpty) throw const MigrationException(MigrationErrors.badReply);
    return json;
  }
}

/// `ack`: «получил и применил». Присылать, только когда пакет применён у себя.
final class MigrationAck {
  const MigrationAck({required this.migrated, required this.coreStopped});

  /// Мост подтвердил, что перешёл в режим «надгробие».
  final bool migrated;

  /// Ядро моста остановлено (или не работало).
  final bool coreStopped;

  /// Запрос. [importedProfiles] — сколько профилей применено (0…20), [newVersion] — версия нового приложения.
  static Map<String, Object?> request({required int importedProfiles, required String newVersion}) {
    if (importedProfiles < 0 || importedProfiles > MigrationLimits.maxProfiles) {
      throw ArgumentError.value(importedProfiles, 'importedProfiles');
    }
    if (!MigrationRules.isVersion(newVersion)) throw ArgumentError.value(newVersion, 'newVersion');
    return {
      MigrationContract.keyImportedProfiles: importedProfiles,
      MigrationContract.keyNewVersion: newVersion,
    };
  }

  factory MigrationAck.fromReply(Object? raw) {
    final m = MigrationReply.unwrap(raw);
    final migrated = MigrationReply._bool(m, MigrationContract.keyMigrated);
    final stopped = MigrationReply._bool(m, MigrationContract.keyCoreStopped);
    if (!migrated) throw const MigrationException(MigrationErrors.badReply);
    return MigrationAck(migrated: migrated, coreStopped: stopped);
  }
}

/// Состояние моста с точки зрения нового приложения (проверяет Kotlin ДО любого звонка).
enum PeerState {
  /// Пакет моста стоит, подпись совпала с зашитой, провайдер принадлежит именно ему — звонить можно.
  trusted('trusted'),

  /// Пакета моста нет — обычный первый запуск.
  notInstalled('not_installed'),

  /// Мост с нужной подписью есть, провайдера нет — мост старой версии (0.1.105 и ниже).
  noProvider('no_provider'),

  /// Подпись не та, подписантов несколько или провайдер принадлежит другому пакету — не звонить.
  untrusted('untrusted');

  const PeerState(this.wire);

  final String wire;
}

final class PeerStatus {
  const PeerStatus(this.state, [this.bridgeVersion]);

  final PeerState state;

  /// `versionName` моста по данным системы (для подсказок), если известна и разумна.
  final String? bridgeVersion;

  bool get isTrusted => state == PeerState.trusted;

  /// Незнакомое значение `state` — недоверие (закрыто по умолчанию).
  factory PeerStatus.fromReply(Object? raw) {
    final m = MigrationReply.unwrap(raw);
    final s = m[MigrationContract.keyState];
    var state = PeerState.untrusted;
    for (final c in PeerState.values) {
      if (c.wire == s) state = c;
    }
    final v = m[MigrationContract.keyBridgeVersion];
    return PeerStatus(state, v is String && MigrationRules.isVersion(v) ? v : null);
  }

  /// Пропускает только доверенный мост; иначе — [MigrationException] с кодом для экрана.
  void requireTrusted() {
    switch (state) {
      case PeerState.trusted:
        return;
      case PeerState.notInstalled:
        throw const MigrationException(MigrationErrors.peerNotInstalled);
      case PeerState.noProvider:
        throw const MigrationException(MigrationErrors.peerTooOld);
      case PeerState.untrusted:
        throw const MigrationException(MigrationErrors.peerUntrusted);
    }
  }
}
