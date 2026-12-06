package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File

/**
 * T-027, шаг 3: файл `bundle.json` моста (договор 2.5 п. 4): разбор до записи, атомарная запись, приватный каталог.
 * Каталог — настоящий, временный; эталоны — общие с Dart (test/fixtures/migration).
 */
class BundleFileTest {
    @TempDir
    lateinit var tmp: File

    private val bridge = "com.pixellnet.vpn"
    private fun store() = BundleFile(File(tmp, "migration"), bridge)

    @Test
    fun `no file - nothing to read`() {
        assertNull(store().readText())
    }

    @Test
    fun `a good package is written in canonical form, byte for byte as the shared golden file`() {
        val s = store()
        val written = s.write(Fixtures.read("valid/full.json"))
        assertTrue(written.hasContent)
        assertEquals(Fixtures.read("canonical/full.json").trimEnd('\n', '\r'), s.readText())
        assertTrue(s.file.isFile)
        assertEquals("bundle.json", s.file.name)
        assertEquals("migration", s.file.parentFile.name)
    }

    @Test
    fun `no temporary file is left, and a second write replaces the first`() {
        val s = store()
        s.write(Fixtures.read("valid/minimal.json"))
        s.write(Fixtures.read("valid/full.json"))
        assertEquals(listOf("bundle.json"), s.file.parentFile.list()!!.sorted())
        assertEquals(Fixtures.read("canonical/full.json").trimEnd('\n', '\r'), s.readText())
    }

    @Test
    fun `a bad package is refused and the old file stays untouched`() {
        val s = store()
        s.write(Fixtures.read("valid/full.json"))
        val before = s.readText()
        val e = assertThrows(MigrationBundleException::class.java) { s.write("""{"schema":1,"bridge":{}}""") }
        assertEquals(MigrationErrors.BAD_BRIDGE, e.code)
        assertEquals(before, s.readText())
        assertEquals(listOf("bundle.json"), s.file.parentFile.list()!!.sorted())
    }

    @Test
    fun `every invalid fixture is refused and nothing is written`() {
        for (name in Fixtures.names("invalid")) {
            val dir = File(tmp, "inv-" + name.hashCode())
            val s = BundleFile(dir, bridge)
            val text = Fixtures.read("invalid/$name")
            assertThrows(MigrationBundleException::class.java, { s.write(text) }, name)
            assertFalse(s.file.exists(), name)
        }
    }

    @Test
    fun `a package that names another bridge is refused - beta pair uses its own package`() {
        // файл эталона написан для com.pixellnet.vpn.mig; мост com.pixellnet.vpn обязан его не принять
        val e = assertThrows(MigrationBundleException::class.java) { store().write(Fixtures.read("valid/bridge-beta-pair.json")) }
        assertEquals(MigrationErrors.BAD_BRIDGE, e.code)
        val beta = BundleFile(File(tmp, "beta"), "com.pixellnet.vpn.mig")
        beta.write(Fixtures.read("valid/bridge-beta-pair.json"))
        assertTrue(beta.file.isFile)
    }

    @Test
    fun `a broken or foreign file reads as text but is left to the parser, a huge or non-UTF8 file reads as nothing`() {
        val s = store()
        s.file.parentFile.mkdirs()
        s.file.writeText("not json")
        assertEquals("not json", s.readText())

        s.file.writeBytes(byteArrayOf(0x7b, 0x22, 0xC3.toByte(), 0x28, 0x22, 0x7d)) // неверный UTF-8
        assertNull(s.readText())

        s.file.writeBytes(ByteArray((BundleFile.MAX_BYTES + 1).toInt()) { 'a'.code.toByte() })
        assertNull(s.readText())
    }

    @Test
    fun `the directory is created when missing, and a file in its place is an error not a silent loss`() {
        val blocked = File(tmp, "blocked")
        blocked.writeText("I am a file")
        val s = BundleFile(blocked, bridge)
        assertThrows(java.io.IOException::class.java) { s.write(Fixtures.read("valid/minimal.json")) }
    }
}
