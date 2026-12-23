package com.hiddify.hiddify.bg.policy

/** Результат одного круга «сообщить ядру о сети по умолчанию». */
enum class NetReport {
    /** Ядро в курсе: интерфейс передан. */
    Told,

    /**
     * Сообщать некому: ядро не подписано (или монитор остановлен). Ядру ничего не сказано, поэтому это НЕ [Told]: серия неудач
     * закрывается молча, без записи «восстановилось» (T-038, ревью, п. 5), и таймер не ставится.
     */
    Idle,

    /** Сеть есть, а интерфейс за все попытки получить не удалось: ядро НЕ узнало (T-038, A1). */
    NotTold,

    /**
     * Сети по умолчанию сейчас нет (T-038, A3). Ядру «сети нет» уже сказано при потере, повторно не шлём (каждое такое
     * сообщение в ядре — пауза сети, запись в журнал и повторная проверка каналов). Ждём: вдруг колбэк `onAvailable` потерялся.
     */
    Waiting,
}

/**
 * T-038, A1 и A3: самолечение монитора сети — что делать, когда ядро не знает актуальной сети.
 *
 * Раньше состояние «сети нет» или «старая сеть» в ядре могло держаться сколько угодно: исправить его мог только следующий
 * колбэк Android, а для Wi-Fi он приходит редко, и таймера самолечения не было. Теперь:
 *  - [NetReport.NotTold] (A1): первая неудача серии — запись в журнал ([onFirstFailure]), дальше только в logcat;
 *  - [NetReport.Waiting] (A3): сети по умолчанию нет — тихо ждём, без записей;
 *  - в обоих случаях один отложенный повтор с нарастающей паузой 1, 2, 4, 8, 16 с, дальше каждые 30 с ([delayMs]).
 *    Таймер ОДИН: любое новое сетевое событие снимает его ([afterEvent]), потому что само делает свежий круг по актуальной сети;
 *  - удачный круг после неудачи — запись «восстановилось» ([onRecovered]), таймер останавливается;
 *  - [NetReport.Idle] (ядро не подписано, монитор остановлен) — не «удача»: таймера нет, серия закрыта молча, записи нет.
 *
 * В обычной работе (круг удался с первого раза) ничего не запускается: таймера нет, записей нет. Таймер живёт только пока
 * ядро не знает актуальной сети; цена одного тика — несколько вызовов системы, а сам таймер идёт по `uptimeMillis` и
 * спящий процессор не будит.
 *
 * Чистый Kotlin, без android.*: файл компилирует и приложение, и `android/contract-tests`. Сам круг, таймер и потоки — в
 * `DefaultNetworkMonitor` и `DefaultNetworkListener`. Круг и таймер идут на одном потоке (`network-callback`), но счётчик
 * поколений защищает и от гонки: отложенный круг, пережитый новым событием, свой результат выбрасывает.
 */
class NetworkRecheck(
    /** Поставить [task] через `delayMs`; прежнюю отложенную задачу снимает вызывающий через [cancelScheduled]. */
    private val schedule: (delayMs: Long, task: () -> Unit) -> Unit,
    private val cancelScheduled: () -> Unit,
    /** Свежий круг по актуальной сети. Исключение — как [NetReport.NotTold]. */
    private val attempt: () -> NetReport,
    private val onFirstFailure: () -> Unit = {},
    private val onRecovered: (byTimer: Boolean) -> Unit = {},
) {
    companion object {
        /** Первые паузы между повторами; дальше — [CAP_MS]. */
        val DELAYS_MS: List<Long> = listOf(1_000L, 2_000L, 4_000L, 8_000L, 16_000L)

        /** Потолок паузы: дольше 30 с ядро не остаётся без проверки. */
        const val CAP_MS = 30_000L

        /** Пауза перед повтором номер [step] (с нуля). */
        fun delayMs(step: Int): Long = DELAYS_MS.getOrNull(step) ?: CAP_MS
    }

    /** Поколение: любое событие и [reset] увеличивают его, и отложенный круг прежнего поколения свой результат выбрасывает. */
    private var generation = 0

    /** Серия неудач идёт (запись [onFirstFailure] уже сделана, записи [onRecovered] ещё нет). */
    private var failed = false

    /** Какая по счёту пауза следующая; новое сетевое событие начинает отсчёт заново. */
    private var step = 0

    /** Круг, запущенный сетевым событием (или подпиской ядра, экраном, Doze), закончился с результатом [report]. */
    @Synchronized
    fun afterEvent(report: NetReport) {
        generation++
        cancelScheduled()
        step = 0
        settle(report, byTimer = false)
    }

    /** Служба остановлена или ядро отписалось: отложенный повтор снять, серию неудач забыть. */
    @Synchronized
    fun reset() {
        generation++
        cancelScheduled()
        step = 0
        failed = false
    }

    private fun settle(report: NetReport, byTimer: Boolean) {
        when (report) {
            NetReport.Told -> {
                step = 0
                if (failed) {
                    failed = false
                    onRecovered(byTimer)
                }
            }

            NetReport.NotTold -> {
                if (!failed) {
                    failed = true
                    onFirstFailure()
                }
                arm()
            }

            NetReport.Waiting -> arm()

            NetReport.Idle -> {
                // некому сообщать: ни повтора, ни записи; серия неудач (если шла) кончилась без «восстановилось»
                step = 0
                failed = false
            }
        }
    }

    private fun arm() {
        val delay = delayMs(step)
        if (step < DELAYS_MS.size) step++ // дальше потолок: счётчик не растёт
        val mine = generation
        schedule(delay) { tick(mine) }
    }

    private fun tick(mine: Int) {
        synchronized(this) { if (mine != generation) return }
        // круг зовёт ядро: вне замка, чтобы ядро (и его вызовы обратно в Kotlin) не ждали наш замок
        val report = try {
            attempt()
        } catch (e: Exception) {
            NetReport.NotTold
        }
        synchronized(this) {
            if (mine != generation) return // пока шёл круг, пришло событие: его результат новее
            settle(report, byTimer = true)
        }
    }
}
