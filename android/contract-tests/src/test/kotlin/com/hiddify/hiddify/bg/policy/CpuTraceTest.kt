package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.util.TimeZone

/**
 * T-027, шаг 7б, (0): прибор `cpu-trace.log` — раз в 5 минут при выключенном экране, кольцо ≤ 200 КБ, пять самых горячих
 * потоков, дёшево (потоки читаются только на ходу прибора, при включённом экране — ни разу).
 */
class CpuTraceTest {
    @TempDir
    lateinit var tmp: File

    private val utc = TimeZone.getTimeZone("UTC")

    // ------------------------------------------------------------ разбор /proc

    @Test
    fun `a real stat line of a thread parses to name and utime plus stime`() {
        // поля 14 и 15 — utime=120 и stime=30
        val line = "12345 (DefaultDispatch) S 1 12000 0 0 -1 4210752 100 0 0 0 120 30 0 0 20 0 80 0 5000 1 2 3 4"
        val t = ProcStat.parse(12345, line)
        assertNotNull(t)
        assertEquals(ThreadSample(12345, "DefaultDispatch", 150), t)
    }

    @Test
    fun `a name with spaces and brackets is cut by the last bracket`() {
        val line = "77 (Thread-5 (x) y) R 1 1 0 0 -1 0 0 0 0 0 7 3 0 0 20 0 1 0 1 1 1 1 1"
        assertEquals(ThreadSample(77, "Thread-5 (x) y", 10), ProcStat.parse(77, line))
    }

    @Test
    fun `garbage and short lines do not parse`() {
        assertNull(ProcStat.parse(1, ""))
        assertNull(ProcStat.parse(1, "no brackets here"))
        assertNull(ProcStat.parse(1, "1 (x) S 1 2 3"))
        assertNull(ProcStat.parse(1, "1 (x) S 1 2 3 4 5 6 7 8 9 10 abc def 0 0"))
        assertNull(ProcStat.parse(1, ") 1 ("))
    }

    // ------------------------------------------------------------ горячие потоки

    private fun th(vararg p: Triple<Int, String, Long>): Map<Int, ThreadSample> = p.associate { it.first to ThreadSample(it.first, it.second, it.third) }

    @Test
    fun `hot threads are the five with the biggest increase, biggest first`() {
        val prev = th(Triple(1, "a", 100), Triple(2, "b", 100), Triple(3, "c", 100), Triple(4, "d", 100), Triple(5, "e", 100), Triple(6, "f", 100), Triple(7, "g", 100))
        val cur = th(Triple(1, "a", 110), Triple(2, "b", 200), Triple(3, "c", 150), Triple(4, "d", 101), Triple(5, "e", 100), Triple(6, "f", 175), Triple(7, "g", 130))
        val top = HotThreads.top(prev, cur)
        assertEquals(listOf("b", "f", "c", "g", "a"), top.map { it.name })
        assertEquals(listOf(100L, 75L, 50L, 30L, 10L), top.map { it.deltaTicks })
    }

    @Test
    fun `a thread born inside the period counts from zero, a thread that died is not listed, zero increases are hidden`() {
        val prev = th(Triple(1, "old", 50), Triple(2, "dead", 90), Triple(3, "idle", 10))
        val cur = th(Triple(1, "old", 55), Triple(3, "idle", 10), Triple(9, "newborn", 40))
        val top = HotThreads.top(prev, cur)
        assertEquals(listOf("newborn", "old"), top.map { it.name })
        assertEquals(listOf(40L, 5L), top.map { it.deltaTicks })
    }

    @Test
    fun `equal increases keep a stable order by thread id`() {
        val prev = th(Triple(5, "e", 0), Triple(3, "c", 0), Triple(4, "d", 0))
        val cur = th(Triple(5, "e", 9), Triple(3, "c", 9), Triple(4, "d", 9))
        assertEquals(listOf(3, 4, 5), HotThreads.top(prev, cur).map { it.tid })
    }

    // ------------------------------------------------------------ кольцо 200 КБ

