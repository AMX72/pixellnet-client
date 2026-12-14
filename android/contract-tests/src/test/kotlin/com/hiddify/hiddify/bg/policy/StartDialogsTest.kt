package com.hiddify.hiddify.bg.policy

import java.io.File
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-027, «первое подключение после разрешения» (сборка 0.1.107-2, POCO): окно (Dart) ждало службу ≈ 6 с, а человек отвечал на
 * «Запрос на подключение» 13 с — «starting background core...», служба вставала без ядра. Kotlin теперь отвечает на `start`:
 * `true` — запуск запрошен, `false` — человек отвечает на системное окно, ждите.
 *
 * Здесь: решение ([StartDialogs], чистый Kotlin) и проводка в платформенном Kotlin и в Dart (ворота по тексту: Android SDK на ПК нет).
 * Поведение окна при ответе `false` — Dart-тест `test/hiddifycore/core_first_connect_test.dart`.
 */
class StartDialogsTest {
    /** Вопрос системе «нет ли разрешения VPN»: считает обращения и отвечает заданным. */
    private class Ask(private val missing: Boolean) {
        var calls = 0
        fun call(): Boolean {
            calls++
            return missing
        }
    }

    private fun expected(
        tombstone: Boolean = false,
        notifications: Boolean = false,
        vpnMode: Boolean = true,
        ask: Ask = Ask(missing = false),
    ) = StartDialogs.expected(tombstone, notifications, vpnMode) { ask.call() }

    @Test
    fun `VPN permission missing - the person will answer, the window must wait for them`() {
        val ask = Ask(missing = true)
        assertTrue(expected(ask = ask))
        assertEquals(1, ask.calls)
    }

    @Test
    fun `VPN permission already given - no dialog, the window waits as usual on the second connect`() {
        val ask = Ask(missing = false)
        assertFalse(expected(ask = ask))
        assertEquals(1, ask.calls)
    }

    @Test
    fun `a pending notification question is a dialog too, and the system is not asked about VPN then`() {
        val ask = Ask(missing = false)
        assertTrue(expected(notifications = true, ask = ask))
        assertEquals(0, ask.calls, "ответ уже известен, обращение к системе лишнее")
    }

    @Test
    fun `a tombstone starts nothing, so nothing is asked and there is no dialog - even with a pending question`() {
        val ask = Ask(missing = true)
        assertFalse(expected(tombstone = true, notifications = true, ask = ask))
        assertFalse(expected(tombstone = true, ask = ask))
        assertEquals(0, ask.calls)
    }

    @Test
    fun `not the VPN mode - prepare is not called at all and there is no dialog`() {
        val ask = Ask(missing = true)
        assertFalse(expected(vpnMode = false, ask = ask))
        assertEquals(0, ask.calls)
        // вопрос про уведомления от режима службы не зависит
        assertTrue(expected(vpnMode = false, notifications = true, ask = ask))
    }
}

class StartDialogsWiringTest {
    private val handler = Src.code("MethodHandler.kt")
    private val main = Src.code("MainActivity.kt")
    private val mobileDart = File(System.getProperty("core.interface.mobile.dart")).readText(Charsets.UTF_8).replace("\r\n", "\n")

    private fun squash(s: String) = s.filterNot { it.isWhitespace() }

    private fun count(text: String, needle: String) = text.windowed(needle.length).count { it == needle }

    @Test
    fun `Start asks the system BEFORE it starts the service and answers the opposite of the question`() {
        val work = handler.substringAfter("""ChannelOutcome.of("start_failed") {""").substringBefore("}.deliverOnMain(result)")
        val ask = work.indexOf("val dialogExpected = mainActivity.systemDialogExpected()")
        val start = work.indexOf("mainActivity.startService(ServiceSource.DART_START)")
        assertTrue(ask >= 0, "вопрос системе перед запуском: $work")
        assertTrue(start > ask, "startService помечает вопрос про уведомления заданным — спрашивать надо раньше")
        assertEquals("!dialogExpected", work.trim().lines().last().trim(), "ответ окну — последнее выражение работы: true = запуск запрошен")
        assertEquals(1, count(work, "systemDialogExpected()"))
        assertTrue(work.indexOf("!dialogExpected") > start, "ответ уходит после запуска")
    }

