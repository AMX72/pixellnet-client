package com.hiddify.hiddify.bg

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.IOException
import java.security.SecureRandom
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * T-027, Б-1, шаг 2: пароль внутреннего входа ядра (bg/GrpcSecret.kt, чистый Kotlin — тот же файл, что в приложении).
 * Ядро не поднимается без пароля из 32+ знаков (v2/grpcguard), поэтому здесь проверяется то, что делает пароль пригодным:
 * 64 знака `0-9a-f`, одно значение на установку, запись на диск ДО выдачи, один пароль при одновременном первом запуске
 * службы и окна, испорченное записанное значение пересоздаётся, при отказе записи значение не выдаётся и не светится в ошибке.
 */
class GrpcSecretTest {
    private class MemoryStorage(
        var value: String? = null,
        private val commitWorks: Boolean = true,
        private val slowWriteMs: Long = 0,
    ) : GrpcSecretStorage {
        val writes = AtomicInteger()

        override fun read(): String? = value

        override fun write(value: String): Boolean {
            if (slowWriteMs > 0) Thread.sleep(slowWriteMs)
            writes.incrementAndGet()
            if (!commitWorks) return false
            this.value = value
            return true
        }
    }

    /** Случайные «байты» известны заранее: так видно, попало ли значение в текст ошибки. */
    private class FixedRandom(private val fill: Byte) : SecureRandom() {
        override fun nextBytes(bytes: ByteArray) {
            bytes.fill(fill)
        }
    }

    private val hex64 = Regex("^[0-9a-f]{64}$")

    @Test
    fun `the names the window and the core rely on`() {
        assertEquals("x-hiddify-secret", GrpcSecretNames.HEADER)
        assertEquals("grpc_secret_v1", GrpcSecretNames.PREF_KEY)
        assertEquals("get_grpc_secret", GrpcSecretNames.METHOD)
        assertEquals(32, GrpcSecretNames.BYTES)
        assertEquals(64, GrpcSecretNames.LENGTH)
    }

    @Test
    fun `a new secret is 64 lowercase hex characters, and it is on disk before it is given out`() {
        val storage = MemoryStorage()
        val secret = GrpcSecretStore(storage).get()
        assertTrue(hex64.matches(secret), "пароль должен быть 64 знака 0-9a-f (значение в сообщение не кладём)")
        assertEquals(secret, storage.value, "значение лежит на диске")
        assertEquals(1, storage.writes.get())
        assertTrue(secret.length >= 32, "ядру нужно не меньше 32 знаков")
    }

    @Test
    fun `the secret is stable - the same value again and after a restart of the process`() {
        val storage = MemoryStorage()
        val first = GrpcSecretStore(storage)
        val a = first.get()
        assertEquals(a, first.get())
        assertEquals(1, storage.writes.get(), "второй вызов не пишет")
        val afterRestart = GrpcSecretStore(storage) // новый процесс: память пуста, диск прежний
        assertEquals(a, afterRestart.get())
        assertEquals(1, storage.writes.get(), "после перезапуска значение читается, а не создаётся заново")
    }

    @Test
    fun `a valid stored value is kept as it is`() {
        val stored = "0123456789abcdef".repeat(4)
        val storage = MemoryStorage(stored)
        assertEquals(stored, GrpcSecretStore(storage).get())
        assertEquals(0, storage.writes.get())
    }

    @Test
    fun `different installations get different secrets`() {
        val a = GrpcSecretStore(MemoryStorage()).get()
        val b = GrpcSecretStore(MemoryStorage()).get()
        assertNotEquals(a, b)
        // и не нули: источник — SecureRandom, а не заготовка
        assertNotEquals("0".repeat(64), a)
    }

