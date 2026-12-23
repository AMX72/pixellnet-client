package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File

/**
 * П-0 (разбор «связь отключается сама», 14.12.2026): ворота по тексту для склейки записи «кто запускал и останавливал службу»
 * с платформенным Kotlin (`BoxService`, `MainActivity`, `MethodHandler`, плитка, ярлык, уведомление, мост, окно диагностики).
 * Платформенный Kotlin без Android SDK не собрать — читаем исходник; поведение самой записи — [ServiceEventsTest].
 * Настоящая проверка — на телефоне: `adb logcat -s PXL-SVC` и файл `service-events.log`.
 *
 * Главное, что охраняется: КАЖДЫЙ путь запуска и остановки передаёт источник, а запись делается ДО самого действия
 * (процесс может умереть на его середине) и не меняет ход службы.
 */
class ServiceEventWiringTest {
    private val kotlinDir = File(System.getProperty("kotlin.dir"))

    private val box = Src.code("bg/BoxService.kt")
    private val main = Src.code("MainActivity.kt")

    private fun allKotlin(): List<File> = kotlinDir.walkTopDown().filter { it.isFile && it.extension == "kt" }.toList()

    private fun rel(f: File): String = f.relativeTo(kotlinDir).path.replace('\\', '/')

    private fun codeOf(f: File): String = Src.code(rel(f))

    // ------------------------------------------------------------ все места запуска и остановки передают источник

    @Test
    fun `every caller of BoxService start and stop passes a ServiceSource constant, and these are all the callers`() {
        val re = Regex("""BoxService\.(start|stop)\(([^)]*)\)""")
        val found = allKotlin().flatMap { f ->
            re.findAll(codeOf(f)).map { "${rel(f)}:${it.groupValues[1]}:${it.groupValues[2].trim()}" }.toList()
        }.sorted()
        val expected = listOf(
            "MethodHandler.kt:stop:ServiceSource.DART_STOP",
            "ShortcutActivity.kt:start:ServiceSource.SHORTCUT",
            "ShortcutActivity.kt:stop:ServiceSource.SHORTCUT",
            "bg/BootReceiver.kt:start:ServiceSource.BOOT",
            "bg/TileService.kt:start:ServiceSource.TILE",
            "bg/TileService.kt:stop:ServiceSource.TILE",
            "migration/platform/BridgeRuntime.kt:stop:ServiceSource.MIGRATION",
        ).sorted()
        assertEquals(expected, found)
    }

    @Test
    fun `the start and stop of BoxService take a source with no default, so a new caller cannot forget it`() {
        assertTrue(box.contains("fun start(source: String) {"))
        assertTrue(box.contains("fun stop(source: String) {"))
        assertFalse(box.contains("fun start() {"))
        assertFalse(box.contains("fun stop() {"))
        assertTrue(main.contains("fun startService(source: String) {"))
        assertFalse(Regex("""fun (start|stop|startService)\([^)]*=\s*ServiceSource""").containsMatchIn(box + main), "значения по умолчанию у источника нет")
    }

    @Test
    fun `the window starts the service with the source of the request, a dialog that returns later keeps it`() {
        // MethodHandler (Dart start) и MainActivity: нулевых вызовов startService() не осталось
        for (f in listOf("MethodHandler.kt", "MainActivity.kt")) {
            assertFalse(Regex("""\bstartService\(\)""").containsMatchIn(Src.code(f)), "$f: startService() без источника")
        }
        assertTrue(Src.code("MethodHandler.kt").contains("mainActivity.startService(ServiceSource.DART_START)"))
        // диалоги (уведомления, разрешение) возвращаются позже: источник ждёт в поле и берётся оттуда
        assertEquals(3, Regex("""startService\(startSource\)""").findAll(main).count())
        assertTrue(main.contains("private var startSource = ServiceSource.DART_START"))
        assertTrue(main.contains("@Volatile\n    private var startSource"), "поле читают из потока IO")
        val retry = main.substringAfter("fun requestVpnPermissionAndRetry() {").substringBefore("lifecycleScope.launch")
        assertTrue(retry.contains("startSource = ServiceSource.DART_RECOVERY"), "автовосстановление разрешения — свой источник")
        val start = main.substringAfter("fun startService(source: String) {").substringBefore("Build.VERSION")
        assertTrue(start.contains("startSource = source"))
        assertTrue(start.indexOf("startSource = source") < start.indexOf("BridgeRuntime.isTombstone(this)"))
        assertTrue(start.contains("ServiceEventLog.record(ServiceEventRules.TOMBSTONE_REFUSED, source)"))
    }

