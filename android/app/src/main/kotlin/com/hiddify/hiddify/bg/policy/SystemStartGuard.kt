package com.hiddify.hiddify.bg.policy

/**
 * Где лежит журнал системных запусков (в приложении — настройки, в тестах — память). Запись синхронная: процесс, который
 * система запускает по кругу, может умереть сразу после неё, и потерянная запись снимает защиту от цикла.
 */
interface StartLedgerStore {
    fun read(): String
    fun write(value: String)
}

/**
 * T-027, шаг 7б, (а): защита от цикла липких перезапусков.
 *
 * Не больше [MAX_STARTS] системных запусков за [WINDOW_MS]. Четвёртый — отказ: служба гасится (`stopSelf()`,
 * `START_NOT_STICKY`), окну остаётся запись «связь остановлена, нажмите». Журнал сбрасывается:
 *  - после [STABLE_AFTER_MS] работы ядра ([reset] из службы);
 *  - когда человек сам запустил связь.
 *
 * Время — стенные часы (`System.currentTimeMillis()`): журнал переживает смерть процесса. Метки «из будущего»
 * (часы перевели назад) отбрасываются, иначе защита заблокировала бы запуски навсегда.
 */
class SystemStartGuard(private val store: StartLedgerStore) {
    companion object {
        const val MAX_STARTS = 3
        const val WINDOW_MS = 15L * 60 * 1000
        const val STABLE_AFTER_MS = 10L * 60 * 1000
    }

    /** `true` — запуск разрешён и записан; `false` — лимит исчерпан (журнал не растёт). */
    fun tryAdmit(nowMs: Long): Boolean {
        val recent = recent(nowMs)
        if (recent.size >= MAX_STARTS) {
            store.write(join(recent))
            return false
        }
        store.write(join(recent + nowMs))
        return true
    }

    /** Сколько системных запусков записано в окне (для окна и для тестов). */
    fun startsInWindow(nowMs: Long): Int = recent(nowMs).size

    fun reset() {
        store.write("")
    }

    private fun recent(nowMs: Long): List<Long> =
        store.read().split(',')
            .mapNotNull { it.trim().toLongOrNull() }
            .filter { it <= nowMs && nowMs - it < WINDOW_MS }
            .sorted()
            .takeLast(MAX_STARTS)

    private fun join(items: List<Long>): String = items.joinToString(",")
}
