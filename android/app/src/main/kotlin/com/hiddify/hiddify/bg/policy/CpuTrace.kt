package com.hiddify.hiddify.bg.policy

import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * T-027, шаг 7б, (0): прибор «куда уходит процессор при выключенном экране».
 *
 * Зачем: MIUI (`ScreenOffCPUCheckKill`, порог 2,0 % за 25 минут) убила β в 20:53, а кодом и замерами с ПК причину до конца
 * объяснить не удалось (`docs/app2/dokazatelstva/T-027_cpu-v-fone.md`, 5.6). Прибор пишет следующую ночь в файл.
 *
 * Раз в 5 минут, пока служба работает и экран выключен, в `cpu-trace.log` добавляется строка:
 * приращение процессорного времени процесса, пять самых «горячих» потоков из `/proc/self/task`, число сетевых событий,
 * идёт ли опрос уведомления, время последнего включения экрана. Потоки читаются не чаще раза в 5 минут и только при
 * выключенном экране; пока экран включён, прибор молчит и ничего не читает.
 *
 * Шаг 7в (тест 19 показал: тратит ядро, а от чего — не видно): в конец строки дописаны номера горячих потоков (`hot_tid`, `:main` —
 * главный поток процесса), процессор главного потока (`main_cpu`) и байты туннеля за период (`tun_rx`, `tun_tx`, `tun_src`) —
 * см. [TraceFormat.sample] и [TunTraffic]. Начало строки не менялось.
 *
 * T-039: у строки `tick` (и только у неё) есть ещё хвост — пакеты, переключения потоков, `wchan`, ядро и частота, сокеты,
 * строка ядра; он дописан после `tun_src`, см. [TickProbe].
 * Последним в каждой строке `tick` и `end` идёт `cum=` — процессорное время процесса с его запуска, мс; в момент события экрана
 * пишутся строки `scr_off` / `scr_on` с тем же `cum=` (чтобы сверить расчёт MIUI с `exit-info`).
 *
 * Чистый Kotlin, без android.*: часы, чтение `/proc` и файл подставляются. Склейка — `bg/CpuTraceRunner.kt`.
 */
/** [cpu] — ядро процессора, на котором поток выполнялся в последний раз (поле 39 `stat`); `-1` — неизвестно. */
data class ThreadSample(val tid: Int, val name: String, val ticks: Long, val cpu: Int = -1)

data class HotThread(val tid: Int, val name: String, val deltaTicks: Long)

/**
 * Счётчики событий для строки прибора. Растут всегда (две атомарные добавки — дешевле любого условия), читает их только
 * прибор при выключенном экране.
 *  - [netEvents] — вызовы монитора сети по умолчанию (`onAvailable`, каждый `onCapabilitiesChanged`, `onLost`);
 *  - [ifaceUpdates] — из них дошедшие до ядра (`updateDefaultInterface`).
 */
object TraceCounters {
    val netEvents = java.util.concurrent.atomic.AtomicLong()
    val ifaceUpdates = java.util.concurrent.atomic.AtomicLong()
}

object ProcStat {
    /**
     * Разбор `/proc/<pid>/task/<tid>/stat`: `tid (имя) состояние ... utime stime ...`. Имя в скобках может содержать
     * пробелы и скобки, поэтому режем по ПОСЛЕДНЕЙ `)`. После неё поле 3 (состояние) — `rest[0]`, `utime` (поле 14) —
     * `rest[11]`, `stime` (поле 15) — `rest[12]`, `processor` (поле 39) — `rest[36]`. Не разобралось — `null`.
     */
    fun parse(tid: Int, text: String): ThreadSample? {
        val open = text.indexOf('(')
        val close = text.lastIndexOf(')')
        if (open < 0 || close < open) return null
        val name = text.substring(open + 1, close)
        val rest = text.substring(close + 1).trim().split(' ').filter { it.isNotEmpty() }
        if (rest.size < 13) return null
        val utime = rest[11].toLongOrNull() ?: return null
        val stime = rest[12].toLongOrNull() ?: return null
        return ThreadSample(tid, name, utime + stime, rest.getOrNull(36)?.toIntOrNull() ?: -1)
    }
}

