package com.hiddify.hiddify.bg

import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.SystemClock
import android.util.Log
import com.hiddify.hiddify.Application
import com.hiddify.core.libbox.InterfaceUpdateListener
import com.hiddify.hiddify.bg.policy.AdoptionConfirm
import com.hiddify.hiddify.bg.policy.InterfaceRef
import com.hiddify.hiddify.bg.policy.InterfaceUpdateRetry
import com.hiddify.hiddify.bg.policy.JournalGate
import com.hiddify.hiddify.bg.policy.NetReport
import com.hiddify.hiddify.bg.policy.NetworkRecheck
import com.hiddify.hiddify.bg.policy.ServiceEventRules
import com.hiddify.hiddify.bg.policy.ServiceSource
import com.hiddify.hiddify.bg.policy.TraceCounters
import com.hiddify.hiddify.constant.Bugs


import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.launch
import java.net.NetworkInterface

object DefaultNetworkMonitor {
    private const val TAG = "A/NetMonitor"

    // T-038, A2: пишется на потоке `network-callback` и из службы (IO), читается и оттуда, и из LocalResolver
    @Volatile
    var defaultNetwork: Network? = null
    // T-038 (ревью): ядро ставит и снимает слушателя со своего потока (Go), читают поток сети и поток колбэков
    @Volatile
    private var listener: InterfaceUpdateListener? = null

    /** T-038 (ревью): сеть системы берём со второго взгляда (см. [reportCurrent]). */
    private val adoption = AdoptionConfirm<Network>()

    /** T-038, A1: токен единственной отложенной задачи повтора (см. [recheck]). */
    private val recheckToken = Any()

    /** T-038, A1: что не сложилось в последней попытке последнего круга (код для журнала). */
    @Volatile
    private var lastWhy = ServiceEventRules.WHY_NO_INTERFACE

    /**
     * T-038 (ревью, п. 6): в `service-events.log` записи монитора сети — не чаще одной пары (или одной записи `adopted`) за
     * 10 минут, иначе дребезжащая сеть вытеснит из кольца на 20 строк записи о запусках и остановках службы. В logcat пишем всё.
     */
    private val journalGate = JournalGate(nowMs = { SystemClock.elapsedRealtime() })

    /**
     * T-038, A1 и A3: самолечение. Круг не смог сообщить ядру интерфейс (A1) или сети по умолчанию нет (A3) — не молчим и
     * не ждём вслепую следующего колбэка Android: запись в журнал при неудаче и повторный круг через 1, 2, 4, 8, 16 с,
     * дальше каждые 30 с, пока ядро не узнает актуальной сети. Логика и числа — `bg/policy/NetworkRecheck.kt` (её гоняют
     * тесты); здесь только склейка с системой.
     */
    private val recheck = NetworkRecheck(
        schedule = { delayMs, task -> DefaultNetworkListener.postDelayed(recheckToken, delayMs, task) },
        cancelScheduled = { DefaultNetworkListener.cancelDelayed(recheckToken) },
        attempt = { reportCurrent() },
        journalGate = journalGate,
        onFirstFailure = { journal ->
            Log.w(TAG, "the core was not told about the default network interface (${lastWhy}): will retry (journal=$journal)")
            if (journal) {
                ServiceEventLog.record(ServiceEventRules.netUnseen(lastWhy), ServiceSource.NETWORK)
            }
        },
        onRecovered = { byTimer, journal ->
            Log.i(TAG, "the core was told about the default network interface after a failure (by_timer=$byTimer, journal=$journal)")
            if (journal) {
                ServiceEventLog.record(ServiceEventRules.netRecovered(byTimer), ServiceSource.NETWORK)
            }
        },
    )

    /**
     * T-038 (ревью): монитор запущен между [start] и [stop]. Таймер сторожа, пересчёт по экрану и Doze, которые успели встать в
     * очередь потока сети до остановки, после неё ничего не делают: иначе они брали бы сеть и звали ядро уже без монитора.
     */
    @Volatile
    private var running = false

