package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-027, шаг 7в: байты туннеля к строке прибора `cpu-trace.log` — разбор `/proc/net/dev`, запасные источники, приращение.
 * Здесь же ворота: читаем только свои счётчики, ничего не пишем (и ничего личного — только числа).
 */
class TunTrafficTest {
    // настоящий вид /proc/net/dev: два заголовка, имя с двоеточием, 8 полей приёма и 8 полей отправки
    private val procNetDev = """
Inter-|   Receive                                                |  Transmit
 face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
    lo:  123456     1500    0    0    0     0          0         0   123456     1500    0    0    0     0       0          0
 wlan0: 987654321   700000    0    0    0     0          0         0 55443322   400000    0    0    0     0       0          0
  tun0: 40960000      900    0    0    0     0          0         0  2048000      700    0    0    0     0       0          0
"""

    // ------------------------------------------------------------ /proc/net/dev

    @Test
    fun `proc net dev - the tun line gives receive bytes as the first field and transmit bytes as the ninth`() {
        val c = TunTraffic.parseProcNetDev(procNetDev)
        assertEquals(TunCounters(40_960_000, 2_048_000, "proc"), c)
    }

    @Test
    fun `proc net dev - other interfaces never count, even with bigger numbers`() {
        val onlyOthers = procNetDev.lines().filterNot { it.trim().startsWith("tun0") }.joinToString("\n")
        assertNull(TunTraffic.parseProcNetDev(onlyOthers))
    }

    @Test
    fun `proc net dev - tun lookalikes are not the tunnel`() {
        for (name in listOf("tunl0", "tun", "tun0x", "xtun0", "tun_0", "ip6tnl0", "dummy0", "tun-0")) {
            val text = "$name: 100 1 0 0 0 0 0 0 200 1 0 0 0 0 0 0\n"
            assertNull(TunTraffic.parseProcNetDev(text), name)
        }
    }

    @Test
    fun `proc net dev - several tun interfaces are summed, a number glued to the colon still parses`() {
        val text = "tun0:1000 1 0 0 0 0 0 0 2000 1 0 0 0 0 0 0\n tun1: 30 1 0 0 0 0 0 0 40 1 0 0 0 0 0 0\n"
        assertEquals(TunCounters(1_030, 2_040, "proc"), TunTraffic.parseProcNetDev(text))
    }

    @Test
    fun `proc net dev - garbage, short and negative lines are skipped, nothing is invented`() {
        assertNull(TunTraffic.parseProcNetDev(""))
        assertNull(TunTraffic.parseProcNetDev("no colon here\n"))
        assertNull(TunTraffic.parseProcNetDev("tun0: 1 2 3\n"))
        assertNull(TunTraffic.parseProcNetDev("tun0: abc 1 0 0 0 0 0 0 200 1 0 0 0 0 0 0\n"))
        assertNull(TunTraffic.parseProcNetDev("tun0: 100 1 0 0 0 0 0 0 xyz 1 0 0 0 0 0 0\n"))
        assertNull(TunTraffic.parseProcNetDev("tun0: -5 1 0 0 0 0 0 0 200 1 0 0 0 0 0 0\n"))
        // одна плохая строка не отбрасывает хорошую рядом
        val mixed = "tun0: 1 2 3\ntun1: 10 1 0 0 0 0 0 0 20 1 0 0 0 0 0 0\n"
        assertEquals(TunCounters(10, 20, "proc"), TunTraffic.parseProcNetDev(mixed))
    }

    @Test
    fun `proc net dev - the field order matters, receive is not transmit`() {
        // приём 111, отправка 999: перепутать поля 1 и 9 нельзя
        val c = TunTraffic.parseProcNetDev("tun0: 111 5 0 0 0 0 0 0 999 5 0 0 0 0 0 0\n")!!
        assertEquals(111, c.rx)
        assertEquals(999, c.tx)
    }

    // ------------------------------------------------------------ sysfs

    @Test
    fun `sysfs - reads rx_bytes and tx_bytes of tun interfaces only`() {
        val files = mapOf(
            "/sys/class/net/tun0/statistics/rx_bytes" to "5000\n",
            "/sys/class/net/tun0/statistics/tx_bytes" to "700\n",
            "/sys/class/net/wlan0/statistics/rx_bytes" to "999999999\n",
            "/sys/class/net/wlan0/statistics/tx_bytes" to "999999999\n",
        )
        val read = mutableListOf<String>()
        val c = TunTraffic.readSys({ listOf("lo", "wlan0", "tun0", "dummy0") }, { read.add(it); files[it] })
        assertEquals(TunCounters(5_000, 700, "sys"), c)
        assertTrue(read.none { "wlan0" in it || "lo/" in it }, "чужие интерфейсы не читаем: $read")
    }

    @Test
    fun `sysfs - no list, no tun, no file or a broken number is no answer`() {
        assertNull(TunTraffic.readSys({ null }, { "1" }))
        assertNull(TunTraffic.readSys({ listOf("wlan0", "lo") }, { "1" }))
        assertNull(TunTraffic.readSys({ listOf("tun0") }, { null }))
        assertNull(TunTraffic.readSys({ listOf("tun0") }, { "oops" }))
        assertNull(TunTraffic.readSys({ listOf("tun0") }, { if (it.endsWith("rx_bytes")) "10" else null }))
    }

