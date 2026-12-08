package com.hiddify.hiddify.bg.policy

import com.hiddify.hiddify.migration.BridgeState
import com.hiddify.hiddify.migration.BridgeStateStorage
import com.hiddify.hiddify.migration.BridgeStoredState
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-027, шаг 7б, (а): `START_STICKY` во всех ветках, кроме «надгробия» и двух отказов системе; запуск системой при просьбе
 * человека поднимает ядро сама служба; не больше 3 системных запусков за 15 минут, сброс после 10 минут работы ядра.
 * Чистая логика ([StartPolicy], [SystemStartGuard]); склейка с системой — в `BoxServiceStickyTest` (ворота по тексту).
 */
class StartPolicyTest {
    private class MemoryLedger(var raw: String = "") : StartLedgerStore {
        var writes = 0
        override fun read() = raw
        override fun write(value: String) {
            writes++
            raw = value
        }
    }

    private val minute = 60_000L
    private val t0 = 1_800_000_000_000L

    private fun decide(
        ledger: MemoryLedger,
        now: Long = t0,
        alreadyRunning: Boolean = false,
        bySystem: Boolean = true,
        humanWants: Boolean = true,
        alwaysOn: Boolean = false,
    ) = StartPolicy.decide(alreadyRunning, bySystem, humanWants, alwaysOn, SystemStartGuard(ledger), now)

    // ------------------------------------------------------------ решение

    @Test
    fun `a start by the system when the person asked for the connection - the service raises the core itself`() {
        val ledger = MemoryLedger()
        val d = decide(ledger)
        assertEquals(StartVerdict.SystemStart, d.verdict)
        assertTrue(d.proceed)
        assertTrue(d.sticky)
        assertTrue(d.coreByService, "ядро без Dart: служба ставит startCoreAfterStartingService")
        assertFalse(d.stopSelf)
        assertFalse(d.recordRefusal)
        assertEquals(1, SystemStartGuard(ledger).startsInWindow(t0), "системный запуск записан в журнал")
    }

    @Test
    fun `a start by a person (window, tile, shortcut, boot by the flag) - ordinary start, sticky, the counter is wiped`() {
        val ledger = MemoryLedger("${t0 - minute}")
        val d = decide(ledger, bySystem = false, humanWants = false)
        assertEquals(StartVerdict.UserStart, d.verdict)
        assertTrue(d.proceed && d.sticky && d.resetGuard)
        assertFalse(d.coreByService, "ядро, как и раньше, запустит Dart (или плитка своим флагом)")
        assertFalse(d.stopSelf)
        assertEquals(0, ledger.writes, "решение само журнал не трогает; сброс делает склейка по resetGuard")
    }

    @Test
    fun `a service that is already up stays sticky and nothing is started or counted`() {
        val ledger = MemoryLedger()
        for (bySystem in listOf(true, false)) {
            val d = decide(ledger, alreadyRunning = true, bySystem = bySystem, humanWants = false)
            assertEquals(StartVerdict.AlreadyRunning, d.verdict)
            assertTrue(d.sticky, "повторный запуск не должен отключать липкость у работающей службы (stopIfKilled)")
            assertFalse(d.proceed)
            assertFalse(d.stopSelf)
        }
        assertEquals(0, ledger.writes)
    }

    @Test
    fun `a start by the system when the person did not ask - the service goes away and does not come back`() {
        val ledger = MemoryLedger()
        val d = decide(ledger, humanWants = false)
        assertEquals(StartVerdict.SystemNotWanted, d.verdict)
        assertFalse(d.sticky)
        assertTrue(d.stopSelf)
        assertFalse(d.proceed)
        assertFalse(d.recordRefusal, "человек сам остановил — окну сказать нечего")
        assertEquals(0, ledger.writes, "отказ счётчик не двигает")
    }

    @Test
    fun `always-on from the phone settings counts as a request even without the flag`() {
        val d = decide(MemoryLedger(), humanWants = false, alwaysOn = true)
        assertEquals(StartVerdict.SystemStart, d.verdict)
        assertTrue(d.coreByService)
    }

