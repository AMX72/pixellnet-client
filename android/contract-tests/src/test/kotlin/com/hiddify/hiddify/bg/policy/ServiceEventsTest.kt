package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.IOException
import java.time.OffsetDateTime
import java.time.ZoneOffset
import java.util.TimeZone
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * П-0 (разбор «связь отключается сама», 14.12.2026): запись «кто и когда запускал и останавливал службу связи» —
 * вид строки, коды источников, правила «какое событие писать» и кольцо на 20 записей. Чистый Kotlin, без Android.
 * Склейка с системой (Intent, файл, logcat) и места вызова — ворота по тексту в [ServiceEventWiringTest].
 */
class ServiceEventsTest {
    private val tz = TimeZone.getTimeZone("GMT+05:00")

    private fun ms(h: Int, m: Int, s: Int): Long =
        OffsetDateTime.of(2026, 12, 14, h, m, s, 0, ZoneOffset.ofHours(5)).toInstant().toEpochMilli()

    private class MemStore(var value: String = "") : ServiceEventStore {
        var failRead = false
        var failWrite = false
        var writes = 0

        override fun read(): String {
            if (failRead) throw IOException("read")
            return value
        }

        override fun write(value: String) {
            if (failWrite) throw IOException("write")
            writes++
            this.value = value
        }
    }

    private fun line(i: Int, kind: ServiceEventKind = ServiceEventKind.Start, source: String = ServiceSource.DART_START, pid: Int = 100): String =
        ServiceEventFormat.format(ms(12, 0, 0) + i * 1000L, tz, kind, source, pid)

    // ------------------------------------------------------------ вид строки

    @Test
    fun `a line is the local time with its offset, the kind, the source and the process id`() {
        assertEquals(
            "2026-12-14T12:19:50+0500 start dart_start pid=1234",
            ServiceEventFormat.format(ms(12, 19, 50), tz, ServiceEventKind.Start, ServiceSource.DART_START, 1234),
        )
        assertEquals(
            "2026-12-14T13:49:46+0500 stop revoke pid=77",
            ServiceEventFormat.format(ms(13, 49, 46), tz, ServiceEventKind.Stop, ServiceSource.REVOKE, 77),
        )
    }

    @Test
    fun `a reason is added as why= and only when it is a short code`() {
        assertEquals(
            "2026-12-14T03:15:02+0500 start_refused sticky_restart pid=9 why=limit",
            ServiceEventFormat.format(ms(3, 15, 2), tz, ServiceEventKind.StartRefused, ServiceSource.STICKY_RESTART, 9, "limit"),
        )
        for (junk in listOf("1.2.3.4", "vless://x", "Limit", "a b", "", "x".repeat(41), "ключ")) {
            val l = ServiceEventFormat.format(ms(3, 15, 2), tz, ServiceEventKind.StartRefused, ServiceSource.TILE, 9, junk)
            assertFalse(l.contains("why="), "причина «$junk» не короткий код, в строке её быть не должно: $l")
            assertTrue(ServiceEventFormat.isValid(l), l)
        }
    }

    @Test
    fun `anything that is not a short code becomes unknown, so no address, key or name can get into a record`() {
        val junk = listOf(
            "192.168.0.1:443", "vless://5f0c-aaaa@host:443?x=1", "Dart_Start", "a b", "", "x".repeat(41), "ключ", "token=abc",
            "profile name", "https://pixellnet.com/sub", "ABCDEF0123456789", "1abc", "_abc", "a\nb",
        )
        for (s in junk) {
            assertEquals(ServiceSource.UNKNOWN, ServiceSource.normalize(s), "«$s»")
            val l = ServiceEventFormat.format(ms(12, 0, 0), tz, ServiceEventKind.Start, s, 1)
            assertTrue(l.contains(" unknown pid="), l)
            assertTrue(ServiceEventFormat.isValid(l), l)
        }
        assertEquals(ServiceSource.UNKNOWN, ServiceSource.normalize(null))
    }

    @Test
    fun `a negative process id is written as 0`() {
        assertTrue(line(0, pid = -5).endsWith(" pid=0"))
    }

