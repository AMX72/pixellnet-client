package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-038, A1 и A3: ядро не знает актуальной сети — запись в журнал при неудаче, ОДИН отложенный повтор с паузой 1, 2, 4, 8, 16 с
 * и дальше каждые 30 с, без шквала. Чистый Kotlin: «таймер» — одна ячейка, которую тест сам «прокручивает».
 */
class NetworkRecheckTest {
    private class Rig(var results: MutableList<NetReport> = mutableListOf()) {
        var pending: Pair<Long, () -> Unit>? = null
        val delays = mutableListOf<Long>()
        var cancels = 0
        var attempts = 0
        val journal = mutableListOf<String>()

        val recheck = NetworkRecheck(
            schedule = { d, t -> pending = d to t; delays.add(d) },
            cancelScheduled = { pending = null; cancels++ },
            attempt = { attempts++; if (results.isEmpty()) NetReport.NotTold else results.removeAt(0) },
            onFirstFailure = { journal.add("unseen") },
            onRecovered = { journal.add(if (it) "recovered_timer" else "recovered_event") },
        )

        /** Время дошло до отложенной задачи. */
        fun fire() {
            val p = pending ?: error("нет отложенной задачи")
            pending = null
            p.second()
        }
    }

    // ------------------------------------------------------------ обычная работа

    @Test
    fun `normal work - the circle succeeds at once, no timer, no journal, nothing runs`() {
        val r = Rig()
        r.recheck.afterEvent(NetReport.Told)
        r.recheck.afterEvent(NetReport.Told)
        assertNull(r.pending)
        assertTrue(r.delays.isEmpty())
        assertTrue(r.journal.isEmpty())
        assertEquals(0, r.attempts)
    }

    // ------------------------------------------------------------ A1: ядро не узнало интерфейс

    @Test
    fun `a failed circle is not silent - one journal line and one delayed retry after 1 second`() {
        val r = Rig()
        r.recheck.afterEvent(NetReport.NotTold)
        assertEquals(listOf("unseen"), r.journal)
        assertEquals(listOf(1_000L), r.delays)
        assertTrue(r.pending != null)
    }

    @Test
    fun `a retry that succeeds writes one recovered line and stops the timer`() {
        val r = Rig(mutableListOf(NetReport.NotTold, NetReport.Told))
        r.recheck.afterEvent(NetReport.NotTold)
        r.fire() // повтор 1: неудача
        r.fire() // повтор 2: успех
        assertEquals(listOf("unseen", "recovered_timer"), r.journal)
        assertNull(r.pending)
        assertEquals(listOf(1_000L, 2_000L), r.delays)
        assertEquals(2, r.attempts)
    }

    @Test
    fun `any new network event cancels the pending retry - there is one timer, never two`() {
        val r = Rig()
        r.recheck.afterEvent(NetReport.NotTold)
        assertTrue(r.pending != null)
        r.recheck.afterEvent(NetReport.Told) // пришло событие и оно удалось
        assertNull(r.pending)
        assertEquals(listOf("unseen", "recovered_event"), r.journal)
        // новая серия неудач после восстановления — это снова «первая» неудача: запись о ней есть, таймер снова с 1 с
        r.recheck.afterEvent(NetReport.NotTold)
        assertEquals(2, r.journal.count { it == "unseen" })
        assertEquals(1_000L, r.delays.last())
    }

    @Test
    fun `a new event while retries are running restarts the schedule from 1 second, the series stays one`() {
        val r = Rig()
        r.recheck.afterEvent(NetReport.NotTold)
        r.fire()
        r.fire() // таймер ждёт 4 с
        assertEquals(listOf(1_000L, 2_000L, 4_000L), r.delays)
        r.recheck.afterEvent(NetReport.NotTold) // новое событие тоже неудачно
        assertEquals(1_000L, r.delays.last(), "после нового события отсчёт с начала")
        assertEquals(1, r.journal.count { it == "unseen" }, "серия неудач одна — запись одна")
    }

