package com.hiddify.hiddify.bg

import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Process
import android.os.SystemClock
import android.system.Os
import android.system.OsConstants
import android.net.TrafficStats
import android.util.Log
import androidx.core.content.ContextCompat
import com.hiddify.hiddify.Application
import com.hiddify.hiddify.BuildConfig
import com.hiddify.hiddify.bg.policy.CpuTraceSession
import com.hiddify.hiddify.bg.policy.ProcStat
import com.hiddify.hiddify.bg.policy.RingLog
import com.hiddify.hiddify.bg.policy.ThreadSample
import com.hiddify.hiddify.bg.policy.TickProbe
import com.hiddify.hiddify.bg.policy.TraceCounters
import com.hiddify.hiddify.bg.policy.TunCounters
import com.hiddify.hiddify.bg.policy.TunTraffic
import com.hiddify.core.mobile.Mobile
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.io.File

/**
 * T-027, шаг 7б, (0): прибор «куда уходит процессор при выключенном экране» — платформенная склейка.
 * Логика (разбор `/proc`, горячие потоки, строка, кольцо) — чистый Kotlin в `bg/policy/CpuTrace.kt`, её гоняют тесты.
 *
 * Живёт, пока служба работает. Пока экран включён — не делает ничего (приёмник `SCREEN_ON/OFF` зарегистрирован, таймера
 * нет). Экран выключился — база и раз в 5 минут строка в `cpu-trace.log`; включился — закрывающая строка.
 *
 * Файл — в `getExternalFilesDir(null)` (`/sdcard/Android/data/<пакет>/files/cpu-trace.log`), а при его отсутствии — во
 * внутренней `filesDir`. Снять без root: `adb pull /sdcard/Android/data/<пакет>/files/cpu-trace.log`. Внутренняя папка
 * приложения для `adb shell run-as` годится, только если сборка отлаживаемая; выпускная (`flutter build apk --release`,
 * как β `com.pxllnet.app.mig`) — нет («package not debuggable»).
 * В файле нет ничего личного: времена, процессорное время, имена потоков (`Thread-5`, `DefaultDispatch`), счётчики пакетов и
 * сокетов (T-039: без адресов).
 */