    // ------------------------------------------------------------ байты своего uid (запасной источник)

    @Test
    fun `own uid - unsupported minus one is no answer, zero is an answer`() {
        assertNull(TunTraffic.fromUid(-1, 100))
        assertNull(TunTraffic.fromUid(100, -1))
        assertEquals(TunCounters(0, 0, "uid"), TunTraffic.fromUid(0, 0))
        assertEquals(TunCounters(7, 9, "uid"), TunTraffic.fromUid(7, 9))
    }

    // ------------------------------------------------------------ порядок источников

    private val proc = TunCounters(1, 1, "proc")
    private val sys = TunCounters(2, 2, "sys")
    private val uid = TunCounters(3, 3, "uid")

    @Test
    fun `the first source that answered wins and the later ones are not even called`() {
        var sysCalls = 0
        var uidCalls = 0
        val c = TunTraffic.read({ "tun0: 1 1 0 0 0 0 0 0 1 1 0 0 0 0 0 0" }, { sysCalls++; sys }, { uidCalls++; uid })
        assertEquals(proc, c)
        assertEquals(0, sysCalls)
        assertEquals(0, uidCalls)
    }

    @Test
    fun `proc closed - sysfs, both closed - the own uid, all closed - null`() {
        assertEquals(sys, TunTraffic.read({ null }, { sys }, { uid }))
        assertEquals(uid, TunTraffic.read({ null }, { null }, { uid }))
        assertNull(TunTraffic.read({ null }, { null }, { null }))
        // файл читается, но туннеля в нём нет (служба поднята, TUN ещё нет) — тоже «не ответил», идём дальше
        assertEquals(sys, TunTraffic.read({ "wlan0: 1 1 0 0 0 0 0 0 1 1 0 0 0 0 0 0" }, { sys }, { uid }))
    }

    @Test
    fun `a source that throws is skipped like a closed one`() {
        assertEquals(sys, TunTraffic.read({ throw SecurityException("avc denied") }, { sys }, { uid }))
        assertEquals(uid, TunTraffic.read({ null }, { throw IllegalStateException("x") }, { uid }))
        assertNull(TunTraffic.read({ null }, { null }, { throw RuntimeException("x") }))
    }

    // ------------------------------------------------------------ приращение

    @Test
    fun `delta is the difference of two readings of the same source`() {
        val d = TunTraffic.delta(TunCounters(1_000, 500, "proc"), TunCounters(5_096, 1_524, "proc"))
        assertEquals(TunDelta(4_096, 1_024, "proc"), d)
    }

    @Test
    fun `delta of equal readings is zero, not unknown - zero bytes is a real answer`() {
        assertEquals(TunDelta(0, 0, "proc"), TunTraffic.delta(TunCounters(7, 7, "proc"), TunCounters(7, 7, "proc")))
    }

    @Test
    fun `delta between different sources or with a missing side is unknown`() {
        assertNull(TunTraffic.delta(TunCounters(1, 1, "proc"), TunCounters(9, 9, "uid")))
        assertNull(TunTraffic.delta(null, TunCounters(9, 9, "proc")))
        assertNull(TunTraffic.delta(TunCounters(1, 1, "proc"), null))
        assertNull(TunTraffic.delta(null, null))
    }

    @Test
    fun `a counter that went down means the tunnel was recreated - count from zero, never a negative number`() {
        val d = TunTraffic.delta(TunCounters(5_000_000, 900_000, "proc"), TunCounters(3_000, 2_000, "proc"))!!
        assertEquals(3_000, d.rx)
        assertEquals(2_000, d.tx)
        assertTrue(d.rx >= 0 && d.tx >= 0)
        // каждое направление отдельно: приём вырос, отправка сброшена
        val e = TunTraffic.delta(TunCounters(100, 900, "proc"), TunCounters(150, 40, "proc"))!!
        assertEquals(50, e.rx)
        assertEquals(40, e.tx)
    }

    // ------------------------------------------------------------ имена

    @Test
    fun `tun name check is exact`() {
        assertTrue(TunTraffic.isTunName("tun0"))
        assertTrue(TunTraffic.isTunName("tun12"))
        assertFalse(TunTraffic.isTunName("tun"))
        assertFalse(TunTraffic.isTunName("tunl0"))
        assertFalse(TunTraffic.isTunName("atun0"))
        assertFalse(TunTraffic.isTunName("tun0 "))
        assertFalse(TunTraffic.isTunName(""))
    }

    // ------------------------------------------------------------ ворота по исходнику: чистый файл, только чтение

    @Test
    fun `the tunnel reader is pure Kotlin - no android classes, nothing is written`() {
        val src = Src.code("bg/policy/TunTraffic.kt")
        assertFalse(src.contains("import android."), "чистый Kotlin: его гоняют тесты без SDK")
        assertFalse(src.contains("writeText") || src.contains("appendText") || src.contains("FileOutputStream"), "прибор только читает")
        assertFalse(src.contains("Log."), "в журнал системы ничего не пишем")
    }
}
