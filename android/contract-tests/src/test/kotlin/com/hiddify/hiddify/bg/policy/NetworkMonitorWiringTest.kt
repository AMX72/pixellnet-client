package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-038, A2: ворота по тексту для `DefaultNetworkListener` и `DefaultNetworkMonitor` — платформенный Kotlin без Android SDK
 * не собрать. Настоящая проверка — на телефоне: Wi-Fi ↔ мобильная сеть, `adb logcat -s A/NetMonitor PXL-SVC`, файл
 * `service-events.log`, и поток `network-callback` в `ps -T`.
 */
class NetworkMonitorWiringTest {
    private val listener = Src.code("bg/DefaultNetworkListener.kt")
    private val monitor = Src.code("bg/DefaultNetworkMonitor.kt")

    // ------------------------------------------------------------ A2: колбэки сети — не на главном потоке

    @Test
    fun `A2 - the network callbacks run on their own thread, never on the main looper`() {
        assertTrue(listener.contains("""HandlerThread("network-callback")"""), "поток колбэков сети")
        assertFalse(listener.contains("Looper.getMainLooper()"), "главный поток колбэкам сети не нужен")
        assertFalse(listener.contains("mainHandler"), "прежнее имя обработчика не осталось")
        assertFalse(listener.contains("import android.os.Looper"))
        // поток создаётся лениво и один (его не пересоздают на каждую регистрацию)
        assertEquals(1, Regex("""HandlerThread\(""").findAll(listener).count())
        assertTrue(listener.contains("private val callbackHandler by lazy {"), listener)
    }

    @Test
    fun `A2 - every registration that can take a handler gets the callback thread`() {
        val register = listener.substringAfter("private fun register() {").substringBefore("private fun unregister()")
        // API 31+, 28–30, 26–27 принимают обработчик — он всегда один и тот же
        assertTrue(Regex("""registerBestMatchingNetworkCallback\(\s*request,\s*Callback,\s*callbackHandler,?\s*\)""").containsMatchIn(register), register)
        assertTrue(register.contains("requestNetwork(request, Callback, callbackHandler)"), register)
        assertTrue(register.contains("registerDefaultNetworkCallback(Callback, callbackHandler)"), register)
        // у API 24–25 и ниже обработчика нет (так в системе) — прежние строки остаются как были
        assertTrue(register.contains("registerDefaultNetworkCallback(Callback)\n"), register)
        assertTrue(register.contains("requestNetwork(request, Callback)\n"), register)
    }

    @Test
    fun `A2 - the callbacks still hand over to the actor and do not call into the UI`() {
        val cb = listener.substringAfter("private object Callback : ConnectivityManager.NetworkCallback() {").substringBefore("private var fallback")
        assertEquals(3, Regex("""networkActor\.send\(""").findAll(cb).count(), "onAvailable, onCapabilitiesChanged, onLost")
        assertFalse(cb.contains("runOnUiThread") || cb.contains("Dispatchers.Main") || cb.contains("Looper"), cb)
    }

    @Test
    fun `A2 - the default network is visible to all the threads that touch it`() {
        assertTrue(monitor.contains("@Volatile\n    var defaultNetwork: Network? = null"), "defaultNetwork пишут поток колбэков и служба, читает ещё и LocalResolver")
    }
}
