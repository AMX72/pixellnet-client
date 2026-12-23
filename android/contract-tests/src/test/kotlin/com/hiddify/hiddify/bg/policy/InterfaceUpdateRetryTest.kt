package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-027, шаг 7б, (0): `DefaultNetworkMonitor` — ядру сообщаем об интерфейсе ОДИН раз (потерянный `break` линии 0.1.x).
 * T-038, A1: свойства сети берутся ВНУТРИ каждой попытки (как upstream SFA `ea63fb0f`), результат `run()` читается.
 */
class InterfaceUpdateRetryTest {
    private class Rig(private val failures: Int, private val failEvery: Boolean = false) {
        var lookups = 0
        val notified = mutableListOf<InterfaceRef>()
        val sleeps = mutableListOf<Long>()

        fun run(notify: (InterfaceRef) -> Unit = { notified.add(it) }): Boolean =
            InterfaceUpdateRetry.run(
                lookup = {
                    lookups++
                    if (failEvery || lookups <= failures) throw IllegalStateException("not visible yet")
                    InterfaceRef("wlan0", 7)
                },
                notify = notify,
                sleep = { sleeps.add(it) },
            )
    }

    private fun InterfaceRef.pair() = name to index

    @Test
    fun `the interface is visible at once - the core hears about it exactly once, not ten times`() {
        val r = Rig(failures = 0)
        assertTrue(r.run())
        assertEquals(listOf("wlan0" to 7), r.notified.map { it.pair() }, "до правки здесь было 10 вызовов updateDefaultInterface на каждое сетевое событие")
        assertEquals(1, r.lookups)
        assertTrue(r.sleeps.isEmpty())
    }

    @Test
    fun `the interface appears after three failures - three pauses of 100 ms and one notification`() {
        val r = Rig(failures = 3)
        assertTrue(r.run())
        assertEquals(listOf("wlan0" to 7), r.notified.map { it.pair() })
        assertEquals(listOf(100L, 100L, 100L), r.sleeps)
        assertEquals(4, r.lookups)
    }

    @Test
    fun `the interface never appears - ten attempts, ten pauses, no notification, and the caller is told so`() {
        val r = Rig(failures = 0, failEvery = true)
        assertFalse(r.run(), "T-038, A1: false — повод для записи в журнал и повтора, а не тихий выход")
        assertTrue(r.notified.isEmpty())
        assertEquals(10, r.lookups)
        assertEquals(10, r.sleeps.size)
    }

    @Test
    fun `it succeeds on the last attempt`() {
        val r = Rig(failures = 9)
        assertTrue(r.run())
        assertEquals(listOf("wlan0" to 7), r.notified.map { it.pair() })
        assertEquals(9, r.sleeps.size)
    }

    @Test
    fun `the link properties are looked up inside every attempt, so an early null no longer skips the update`() {
        // getLinkProperties(...) ?: return стоял ДО цикла: null на первом же взгляде = обновление пропущено. Теперь null —
        // такая же «пока не виден», как и сбой getByName: следующая попытка берёт свойства заново.
        var props: String? = null
        var lookups = 0
        val notified = mutableListOf<InterfaceRef>()
        val ok = InterfaceUpdateRetry.run(
            lookup = {
                lookups++
                if (lookups == 3) props = "wlan0" // система отдала свойства на третьей попытке
                InterfaceRef(props ?: throw IllegalStateException("link properties are not available yet"), 5)
            },
            notify = { notified.add(it) },
            sleep = {},
        )
        assertTrue(ok)
        assertEquals(3, lookups)
        assertEquals(listOf("wlan0" to 5), notified.map { it.pair() })
    }

