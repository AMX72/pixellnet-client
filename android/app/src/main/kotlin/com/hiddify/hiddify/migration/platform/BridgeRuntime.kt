package com.hiddify.hiddify.migration.platform

import android.content.Context
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import com.hiddify.hiddify.BuildConfig
import com.hiddify.hiddify.bg.BoxService
import com.hiddify.hiddify.bg.policy.ServiceSource
import com.hiddify.hiddify.migration.BridgeFiles
import com.hiddify.hiddify.migration.BridgeMigrationBackend
import com.hiddify.hiddify.migration.BridgeState
import com.hiddify.hiddify.migration.BridgeStateStorage
import com.hiddify.hiddify.migration.BridgeStoredState
import com.hiddify.hiddify.migration.BundleFile
import com.hiddify.hiddify.migration.CoreStopper
import com.hiddify.hiddify.migration.FallbackSource
import com.hiddify.hiddify.migration.MigrationBackend
import com.hiddify.hiddify.migration.ProcessExit
import java.io.File
import java.io.IOException

/**
 * T-027, шаг 3 (А2.7) — склейка чистой логики моста с Android. Здесь нет решений, только подстановка системы:
 * настройки `pixellnet_native`, каталог `noBackupFilesDir`, PackageManager, широковещательное сообщение службе.
 * На устройстве проверяется на шаге 7 (тесты 4, 7, 9, 12, 14, 15 проекта переезда).
 *
 * Мост — это режим сборки `pixellnet_mode=bridge` (BuildConfig.PIXELLNET_MODE). В новом приложении всё это выключено:
 * [isBridgeMode] false, «надгробия» нет, провайдер в манифесте отключён.
 */
object BridgeRuntime {
    private const val TAG = "PixellnetBridge"

    fun isBridgeMode(): Boolean = BuildConfig.PIXELLNET_MODE == "bridge"

    private fun nativePrefs(ctx: Context): SharedPreferences =
        ctx.applicationContext.getSharedPreferences(BridgeFiles.PREFS_NAME, Context.MODE_PRIVATE)

    fun state(ctx: Context): BridgeState = BridgeState(PrefsBridgeStateStorage(nativePrefs(ctx)))

    /** `noBackupFilesDir/migration/bundle.json`; ожидаемый `bridge.package` — собственный applicationId (у пары β — с суффиксом). */
    fun bundleFile(ctx: Context): BundleFile =
        BundleFile(File(ctx.applicationContext.noBackupFilesDir, BridgeFiles.DIR), ctx.applicationContext.packageName)

    /** Второе приложение пары стоит и видно (нужен `<queries>`). Любая ошибка — «нет». */
    @Suppress("DEPRECATION")
    fun peerInstalled(ctx: Context): Boolean = try {
        ctx.applicationContext.packageManager.getPackageInfo(BuildConfig.PEER_APP_ID, 0)
        true
    } catch (e: Exception) {
        false
    }

    /**
     * Мост сейчас «надгробие»: службу не запускать, ссылки пересылать, показывать один экран. Страховка от собственной
     * ошибки: если что-то не прочиталось — «не надгробие» (мост работает, как раньше), а не «связи нет».
     */
    fun isTombstone(ctx: Context): Boolean {
        if (!isBridgeMode()) return false
        return try {
            state(ctx).isTombstone(peerInstalled(ctx))
        } catch (e: Exception) {
            Log.w(TAG, "tombstone check failed: ${e.javaClass.simpleName}")
            false
        }
    }

    fun backend(ctx: Context): MigrationBackend {
        val app = ctx.applicationContext
        return BridgeMigrationBackend(
            bridgeVersion = BuildConfig.VERSION_NAME,
            ownPackage = app.packageName,
            peerPackage = BuildConfig.PEER_APP_ID,
            bundleFile = bundleFile(app),
            fallback = AndroidFallbackSource(app),
            state = state(app),
            core = ServiceCoreStopper(),
            exit = MainLooperExit(),
        )
    }
}

/** `pixellnet_native`: `migrated_to`, `migrated_at`, `tombstone_released`. Запись синхронная (commit): процесс скоро завершится. */
class PrefsBridgeStateStorage(private val prefs: SharedPreferences) : BridgeStateStorage {
    override fun read(): BridgeStoredState = BridgeStoredState(
        migratedTo = prefs.getString(BridgeFiles.KEY_MIGRATED_TO, null),
        migratedAtMs = prefs.getLong(BridgeFiles.KEY_MIGRATED_AT, 0L),
        tombstoneReleased = prefs.getBoolean(BridgeFiles.KEY_TOMBSTONE_RELEASED, false),
    )

    override fun write(state: BridgeStoredState) {
        val e = prefs.edit()
        if (state.migratedTo == null) e.remove(BridgeFiles.KEY_MIGRATED_TO) else e.putString(BridgeFiles.KEY_MIGRATED_TO, state.migratedTo)
        e.putLong(BridgeFiles.KEY_MIGRATED_AT, state.migratedAtMs)
        e.putBoolean(BridgeFiles.KEY_TOMBSTONE_RELEASED, state.tombstoneReleased)
        if (!e.commit()) throw IOException("pixellnet_native: commit failed")
    }
}

/** Запасной слой: `FlutterSharedPreferences` и `ANDROID_ID` (как `getAndroidId` в PlatformSettingsHandler). */
class AndroidFallbackSource(private val ctx: Context) : FallbackSource {
    override fun flutterPrefs(): Map<String, Any?> =
        ctx.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE).all

    override fun androidId(): String? = try {
        Settings.Secure.getString(ctx.contentResolver, Settings.Secure.ANDROID_ID)
    } catch (e: Exception) {
        null
    }
}

/** Остановка связи: то же широковещательное сообщение, что у кнопки «Отключить» (BoxService.stop → служба закрывает ядро). */
class ServiceCoreStopper : CoreStopper {
    override fun stopCore(): Boolean {
        BoxService.stop(ServiceSource.MIGRATION)
        return true
    }
}

/** Завершение процесса уже ПОСЛЕ ответа на `ack` (ответ уходит по Binder сразу, таймер срабатывает на главном потоке позже). */
class MainLooperExit : ProcessExit {
    override fun scheduleExit(delayMs: Long) {
        Handler(Looper.getMainLooper()).postDelayed({ android.os.Process.killProcess(android.os.Process.myPid()) }, delayMs)
    }
}