    @Test
    fun `every source constant is a short code that stays as it is, and ALL lists exactly the constants of the object`() {
        for (s in ServiceSource.ALL) {
            assertEquals(s, ServiceSource.normalize(s), s)
            assertTrue(ServiceEventFormat.isValid(line(0, source = s)), s)
        }
        assertEquals(ServiceSource.ALL.size, ServiceSource.ALL.toSet().size, "повторов в ALL нет")
        // каждая `const val X = "код"` из объекта лежит в ALL (забытый код не прошёл бы Intent: он стал бы unknown)
        val body = Src.code("bg/policy/ServiceEvents.kt").substringAfter("object ServiceSource {").substringBefore("object ServiceEventRules")
        val declared = Regex("""const val (\w+) = "([^"]+)"""").findAll(body).filter { it.groupValues[1] != "EXTRA" }.map { it.groupValues[2] }.toSet()
        assertEquals(declared, ServiceSource.ALL.toSet())
    }

    @Test
    fun `every kind has its own lowercase code and gives a valid line`() {
        val codes = ServiceEventKind.values().map { it.code }
        assertEquals(codes.size, codes.toSet().size)
        assertEquals(setOf("start", "start_skip", "start_refused", "stop", "stop_skip", "net_unseen", "net_recovered"), codes.toSet())
        for (k in ServiceEventKind.values()) {
            assertTrue(Regex("[a-z_]+").matches(k.code), k.code)
            assertTrue(ServiceEventFormat.isValid(line(0, kind = k)), k.code)
        }
    }

    @Test
    fun `a record is recognised strictly, anything else is not a record`() {
        val good = line(0)
        assertTrue(ServiceEventFormat.isValid(good))
        val bad = listOf(
            "", " $good", "$good ", "$good extra", "$good\n$good", "$good\r",
            "2026-12-14T12:19:50+0500 start dart_start", // нет pid
            "2026-12-14T12:19:50+0500 start dart_start pid=x1",
            "2026-12-14T12:19:50+0500 start dart_start pid=-1",
            "2026-12-14T12:19:50+0500 begin dart_start pid=1", // чужой вид
            "2026-12-14T12:19:50+0500 start 10.0.0.1 pid=1", // адрес вместо источника
            "2026-12-14T12:19:50+0500 start dart_start pid=1 why=Limit",
            "2026-12-14 12:19:50 start dart_start pid=1",
            "2026-12-14T12:19:50+0500 start " + "a".repeat(41) + " pid=1",
            "2026-12-14T12:19:50+0500 start dart_start pid=1 why=" + "a".repeat(120),
        )
        for (b in bad) assertFalse(ServiceEventFormat.isValid(b), "«$b»")
        assertTrue(ServiceEventFormat.MAX_LINE_CHARS >= good.length)
        val longest = ServiceEventFormat.format(
            ms(12, 0, 0), tz, ServiceEventKind.StartRefused, "a".repeat(40), Int.MAX_VALUE, "b".repeat(40),
        )
        assertTrue(ServiceEventFormat.isValid(longest), "самая длинная допустимая запись помещается в предел: ${longest.length}")
    }

    // ------------------------------------------------------------ какое событие писать

    @Test
    fun `each start verdict gives its own event, and an accepted start has no reason`() {
        val expected = mapOf(
            StartVerdict.UserStart to (ServiceEventKind.Start to null),
            StartVerdict.SystemStart to (ServiceEventKind.Start to null),
            StartVerdict.AlreadyRunning to (ServiceEventKind.StartSkip to "running"),
            StartVerdict.SystemNotWanted to (ServiceEventKind.StartRefused to "not_wanted"),
            StartVerdict.SystemLimit to (ServiceEventKind.StartRefused to "limit"),
        )
        assertEquals(StartVerdict.values().toSet(), expected.keys, "решение политики без события быть не должно")
        for ((v, want) in expected) {
            val d = ServiceEventRules.forStart(v)
            assertEquals(want.first, d.kind, v.name)
            assertEquals(want.second, d.why, v.name)
            if (d.why != null) assertEquals(d.why, ServiceSource.normalize(d.why), "причина — короткий код")
        }
    }

    @Test
    fun `a stop of a service that already stands is stop_skip, a real one is stop, a tombstone refusal says so`() {
        assertEquals(ServiceEventKind.StopSkip, ServiceEventRules.forStop(true).kind)
        assertEquals(ServiceEventKind.Stop, ServiceEventRules.forStop(false).kind)
        assertEquals(ServiceEventKind.Stop, ServiceEventRules.STOP.kind)
        assertNull(ServiceEventRules.STOP.why)
        assertEquals(ServiceEventKind.StartRefused, ServiceEventRules.TOMBSTONE_REFUSED.kind)
        assertEquals("tombstone", ServiceEventRules.TOMBSTONE_REFUSED.why)
    }

    @Test
    fun `T-038 A1 - the network monitor records are short codes and give valid lines`() {
        val unseen = listOf(ServiceEventRules.WHY_NO_LINK_PROPS, ServiceEventRules.WHY_NO_INTERFACE).map { ServiceEventRules.netUnseen(it) }
        for (d in unseen) {
            assertEquals(ServiceEventKind.NetUnseen, d.kind)
            val l = ServiceEventFormat.format(ms(12, 0, 0), tz, d.kind, ServiceSource.NETWORK, 7, d.why)
            assertTrue(ServiceEventFormat.isValid(l), l)
            assertTrue(l.contains(" net_unseen network pid=7 why="), l)
        }
        assertEquals("no_link_props", unseen[0].why)
        assertEquals("no_interface", unseen[1].why)
        assertEquals("timer", ServiceEventRules.netRecovered(byTimer = true).why)
        assertEquals("event", ServiceEventRules.netRecovered(byTimer = false).why)
        for (byTimer in listOf(true, false)) {
            val d = ServiceEventRules.netRecovered(byTimer)
            assertEquals(ServiceEventKind.NetRecovered, d.kind)
            val l = ServiceEventFormat.format(ms(12, 0, 0), tz, d.kind, ServiceSource.NETWORK, 7, d.why)
            assertTrue(ServiceEventFormat.isValid(l), l)
        }
        // A3: сторож взял сеть у системы — запись, по которой на телефоне видно, что колбэк потерялся
        val adopted = ServiceEventRules.NET_ADOPTED
        assertEquals(ServiceEventKind.NetRecovered, adopted.kind)
        assertEquals("adopted", adopted.why)
        assertEquals(
            "2026-12-14T12:00:00+0500 net_recovered network pid=7 why=adopted",
            ServiceEventFormat.format(ms(12, 0, 0), tz, adopted.kind, ServiceSource.NETWORK, 7, adopted.why),
        )
    }

    // ------------------------------------------------------------ кто запустил

    @Test
    fun `who started the service - an empty intent is a restart by the system, SERVICE_INTERFACE is always-on, else the extra`() {
        assertEquals("sticky_restart", ServiceSource.ofStart(intentIsNull = true, isServiceInterface = false, extra = null))
        assertEquals("sticky_restart", ServiceSource.ofStart(intentIsNull = true, isServiceInterface = true, extra = "tile"), "пустой intent сильнее всего")
        assertEquals("always_on", ServiceSource.ofStart(intentIsNull = false, isServiceInterface = true, extra = null))
        assertEquals("tile", ServiceSource.ofStart(intentIsNull = false, isServiceInterface = false, extra = "tile"))
        assertEquals("dart_recovery", ServiceSource.ofStart(false, false, ServiceSource.DART_RECOVERY))
        assertEquals("unknown", ServiceSource.ofStart(intentIsNull = false, isServiceInterface = false, extra = null))
        assertEquals("unknown", ServiceSource.ofStart(intentIsNull = false, isServiceInterface = false, extra = "10.0.0.1"))
    }

    @Test
    fun `every reason of a failed start gives a recognisable source`() {
        val names = Regex("""^\s*([A-Z]\w*),?\s*$""").let { re -> Src.code("constant/Alert.kt").lines().mapNotNull { re.find(it)?.groupValues?.get(1) } }
        assertTrue(names.size >= 7, "перечисление Alert прочитано: $names")
        for (n in names) {
            val s = ServiceSource.forAlert(n)
            assertTrue(s.startsWith("alert_"), s)
            assertNotEquals(ServiceSource.UNKNOWN, s, n)
            assertTrue(ServiceEventFormat.isValid(line(0, kind = ServiceEventKind.Stop, source = s)), s)
        }
        assertEquals("unknown", ServiceSource.forAlert("x".repeat(80)), "слишком длинное имя — unknown, а не обрезок")
    }

    @Test
    fun `the extra key is one fixed name`() {
        assertEquals("com.hiddify.app.SOURCE", ServiceSource.EXTRA)
    }

    // ------------------------------------------------------------ кольцо

    @Test
    fun `the ring keeps the last 20 records in order`() {
        val store = MemStore()
        val ring = ServiceEventRing(store)
        assertEquals(20, ServiceEventRing.DEFAULT_CAPACITY)
        for (i in 1..25) assertTrue(ring.append(line(i, pid = i)))
        val kept = ring.lines()
        assertEquals(20, kept.size)
        assertEquals((6..25).map { line(it, pid = it) }, kept)
        assertEquals(20, store.value.trimEnd('\n').split('\n').size, "в хранилище те же 20 строк")
        assertTrue(store.value.endsWith("\n"))
    }

    @Test
    fun `fewer records than the capacity are all kept`() {
        val ring = ServiceEventRing(MemStore())
        for (i in 1..3) ring.append(line(i))
        assertEquals(3, ring.lines().size)
        assertEquals(emptyList<String>(), ServiceEventRing(MemStore()).lines())
    }

    @Test
    fun `the ring survives a dead process - a new ring over the same store sees and continues the records`() {
        val store = MemStore()
        val first = ServiceEventRing(store)
        first.append(line(1, pid = 100))
        first.append(line(2, kind = ServiceEventKind.Stop, source = ServiceSource.TILE, pid = 100))
        val second = ServiceEventRing(store) // процесс умер, поднялся новый
        second.append(line(3, source = ServiceSource.STICKY_RESTART, pid = 200))
        val l = second.lines()
        assertEquals(3, l.size)
        assertEquals(listOf(" pid=100", " pid=100", " pid=200"), l.map { it.substring(it.indexOf(" pid=")) }, "по смене pid видно, что процесс умер")
    }

    @Test
    fun `things that are not records are thrown away, records stay`() {
        val store = MemStore("мусор\n" + line(1) + "\nvless://abc@1.2.3.4:443\n" + line(2) + "\n\n  \n10.0.0.1\n")
        val ring = ServiceEventRing(store)
        assertEquals(listOf(line(1), line(2)), ring.lines())
        ring.append(line(3))
        assertEquals(listOf(line(1), line(2), line(3)), store.value.trimEnd('\n').split('\n'), "после записи в файле только записи")
    }

    @Test
    fun `a file with Windows line ends is read the same`() {
        val ring = ServiceEventRing(MemStore(line(1) + "\r\n" + line(2) + "\r\n"))
        assertEquals(listOf(line(1), line(2)), ring.lines())
    }

    @Test
    fun `a string that is not a record is not accepted and the store is not touched`() {
        val store = MemStore()
        val ring = ServiceEventRing(store)
        for (s in listOf("", "hello", "vless://x@1.2.3.4:443", line(1) + " extra", line(1) + "\n" + line(2))) {
            assertFalse(ring.append(s), "«$s»")
        }
        assertEquals(0, store.writes)
    }

    @Test
    fun `a failing store never throws - the record is just lost, the old ones stay readable`() {
        val store = MemStore()
        val ring = ServiceEventRing(store)
        ring.append(line(1))
        store.failWrite = true
        assertFalse(ring.append(line(2)))
        assertEquals(listOf(line(1)), ring.lines())
        store.failWrite = false
        store.failRead = true
        assertEquals(emptyList<String>(), ring.lines(), "не читается — пусто, а не исключение")
        assertTrue(ring.append(line(3)), "не читается — начинаем с пустого и пишем")
        store.failRead = false
        assertEquals(listOf(line(3)), ring.lines())
    }

    @Test
    fun `the stored text stays small - 20 longest records fit in 4 KB`() {
        val store = MemStore()
        val ring = ServiceEventRing(store)
        val longest = ServiceEventFormat.format(ms(12, 0, 0), tz, ServiceEventKind.StartRefused, "a".repeat(40), Int.MAX_VALUE, "b".repeat(40))
        repeat(500) { ring.append(longest) }
        assertEquals(20, ring.lines().size)
        assertTrue(store.value.length <= 20 * (ServiceEventFormat.MAX_LINE_CHARS + 1), "${store.value.length}")
        assertTrue(store.value.length < 4096)
    }

    @Test
    fun `parallel records from many threads give no exception and exactly the capacity of valid lines`() {
        val store = MemStore()
        val ring = ServiceEventRing(store)
        val pool = Executors.newFixedThreadPool(8)
        val errors = AtomicInteger(0)
        val done = CountDownLatch(8)
        for (t in 0 until 8) {
            pool.execute {
                try {
                    for (i in 0 until 25) ring.append(line(t * 100 + i, pid = t))
                } catch (e: Throwable) {
                    errors.incrementAndGet()
                } finally {
                    done.countDown()
                }
            }
        }
        assertTrue(done.await(20, TimeUnit.SECONDS))
        pool.shutdown()
        assertEquals(0, errors.get())
        assertEquals(20, ring.lines().size)
        assertTrue(store.value.trimEnd('\n').split('\n').all { ServiceEventFormat.isValid(it) })
    }

    @Test
    fun `a capacity outside 1 to 200 is refused`() {
        assertThrows(IllegalArgumentException::class.java) { ServiceEventRing(MemStore(), 0) }
        assertThrows(IllegalArgumentException::class.java) { ServiceEventRing(MemStore(), 201) }
        val one = ServiceEventRing(MemStore(), 1)
        one.append(line(1))
        one.append(line(2))
        assertEquals(listOf(line(2)), one.lines())
    }
}
