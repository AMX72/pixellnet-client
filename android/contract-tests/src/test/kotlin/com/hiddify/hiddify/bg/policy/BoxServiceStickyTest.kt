package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-027, шаг 7б, (а): ворота по тексту для склейки `BoxService.onStartCommand` с политикой запуска
 * ([StartPolicy], [SystemStartGuard]; их поведение — `StartPolicyTest`). Платформенный Kotlin без Android SDK не собрать —
 * читаем исходник как текст; настоящая проверка — на телефоне (`am crash` → служба вернулась ≤ 60 с, `stopIfKilled=false`).
 */
class BoxServiceStickyTest {
    private val box = Src.code("bg/BoxService.kt")
    private val head = "internal fun onStartCommand(intent: Intent?): Int {"
    private val onStart = box.substringAfter(head).substringBefore("fun onBind(")

    @Test
    fun `the tombstone is the first statement and is the only NOT_STICKY answer with stopSelf in front of it`() {
        val body = onStart.lines().map { it.trim() }.filter { it.isNotEmpty() }
        assertEquals("if (BridgeRuntime.isTombstone(service)) {", body.first(), "надгробие — первая строка")
        val block = onStart.substringAfter("if (BridgeRuntime.isTombstone(service)) {").substringBefore("}")
        assertTrue(block.contains("service.stopSelf()") && block.contains("return Service.START_NOT_STICKY"), block)
        // ничего про политику, журнал и флаги до надгробия
        val beforePolicy = onStart.substringBefore("StartPolicy.decide(")
        assertTrue(beforePolicy.indexOf("BridgeRuntime.isTombstone(service)") < beforePolicy.indexOf("val bySystem"))
        for (word in listOf("startGuard", "Settings.", "link.reset", "registerReceiver", "status.value =")) {
            assertFalse(onStart.substringBefore("return Service.START_NOT_STICKY").contains(word), "до надгробия не должно быть $word")
        }
    }

    @Test
    fun `NOT_STICKY lives only in the tombstone block and in the one place that maps a refusal`() {
        assertEquals(2, Regex("""START_NOT_STICKY""").findAll(box).count(), "надгробие + stickiness()")
        assertEquals(1, Regex("""START_STICKY""").findAll(box).count(), "START_STICKY — один раз, в stickiness()")
        val fn = box.substringAfter("private fun stickiness(sticky: Boolean): Int =").substringBefore("fun onBind(")
        assertTrue(fn.contains("if (sticky) Service.START_STICKY else Service.START_NOT_STICKY"), fn)
        // и все остальные выходы onStartCommand идут через неё
        val returns = Regex("""return [^\n]+""").findAll(onStart).map { it.value.trim() }.toList()
        assertEquals(
            listOf("return Service.START_NOT_STICKY", "return stickiness(decision.sticky)", "return stickiness(decision.sticky)"),
            returns,
        )
    }

    @Test
    fun `no early NOT_STICKY for an already running service any more`() {
        assertFalse(box.contains("if (status.value != Status.Stopped) return Service.START_NOT_STICKY"))
        assertTrue(onStart.contains("alreadyRunning = status.value != Status.Stopped,"))
    }

    @Test
    fun `a start by the system is an empty intent or SERVICE_INTERFACE, always-on is the second`() {
        assertTrue(onStart.contains("val bySystem = intent == null || intent.action == VpnService.SERVICE_INTERFACE"))
        assertTrue(onStart.contains("alwaysOn = intent?.action == VpnService.SERVICE_INTERFACE,"))
        assertTrue(onStart.contains("humanWants = Settings.startedByUser,"))
        assertTrue(Src.raw("bg/BoxService.kt").contains("import android.net.VpnService"))
    }

    @Test
    fun `VPNService and ProxyService hand the intent over`() {
        for (f in listOf("bg/VPNService.kt", "bg/ProxyService.kt")) {
            val c = Src.code(f)
            assertTrue(c.contains("service.onStartCommand(intent)"), f)
            assertFalse(c.contains("service.onStartCommand()"), f)
        }
    }

    @Test
    fun `the policy decides after the tombstone and the service obeys it`() {
        val afterTombstone = onStart.substringAfter("return Service.START_NOT_STICKY")
        assertTrue(afterTombstone.contains("val decision = StartPolicy.decide("), afterTombstone)
        assertTrue(afterTombstone.contains("guard = startGuard,"))
        assertTrue(afterTombstone.contains("nowMs = System.currentTimeMillis(),"))
        val refusal = afterTombstone.substringAfter("if (!decision.proceed) {").substringBefore("if (decision.resetGuard)")
        assertTrue(refusal.contains("if (decision.recordRefusal) {") && refusal.contains("Settings.recordSystemStartRefused(REFUSED_LIMIT, System.currentTimeMillis())"), refusal)
        assertTrue(refusal.contains("if (decision.stopSelf) {") && refusal.contains("service.stopSelf()"), refusal)
        assertTrue(refusal.contains("return stickiness(decision.sticky)"), refusal)
        // ничего не запущено до решения: ни статуса, ни приёмника, ни ядра
        val beforeDecision = onStart.substringBefore("val decision = StartPolicy.decide(")
        for (word in listOf("status.value = Status.Starting", "registerReceiver", "GlobalScope.launch", "link.reset")) {
            assertFalse(beforeDecision.contains(word), word)
        }
    }

