package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-038 (ревью, п. 6): записи монитора сети в `service-events.log` — не чаще раза в 10 минут. Поведение пары записей —
 * в [NetworkRecheckTest]; здесь сам затвор и ворота по тексту на его подключение в `DefaultNetworkMonitor`.
 */
class JournalGateTest {
    private var now = 0L
    private val gate = JournalGate(nowMs = { now })

    @Test
    fun `the gap is ten minutes`() {
        assertEquals(10 * 60 * 1000L, JournalGate.GAP_MS)
    }

    @Test
    fun `the first call opens, the next ones within ten minutes do not, the one at ten minutes does`() {
        assertTrue(gate.tryOpen())
        now = 1
        assertFalse(gate.tryOpen())
        now = JournalGate.GAP_MS - 1
        assertFalse(gate.tryOpen())
        now = JournalGate.GAP_MS
        assertTrue(gate.tryOpen())
    }

    @Test
    fun `a refused call does not move the window - ten minutes are counted from the last record, not from the last try`() {
        gate.tryOpen() // 0
        now = 9 * 60 * 1000L
        assertFalse(gate.tryOpen())
        now = JournalGate.GAP_MS // от последней ЗАПИСИ прошло ровно десять минут, хотя от последней попытки — одна
        assertTrue(gate.tryOpen())
    }

    @Test
    fun `clock that went backwards does not keep the gate closed forever`() {
        now = 5_000_000
        assertTrue(gate.tryOpen())
        now = 1_000
        assertTrue(gate.tryOpen(), "часы пошли назад — открываем и считаем от нового времени")
        now = 2_000
        assertFalse(gate.tryOpen())
    }

    @Test
    fun `the default clock is monotonic and does not open twice in a row`() {
        val g = JournalGate()
        assertTrue(g.tryOpen())
        assertFalse(g.tryOpen())
    }

    // ------------------------------------------------------------ ворота: монитор

    private val monitor = Src.code("bg/DefaultNetworkMonitor.kt")

    @Test
    fun `the monitor has one gate on the elapsed clock, it is created before the recheck that uses it`() {
        assertEquals(1, Regex("""JournalGate\(""").findAll(monitor).count())
        assertTrue(monitor.contains("private val journalGate = JournalGate(nowMs = { SystemClock.elapsedRealtime() })"))
        assertTrue(monitor.indexOf("private val journalGate") in 0 until monitor.indexOf("private val recheck = NetworkRecheck("))
        assertTrue(monitor.contains("journalGate = journalGate,"), "затвор передан в NetworkRecheck")
    }

    @Test
    fun `every record of the monitor goes through the gate - pair lines by the flag of the recheck, adopted by its own try`() {
        val recheckCall = monitor.substringAfter("private val recheck = NetworkRecheck(").substringBefore("suspend fun start()")
        assertTrue(Regex("""if \(journal\) \{\s*ServiceEventLog\.record\(ServiceEventRules\.netUnseen\(lastWhy\), ServiceSource\.NETWORK\)\s*\}""").containsMatchIn(recheckCall), recheckCall)
        assertTrue(Regex("""if \(journal\) \{\s*ServiceEventLog\.record\(ServiceEventRules\.netRecovered\(byTimer\), ServiceSource\.NETWORK\)\s*\}""").containsMatchIn(recheckCall), recheckCall)
        val adopted = monitor.substringAfter("private fun journalAdopted() {").substringBefore("private fun systemDefaultNetwork()")
        assertTrue(Regex("""if \(journalGate\.tryOpen\(\)\) \{\s*ServiceEventLog\.record\(ServiceEventRules\.NET_ADOPTED, ServiceSource\.NETWORK\)\s*\}""").containsMatchIn(adopted), adopted)
        // голых записей в файл не осталось: три вызова, каждый под своим условием
        assertEquals(3, Regex("""ServiceEventLog\.record\(""").findAll(monitor).count())
    }
}
