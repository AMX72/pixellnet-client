package com.hiddify.hiddify.bg.policy

/**
 * T-027, шаг 7в: сколько байт прошло через туннель за период — к строке прибора `cpu-trace.log` (bg/policy/CpuTrace.kt).
 *
 * Зачем: после 7б ясно, что процессор при выключенном экране тратит ядро (потоки Go), а вот от чего — от трафика или впустую,
 * по тесту 19 не видно. Рядом с процентами процессора теперь байты `tun0` за тот же период: «процессор при трафике» против
 * «процессора без трафика» считает `scripts/client-tests/noch_test19.py`.
 *
 * Откуда читаем (по порядку; первый, кто ответил; источник пишется в строку, чтобы по журналу было видно, что сработало
 * на телефоне, а не гадать):
 *  1) `proc` — `/proc/net/dev`, строки интерфейсов `tunN` (приложениям с Android 10 `/proc/net` бывает закрыт);
 *  2) `sys`  — `/sys/class/net/tunN/statistics/{rx,tx}_bytes`;
 *  3) `uid`  — `TrafficStats` своего uid: байты наших собственных сокетов (к серверу каналов, мимо туннеля) — запасное, грубее:
 *              в нём есть накладные расходы и служебный трафик, зато не закрыто ни на одной версии.
 *
 * Направления — как у интерфейса. `rx` — принято интерфейсом: ядро записало пакеты в туннель, они ушли в приложения (скачивание);
 * `tx` — отправлено интерфейсом: приложения положили пакеты в туннель, ядро их прочитало (отдача). В запасном `uid`:
 * `rx` — принято нашими сокетами от сервера, `tx` — отправлено им.
 *
 * Чистый Kotlin, без android.*: файлы и `TrafficStats` подставляются. Склейка — `bg/CpuTraceRunner.kt`.
 */
data class TunCounters(val rx: Long, val tx: Long, val src: String)

/** Приращение за период; [src] — откуда оба отсчёта. */
data class TunDelta(val rx: Long, val tx: Long, val src: String)

object TunTraffic {
    const val SRC_PROC = "proc"
    const val SRC_SYS = "sys"
    const val SRC_UID = "uid"

    /** Источника нет или он ни разу не ответил. */
    const val SRC_NONE = "none"

    private val TUN_NAME = Regex("^tun[0-9]+$")
    private val SPACES = Regex("\\s+")

    /** Имя интерфейса туннеля: `tun0`, `tun1`… (VPN у системы один, но сумма по `tunN` не врёт и при пересоздании). */
    fun isTunName(name: String): Boolean = TUN_NAME.matches(name)

    /**
     * Разбор `/proc/net/dev`: после двух строк заголовка идёт `  tun0: <rx_bytes> <rx_packets> … <tx_bytes> …`; у приёма 8 полей,
     * `tx_bytes` — девятое. Складываем все `tunN`. Нет такой строки или она оборвана — `null`.
     */
    fun parseProcNetDev(text: String): TunCounters? {
        var rx = 0L
        var tx = 0L
        var found = false
        for (line in text.lineSequence()) {
            val colon = line.indexOf(':')
            if (colon < 0) continue
            if (!isTunName(line.substring(0, colon).trim())) continue
            val f = line.substring(colon + 1).trim().split(SPACES)
            if (f.size < 9) continue
            val r = f[0].toLongOrNull() ?: continue
            val t = f[8].toLongOrNull() ?: continue
            if (r < 0 || t < 0) continue
            rx += r
            tx += t
            found = true
        }
        return if (found) TunCounters(rx, tx, SRC_PROC) else null
    }

    /** `/sys/class/net/tunN/statistics/{rx,tx}_bytes`: имена интерфейсов и чтение файла подставляются. */
    fun readSys(listIfaces: () -> List<String>?, readFile: (String) -> String?): TunCounters? {
        val names = listIfaces()?.filter { isTunName(it) } ?: return null
        var rx = 0L
        var tx = 0L
        var found = false
        for (n in names) {
            val r = readFile("/sys/class/net/$n/statistics/rx_bytes")?.trim()?.toLongOrNull() ?: continue
            val t = readFile("/sys/class/net/$n/statistics/tx_bytes")?.trim()?.toLongOrNull() ?: continue
            if (r < 0 || t < 0) continue
            rx += r
            tx += t
            found = true
        }
        return if (found) TunCounters(rx, tx, SRC_SYS) else null
    }

    /** `TrafficStats.getUidRxBytes/getUidTxBytes`: «не поддерживается» — `-1` (`TrafficStats.UNSUPPORTED`). */
    fun fromUid(rx: Long, tx: Long): TunCounters? = if (rx < 0 || tx < 0) null else TunCounters(rx, tx, SRC_UID)

    /** Первый источник, который ответил. Каждый сам отвечает `null` на «не могу»; исключение из источника — тоже «не могу». */
    fun read(procNetDev: () -> String?, sys: () -> TunCounters?, uid: () -> TunCounters?): TunCounters? =
        guarded { procNetDev()?.let { parseProcNetDev(it) } }
            ?: guarded(sys)
            ?: guarded(uid)

    /**
     * Приращение между двумя снимками. Разные источники в начале и конце периода — не сравниваем (байты разного рода): `null`.
     * Счётчик стал меньше (туннель пересоздан, `tun0` начал с нуля) — считаем с нуля, а не отрицательное число.
     */
    fun delta(prev: TunCounters?, cur: TunCounters?): TunDelta? {
        if (prev == null || cur == null || prev.src != cur.src) return null
        return TunDelta(step(prev.rx, cur.rx), step(prev.tx, cur.tx), cur.src)
    }

    private fun step(prev: Long, cur: Long): Long = if (cur >= prev) cur - prev else cur

    private fun guarded(f: () -> TunCounters?): TunCounters? = try {
        f()
    } catch (e: Exception) {
        null
    }
}