    @Test
    fun `a retry that was already running when a newer event came throws its result away`() {
        // «круг» в таймере идёт, а событие приходит из другого потока: результат старого круга не должен ни записать
        // «восстановилось», ни поставить новый таймер поверх нового
        var interleaved = false
        val journal = mutableListOf<String>()
        var pending: (() -> Unit)? = null
        lateinit var recheck: NetworkRecheck
        recheck = NetworkRecheck(
            schedule = { _, t -> pending = t },
            cancelScheduled = { pending = null },
            attempt = {
                if (!interleaved) {
                    interleaved = true
                    recheck.afterEvent(NetReport.NotTold) // новое событие пришло, пока шёл круг
                }
                NetReport.Told
            },
            onFirstFailure = { journal.add("unseen") },
            onRecovered = { journal.add("recovered") },
        )
        recheck.afterEvent(NetReport.NotTold)
        val first = pending!!
        pending = null
        first() // круг старого поколения
        assertEquals(listOf("unseen"), journal, "результат старого круга выброшен: «восстановилось» не пишем")
        assertTrue(pending != null, "новое поколение держит свой таймер")
    }

    @Test
    fun `reset (service stopped, core unsubscribed) cancels the timer and forgets the failures`() {
        val r = Rig()
        r.recheck.afterEvent(NetReport.NotTold)
        r.recheck.reset()
        assertNull(r.pending)
        // следующая неудача — снова «первая»: запись о ней есть
        r.recheck.afterEvent(NetReport.NotTold)
        assertEquals(listOf("unseen", "unseen"), r.journal)
    }

    @Test
    fun `review 5 - nobody to tell (core unsubscribed) closes the series quietly - no recovered line, no timer`() {
        val r = Rig()
        r.recheck.afterEvent(NetReport.NotTold) // серия неудач пошла, запись unseen сделана
        assertEquals(listOf("unseen"), r.journal)
        r.recheck.afterEvent(NetReport.Idle) // ядро отписалось: сообщать некому
        assertNull(r.pending, "таймера нет")
        assertEquals(listOf("unseen"), r.journal, "ложного «восстановилось» нет: ядро ничего не узнало")
        // новая неудача после этого — снова первая в серии
        r.recheck.afterEvent(NetReport.NotTold)
        assertEquals(listOf("unseen", "unseen"), r.journal)
        assertEquals(1_000L, r.delays.last())
    }

    @Test
    fun `review 5 - the same from the timer - a retry that finds nobody to tell stops and writes nothing`() {
        val r = Rig(mutableListOf(NetReport.Idle))
        r.recheck.afterEvent(NetReport.NotTold)
        r.fire()
        assertNull(r.pending)
        assertEquals(listOf("unseen"), r.journal)
        assertEquals(1, r.attempts)
    }

    @Test
    fun `review 5 - idle is not told, so told after idle writes nothing either, the series is over`() {
        val r = Rig()
        r.recheck.afterEvent(NetReport.NotTold)
        r.recheck.afterEvent(NetReport.Idle)
        r.recheck.afterEvent(NetReport.Told)
        assertEquals(listOf("unseen"), r.journal)
    }

    @Test
    fun `review 2 - why reset must come AFTER leaving the network - an event that arrives after reset arms the timer again`() {
        val r = Rig()
        r.recheck.afterEvent(NetReport.NotTold)
        r.recheck.reset() // старый порядок: таймер снят, а колбэк сети ещё подписан
        r.recheck.afterEvent(NetReport.NotTold) // колбэк, пришедший между reset и отпиской
        assertTrue(r.pending != null, "таймер жив у остановленного монитора: вот почему reset ставят последним, после отписки")
    }

    @Test
    fun `a retry that was already taken from the queue when the service stopped does nothing`() {
        val r = Rig()
        r.recheck.afterEvent(NetReport.NotTold)
        val taken = r.pending!!.second // Handler уже достал задачу, а служба в этот миг остановилась
        r.recheck.reset()
        taken()
        assertEquals(0, r.attempts, "круг по остановленной службе не идёт")
        assertNull(r.pending, "и нового таймера не ставит")
    }