object HotThreads {
    /**
     * Самые «горячие» потоки за период: приращение `utime + stime` между двумя снимками. Поток, которого не было в
     * прошлом снимке, считается с нуля (он родился внутри периода). Поток, которого нет в нынешнем, выпал (его процессор
     * ушёл вместе с ним — общий итог по процессу в строке отдельный). Нулевые приращения не показываем.
     */
    fun top(prev: Map<Int, ThreadSample>, cur: Map<Int, ThreadSample>, n: Int = 5): List<HotThread> =
        cur.values
            .map { HotThread(it.tid, it.name, it.ticks - (prev[it.tid]?.ticks ?: 0L)) }
            .filter { it.deltaTicks > 0 }
            .sortedWith(compareByDescending<HotThread> { it.deltaTicks }.thenBy { it.tid })
            .take(n)
}

/**
 * Файл-кольцо: не больше [maxBytes] ни в какой момент. Не помещается — оставляем хвост [keepBytes] с начала строки.
 * Ошибки ввода-вывода гасятся: прибор не должен ронять службу связи.
 */
class RingLog(
    private val file: File,
    private val maxBytes: Long = 200L * 1024,
    private val keepBytes: Long = 100L * 1024,
) {
    companion object {
        /** Строка длиннее этого обрезается (в кольце всегда есть место: `maxBytes - keepBytes` ≫ строки). */
        const val MAX_LINE_BYTES = 2048
    }

    init {
        require(keepBytes in 1 until maxBytes) { "keepBytes должен быть меньше maxBytes" }
        require(maxBytes - keepBytes > MAX_LINE_BYTES) { "в кольце не останется места для строки" }
    }

    fun append(line: String) {
        try {
            var bytes = (line.trimEnd('\n', '\r') + "\n").toByteArray(Charsets.UTF_8)
            if (bytes.size > MAX_LINE_BYTES) {
                bytes = bytes.copyOf(MAX_LINE_BYTES)
                bytes[MAX_LINE_BYTES - 1] = '\n'.code.toByte()
            }
            file.parentFile?.mkdirs()
            val size = if (file.exists()) file.length() else 0L
            if (size + bytes.size > maxBytes) trim()
            file.appendBytes(bytes)
        } catch (e: Exception) {
            // диагностика, не связь
        }
    }

    private fun trim() {
        val all = file.readBytes()
        val from = (all.size - keepBytes).toInt().coerceAtLeast(0)
        var start = from
        if (from > 0) {
            // начинаем с начала строки, а не с её середины
            while (start < all.size && all[start - 1] != '\n'.code.toByte()) start++
        }
        val tmp = File(file.path + ".tmp")
        tmp.writeBytes(all.copyOfRange(start.coerceAtMost(all.size), all.size))
        if (!tmp.renameTo(file)) {
            file.writeBytes(tmp.readBytes())
            tmp.delete()
        }
    }
}

object TraceFormat {
    private fun time(ms: Long, tz: TimeZone): String =
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ssZ", Locale.ROOT).apply { timeZone = tz }.format(Date(ms))

    /** Имя потока без пробелов, запятых, `=` и `:`: строка остаётся разбираемой одним `split`. */
    private fun safe(name: String): String = name.replace(Regex("""[\s,=:]"""), "_")

    fun timeOf(ms: Long, tz: TimeZone): String = time(ms, tz)

