package com.hiddify.hiddify.bg.policy

/**
 * T-038, A1: что делать, когда ядру не удалось сообщить об интерфейсе сети (`InterfaceUpdateRetry.run` вернул `false`).
 *
 * Раньше здесь был тихий выход: ядро оставалось на прежнем состоянии («сети нет» или «старая сеть») до следующего
 * сетевого события. Для Wi-Fi следующее событие приходит редко, так что состояние могло держаться сколько угодно.
 *
 * Теперь:
 *  - первая неудача подряд — запись в журнал ([onFirstFailure]); дальше только в logcat;
 *  - один отложенный повтор — через 1, 2, 4, 8 с ([DELAYS_MS]); таймер ОДИН: любое новое сетевое событие снимает его
 *    ([afterEvent]), потому что само делает свежий круг по актуальной сети;
 *  - удачный повтор после неудачи — запись «восстановилось» ([onRecovered]);
 *  - все повторы подряд не удались — [onGiveUp] (только logcat), дальше ждём следующего сетевого события, как и раньше.
 *
 * В обычной работе (круг удался с первого раза) ничего не запускается: таймера нет, записей нет.
 *
 * Чистый Kotlin, без android.*: файл компилирует и приложение, и `android/contract-tests`. Таймер и круг — в
 * `DefaultNetworkMonitor`. Круг и таймер идут на одном потоке сетевых событий (см. `DefaultNetworkListener`), но счётчик
 * поколений защищает и от гонки: отложенный круг, пережитый новым событием, свой результат выбрасывает.
 */
class NetworkRecheck(
    /** Поставить [task] через `delayMs`; прежнюю отложенную задачу снимает вызывающий через [cancelScheduled]. */
    private val schedule: (delayMs: Long, task: () -> Unit) -> Unit,
    private val cancelScheduled: () -> Unit,
    /** Свежий круг по актуальной сети. `true` — ядро в курсе. Исключение — как неудача. */
    private val attempt: () -> Boolean,
    private val onFirstFailure: () -> Unit = {},
    private val onRecovered: (byTimer: Boolean) -> Unit = {},
    private val onGiveUp: () -> Unit = {},
) {
    companion object {
        /** Паузы перед повторами после неудачи. */
        val DELAYS_MS: List<Long> = listOf(1_000L, 2_000L, 4_000L, 8_000L)
    }

    /** Поколение: любое событие и [reset] увеличивают его, и отложенный круг прежнего поколения свой результат выбрасывает. */
    private var generation = 0

    /** Серия неудач идёт (запись [onFirstFailure] уже сделана, записи [onRecovered] ещё нет). */
    private var failed = false

    /** Какая по счёту пауза из [DELAYS_MS] следующая; новое сетевое событие начинает отсчёт заново. */
    private var step = 0

    /** Круг, запущенный сетевым событием (или подпиской ядра), закончился: [told] — `true`, если ядро в курсе. */
    @Synchronized
    fun afterEvent(told: Boolean) {
        generation++
        cancelScheduled()
        step = 0
        settle(told, byTimer = false)
    }

    /** Служба остановлена или ядро отписалось: отложенный повтор снять, серию неудач забыть. */
    @Synchronized
    fun reset() {
        generation++
        cancelScheduled()
        step = 0
        failed = false
    }

    private fun settle(told: Boolean, byTimer: Boolean) {
        if (told) {
            step = 0
            if (failed) {
                failed = false
                onRecovered(byTimer)
            }
            return
        }
        if (!failed) {
            failed = true
            onFirstFailure()
        }
        val delay = DELAYS_MS.getOrNull(step++)
        if (delay == null) {
            onGiveUp()
            return
        }
        val mine = generation
        schedule(delay) { tick(mine) }
    }

    private fun tick(mine: Int) {
        synchronized(this) { if (mine != generation) return }
        // круг зовёт ядро: вне замка, чтобы ядро (и его вызовы обратно в Kotlin) не ждали наш замок
        val told = try {
            attempt()
        } catch (e: Exception) {
            false
        }
        synchronized(this) {
            if (mine != generation) return // пока шёл круг, пришло событие: его результат новее
            settle(told, byTimer = true)
        }
    }
}