    @Test
    fun `MainActivity answers through StartDialogs with the same notification condition as startService`() {
        val body = main.substringAfter("fun systemDialogExpected(): Boolean = StartDialogs.expected(").substringBefore("\n    )\n")
        val flat = squash(body)
        assertTrue(flat.contains("tombstone=BridgeRuntime.isTombstone(this)"), body)
        assertTrue(flat.contains("vpnMode=Settings.serviceMode==ServiceMode.VPN"), body)
        // `prepare` — внутри лямбды: вызывается, только когда ответ ещё нужен
        assertTrue(flat.contains("vpnPermissionMissing={try{VpnService.prepare(this)!=null}catch(e:Exception){false}"), body)
        // условие про уведомления — слово в слово то же, что в startService: если расходятся, окно ждёт не тогда или не ждёт тогда
        val cond = "Build.VERSION.SDK_INT>=Build.VERSION_CODES.TIRAMISU&&!ServiceNotification.checkPermission()&&!notificationsAskedBefore()"
        assertEquals(2, count(squash(main), cond), "условие: в startService и в systemDialogExpected")
        assertTrue(flat.contains("notificationQuestionPending=$cond"), body)
        // сам метод не запускает и ничего не помечает
        assertFalse(body.contains("startService") || body.contains("markNotificationsAsked") || body.contains("launch("), body)
    }

    @Test
    fun `startService forgets the previous alert after the tombstone check and before any dialog`() {
        val start = main.substringAfter("fun startService(source: String) {").substringBefore("private fun startService0()")
        val tombstone = start.indexOf("if (BridgeRuntime.isTombstone(this)) {")
        val clear = start.indexOf("serviceAlerts.value = null")
        val notifications = start.indexOf("notificationPermissionLauncher.launch(")
        val begin = start.indexOf("startService0()", start.indexOf("notificationPermissionLauncher.launch("))
        assertTrue(tombstone in 0 until clear, "надгробие не запускает связь — ему и забывать нечего")
        assertTrue(clear in 0 until notifications, "очистка до первого системного окна")
        assertTrue(begin > clear)
        assertEquals(1, count(main, "serviceAlerts.value = null"), "очищается ровно в одном месте")
        // новые ошибки приходят как раньше — через postValue из onServiceAlert
        assertTrue(main.contains("serviceAlerts.postValue(ServiceEvent(Status.Stopped, type, message))"))
    }

    @Test
    fun `Dart reads the answer as a bool, treats no answer as launched, and waits for the person only on false`() {
        val back = mobileDart.substringAfter("Future<CoreStatus> setupBackground(").substringBefore("Future<bool> _waitServing(")
        assertTrue(back.contains("""final reply = await methodChannel.invokeMethod<bool>("start","""), back)
        assertTrue(back.contains("final launched = reply ?? true;"), "нет ответа (iOS отвечает true, старые сборки — без значения) = запуск запрошен")
        val gate = back.indexOf("if (!launched) {")
        assertTrue(gate > back.indexOf("invokeMethod<bool>(\"start\""))
        assertTrue(back.indexOf("await _waitForPersonsAnswer()") > gate)
        // ожидание человека — до обычного цикла ожидания службы, а не вместо него
        assertTrue(back.indexOf("await _waitForPersonsAnswer()") < back.indexOf("waitStarted:"))
        assertEquals(1, count(back, "await _waitForPersonsAnswer()"), "вызов один (определение — отдельно)")
        assertEquals(1, count(back, "Future<CoreStatus?> _waitForPersonsAnswer() async {"))
    }
}