    @Test
    fun `an exception in the retry circle is a failure, not a crash of the thread`() {
        var pending: (() -> Unit)? = null
        val journal = mutableListOf<String>()
        val recheck = NetworkRecheck(
            schedule = { _, t -> pending = t },
            cancelScheduled = { pending = null },
            attempt = { throw IllegalStateException("core") },
            onFirstFailure = { journal.add("unseen") },
        )
        recheck.afterEvent(NetReport.NotTold)
        pending!!.invoke() // не бросает
        assertEquals(listOf("unseen"), journal)
        assertTrue(pending != null, "следующий повтор поставлен")
    }

    // ------------------------------------------------------------ A3: сторож — «сети нет» и потолок 30 с

    @Test
    fun `A3 - the pauses grow 1, 2, 4, 8, 16 seconds and then stay at the 30 second cap, forever`() {
        val r = Rig() // все круги неудачны
        r.recheck.afterEvent(NetReport.NotTold)
        repeat(12) { r.fire() }
        assertEquals(
            listOf(1_000L, 2_000L, 4_000L, 8_000L, 16_000L, 30_000L, 30_000L, 30_000L, 30_000L, 30_000L, 30_000L, 30_000L, 30_000L),
            r.delays,
        )
        assertTrue(r.pending != null, "сторож не сдаётся: пока ядро не знает сети, таймер живёт")
        assertEquals(listOf("unseen"), r.journal, "запись о неудаче одна, не по числу повторов")
        assertEquals(30_000L, NetworkRecheck.CAP_MS)
        assertEquals(listOf(1_000L, 2_000L, 4_000L, 8_000L, 16_000L), NetworkRecheck.DELAYS_MS)
    }

    @Test
    fun `A3 - the network is gone - the watchdog waits quietly and writes nothing`() {
        val r = Rig(mutableListOf(NetReport.Waiting, NetReport.Waiting, NetReport.Waiting))
        r.recheck.afterEvent(NetReport.Waiting) // Lost: ядру сказано «сети нет»
        assertEquals(listOf(1_000L), r.delays)
        repeat(3) { r.fire() }
        assertEquals(listOf(1_000L, 2_000L, 4_000L, 8_000L), r.delays)
        assertTrue(r.journal.isEmpty(), "ожидание сети — не неудача, журнал молчит")
        assertTrue(r.pending != null)
    }

    @Test
    fun `A3 - the network came back while waiting - the timer stops and nothing is written, as it was not a failure`() {
        val r = Rig(mutableListOf(NetReport.Waiting, NetReport.Told))
        r.recheck.afterEvent(NetReport.Waiting)
        r.fire()
        r.fire()
        assertNull(r.pending)
        assertTrue(r.journal.isEmpty())
    }

    @Test
    fun `A3 - a failure that began while the network was there and ended after it went - one series, one recovered line`() {
        val r = Rig(mutableListOf(NetReport.Waiting, NetReport.Told))
        r.recheck.afterEvent(NetReport.NotTold)
        r.fire() // сеть пропала совсем
        r.fire() // и вернулась, ядро узнало
        assertEquals(listOf("unseen", "recovered_timer"), r.journal)
    }

    @Test
    fun `A3 - the long pause is restarted by an event too, so a new network is not kept waiting for 30 seconds`() {
        val r = Rig(MutableList(7) { NetReport.Waiting })
        r.recheck.afterEvent(NetReport.Waiting)
        repeat(7) { r.fire() } // ушли на потолок
        assertEquals(30_000L, r.delays.last())
        val cancelsBefore = r.cancels
        r.recheck.afterEvent(NetReport.Waiting) // событие (скажем, экран включился)
        assertEquals(1_000L, r.delays.last())
        assertEquals(cancelsBefore + 1, r.cancels, "ровно одна отмена на событие")
        assertTrue(r.journal.isEmpty())
    }

    @Test
    fun `A3 - the pause function`() {
        assertEquals(1_000L, NetworkRecheck.delayMs(0))
        assertEquals(16_000L, NetworkRecheck.delayMs(4))
        assertEquals(30_000L, NetworkRecheck.delayMs(5))
        assertEquals(30_000L, NetworkRecheck.delayMs(10_000))
    }
}
