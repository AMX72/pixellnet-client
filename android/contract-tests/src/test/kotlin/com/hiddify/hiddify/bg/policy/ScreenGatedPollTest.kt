package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-027, шаг 7б, (0): опрос `GetSystemInfo` в уведомлении — только при включённом экране; приёмник регистрируется ДО опроса;
 * в `catch` опроса уведомление не отменяют.
 */
class ScreenGatedPollTest {
    private class Rig(var screenOn: Boolean) {
        val log = mutableListOf<String>()
        val poll = ScreenGatedPoll(
            isScreenOn = { screenOn },
            begin = { log.add("begin") },
            end = { log.add("end") },
        )
    }

    // ------------------------------------------------------------ логика

    @Test
    fun `service starts with the screen off - the poll does not start`() {
        val r = Rig(screenOn = false)
        r.poll.sync()
        assertFalse(r.log.contains("begin"), "служба поднята ночью (загрузка, запуск системой) — опрос не нужен: ${r.log}")
    }

    @Test
    fun `service starts with the screen on - the poll starts once`() {
        val r = Rig(screenOn = true)
        r.poll.sync()
        assertEquals(listOf("begin"), r.log)
    }

    @Test
    fun `the screen went off between the check and the start - the poll is stopped at once`() {
        val calls = mutableListOf<String>()
        var screen = true
        val poll = ScreenGatedPoll(
            isScreenOn = { screen },
            begin = {
                calls.add("begin")
                screen = false // SCREEN_OFF пришёл, пока запускался опрос
            },
            end = { calls.add("end") },
        )
        poll.sync()
        assertEquals(listOf("begin", "end"), calls)
    }

    @Test
    fun `screen events start and stop the poll`() {
        val r = Rig(screenOn = true)
        r.poll.sync()
        r.screenOn = false
        r.poll.onScreenOff()
        r.screenOn = true
        r.poll.onScreenOn()
        assertEquals(listOf("begin", "end", "begin"), r.log)
    }

    @Test
    fun `a sync with the screen off also stops a poll that is somehow running`() {
        val r = Rig(screenOn = false)
        r.poll.sync()
        assertEquals(listOf("end"), r.log)
    }

    // ------------------------------------------------------------ ворота: ServiceNotification.kt

    private val sn = Src.code("bg/ServiceNotification.kt")

    @Test
    fun `start - the receiver is registered first, then the gated poll, never a bare poll`() {
        val start = Src.between("bg/ServiceNotification.kt", "suspend fun start() {", "private val pollGate")
        assertTrue(start.contains("registerReceiver()"), start)
        assertTrue(start.contains("pollGate.sync()"), start)
        assertTrue(start.indexOf("registerReceiver()") < start.indexOf("pollGate.sync()"), "приёмник — до опроса")
        assertFalse(start.contains("startListenSystemInfo()"), "опрос без проверки экрана запрещён: $start")
    }

    @Test
    fun `the gate asks the power manager and drives the real poll`() {
        val gate = sn.substringAfter("private val pollGate = ScreenGatedPoll(").substringBefore(")\n")
        assertTrue(gate.contains("Application.powerManager.isInteractive"), gate)
        assertTrue(gate.contains("begin = { startListenSystemInfo() }"), gate)
        assertTrue(gate.contains("end = { stopListenSystemInfo() }"), gate)
    }

    @Test
    fun `screen events go through the gate`() {
        val rx = Src.between("bg/ServiceNotification.kt", "override fun onReceive(", "fun close()")
        assertTrue(rx.contains("Intent.ACTION_SCREEN_ON -> {") && rx.contains("pollGate.onScreenOn()"), rx)
        assertTrue(rx.contains("Intent.ACTION_SCREEN_OFF -> {") && rx.contains("pollGate.onScreenOff()"), rx)
        assertFalse(rx.contains("startListenSystemInfo()"), rx)
    }

    @Test
    fun `a failed or cancelled poll no longer cancels the foreground notification`() {
        assertFalse(sn.contains("notification.cancel("), "отмена уведомления службы переднего плана бессмысленна и убирает строку при сбое gRPC")
        assertFalse(sn.contains(".cancel(notificationId)"))
        // логи остались: причина сбоя видна
        assertTrue(sn.contains("""Log.e("notification", "SystemInfo polling failed", e)"""))
    }

    @Test
    fun `the receiver is registered once and the poll job is guarded against a stop that comes first`() {
        val reg = sn.substringAfter("private fun registerReceiver() {").substringBefore("}")
        assertTrue(reg.contains("if (receiverRegistered) return"), reg)
        assertTrue(Regex("""@Synchronized\s+fun startListenSystemInfo\(\)""").containsMatchIn(sn))
        assertTrue(Regex("""@Synchronized\s+fun stopListenSystemInfo\(\)""").containsMatchIn(sn))
        assertTrue(Regex("""@Volatile\s+private var streamingJob""").containsMatchIn(sn))
    }

    @Test
    fun `the trace can ask whether the poll is running`() {
        assertTrue(sn.contains("fun isPolling(): Boolean = streamingJob?.isActive == true"))
    }

    // ------------------------------------------------------------ ворота: startForeground

    @Test
    fun `startForeground is in a try-catch for ForegroundServiceStartNotAllowedException guarded by the SDK version`() {
        val show = Src.between("bg/ServiceNotification.kt", "fun show(profileName: String, @StringRes contentTextId: Int): Boolean {", "suspend fun start()")
        assertTrue(show.contains("try {") && show.contains("service.startForeground("), show)
        assertTrue(show.contains("catch (e: IllegalStateException)"), show)
        assertTrue(show.contains("Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && e is ForegroundServiceStartNotAllowedException"), show)
        assertTrue(show.contains("return false"), show)
        assertTrue(show.contains("throw e"), "прочие сбои startForeground летят дальше, как и раньше: $show")
        assertTrue(show.indexOf("return true") in 0 until show.indexOf("catch (e: IllegalStateException)"))
        assertTrue(Src.raw("bg/ServiceNotification.kt").contains("import android.app.ForegroundServiceStartNotAllowedException"))
    }

    @Test
    fun `the service gives up before the core when the first foreground start is refused`() {
        val start = Src.between("bg/BoxService.kt", "private suspend fun startService() {", "val selectedConfigPath")
        assertTrue(start.contains("val foregroundAllowed = withContext(Dispatchers.Main) {"), start)
        assertTrue(start.contains("if (!foregroundAllowed) {") && start.contains("giveUpStart(REFUSED_FOREGROUND_DENIED)") && start.contains("return"), start)
        val giveUp = Src.between("bg/BoxService.kt", "private suspend fun giveUpStart(reason: String) {", "private fun scheduleStableReset()")
        assertTrue(giveUp.contains("Settings.recordSystemStartRefused(reason, System.currentTimeMillis())"), giveUp)
        assertTrue(giveUp.contains("service.stopSelf()"), giveUp)
        assertTrue(giveUp.contains("status.value = Status.Stopped"), giveUp)
        assertFalse(giveUp.contains("Settings.startedByUser = false"), "это не остановка человеком: следующая загрузка и нажатие должны подняться")
    }
}
