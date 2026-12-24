package com.hiddify.hiddify.bg.policy

import com.google.gson.JsonParser
import java.security.MessageDigest

/**
 * T-039: вторая часть строки `tick` — почему растёт процессор на ровном трафике
 * (`docs/app2/dokazatelstva/T-039_cpu-rost.md`, §5.1–5.2). Дописывается В КОНЕЦ строки, только у `tick`:
 *
 * `pk_rx=120 pk_tx=110 csw=15603:61000/12,15610:900/3 wchan=15603:hrtimer_nanosleep*14+do_sys_poll*6 core=15603:2,15610:7
 * cg=/background slack=50000 freq=1401600/2000000 sk=t2u1 bgcpus=0-3 locked=no ign=1 rt=[g=34 ...]` (после хвоста сессия дописывает `cum=`)
 *
 *  - `pk_rx`, `pk_tx` — пакеты своего uid за период;
 *  - `csw` — добровольные/принудительные переключения трёх самых горячих потоков за период;
 *  - `wchan` — где спит самый горячий поток: [WCHAN_SAMPLES] чтений, `имя*число` (`0` — ядро имя не отдаёт);
 *  - `core` — номер ядра процессора, на котором поток выполнялся в последний раз (на момент отметки);
 *  - `cg` — cpuset (или cgroup) процесса, `slack` — запас таймера, нс;
 *  - `freq` — частота cpu0/cpu6, кГц;
 *  - `sk` — свои сокеты TCP (без слушающих и локальных) и UDP из `/proc/net`;
 *  - `bgcpus` — ядра процессора, отданные фоновым приложениям (`/dev/cpuset/background/cpus`);
 *  - `locked` — закреплено ли приложение в недавних MIUI (`locked`, `no`; T-039_miui.md §5);
 *  - `ign` — `1`, если для приложения снята экономия заряда;
 *  - `rt` — строка ядра (`Mobile.runtimeStats()`) в квадратных скобках: внутри неё бывают пробелы. Имена каналов из
 *    подписки (`g_sel`, `g_auto`) в журнал не пишутся: вместо имени — `h:` и 6 знаков SHA-256 ([maskNames]).
 *
 * Всё, что прочитать не удалось, — `?`; исключения наружу не выходят. Чистый Kotlin, без android.*.
 */
