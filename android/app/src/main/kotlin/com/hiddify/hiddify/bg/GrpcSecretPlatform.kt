package com.hiddify.hiddify.bg

import android.content.Context
import android.content.SharedPreferences
import com.hiddify.hiddify.Application
import com.hiddify.hiddify.migration.BridgeFiles

// T-027, Б-1, шаг 2 — склейка пароля внутреннего входа ядра с Android. Логика (создание, проверка, память) — GrpcSecret.kt
// (чистый Kotlin, его гоняет GrpcSecretTest); здесь только SharedPreferences `pixellnet_native`.

/** `pixellnet_native`, ключ [GrpcSecretNames.PREF_KEY]. Запись — `commit()`, не `apply()`. */
class PrefsGrpcSecretStorage(private val prefs: SharedPreferences) : GrpcSecretStorage {
    override fun read(): String? =
        try {
            prefs.getString(GrpcSecretNames.PREF_KEY, null)
        } catch (e: ClassCastException) {
            null // под этим ключом лежит не строка — считаем, что пароля нет: ниже его создадут заново
        }

    override fun write(value: String): Boolean = prefs.edit().putString(GrpcSecretNames.PREF_KEY, value).commit()
}

/**
 * Пароль внутреннего входа ядра: `GrpcSecret.get()`. Один на процесс (служба и окно — один процесс). Служба, поднятая
 * системой без окна, читает и создаёт его сама. Не получилось — исключение без значения (вызывающий не пишет его в журнал).
 */
object GrpcSecret {
    private val store: GrpcSecretStore by lazy {
        val prefs = Application.application.applicationContext
            .getSharedPreferences(BridgeFiles.PREFS_NAME, Context.MODE_PRIVATE)
        GrpcSecretStore(PrefsGrpcSecretStorage(prefs))
    }

    fun get(): String = store.get()
}
