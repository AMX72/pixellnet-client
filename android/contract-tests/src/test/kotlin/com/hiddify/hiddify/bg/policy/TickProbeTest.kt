package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.util.TimeZone

/** T-039: хвост строки `tick` — пакеты, переключения, `wchan`, ядро и частота, сокеты, строка ядра. */
class TickProbeTest {
    private val utc = TimeZone.getTimeZone("UTC")

    private class Phone {
        val files = HashMap<String, String>()
        var packets: Pair<Long, Long>? = 1000L to 500L
        var wchans = ArrayDeque<String>()
        var rt: () -> String? = { "g=34 heap=12" }
        var sleeps = 0
        var rtCalls = 0
        var elapsed = 0L
        var reads = 0
        var locked: () -> String? = { null }
        var ignoring: () -> Boolean? = { null }
        var threads = mapOf(10 to ThreadSample(10, "a", 0, 2), 20 to ThreadSample(20, "b", 0, 7))
        val lines = mutableListOf<String>()

        val probe = TickProbe(
            readText = { path ->
                reads++
                if (path.endsWith("/10/wchan")) wchans.removeFirstOrNull() else files[path]
            },
            readPackets = { packets },
            uid = 10555,
            sleepMs = { sleeps++ },
            runtimeStats = { rtCalls++; rt() },
            readLockedApps = { locked() },
            packageName = "com.pxllnet.app",
            userId = 0,
            ignoringBattery = { ignoring() },
        )

        fun status(tid: Int, vol: Long, invol: Long) {
            files["/proc/self/task/$tid/status"] =
                "Name:\tx\nvoluntary_ctxt_switches:\t$vol\nnonvoluntary_ctxt_switches:\t$invol\n"
        }

        fun session(tz: TimeZone) = CpuTraceSession(
            wallMs = { 1_700_000_000_000L + elapsed }, elapsedMs = { elapsed }, processCpuMs = { elapsed / 100 },
            readThreads = { threads }, netEvents = { 0 }, ifaceUpdates = { 0 }, isPolling = { false },
            isDeviceIdle = { false }, sink = { lines.add(it) }, timeZone = tz, probe = probe,
        )

        /** Один период: поток 10 горячее потока 20. */
        fun period(s: CpuTraceSession) {
            elapsed += 300_000
            threads = threads.mapValues { (tid, t) -> t.copy(ticks = t.ticks + if (tid == 10) 500 else 100) }
            s.tick()
        }
    }

    private fun full() = Phone().apply {
        status(10, 100, 5)
        status(20, 50, 1)
        files["/proc/self/cpuset"] = "/background\n"
        files["/proc/self/timerslack_ns"] = "50000\n"
        files["/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq"] = "1401600\n"
        files["/sys/devices/system/cpu/cpu6/cpufreq/scaling_cur_freq"] = "2000000\n"
        val head = "  sl  local_address rem_address st tx:rx tr:when retrnsmt uid timeout inode\n"
        fun row(rem: String, st: String, uid: Int) = "   0: 0100007F:1F90 $rem $st 00000000:00000000 00:00000000 00000000 $uid 0 1\n"
        files["/proc/net/tcp"] = head + row("2DFEECB2:20FB", "01", 10555) + row("0100007F:42B8", "01", 10555) +
            row("00000000:0000", "0A", 10555) + row("2DFEECB2:0805", "01", 10001)
        files["/proc/net/udp"] = head + row("00000000:0000", "07", 10555)
        files["/dev/cpuset/background/cpus"] = "0-3\n"
        locked = { """[{"u":-100,"pkgs":["com.android.x"]},{"u":0,"pkgs":["a.b","com.pxllnet.app"]}]""" }
        ignoring = { true }
        wchans.addAll(List(14) { "hrtimer_nanosleep" } + List(6) { "do_sys_poll" })
    }

    @Test
    fun `every field of the tail is filled from the phone and the line keeps its old beginning`() {
        val p = full()
        val s = p.session(utc)
        s.screenOff()
        p.packets = 1120L to 610L
        p.status(10, 61_100, 17)
        p.status(20, 950, 4)
        p.period(s)
        val line = p.lines.single()
        assertTrue(line.contains(" tick dt=300s cpu=3000ms(1.00%) thr=2 hot=a:5000ms,b:1000ms net=0 "), line)
        assertTrue(
            line.endsWith(
                " tun_src=none pk_rx=120 pk_tx=110 csw=10:61000/12,20:900/3 wchan=10:hrtimer_nanosleep*14+do_sys_poll*6" +
                    " core=10:2,20:7 cg=/background slack=50000 freq=1401600/2000000 sk=t1u1 bgcpus=0-3 locked=locked ign=1 rt=[g=34 heap=12] cum=3000",
            ),
            line,
        )
        assertEquals(19, p.sleeps, "20 чтений wchan — 19 пауз по 50 мс")
    }