    @Test
    fun `a system start with a request raises the core by the service, a start by a person wipes the counter`() {
        assertTrue(onStart.contains("if (decision.coreByService) {"))
        val core = onStart.substringAfter("if (decision.coreByService) {").substringBefore("status.value = Status.Starting")
        assertTrue(core.contains("Settings.startCoreAfterStartingService = true"), core)
        val reset = onStart.substringAfter("if (decision.resetGuard) {").substringBefore("if (decision.coreByService)")
        assertTrue(reset.contains("startGuard.reset()") && reset.contains("Settings.clearSystemStartRefused()"), reset)
        // флаг для link.reset ставится ДО него: «Работает» у запуска без Dart — как у плитки
        assertTrue(onStart.indexOf("Settings.startCoreAfterStartingService = true") < onStart.indexOf("link.reset("))
    }

    @Test
    fun `the flag a person started is dropped first thing on a stop, before the long work`() {
        val stop = Src.between("bg/BoxService.kt", "private fun stopService() {", "GlobalScope.launch")
        assertTrue(stop.contains("Settings.startedByUser = false"), stop)
        assertTrue(stop.indexOf("Settings.startedByUser = false") < stop.indexOf("status.value = Status.Stopping"), "до смены состояния")
        assertTrue(stop.indexOf("if (status.value == Status.Stopped) return") < stop.indexOf("Settings.startedByUser = false"))
        // и в самой корутине остановки второго снятия нет (оно уехало вперёд)
        val coroutine = Src.between("bg/BoxService.kt", "private fun stopService() {", "private suspend fun stopAndAlert(").substringAfter("GlobalScope.launch(Dispatchers.IO) {")
        assertFalse(coroutine.contains("Settings.startedByUser = false"), coroutine)
        // сбой запуска тоже снимает
        assertTrue(Src.between("bg/BoxService.kt", "private suspend fun stopAndAlert(", "internal fun onStartCommand").contains("Settings.startedByUser = false"))
        // а ставит флаг запуск (окно, плитка, ярлык, загрузка), как и раньше
        assertTrue(onStart.substringAfter("GlobalScope.launch(Dispatchers.IO) {").contains("Settings.startedByUser = true"))
    }

    @Test
    fun `the counter is wiped after ten minutes of a working service, once, and not after a stop`() {
        val sched = Src.between("bg/BoxService.kt", "private fun scheduleStableReset() {", "fun serviceReload()")
        assertTrue(sched.contains("delay(SystemStartGuard.STABLE_AFTER_MS)"), sched)
        assertTrue(sched.contains("if (status.value == Status.Started && !stopRequested) {") && sched.contains("startGuard.reset()"), sched)
        assertTrue(sched.contains("stableResetJob?.cancel()"), "повторный запуск службы (перезагрузка) заводит таймер заново")
        assertTrue(box.substringAfter("status.postValue(Status.Started)").substringBefore("Mobile.start").contains("scheduleStableReset()"))
        assertTrue(Src.between("bg/BoxService.kt", "private fun stopService() {", "GlobalScope.launch").contains("stableResetJob?.cancel()"))
        assertTrue(Src.between("bg/BoxService.kt", "private suspend fun stopAndAlert(", "internal fun onStartCommand").contains("stableResetJob?.cancel()"))
        assertEquals(10L * 60 * 1000, SystemStartGuard.STABLE_AFTER_MS)
    }

    @Test
    fun `the journal and the record for the window live where the window can read the record`() {
        assertTrue(box.contains("private val startGuard = SystemStartGuard(SettingsStartLedger)"))
        val keys = Src.raw("constant/SettingsKey.kt")
        assertTrue(keys.contains("""const val SYSTEM_START_LOG = "system_start_log""""), "журнал — только для Kotlin, без flutter.")
        assertTrue(keys.contains("""const val SYSTEM_START_REFUSED_AT = "${'$'}{KEY_PREFIX}system_start_refused_at""""), "запись для окна — с flutter.: её читает shared_preferences")
        assertTrue(keys.contains("""const val SYSTEM_START_REFUSED_REASON = "${'$'}{KEY_PREFIX}system_start_refused_reason""""))
        val settings = Src.code("Settings.kt")
        // журнал пишется синхронно: процесс, который перезапускают по кругу, может умереть сразу после записи
        val log = settings.substringAfter("var systemStartLog: String").substringBefore("val systemStartRefusedAt")
        assertTrue(log.contains("SettingsKey.SYSTEM_START_LOG") && log.contains(".commit()") && !log.contains(".apply()"), log)
        val rec = settings.substringAfter("fun recordSystemStartRefused(").substringBefore("fun clearSystemStartRefused")
        assertTrue(rec.contains(".commit()") && !rec.contains(".apply()"), rec)
        assertTrue(Src.code("bg/SettingsStartLedger.kt").contains("object SettingsStartLedger : StartLedgerStore"))
    }

    @Test
    fun `the refusal reasons are the two the window can show`() {
        assertTrue(box.contains("""private const val REFUSED_LIMIT = "limit""""))
        assertTrue(box.contains("""private const val REFUSED_FOREGROUND_DENIED = "foreground_denied""""))
    }

    @Test
    fun `the manifest keeps the service a foreground one of the declared type, as the foreground start needs it`() {
        val m = java.io.File(System.getProperty("manifest.file")).readText(Charsets.UTF_8)
        val vpn = m.substringAfter("""android:name=".bg.VPNService"""").substringBefore("</service>")
        assertTrue(vpn.contains("""android:foregroundServiceType="specialUse""""), vpn)
        assertTrue(m.contains("android.permission.FOREGROUND_SERVICE_SPECIAL_USE"))
    }
}