    /**
     * `2026-12-08T03:15:02+0500 tick dt=300s cpu=1234ms(0.41%) thr=79 hot=Thread-5:812ms,DefaultDispatch:120ms net=3 if=2
     * poll=0 idle=1 screen_on=2026-12-07T23:40:11+0500 hot_tid=5701:812ms,5702:120ms:main main_cpu=120ms tun_rx=40960
     * tun_tx=2048 tun_src=proc`
     *
     * `net` — сетевые события за период (вызовы монитора сети по умолчанию), `if` — из них дошедшие до ядра
     * (`updateDefaultInterface`), `poll=1` — идёт опрос уведомления, `idle=1` — телефон в Doze, `screen_on=?` — включение
     * экрана с момента запуска процесса не видели.
     *
     * Всё после `screen_on` — шаг 7в, дописано В КОНЕЦ: прежний разбор (`noch_test19.py` до 7в) читает начало строки и хвоста не
     * замечает. Поля хвоста есть всегда, неизвестное — `?`:
     *  - `hot_tid` — те же потоки и в том же порядке, что в `hot`, но с номером потока (`tid`): имён у потоков Go мало
     *    (`Thread-N`, у части — имя процесса), по номеру их различить можно; `:main` — главный поток процесса (`tid == pid`);
     *  - `main_cpu` — процессор главного потока за период (он может не попасть в пятёрку горячих);
     *  - `tun_rx`, `tun_tx` — байты туннеля за период (приращение), `?` — приращения нет (первый отсчёт, другой источник);
     *  - `tun_src` — откуда читали сейчас: `proc`, `sys`, `uid` (запасной, грубее) или `none`.
     */
    fun sample(
        kind: String,
        wallMs: Long,
        dtMs: Long,
        cpuMs: Long,
        threadCount: Int,
        hot: List<HotThread>,
        msPerTick: Long,
        net: Long,
        iface: Long,
        polling: Boolean,
        idle: Boolean,
        lastScreenOnMs: Long,
        tz: TimeZone,
        tun: TunDelta? = null,
        tunSrc: String = TunTraffic.SRC_NONE,
        mainTid: Int = -1,
        mainCpuMs: Long? = null,
    ): String {
        val pct = if (dtMs > 0) String.format(Locale.ROOT, "%.2f%%", cpuMs * 100.0 / dtMs) else "n/a"
        val hotText = if (hot.isEmpty()) "-" else hot.joinToString(",") { "${safe(it.name)}:${it.deltaTicks * msPerTick}ms" }
        val hotTid = if (hot.isEmpty()) "-" else hot.joinToString(",") {
            "${it.tid}:${it.deltaTicks * msPerTick}ms" + if (mainTid > 0 && it.tid == mainTid) ":main" else ""
        }
        val screenOn = if (lastScreenOnMs > 0) time(lastScreenOnMs, tz) else "?"
        return "${time(wallMs, tz)} $kind dt=${dtMs / 1000}s cpu=${cpuMs}ms($pct) thr=$threadCount hot=$hotText " +
            "net=$net if=$iface poll=${if (polling) 1 else 0} idle=${if (idle) 1 else 0} screen_on=$screenOn " +
            "hot_tid=$hotTid main_cpu=${if (mainCpuMs != null) "${mainCpuMs}ms" else "?"} " +
            "tun_rx=${tun?.rx ?: "?"} tun_tx=${tun?.tx ?: "?"} tun_src=$tunSrc"
    }

    fun event(kind: String, wallMs: Long, text: String, tz: TimeZone): String = "${time(wallMs, tz)} $kind $text".trimEnd()
}

/**
 * Один ход прибора. Периоду «экран выключен» соответствует базовый снимок; строка `tick` — приращение с прошлого
 * снимка, `end` — приращение до включения экрана (или остановки службы). Пока экран включён, снимков нет вообще.
 * Не потокобезопасен сам по себе — методы синхронизированы.
 */
