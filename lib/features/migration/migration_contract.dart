/// T-027, шаг 2 — договор передачи ключа доступа от «моста» (`com.pixellnet.vpn`, 0.1.106)
/// новому приложению (`com.pxllnet.app`, 0.1.107). Полный текст — `docs/kontrakt-perenosa.md`.
///
/// Эти же имена, коды и пределы лежат в Kotlin: `android/app/src/main/kotlin/com/hiddify/hiddify/migration/`.
/// Расхождение ловят тесты: обе стороны читают одни и те же эталонные файлы `test/fixtures/migration/`.
///
/// Файл не импортирует Flutter и генерируемый код: его можно гонять и без сборки приложения.
library;

abstract final class MigrationContract {
  /// Версия вызовов (методы, ключи ответов). Растёт, когда меняются методы или ключи ответов.
  static const int proto = 1;

  /// Версия схемы JSON пакета передачи. Растёт, когда меняются поля пакета так, что старый разбор их не поймёт.
  static const int schema = 1;

  /// Провайдер моста: `authority` = `<пакет моста>.migration`.
  static const String authoritySuffix = 'migration';
  static String authorityFor(String bridgePackage) => '$bridgePackage.$authoritySuffix';

  // Методы провайдера моста (`ContentProvider.call`): звонит новое приложение, мост только отвечает.
  static const String methodHello = 'hello';
  static const String methodGetBundle = 'get_bundle';
  static const String methodAck = 'ack';

  // Ключи запросов и ответов (одни и те же в `Bundle` провайдера и в словарях платформенного канала).
  static const String keyOk = 'ok';
  static const String keyError = 'error';
  static const String keyProto = 'proto';
  static const String keySchema = 'schema';
  static const String keyBridgeVersion = 'bridge_version';
  static const String keyHasBundle = 'has_bundle';
  static const String keyMigrated = 'migrated';
  static const String keyJson = 'json';
  static const String keyImportedProfiles = 'imported_profiles';
  static const String keyNewVersion = 'new_version';
  static const String keyCoreStopped = 'core_stopped';
  static const String keyState = 'state';

  /// Платформенный канал внутри приложения (Dart ↔ Kotlin).
  static const String channel = 'com.hiddify.app/migration';

  // Методы канала в НОВОМ приложении (Kotlin звонит мосту, Dart получает готовый ответ).
  static const String chPeerStatus = 'peer_status';
  static const String chPeerHello = 'peer_hello';
  static const String chPeerGetBundle = 'peer_get_bundle';
  static const String chPeerAck = 'peer_ack';

  // Методы канала в МОСТЕ.
  static const String chPublishBundle = 'publish_bundle';
  static const String chMigrationState = 'migration_state';
  static const String chTombstoneRelease = 'tombstone_release';
}

/// Пределы. Нарушение — пакет отвергается целиком (мост такого не производит).
abstract final class MigrationLimits {
  /// Длина всего JSON в единицах UTF-16 (как `String.length` в Kotlin и Dart). Ответ идёт через Binder (общий предел ~1 МБ).
  static const int maxBundleChars = 200000;
  static const int maxProfiles = 20;
  static const int maxProfileName = 200;
  static const int maxUrl = 2048;
  static const int maxPrefs = 100;
  static const int maxPrefKey = 100;
  static const int maxPrefString = 2048;
  static const int maxPackageList = 1000;
  static const int maxPackageName = 255;
  static const int maxVersion = 64;
}

/// Коды ошибок. Строки одинаковы в Kotlin и Dart и в именах эталонных файлов `invalid/<код>--<случай>.json`.
abstract final class MigrationErrors {
  // Разбор пакета передачи.
  static const String badJson = 'bad_json';
  static const String tooLarge = 'too_large';
  static const String badSchema = 'bad_schema';
  static const String unsupportedSchema = 'unsupported_schema';
  static const String badBridge = 'bad_bridge';
  static const String badProfiles = 'bad_profiles';
  static const String tooManyProfiles = 'too_many_profiles';
  static const String badProfileUrl = 'bad_profile_url';
  static const String multipleActive = 'multiple_active';
  static const String badIdentity = 'bad_identity';
  static const String badPrefs = 'bad_prefs';
  static const String badPerApp = 'bad_per_app';
  static const String badSkipped = 'bad_skipped';

  // Ответ провайдера моста (`ok:false`).
  static const String badMethod = 'bad_method';
  static const String badArguments = 'bad_arguments';
  static const String noBundle = 'no_bundle';
  static const String bundleUnavailable = 'bundle_unavailable';
  static const String internal = 'internal';

  // Сторона нового приложения.
  static const String peerNotInstalled = 'peer_not_installed';
  static const String peerUntrusted = 'peer_untrusted';
  static const String peerTooOld = 'peer_too_old';
  static const String denied = 'denied';
  static const String timeout = 'timeout';
  static const String unavailable = 'unavailable';
  static const String protoMismatch = 'proto_mismatch';
  static const String badReply = 'bad_reply';

  /// Коды разбора пакета (для проверок и тестов).
  static const Set<String> bundle = {
    badJson, tooLarge, badSchema, unsupportedSchema, badBridge, badProfiles, tooManyProfiles,
    badProfileUrl, multipleActive, badIdentity, badPrefs, badPerApp, badSkipped, //
  };
}
