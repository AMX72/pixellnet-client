/// T-027, шаг 2 — пакет передачи (схема JSON `schema=1`, `docs/kontrakt-perenosa.md`, раздел 3).
///
/// Разбор СТРОГИЙ: любое отклонение — `MigrationBundleException` с кодом из `MigrationErrors`, пакет отвергается целиком.
/// Каноническая запись (`toJsonString`) одинакова байт в байт у Dart и Kotlin и у независимого генератора эталонов.
///
/// Секретность: ссылки подписки и `install_id` — секреты. Ни `toString`, ни текст исключения значений не содержат.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:hiddify/features/migration/migration_contract.dart';

/// Правила проверки значений. Выражения те же, что в Kotlin (`MigrationRules.kt`); общие эталоны — `test/fixtures/migration`.
abstract final class MigrationRules {
  /// Только `https`, без `user:pass@`, хост из ASCII, дальше — печатные ASCII без пробелов. IPv6-адреса в скобках не принимаются.
  static final RegExp httpsUrl = RegExp(
    r'^https://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::[0-9]{1,5})?(?:[/?#][\x21-\x7E]*)?$',
    caseSensitive: false,
  );
  static final RegExp packageName = RegExp(r'^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+$');
  static final RegExp version = RegExp(r'^[0-9A-Za-z][0-9A-Za-z.+_-]{0,63}$');
  static final RegExp installId = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
  static final RegExp hwId = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp prefKey = RegExp(r'^[A-Za-z0-9._-]{1,100}$');

  static const Set<String> perAppModes = {'off', 'include', 'exclude'};

  static bool isHttpsUrl(String s) => s.length <= MigrationLimits.maxUrl && httpsUrl.hasMatch(s);
  static bool isPackageName(String s) => s.length <= MigrationLimits.maxPackageName && packageName.hasMatch(s);
  static bool isVersion(String s) => s.length <= MigrationLimits.maxVersion && version.hasMatch(s);
}

/// Ошибка разбора пакета. `field` — путь поля (`profiles.0.url`), значение поля в сообщение НЕ попадает.
final class MigrationBundleException implements Exception {
  const MigrationBundleException(this.code, [this.field = '']);

  final String code;
  final String field;

  @override
  String toString() => field.isEmpty ? 'MigrationBundleException($code)' : 'MigrationBundleException($code at $field)';
}

/// `hw_id` — SHA-256 (hex, строчные) от `ANDROID_ID`, ровно как `TrialService._hwIdHash`. Пустой или отсутствующий — `null`.
abstract final class MigrationHwId {
  static String? fromAndroidId(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    return sha256.convert(utf8.encode(raw)).toString();
  }
}

final class MigrationBridgeInfo {
  const MigrationBridgeInfo({required this.package, required this.version});

  final String package;
  final String version;
}

final class MigrationProfile {
  const MigrationProfile({required this.name, required this.url, required this.active});

  final String name;
  final String url;
  final bool active;

  @override
  String toString() => 'MigrationProfile(active: $active)'; // имя и ссылка — не в журнал
}

/// Блок `identity` (С-07, С-08). Любое из двух значений может быть `null` («не известно мосту»).
final class MigrationIdentity {
  const MigrationIdentity({this.installId, this.hwId});

  final String? installId;
  final String? hwId;

  @override
  String toString() => 'MigrationIdentity(installId: ${installId != null}, hwId: ${hwId != null})';
}

final class MigrationPerApp {
  const MigrationPerApp({required this.mode, this.include = const [], this.exclude = const []});

  final String mode;
  final List<String> include;
  final List<String> exclude;
}

/// Тип значения настройки в белом списке.
enum MigrationPrefType { string, integer, boolean, httpsUrl }

final class MigrationPrefSpec {
  const MigrationPrefSpec(this.key, this.type);

  final String key;
  final MigrationPrefType type;
}

