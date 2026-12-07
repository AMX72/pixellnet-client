package com.hiddify.hiddify.bg

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File

/**
 * T-027, шаг 4 (находка шага 7 от 07.12; план переезда §2.2 п. 1): порты ядра нового приложения не совпадают с портами моста.
 *
 * Часть 1 — чистая логика ([CorePorts]); часть 2 — сверка с Dart (`lib/hiddifycore/core_ports.dart`: те же числа); часть 3 — ворота:
 * в исходниках нет числа порта вне [CorePorts] (именно так порты и остались общими: на шаге 4 их просто не искали).
 * Настоящая проверка — на телефоне (шаг 7, тест 4): `ss -ltnp` у моста и у нового на разных портах.
 */
class CorePortsTest {
    // Порты, которые держит рабочее приложение и мост у людей (план переезда §1.3, «Порты ядра»).
    private val oldGrpc = setOf(17078, 17079)
    private val oldCore = setOf(12334, 12335, 12336, 12337, 16756)
    private val coreLanDefault = 12338 // «Делиться по сети»: ядро держит само

    private val dart = File(System.getProperty("core.ports.dart")).readText(Charsets.UTF_8)
    private val kotlinDir = File(System.getProperty("kotlin.dir"))

    // ------------------------------------------------------------ логика

    @Test
    fun `the bridge and all earlier builds keep the ports the working app holds`() {
        assertEquals(17078, CorePorts.LEGACY.front)
        assertEquals(17079, CorePorts.LEGACY.back)
        for (mode in listOf("bridge", "", "none", "oops", null)) {
            assertEquals(CorePorts.LEGACY, CorePorts.forMode(mode), "режим «$mode» — прежние порты")
        }
    }

    @Test
    fun `the new app has its own gRPC ports - 17088 and 17089 - and shares none with the bridge`() {
        assertEquals(17088, CorePorts.APP.front)
        assertEquals(17089, CorePorts.APP.back)
        assertEquals(CorePorts.APP, CorePorts.forMode("app"))
        for (p in listOf(CorePorts.APP.front, CorePorts.APP.back)) assertFalse(p in oldGrpc, "порт $p занят прежним приложением")
        // и сдвиг ровно на 10, как в плане (проверяется глазами и при ревью)
        assertEquals(CorePorts.LEGACY.front + 10, CorePorts.APP.front)
        assertEquals(CorePorts.LEGACY.back + 10, CorePorts.APP.back)
    }

    @Test
    fun `the mode is compared exactly - a lookalike does not switch the ports`() {
        assertEquals(CorePorts.LEGACY, CorePorts.forMode("APP"))
        assertEquals(CorePorts.LEGACY, CorePorts.forMode("app "))
        assertEquals(CorePorts.LEGACY, CorePorts.forMode("application"))
    }

    // ------------------------------------------------------------ Dart: те же числа

    /** `static const CorePorts <имя> = CorePorts._(...)` → поле → число. */
    private fun dartSet(name: String): Map<String, Int> {
        val body = Regex("""static const CorePorts $name = CorePorts\._\((.*?)\);""", RegexOption.DOT_MATCHES_ALL).find(dart)?.groupValues?.get(1)
            ?: error("в core_ports.dart нет набора $name")
        return Regex("""(\w+):\s*(\d+)""").findAll(body).associate { it.groupValues[1] to it.groupValues[2].toInt() }
    }

    @Test
    fun `Kotlin and Dart hold the same gRPC ports for each mode`() {
        val legacy = dartSet("legacy")
        val app = dartSet("app")
        assertEquals(CorePorts.LEGACY.front, legacy["grpcFront"])
        assertEquals(CorePorts.LEGACY.back, legacy["grpcBack"])
        assertEquals(CorePorts.APP.front, app["grpcFront"])
        assertEquals(CorePorts.APP.back, app["grpcBack"])
    }

    @Test
    fun `Dart - the new set is the old one plus 10 everywhere and touches nothing old`() {
        val legacy = dartSet("legacy")
        val app = dartSet("app")
        for ((field, old) in legacy) assertEquals(old + 10, app[field], "поле $field нового набора = прежнее + 10")
        // «Делиться по сети»: у прежнего набора поля нет (ядро берёт свои 12338), у нового — 12338 + 10
        assertEquals(coreLanDefault + 10, app["lanSharing"])
        assertFalse(legacy.containsKey("lanSharing"))
        // ни одного общего порта со всем, что занимает старое приложение
        val taken = oldGrpc + oldCore + coreLanDefault
        for ((field, port) in app) assertFalse(port in taken, "новое приложение: $field = $port занят старым")
        // и прежний набор Dart — ровно то, что занимает рабочее приложение (его менять нельзя)
        assertEquals(oldGrpc + oldCore, legacy.values.toSet())
    }

    // ------------------------------------------------------------ ворота: числа портов — только в двух местах

    private fun noComments(s: String): String =
        s.replace(Regex("""/\*.*?\*/""", RegexOption.DOT_MATCHES_ALL), "").replace(Regex("""//[^\n]*"""), "")

    @Test
    fun `Settings reads the default gRPC port from the set of the build mode, not from a number`() {
        val settings = noComments(File(kotlinDir, "Settings.kt").readText(Charsets.UTF_8))
        assertTrue(
            Regex("""getInt\(SettingsKey\.GRPC_PORT,\s*CorePorts\.forMode\(BuildConfig\.PIXELLNET_MODE\)\.front\)""").containsMatchIn(settings),
            "значение по умолчанию grpc_port берётся из CorePorts по режиму сборки",
        )
    }

    @Test
    fun `no Kotlin source of the app writes a gRPC port number outside CorePorts`() {
        val pattern = Regex("""\b(17078|17079|17088|17089)\b""")
        val offenders = kotlinDir.walkTopDown()
            .filter { it.isFile && it.extension == "kt" && it.name != "CorePorts.kt" }
            .filter { pattern.containsMatchIn(noComments(it.readText(Charsets.UTF_8))) }
            .map { it.relativeTo(kotlinDir).path }
            .toList()
        assertTrue(offenders.isEmpty(), "число порта gRPC записано в: $offenders — брать из CorePorts")
    }

    @Test
    fun `the Dart mobile core interface takes the ports from the set, it writes no number`() {
        val mobile = noComments(File(System.getProperty("core.interface.mobile.dart")).readText(Charsets.UTF_8))
        assertFalse(Regex("""\b(17078|17079|17088|17089)\b""").containsMatchIn(mobile), "в core_interface_mobile.dart числа портов быть не должно")
        assertTrue(mobile.contains("CorePorts.current.grpcFront") && mobile.contains("CorePorts.current.grpcBack"))
    }

    @Test
    fun `the old and the new sets differ in every port - none can be taken from the other by a typo`() {
        assertNotEquals(CorePorts.LEGACY.front, CorePorts.APP.front)
        assertNotEquals(CorePorts.LEGACY.back, CorePorts.APP.back)
        assertNotEquals(CorePorts.APP.front, CorePorts.APP.back)
    }
}