    @Test
    fun `eight threads at the first start get one value and write once`() {
        val storage = MemoryStorage(slowWriteMs = 50) // окно гонки: запись медленная
        val store = GrpcSecretStore(storage)
        val pool = Executors.newFixedThreadPool(8)
        val ready = CountDownLatch(8)
        val go = CountDownLatch(1)
        try {
            val futures = (1..8).map {
                pool.submit<String> {
                    ready.countDown()
                    go.await()
                    store.get()
                }
            }
            assertTrue(ready.await(5, TimeUnit.SECONDS))
            go.countDown()
            val values = futures.map { it.get(10, TimeUnit.SECONDS) }.toSet()
            assertEquals(1, values.size, "служба и окно получили разные пароли")
            assertEquals(1, storage.writes.get(), "записали больше одного раза — второй пароль затёр бы первый")
            assertEquals(values.single(), storage.value)
        } finally {
            pool.shutdownNow()
        }
    }

    @Test
    fun `a damaged stored value is replaced, not given out`() {
        val damaged = listOf(
            "",
            "abc",
            "0123456789ABCDEF".repeat(4), // заглавные
            "0123456789abcdeg".repeat(4), // не шестнадцатеричная буква
            "0123456789abcdef".repeat(4) + "0", // 65
            "0123456789abcdef".repeat(3) + "0123456789abcde", // 63
            "0123456789abcdef".repeat(4) + "\n", // перевод строки в конце
            " " + "0123456789abcdef".repeat(4).dropLast(1), // пробел в начале
            "x".repeat(64),
        )
        for (bad in damaged) {
            val storage = MemoryStorage(bad)
            val secret = GrpcSecretStore(storage).get()
            assertTrue(hex64.matches(secret), "для испорченного значения выдан неподходящий пароль")
            assertNotEquals(bad, secret)
            assertEquals(secret, storage.value, "на диске новое значение")
            assertEquals(1, storage.writes.get())
        }
    }

    @Test
    fun `nothing stored (the key is missing or not a string) means a new secret`() {
        val storage = MemoryStorage(null)
        assertNull(storage.read())
        assertTrue(hex64.matches(GrpcSecretStore(storage).get()))
    }

    @Test
    fun `a failed commit throws an exception without the value, and nothing is kept in memory`() {
        val fill: Byte = 0xAB.toByte()
        val leaked = "ab".repeat(32) // что получилось бы из FixedRandom
        val broken = MemoryStorage(commitWorks = false)
        val store = GrpcSecretStore(broken, FixedRandom(fill))
        val e = assertThrows(IOException::class.java) { store.get() }
        assertFalse((e.message ?: "").contains(leaked), "значение пароля в тексте ошибки")
        assertFalse((e.message ?: "").contains("abab"), "кусок значения в тексте ошибки")
        assertNull(e.cause, "причина тоже не должна нести значение")
        assertNull(broken.value, "на диске ничего нет")
        // и в памяти не осталось: после починки хранилища выдаётся то, что реально записано
        val works = MemoryStorage()
        val retry = GrpcSecretStore(works, FixedRandom(0x11))
        assertEquals("11".repeat(32), retry.get())
        assertEquals("11".repeat(32), works.value)
        // повторная попытка на том же хранилище, которое сломалось и «починилось», пишет снова, а не отдаёт прежнее из памяти
        val flaky = object : GrpcSecretStorage {
            var ok = false
            var stored: String? = null
            override fun read() = stored
            override fun write(value: String): Boolean {
                if (!ok) return false
                stored = value
                return true
            }
        }
        val s = GrpcSecretStore(flaky, FixedRandom(0x22))
        assertThrows(IOException::class.java) { s.get() }
        flaky.ok = true
        assertEquals("22".repeat(32), s.get())
        assertEquals("22".repeat(32), flaky.stored)
    }

    @Test
    fun `isValid accepts exactly 64 characters of 0-9a-f`() {
        assertTrue(GrpcSecretStore.isValid("0".repeat(64)))
        assertTrue(GrpcSecretStore.isValid("f".repeat(64)))
        assertFalse(GrpcSecretStore.isValid("F".repeat(64)))
        assertFalse(GrpcSecretStore.isValid("f".repeat(63)))
        assertFalse(GrpcSecretStore.isValid("f".repeat(65)))
        assertFalse(GrpcSecretStore.isValid(""))
    }
}
