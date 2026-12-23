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

    @Test
    fun `review 3 - the core listener is volatile, it is set from the Go thread and read from the network threads`() {
        assertTrue(monitor.contains("@Volatile\n    private var listener: InterfaceUpdateListener? = null"), "поле listener")
        // и остальные поля, которые читают из двух потоков, тоже
        for (field in listOf("var defaultNetwork: Network? = null", "private var lastWhy = ", "private var running = false")) {
            val at = monitor.indexOf(field)
            assertTrue(at > 0 && monitor.substring(0, at).trimEnd().endsWith("@Volatile"), "нет @Volatile у «$field»")
        }
    }

    // ------------------------------------------------------------ ревью, п. 5: «некому сообщать» — не Told

    @Test
    fun `review 5 - no core listener and a stopped monitor answer Idle, and Told comes only from a real update`() {
        assertEquals(3, Regex("""return NetReport\.Idle""").findAll(monitor).count(), "остановлен; нет слушателя в круге; нет слушателя в самой проверке")
        assertEquals(2, Regex("""NetReport\.Told\b""").findAll(monitor).count(), "Told: проверка adopted и результат проверки")
        assertTrue(monitor.contains("val listener = listener ?: return NetReport.Idle"), "нет слушателя ядра")
        assertFalse(Regex("""return NetReport\.Told\s*(//.*)?\n""").containsMatchIn(monitor), "голого `return NetReport.Told` быть не должно")
        assertTrue(monitor.contains("return if (told) NetReport.Told else NetReport.NotTold"))
    }

    // ------------------------------------------------------------ ревью, п. 4: «adopted» — со второго взгляда и после Told

    @Test
    fun `review 4 - the system network is taken at the second look only, a real callback and stop forget the candidate`() {
        val current = monitor.substringAfter("private fun reportCurrent(): NetReport {").substringBefore("private fun systemDefaultNetwork()")
        val seen = current.indexOf("if (!adoption.seen(system)) return NetReport.Waiting")
        val adopt = current.indexOf("DefaultNetworkListener.adopt(network)")
        assertTrue(seen in 0 until adopt, "второй взгляд — до передачи сети актору\n$current")
        assertTrue(monitor.contains("private val adoption = AdoptionConfirm<Network>()"))
        // настоящий колбэк и остановка сбрасывают кандидата; круг с известной сетью — тоже
        assertTrue(monitor.substringAfter("suspend fun start() {").substringBefore("suspend fun stop()").contains("adoption.clear()"))
        assertTrue(monitor.substringAfter("suspend fun stop() {").substringBefore("suspend fun require()").contains("adoption.clear()"))
        assertTrue(current.contains("} else {\n            adoption.clear()"), current)
        // start(): сброс — ДО записи сети из колбэка
        val cb = monitor.substringAfter("suspend fun start() {").substringBefore("defaultNetwork = if")
        assertTrue(cb.indexOf("adoption.clear()") in 0 until cb.indexOf("defaultNetwork = it"), cb)
    }

    @Test
    fun `review 4 - the adopted record is written only after the core was told, in one place`() {
        val current = monitor.substringAfter("private fun reportCurrent(): NetReport {").substringBefore("private fun systemDefaultNetwork()")
        assertTrue(current.contains("val report = checkDefaultInterfaceUpdate(network)"), current)
        assertTrue(current.contains("if (adopted && report == NetReport.Told) journalAdopted()"), current)
        assertTrue(current.indexOf("val report = checkDefaultInterfaceUpdate(network)") < current.indexOf("journalAdopted()"))
        assertEquals(2, Regex("""journalAdopted\(\)""").findAll(monitor).count(), "объявление и один вызов")
        // запись NET_ADOPTED — только внутри journalAdopted
        assertEquals(1, Regex("""ServiceEventRules\.NET_ADOPTED""").findAll(monitor).count())
        val journal = monitor.substringAfter("private fun journalAdopted() {").substringBefore("private fun systemDefaultNetwork()")
        assertTrue(journal.contains("ServiceEventLog.record(ServiceEventRules.NET_ADOPTED, ServiceSource.NETWORK)"), journal)
    }

    // ------------------------------------------------------------ ревью, п. 2: остановка монитора

    @Test
    fun `review 2 - stop goes not-running first, then leaves the network, and only then drops the timer`() {
        val stop = monitor.substringAfter("suspend fun stop() {").substringBefore("suspend fun require()")
        val off = stop.indexOf("running = false")
        val leave = stop.indexOf("DefaultNetworkListener.stop(this)")
        val reset = stop.indexOf("recheck.reset()")
        assertTrue(off in 0 until leave && leave < reset, "running=false, потом отписка от сети, потом reset (раньше reset стоял первым)\n$stop")
    }

    @Test
    fun `review 2 - the flag is volatile, is raised first in start, and every task that can run after stop looks at it`() {
        assertTrue(monitor.contains("@Volatile\n    private var running = false"), "флаг читают поток сети и служба")
        val start = monitor.substringAfter("suspend fun start() {").substringBefore("suspend fun stop()")
        assertTrue(start.trimStart().startsWith("running = true"), "флаг поднят до отписки-подписки на сеть\n$start")
        // пересчёт по экрану и Doze: и при постановке, и уже в очереди потока сети
        val now = monitor.substringAfter("fun recheckNow() {").substringBefore("private fun reportCurrent()")
        assertTrue(now.trimStart().startsWith("if (!running) return"), now)
        assertTrue(now.contains("if (!running || listener == null) return@post"), now)
        // круг по таймеру и по экрану: первая строка
        val current = monitor.substringAfter("private fun reportCurrent(): NetReport {").substringBefore("private fun systemDefaultNetwork()")
        assertTrue(current.trimStart().startsWith("if (!running) return"), current)
    }

    // ------------------------------------------------------------ A3: сторож

    private val box = Src.code("bg/BoxService.kt")

    @Test
    fun `A3 - the screen turning on and the end of Doze each ask the monitor for one recount`() {
        // приёмник службы слушает SCREEN_ON и по нему зовёт пересчёт
        val filter = box.substringAfter("ContextCompat.registerReceiver(service, receiver, IntentFilter().apply {").substringBefore("RECEIVER_NOT_EXPORTED")
        assertTrue(filter.contains("addAction(Intent.ACTION_SCREEN_ON)"), filter)
        val receiver = box.substringAfter("private val receiver = object : BroadcastReceiver() {").substringBefore("private var activeProfileName")
        val screen = receiver.substringAfter("Intent.ACTION_SCREEN_ON -> {").substringBefore("}")
        assertTrue(screen.contains("DefaultNetworkMonitor.recheckNow()"), screen)
        // выход из Doze: после Mobile.wake(), вход в Doze — ничего не делаем
        val idle = box.substringAfter("private fun serviceUpdateIdleMode() {").substringBefore("private fun stopFrom(")
        val awake = idle.substringAfter("} else {")
        assertTrue(awake.contains("Mobile.wake()") && awake.contains("DefaultNetworkMonitor.recheckNow()"), idle)
        assertTrue(awake.indexOf("Mobile.wake()") < awake.indexOf("DefaultNetworkMonitor.recheckNow()"), idle)
        assertFalse(idle.substringBefore("} else {").contains("recheckNow"), "в Doze пересчёта нет: там и сети-то нет")
        // и больше пересчёт никто не зовёт: два места в службе, ни одного другого
        assertEquals(2, Regex("""DefaultNetworkMonitor\.recheckNow\(\)""").findAll(box).count())
    }

    @Test
    fun `A3 - the recount runs on the network thread and does nothing while the core is not subscribed`() {
        val now = monitor.substringAfter("fun recheckNow() {").substringBefore("private fun reportCurrent()")
        assertTrue(now.contains("DefaultNetworkListener.post {"), "приёмник вещания — на главном потоке, круг спит и зовёт ядро: нужен поток сети\n$now")
        assertTrue(now.contains("listener == null) return@post"), now)
        assertTrue(now.contains("recheck.afterEvent(reportCurrent())"), now)
        assertTrue(listener.contains("fun post(task: () -> Unit) {"), listener)
        assertTrue(listener.substringAfter("fun post(task: () -> Unit) {").substringBefore("private").contains("callbackHandler.post {"))
    }

    @Test
    fun `A3 - the watchdog never repeats the no-network message to the core, and takes the system network only when it has none`() {
        // «сети нет» ядру шлёт ОДНО место — круг по событию; каждое такое сообщение в ядре — пауза сети и повторная проверка каналов
        assertEquals(1, Regex("""-1, false, false""").findAll(monitor).count())
        val current = monitor.substringAfter("private fun reportCurrent(): NetReport {").substringBefore("private fun systemDefaultNetwork()")
        assertFalse(current.contains("updateDefaultInterface("), current)
        assertFalse(current.contains("-1"), current)
        assertTrue(current.contains("val network = defaultNetwork") || current.contains("var network = defaultNetwork"), current)
        // чужую сеть берём только когда своей нет
        assertTrue(current.contains("if (network == null) {"), current)
        assertTrue(current.contains("val system = systemDefaultNetwork()"), current)
        // у системы спрашиваем сеть без VPN: свой туннель за «сеть» не считаем
        val system = monitor.substringAfter("private fun systemDefaultNetwork(): Network? {").substringBefore("private fun checkDefaultInterfaceUpdate(")
        assertTrue(system.contains("Application.connectivity.activeNetwork"), system)
        assertTrue(system.contains("NetworkCapabilities.TRANSPORT_VPN"), system)
        assertTrue(system.contains("Build.VERSION_CODES.M"), system)
    }

    @Test
    fun `A3 - every kind of circle result is told to the recheck, and the timer is the one and only`() {
        // ожидание сети идёт через те же `afterEvent` и `attempt`: ни отдельного таймера, ни второго Handler
        assertFalse(monitor.contains("Handler("), "второго таймера нет")
        assertFalse(monitor.contains("Timer("), "второго таймера нет")
        assertFalse(monitor.contains("GlobalScope.launch") && monitor.contains("delay("), "и корутинного тоже")
        assertEquals(1, Regex("""NetworkRecheck\(""").findAll(monitor).count())
        assertEquals(1, Regex("""postDelayed\(""").findAll(monitor).count())
    }
}
