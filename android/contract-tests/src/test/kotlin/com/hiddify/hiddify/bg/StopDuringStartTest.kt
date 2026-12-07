package com.hiddify.hiddify.bg

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File

/**
 * T-027, сверка каталога состояний с ядром, п. 19 (docs/app2/dizajn/sostoyaniya-svyerka-yadra.md, «Где мост ломает отмену», п. 2):
 * «Отмена» / остановка пришла, пока служба ещё в `Mobile.setup` (его прервать нельзя). Раньше setup, закончив уже после
 * `Mobile.close`, оставлял поднятый gRPC-сервер ядра и объявлял службу запущенной — вероятный источник «createService»
 * на быстрых нажатиях. Платформенный Kotlin без Android SDK не собрать — ворота читают исходник как текст;
 * настоящая проверка — на телефоне (шаг 7 брифа T-027, быстрые «Подключить → Отмена»).
 */
class StopDuringStartTest {
    private val kotlinDir = File(System.getProperty("kotlin.dir"))
    private val box = File(kotlinDir, "bg/BoxService.kt").readText(Charsets.UTF_8).replace("\r\n", "\n")
        .lines().filterNot { it.trim().startsWith("//") || it.trim().startsWith("*") || it.trim().startsWith("/**") }
        .joinToString("\n")

    private fun body(from: String, to: String) = box.substringAfter(from).substringBefore(to)

    @Test
    fun `the stop request is remembered by stopService and wiped by a fresh start`() {
        assertTrue(Regex("""@Volatile\s+private var stopRequested = false""").containsMatchIn(box), "флаг виден из потока запуска и потока остановки")
        val stop = body("private fun stopService() {", "notification.close()")
        assertTrue(stop.contains("if (status.value == Status.Stopped) return"), stop)
        assertTrue(stop.indexOf("if (status.value == Status.Stopped) return") < stop.indexOf("stopRequested = true"), "службу, которая и так стоит, не помечаем")
        assertTrue(stop.indexOf("stopRequested = true") < stop.indexOf("status.value = Status.Stopping"), "флаг ставится ДО смены состояния")
        val start = body("internal fun onStartCommand(): Int {", "GlobalScope.launch")
        assertTrue(start.contains("stopRequested = false"), start)
        assertTrue(start.indexOf("if (status.value != Status.Stopped) return Service.START_NOT_STICKY") < start.indexOf("stopRequested = false"), "повторный запуск уже работающей службы флаг не сбрасывает")
    }

    @Test
    fun `startService checks it right after the setup and before it announces Started`() {
        val start = body("private suspend fun startService() {", "fun serviceReload()")
        val afterSetup = start.substringAfter("if (setupError != null) {")
        val guard = afterSetup.substringAfter("if (stopRequested) {").substringBefore("status.postValue(Status.Started)")
        assertTrue(afterSetup.contains("if (stopRequested) {"), "проверка после setup")
        assertTrue(guard.contains("runCatching { Mobile.close(4L) }"), "ядро закрывается ещё раз: его gRPC-сервер уже поднят")
        assertTrue(guard.contains("return") && guard.indexOf("Mobile.close(4L)") < guard.indexOf("return"), "закрыли, вышли и службу запущенной не объявляем")
        assertFalse(guard.contains("Status.Started"), guard)
        assertTrue(
            afterSetup.indexOf("if (stopRequested) {") < afterSetup.indexOf("status.postValue(Status.Started)"),
            "проверка раньше, чем Started",
        )
        // и она одна: Started после неё
        assertEquals(1, Regex("""status\.postValue\(Status\.Started\)""").findAll(start).count())
    }
}