    @Test
    fun `the Intent that starts the service carries the source, in the window and in BoxService start`() {
        val creations = allKotlin().flatMap { f ->
            codeOf(f).lines().filter { it.contains("Settings.serviceClass())") && it.contains("Intent(") && !it.contains("setAction(Action.SERVICE)") }.map { rel(f) to it.trim() }
        }
        assertEquals(setOf("MainActivity.kt", "bg/BoxService.kt"), creations.map { it.first }.toSet(), "запуск службы собирают ровно в двух местах")
        assertEquals(2, creations.size)
        for ((f, l) in creations) assertTrue(l.contains(".putExtra(ServiceSource.EXTRA,"), "$f: $l")
        assertTrue(creations.first { it.first == "MainActivity.kt" }.second.contains("startSource"))
        assertTrue(creations.first { it.first == "bg/BoxService.kt" }.second.contains("ServiceSource.normalize(source)"))
    }

    @Test
    fun `every broadcast that closes the service carries the source - the call BoxService stop and the button in the notification`() {
        val sites = allKotlin().flatMap { f ->
            val c = codeOf(f)
            Regex("""Intent\(Action\.SERVICE_CLOSE\)""").findAll(c).map { m -> rel(f) to c.substring(m.range.first, minOf(c.length, m.range.first + 260)) }.toList()
        }
        assertEquals(setOf("bg/BoxService.kt", "bg/ServiceNotification.kt"), sites.map { it.first }.toSet())
        assertEquals(2, sites.size)
        for ((f, t) in sites) assertTrue(t.contains(".putExtra(ServiceSource.EXTRA"), "$f: $t")
        val sn = Src.code("bg/ServiceNotification.kt")
        assertTrue(sn.contains(".putExtra(ServiceSource.EXTRA, ServiceSource.NOTIFICATION)"))
        // тот же PendingIntent система отдаёт повторно со старыми дополнениями, если не обновить
        assertTrue(sn.contains("flags or PendingIntent.FLAG_UPDATE_CURRENT"))
    }

    // ------------------------------------------------------------ остановка: единственный вход и запись до действия

    @Test
    fun `a stop goes through stopFrom only, and stopFrom writes the record before it stops`() {
        val calls = Regex("""(?<!fun )\bstopService\(\)""").findAll(box).count()
        assertEquals(1, calls, "stopService() зовёт только stopFrom")
        val from = box.substringAfter("private fun stopFrom(source: String) {").substringBefore("private fun sourceOf")
        assertTrue(from.contains("ServiceEventLog.record(ServiceEventRules.forStop(status.value == Status.Stopped), source)"), from)
        assertTrue(from.contains("stopService()"))
        assertTrue(from.indexOf("ServiceEventLog.record(") < from.indexOf("stopService()"), "запись — до остановки")
        // приёмник и onRevoke
        val rx = box.substringAfter("Action.SERVICE_CLOSE -> {").substringBefore("Action.LINK_STATE")
        assertTrue(rx.contains("stopFrom(ServiceSource.normalize(intent.getStringExtra(ServiceSource.EXTRA)))"), rx)
        val revoke = box.substringAfter("fun onRevoke() {").substringBefore("internal fun sendNotification")
        assertTrue(revoke.contains("stopFrom(ServiceSource.REVOKE)") && !revoke.contains("stopService()"), revoke)
    }