    @Test
    fun `the ring never grows past 200 KB and keeps the newest lines`() {
        val f = File(tmp, "files/cpu-trace.log")
        val ring = RingLog(f)
        val line = "x".repeat(300)
        var last = ""
        for (i in 0 until 2000) { // 2000 × 301 байт ≈ 600 КБ — втрое больше кольца
            last = "n=$i $line"
            ring.append(last)
            assertTrue(f.length() <= 200L * 1024, "после строки $i в файле ${f.length()} байт")
        }
        val lines = f.readLines()
        assertEquals(last, lines.last(), "последняя строка на месте")
        assertTrue(lines.size > 300, "кольцо держит сотни строк (≈ 100–200 КБ), а не одну: ${lines.size}")
        // каждая строка цела: ни одна не начинается с середины
        assertTrue(lines.all { it.startsWith("n=") }, "первая строка не оборвана")
        // подряд, без дыр внутри хвоста
        val ids = lines.map { it.substringAfter("n=").substringBefore(' ').toInt() }
        assertEquals((ids.first()..1999).toList(), ids)
    }

    @Test
    fun `the first line after a trim starts at a line border`() {
        val f = File(tmp, "ring.log")
        val ring = RingLog(f, maxBytes = 50_000, keepBytes = 20_000)
        for (i in 0 until 600) ring.append("line-%04d ".format(i) + "y".repeat(90))
        val lines = f.readLines()
        assertTrue(lines.first().startsWith("line-"), lines.first().take(20))
        assertTrue(f.length() <= 50_000)
    }

    @Test
    fun `an over-long line is cut, the file stays a log`() {
        val f = File(tmp, "long.log")
        val ring = RingLog(f)
        ring.append("z".repeat(10_000))
        ring.append("after")
        val lines = f.readLines()
        assertEquals(2, lines.size)
        assertTrue(lines[0].length < 2100)
        assertEquals("after", lines[1])
    }

    @Test
    fun `a write that cannot happen does not throw`() {
        // «файл» — это каталог: запись невозможна, но прибор не должен ронять службу
        val dir = File(tmp, "isdir")
        dir.mkdirs()
        RingLog(dir).append("anything")
        assertTrue(dir.isDirectory)
    }

    @Test
    fun `a ring that could not hold even one line is refused at the start`() {
        org.junit.jupiter.api.Assertions.assertThrows(IllegalArgumentException::class.java) { RingLog(File(tmp, "a"), maxBytes = 1000, keepBytes = 500) }
        org.junit.jupiter.api.Assertions.assertThrows(IllegalArgumentException::class.java) { RingLog(File(tmp, "b"), maxBytes = 100_000, keepBytes = 100_000) }
    }

    // ------------------------------------------------------------ строка

    @Test
    fun `a line carries cpu increment, percent, five hot threads, network counters, poll flag and the last screen on`() {
        val line = TraceFormat.sample(
            kind = "tick", wallMs = 1_700_000_000_000L, dtMs = 300_000, cpuMs = 1_234, threadCount = 79,
            hot = listOf(HotThread(1, "Thread-5", 81), HotThread(2, "Default Dispatch", 12)), msPerTick = 10,
            net = 3, iface = 2, polling = false, idle = true, lastScreenOnMs = 1_699_990_000_000L, tz = utc,
        )
        assertEquals(
            "2023-11-14T22:13:20+0000 tick dt=300s cpu=1234ms(0.41%) thr=79 hot=Thread-5:810ms,Default_Dispatch:120ms " +
                "net=3 if=2 poll=0 idle=1 screen_on=2023-11-14T19:26:40+0000 " +
                "hot_tid=1:810ms,2:120ms main_cpu=? tun_rx=? tun_tx=? tun_src=none",
            line,
        )
    }

    // ------------------------------------------------------------ шаг 7в: хвост строки (потоки по номерам, главный поток, байты туннеля)

    private val oldFormat = Regex(
        """^(\S+) tick dt=(\d+)s cpu=(\d+)ms\(([\d.]+|n/a)%?\) thr=(\d+) hot=(\S+) net=(\S*) if=(\S*) poll=(\d) idle=(\d) screen_on=(\S+)""",
    )