/// Белый список настроек (§3.6 проекта переезда). Мост кладёт в пакет только их; новое приложение применяет только их.
/// Список и типы сверяются с Kotlin по файлу `test/fixtures/migration/prefs_whitelist.json`.
abstract final class MigrationPrefs {
  static const List<MigrationPrefSpec> whitelist = [
    MigrationPrefSpec('region', MigrationPrefType.string),
    MigrationPrefSpec('service-mode', MigrationPrefType.string),
    MigrationPrefSpec('update_mode', MigrationPrefType.integer),
    MigrationPrefSpec('update_check_hour', MigrationPrefType.integer),
    // 06.12, решение 4 брифа T-027 (§12): как часто обновлять список каналов — человек не должен заметить перемены
    MigrationPrefSpec('profile_refresh_mode', MigrationPrefType.integer),
    MigrationPrefSpec('profile_refresh_hour', MigrationPrefType.integer),
    MigrationPrefSpec('pixellnet.welcome.shown', MigrationPrefType.boolean),
    MigrationPrefSpec('pixellnet.device.id_hash', MigrationPrefType.string),
    MigrationPrefSpec('pixellnet.trial.subscription_url', MigrationPrefType.httpsUrl),
    MigrationPrefSpec('pixellnet.trial.expires_at', MigrationPrefType.string),
    MigrationPrefSpec('pixellnet.trial.id', MigrationPrefType.string),
    MigrationPrefSpec('pixellnet.trial.expired', MigrationPrefType.boolean),
    MigrationPrefSpec('pixellnet.referral.ref_code', MigrationPrefType.string),
    MigrationPrefSpec('pixellnet.referral.bonus_days', MigrationPrefType.integer),
    MigrationPrefSpec('pixellnet.referral.pending', MigrationPrefType.integer),
    MigrationPrefSpec('pixellnet.referral.confirmed', MigrationPrefType.integer),
    MigrationPrefSpec('pixellnet.referral.cached_at', MigrationPrefType.integer),
  ];

  /// Что НЕ переносится (§3.6): пути старого пакета, порты, отладка, служебные метки. Для тестов и ревью; в проверке не участвует
  /// (всё, чего нет в `whitelist`, и так отбрасывается).
  static const List<String> never = [
    'debug_mode', 'pixellnet.install_id', 'working_dir', 'base_dir', 'tmp_dir', 'grpc_port', 'active_config_path',
    'config_options_json', 'started_by_user', 'mixed-port', 'tproxy-port', 'redirect-port', 'direct-port',
    'clash-api-port', 'pixellnet.updater.last_check', 'pixellnet.updater.banner_dismissed_until',
    'update_last_installed_at', 'update_last_installed_version', 'notifications_asked', //
    // T-027, Б-1: пароль внутреннего входа ядра (bg/GrpcSecret.kt) лежит в pixellnet_native и никуда не переносится: у моста и нового свои
    'grpc_secret_v1',
  ];
  static const List<String> neverPrefixes = ['bg_guard_'];

  static final Map<String, MigrationPrefSpec> _byKey = {for (final s in whitelist) s.key: s};

  /// Ключ есть в белом списке и значение нужного типа (для ссылок — ещё и правильная ссылка).
  static bool accepts(String key, Object value) {
    final spec = _byKey[key];
    if (spec == null) return false;
    switch (spec.type) {
      case MigrationPrefType.string:
        return value is String;
      case MigrationPrefType.integer:
        return value is int;
      case MigrationPrefType.boolean:
        return value is bool;
      case MigrationPrefType.httpsUrl:
        return value is String && MigrationRules.isHttpsUrl(value);
    }
  }

  /// Только разрешённое. Порядок ключей сохраняется.
  static Map<String, Object> filter(Map<String, Object> prefs) {
    final out = <String, Object>{};
    prefs.forEach((k, v) {
      if (accepts(k, v)) out[k] = v;
    });
    return out;
  }
}