    suspend fun start() {
        running = true
        DefaultNetworkListener.start(this) {
            // T-027, 7б: счётчик сетевых событий для прибора cpu-trace.log (bg/CpuTraceRunner.kt)
            TraceCounters.netEvents.incrementAndGet()
            adoption.clear()
            defaultNetwork = it
            recheck.afterEvent(checkDefaultInterfaceUpdate(it))
        }
        defaultNetwork = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Application.connectivity.activeNetwork
        } else {
            DefaultNetworkListener.get()
        }
    }

    suspend fun stop() {
        // T-038 (ревью): порядок важен. Сначала «не работаем» (уже стоящие в очереди задачи станут пустыми), потом отписка от
        // сети (колбэков больше нет и никто не поставит таймер заново), и только потом снимаем таймер и серию неудач. Раньше
        // таймер снимался до отписки: колбэк, пришедший между ними, ставил его снова.
        running = false
        adoption.clear()
        DefaultNetworkListener.stop(this)
        recheck.reset()
    }

    suspend fun require(): Network {
        val network = defaultNetwork
        if (network != null) {
            return network
        }
        return DefaultNetworkListener.get()
    }

    fun setListener(listener: InterfaceUpdateListener?) {
        this.listener = listener
        recheck.afterEvent(checkDefaultInterfaceUpdate(defaultNetwork))
    }

    /**
     * T-038, A3: экран включился или устройство вышло из Doze (зовёт `BoxService`). Если ядро в курсе актуальной сети — круг
     * ничего не меняет (ядро отбрасывает повтор того же интерфейса); если нет — исправляет и пишет в журнал. Работает на
     * потоке колбэков сети: приёмник вещания живёт на главном, а круг спит и зовёт ядро.
     */
    fun recheckNow() {
        if (!running) return
        DefaultNetworkListener.post {
            if (!running || listener == null) return@post
            recheck.afterEvent(reportCurrent())
        }
    }

    /**
     * T-038, A3: свежий круг по актуальной сети (повтор по таймеру, экран, Doze). Если монитор считает, что сети нет
     * (`defaultNetwork == null`), а система держит ту же живую сеть и на втором взгляде подряд — колбэк `onAvailable`
     * потерялся, берём сеть у системы (и сообщаем её актору слушателя). Ядру «сети нет» повторно НЕ шлём: каждое такое сообщение в ядре — пауза сети, запись в журнал и повторная проверка
     * каналов (пачка соединений к входу).
     */
    private fun reportCurrent(): NetReport {
        if (!running) return NetReport.Idle // монитор остановлен: ни сеть брать, ни ядро звать
        var network = defaultNetwork
        var adopted = false
        if (network == null) {
            if (listener == null) return NetReport.Idle
            val system = systemDefaultNetwork()
            // T-038 (ревью): берём только со ВТОРОГО взгляда. Колбэк мог просто запаздывать (обычная смена сети), и принять это
            // за «потерян» нельзя; настоящий колбэк за это время запомненное сбросит (см. start()). См. AdoptionConfirm.
            if (!adoption.seen(system)) return NetReport.Waiting
            network = system ?: return NetReport.Waiting
            // T-038 (ревью): сеть должен знать и актор слушателя. Иначе позднейший onLost по ней им отбросится (он действует
            // только на известную сеть), и ядру «сети нет» не уйдёт. Не принял — актор уже получил настоящий колбэк (он сам
            // сообщит о сети и снимет наш таймер) либо монитор остановлен: ничего не берём.
            if (!DefaultNetworkListener.adopt(network)) return NetReport.Waiting
            defaultNetwork = network
            adopted = true
        } else {
            adoption.clear()
        }
        val report = checkDefaultInterfaceUpdate(network)
        // T-038 (ревью): в журнал — только когда ядро действительно узнало сеть; не узнало — запись сделает серия неудач
        if (adopted && report == NetReport.Told) journalAdopted()
        return report
    }

    /** Сторож взял сеть у системы и ядро её узнало: колбэк `onAvailable` потерялся (запись — прямое доказательство). */
    private fun journalAdopted() {
        Log.w(TAG, "the monitor had no default network, the system had one for two looks in a row: adopted, the core was told")
        if (journalGate.tryOpen()) {
            ServiceEventLog.record(ServiceEventRules.NET_ADOPTED, ServiceSource.NETWORK)
        }
    }

    /** Сеть по умолчанию по версии системы, но не VPN (так в upstream SFA): свой туннель за «сеть» не считаем. */
    private fun systemDefaultNetwork(): Network? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return null
        val network = Application.connectivity.activeNetwork ?: return null
        val capabilities = Application.connectivity.getNetworkCapabilities(network) ?: return null
        return if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) null else network
    }

    /**
     * Сообщить ядру об интерфейсе сети.
     *
     * @return [NetReport.Told] — ядро узнало сеть; [NetReport.Idle] — сообщать некому (ядро не подписано), ничего не сделано
     *   и «узнало» говорить нельзя (T-038, ревью: иначе серия неудач закрылась бы ложной записью «восстановилось»);
     *   [NetReport.NotTold] — сеть есть, а интерфейс за все попытки получить не удалось: ядро НЕ узнало (T-038, A1: раньше это был тихий выход);
     *   [NetReport.Waiting] — сети нет, ядру об этом сообщено.
     */
    private fun checkDefaultInterfaceUpdate(newNetwork: Network?): NetReport {
        val listener = listener ?: return NetReport.Idle
        if (newNetwork == null) {
            listener.updateDefaultInterface("", -1, false, false)
            return NetReport.Waiting
        }
        // T-027, 7б: ядру сообщаем ОДИН раз. В линии 0.1.x здесь потерялся `break`: цикл после успеха звал
        // updateDefaultInterface все 10 раз (каждый вызов — полный обход сетей в getInterfaces()). Логика цикла — в
        // bg/policy/InterfaceUpdateRetry.kt (его гоняют тесты): успех — одно сообщение и выход.
        // T-038, A1: свойства сети берём ВНУТРИ попытки (как upstream SFA), результат читаем (см. [recheck]).
        val told = InterfaceUpdateRetry.run(
            lookup = {
                val props = Application.connectivity.getLinkProperties(newNetwork)
                if (props == null) {
                    lastWhy = ServiceEventRules.WHY_NO_LINK_PROPS
                    throw IllegalStateException("link properties are not available yet")
                }
                lastWhy = ServiceEventRules.WHY_NO_INTERFACE
                val name = props.interfaceName ?: throw IllegalStateException("no interface name")
                InterfaceRef(name, NetworkInterface.getByName(name).index)
            },
            notify = { ref ->
                TraceCounters.ifaceUpdates.incrementAndGet()
                listener.updateDefaultInterface(ref.name, ref.index, false, false)
            },
            sleep = { Thread.sleep(it) },
        )
        return if (told) NetReport.Told else NetReport.NotTold
    }
}