class TickProbe(
    private val readText: (String) -> String?,
    /** (rx, tx) пакетов своего uid с загрузки; отрицательное — «не поддерживается». */
    private val readPackets: () -> Pair<Long, Long>?,
    private val uid: Int,
    private val sleepMs: (Long) -> Unit,
    /** Строка ядра; `null` — функции нет (старый libcore) или она не ответила. */
    private val runtimeStats: () -> String?,
    /** `Settings.System` "locked_apps" (MIUI); `null` — ключа нет или не читается. */
    private val readLockedApps: () -> String? = { null },
    private val packageName: String = "",
    private val userId: Int = 0,
    private val ignoringBattery: () -> Boolean? = { null },
) {
    companion object {
        const val WCHAN_SAMPLES = 20
        const val WCHAN_STEP_MS = 50L
        const val HOT_COUNT = 3

        /**
         * Кольцо файла прибора. Строка `tick` с хвостом — до ~1700 байт, отметок 12 в час (20 часов — ~410 КБ), плюс строки
         * `scr_off`/`scr_on` (~65 байт): после обрезки остаётся [RING_KEEP_BYTES], это не меньше 20 часов.
         */
        const val RING_MAX_BYTES = 800L * 1024
        const val RING_KEEP_BYTES = 500L * 1024

        /** Строка ядра длиннее обрезается: вся строка прибора должна уместиться в [RingLog.MAX_LINE_BYTES]. */
        const val MAX_RT_CHARS = 900
        private const val MAX_CG_CHARS = 80
        private const val TCP_LISTEN = "0A"
        private val SPACES = Regex("\\s+")

        /** Ключи строки ядра, значение которых — имя канала; `g_selt`/`g_autot` — типы, не имена. */
        private val NAME_FIELD = Regex("(?<![^ ])(g_sel|g_auto)=(.*?)(?= g_[a-z0-9_]+=|\\z)", RegexOption.DOT_MATCHES_ALL)

        /** Служебные значения ядра (и пусто): это не чужие имена. */
        private val SERVICE_VALUES = setOf("auto", "balance", "none", "", "?")

        /**
         * Имя канала берётся из подписки, а подписка бывает чужой: в журнал идёт только `h:` + первые 6 hex SHA-256.
         * Одно имя — один вид, смена канала между строками видна. Ядро обрезает имя до 20 байт, хэш — от обрезанного.
         */
        fun maskNames(line: String): String = NAME_FIELD.replace(line) { m ->
            val (key, value) = m.destructured
            "$key=${if (value in SERVICE_VALUES) value else nameHash(value)}"
        }

        private fun nameHash(name: String): String = MessageDigest.getInstance("SHA-256")
            .digest(name.toByteArray(Charsets.UTF_8))
            .take(3)
            .joinToString("", prefix = "h:") { "%02x".format(it.toInt() and 0xff) }
    }

    data class Switches(val voluntary: Long, val involuntary: Long)

    /** Накопительные счётчики на момент снимка. */
    class Counters(val packets: Pair<Long, Long>?, val switches: Map<Int, Switches>)

    private fun <T> guard(block: () -> T?): T? = try {
        block()
    } catch (e: Throwable) {
        null // прибор не должен ронять службу связи
    }

    private fun text(path: String): String? = guard { readText(path) }?.trim()?.takeIf { it.isNotEmpty() }

    fun counters(tids: Collection<Int>): Counters {
        val switches = HashMap<Int, Switches>(tids.size * 2)
        for (tid in tids) parseSwitches(text("/proc/self/task/$tid/status"))?.let { switches[tid] = it }
        return Counters(guard { readPackets() }, switches)
    }

    /** Строку ядра зовём и на базе (и выбрасываем): приращения внутри неё тогда считаются за тот же период. */
    fun prime() {
        guard { runtimeStats() }
    }

    private fun parseSwitches(status: String?): Switches? {
        if (status == null) return null
        var vol: Long? = null
        var invol: Long? = null
        for (line in status.lineSequence()) {
            if (line.startsWith("voluntary_ctxt_switches:")) vol = line.substringAfter(':').trim().toLongOrNull()
            if (line.startsWith("nonvoluntary_ctxt_switches:")) invol = line.substringAfter(':').trim().toLongOrNull()
        }
        return Switches(vol ?: return null, invol ?: return null)
    }

    /**
     * Хвост строки `tick`. [hot] — горячие потоки периода (берутся первые [HOT_COUNT]), [before]/[after] — снимки
     * потоков на концах периода.
     */
    fun tail(
        hot: List<HotThread>,
        before: Map<Int, ThreadSample>,
        after: Map<Int, ThreadSample>,
        from: Counters?,
        to: Counters,
    ): String {
        val top = hot.take(HOT_COUNT)
        val csw = if (top.isEmpty()) "-" else top.joinToString(",") { "${it.tid}:${switchDelta(it.tid, before, from, to)}" }
        val core = if (top.isEmpty()) "-" else top.joinToString(",") {
            "${it.tid}:${after[it.tid]?.cpu?.takeIf { n -> n >= 0 } ?: "?"}"
        }
        val wchan = if (top.isEmpty()) "-" else "${top[0].tid}:${wchan(top[0].tid)}"
        return "pk_rx=${packetDelta(from?.packets?.first, to.packets?.first)} " +
            "pk_tx=${packetDelta(from?.packets?.second, to.packets?.second)} " +
            "csw=$csw wchan=$wchan core=$core cg=${cgroup()} slack=${number("/proc/self/timerslack_ns")} " +
            "freq=${frequency(0)}/${frequency(6)} sk=${sockets()} " +
            "bgcpus=${backgroundCpus()} locked=${locked()} ign=${ignoring()} rt=${runtime()}"
    }

    private fun packetDelta(a: Long?, b: Long?): String =
        if (a == null || b == null || a < 0 || b < a) "?" else (b - a).toString()

    private fun switchDelta(tid: Int, before: Map<Int, ThreadSample>, from: Counters?, to: Counters): String {
        val now = to.switches[tid] ?: return "?/?"
        val was = from?.switches?.get(tid)
            // поток родился внутри периода — считаем с нуля, как и его процессор; был, но не прочитался — не выдумываем
            ?: if (from != null && tid !in before) Switches(0, 0) else return "?/?"
        val vol = now.voluntary - was.voluntary
        val invol = now.involuntary - was.involuntary
        return if (vol < 0 || invol < 0) "?/?" else "$vol/$invol"
    }

    private fun wchan(tid: Int): String {
        val seen = LinkedHashMap<String, Int>()
        for (i in 0 until WCHAN_SAMPLES) {
            if (i > 0 && guard { sleepMs(WCHAN_STEP_MS) } == null) break
            // закрытый файл — выходим сразу, секунду впустую не ждём
            val name = text("/proc/self/task/$tid/wchan") ?: break
            val key = name.replace(Regex("""[\s,=:+*\[\]]"""), "_")
            seen[key] = (seen[key] ?: 0) + 1
        }
        if (seen.isEmpty()) return "?"
        return seen.entries.sortedByDescending { it.value }.take(3).joinToString("+") { "${it.key}*${it.value}" }
    }

    private fun cgroup(): String {
        val raw = text("/proc/self/cpuset") ?: text("/proc/self/cgroup") ?: return "?"
        return raw.replace(SPACES, ";").take(MAX_CG_CHARS)
    }

    private fun number(path: String): String = text(path)?.toLongOrNull()?.toString() ?: "?"

    private fun frequency(cpu: Int): String = number("/sys/devices/system/cpu/cpu$cpu/cpufreq/scaling_cur_freq")

    private fun sockets(): String {
        val tcp = socketCount(listOf("/proc/net/tcp", "/proc/net/tcp6"), tcp = true)
        val udp = socketCount(listOf("/proc/net/udp", "/proc/net/udp6"), tcp = false)
        return if (tcp == null && udp == null) "?" else "t${tcp ?: "?"}u${udp ?: "?"}"
    }

    /** Колонки `/proc/net/{tcp,udp}*`: `sl local rem st tx:rx tr:when retrnsmt uid …`. Ни один файл не открылся — `null`. */
    private fun socketCount(paths: List<String>, tcp: Boolean): Int? {
        var total: Int? = null
        for (path in paths) {
            val body = text(path) ?: continue
            total = (total ?: 0) + body.lineSequence().drop(1).count { line ->
                val f = line.trim().split(SPACES)
                f.size > 7 && f[7] == uid.toString() && !(tcp && (f[3] == TCP_LISTEN || isLoopback(f[2])))
            }
        }
        return total
    }

    /** Адрес из `/proc/net` — hex в порядке байт процессора: 127.x.x.x, `::1` и `::ffff:127.x.x.x`. */
    private fun isLoopback(address: String): Boolean {
        val host = address.substringBefore(':')
        return when (host.length) {
            8 -> host.endsWith("7F")
            32 -> host == "00000000000000000000000001000000" || (host.startsWith("0000000000000000FFFF0000") && host.endsWith("7F"))
            else -> false
        }
    }

    private fun backgroundCpus(): String =
        text("/dev/cpuset/background/cpus")?.replace(SPACES, ";")?.take(MAX_CG_CHARS) ?: "?"

    /** `[{"u":<userId>,"pkgs":[...]}]`; `u=-100` — для всех пользователей. Нет ключа или не тот вид — `?`. */
    private fun locked(): String = guard {
        val raw = readLockedApps() ?: return@guard null
        val found = JsonParser.parseString(raw).asJsonArray.any { element ->
            val entry = element.asJsonObject
            val u = entry.get("u").asInt
            (u == userId || u == -100) && entry.getAsJsonArray("pkgs").any { it.asString == packageName }
        }
        if (found) "locked" else "no"
    } ?: "?"

    private fun ignoring(): String = guard { ignoringBattery() }?.let { if (it) "1" else "0" } ?: "?"

    private fun runtime(): String {
        // имена прячем ДО обрезки; не вышло — «?», сырая строка в журнал не попадает
        val s = guard { runtimeStats()?.replace('\n', ' ')?.replace('\r', ' ')?.trim()?.let(::maskNames) }
        return if (s.isNullOrEmpty()) "?" else "[${s.take(MAX_RT_CHARS)}]"
    }
}