    @Test
    fun `the new fields are only at the end - the start of the line is what the old parser reads`() {
        val line = TraceFormat.sample(
            kind = "tick", wallMs = 1_700_000_000_000L, dtMs = 300_000, cpuMs = 1_234, threadCount = 79,
            hot = listOf(HotThread(10, "Thread-5", 81)), msPerTick = 10, net = 3, iface = 2, polling = false, idle = true,
            lastScreenOnMs = 0L, tz = utc, tun = TunDelta(40_960, 2_048, "proc"), tunSrc = "proc", mainTid = 10, mainCpuMs = 810,
        )
        val m = oldFormat.find(line)
        assertNotNull(m, "прежний разбор должен читать начало строки: $line")
        assertEquals("Thread-5:810ms", m!!.groupValues[6])
        assertEquals("?", m.groupValues[11])
        // всё новое — после screen_on и в одном порядке
        val tail = line.substringAfter(" screen_on=?")
        assertEquals(" hot_tid=10:810ms:main main_cpu=810ms tun_rx=40960 tun_tx=2048 tun_src=proc", tail)
    }

    @Test
    fun `hot thread ids go in the same order as the names, only the thread with tid equal to pid is marked main`() {
        // у потоков Go одинаковые имена (имя процесса): по имени главный не отличить, по номеру — да
        val hot = listOf(HotThread(200, "pxllnet.app.mig", 90), HotThread(100, "pxllnet.app.mig", 40), HotThread(300, "Thread-7", 10))
        val line = TraceFormat.sample("tick", 0L, 300_000, 1_400, 40, hot, 10, 0, 0, false, false, 0L, utc, mainTid = 100)
        assertTrue(line.contains(" hot=pxllnet.app.mig:900ms,pxllnet.app.mig:400ms,Thread-7:100ms "), line)
        assertTrue(line.contains(" hot_tid=200:900ms,100:400ms:main,300:100ms "), line)
    }

    @Test
    fun `an unknown main thread marks nothing as main`() {
        val line = TraceFormat.sample("tick", 0L, 300_000, 100, 4, listOf(HotThread(1, "a", 5)), 10, 0, 0, false, false, 0L, utc)
        assertTrue(line.contains(" hot_tid=1:50ms main_cpu=? "), line)
        assertFalse(line.contains(":main"), line)
        // pid 0 и меньше — тоже «неизвестен», а не совпадение с потоком номер 0
        val zero = TraceFormat.sample("tick", 0L, 300_000, 100, 4, listOf(HotThread(0, "a", 5)), 10, 0, 0, false, false, 0L, utc, mainTid = 0)
        assertFalse(zero.contains(":main"), zero)
    }

    @Test
    fun `no hot threads - a dash in both lists, the tail is still complete`() {
        val line = TraceFormat.sample("end", 0L, 0L, 0L, 5, emptyList(), 10, 0, 0, false, false, 0L, utc)
        assertTrue(line.endsWith(" hot_tid=- main_cpu=? tun_rx=? tun_tx=? tun_src=none"), line)
    }

    @Test
    fun `a full line with five hot threads stays far below the ring line limit`() {
        val hot = (1..5).map { HotThread(20_000 + it, "pxllnet.app.mig", 100_000L) }
        val line = TraceFormat.sample("tick", 1_700_000_000_000L, 300_000, 999_999_999, 999, hot, 10, Long.MAX_VALUE, Long.MAX_VALUE, true, true, 1_699_990_000_000L, utc,
            tun = TunDelta(Long.MAX_VALUE, Long.MAX_VALUE, "proc"), tunSrc = "proc", mainTid = 20_001, mainCpuMs = Long.MAX_VALUE)
        assertTrue(line.toByteArray().size < RingLog.MAX_LINE_BYTES / 2, "${line.length} знаков")
    }

    @Test
    fun `no hot thread and no screen-on mark are written as dash and question mark`() {
        val line = TraceFormat.sample("end", 0L, 0L, 0L, 5, emptyList(), 10, 0, 0, polling = true, idle = false, lastScreenOnMs = 0L, tz = utc)
        assertTrue(line.contains("cpu=0ms(n/a)"), line)
        assertTrue(line.contains("hot=- "), line)
        assertTrue(line.contains("poll=1") && line.contains("screen_on=?"), line)
    }

