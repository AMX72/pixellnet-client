package com.hiddify.hiddify.migration

// T-027, шаг 3 (А2.7) — сторона моста для `MigrationDispatcher`: откуда брать пакет, что делать на `ack`.
// Чистая логика; всё, что трогает систему (остановка связи, завершение процесса, чтение FlutterSharedPreferences),
// приходит через интерфейсы и реализовано в migration/platform/.

/** Остановить связь и ядро моста (на устройстве — широковещательное SERVICE_CLOSE службе; `Mobile.close` делает сама служба). */
interface CoreStopper {
    /** true — остановлено или и не работало. Исключение вызывающий переводит в «не удалось». */
    fun stopCore(): Boolean
}

/** Завершить процесс моста через [delayMs] — уже ПОСЛЕ того, как ответ на `ack` ушёл новому приложению. */
interface ProcessExit {
    fun scheduleExit(delayMs: Long)
}

/** Что нужно запасному слою, пока нет `bundle.json` (FlutterSharedPreferences и ANDROID_ID). */
interface FallbackSource {
    fun flutterPrefs(): Map<String, Any?>
    fun androidId(): String?
}

/**
 * Мост отвечает новому приложению: договор, разделы 4 и 6.2.
 *
 * `ack`: сначала запись «перешёл» (если запись не удалась — исключение, диспетчер ответит `internal`, новое приложение
 * повторит), потом остановка ядра (по возможности), потом отложенное завершение процесса — даже если остановка не вышла.
 */
class BridgeMigrationBackend(
    override val bridgeVersion: String,
    private val ownPackage: String,
    private val peerPackage: String,
    private val bundleFile: BundleFile,
    private val fallback: FallbackSource?,
    private val state: BridgeState,
    private val core: CoreStopper,
    private val exit: ProcessExit,
) : MigrationBackend {

    /** Файл есть — отдаём его текст (разберёт диспетчер); файла нет — минимум из FlutterSharedPreferences. Битый файл запасным слоем не подменяем. */
    override fun readBundleText(): String? = bundleFile.readText() ?: fallbackText()

    override fun isMigrated(): Boolean = state.isMigrated()

    override fun onAck(importedProfiles: Int, newVersion: String): Boolean {
        state.markMigrated(peerPackage)
        val stopped = try {
            core.stopCore()
        } catch (e: Throwable) {
            false
        }
        exit.scheduleExit(BridgeFiles.EXIT_DELAY_MS)
        return stopped
    }

    private fun fallbackText(): String? {
        val src = fallback ?: return null
        return try {
            BundleFallback.build(src.flutterPrefs(), ownPackage, bridgeVersion, src.androidId())?.toJsonString()
        } catch (e: Exception) {
            null
        }
    }
}
