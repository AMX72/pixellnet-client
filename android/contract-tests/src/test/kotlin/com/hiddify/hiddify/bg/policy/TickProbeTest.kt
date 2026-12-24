package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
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
                    " cpu=10:2,20:7 cg=/background slack=50000 freq=1401600/2000000 sk=t1u1 rt=[g=34 heap=12]",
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
                " pk_rx=? pk_tx=? csw=10:?/?,20:?/? wchan=10:? cpu=10:?,20:? cg=? slack=? freq=?/? sk=? rt=?",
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
        assertTrue(p.lines.single().endsWith(" rt=?"), p.lines.single())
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
        assertTrue(p.lines.single().endsWith(" tun_src=none"), p.lines.single())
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
        assertTrue(line.endsWith("]"))
        assertTrue(line.toByteArray(Charsets.UTF_8).size < RingLog.MAX_LINE_BYTES, "${line.length}")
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
