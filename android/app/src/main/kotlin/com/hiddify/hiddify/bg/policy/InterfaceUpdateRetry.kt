package com.hiddify.hiddify.bg.policy

/** Интерфейс сети, как его ждёт ядро: имя и индекс. */
class InterfaceRef(val name: String, val index: Int)

/**
 * T-027, шаг 7б, (0) и T-038, A1: `DefaultNetworkMonitor` — сообщить ядру об интерфейсе сети по умолчанию.
 *
 * Свойства сети и интерфейс сразу после смены сети бывают ещё не видны (`getLinkProperties` отдаёт `null`,
 * `NetworkInterface.getByName` бросает или отдаёт `null`): до [ATTEMPTS] попыток с паузой [PAUSE_MS]. СВОЙСТВА СЕТИ БЕРЁМ
 * ВНУТРИ КАЖДОЙ ПОПЫТКИ (T-038, A1; так в upstream SFA с 19.04.2026, `ea63fb0f`): раньше `getLinkProperties(...) ?: return`
 * стоял до цикла, и «свойств ещё нет» молча пропускало обновление — ядро оставалось на прежнем состоянии до следующего
 * сетевого события, которого могло не быть. Как только интерфейс получен, ядру сообщаем РОВНО ОДИН раз и выходим.
 *
 * Результат читает вызывающий: `false` — за все попытки интерфейс не получен, ядро НЕ узнало; это не «тихий выход», а повод для
 * записи в журнал и отложенного повтора (`NetworkRecheck`).
 *
 * Было (линия 0.1.x, 0.1.105 и β): после успеха не было `break`, и цикл звал `updateDefaultInterface` все 10 раз
 * подряд; каждый вызов в ядре сначала просит `getInterfaces()` (перебор всех сетей, `getLinkProperties`,
 * `NetworkInterface.getNetworkInterfaces()`) — десять обходов на каждое сетевое событие (`onAvailable`, каждый
 * `onCapabilitiesChanged`). В прежней линии `main` это было исправлено, в 0.1.x потерялось.
 */
object InterfaceUpdateRetry {
    const val ATTEMPTS = 10
    const val PAUSE_MS = 100L

    /**
     * @param lookup имя и индекс интерфейса; исключение — «пока не виден» (в том числе `null` свойств сети)
     * @param notify сообщить ядру интерфейс (исключения отсюда не гасятся: как и раньше, это сбой ядра, а не «пока не виден»)
     * @param sleep пауза между попытками
     * @return `true`, если ядру сообщили; `false`, если за [ATTEMPTS] попыток интерфейс не получен
     */
    fun run(lookup: () -> InterfaceRef, notify: (InterfaceRef) -> Unit, sleep: (Long) -> Unit): Boolean {
        for (attempt in 0 until ATTEMPTS) {
            val ref = try {
                lookup()
            } catch (e: Exception) {
                sleep(PAUSE_MS)
                continue
            }
            notify(ref)
            return true
        }
        return false
    }
}
