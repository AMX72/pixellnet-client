package com.hiddify.hiddify.bg

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File

/**
 * T-027, находки 1–2 каталога состояний В5.9: «Работает» в уведомлении службы — только когда выбранный канал ответил.
 * Часть 1 — чистая логика ([LinkAnswer]); часть 2 — ворота: читаем исходники службы как текст (платформенный Kotlin без
 * Android SDK не собрать), чтобы правка «заодно» не вернула «Работает» сразу после `Mobile.setup`.
 * Настоящая проверка — на телефоне (шаг 7 брифа T-027).
 */
class LinkAnswerTest {

    // ------------------------------------------------------------ логика

    @Test
    fun `a fresh start with the app - the channel has not answered yet, the line says starting`() {
        val link = LinkAnswer()
        link.reset(coreStartedByService = false)
        assertFalse(link.answered)
    }

    @Test
    fun `a start by the quick tile has no app to report - the old behaviour stays`() {
        val link = LinkAnswer()
        link.reset(coreStartedByService = true)
        assertTrue(link.answered)
    }

    @Test
    fun `the app reports the first answer - the line changes once`() {
        val link = LinkAnswer()
        link.reset(false)
        assertTrue(link.report(true), "значение изменилось — строку надо сменить")
        assertTrue(link.answered)
        assertFalse(link.report(true), "то же значение ещё раз — строку не трогаем (не мигаем уведомлением)")
        assertTrue(link.answered)
    }

    @Test
    fun `a lost channel takes the line back, an answer again brings it forward`() {
        val link = LinkAnswer()
        link.reset(false)
        link.report(true)
        assertTrue(link.report(false))
        assertFalse(link.answered)
        assertTrue(link.report(true))
        assertTrue(link.answered)
    }

    @Test
    fun `a new start does not inherit the answer of the previous one`() {
        val link = LinkAnswer()
        link.reset(false)
        link.report(true)
        link.reset(false)
        assertFalse(link.answered)
    }

    @Test
    fun `a report before the first start is remembered but is wiped by the start`() {
        val link = LinkAnswer()
        assertFalse(link.answered, "до всего — не ответил")
        link.report(true)
        link.reset(false)
        assertFalse(link.answered)
    }

    // ------------------------------------------------------------ ворота (исходники как текст)

    private val kotlinDir = File(System.getProperty("kotlin.dir"))
    private fun src(rel: String) = File(kotlinDir, rel).readText(Charsets.UTF_8).replace("\r\n", "\n")

    /** Код без строк-комментариев: ворота не должны срабатывать на пояснения. */
    private fun code(rel: String) = src(rel).lines().filterNot { it.trim().startsWith("//") || it.trim().startsWith("*") || it.trim().startsWith("/**") }.joinToString("\n")

    @Test
    fun `service - the notification never says started on its own, only through the answer of the channel`() {
        val box = code("bg/BoxService.kt")
        // единственное место, где названа строка «Работает», — функция выбора по ответу канала
        assertEquals(1, Regex("""R\.string\.status_started""").findAll(box).count(), "status_started — только в statusText()")
        val fn = box.substringAfter("private fun statusText(): Int =").substringBefore("private fun onLinkReported")
        assertTrue(fn.contains("if (link.answered) R.string.status_started else R.string.status_starting"), fn)
        // после Mobile.setup показывается строка по ответу, а не безусловная
        val afterSetup = box.substringAfter("it.debug = Settings.debugMode").substringAfter("status.postValue(Status.Started)")
        assertTrue(afterSetup.contains("notification.show(activeProfileName, statusText())"), "после setup — statusText()")
        assertFalse(afterSetup.contains("notification.show(activeProfileName, R.string.status_started)"))
    }

    @Test
    fun `service - Started stays a control state, it does not wait for the channel`() {
        // плитка и ярлык останавливают связь по Status.Started: если он начнёт ждать канал, во время ожидания остановить будет нечем
        val box = code("bg/BoxService.kt")
        val afterSetup = box.substringAfter("it.debug = Settings.debugMode")
        assertTrue(afterSetup.substringBefore("Settings.startCoreAfterStartingService").contains("status.postValue(Status.Started)"))
        assertTrue(code("bg/TileService.kt").contains("Status.Started -> {"))
    }

