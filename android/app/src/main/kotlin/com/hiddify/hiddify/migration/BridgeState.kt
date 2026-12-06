package com.hiddify.hiddify.migration

// T-027, шаг 3 (А2.7) — что мост помнит о переходе и когда он в режиме «надгробие».
// Чистый Kotlin: хранилище и часы подставляются (в приложении — SharedPreferences `pixellnet_native`, в тестах — память).
// Договор: docs/kontrakt-perenosa.md, раздел 6.2.

/** Имена того, что мост кладёт в настройки `pixellnet_native` и в каталог данных. */
object BridgeFiles {
    /** Каталог внутри `noBackupFilesDir`. */
    const val DIR = "migration"

    /** Пакет передачи: `noBackupFilesDir/migration/bundle.json`. */
    const val BUNDLE = "bundle.json"

    const val PREFS_NAME = "pixellnet_native"
    const val KEY_MIGRATED_TO = "migrated_to"
    const val KEY_MIGRATED_AT = "migrated_at"
    const val KEY_TOMBSTONE_RELEASED = "tombstone_released"

    /** Через сколько после ответа на `ack` мост завершает процесс (договор 6.2, п. 3). */
    const val EXIT_DELAY_MS = 500L
}

/** То, что лежит на диске. `migratedTo` — пакет нового приложения (его назвала система, не вызов). */
data class BridgeStoredState(
    val migratedTo: String? = null,
    val migratedAtMs: Long = 0L,
    val tombstoneReleased: Boolean = false,
)

interface BridgeStateStorage {
    fun read(): BridgeStoredState

    /** Запись СИНХРОННАЯ (commit): через ~0,5 с после ответа на `ack` процесс завершается. Не получилось — исключение. */
    fun write(state: BridgeStoredState)
}

/** Состояние для экрана (Dart `migration_state`). Строки и числа, без секретов. */
data class BridgeStateView(
    val migrated: Boolean,
    val tombstone: Boolean,
    val migratedTo: String?,
    val migratedAtMs: Long,
    val peerInstalled: Boolean,
)

/**
 * «Надгробие» = мост перешёл (`ack` был) И человек не снял его ссылкой «Вернуться в это приложение» И новое приложение
 * ещё стоит. Последнее условие — страховка: если человек удалил новое приложение, мост обязан снова работать
 * (иначе он остался бы с одной малой ссылкой на экране и без связи).
 */
class BridgeState(
    private val storage: BridgeStateStorage,
    private val clock: () -> Long = { System.currentTimeMillis() },
) {
    fun isMigrated(): Boolean = storage.read().migratedTo != null

    fun isTombstone(peerInstalled: Boolean): Boolean {
        val s = storage.read()
        return s.migratedTo != null && !s.tombstoneReleased && peerInstalled
    }

    /**
     * `ack`. Первый раз: пишет пакет и время, надгробие включается. Повтор (идемпотентность, договор 4): ничего не меняет,
     * в том числе не отменяет «Вернуться в это приложение», которое человек уже нажал.
     * [peerPackage] — пакет, который назвала система (BuildConfig.PEER_APP_ID), а не аргумент вызова.
     */
    fun markMigrated(peerPackage: String) {
        val s = storage.read()
        if (s.migratedTo != null) return
        storage.write(BridgeStoredState(migratedTo = peerPackage, migratedAtMs = clock(), tombstoneReleased = false))
    }

    /** «Вернуться в это приложение»: снимает надгробие до удаления. Данные остаются. false — переходить было не к чему. */
    fun release(): Boolean {
        val s = storage.read()
        if (s.migratedTo == null) return false
        if (!s.tombstoneReleased) storage.write(s.copy(tombstoneReleased = true))
        return true
    }

    fun view(peerInstalled: Boolean): BridgeStateView {
        val s = storage.read()
        return BridgeStateView(
            migrated = s.migratedTo != null,
            tombstone = s.migratedTo != null && !s.tombstoneReleased && peerInstalled,
            migratedTo = s.migratedTo,
            migratedAtMs = s.migratedAtMs,
            peerInstalled = peerInstalled,
        )
    }
}

/**
 * Пересылка ссылок `pixellnet://…` (и других схем приложения) новому приложению, пока мост — «надгробие» (проект переезда, 3.3 п. 9).
 * Схемы — те же, что у `<intent-filter>` MainActivity в AndroidManifest.xml (тест сверяет).
 */
object TombstoneLinks {
    val schemes: Set<String> = setOf("pixellnet", "hiddify", "v2ray", "v2rayn", "v2rayng", "clash", "clashmeta", "sing-box")

    private val scheme = Regex("""^([A-Za-z][A-Za-z0-9+.-]*):""")

    fun schemeOf(uri: String?): String? = uri?.let { scheme.find(it)?.groupValues?.get(1)?.lowercase() }

    /** Пересылать, только если мост — надгробие, это ссылка-просмотр и схема наша. Обычные `https://` и остальное — не трогаем. */
    fun shouldForward(tombstone: Boolean, action: String?, dataUri: String?): Boolean {
        if (!tombstone) return false
        if (action != "android.intent.action.VIEW") return false
        return schemeOf(dataUri) in schemes
    }
}
