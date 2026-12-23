package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-038, A1: ядру не удалось сообщить интерфейс сети — запись в журнал, один отложенный повтор (1, 2, 4, 8 с), без шквала.
 * Чистый Kotlin: «таймер» — одна ячейка, которую тест сам «прокручивает».
 */
class NetworkRecheckTest {
    private class Rig(var results: MutableList<Boolean> = mutableListOf()) {
        var pending: Pair<Long, () -> Unit>? = null
        val delays = mutableListOf<Long>()
        var cancels = 0
        var attempts = 0
        val journal = mutableListOf<String>()

        val recheck = NetworkRecheck(
            schedule = { d, t -> pending = d to t; delays.add(d) },
            cancelScheduled = { pending = null; cancels++ },
            attempt = { attempts++; if (results.isEmpty()) false else results.removeAt(0) },
            onFirstFailure = { journal.add("unseen") },
            onRecovered = { journal.add(if (it) "recovered_timer" else "recovered_event") },
            onGiveUp = { journal.add("gave_up") },
        )

        /** Время дошло до отложенной задачи. */
        fun fire() {
            val p = pending ?: error("нет отложенной задачи")
            pending = null
            p.second()
        }
    }

    @Test
    fun `normal work - the circle succeeds at once, no timer, no journal, nothing runs`() {
        val r = Rig()
        r.recheck.afterEvent(true)
        r.recheck.afterEvent(true)
        assertNull(r.pending)
        assertTrue(r.delays.isEmpty())
        assertTrue(r.journal.isEmpty())
        assertEquals(0, r.attempts)
    }

    @Test
    fun `a failed circle is not silent - one journal line and one delayed retry after 1 second`() {
        val r = Rig()
        r.recheck.afterEvent(false)
        assertEquals(listOf("unseen"), r.journal)
        assertEquals(listOf(1_000L), r.delays)
        assertTrue(r.pending != null)
    }

    @Test
    fun `retries go 1, 2, 4, 8 seconds, then it gives up and waits for the next network event`() {
        val r = Rig() // все повторы неудачны
        r.recheck.afterEvent(false)
        repeat(4) { r.fire() }
        assertEquals(listOf(1_000L, 2_000L, 4_000L, 8_000L), r.delays)
        assertNull(r.pending, "после четвёртого повтора нового таймера нет")
        assertEquals(4, r.attempts)
        assertEquals(listOf("unseen", "gave_up"), r.journal, "запись о неудаче одна, не по числу повторов")
        assertEquals(NetworkRecheck.DELAYS_MS, r.delays)
    }

    @Test
    fun `a retry that succeeds writes one recovered line and stops the timer`() {
        val r = Rig(mutableListOf(false, true))
        r.recheck.afterEvent(false)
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
        r.recheck.afterEvent(false)
        assertTrue(r.pending != null)
        r.recheck.afterEvent(true) // пришло событие и оно удалось
        assertNull(r.pending)
        assertEquals(listOf("unseen", "recovered_event"), r.journal)
        // новая серия неудач после восстановления — это снова «первая» неудача: запись о ней есть, таймер снова с 1 с
        r.recheck.afterEvent(false)
        assertEquals(2, r.journal.count { it == "unseen" })
        assertEquals(1_000L, r.delays.last())
    }

    @Test
    fun `a new event while retries are running restarts the schedule from 1 second`() {
        val r = Rig()
        r.recheck.afterEvent(false)
        r.fire()
        r.fire() // таймер ждёт 4 с
        assertEquals(listOf(1_000L, 2_000L, 4_000L), r.delays)
        r.recheck.afterEvent(false) // новое событие тоже неудачно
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
                    recheck.afterEvent(false) // новое событие пришло, пока шёл круг
                }
                true
            },
            onFirstFailure = { journal.add("unseen") },
            onRecovered = { journal.add("recovered") },
        )
        recheck.afterEvent(false)
        val first = pending!!
        pending = null
        first() // круг старого поколения
        assertEquals(listOf("unseen"), journal, "результат старого круга выброшен: «восстановилось» не пишем")
        assertTrue(pending != null, "новое поколение держит свой таймер")
    }

    @Test
    fun `reset (service stopped, core unsubscribed) cancels the timer and forgets the failures`() {
        val r = Rig()
        r.recheck.afterEvent(false)
        r.recheck.reset()
        assertNull(r.pending)
        // следующая неудача — снова «первая»: запись о ней есть
        r.recheck.afterEvent(false)
        assertEquals(listOf("unseen", "unseen"), r.journal)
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
        recheck.afterEvent(false)
        pending!!.invoke() // не бросает
        assertEquals(listOf("unseen"), journal)
        assertTrue(pending != null, "следующий повтор поставлен")
    }

    @Test
    fun `the pauses are the ones of the brief`() {
        assertEquals(listOf(1_000L, 2_000L, 4_000L, 8_000L), NetworkRecheck.DELAYS_MS)
    }
}
