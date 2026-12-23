package com.hiddify.hiddify.bg.policy

/**
 * T-038 (ревью, п. 6): записи монитора сети в `service-events.log` — не чаще одного раза в [GAP_MS] (10 минут).
 *
 * Кольцо журнала — всего 20 строк, и в нём главное — кто и когда запускал и останавливал службу (П-0). Сеть, которая
 * «дребезжит» в неисправном состоянии, иначе вытеснила бы эти записи за час. Затвор открывается один раз на пару
 * `net_unseen` + `net_recovered` (пара пишется вместе или не пишется вообще, см. `NetworkRecheck`) и на одиночную запись
 * `adopted`; закрытая пара остаётся только в logcat.
 *
 * Чистый Kotlin, без android.*: часы подставляются (в приложении — `SystemClock.elapsedRealtime()`, он идёт и во сне и не
 * зависит от перевода времени на телефоне).
 */
class JournalGate(
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val gapMs: Long = GAP_MS,
) {
    companion object {
        /** Не чаще одной записи (пары) за это время. */
        const val GAP_MS = 10L * 60 * 1000
    }

    private var lastOpenedAt: Long? = null

    /** `true` — запись можно делать, и следующая откроется не раньше чем через [GAP_MS]; `false` — слишком скоро. */
    @Synchronized
    fun tryOpen(): Boolean {
        val now = nowMs()
        val last = lastOpenedAt
        // часы пошли назад (у `elapsedRealtime` не бывает, у чужих часов — может): не держим затвор закрытым вечно
        if (last != null && now >= last && now - last < gapMs) return false
        lastOpenedAt = now
        return true
    }
}
