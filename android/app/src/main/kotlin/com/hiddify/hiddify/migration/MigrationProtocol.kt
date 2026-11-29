package com.hiddify.hiddify.migration

/**
 * Что нужно диспетчеру от моста (docs/kontrakt-perenosa.md, раздел 4). Реализует MigrationProvider (шаг 3, А2.7).
 * Любой метод может бросить исключение — тогда ответ `internal` без подробностей.
 */
interface MigrationBackend {
    /** versionName моста (`0.1.106`). */
    val bridgeVersion: String

    /** Текст пакета передачи, как он лежит у моста (noBackupFilesDir/migration/bundle.json); null — файла нет. */
    fun readBundleText(): String?

    /** Мост уже перешёл в режим «надгробие» (в `pixellnet_native` есть `migrated_to`). */
    fun isMigrated(): Boolean

    /**
     * Принять `ack`: записать `migrated_to`/`migrated_at`, остановить связь и ядро, запланировать завершение процесса через ~0,5 с
     * (ПОСЛЕ ответа). Повтор безопасен. Возвращает, остановлено ли ядро (или оно и не работало).
     */
    fun onAck(importedProfiles: Int, newVersion: String): Boolean
}

/**
 * Чистая логика провайдера моста: метод + аргументы → ответ-словарь. Никакого Android: `Bundle` ↔ `Map` переводит провайдер.
 *
 * ВАЖНО: вызывать только ПОСЛЕ проверки вызывающего (PeerVerifier.checkCaller). Диспетчер сам вызывающего не проверяет.
 *
 * Гарантии:
 *  - отдаётся не сырой файл, а каноническая запись того, что разобрала собственная модель (лишние поля файла наружу не уходят);
 *  - неразобранный или пустой пакет не отдаётся;
 *  - ошибки — словарём `ok:false` + `error`; значения и подробности в ответ не попадают.
 */
class MigrationDispatcher(
    private val backend: MigrationBackend,
    /** Пакет самого моста (его applicationId): `bridge.package` в пакете обязан быть таким же. null — не проверять (тесты). */
    private val ownPackage: String? = null,
) {
    fun handle(method: String, extras: Map<String, Any?>): Map<String, Any?> {
        return try {
            when (method) {
                MigrationContract.METHOD_HELLO -> hello(extras)
                MigrationContract.METHOD_GET_BUNDLE -> getBundle()
                MigrationContract.METHOD_ACK -> ack(extras)
                else -> err(MigrationErrors.BAD_METHOD)
            }
        } catch (e: Exception) {
            err(MigrationErrors.INTERNAL)
        }
    }

    private fun hello(extras: Map<String, Any?>): Map<String, Any?> {
        val requested = extras[MigrationContract.KEY_PROTO].asIntOrNull()
        if (requested == null || requested < 1) return err(MigrationErrors.BAD_ARGUMENTS)
        if (!MigrationRules.isVersion(backend.bridgeVersion)) return err(MigrationErrors.INTERNAL)
        val bundle = loadBundle()
        return linkedMapOf(
            MigrationContract.KEY_OK to true,
            // Клиент называет свою наибольшую версию вызовов, мост отвечает наибольшей общей (сейчас единственная — 1).
            MigrationContract.KEY_PROTO to minOf(requested, MigrationContract.PROTO),
            MigrationContract.KEY_SCHEMA to MigrationContract.SCHEMA,
            MigrationContract.KEY_BRIDGE_VERSION to backend.bridgeVersion,
            MigrationContract.KEY_HAS_BUNDLE to (bundle?.hasContent == true),
            MigrationContract.KEY_MIGRATED to backend.isMigrated(),
        )
    }

    private fun getBundle(): Map<String, Any?> {
        val text = backend.readBundleText() ?: return err(MigrationErrors.NO_BUNDLE)
        val bundle = try {
            MigrationBundle.parse(text, ownPackage)
        } catch (e: MigrationBundleException) {
            return err(MigrationErrors.BUNDLE_UNAVAILABLE)
        }
        if (!bundle.hasContent) return err(MigrationErrors.NO_BUNDLE)
        return linkedMapOf(
            MigrationContract.KEY_OK to true,
            MigrationContract.KEY_JSON to bundle.toJsonString(),
        )
    }

    private fun ack(extras: Map<String, Any?>): Map<String, Any?> {
        val imported = extras[MigrationContract.KEY_IMPORTED_PROFILES].asIntOrNull()
        val version = extras[MigrationContract.KEY_NEW_VERSION] as? String
        if (imported == null || imported < 0 || imported > MigrationLimits.MAX_PROFILES) return err(MigrationErrors.BAD_ARGUMENTS)
        if (version == null || !MigrationRules.isVersion(version)) return err(MigrationErrors.BAD_ARGUMENTS)
        val coreStopped = backend.onAck(imported, version)
        return linkedMapOf(
            MigrationContract.KEY_OK to true,
            MigrationContract.KEY_MIGRATED to true,
            MigrationContract.KEY_CORE_STOPPED to coreStopped,
        )
    }

    /** Разобранный пакет или null (нет файла, испорчен, чужая схема). */
    private fun loadBundle(): MigrationBundle? {
        val text = backend.readBundleText() ?: return null
        return try {
            MigrationBundle.parse(text, ownPackage)
        } catch (e: MigrationBundleException) {
            null
        }
    }

    private fun err(code: String): Map<String, Any?> =
        linkedMapOf(MigrationContract.KEY_OK to false, MigrationContract.KEY_ERROR to code)

    /** Целое из Bundle/словаря. Дробные, булевы, строки — не целые. */
    private fun Any?.asIntOrNull(): Int? = when (this) {
        is Int -> this
        is Long -> if (this in Int.MIN_VALUE.toLong()..Int.MAX_VALUE.toLong()) toInt() else null
        is Short -> toInt()
        is Byte -> toInt()
        else -> null
    }
}
