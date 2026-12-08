package com.hiddify.hiddify.bg.policy

import java.util.concurrent.CancellationException

/**
 * T-027, Б-1, находка Н-1 (мелочи ревью): ответ окну на вызов канала `com.hiddify.app/method` — ровно один, при любом исходе.
 *
 * Раньше обработчики `setup`, `start`, `stop` писались как `result.runCatching { … success(…) }`. Сбой ДО ответа (разбор
 * аргументов: `args["baseDir"] as String`, `Settings.…`, `startService()`) глотал сам `runCatching`: ответа не было, а окно (Dart)
 * ждало `invokeMethod("setup")` вечно. Здесь работа и ответ разделены: сначала [of] выполняет работу и возвращает исход, потом
 * [deliverTo] отдаёт его окну — одним вызовом `success` или одним `error`, никогда обоими и никогда ни одним.
 *
 * Чистый Kotlin, без android.* и io.flutter.*: его компилирует и проект тестов (`android/contract-tests`). Лежит в `bg/policy/`,
 * чтобы не трогать общий список файлов `contract-tests/build.gradle`. Платформенная склейка — `MethodHandler.kt`.
 */

/** Куда уходит ответ. У `MethodChannel.Result` те же две операции; он — класс Android, поэтому здесь узкий вид без него. */
interface ReplySink {
    fun success(value: Any?)
    fun error(code: String, message: String?, details: Any?)
}

sealed class ChannelOutcome {
    /** Работа закончилась, окну уйдёт [value]. */
    data class Done(val value: Any?) : ChannelOutcome()

    /** Работа не удалась: окну уйдёт ошибка с кодом [code] и текстом исключения [message] (без подробностей и без стека). */
    data class Failed(val code: String, val message: String?) : ChannelOutcome()

    /** Единственное место, где окну отвечают: ровно одна из двух операций. */
    fun deliverTo(sink: ReplySink) {
        when (this) {
            is Done -> sink.success(value)
            is Failed -> sink.error(code, message, null)
        }
    }

    companion object {
        /**
         * Выполняет [block]. Любой сбой (в том числе не `Exception`: нет нативной библиотеки — `UnsatisfiedLinkError`) —
         * [Failed] с кодом [failureCode]. Отмену корутины не глотаем: окна, которое ждёт ответ, уже нет.
         *
         * Текст исключения уходит окну как есть; пароль внутреннего входа в нём не бывает (ядро его в ошибках не называет,
         * `bg/GrpcSecret.kt` — тоже), а подробностей и стека окну не отдаём.
         */
        inline fun of(failureCode: String, block: () -> Any?): ChannelOutcome =
            try {
                Done(block())
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                Failed(failureCode, e.message)
            }
    }
}
