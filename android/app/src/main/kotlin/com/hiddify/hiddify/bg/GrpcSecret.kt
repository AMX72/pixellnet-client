package com.hiddify.hiddify.bg

import java.io.IOException
import java.security.SecureRandom

// T-027, Б-1, шаг 2 — пароль внутреннего входа ядра (gRPC на 127.0.0.1) на Android.
//
// Ядро Android (hiddify-core-pixellnet.patch, v2/grpcguard) в режимах 3 и 4 не поднимается без пароля длиной не меньше 32 знаков
// и отвечает на каждый вызов только с этим паролем в заголовке `x-hiddify-secret`. Пароль создаёт и хранит ЭТОТ файл: 32 случайных
// байта на установку, в виде 64 шестнадцатеричных знаков, в `pixellnet_native` (внутренняя память приложения; allowBackup=false).
//
// Кто читает: служба (BoxService → Mobile.setup), обработчик канала (MethodHandler: setup и `get_grpc_secret` для окна), клиент
// службы к ядру (GrpcClientProvider). Служба и окно живут в одном процессе; служба, поднятая системой без окна, читает и создаёт
// пароль сама, поэтому пароль хранит Kotlin, а Dart только получает.
//
// Чистый Kotlin без `android.*` — файл компилирует и приложение, и android/contract-tests (GrpcSecretTest). Склейка с
// SharedPreferences — GrpcSecretPlatform.kt.
//
// Значение пароля НИГДЕ не пишем в журнал и не кладём в тексты ошибок.

/** Имена, общие для Kotlin и Dart (lib/hiddifycore/core_interface/core_auth.dart сверяется тестом GrpcSecretWiringTest). */
object GrpcSecretNames {
    /** Заголовок gRPC, в котором ядро ждёт пароль (v2/grpcguard.SecretHeader). */
    const val HEADER = "x-hiddify-secret"

    /** Ключ в `pixellnet_native`. Не переносится в новое приложение (MigrationPrefs.never): у моста и нового пароли разные. */
    const val PREF_KEY = "grpc_secret_v1"

    /** Имя метода канала `com.hiddify.app/method`, которым окно получает пароль. */
    const val METHOD = "get_grpc_secret"

    /** Сколько случайных байт; знаков в записи вдвое больше (ядру нужно не меньше 32 знаков). */
    const val BYTES = 32
    const val LENGTH = BYTES * 2
}

/** Где пароль лежит. */
interface GrpcSecretStorage {
    /** Что записано; `null`, если ничего нет или значение не строка. */
    fun read(): String?

    /** Запись СИНХРОННАЯ (commit): служба может подняться раньше окна и сразу отдать пароль ядру. `false` — не записалось. */
    fun write(value: String): Boolean
}

class GrpcSecretStore(
    private val storage: GrpcSecretStorage,
    private val random: SecureRandom = SecureRandom(),
) {
    private var cached: String? = null

    /**
     * Пароль. Первый раз (или если записанное испорчено — не 64 знака `0-9a-f`) создаёт новый и записывает ДО того,
     * как отдать: пароль, которого нет на диске, после перезапуска процесса не совпал бы с тем, что помнит окно.
     * Не записалось — [IOException] без значения, в памяти ничего не остаётся.
     *
     * `@Synchronized`: служба и окно в одном процессе могут прийти одновременно при первом запуске — значение одно.
     */
    @Synchronized
    fun get(): String {
        cached?.let { return it }
        val stored = storage.read()
        if (stored != null && isValid(stored)) {
            cached = stored
            return stored
        }
        val fresh = generate()
        if (!storage.write(fresh)) throw IOException("grpc secret could not be saved")
        cached = fresh
        return fresh
    }

    private fun generate(): String {
        val bytes = ByteArray(GrpcSecretNames.BYTES)
        random.nextBytes(bytes)
        val out = StringBuilder(GrpcSecretNames.LENGTH)
        for (b in bytes) {
            val v = b.toInt() and 0xff
            out.append(HEX[v ushr 4]).append(HEX[v and 0x0f])
        }
        return out.toString()
    }

    companion object {
        private const val HEX = "0123456789abcdef"

        /** Ровно 64 знака `0-9a-f`. */
        fun isValid(value: String): Boolean {
            if (value.length != GrpcSecretNames.LENGTH) return false
            for (c in value) if (!((c in '0'..'9') || (c in 'a'..'f'))) return false
            return true
        }
    }
}