class CpuTraceSession(
    private val wallMs: () -> Long,
    private val elapsedMs: () -> Long,
    private val processCpuMs: () -> Long,
    private val readThreads: () -> Map<Int, ThreadSample>,
    private val netEvents: () -> Long,
    private val ifaceUpdates: () -> Long,
    private val isPolling: () -> Boolean,
    private val isDeviceIdle: () -> Boolean,
    private val sink: (String) -> Unit,
    private val ticksPerSecond: Int = 100,
    private val timeZone: TimeZone = TimeZone.getDefault(),
    /** Шаг 7в: байты туннеля на момент снимка (см. [TunTraffic]); `null` — не читается. */
    private val readTun: () -> TunCounters? = { null },
    /** Шаг 7в: номер главного потока процесса (`Process.myPid()`; у главного `tid == pid`); `-1` — неизвестен. */
    private val mainTid: Int = -1,
    /** T-039: добавка к строке `tick`; `null` — без неё. */
    private val probe: TickProbe? = null,
) {
    private class Snapshot(
        val elapsedMs: Long,
        val cpuMs: Long,
        val threads: Map<Int, ThreadSample>,
        val net: Long,
        val iface: Long,
        val tun: TunCounters?,
        /** T-039: только у базы и у отметки `tick` (экран выключен). */
        val counters: TickProbe.Counters?,
    )

    private var base: Snapshot? = null
    private var lastScreenOnMs: Long = 0L

    /** Идёт период «экран выключен». */
    @get:Synchronized
    val periodOpen: Boolean
        get() = base != null

    /** Строка о запуске службы (для разбора: ряд начинается здесь). */
    @Synchronized
    fun serviceStarted(info: String) {
        sink(TraceFormat.event("svc_start", wallMs(), info, timeZone))
    }

    /** Служба остановлена: открытый период закрываем строкой `end`, потом `svc_stop`. */
    @Synchronized
    fun serviceStopped() {
        closePeriod("end")
        sink(TraceFormat.event("svc_stop", wallMs(), "", timeZone))
    }

    /** Экран выключился (или служба поднялась при выключенном экране): снимаем базу. Повторное событие базу не сдвигает. */
    @Synchronized
    fun screenOff() {
        if (base != null) return
        base = snapshot(probed = true)
        probe?.prime()
    }

    /** Экран включился: закрываем период и запоминаем время. */
    @Synchronized
    fun screenOn() {
        lastScreenOnMs = wallMs()
        closePeriod("end")
    }

    /** Событие экрана (не запуск службы): строка с процессорным временем на этот момент. */
    @Synchronized
    fun screenEvent(on: Boolean) {
        sink(TraceFormat.event(if (on) "scr_on" else "scr_off", wallMs(), "cum=${processCpuMs()}", timeZone))
    }

    /** Раз в 5 минут при выключенном экране. `true` — строка записана. При включённом экране не делает ничего. */
    @Synchronized
    fun tick(): Boolean {
        val b = base ?: return false
        val now = snapshot(probed = true)
        write("tick", b, now)
        base = now
        return true
    }

    private fun closePeriod(kind: String) {
        val b = base ?: return
        write(kind, b, snapshot(probed = false))
        base = null
    }

    private fun snapshot(probed: Boolean): Snapshot {
        // байты туннеля — тем же ходом, что и потоки, и так же редко (раз в 5 минут при выключенном экране); сбой чтения — «нет данных»
        val tun = try { readTun() } catch (e: Exception) { null }
        val threads = readThreads()
        val counters = if (probed) probe?.counters(threads.keys) else null
        return Snapshot(elapsedMs(), processCpuMs(), threads, netEvents(), ifaceUpdates(), tun, counters)
    }

    /** Процессор главного потока за период, мс; `null` — главный поток не известен или не виден в одном из снимков. */
    private fun mainCpuMs(from: Snapshot, to: Snapshot): Long? {
        if (mainTid <= 0) return null
        val a = from.threads[mainTid] ?: return null
        val b = to.threads[mainTid] ?: return null
        return ((b.ticks - a.ticks).coerceAtLeast(0)) * (1000L / ticksPerSecond.coerceAtLeast(1))
    }

    private fun write(kind: String, from: Snapshot, to: Snapshot) {
        val hot = HotThreads.top(from.threads, to.threads)
        val line = TraceFormat.sample(
            kind = kind,
            wallMs = wallMs(),
            dtMs = to.elapsedMs - from.elapsedMs,
            cpuMs = to.cpuMs - from.cpuMs,
            threadCount = to.threads.size,
            hot = hot,
            msPerTick = 1000L / ticksPerSecond.coerceAtLeast(1),
            net = to.net - from.net,
            iface = to.iface - from.iface,
            polling = isPolling(),
            idle = isDeviceIdle(),
            lastScreenOnMs = lastScreenOnMs,
            tz = timeZone,
            tun = TunTraffic.delta(from.tun, to.tun),
            tunSrc = to.tun?.src ?: TunTraffic.SRC_NONE,
            mainTid = mainTid,
            mainCpuMs = mainCpuMs(from, to),
        )
        // T-039: хвост — только у `tick` (снимок без счётчиков — это `end`, экран уже включён); сбой добавки строку не отменяет
        val tail = to.counters?.let { counters ->
            try { probe?.tail(hot, from.threads, to.threads, from.counters, counters) } catch (e: Exception) { null }
        }
        sink(listOfNotNull(line, tail, "cum=${to.cpuMs}").joinToString(" "))
    }
}
