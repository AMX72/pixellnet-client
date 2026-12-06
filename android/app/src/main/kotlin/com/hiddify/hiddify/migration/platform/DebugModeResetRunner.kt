package com.hiddify.hiddify.migration.platform

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import com.hiddify.hiddify.migration.BridgeFiles
import com.hiddify.hiddify.migration.DebugModeReset
import com.hiddify.hiddify.migration.KeyValueStore
import java.io.IOException

/**
 * Запуск [DebugModeReset] из `Application.onCreate` (ревью безопасности Р-5). Любая ошибка — в журнал одной строкой без значений и дальше:
 * запуск приложения из-за этого падать не должен (метка не поставится, на следующем запуске повторим).
 */
object DebugModeResetRunner {
    fun run(ctx: Context) {
        try {
            val flutter = ctx.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            val native = ctx.getSharedPreferences(BridgeFiles.PREFS_NAME, Context.MODE_PRIVATE)
            if (DebugModeReset(PrefsStore(flutter), PrefsStore(native)).runOnce()) {
                Log.i("PixellnetBridge", "saved debug_mode erased once")
            }
        } catch (e: Exception) {
            Log.w("PixellnetBridge", "debug_mode reset failed: ${e.javaClass.simpleName}")
        }
    }
}

/** SharedPreferences с синхронной записью (`commit`): процесс может завершиться сразу после запуска. */
private class PrefsStore(private val p: SharedPreferences) : KeyValueStore {
    override fun getBoolean(key: String, default: Boolean): Boolean = try {
        p.getBoolean(key, default)
    } catch (e: ClassCastException) {
        default // значение другого типа не считаем «меткой»
    }

    override fun putBoolean(key: String, value: Boolean) {
        if (!p.edit().putBoolean(key, value).commit()) throw IOException("prefs commit failed")
    }

    override fun remove(key: String) {
        if (!p.edit().remove(key).commit()) throw IOException("prefs commit failed")
    }
}