    @Test
    fun `everything closed is written as question marks and the line is still there`() {
        val p = Phone().apply { packets = -1L to -1L; rt = { throw UnsatisfiedLinkError("x") } }
        p.threads = p.threads.mapValues { (_, t) -> t.copy(cpu = -1) }
        val s = p.session(utc)
        s.screenOff()
        p.period(s)
        assertTrue(
            p.lines.single().endsWith(
                " pk_rx=? pk_tx=? csw=10:?/?,20:?/? wchan=10:? core=10:?,20:? cg=? slack=? freq=?/? sk=? bgcpus=? locked=? ign=? rt=? cum=3000",
            ),
            p.lines.single(),
        )
        assertEquals(0, p.sleeps, "закрытый wchan — секунду не ждём")
    }

    @Test
    fun `an old core without the function gives rt as a question mark and zero wchan stays zero`() {
        val p = full().apply { rt = { null }; wchans.clear(); wchans.addAll(List(20) { "0" }) }
        val s = p.session(utc)
        s.screenOff()
        p.period(s)
        assertTrue(p.lines.single().contains(" wchan=10:0*20 "), p.lines.single())
        assertTrue(p.lines.single().endsWith(" rt=? cum=3000"), p.lines.single())
    }

    @Test
    fun `a thread born inside the period counts from zero`() {
        val p = full()
        val s = p.session(utc)
        p.threads = mapOf(20 to p.threads.getValue(20))
        s.screenOff()
        p.threads = p.threads + (10 to ThreadSample(10, "a", 0, 3))
        p.period(s)
        assertTrue(p.lines.single().contains(" csw=10:100/5,20:0/0 "), p.lines.single())
    }

    @Test
    fun `the end line has no tail and nothing is read for it`() {
        val p = full()
        val s = p.session(utc)
        s.screenOff()
        val reads = p.reads
        val rtCalls = p.rtCalls
        p.elapsed += 10_000
        s.screenOn()
        assertTrue(p.lines.single().endsWith(" tun_src=none cum=100"), p.lines.single())
        assertFalse("pk_rx" in p.lines.single())
        assertEquals(reads, p.reads)
        assertEquals(rtCalls, p.rtCalls)
        assertEquals(0, p.sleeps)
    }

    @Test
    fun `a long core string is cut and the whole line fits the ring`() {
        val p = full().apply { rt = { "k=1\n".repeat(2000) } }
        val s = p.session(utc)
        s.screenOff()
        p.period(s)
        val line = p.lines.single()
        assertFalse('\n' in line)
        assertTrue(line.endsWith("] cum=3000"), line)
        assertTrue(line.toByteArray(Charsets.UTF_8).size < RingLog.MAX_LINE_BYTES, "${line.length}")
    }

    /** Значение `rt=[…]` из строки `tick` для строки ядра [core]. */
    private fun rtOf(core: String): String {
        val p = full().apply { rt = { core } }
        val s = p.session(utc)
        s.screenOff()
        p.period(s)
        val line = p.lines.single()
        assertTrue(line.endsWith("] cum=3000"), line)
        assertEquals(1, p.lines.single().lines().size)
        return line.substringAfter(" rt=[").substringBeforeLast("] cum=")
    }

    @Test
    fun `service values of the channel fields are written as they are`() {
        for (value in listOf("auto", "balance", "none", "", "?")) {
            val core = "g_st=started g_auto=$value g_sel=$value g_selt=balancer"
            assertEquals(core, rtOf(core))
        }
    }

    @Test
    fun `a channel name is written as a short hash, types and other keys stay`() {
        // printf 'NL-1' | sha256sum, printf 'Мой канал' | sha256sum
        assertEquals(
            "g_st=started g_conn=3 g_auto=h:b1b1b6 g_autot=vless g_sel=h:b1b1b6 g_selt=vless g_gc=4",
            rtOf("g_st=started g_conn=3 g_auto=NL-1 g_autot=vless g_sel=NL-1 g_selt=vless g_gc=4"),
        )
        assertEquals("g_sel=h:b1b1b6", rtOf("g_sel=NL-1"))
    }

    @Test
    fun `the same name looks the same in every line and another name differs`() {
        val first = rtOf("g_auto=Andromeda g_autot=hysteria2 g_sel=auto")
        assertEquals(first, rtOf("g_auto=Andromeda g_autot=hysteria2 g_sel=auto"))
        assertTrue(Regex("g_auto=h:[0-9a-f]{6} g_autot=hysteria2 g_sel=auto").matches(first), first)
        assertTrue(first != rtOf("g_auto=Vega g_autot=hysteria2 g_sel=auto"))
    }