/// Пакет передачи, схема 1.
final class MigrationBundle {
  const MigrationBundle({
    required this.bridge,
    required this.profiles,
    required this.identity,
    this.prefs = const {},
    this.perApp,
    this.skippedLocalProfiles = 0,
  });

  int get schema => MigrationContract.schema;
  final MigrationBridgeInfo bridge;
  final List<MigrationProfile> profiles;
  final MigrationIdentity identity;

  /// Все настройки, пришедшие в пакете (значения: строка, целое, булево), ключи по возрастанию.
  /// Применять — только через [allowedPrefs].
  final Map<String, Object> prefs;
  final MigrationPerApp? perApp;
  final int skippedLocalProfiles;

  /// Есть ли что переносить: хотя бы один профиль или известный `install_id`.
  bool get hasContent => profiles.isNotEmpty || identity.installId != null;

  /// Настройки из белого списка нужного типа.
  Map<String, Object> allowedPrefs() => MigrationPrefs.filter(prefs);

  /// Строгий разбор. [expectedBridgePackage] — пакет моста, проверенный системой (`BuildConfig.PEER_APP_ID` нового приложения):
  /// если в пакете другой — `bad_bridge`.
  static MigrationBundle parse(String text, {String? expectedBridgePackage}) {
    if (text.length > MigrationLimits.maxBundleChars) throw const MigrationBundleException(MigrationErrors.tooLarge);
    if (text.startsWith('﻿')) throw const MigrationBundleException(MigrationErrors.badJson, 'bom');
    final Object? root;
    try {
      root = jsonDecode(text);
    } on FormatException {
      throw const MigrationBundleException(MigrationErrors.badJson);
    }
    if (root is! Map) throw const MigrationBundleException(MigrationErrors.badJson, 'root');

    // 1. schema — первым и без заглядывания дальше: у будущей схемы другая форма.
    final schemaRaw = root['schema'];
    if (schemaRaw is! int) throw const MigrationBundleException(MigrationErrors.badSchema, 'schema');
    if (schemaRaw != MigrationContract.schema) {
      throw const MigrationBundleException(MigrationErrors.unsupportedSchema, 'schema');
    }

    final bridge = _bridge(root['bridge'], expectedBridgePackage);
    final profiles = _profiles(root['profiles']);
    final identity = _identity(root['identity']);
    final prefs = _prefs(root['prefs']);
    final perApp = _perApp(root['per_app']);
    final skipped = _skipped(root['skipped']);
    return MigrationBundle(
      bridge: bridge,
      profiles: profiles,
      identity: identity,
      prefs: prefs,
      perApp: perApp,
      skippedLocalProfiles: skipped,
    );
  }

  /// Каноническая запись: порядок полей — как в схеме, `prefs` по возрастанию ключей, значения по умолчанию написаны явно.
  Map<String, Object?> toJson() => {
    'schema': schema,
    'bridge': {'package': bridge.package, 'version': bridge.version},
    'profiles': [
      for (final p in profiles) {'name': p.name, 'url': p.url, 'active': p.active},
    ],
    'identity': {'install_id': identity.installId, 'hw_id': identity.hwId},
    'prefs': {for (final k in (prefs.keys.toList()..sort())) k: prefs[k]},
    'per_app': perApp == null ? null : {'mode': perApp!.mode, 'include': perApp!.include, 'exclude': perApp!.exclude},
    'skipped': {'local_profiles': skippedLocalProfiles},
  };

  String toJsonString() => canonicalJson(toJson());

  @override
  bool operator ==(Object other) => other is MigrationBundle && other.toJsonString() == toJsonString();

  @override
  int get hashCode => toJsonString().hashCode;

  /// Без значений: ссылки и идентификаторы в журнал не попадают.
  @override
  String toString() =>
      'MigrationBundle(schema: $schema, profiles: ${profiles.length}, installId: ${identity.installId != null}, '
      'hwId: ${identity.hwId != null}, prefs: ${prefs.length}, perApp: ${perApp != null})';

