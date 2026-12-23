package com.hiddify.hiddify.bg.policy

import java.util.TimeZone

/**
 * П-0 (разбор «связь отключается сама», 14.12.2026): кто и когда запускал и останавливал службу связи.
 *
 * Чистый Kotlin, без android.*: файл компилирует и приложение, и проект тестов `android/contract-tests`. Склейка с системой
 * (файл, logcat, Intent) — `bg/ServiceEventLog.kt`. Поведение службы эта запись НЕ меняет: только пишет.
 *
 * В записи нет ничего, кроме времени, кода события, короткого кода источника и номера процесса: ни адресов, ни ключей,
 * ни имён профилей, ни данных людей (правило журналов Р-16). Источник проходит через [ServiceSource.normalize]: всё, что не
 * похоже на короткий код `[a-z][a-z0-9_]*`, превращается в `unknown`.
 */
enum class ServiceEventKind(val code: String) {
    /** Служба приняла запуск (человек, плитка, ярлык, окно, система). */
    Start("start"),

    /** Запуск пришёл, но служба уже работает, поднимается или гаснет: проигнорирован. */
    StartSkip("start_skip"),

    /** Запуск отклонён (система без просьбы человека, лимит 3 за 15 минут, «надгробие»): служба гасится. */
    StartRefused("start_refused"),

    /** Служба начала останавливаться (кнопка, плитка, ярлык, отзыв, сбой запуска, окно). */
    Stop("stop"),

    /** Просьба остановить, а служба и так стоит. */
    StopSkip("stop_skip"),

    /**
     * T-038, A1: сеть по умолчанию есть, а интерфейс ядру передать не удалось (10 попыток по 100 мс). Пишется ОДИН раз за
     * серию неудач (кольцо всего на 20 записей: серия не должна вытеснить записи о запусках и остановках).
     */
    NetUnseen("net_unseen"),

    /** T-038, A1: после [NetUnseen] ядро наконец получило интерфейс (отложенный повтор или новое сетевое событие). */
    NetRecovered("net_recovered"),
}

/** Источник запуска или остановки — короткий код. Новые коды добавлять сюда и в [ALL] (тест проверяет оба). */
object ServiceSource {
    /** Ключ дополнения (extra) у Intent/широковещательного сообщения, в котором источник идёт к службе. */
    const val EXTRA = "com.hiddify.app.SOURCE"

    // запросы окна (Dart по каналу `com.hiddify.app/method`)
    const val DART_START = "dart_start"
    const val DART_STOP = "dart_stop"

    /** Автовосстановление разрешения (`vpn_request_permission`): окно само просит показать диалог и запустить. */
    const val DART_RECOVERY = "dart_recovery"

    // человек вне окна
    const val TILE = "tile"
    const val SHORTCUT = "shortcut"
    const val NOTIFICATION = "notification"

    // система
    /** Пустой Intent: система вернула убитую службу (`START_STICKY`). */
    const val STICKY_RESTART = "sticky_restart"

    /** Действие `android.net.VpnService`: «Постоянная сеть». */
    const val ALWAYS_ON = "always_on"

    /** `onRevoke`: другое приложение взяло VPN или разрешение отозвано. */
    const val REVOKE = "revoke"

    /** `onDestroy` службы, которая не успела стать «Остановлена»: остановили не мы. */
    const val DESTROYED = "destroyed"

    // свои пути
    const val BOOT = "boot"
    const val MIGRATION = "migration"
    const val TOMBSTONE = "tombstone"
    const val FOREGROUND_DENIED = "foreground_denied"
    const val UNKNOWN = "unknown"

    /** T-038: записи монитора сети (`net_unseen`, `net_recovered`) — не запуск и не остановка, источник у них один. */
    const val NETWORK = "network"

    val ALL: List<String> = listOf(
        DART_START, DART_STOP, DART_RECOVERY, TILE, SHORTCUT, NOTIFICATION,
        STICKY_RESTART, ALWAYS_ON, REVOKE, DESTROYED,
        BOOT, MIGRATION, TOMBSTONE, FOREGROUND_DENIED, NETWORK, UNKNOWN,
    )

    private val CODE = Regex("""^[a-z][a-z0-9_]{0,39}$""")

    /** Короткий код как есть, иначе [UNKNOWN]: из записи не может утечь ничего, кроме такого кода. */
    fun normalize(raw: String?): String = if (raw != null && CODE.matches(raw)) raw else UNKNOWN

    /** Сбой запуска (`stopAndAlert`): `alert_` + имя причины из перечисления `Alert` строчными. */
    fun forAlert(alertName: String): String = normalize("alert_" + alertName.lowercase())

    /**
     * Кто запустил службу, по тому, что пришло в `onStartCommand`.
     *
     * @param intentIsNull пустой Intent: система вернула убитую службу
     * @param isServiceInterface действие `VpnService.SERVICE_INTERFACE` («Постоянная сеть»)
     * @param extra дополнение [EXTRA], если его положил наш код
     */
    fun ofStart(intentIsNull: Boolean, isServiceInterface: Boolean, extra: String?): String = when {
        intentIsNull -> STICKY_RESTART
        isServiceInterface -> ALWAYS_ON
        else -> normalize(extra)
    }
}

/** Что записать: вид события и необязательная причина-код (`why=`). */
class ServiceEventDraft(val kind: ServiceEventKind, val why: String? = null)

/** Какое событие писать по решению политики запуска и по состоянию службы. */
object ServiceEventRules {
    const val WHY_RUNNING = "running"
    const val WHY_NOT_WANTED = "not_wanted"
    const val WHY_LIMIT = "limit"
    const val WHY_TOMBSTONE = "tombstone"

