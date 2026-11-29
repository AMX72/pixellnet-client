package com.hiddify.hiddify.migration

// T-027, шаг 2 — договор передачи ключа доступа от «моста» (com.pixellnet.vpn, 0.1.106) новому приложению
// (com.pxllnet.app, 0.1.107). Полный текст — docs/kontrakt-perenosa.md.
//
// Имена, коды и пределы те же, что в Dart: lib/features/migration/migration_contract.dart.
// Расхождение ловят тесты: обе стороны читают одни и те же эталонные файлы test/fixtures/migration/.
//
// Файлы пакета migration (кроме platform/) НЕ импортируют android.* — их гоняют обычным JUnit без Android SDK
// (android/contract-tests). Всё, что трогает систему (PackageManager), лежит в migration/platform/.

object MigrationContract {
    /** Версия вызовов (методы, ключи ответов). */
    const val PROTO = 1

    /** Версия схемы JSON пакета передачи. */
    const val SCHEMA = 1

    /** Провайдер моста: authority = `<пакет моста>.migration`. */
    const val AUTHORITY_SUFFIX = "migration"

    fun authorityFor(bridgePackage: String): String = "$bridgePackage.$AUTHORITY_SUFFIX"

    // Методы провайдера моста (ContentProvider.call): звонит новое приложение, мост только отвечает.
    const val METHOD_HELLO = "hello"
    const val METHOD_GET_BUNDLE = "get_bundle"
    const val METHOD_ACK = "ack"

    // Ключи запросов и ответов (Bundle провайдера и словари платформенного канала).
    const val KEY_OK = "ok"
    const val KEY_ERROR = "error"
    const val KEY_PROTO = "proto"
    const val KEY_SCHEMA = "schema"
    const val KEY_BRIDGE_VERSION = "bridge_version"
    const val KEY_HAS_BUNDLE = "has_bundle"
    const val KEY_MIGRATED = "migrated"
    const val KEY_JSON = "json"
    const val KEY_IMPORTED_PROFILES = "imported_profiles"
    const val KEY_NEW_VERSION = "new_version"
    const val KEY_CORE_STOPPED = "core_stopped"
    const val KEY_STATE = "state"

    /** Платформенный канал внутри приложения (Dart ↔ Kotlin). */
    const val CHANNEL = "com.hiddify.app/migration"

    // Методы канала в НОВОМ приложении (Kotlin звонит мосту, Dart получает готовый ответ).
    const val CH_PEER_STATUS = "peer_status"
    const val CH_PEER_HELLO = "peer_hello"
    const val CH_PEER_GET_BUNDLE = "peer_get_bundle"
    const val CH_PEER_ACK = "peer_ack"

    // Методы канала в МОСТЕ.
    const val CH_PUBLISH_BUNDLE = "publish_bundle"
    const val CH_MIGRATION_STATE = "migration_state"
    const val CH_TOMBSTONE_RELEASE = "tombstone_release"
}

/** Пределы. Нарушение — пакет отвергается целиком (мост такого не производит). */
object MigrationLimits {
    /** Длина всего JSON в единицах UTF-16 (как String.length в Kotlin и Dart). Ответ идёт через Binder (общий предел ~1 МБ). */
    const val MAX_BUNDLE_CHARS = 200_000
    const val MAX_PROFILES = 20
    const val MAX_PROFILE_NAME = 200
    const val MAX_URL = 2048
    const val MAX_PREFS = 100
    const val MAX_PREF_KEY = 100
    const val MAX_PREF_STRING = 2048
    const val MAX_PACKAGE_LIST = 1000
    const val MAX_PACKAGE_NAME = 255
    const val MAX_VERSION = 64
}

/** Коды ошибок. Строки одинаковы в Kotlin и Dart и в именах эталонных файлов `invalid/<код>--<случай>.json`. */
object MigrationErrors {
    // Разбор пакета передачи.
    const val BAD_JSON = "bad_json"
    const val TOO_LARGE = "too_large"
    const val BAD_SCHEMA = "bad_schema"
    const val UNSUPPORTED_SCHEMA = "unsupported_schema"
    const val BAD_BRIDGE = "bad_bridge"
    const val BAD_PROFILES = "bad_profiles"
    const val TOO_MANY_PROFILES = "too_many_profiles"
    const val BAD_PROFILE_URL = "bad_profile_url"
    const val MULTIPLE_ACTIVE = "multiple_active"
    const val BAD_IDENTITY = "bad_identity"
    const val BAD_PREFS = "bad_prefs"
    const val BAD_PER_APP = "bad_per_app"
    const val BAD_SKIPPED = "bad_skipped"

    // Ответ провайдера моста (ok:false).
    const val BAD_METHOD = "bad_method"
    const val BAD_ARGUMENTS = "bad_arguments"
    const val NO_BUNDLE = "no_bundle"
    const val BUNDLE_UNAVAILABLE = "bundle_unavailable"
    const val INTERNAL = "internal"

    // Сторона нового приложения.
    const val PEER_NOT_INSTALLED = "peer_not_installed"
    const val PEER_UNTRUSTED = "peer_untrusted"
    const val PEER_TOO_OLD = "peer_too_old"
    const val DENIED = "denied"
    const val TIMEOUT = "timeout"
    const val UNAVAILABLE = "unavailable"
    const val PROTO_MISMATCH = "proto_mismatch"
    const val BAD_REPLY = "bad_reply"

    /** Коды разбора пакета (для проверок и тестов). */
    val BUNDLE: Set<String> = setOf(
        BAD_JSON, TOO_LARGE, BAD_SCHEMA, UNSUPPORTED_SCHEMA, BAD_BRIDGE, BAD_PROFILES, TOO_MANY_PROFILES,
        BAD_PROFILE_URL, MULTIPLE_ACTIVE, BAD_IDENTITY, BAD_PREFS, BAD_PER_APP, BAD_SKIPPED,
    )
}