  // ---------------------------------------------------------------- разбор частей

  static MigrationBridgeInfo _bridge(Object? raw, String? expectedPackage) {
    if (raw is! Map) throw const MigrationBundleException(MigrationErrors.badBridge, 'bridge');
    final pkg = raw['package'];
    final ver = raw['version'];
    if (pkg is! String || !MigrationRules.isPackageName(pkg)) {
      throw const MigrationBundleException(MigrationErrors.badBridge, 'bridge.package');
    }
    if (ver is! String || !MigrationRules.isVersion(ver)) {
      throw const MigrationBundleException(MigrationErrors.badBridge, 'bridge.version');
    }
    if (expectedPackage != null && pkg != expectedPackage) {
      throw const MigrationBundleException(MigrationErrors.badBridge, 'bridge.package');
    }
    return MigrationBridgeInfo(package: pkg, version: ver);
  }

  static List<MigrationProfile> _profiles(Object? raw) {
    if (raw is! List) throw const MigrationBundleException(MigrationErrors.badProfiles, 'profiles');
    if (raw.length > MigrationLimits.maxProfiles) {
      throw const MigrationBundleException(MigrationErrors.tooManyProfiles, 'profiles');
    }
    final out = <MigrationProfile>[];
    var active = 0;
    for (var i = 0; i < raw.length; i++) {
      final e = raw[i];
      if (e is! Map) throw MigrationBundleException(MigrationErrors.badProfiles, 'profiles.$i');
      final name = e['name'];
      final url = e['url'];
      final act = e['active'];
      if (name is! String || name.length > MigrationLimits.maxProfileName) {
        throw MigrationBundleException(MigrationErrors.badProfiles, 'profiles.$i.name');
      }
      if (act is! bool) throw MigrationBundleException(MigrationErrors.badProfiles, 'profiles.$i.active');
      if (url is! String) throw MigrationBundleException(MigrationErrors.badProfiles, 'profiles.$i.url');
      if (!MigrationRules.isHttpsUrl(url)) {
        throw MigrationBundleException(MigrationErrors.badProfileUrl, 'profiles.$i.url');
      }
      if (act) active++;
      out.add(MigrationProfile(name: name, url: url, active: act));
    }
    if (active > 1) throw const MigrationBundleException(MigrationErrors.multipleActive, 'profiles');
    return List.unmodifiable(out);
  }

  static MigrationIdentity _identity(Object? raw) {
    if (raw is! Map) throw const MigrationBundleException(MigrationErrors.badIdentity, 'identity');
    String? pick(String key, RegExp re) {
      if (!raw.containsKey(key)) throw MigrationBundleException(MigrationErrors.badIdentity, 'identity.$key');
      final v = raw[key];
      if (v == null) return null;
      if (v is! String || !re.hasMatch(v)) throw MigrationBundleException(MigrationErrors.badIdentity, 'identity.$key');
      return v;
    }

    return MigrationIdentity(installId: pick('install_id', MigrationRules.installId), hwId: pick('hw_id', MigrationRules.hwId));
  }

  static Map<String, Object> _prefs(Object? raw) {
    if (raw == null) return const {};
    if (raw is! Map) throw const MigrationBundleException(MigrationErrors.badPrefs, 'prefs');
    if (raw.length > MigrationLimits.maxPrefs) throw const MigrationBundleException(MigrationErrors.badPrefs, 'prefs');
    final keys = raw.keys.toList();
    for (final k in keys) {
      if (k is! String || !MigrationRules.prefKey.hasMatch(k) || k.startsWith('flutter.')) {
        throw const MigrationBundleException(MigrationErrors.badPrefs, 'prefs.<key>');
      }
    }
    keys.sort((a, b) => (a as String).compareTo(b as String));
    final out = <String, Object>{};
    for (final k in keys) {
      final v = raw[k];
      final ok = (v is String && v.length <= MigrationLimits.maxPrefString) || v is int || v is bool;
      if (!ok) throw MigrationBundleException(MigrationErrors.badPrefs, 'prefs.$k');
      out[k as String] = v as Object;
    }
    return Map.unmodifiable(out);
  }

