package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-027, шаг 7б, (0): `DefaultNetworkMonitor` — ядру сообщаем об интерфейсе ОДИН раз (потерянный `break` линии 0.1.x).
 */
class InterfaceUpdateRetryTest {
    private class Rig(private val failures: Int, private val failEvery: Boolean = false) {
        var lookups = 0
        val notified = mutableListOf<Int>()
        val sleeps = mutableListOf<Long>()

        fun run(notify: (Int) -> Unit = { notified.add(it) }): Boolean =
            InterfaceUpdateRetry.run(
                lookupIndex = {
                    lookups++
                    if (failEvery || lookups <= failures) throw IllegalStateException("not visible yet")
                    7
                },
                notify = notify,
                sleep = { sleeps.add(it) },
            )
    }

    @Test
    fun `the interface is visible at once - the core hears about it exactly once, not ten times`() {
        val r = Rig(failures = 0)
        assertTrue(r.run())
        assertEquals(listOf(7), r.notified, "до правки здесь было 10 вызовов updateDefaultInterface на каждое сетевое событие")
        assertEquals(1, r.lookups)
        assertTrue(r.sleeps.isEmpty())
    }

    @Test
    fun `the interface appears after three failures - three pauses of 100 ms and one notification`() {
        val r = Rig(failures = 3)
        assertTrue(r.run())
        assertEquals(listOf(7), r.notified)
        assertEquals(listOf(100L, 100L, 100L), r.sleeps)
        assertEquals(4, r.lookups)
    }

    @Test
    fun `the interface never appears - ten attempts, ten pauses, no notification`() {
        val r = Rig(failures = 0, failEvery = true)
        assertFalse(r.run())
        assertTrue(r.notified.isEmpty())
        assertEquals(10, r.lookups)
        assertEquals(10, r.sleeps.size)
    }

    @Test
    fun `it succeeds on the last attempt`() {
        val r = Rig(failures = 9)
        assertTrue(r.run())
        assertEquals(listOf(7), r.notified)
        assertEquals(9, r.sleeps.size)
    }

    @Test
    fun `a null interface (NPE in the lookup) is the same as not visible yet`() {
        var n = 0
        val notified = mutableListOf<Int>()
        val ok = InterfaceUpdateRetry.run(
            lookupIndex = { if (n++ < 2) throw NullPointerException() else 3 },
            notify = { notified.add(it) },
            sleep = {},
        )
        assertTrue(ok)
        assertEquals(listOf(3), notified)
    }

    @Test
    fun `a failure of the core while it is told is not swallowed and not repeated`() {
        val r = Rig(failures = 0)
        var calls = 0
        assertThrows(IllegalArgumentException::class.java) {
            r.run { calls++; throw IllegalArgumentException("core") }
        }
        assertEquals(1, calls, "как и раньше, это сбой ядра, а не «пока не виден»")
    }

    @Test
    fun `the numbers are the old ones`() {
        assertEquals(10, InterfaceUpdateRetry.ATTEMPTS)
        assertEquals(100L, InterfaceUpdateRetry.PAUSE_MS)
    }

    // ------------------------------------------------------------ ворота: DefaultNetworkMonitor.kt

    private val monitor = Src.code("bg/DefaultNetworkMonitor.kt")

    @Test
    fun `the monitor goes through the retry and has no loop of its own that could lose the break again`() {
        val check = monitor.substringAfter("private fun checkDefaultInterfaceUpdate(newNetwork: Network?) {")
        assertTrue(check.contains("InterfaceUpdateRetry.run("), check)
        assertFalse(check.contains("for (times"), "собственного цикла быть не должно: $check")
        assertFalse(check.contains("while ("), check)
        // сообщение ядру об интерфейсе — одно место в коде с именем интерфейса
        assertEquals(1, Regex("""updateDefaultInterface\(interfaceName""").findAll(monitor).count())
        // и «пустой» вариант без сети остаётся прежним
        assertTrue(check.contains("""listener.updateDefaultInterface("", -1, false, false)"""))
        assertTrue(check.contains("sleep = { Thread.sleep(it) }"))
        assertTrue(check.contains("NetworkInterface.getByName(interfaceName).index"))
    }

    @Test
    fun `the monitor counts network events and updates for the trace`() {
        val start = monitor.substringAfter("suspend fun start() {").substringBefore("suspend fun stop()")
        assertTrue(start.contains("TraceCounters.netEvents.incrementAndGet()"), start)
        assertTrue(start.indexOf("TraceCounters.netEvents.incrementAndGet()") < start.indexOf("checkDefaultInterfaceUpdate(it)"))
        assertTrue(monitor.contains("TraceCounters.ifaceUpdates.incrementAndGet()"))
    }
}