    // ------------------------------------------------------------ ход прибора

    private class Clock(var wall: Long = 1_700_000_000_000L, var elapsed: Long = 10_000_000L, var cpu: Long = 5_000L) {
        fun advance(ms: Long, cpuMs: Long) {
            wall += ms
            elapsed += ms
            cpu += cpuMs
        }
    }

    private class Rig(val tz: TimeZone, mainTid: Int = -1) {
        val clock = Clock()
        val lines = mutableListOf<String>()
        var threadReads = 0
        var tunReads = 0
        var tun: TunCounters? = null
        var tunFails = false
        var threads: Map<Int, ThreadSample> = mapOf(1 to ThreadSample(1, "main", 100), 2 to ThreadSample(2, "Thread-5", 100))
        var net = 0L
        var iface = 0L
        var polling = false
        var idle = false
        val session = CpuTraceSession(
            wallMs = { clock.wall },
            elapsedMs = { clock.elapsed },
            processCpuMs = { clock.cpu },
            readThreads = { threadReads++; threads },
            netEvents = { net },
            ifaceUpdates = { iface },
            isPolling = { polling },
            isDeviceIdle = { idle },
            sink = { lines.add(it) },
            timeZone = tz,
            readTun = { tunReads++; if (tunFails) throw IllegalStateException("closed") else tun },
            mainTid = mainTid,
        )
    }

    @Test
    fun `with the screen on the trace is silent and reads no threads at all`() {
        val r = Rig(utc)
        r.session.serviceStarted("pid=1")
        r.session.screenOn()
        repeat(10) {
            r.clock.advance(300_000, 900)
            assertFalse(r.session.tick(), "экран включён — хода нет")
        }
        assertEquals(0, r.threadReads, "потоки при включённом экране не читаем")
        assertEquals(1, r.lines.size, "только строка о запуске службы")
        assertTrue(r.lines[0].contains("svc_start pid=1"))
    }

    @Test
    fun `with the screen off each tick writes one line with the increments of that period only`() {
        val r = Rig(utc)
        r.session.screenOff()
        assertEquals(1, r.threadReads, "база — одно чтение потоков")
        // период 1: процесс 600 мс за 5 минут, Thread-5 +50 тиков, 3 события сети, 2 из них дошли до ядра
        r.clock.advance(300_000, 600)
        r.threads = mapOf(1 to ThreadSample(1, "main", 110), 2 to ThreadSample(2, "Thread-5", 150))
        r.net = 3; r.iface = 2
        assertTrue(r.session.tick())
        // период 2: тихий — 60 мс, без событий
        r.clock.advance(300_000, 60)
        r.threads = mapOf(1 to ThreadSample(1, "main", 111), 2 to ThreadSample(2, "Thread-5", 150))
        assertTrue(r.session.tick())

        assertEquals(2, r.lines.size)
        assertEquals(3, r.threadReads, "ровно одно чтение потоков на ход, не больше")
        assertTrue(r.lines[0].contains(" tick dt=300s cpu=600ms(0.20%) thr=2 hot=Thread-5:500ms,main:100ms net=3 if=2 poll=0 idle=0 screen_on=?"), r.lines[0])
        assertTrue(r.lines[1].contains(" tick dt=300s cpu=60ms(0.02%) thr=2 hot=main:10ms net=0 if=0"), r.lines[1])
    }

    @Test
    fun `a tick carries the tunnel bytes of that period only, with the source they were read from`() {
        val r = Rig(utc)
        r.tun = TunCounters(1_000, 500, "proc")
        r.session.screenOff()
        r.clock.advance(300_000, 100)
        r.tun = TunCounters(1_000 + 4_096, 500 + 1_024, "proc")
        r.session.tick()
        r.clock.advance(300_000, 100)
        r.tun = TunCounters(1_000 + 4_096 + 10, 500 + 1_024 + 20, "proc")
        r.session.tick()
        assertTrue(r.lines[0].substringBefore(" cum=").endsWith(" tun_rx=4096 tun_tx=1024 tun_src=proc"), r.lines[0])
        assertTrue(r.lines[1].substringBefore(" cum=").endsWith(" tun_rx=10 tun_tx=20 tun_src=proc"), r.lines[1])
    }