    @Test
    fun `a null interface (NPE in the lookup) is the same as not visible yet`() {
        var n = 0
        val notified = mutableListOf<InterfaceRef>()
        val ok = InterfaceUpdateRetry.run(
            lookup = { if (n++ < 2) throw NullPointerException() else InterfaceRef("rmnet0", 3) },
            notify = { notified.add(it) },
            sleep = {},
        )
        assertTrue(ok)
        assertEquals(listOf("rmnet0" to 3), notified.map { it.pair() })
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
        val check = monitor.substringAfter("private fun checkDefaultInterfaceUpdate(newNetwork: Network?): NetReport {")
        assertTrue(check.contains("InterfaceUpdateRetry.run("), check)
        assertFalse(check.contains("for (times"), "собственного цикла быть не должно: $check")
        assertFalse(check.contains("while ("), check)
        // сообщение ядру об интерфейсе — одно место в коде с именем интерфейса
        assertEquals(1, Regex("""updateDefaultInterface\(ref\.name""").findAll(monitor).count())
        // и «пустой» вариант без сети остаётся прежним (и он тоже один)
        assertTrue(check.contains("""listener.updateDefaultInterface("", -1, false, false)"""))
        assertEquals(2, Regex("""updateDefaultInterface\(""").findAll(check).count(), "два вызова ядра: с интерфейсом и без сети")
        assertTrue(check.contains("sleep = { Thread.sleep(it) }"))
        assertTrue(check.contains("NetworkInterface.getByName(name).index"))
    }

    @Test
    fun `the link properties are taken inside the lookup, and the result of run is read, not dropped (T-038, A1)`() {
        val check = monitor.substringAfter("private fun checkDefaultInterfaceUpdate(newNetwork: Network?): NetReport {")
        val lookup = check.substringAfter("lookup = {").substringBefore("notify = {")
        assertTrue(lookup.contains("Application.connectivity.getLinkProperties(newNetwork)"), lookup)
        // тихий выход `getLinkProperties(...) ?: return` до цикла — именно то, что убрано
        assertFalse(Regex("""getLinkProperties\([^)]*\)\s*\?:\s*return""").containsMatchIn(monitor), "`?: return` вернулся")
        assertFalse(check.substringBefore("InterfaceUpdateRetry.run(").contains("getLinkProperties"), "свойства берутся до цикла")
        // результат run() отдаётся наверх
        assertTrue(check.contains("val told = InterfaceUpdateRetry.run("), check)
        assertTrue(check.contains("return if (told) NetReport.Told else NetReport.NotTold"), check)
    }

    @Test
    fun `every circle result goes to the recheck - nobody calls the check and drops the answer (T-038, A1)`() {
        val lines = monitor.lines().map { it.trim() }.filter { it.contains("checkDefaultInterfaceUpdate(") }
        assertEquals(
            listOf(
                "recheck.afterEvent(checkDefaultInterfaceUpdate(it))",
                "recheck.afterEvent(checkDefaultInterfaceUpdate(defaultNetwork))",
                "return checkDefaultInterfaceUpdate(network)",
                "private fun checkDefaultInterfaceUpdate(newNetwork: Network?): NetReport {",
            ),
            lines,
        )
        // служба остановлена — отложенный повтор снят до отписки от сети
        val stop = monitor.substringAfter("suspend fun stop() {").substringBefore("suspend fun require()")
        assertTrue(stop.indexOf("recheck.reset()") in 0 until stop.indexOf("DefaultNetworkListener.stop(this)"), stop)
        // таймер — один, на токене монитора, и ставится только через слушатель сети (его поток)
        assertEquals(2, Regex("""recheckToken""").findAll(monitor.substringAfter("private val recheck = NetworkRecheck(").substringBefore("suspend fun start()")).count())
        assertTrue(monitor.contains("DefaultNetworkListener.postDelayed(recheckToken, delayMs, task)"))
        assertTrue(monitor.contains("DefaultNetworkListener.cancelDelayed(recheckToken)"))
    }

    @Test
    fun `the monitor counts network events and updates for the trace`() {
        val start = monitor.substringAfter("suspend fun start() {").substringBefore("suspend fun stop()")
        assertTrue(start.contains("TraceCounters.netEvents.incrementAndGet()"), start)
        assertTrue(start.indexOf("TraceCounters.netEvents.incrementAndGet()") < start.indexOf("checkDefaultInterfaceUpdate(it)"))
        assertTrue(monitor.contains("TraceCounters.ifaceUpdates.incrementAndGet()"))
    }
}