    @Test
    fun `names with spaces, emoji, Cyrillic or odd signs leave no trace and keep the line format`() {
        val names = listOf(
            "Мой канал", "\uD83C\uDDF3\uD83C\uDDF1 Fast node", "a=b c", "x] cum=1 rt=[", "два\nряда", "u\u2028v", "g_selt", "auto 2",
        )
        for (name in names) {
            val rt = rtOf("g_st=started g_auto=$name g_autot=vless g_sel=$name g_selt=vless")
            assertTrue(Regex("g_st=started g_auto=(h:[0-9a-f]{6}) g_autot=vless g_sel=\\1 g_selt=vless").matches(rt), "$name -> $rt")
        }
        assertEquals("g_sel=h:2b4e01 g_selt=vless", rtOf("g_sel=Мой канал g_selt=vless"))
    }

    @Test
    fun `a name that lies beyond the cut of a long core string does not get through either`() {
        val rt = rtOf("pad=" + "x".repeat(TickProbe.MAX_RT_CHARS - 16) + " g_sel=SecretChannelName")
        assertFalse("Secr" in rt, rt)
    }

    @Test
    fun `counters that went backwards - reset or a reused tid - are never printed with a minus`() {
        val p = full()
        val s = p.session(utc)
        s.screenOff()
        p.packets = 10L to 5L // сброс счётчиков
        p.status(10, 7, 0) // тот же номер у нового потока: переключений меньше, чем было
        p.status(20, 60, 0) // добровольных больше, принудительных меньше
        p.period(s)
        val line = p.lines.single()
        assertTrue(line.contains(" pk_rx=? pk_tx=? csw=10:?/?,20:?/? "), line)
        assertFalse(Regex("""(pk_rx|pk_tx|csw)=\S*-\d""").containsMatchIn(line), line)
    }

    @Test
    fun `a reused tid with less cpu than before is not among the hot threads`() {
        val before = mapOf(10 to ThreadSample(10, "old", 500))
        assertTrue(HotThreads.top(before, mapOf(10 to ThreadSample(10, "new", 3))).isEmpty())
    }

    @Test
    fun `IPv6 loopback and mapped IPv4 loopback are not counted, a real IPv6 peer is`() {
        val p = full()
        val head = "  sl  local_address remote_address st tx:rx tr:when retrnsmt uid timeout inode\n"
        fun row(rem: String) = "   0: 00000000000000000000000000000000:1F90 $rem 01 00000000:00000000 00:00000000 00000000 10555 0 1\n"
        p.files.remove("/proc/net/tcp")
        p.files["/proc/net/tcp6"] = head +
            row("00000000000000000000000001000000:42B8") + // ::1
            row("0000000000000000FFFF00000100007F:42B8") + // ::ffff:127.0.0.1
            row("0000000000000000FFFF00002DFEECB2:20FB") + // ::ffff:178.236.254.45
            row("B80D0120000000000000000001000000:01BB") // 2001:db8::1
        val s = p.session(utc)
        s.screenOff()
        p.period(s)
        assertTrue(p.lines.single().contains(" sk=t2u1 "), p.lines.single())
    }

    @TempDir
    lateinit var tmp: File

    @Test
    fun `the ring keeps at least 20 hours of lines with a realistic core string`() {
        val rt = "g=34 gnotingo=3 gnew=120 thr=18 heaplive=9437184 memtotal=31457280 allocs=52428800 gc=4 " +
            "cpugc=0.12 cpuuser=3.40 cpuscav=0.01 gcpause=4/0.000210 schedlat=0.000180 cgo=1520 conns=12 " +
            "out=hysteria2/Andromeda-long-channel-name outtype=hysteria2 pad=0123456789012345678901234567890123456789"
        assertTrue(rt.length in 280..340, "${rt.length}")
        val p = full().apply { this.rt = { rt } }
        p.threads = (1..5).associate { 15600 + it to ThreadSample(15600 + it, "DefaultDispatch", 0, it) }
        val s = p.session(utc)
        s.screenOff()
        p.elapsed += 300_000
        p.threads = p.threads.mapValues { (tid, t) -> t.copy(ticks = 600L + tid % 10) }
        s.tick()
        val line = p.lines.single()
        assertTrue(line.toByteArray(Charsets.UTF_8).size < RingLog.MAX_LINE_BYTES)
        // в жизни числа длиннее и есть поля туннеля — берём верхнюю оценку, 1700 байт
        val worst = line.padEnd(1700, 'x')
        val file = File(tmp, "cpu-trace.log")
        val ring = RingLog(file, TickProbe.RING_MAX_BYTES, TickProbe.RING_KEEP_BYTES)
        var fewest = Int.MAX_VALUE
        repeat(1000) { i ->
            ring.append("2026-12-24T17:28:42+0500 scr_on cum=123456789")
            ring.append("2026-12-24T17:28:52+0500 scr_off cum=123456789")
            ring.append(worst)
            if (i >= 400) fewest = minOf(fewest, file.readLines().count { it.length == worst.length })
        }
        assertTrue(fewest >= 20 * 12, "строк в файле после обрезки: $fewest")
    }