    @Test
    fun `no tunnel counters at all is written as question marks and none, the line is still written`() {
        val r = Rig(utc)
        r.session.screenOff()
        r.clock.advance(300_000, 100)
        assertTrue(r.session.tick())
        assertTrue(r.lines[0].substringBefore(" cum=").endsWith(" tun_rx=? tun_tx=? tun_src=none"), r.lines[0])
    }

    @Test
    fun `a failing reader of tunnel bytes does not stop the trace`() {
        val r = Rig(utc)
        r.tunFails = true
        r.session.screenOff()
        r.clock.advance(300_000, 100)
        assertTrue(r.session.tick())
        assertEquals(1, r.lines.size)
        assertTrue(r.lines[0].substringBefore(" cum=").endsWith(" tun_rx=? tun_tx=? tun_src=none"), r.lines[0])
    }

    @Test
    fun `when the source changes between the two readings no difference is made up`() {
        val r = Rig(utc)
        r.tun = TunCounters(5_000, 5_000, "proc")
        r.session.screenOff()
        r.clock.advance(300_000, 100)
        r.tun = TunCounters(9_000_000, 9_000_000, "uid") // /proc/net/dev закрылся, взяли байты своего uid
        r.session.tick()
        assertTrue(r.lines[0].substringBefore(" cum=").endsWith(" tun_rx=? tun_tx=? tun_src=uid"), r.lines[0])
        // следующий период — оба отсчёта уже из одного источника
        r.clock.advance(300_000, 100)
        r.tun = TunCounters(9_000_100, 9_000_200, "uid")
        r.session.tick()
        assertTrue(r.lines[1].substringBefore(" cum=").endsWith(" tun_rx=100 tun_tx=200 tun_src=uid"), r.lines[1])
    }

    @Test
    fun `tunnel bytes are read once per snapshot - never while the screen is on`() {
        val r = Rig(utc)
        r.tun = TunCounters(1, 1, "proc")
        r.session.serviceStarted("pid=1")
        r.session.screenOn()
        repeat(5) { r.clock.advance(300_000, 100); r.session.tick() }
        assertEquals(0, r.tunReads, "при включённом экране байты не читаем")
        r.session.screenOff()
        assertEquals(1, r.tunReads, "база — одно чтение")
        repeat(3) { r.clock.advance(300_000, 100); r.session.tick() }
        assertEquals(4, r.tunReads, "на каждом ходу — ровно одно чтение")
    }

    @Test
    fun `the main thread is marked by pid and its own cpu is written even when it is not among the hot ones`() {
        val r = Rig(utc, mainTid = 100)
        // главный поток 100 и поток Go 200 с тем же именем процесса; ещё четыре потока погорячее
        r.threads = mapOf(100 to ThreadSample(100, "pxllnet.app.mig", 1000), 200 to ThreadSample(200, "pxllnet.app.mig", 1000)) +
            (1..4).associate { 300 + it to ThreadSample(300 + it, "Thread-$it", 0) }
        r.session.screenOff()
        r.clock.advance(300_000, 900)
        r.threads = mapOf(100 to ThreadSample(100, "pxllnet.app.mig", 1012), 200 to ThreadSample(200, "pxllnet.app.mig", 1080)) +
            (1..4).associate { 300 + it to ThreadSample(300 + it, "Thread-$it", 50L + it) }
        r.session.tick()
        val l = r.lines[0]
        // пятёрка: 200 (80 тиков), 304 (54), 303 (53), 302 (52), 301 (51); главный (12 тиков) в неё не вошёл
        assertTrue(l.contains(" hot_tid=200:800ms,304:540ms,303:530ms,302:520ms,301:510ms "), l)
        assertFalse(l.contains(":main"), "главного в пятёрке нет — пометки нет: $l")
        assertTrue(l.contains(" main_cpu=120ms "), l)
    }