    /** Запуск отклонён «надгробием» моста (до политики). */
    val TOMBSTONE_REFUSED = ServiceEventDraft(ServiceEventKind.StartRefused, WHY_TOMBSTONE)

    fun forStart(verdict: StartVerdict): ServiceEventDraft = when (verdict) {
        StartVerdict.UserStart, StartVerdict.SystemStart -> ServiceEventDraft(ServiceEventKind.Start)
        StartVerdict.AlreadyRunning -> ServiceEventDraft(ServiceEventKind.StartSkip, WHY_RUNNING)
        StartVerdict.SystemNotWanted -> ServiceEventDraft(ServiceEventKind.StartRefused, WHY_NOT_WANTED)
        StartVerdict.SystemLimit -> ServiceEventDraft(ServiceEventKind.StartRefused, WHY_LIMIT)
    }

    fun forStop(alreadyStopped: Boolean): ServiceEventDraft =
        ServiceEventDraft(if (alreadyStopped) ServiceEventKind.StopSkip else ServiceEventKind.Stop)

    val STOP = ServiceEventDraft(ServiceEventKind.Stop)

    // T-038, A1: монитор сети. Причина «интерфейс не получен» — что не сложилось в последней попытке последнего круга.
    /** `getLinkProperties` вернул `null`: система ещё не отдала свойства сети. */
    const val WHY_NO_LINK_PROPS = "no_link_props"

    /** Свойства есть, а интерфейса по имени нет или он не открылся. */
    const val WHY_NO_INTERFACE = "no_interface"

    /** Повтор по таймеру (1, 2, 4, 8, 16 с, дальше каждые 30 с) дал результат. */
    const val WHY_TIMER = "timer"

    /** Новое сетевое событие дало результат раньше таймера. */
    const val WHY_EVENT = "event"

    /**
     * T-038, A3: сторож взял сеть у системы, потому что монитор считал, что сети нет (`defaultNetwork == null`), а система
     * держала живую сеть. Запись доказывает, что колбэк `onAvailable` потерялся.
     */
    const val WHY_ADOPTED = "adopted"

    fun netUnseen(why: String): ServiceEventDraft = ServiceEventDraft(ServiceEventKind.NetUnseen, why)

    fun netRecovered(byTimer: Boolean): ServiceEventDraft =
        ServiceEventDraft(ServiceEventKind.NetRecovered, if (byTimer) WHY_TIMER else WHY_EVENT)

    /** T-038, A3: сеть взята у системы (см. [WHY_ADOPTED]). */
    val NET_ADOPTED = ServiceEventDraft(ServiceEventKind.NetRecovered, WHY_ADOPTED)
}

/**
 * Строка записи: `2026-12-14T12:19:50+0500 start dart_start pid=1234` и, если есть причина, ` why=limit`.
 * Время — местное с сдвигом (так же, как в `cpu-trace.log`), по нему сверяют `usagestats` и `logcat`.
 */
object ServiceEventFormat {
    private val LINE = Regex(
        """^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{4} (${ServiceEventKind.values().joinToString("|") { it.code }}) """ +
            """[a-z][a-z0-9_]{0,39} pid=\d{1,10}( why=[a-z][a-z0-9_]{0,39})?$""",
    )

    /** Предел длины строки: время 24 + вид 13 + источник 40 + pid 14 + причина 45 с запасом. */
    const val MAX_LINE_CHARS = 160

    fun format(timeMs: Long, tz: TimeZone, kind: ServiceEventKind, source: String, pid: Int, why: String? = null): String {
        val base = "${TraceFormat.timeOf(timeMs, tz)} ${kind.code} ${ServiceSource.normalize(source)} pid=${pid.coerceAtLeast(0)}"
        val reason = if (why != null && ServiceSource.normalize(why) != ServiceSource.UNKNOWN) " why=$why" else ""
        return base + reason
    }

    fun isValid(line: String): Boolean = line.length <= MAX_LINE_CHARS && LINE.matches(line)
}

/** Где лежат записи: в приложении — маленький файл, в тестах — память. */
interface ServiceEventStore {
    fun read(): String
    fun write(value: String)
}

/**
 * Кольцо последних [capacity] записей. Хранится целиком в одном значении ([ServiceEventStore]), по строке на запись.
 * Всё, что не похоже на запись (обрывок после сбоя записи, чужой текст), при следующей записи выбрасывается.
 * Сбой хранилища не пробрасывается: запись нужна для разбора, она не должна ронять связь.
 */
class ServiceEventRing(private val store: ServiceEventStore, private val capacity: Int = DEFAULT_CAPACITY) {
    companion object {
        const val DEFAULT_CAPACITY = 20
    }

    init {
        require(capacity in 1..200) { "capacity вне 1..200" }
    }

    /** `true` — запись сохранена. Строку, не похожую на запись, не принимаем. */
    @Synchronized
    fun append(line: String): Boolean {
        if (!ServiceEventFormat.isValid(line)) return false
        val kept = (readLines() + line).takeLast(capacity)
        return try {
            store.write(kept.joinToString(separator = "\n", postfix = "\n"))
            true
        } catch (e: Exception) {
            false
        }
    }

    /** Записи от старых к новым. */
    @Synchronized
    fun lines(): List<String> = readLines()

    private fun readLines(): List<String> {
        val text = try {
            store.read()
        } catch (e: Exception) {
            ""
        }
        return text.split('\n').map { it.trimEnd('\r') }.filter { ServiceEventFormat.isValid(it) }.takeLast(capacity)
    }
}
