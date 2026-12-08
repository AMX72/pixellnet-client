package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.util.concurrent.CancellationException

/**
 * T-027, Б-1, находка Н-1 (мелочи ревью): на каждый вызов канала `com.hiddify.app/method` окно получает РОВНО ОДИН ответ — при любом
 * исходе работы. Раньше `result.runCatching { … success(…) }` глотал сбой до ответа (разбор аргументов, `startService()`), и окно
 * (Dart) висело на `invokeMethod`. Здесь — настоящий код `bg/policy/ChannelReply.kt` (его же компилирует приложение) и записывающий
 * «получатель» вместо `MethodChannel.Result`. Проводка в `MethodHandler.kt` — `bg/MethodHandlerReplyTest`.
 */
class ChannelReplyTest {
    /** Записывает каждый вызов: так видно и «ни одного ответа», и «два ответа». */
    private class Recorder : ReplySink {
        val calls = mutableListOf<String>()
        override fun success(value: Any?) {
            calls += "success($value)"
        }

        override fun error(code: String, message: String?, details: Any?) {
            calls += "error($code,$message,$details)"
        }
    }

    private fun answer(code: String = "setup_failed", block: () -> Any?): List<String> {
        val sink = Recorder()
        ChannelOutcome.of(code, block).deliverTo(sink)
        return sink.calls
    }

    @Test
    fun `work that finishes answers success once, with its value`() {
        assertEquals(listOf("success()"), answer { "" })
        assertEquals(listOf("success(true)"), answer { true })
    }

    @Test
    fun `work that throws answers one error with the code and the exception text, and no success`() {
        assertEquals(listOf("error(setup_failed,port 17078 is already in use,null)"), answer { throw IllegalStateException("port 17078 is already in use") })
    }

    @Test
    fun `a failure before the first line of work - argument parsing - is answered too`() {
        // именно так падал `setup`: `args["baseDir"] as String` при отсутствующем ключе
        val args: Map<*, *> = mapOf("workingDir" to "w")
        val calls = answer("setup_failed") {
            @Suppress("UNUSED_VARIABLE") val baseDir = args["baseDir"] as String
            "never"
        }
        assertEquals(1, calls.size, calls.toString())
        assertTrue(calls.single().startsWith("error(setup_failed,"), calls.toString())
        // и неверный тип: `args["mode"] as Int` при строке
        val wrongType: Map<*, *> = mapOf("mode" to "3")
        val second = answer("setup_failed") { wrongType["mode"] as Int }
        assertEquals(1, second.size)
        assertTrue(second.single().startsWith("error(setup_failed,"), second.toString())
    }

    @Test
    fun `an Error, not only an Exception, is answered - a missing native library must not hang the window`() {
        assertEquals(listOf("error(setup_failed,no libgojni,null)"), answer { throw UnsatisfiedLinkError("no libgojni") })
    }

    @Test
    fun `the code is the caller's own - setup, start and stop answer with different codes`() {
        assertEquals("error(start_failed,x,null)", answer("start_failed") { throw RuntimeException("x") }.single())
        assertEquals("error(stop_failed,x,null)", answer("stop_failed") { throw RuntimeException("x") }.single())
    }

    @Test
    fun `an exception without a message gives an error with a null message, still one answer`() {
        assertEquals(listOf("error(setup_failed,null,null)"), answer { throw RuntimeException() })
    }

    @Test
    fun `details are never passed to the window - no stack, no cause`() {
        val outcome = ChannelOutcome.of("setup_failed") { throw RuntimeException("outer", IllegalStateException("inner")) }
        assertTrue(outcome is ChannelOutcome.Failed)
        val sink = object : ReplySink {
            var details: Any? = "unset"
            override fun success(value: Any?) = Unit
            override fun error(code: String, message: String?, details: Any?) {
                this.details = details
            }
        }
        outcome.deliverTo(sink)
        assertEquals(null, sink.details)
        assertEquals("outer", (outcome as ChannelOutcome.Failed).message)
    }

    @Test
    fun `cancellation of the coroutine is not swallowed - nobody waits for the answer any more`() {
        assertThrows(CancellationException::class.java) { ChannelOutcome.of("setup_failed") { throw CancellationException("job cancelled") } }
    }

    @Test
    fun `deliverTo asks the sink exactly once for either outcome`() {
        for (outcome in listOf<ChannelOutcome>(ChannelOutcome.Done("v"), ChannelOutcome.Failed("c", "m"))) {
            val sink = Recorder()
            outcome.deliverTo(sink)
            assertEquals(1, sink.calls.size, outcome.toString())
        }
    }

    @Test
    fun `success and error are never both sent`() {
        for (block in listOf<() -> Any?>({ "" }, { throw RuntimeException("x") })) {
            val calls = answer(block = block)
            assertFalse(calls.any { it.startsWith("success") } && calls.any { it.startsWith("error") }, calls.toString())
            assertEquals(1, calls.size)
        }
    }

    @Test
    fun `a value that is not text passes through unchanged - the server public key is bytes`() {
        val key = byteArrayOf(1, 2, 3)
        val got = ChannelOutcome.of("get_grpc_server_public_key_failed") { key }
        assertTrue(got is ChannelOutcome.Done)
        assertTrue((got as ChannelOutcome.Done).value === key)
    }
}