    @Test
    fun `service - the answer of the app reaches the notification, a new start wipes the old answer`() {
        val box = code("bg/BoxService.kt")
        // приёмник: действие зарегистрировано и обрабатывается
        assertTrue(box.contains("addAction(Action.LINK_STATE)"))
        assertTrue(box.contains("Action.LINK_STATE -> {"))
        assertTrue(box.contains("onLinkReported(intent.getBooleanExtra(Action.EXTRA_LINK_ANSWERED, false))"))
        // строку меняем только при смене значения и только пока служба работает
        val handler = box.substringAfter("private fun onLinkReported(answered: Boolean) {").substringBefore("fun serviceReload()")
        assertTrue(handler.contains("if (!link.report(answered)) return"), handler)
        assertTrue(handler.contains("if (status.value == Status.Started)"), handler)
        assertTrue(handler.contains("notification.show(activeProfileName, statusText())"), handler)
        // новый запуск сбрасывает ответ; сброс — после проверки «уже запущена», надгробие по-прежнему первым
        val start = box.substringAfter("internal fun onStartCommand(): Int {").substringBefore("GlobalScope.launch")
        assertTrue(start.contains("link.reset(Settings.startCoreAfterStartingService)"), start)
        assertTrue(start.indexOf("BridgeRuntime.isTombstone(service)") < start.indexOf("link.reset("))
        assertTrue(start.indexOf("if (status.value != Status.Stopped) return Service.START_NOT_STICKY") < start.indexOf("link.reset("))
    }

    @Test
    fun `method channel - link_state reaches the service and the names match the Dart side`() {
        val handler = code("MethodHandler.kt")
        assertTrue(handler.contains("""LinkState("link_state")"""))
        val branch = handler.substringAfter("Trigger.LinkState.method -> {").substringBefore("else -> result.notImplemented()")
        assertTrue(branch.contains("BoxService.reportLink(answered)"), branch)
        assertTrue(branch.contains("get(Action.EXTRA_LINK_ANSWERED)"), branch)
        // чужим приложениям сообщение недоступно: широковещание адресовано своему пакету
        val report = code("bg/BoxService.kt").substringAfter("fun reportLink(answered: Boolean) {").substringBefore("}\n\n")
        assertTrue(report.contains(".setPackage("), report)
        assertTrue(report.contains("Intent(Action.LINK_STATE)"), report)
        // и приёмник не открыт всем
        assertTrue(code("bg/BoxService.kt").contains("ContextCompat.RECEIVER_NOT_EXPORTED"))

        // Dart: те же имя метода и ключ аргумента
        val dart = File(System.getProperty("link.dart")).readText(Charsets.UTF_8)
        assertTrue(dart.contains("const linkStateMethod = 'link_state';"), "Dart и Kotlin: имя метода")
        assertEquals("answered", Regex("""const val EXTRA_LINK_ANSWERED = "([^"]+)"""").find(src("constant/Action.kt"))!!.groupValues[1])
        assertTrue(dart.contains("const linkStateArgAnswered = 'answered';"), "Dart и Kotlin: ключ аргумента")
    }

    @Test
    fun `the two lines exist in every language of the notification`() {
        val res = File(System.getProperty("res.dir"))
        val dirs = res.listFiles { f -> f.isDirectory && f.name.startsWith("values") }!!
        var checked = 0
        for (d in dirs) {
            val f = File(d, "strings.xml")
            if (!f.isFile) continue
            val text = f.readText(Charsets.UTF_8)
            if (!text.contains("""name="status_starting"""") && !text.contains("""name="status_started"""")) continue
            assertTrue(text.contains("""name="status_starting""""), "${d.name}: нет status_starting")
            assertTrue(text.contains("""name="status_started""""), "${d.name}: нет status_started")
            checked++
        }
        assertTrue(checked >= 12, "ожидалось 12 языков (английский + 11), проверено $checked")
    }
}
