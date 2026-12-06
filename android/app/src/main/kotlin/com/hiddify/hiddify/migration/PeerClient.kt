package com.hiddify.hiddify.migration

import java.util.concurrent.ExecutionException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

// T-027, шаг 4 — сторона НОВОГО приложения: звонки мосту (docs/kontrakt-perenosa.md, разделы 2, 4, 5, 6.3).
// Чистая логика без android.*: проверяется обычным JUnit. Система приходит через PeerSource (PackageManager) и
// ProviderCaller (ContentResolver.call), оба — тонкие адаптеры в migration/platform/.

/** Звонок провайдеру моста. Сбой — исключением: `SecurityException` значит «мост не принял наш отпечаток». */
interface ProviderCaller {
    /** Ответ провайдера как словарь; null — провайдер ничего не вернул. Вызывается НЕ на главном потоке. */
    fun call(method: String, extras: Map<String, Any?>): Map<String, Any?>?
}

/**
 * Звонки мосту для четырёх методов канала `peer_*`. Каждый метод возвращает словарь ответа договора §4:
 * `ok:true` + поля или `ok:false` + `error`. Исключений наружу не бросает.
 *
 * Перед КАЖДЫМ звонком проверяется мост (PeerVerifier.checkPeer): пакет стоит, подпись = зашитой, провайдер принадлежит
 * именно ему. Не `trusted` — звонка нет. Таймауты: hello 10 с, get_bundle 15 с, ack 10 с (§6.3); повторы — на стороне Dart.
 */