    @Test
    fun `the main thread inside the hot five carries the main mark and the cpu figure`() {
        val r = Rig(utc, mainTid = 1)
        r.session.screenOff()
        r.clock.advance(300_000, 600)
        r.threads = mapOf(1 to ThreadSample(1, "main", 130), 2 to ThreadSample(2, "Thread-5", 150))
        r.session.tick()
        assertTrue(r.lines[0].contains(" hot_tid=2:500ms,1:300ms:main main_cpu=300ms "), r.lines[0])
    }

    @Test
    fun `a main thread that is not visible in a snapshot gives a question mark, not a made-up number`() {
        val r = Rig(utc, mainTid = 999)
        r.session.screenOff()
        r.clock.advance(300_000, 10)
        r.session.tick()
        assertTrue(r.lines[0].contains(" main_cpu=? "), r.lines[0])
    }

    @Test
    fun `the poll flag and the idle flag are read when the line is written`() {
        val r = Rig(utc)
        r.session.screenOff()
        r.clock.advance(300_000, 10)
        r.polling = true; r.idle = true
        r.session.tick()
        assertTrue(r.lines[0].contains("poll=1 idle=1"), r.lines[0])
    }

    @Test
    fun `the screen on closes the period with an end line and remembers the time`() {
        val r = Rig(utc)
        r.session.screenOff()
        r.clock.advance(120_000, 300)
        r.session.screenOn()
        assertEquals(1, r.lines.size)
        assertTrue(r.lines[0].contains(" end dt=120s cpu=300ms(0.25%)"), r.lines[0])
        assertFalse(r.session.periodOpen)
        // следующая ночь: в строке время последнего включения экрана
        r.clock.advance(60_000, 10)
        r.session.screenOff()
        r.clock.advance(300_000, 10)
        r.session.tick()
        assertTrue(r.lines[1].contains("screen_on=2023-11-14T22:15:20+0000"), r.lines[1])
    }

    @Test
    fun `a second screen-off event does not move the base`() {
        val r = Rig(utc)
        r.session.screenOff()
        r.clock.advance(100_000, 100)
        r.session.screenOff()
        r.clock.advance(200_000, 200)
        r.session.tick()
        assertTrue(r.lines[0].contains("dt=300s cpu=300ms"), r.lines[0])
    }

    @Test
    fun `a service that starts with the screen off begins a period at once`() {
        val r = Rig(utc)
        r.session.serviceStarted("screen=off")
        r.session.screenOff()
        assertTrue(r.session.periodOpen)
        r.clock.advance(300_000, 90)
        assertTrue(r.session.tick())
    }

    @Test
    fun `a stopped service closes an open period and says so`() {
        val r = Rig(utc)
        r.session.screenOff()
        r.clock.advance(90_000, 40)
        r.session.serviceStopped()
        assertEquals(2, r.lines.size)
        assertTrue(r.lines[0].contains(" end dt=90s"), r.lines[0])
        assertTrue(r.lines[1].contains(" svc_stop"), r.lines[1])
        assertFalse(r.session.periodOpen)
    }

    @Test
    fun `a night through a real ring - hundred ticks land in the file as hundred lines`() {
        val f = File(tmp, "night/cpu-trace.log")
        val ring = RingLog(f)
        val r = Rig(utc)
        val session = CpuTraceSession(
            wallMs = { r.clock.wall }, elapsedMs = { r.clock.elapsed }, processCpuMs = { r.clock.cpu },
            readThreads = { r.threads }, netEvents = { r.net }, ifaceUpdates = { r.iface },
            isPolling = { false }, isDeviceIdle = { false }, sink = { ring.append(it) }, timeZone = utc,
        )
        session.serviceStarted("pid=7")
        session.screenOff()
        repeat(100) { r.clock.advance(300_000, 120); session.tick() }
        session.screenOn()
        val lines = f.readLines()
        assertEquals(1 + 100 + 1, lines.size)
        assertTrue(lines.drop(1).dropLast(1).all { " tick " in it })
        assertTrue(f.length() < 200L * 1024)
    }

    // ------------------------------------------------------------ ворота: склейка CpuTraceRunner.kt и подключение

    private val runner = Src.code("bg/CpuTraceRunner.kt")