    @Test
    fun `a failed start, a refused foreground, a destroy that nobody asked for - each leaves a stop record`() {
        val alert = box.substringAfter("private suspend fun stopAndAlert(").substringBefore("internal fun onStartCommand")
        assertTrue(alert.contains("ServiceEventLog.record(ServiceEventRules.STOP, ServiceSource.forAlert(type.name))"), alert)
        assertTrue(alert.indexOf("ServiceEventLog.record(") < alert.indexOf("Settings.startedByUser = false"), "запись первой строкой")
        val giveUp = box.substringAfter("private suspend fun giveUpStart(reason: String) {").substringBefore("private fun scheduleStableReset()")
        assertTrue(giveUp.contains("ServiceEventLog.record(ServiceEventRules.STOP, ServiceSource.normalize(reason))"), giveUp)
        assertTrue(giveUp.indexOf("ServiceEventLog.record(") < giveUp.indexOf("service.stopSelf()"))
        val destroy = box.substringAfter("fun onDestroy() {").substringBefore("fun onRevoke()")
        assertTrue(destroy.contains("if (status.value != Status.Stopped) {"), destroy)
        assertTrue(destroy.contains("ServiceEventLog.record(ServiceEventRules.STOP, ServiceSource.DESTROYED)"), destroy)
        assertTrue(destroy.indexOf("ServiceEventLog.record(") < destroy.indexOf("binder.close()"))
    }

    // ------------------------------------------------------------ запуск: запись по решению политики, до отказа и до stopSelf

    @Test
    fun `onStartCommand records every verdict of the policy before it acts on it, and the tombstone says why it refused`() {
        val onStart = box.substringAfter("internal fun onStartCommand(intent: Intent?): Int {").substringBefore("fun onBind(")
        val decideEnd = onStart.indexOf("nowMs = System.currentTimeMillis(),")
        val rec = onStart.indexOf("ServiceEventLog.record(ServiceEventRules.forStart(decision.verdict), sourceOf(intent))")
        val refusal = onStart.indexOf("if (!decision.proceed) {")
        assertTrue(decideEnd in 0 until rec, "запись — после решения политики")
        assertTrue(rec in 0 until refusal, "запись — до отказа и до stopSelf")
        assertEquals(1, Regex("""ServiceEventLog\.record\(ServiceEventRules\.forStart""").findAll(box).count())
        val tomb = onStart.substringAfter("if (BridgeRuntime.isTombstone(service)) {").substringBefore("}")
        assertTrue(tomb.contains("ServiceEventLog.record(ServiceEventRules.TOMBSTONE_REFUSED, sourceOf(intent))"), tomb)
        assertTrue(tomb.indexOf("ServiceEventLog.record(") < tomb.indexOf("service.stopSelf()"))
        // источник — по intent: пустой = система вернула убитую службу, SERVICE_INTERFACE = «Постоянная сеть», иначе дополнение
        val src = box.substringAfter("private fun sourceOf(intent: Intent?): String = ServiceSource.ofStart(").substringBefore(")\n")
        assertTrue(src.contains("intentIsNull = intent == null"), src)
        assertTrue(src.contains("isServiceInterface = intent?.action == VpnService.SERVICE_INTERFACE"), src)
        assertTrue(src.contains("extra = intent?.getStringExtra(ServiceSource.EXTRA)"), src)
    }

    @Test
    fun `BoxService start and the window both write a refusal of the tombstone with the source they were given`() {
        val start = box.substringAfter("fun start(source: String) {").substringBefore("runBlocking")
        assertTrue(start.contains("ServiceEventLog.record(ServiceEventRules.TOMBSTONE_REFUSED, ServiceSource.normalize(source))"), start)
    }

    @Test
    fun `records are written from the service, the window and the network monitor only, nowhere else`() {
        val files = allKotlin().filter { Regex("""ServiceEventLog\.record\(""").containsMatchIn(codeOf(it)) }.map { rel(it) }.toSet()
        // T-038, A1/A3: монитор сети пишет `net_unseen` и `net_recovered` (источник `network`) — только при неудаче и при восстановлении (в т.ч. why=adopted)
        assertEquals(setOf("bg/BoxService.kt", "MainActivity.kt", "bg/DefaultNetworkMonitor.kt"), files)
        // в мониторе — только эти два вида записи и только с источником network
        val calls = Regex("""ServiceEventLog\.record\(([^\n]*)\)""").findAll(Src.code("bg/DefaultNetworkMonitor.kt")).map { it.groupValues[1].trim() }.toList()
        assertEquals(
            listOf(
                "ServiceEventRules.netUnseen(lastWhy), ServiceSource.NETWORK",
                "ServiceEventRules.netRecovered(byTimer), ServiceSource.NETWORK",
                "ServiceEventRules.NET_ADOPTED, ServiceSource.NETWORK",
            ),
            calls,
        )
    }