class PeerClient(
    private val verifier: PeerVerifier,
    private val source: PeerSource,
    private val caller: ProviderCaller,
    /** versionName моста по данным системы (для подсказок); null — не знаем. */
    private val bridgeVersionOf: (String) -> String? = { null },
    /** Подпись значка моста так, как её показывает телефон (`getApplicationLabel`, язык телефона); null — не прочиталась. */
    private val bridgeLabelOf: (String) -> String? = { null },
    private val helloTimeoutMs: Long = 10_000,
    private val getBundleTimeoutMs: Long = 15_000,
    private val ackTimeoutMs: Long = 10_000,
    private val executor: ExecutorService = Executors.newCachedThreadPool { r -> Thread(r, "migration-peer").apply { isDaemon = true } },
) {
    /** `peer_status`: локальная проверка, без звонка. */
    fun status(): Map<String, Any?> {
        val state = verifier.checkPeer(source)
        val out = linkedMapOf<String, Any?>(
            MigrationContract.KEY_OK to true,
            MigrationContract.KEY_STATE to state.wire,
            // Пакет моста (у пары β — с суффиксом): Dart сверяет с ним `bridge.package` в пакете.
            KEY_PEER_PACKAGE to verifier.expectedPackage,
        )
        if (state != PeerState.NOT_INSTALLED) {
            val v = bridgeVersionOf(verifier.expectedPackage)
            if (v != null && MigrationRules.isVersion(v)) out[MigrationContract.KEY_BRIDGE_VERSION] = v
            cleanLabel(bridgeLabelOf(verifier.expectedPackage))?.let { out[KEY_PEER_LABEL] = it }
        }
        return out
    }

    /** `peer_hello`. [proto] — что прислал Dart; ответ проверяет Dart (`MigrationHello.fromReply`). */
    fun hello(proto: Any?): Map<String, Any?> {
        untrusted()?.let { return it }
        val p = proto as? Int ?: return err(MigrationErrors.BAD_ARGUMENTS)
        if (p < 1) return err(MigrationErrors.BAD_ARGUMENTS)
        return callProvider(MigrationContract.METHOD_HELLO, mapOf(MigrationContract.KEY_PROTO to p), helloTimeoutMs)
    }

    /**
     * `peer_get_bundle`. Полученную строку разбирает СВОЯ модель (`MigrationBundle.parse`, пакет моста — из сборки);
     * не разобралась — отдаём код разбора, Dart её не видит. Разобралась — строка уходит как есть.
     */
    fun getBundle(): Map<String, Any?> {
        untrusted()?.let { return it }
        val reply = callProvider(MigrationContract.METHOD_GET_BUNDLE, emptyMap(), getBundleTimeoutMs)
        if (reply[MigrationContract.KEY_OK] != true) return reply
        val json = reply[MigrationContract.KEY_JSON] as? String ?: return err(MigrationErrors.BAD_REPLY)
        // R-2: вложенность — до разбора (у настоящего пакета 3 уровня); Error разбора (стек, память) не должен убить поток канала.
        if (jsonDepth(json) > MAX_JSON_DEPTH) return err(MigrationErrors.BAD_JSON)
        return try {
            MigrationBundle.parse(json, verifier.expectedPackage)
            linkedMapOf(MigrationContract.KEY_OK to true, MigrationContract.KEY_JSON to json)
        } catch (e: MigrationBundleException) {
            err(e.code)
        } catch (e: StackOverflowError) {
            err(MigrationErrors.BAD_JSON)
        } catch (e: OutOfMemoryError) {
            err(MigrationErrors.TOO_LARGE)
        }
    }

    /** `peer_ack`: «получил и применил». Присылать только после записи у себя. */
    fun ack(importedProfiles: Any?, newVersion: Any?): Map<String, Any?> {
        untrusted()?.let { return it }
        val n = importedProfiles as? Int ?: return err(MigrationErrors.BAD_ARGUMENTS)
        val v = newVersion as? String ?: return err(MigrationErrors.BAD_ARGUMENTS)
        if (n < 0 || n > MigrationLimits.MAX_PROFILES || !MigrationRules.isVersion(v)) return err(MigrationErrors.BAD_ARGUMENTS)
        return callProvider(
            MigrationContract.METHOD_ACK,
            mapOf(MigrationContract.KEY_IMPORTED_PROFILES to n, MigrationContract.KEY_NEW_VERSION to v),
            ackTimeoutMs,
        )
    }

    // ------------------------------------------------------------------------------------------------ внутреннее

    /** Не `trusted` — готовый ответ-отказ; иначе null. */
    private fun untrusted(): Map<String, Any?>? = when (verifier.checkPeer(source)) {
        PeerState.TRUSTED -> null
        PeerState.NOT_INSTALLED -> err(MigrationErrors.PEER_NOT_INSTALLED)
        PeerState.NO_PROVIDER -> err(MigrationErrors.PEER_TOO_OLD)
        PeerState.UNTRUSTED -> err(MigrationErrors.PEER_UNTRUSTED)
    }

    private fun callProvider(method: String, extras: Map<String, Any?>, timeoutMs: Long): Map<String, Any?> {
        val task = executor.submit<Map<String, Any?>?> { caller.call(method, extras) }
        val reply = try {
            task.get(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (e: TimeoutException) {
            task.cancel(true)
            return err(MigrationErrors.TIMEOUT)
        } catch (e: ExecutionException) {
            // Текст исключения в ответ не идёт: в нём могут быть данные. SecurityException — мост не принял нас.
            return if (e.cause is SecurityException) err(MigrationErrors.DENIED) else err(MigrationErrors.UNAVAILABLE)
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            return err(MigrationErrors.UNAVAILABLE)
        } catch (e: Exception) {
            return err(MigrationErrors.UNAVAILABLE)
        }
        if (reply == null) return err(MigrationErrors.UNAVAILABLE)
        val ok = reply[MigrationContract.KEY_OK] as? Boolean ?: return err(MigrationErrors.BAD_REPLY)
        if (ok) return reply
        val code = reply[MigrationContract.KEY_ERROR] as? String
        return err(if (code != null && ERROR_CODE.matches(code)) code else MigrationErrors.BAD_REPLY)
    }

    private fun err(code: String): Map<String, Any?> =
        linkedMapOf(MigrationContract.KEY_OK to false, MigrationContract.KEY_ERROR to code)

    companion object {
        /** Пакет моста в ответе `peer_status` (не часть договора провода; нужен Dart для проверки `bridge.package`). */
        const val KEY_PEER_PACKAGE = "peer_package"

        /** Допустимая вложенность пакета (R-2): корень → `per_app` → список = 3; с запасом. */
        const val MAX_JSON_DEPTH = 8

        /** Глубина вложенности `{}`/`[]` вне строк; один проход, без рекурсии. */
        fun jsonDepth(text: String): Int {
            var depth = 0
            var max = 0
            var inString = false
            var escaped = false
            for (c in text) {
                if (inString) {
                    if (escaped) escaped = false else if (c == '\\') escaped = true else if (c == '"') inString = false
                    continue
                }
                when (c) {
                    '"' -> inString = true
                    '{', '[' -> { depth++; if (depth > max) max = depth }
                    '}', ']' -> depth--
                    else -> Unit
                }
            }
            return max
        }

        /** Подпись значка моста в ответе `peer_status` (для текстов `$oldName`). */
        const val KEY_PEER_LABEL = "peer_label"

        /** Подпись из системы идёт в текст на экране: непустая, до 64 знаков, без управляющих знаков; иначе её нет. */
        fun cleanLabel(raw: String?): String? {
            val t = raw?.trim() ?: return null
            if (t.isEmpty() || t.length > 64 || t.any { it.isISOControl() }) return null
            return t
        }

        /** Код ошибки от моста: как в Dart (`_remoteCode`). */
        private val ERROR_CODE = Regex("^[a-z][a-z0-9_]{0,39}$")
    }
}
