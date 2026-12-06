package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File
import java.io.IOException

/**
 * T-027, правка до первого RC, ревью безопасности Р-5: сохранённый `flutter.debug_mode` стирает Kotlin при старте приложения —
 * раньше, чем его прочтёт служба связи, поднятая без Dart (плитка, «Постоянная сеть», перезагрузка).
 */
class DebugModeResetTest {
    private class Mem(val data: MutableMap<String, Any> = mutableMapOf()) : KeyValueStore {
        var failRemove = false
        var failPut = false
        override fun getBoolean(key: String, default: Boolean) = data[key] as? Boolean ?: default
        override fun putBoolean(key: String, value: Boolean) {
            if (failPut) throw IOException("commit")
            data[key] = value
        }
        override fun remove(key: String) {
            if (failRemove) throw IOException("commit")
            data.remove(key)
        }
    }

    private val key = "flutter.debug_mode"

    @Test
    fun `first start - the saved debug_mode is erased and the mark is set`() {
        val flutter = Mem(mutableMapOf(key to true, "flutter.region" to "ru"))
        val native = Mem()
        assertTrue(DebugModeReset(flutter, native).runOnce())
        assertFalse(flutter.data.containsKey(key), "отладка из прежних выпусков не должна дожить до службы")
        assertEquals("ru", flutter.data["flutter.region"], "остальные настройки не трогаем")
        assertEquals(true, native.data[DebugModeReset.MARKER])
    }

    @Test
    fun `next starts do not touch anything - a debug flag set later by a developer build survives`() {
        val flutter = Mem()
        val native = Mem()
        DebugModeReset(flutter, native).runOnce()
        flutter.data[key] = true // позже человек (в режиме разработки) сам включил
        assertFalse(DebugModeReset(flutter, native).runOnce())
        assertEquals(true, flutter.data[key])
    }

    @Test
    fun `nothing saved - still only sets the mark, no error`() {
        val flutter = Mem()
        val native = Mem()
        assertTrue(DebugModeReset(flutter, native).runOnce())
        assertTrue(flutter.data.isEmpty())
        assertEquals(true, native.data[DebugModeReset.MARKER])
    }

    @Test
    fun `erasing failed - the mark is NOT set, the next start tries again`() {
        val flutter = Mem(mutableMapOf(key to true)).also { it.failRemove = true }
        val native = Mem()
        assertThrows(IOException::class.java) { DebugModeReset(flutter, native).runOnce() }
        assertFalse(native.data.containsKey(DebugModeReset.MARKER))
        flutter.failRemove = false
        assertTrue(DebugModeReset(flutter, native).runOnce())
        assertFalse(flutter.data.containsKey(key))
    }

    @Test
    fun `the mark failed to save - the value is already gone and the next start erases nothing new`() {
        val flutter = Mem(mutableMapOf(key to true))
        val native = Mem().also { it.failPut = true }
        assertThrows(IOException::class.java) { DebugModeReset(flutter, native).runOnce() }
        assertFalse(flutter.data.containsKey(key))
    }

    @Test
    fun `a mark of another type does not count as a mark`() {
        val native = Mem(mutableMapOf(DebugModeReset.MARKER to "yes"))
        val flutter = Mem(mutableMapOf(key to true))
        assertTrue(DebugModeReset(flutter, native).runOnce())
        assertFalse(flutter.data.containsKey(key))
    }

    // ------------------------------------------------------------ связи с остальным кодом (читаем исходники как текст)

    private val kotlinDir = File(System.getProperty("kotlin.dir"))
    private fun src(rel: String) = File(kotlinDir, rel).readText(Charsets.UTF_8).replace("\r\n", "\n")

    @Test
    fun `the key is the one Kotlin settings use`() {
        val settingsKey = src("constant/SettingsKey.kt")
        assertTrue(settingsKey.contains("""const val DEBUG_MODE = "${'$'}{KEY_PREFIX}debug_mode""""))
        assertTrue(settingsKey.contains("""private const val KEY_PREFIX = "flutter.""""))
        assertEquals("flutter.debug_mode", DebugModeReset.FLUTTER_DEBUG_KEY)
    }

    @Test
    fun `Application onCreate erases it first, before the core context and before any service can start`() {
        val code = src("Application.kt")
        val body = code.substringAfter("override fun onCreate() {").substringBefore("registerReceiver")
        val firstCall = body.lines().map { it.trim() }.first { it.isNotEmpty() && !it.startsWith("//") && it != "super.onCreate()" }
        assertEquals("com.hiddify.hiddify.migration.platform.DebugModeResetRunner.run(this)", firstCall)
        assertTrue(body.indexOf("DebugModeResetRunner") < body.indexOf("Seq.setContext"))
    }

    @Test
    fun `the service still takes debug from the settings - which are now clean at every start of the process`() {
        // если когда-нибудь BoxService перестанет читать Settings.debugMode, этот тест напомнит пересмотреть правку
        assertTrue(src("bg/BoxService.kt").contains("it.debug = Settings.debugMode"))
    }

    @Test
    fun `the runner uses synchronous writes and never lets an error out of onCreate`() {
        val runner = src("migration/platform/DebugModeResetRunner.kt")
        assertTrue(runner.contains(".commit()"))
        assertFalse(runner.contains(".apply()"), "apply() — асинхронная запись: процесс мог бы завершиться раньше")
        assertTrue(runner.contains("catch (e: Exception)"))
    }
}