    // ------------------------------------------------------------ склейка: logcat, файл, окно диагностики

    @Test
    fun `the log line goes to logcat under the tag PXL-SVC and into the file, and never throws`() {
        val log = Src.code("bg/ServiceEventLog.kt")
        assertTrue(log.contains("""const val TAG = "PXL-SVC""""))
        assertTrue("PXL-SVC".length <= 23, "тег logcat не длиннее 23 знаков")
        assertTrue(log.contains("""const val FILE_NAME = "service-events.log""""))
        val rec = log.substringAfter("fun record(draft: ServiceEventDraft, source: String) {").substringBefore("/** Последние записи")
        assertTrue(rec.contains("Log.i(TAG, line)"), rec)
        assertTrue(rec.contains("ring.append(line)"), rec)
        assertTrue(rec.indexOf("Log.i(TAG, line)") < rec.indexOf("ring.append(line)"), "строка в logcat остаётся, даже если файл не пишется")
        assertTrue(rec.contains("try {") && rec.contains("catch (e: Exception)"), rec)
        assertTrue(log.substringAfter("fun lines(): List<String> =").contains("catch (e: Exception)"))
        // файл: внешняя папка приложения (снять без root), запасной вариант — внутренняя; запись через временный файл
        assertTrue(log.contains("getExternalFilesDir(null) ?: Application.application.filesDir"))
        assertTrue(log.contains("tmp.renameTo(file)"))
        assertTrue(log.contains("val line = ServiceEventFormat.format("), "строку собирает только форматтер, который проверяет источник")
    }

    @Test
    fun `no address, key, profile or setting can reach the record - the record code does not touch them`() {
        for (f in listOf("bg/ServiceEventLog.kt", "bg/policy/ServiceEvents.kt")) {
            val c = Src.code(f)
            for (word in listOf("Settings.", "GrpcSecret", "InetAddress", "activeConfig", "activeProfile", "secret", "getString(", "SharedPreferences", "Uri", "http")) {
                assertFalse(c.contains(word), "$f: «$word»")
            }
        }
        // и записи из BoxService/MainActivity: источник — только константа, нормализованная строка или имя причины сбоя
        for (code in listOf(box, main)) {
            for (m in Regex("""ServiceEventLog\.record\(([^\n]*)\)\n""").findAll(code)) {
                val args = m.groupValues[1]
                assertTrue(
                    Regex("""ServiceSource\.(normalize|forAlert|[A-Z_]+)|sourceOf\(intent\)|, source\)|, source$""").containsMatchIn(args),
                    "источник не из ServiceSource: $args",
                )
            }
        }
    }

    @Test
    fun `the diagnostics window reads the records by the method service_events, the same name on both sides`() {
        val handler = Src.code("PlatformSettingsHandler.kt")
        assertTrue(handler.contains("""ServiceEvents("service_events"),"""))
        assertTrue(handler.contains("Trigger.ServiceEvents.method -> {\n                result.success(ServiceEventLog.lines())\n            }"), "ответ — список строк")
        assertTrue(handler.contains("""const val channelName = "com.hiddify.app/platform""""))
        val dart = File(System.getProperty("diagnostics.dart")).readText(Charsets.UTF_8).replace("\r\n", "\n")
        assertTrue(dart.contains("MethodChannel('com.hiddify.app/platform')"))
        assertTrue(dart.contains(".invokeMethod<List<dynamic>>('service_events')"))
        assertTrue(dart.contains("if (!(isAndroid ?? Platform.isAndroid)) return const [];"), "на других системах метода нет")
        assertTrue(dart.contains("} catch (_) {\n      return const [];"), "сбой метода не роняет сбор диагностики")
    }
}
