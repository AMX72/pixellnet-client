package com.hiddify.hiddify.bg.policy

/**
 * T-027, шаг 7б, (0): `DefaultNetworkMonitor.checkDefaultInterfaceUpdate` — сообщить ядру об интерфейсе сети по умолчанию.
 *
 * Интерфейс сразу после смены сети бывает ещё не виден (`NetworkInterface.getByName` бросает или отдаёт `null`): до
 * [ATTEMPTS] попыток с паузой [PAUSE_MS]. Как только индекс получен, ядру сообщаем РОВНО ОДИН раз и выходим.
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
     * @param lookupIndex индекс интерфейса; исключение — «пока не виден»
     * @param notify сообщить ядру индекс (исключения отсюда не гасятся: как и раньше, это сбой ядра, а не «пока не виден»)
     * @param sleep пауза между попытками
     * @return `true`, если ядру сообщили
     */
    fun run(lookupIndex: () -> Int, notify: (Int) -> Unit, sleep: (Long) -> Unit): Boolean {
        for (attempt in 0 until ATTEMPTS) {
            val index = try {
                lookupIndex()
            } catch (e: Exception) {
                sleep(PAUSE_MS)
                continue
            }
            notify(index)
            return true
        }
        return false
    }
}