  static List<String> _packages(Object? raw, String field) {
    if (raw == null) return const [];
    if (raw is! List || raw.length > MigrationLimits.maxPackageList) {
      throw MigrationBundleException(MigrationErrors.badPerApp, field);
    }
    final out = <String>[];
    for (final e in raw) {
      if (e is! String || !MigrationRules.isPackageName(e)) throw MigrationBundleException(MigrationErrors.badPerApp, field);
      out.add(e);
    }
    return List.unmodifiable(out);
  }

  static MigrationPerApp? _perApp(Object? raw) {
    if (raw == null) return null;
    if (raw is! Map) throw const MigrationBundleException(MigrationErrors.badPerApp, 'per_app');
    final mode = raw['mode'];
    if (mode is! String || !MigrationRules.perAppModes.contains(mode)) {
      throw const MigrationBundleException(MigrationErrors.badPerApp, 'per_app.mode');
    }
    // `include` / `exclude` не заданы — пустые; заданы `null` — тоже пустые (как в Kotlin).
    return MigrationPerApp(
      mode: mode,
      include: _packages(raw['include'], 'per_app.include'),
      exclude: _packages(raw['exclude'], 'per_app.exclude'),
    );
  }

  static int _skipped(Object? raw) {
    if (raw == null) return 0;
    if (raw is! Map) throw const MigrationBundleException(MigrationErrors.badSkipped, 'skipped');
    final v = raw['local_profiles']; // нет поля и `null` — одно и то же: 0
    if (v == null) return 0;
    if (v is! int || v < 0) throw const MigrationBundleException(MigrationErrors.badSkipped, 'skipped.local_profiles');
    return v;
  }
}

/// Каноническая запись JSON: без пробелов, не-ASCII как есть, `"` `\` и управляющие символы экранируются
/// (`\b \f \n \r \t`, остальные < 0x20 — `\u00xx` строчными). Свой писатель, чтобы не зависеть от кодировщиков.
String canonicalJson(Object? value) {
  final b = StringBuffer();
  _write(b, value);
  return b.toString();
}

void _write(StringBuffer b, Object? v) {
  if (v == null) {
    b.write('null');
  } else if (v is bool) {
    b.write(v ? 'true' : 'false');
  } else if (v is int) {
    b.write(v.toString());
  } else if (v is String) {
    _writeString(b, v);
  } else if (v is List) {
    b.write('[');
    for (var i = 0; i < v.length; i++) {
      if (i > 0) b.write(',');
      _write(b, v[i]);
    }
    b.write(']');
  } else if (v is Map) {
    b.write('{');
    var first = true;
    v.forEach((k, val) {
      if (!first) b.write(',');
      first = false;
      _writeString(b, k as String);
      b.write(':');
      _write(b, val);
    });
    b.write('}');
  } else {
    throw ArgumentError('canonicalJson: неподдерживаемый тип ${v.runtimeType}');
  }
}

void _writeString(StringBuffer b, String s) {
  b.write('"');
  for (final u in s.codeUnits) {
    switch (u) {
      case 0x22:
        b.write(r'\"');
      case 0x5C:
        b.write(r'\\');
      case 0x08:
        b.write(r'\b');
      case 0x0C:
        b.write(r'\f');
      case 0x0A:
        b.write(r'\n');
      case 0x0D:
        b.write(r'\r');
      case 0x09:
        b.write(r'\t');
      default:
        if (u < 0x20) {
          b.write('\\u${u.toRadixString(16).padLeft(4, '0')}');
        } else {
          b.writeCharCode(u);
        }
    }
  }
  b.write('"');
}