    @Test
    fun `sticky answer - all verdicts but the two refusals to the system`() {
        val notSticky = setOf(StartVerdict.SystemNotWanted, StartVerdict.SystemLimit)
        for (v in StartVerdict.values()) {
            assertEquals(v !in notSticky, StartDecision(v).sticky, "$v")
        }
        // и отказ всегда сопровождается stopSelf: «не липкая» служба без остановки осталась бы висеть
        for (v in notSticky) assertTrue(StartDecision(v).stopSelf, "$v")
        for (v in StartVerdict.values()) if (v !in notSticky) assertFalse(StartDecision(v).stopSelf, "$v")
    }

    @Test
    fun `only a limit refusal leaves a record for the window`() {
        for (v in StartVerdict.values()) {
            assertEquals(v == StartVerdict.SystemLimit, StartDecision(v).recordRefusal, "$v")
        }
    }

    // ------------------------------------------------------------ счётчик

    @Test
    fun `three system starts in 15 minutes pass, the fourth is refused with a record for the window`() {
        val ledger = MemoryLedger()
        assertEquals(StartVerdict.SystemStart, decide(ledger, t0).verdict)
        assertEquals(StartVerdict.SystemStart, decide(ledger, t0 + 2 * minute).verdict)
        assertEquals(StartVerdict.SystemStart, decide(ledger, t0 + 4 * minute).verdict)
        val fourth = decide(ledger, t0 + 6 * minute)
        assertEquals(StartVerdict.SystemLimit, fourth.verdict)
        assertFalse(fourth.sticky)
        assertTrue(fourth.stopSelf)
        assertTrue(fourth.recordRefusal)
        assertFalse(fourth.proceed)
    }

    @Test
    fun `a refused start does not extend the journal, so the window passes by itself`() {
        val ledger = MemoryLedger()
        decide(ledger, t0)
        decide(ledger, t0 + minute)
        decide(ledger, t0 + 2 * minute)
        for (i in 3..8) assertEquals(StartVerdict.SystemLimit, decide(ledger, t0 + i * minute).verdict)
        assertEquals(3, SystemStartGuard(ledger).startsInWindow(t0 + 8 * minute), "отказы журнал не растят")
        // самый старый (t0) выходит из окна ровно через 15 минут
        assertEquals(StartVerdict.SystemStart, decide(ledger, t0 + 15 * minute).verdict)
    }

    @Test
    fun `the window is exactly 15 minutes`() {
        val ledger = MemoryLedger()
        val g = SystemStartGuard(ledger)
        assertTrue(g.tryAdmit(t0))
        assertTrue(g.tryAdmit(t0))
        assertTrue(g.tryAdmit(t0))
        assertFalse(g.tryAdmit(t0 + 15 * minute - 1), "без одной миллисекунды 15 минут — ещё в окне")
        assertTrue(g.tryAdmit(t0 + 15 * minute), "ровно 15 минут — запись вышла из окна")
    }

    @Test
    fun `ten minutes of a working core reset the counter, and the next kills start from zero`() {
        val ledger = MemoryLedger()
        val g = SystemStartGuard(ledger)
        assertEquals(10 * minute, SystemStartGuard.STABLE_AFTER_MS)
        g.tryAdmit(t0)
        g.tryAdmit(t0 + minute)
        g.tryAdmit(t0 + 2 * minute)
        assertFalse(g.tryAdmit(t0 + 3 * minute))
        g.reset() // служба: ядро проработало 10 минут подряд
        assertEquals(0, g.startsInWindow(t0 + 13 * minute))
        for (i in 0 until 3) assertTrue(g.tryAdmit(t0 + (13 + i) * minute), "после сброса снова три запуска")
        assertFalse(g.tryAdmit(t0 + 16 * minute))
    }

    @Test
    fun `a start by the person wipes the counter through resetGuard`() {
        val ledger = MemoryLedger()
        val g = SystemStartGuard(ledger)
        repeat(3) { g.tryAdmit(t0 + it * minute) }
        val user = decide(ledger, t0 + 4 * minute, bySystem = false)
        assertTrue(user.resetGuard)
        g.reset() // это делает склейка, увидев resetGuard
        assertEquals(StartVerdict.SystemStart, decide(ledger, t0 + 5 * minute).verdict)
    }