    @Test
    fun `runner - file name, 5 minute interval, SCREEN_ON and SCREEN_OFF only`() {
        assertTrue(runner.contains("""const val FILE_NAME = "cpu-trace.log""""))
        assertTrue(runner.contains("const val INTERVAL_MS = 5L * 60 * 1000"))
        assertTrue(runner.contains("addAction(Intent.ACTION_SCREEN_ON)") && runner.contains("addAction(Intent.ACTION_SCREEN_OFF)"))
        assertTrue(runner.contains("ContextCompat.RECEIVER_NOT_EXPORTED"))
        // таймер заводится только на выключение экрана и снимается на включение
        val off = runner.substringAfter("private fun onScreenOff() {").substringBefore("private fun onScreenOn()")
        assertTrue(off.contains("delay(INTERVAL_MS)") && off.contains("s.tick()"), off)
        val on = runner.substringAfter("private fun onScreenOn() {").substringBefore("private fun clockTicksPerSecond")
        assertTrue(on.contains("tickJob?.cancel()") && on.contains("tickJob = null"), on)
        assertFalse(on.contains("delay("), on)
    }

    @Test
    fun `runner - the file is where adb can take it without root, with the internal folder as a fallback`() {
        assertTrue(runner.contains("service.getExternalFilesDir(null) ?: service.filesDir"), "release-сборка не debuggable: run-as не сработает")
        assertTrue(runner.contains("RingLog(file, TickProbe.RING_MAX_BYTES, TickProbe.RING_KEEP_BYTES)"), "кольцо: не меньше 20 часов")
    }

    @Test
    fun `runner - threads come only from the own process and every step is guarded`() {
        assertTrue(runner.contains("""File("/proc/self/task")"""))
        assertTrue(runner.contains("Process.getElapsedCpuTime()"))
        assertTrue(runner.contains("runCatching { s.tick() }"))
        assertTrue(runner.contains("runCatching { session?.screenOn() }"))
    }

    @Test
    fun `runner - tunnel bytes come from proc, then sysfs, then the own uid, and the main thread is the pid`() {
        val create = runner.substringAfter("private fun createSession(): CpuTraceSession {").substringBefore("private fun readTun()")
        assertTrue(create.contains("readTun = ::readTun"), create)
        assertTrue(create.contains("mainTid = Process.myPid()"), "у главного потока tid == pid: $create")
        val read = runner.substringAfter("private fun readTun(): TunCounters? = TunTraffic.read(").substringBefore("private fun readTextOrNull")
        val proc = read.indexOf("""readTextOrNull("/proc/net/dev")""")
        val sys = read.indexOf("""File("/sys/class/net").list()""")
        val uid = read.indexOf("TrafficStats.getUidRxBytes(uid)")
        assertTrue(proc in 0 until sys && sys in 0 until uid, "порядок: proc, sys, uid (proc=$proc, sys=$sys, uid=$uid)")
        assertTrue(read.contains("TrafficStats.getUidTxBytes(uid)") && read.contains("val uid = Process.myUid()"), read)
        assertTrue(read.contains("TunTraffic.fromUid("), "«не поддерживается» (-1) отсекает fromUid: $read")
        // закрытый файл — «не могу», а не падение службы
        val file = runner.substringAfter("private fun readTextOrNull(")
        assertTrue(file.contains("File(path).readText()") && file.contains("catch (e: Exception)") && file.contains("null"), file)
    }

    @Test
    fun `the service starts the trace once the core is up and stops it on every way out`() {
        val box = Src.code("bg/BoxService.kt")
        assertTrue(box.contains("private val cpuTrace = CpuTraceRunner(service) { notification.isPolling() }"))
        assertTrue(box.substringAfter("status.postValue(Status.Started)").substringBefore("Mobile.start").contains("cpuTrace.start()"))
        assertTrue(Src.between("bg/BoxService.kt", "private fun stopService() {", "GlobalScope.launch").contains("cpuTrace.stop()"))
        assertTrue(Src.between("bg/BoxService.kt", "private suspend fun stopAndAlert(", "internal fun onStartCommand").contains("cpuTrace.stop()"))
        assertTrue(Src.between("bg/BoxService.kt", "fun onDestroy() {", "fun onRevoke()").contains("cpuTrace.stop()"))
    }
}