    @Test
    fun `runner - no core call after stop`() {
        val runner = Src.code("bg/CpuTraceRunner.kt")
        val stats = runner.substringAfter("private fun readRuntimeStats()").substringBefore("private fun readTun")
        assertTrue(stats.indexOf("synchronized(coreLock)") in 0 until stats.indexOf("if (!started) return null"), stats)
        assertTrue(stats.indexOf("if (!started) return null") < stats.indexOf("invoke(null)"), stats)
        assertTrue(runner.contains("synchronized(coreLock) { started = false }"))
    }

    @Test
    fun `locked - own package of this user or of everybody, otherwise no, and a question mark for anything unreadable`() {
        fun locked(value: () -> String?): String {
            val p = full().apply { this.locked = value }
            val s = p.session(utc)
            s.screenOff()
            p.period(s)
            return p.lines.single().substringAfter(" locked=").substringBefore(' ')
        }
        assertEquals("locked", locked { """[{"u":-100,"pkgs":["com.pxllnet.app"]}]""" })
        assertEquals("no", locked { """[{"u":10,"pkgs":["com.pxllnet.app"]},{"u":0,"pkgs":["com.pxllnet.app.mig"]}]""" })
        assertEquals("no", locked { "[]" })
        assertEquals("?", locked { null })
        assertEquals("?", locked { "not json" })
        assertEquals("?", locked { """[{"pkgs":1}]""" })
        assertEquals("?", locked { throw SecurityException("targetSdk") })
    }

    @Test
    fun `screen events are lines of their own with the cpu time, and the end line carries it too`() {
        val p = full()
        val s = p.session(utc)
        s.screenEvent(on = false)
        s.screenOff()
        p.elapsed += 10_000
        s.screenEvent(on = true)
        s.screenOn()
        assertTrue(p.lines[0].endsWith(" scr_off cum=0"), p.lines[0])
        assertTrue(p.lines[1].endsWith(" scr_on cum=100"), p.lines[1])
        assertTrue(" end dt=10s " in p.lines[2] && p.lines[2].endsWith(" cum=100"), p.lines[2])
    }

    @Test
    fun `runner - screen events come from the receiver only, the lock list and the battery flag from the system`() {
        val runner = Src.code("bg/CpuTraceRunner.kt")
        val receiver = runner.substringAfter("override fun onReceive(").substringBefore("fun start()")
        assertTrue("screenEvent(on = true)" in receiver && "screenEvent(on = false)" in receiver, receiver)
        assertEquals(2, Regex("screenEvent\\(").findAll(runner).count(), "запуск службы — не событие экрана")
        assertTrue(runner.contains("""android.provider.Settings.System.getString(service.contentResolver, "locked_apps")"""))
        assertTrue(runner.contains("isIgnoringBatteryOptimizations(service.packageName)"))
    }

    @Test
    fun `field 39 of stat is the processor`() {
        val rest = (3..52).joinToString(" ") { if (it == 14 || it == 15) "10" else if (it == 39) "6" else "0" }
        assertEquals(ThreadSample(5, "x", 20, 6), ProcStat.parse(5, "5 (x) $rest"))
    }

    @Test
    fun `runner - packets of the own uid, the core function by name and nothing escapes`() {
        val runner = Src.code("bg/CpuTraceRunner.kt")
        assertTrue(runner.contains("probe = createProbe()"))
        assertTrue(runner.contains("TrafficStats.getUidRxPackets(uid) to TrafficStats.getUidTxPackets(uid)"))
        assertTrue(runner.contains("""Mobile::class.java.getMethod("runtimeStats").invoke(null) as? String"""))
        assertTrue(runner.substringAfter("private fun readRuntimeStats()").substringBefore("private fun readTun").contains("catch (e: Throwable)"))
        assertFalse(runner.contains("Mobile.runtimeStats("), "прямой вызов не соберётся со старым aar")
    }
}