    @Test
    fun `a broken or foreign journal does not block and does not crash`() {
        for (raw in listOf("", "abc", ",,,", "12x,34y", " , ", "-5", "9999999999999999999999")) {
            val g = SystemStartGuard(MemoryLedger(raw))
            assertTrue(g.tryAdmit(t0), "«$raw»")
        }
    }

    @Test
    fun `stamps from the future (the clock was set back) are dropped, otherwise starts would be blocked for good`() {
        val ledger = MemoryLedger("${t0 + 10 * 60 * minute},${t0 + 11 * 60 * minute},${t0 + 12 * 60 * minute}")
        val g = SystemStartGuard(ledger)
        assertTrue(g.tryAdmit(t0))
        assertEquals(1, g.startsInWindow(t0), "метки из будущего ушли, осталась одна нынешняя")
    }

    @Test
    fun `the journal never holds more than three stamps`() {
        val ledger = MemoryLedger("${t0 - 5 * minute},${t0 - 4 * minute},${t0 - 3 * minute},${t0 - 2 * minute},${t0 - minute}")
        val g = SystemStartGuard(ledger)
        assertFalse(g.tryAdmit(t0))
        assertEquals(3, ledger.raw.split(',').size)
    }

    // ------------------------------------------------------------ сценарии

    @Test
    fun `a kill loop - restarts at 0, 1, 2, 3 minutes - the fourth is refused, a person's tap brings everything back`() {
        val ledger = MemoryLedger()
        val verdicts = (0..3).map { decide(ledger, t0 + it * minute).verdict }
        assertEquals(listOf(StartVerdict.SystemStart, StartVerdict.SystemStart, StartVerdict.SystemStart, StartVerdict.SystemLimit), verdicts)
        // человек нажал «Подключить»: счётчик нулевой, дальше липкие перезапуски снова работают
        SystemStartGuard(ledger).reset()
        assertEquals(StartVerdict.SystemStart, decide(ledger, t0 + 5 * minute).verdict)
    }

    @Test
    fun `a stop by the person clears the flag, so a sticky restart after it dies out`() {
        // флаг «запускал человек» снимает остановка (см. ворота: он снимается первой строкой stopService)
        var flag = true
        val ledger = MemoryLedger()
        assertEquals(StartVerdict.SystemStart, decide(ledger, humanWants = flag).verdict)
        flag = false // «Отключить»
        val afterStop = decide(ledger, t0 + minute, humanWants = flag)
        assertEquals(StartVerdict.SystemNotWanted, afterStop.verdict)
        assertFalse(afterStop.sticky)
    }

    private class MemoryState(var state: BridgeStoredState = BridgeStoredState()) : BridgeStateStorage {
        override fun read() = state
        override fun write(state: BridgeStoredState) {
            this.state = state
        }
    }

    @Test
    fun `after ack the sticky restart of the bridge service would still start - only the tombstone, checked first, stops it`() {
        // мост: ack пишет «надгробие» (commit), потом останавливает связь, процесс завершается через 0,5 с. Если он умрёт раньше,
        // чем сработает stopSelf, система вернёт службу пустым intent (теперь START_STICKY).
        val state = BridgeState(MemoryState()) { t0 }
        state.markMigrated("com.pxllnet.app")
        assertTrue(state.isTombstone(peerInstalled = true), "надгробие записано до остановки ядра")
        // сама политика такой перезапуск ПРОПУСТИЛА бы: флаг «запускал человек» мог остаться, это системный запуск
        val policyAlone = decide(MemoryLedger(), humanWants = true)
        assertEquals(StartVerdict.SystemStart, policyAlone.verdict)
        assertTrue(policyAlone.sticky)
        // поэтому проверка надгробия стоит ПЕРЕД политикой, а не внутри неё (ворота: BoxServiceStickyTest, порядок в onStartCommand)
        // и ничего после себя не пишет: журнал запусков остаётся пустым
    }

    @Test
    fun `the tombstone is released or the new app is gone - the bridge starts again like before`() {
        val s = MemoryState()
        val state = BridgeState(s) { t0 }
        state.markMigrated("com.pxllnet.app")
        assertFalse(state.isTombstone(peerInstalled = false), "новое приложение удалено — мост обязан работать")
        state.release()
        assertFalse(state.isTombstone(peerInstalled = true), "«Вернуться в это приложение» снимает надгробие")
    }
}