class CpuTraceRunner(
    private val service: Service,
    private val isPolling: () -> Boolean,
) {
    companion object {
        private const val TAG = "A/CpuTrace"
        const val FILE_NAME = "cpu-trace.log"

        /** Раз в 5 минут и не чаще: потоки процесса (десятки файлов `/proc`) читаем только на этом ходу. */
        const val INTERVAL_MS = 5L * 60 * 1000
    }

    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private var tickJob: Job? = null
    @Volatile
    private var started = false

    /** T-039: вызов ядра и [stop] — по очереди, чтобы `runtimeStats` не пришёлся на время после `Mobile.close`. */
    private val coreLock = Any()
    @Volatile
    private var session: CpuTraceSession? = null

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                Intent.ACTION_SCREEN_ON -> scope.launch {
                    runCatching { session?.screenEvent(on = true) }
                    onScreenOn()
                }
                Intent.ACTION_SCREEN_OFF -> scope.launch {
                    runCatching { session?.screenEvent(on = false) }
                    onScreenOff()
                }
            }
        }
    }

    /** Служба поднялась (повторный вызов ничего не делает). */
    fun start() {
        synchronized(this) {
            if (started) return
            started = true
        }
        ContextCompat.registerReceiver(
            service,
            receiver,
            IntentFilter().apply {
                addAction(Intent.ACTION_SCREEN_ON)
                addAction(Intent.ACTION_SCREEN_OFF)
            },
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        scope.launch {
            try {
                val s = createSession()
                session = s
                val screenOn = Application.powerManager.isInteractive
                s.serviceStarted("pid=${Process.myPid()} v=${BuildConfig.VERSION_NAME} sdk=${Build.VERSION.SDK_INT} screen=${if (screenOn) "on" else "off"}")
                if (screenOn) s.screenOn() else onScreenOff()
            } catch (e: Exception) {
                Log.w(TAG, "start failed: ${e.javaClass.simpleName}")
            }
        }
    }

    fun stop() {
        synchronized(this) {
            if (!started) return
            synchronized(coreLock) { started = false } // после выхода отсюда ядро прибор больше не зовёт
        }
        runCatching { service.unregisterReceiver(receiver) }
        tickJob?.cancel()
        tickJob = null
        scope.launch {
            runCatching { session?.serviceStopped() }
        }
    }

    private fun createSession(): CpuTraceSession {
        val dir = service.getExternalFilesDir(null) ?: service.filesDir
        val file = File(dir, FILE_NAME)
        val ring = RingLog(file, TickProbe.RING_MAX_BYTES, TickProbe.RING_KEEP_BYTES)
        Log.i(TAG, "trace file: ${file.path}")
        return CpuTraceSession(
            wallMs = { System.currentTimeMillis() },
            elapsedMs = { SystemClock.elapsedRealtime() },
            processCpuMs = { Process.getElapsedCpuTime() },
            readThreads = ::readThreads,
            netEvents = { TraceCounters.netEvents.get() },
            ifaceUpdates = { TraceCounters.ifaceUpdates.get() },
            isPolling = isPolling,
            isDeviceIdle = { Application.powerManager.isDeviceIdleMode },
            sink = { ring.append(it) },
            ticksPerSecond = clockTicksPerSecond(),
            readTun = ::readTun,
            mainTid = Process.myPid(), // у главного потока процесса tid == pid
            probe = createProbe(),
        )
    }

    /** T-039: хвост строки `tick` (см. `bg/policy/TickProbe.kt`). Пауза между чтениями `wchan` идёт на потоке IO. */
    private fun createProbe(): TickProbe {
        val uid = Process.myUid()
        return TickProbe(
            readText = ::readTextOrNull,
            readPackets = { TrafficStats.getUidRxPackets(uid) to TrafficStats.getUidTxPackets(uid) },
            uid = uid,
            sleepMs = { Thread.sleep(it) },
            runtimeStats = ::readRuntimeStats,
            // не `Settings` приложения, а системные: MIUI держит здесь список закреплённых в недавних
            readLockedApps = { android.provider.Settings.System.getString(service.contentResolver, "locked_apps") },
            packageName = service.packageName,
            userId = uid / 100_000,
            ignoringBattery = { Application.powerManager.isIgnoringBatteryOptimizations(service.packageName) },
        )
    }

    /**
     * `Mobile.runtimeStats()` есть только в libcore с веткой T-039, поэтому зовём по имени: со старым aar сборка собирается,
     * а в строке будет `rt=?`.
     */
    private fun readRuntimeStats(): String? = synchronized(coreLock) {
        if (!started) return null // служба останавливается: идущий `tick` доходит до конца уже без ядра
        try {
            Mobile::class.java.getMethod("runtimeStats").invoke(null) as? String
        } catch (e: Throwable) {
            null // NoSuchMethodException, UnsatisfiedLinkError и прочее: прибор не роняет службу
        }
    }

    /**
     * Байты туннеля (шаг 7в): `/proc/net/dev` → `/sys/class/net/tunN/statistics` → `TrafficStats` своего uid. Какой источник
     * сработал, пишется в строку (`tun_src`): что из этого закрыто на конкретном телефоне, видно по файлу, а не по догадке.
     */
    private fun readTun(): TunCounters? = TunTraffic.read(
        procNetDev = { readTextOrNull("/proc/net/dev") },
        sys = {
            TunTraffic.readSys(
                listIfaces = { File("/sys/class/net").list()?.toList() },
                readFile = ::readTextOrNull,
            )
        },
        uid = {
            val uid = Process.myUid()
            TunTraffic.fromUid(TrafficStats.getUidRxBytes(uid), TrafficStats.getUidTxBytes(uid))
        },
    )

    private fun readTextOrNull(path: String): String? = try {
        File(path).readText()
    } catch (e: Exception) {
        null // закрыто для приложения (SELinux) или файла нет
    }

    private fun onScreenOff() {
        if (!started) return // остановка пришла раньше, чем поднялся прибор: таймер не заводим
        val s = session ?: return
        s.screenOff()
        tickJob?.cancel()
        tickJob = scope.launch {
            while (isActive) {
                delay(INTERVAL_MS)
                runCatching { s.tick() }
            }
        }
    }

    private fun onScreenOn() {
        tickJob?.cancel()
        tickJob = null
        runCatching { session?.screenOn() }
    }

    /** `utime`/`stime` в `/proc/.../stat` — в тиках; обычно 100 в секунду. */
    private fun clockTicksPerSecond(): Int = try {
        Os.sysconf(OsConstants._SC_CLK_TCK).toInt().coerceAtLeast(1)
    } catch (e: Exception) {
        100
    }

    private fun readThreads(): Map<Int, ThreadSample> {
        val dirs = File("/proc/self/task").listFiles() ?: return emptyMap()
        val out = HashMap<Int, ThreadSample>(dirs.size * 2)
        for (dir in dirs) {
            val tid = dir.name.toIntOrNull() ?: continue
            try {
                ProcStat.parse(tid, File(dir, "stat").readText())?.let { out[tid] = it }
            } catch (e: Exception) {
                // поток успел завершиться
            }
        }
        return out
    }
}
