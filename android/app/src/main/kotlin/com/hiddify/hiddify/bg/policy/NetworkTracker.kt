package com.hiddify.hiddify.bg.policy

/**
 * T-038 (ревью): что знает актор `DefaultNetworkListener` о сети по умолчанию — состояние и переходы вынесены из актора как
 * есть, без android.* (тип сети [N] — `android.net.Network` в приложении, что угодно в тестах), чтобы переходы гонял тест.
 * Все вызовы идут из одного актора по очереди; сам класс потоков не знает.
 *
 * Переходы — прежние (копия актора Shadowsocks/SFA): [start] регистрирует колбэк системы при первом слушателе и сразу отдаёт
 * ему известную сеть; [put] — новая сеть по умолчанию; [update] и [lost] действуют ТОЛЬКО на ту сеть, которую актор знает.
 * Последнее и есть причина [adopt]: если сторож взял сеть у системы, а актор о ней не знает, то `onLost` по этой сети
 * отбрасывается и ядру «сети нет» не уходит.
 */
class NetworkTracker<N : Any>(
    private val register: () -> Unit,
    private val unregister: () -> Unit,
) {
    private val listeners = LinkedHashMap<Any, (N?) -> Unit>()
    private var network: N? = null
    private val waiting = ArrayList<(N) -> Unit>()

    /** Какую сеть сейчас знает актор (для тестов и журнала). */
    val current: N? get() = network

    fun start(key: Any, listener: (N?) -> Unit) {
        if (listeners.isEmpty()) register()
        listeners[key] = listener
        val known = network
        if (known != null) listener(known)
    }

    /** Отдать сеть [onNetwork], как только она есть (сразу, если актор её знает). */
    fun get(onNetwork: (N) -> Unit) {
        check(listeners.isNotEmpty()) { "Getting network without any listeners is not supported" }
        val known = network
        if (known == null) waiting += onNetwork else onNetwork(known)
    }

    fun stop(key: Any) {
        if (listeners.isNotEmpty() &&
            // was not empty
            listeners.remove(key) != null &&
            listeners.isEmpty()
        ) {
            network = null
            unregister()
        }
    }

    fun put(newNetwork: N) {
        network = newNetwork
        waiting.forEach { it(newNetwork) }
        waiting.clear()
        listeners.values.forEach { it(newNetwork) }
    }

    fun update(updated: N) {
        if (network == updated) listeners.values.forEach { it(updated) }
    }

    fun lost(gone: N) {
        if (network == gone) {
            network = null
            listeners.values.forEach { it(null) }
        }
    }

    /**
     * T-038 (ревью): сторож взял сеть у системы (колбэк `onAvailable` потерялся) — актор должен её знать, иначе позднейший
     * [lost] по ней отбросится. В отличие от [put], слушателей НЕ зовёт: о сети ядру сообщает сам сторож. Ждущих [get] будит.
     *
     * @return `true` — сеть принята; `false` — не принята: слушателей нет (монитор остановлен: чужую сеть не запоминаем,
     *   иначе следующий [start] получил бы устаревшую) или актор уже знает сеть (пришёл настоящий колбэк — ему верим больше).
     */
    fun adopt(adopted: N): Boolean {
        if (listeners.isEmpty() || network != null) return false
        network = adopted
        waiting.forEach { it(adopted) }
        waiting.clear()
        return true
    }
}
