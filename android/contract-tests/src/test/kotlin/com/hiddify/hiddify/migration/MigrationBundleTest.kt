package com.hiddify.hiddify.migration

import com.google.gson.JsonParser
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.DynamicTest
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.TestFactory

/**
 * T-027, шаг 2: договор передачи ключа (docs/kontrakt-perenosa.md), сторона Kotlin.
 * Те же эталонные файлы читает Dart (test/features/migration): круговая проверка «Kotlin ↔ Dart» —
 * обе стороны обязаны дать каноническую запись байт в байт, как у независимого генератора (Python).
 */
class MigrationBundleTest {

    private fun code(block: () -> Unit): String =
        assertThrows(MigrationBundleException::class.java, block).code

    @TestFactory
    fun `valid - parsed, canonical form equals the golden file byte for byte, reparse changes nothing`(): List<DynamicTest> {
        val names = Fixtures.names("valid")
        assertTrue(names.size >= 19, "эталонов мало: ${names.size}")
        assertEquals(names, Fixtures.names("canonical"))
        return names.map { n ->
            DynamicTest.dynamicTest("valid/$n") {
                val bundle = MigrationBundle.parse(Fixtures.read("valid/$n"))
                val canonical = Fixtures.read("canonical/$n")
                assertEquals(canonical, bundle.toJsonString())
                val again = MigrationBundle.parse(canonical)
                assertEquals(canonical, again.toJsonString())
                assertEquals(bundle, again)
                assertEquals(bundle.hashCode(), again.hashCode())
            }
        }
    }

    @TestFactory
    fun `invalid - every case gives exactly its own code, and the message holds no values`(): List<DynamicTest> {
        val names = Fixtures.names("invalid")
        assertTrue(names.size >= 120, "отказов мало: ${names.size}")
        val codes = names.map { it.substringBefore("--") }.toSet()
        for (c in codes) assertTrue(c in MigrationErrors.BUNDLE, "неизвестный код в имени файла: $c")
        for (c in MigrationErrors.BUNDLE - MigrationErrors.TOO_LARGE) assertTrue(c in codes, "нет ни одного отказного эталона для $c")
        return names.map { n ->
            val expected = n.substringBefore("--")
            DynamicTest.dynamicTest("invalid/$n -> $expected") {
                val text = Fixtures.read("invalid/$n")
                val e = assertThrows(MigrationBundleException::class.java) { MigrationBundle.parse(text) }
                assertEquals(expected, e.code)
                val s = e.toString() + " " + e.message
                assertFalse(s.contains("http"))
                assertFalse(s.contains("3f2b8a52"))
                assertFalse(s.contains("4d853cd5"))
            }
        }
    }

    @Test
    fun `full - fields parsed, unknown fields ignored`() {
        val b = MigrationBundle.parse(Fixtures.read("valid/full.json"), "com.pixellnet.vpn")
        assertEquals(1, b.schema)
        assertEquals("com.pixellnet.vpn", b.bridge.`package`)
        assertEquals("0.1.106", b.bridge.version)
        assertEquals(2, b.profiles.size)
        assertEquals("PIXELLNET · Тюмень", b.profiles[0].name)
        assertEquals("https://pixellnet.com/sub/AbCdEf0123456789", b.profiles[0].url)
        assertTrue(b.profiles[0].active)
        assertEquals("Резерв \"B\" \\ / A&B <c> 'd'", b.profiles[1].name)
        assertFalse(b.profiles[1].active)
        assertEquals("3f2b8a52-6c1d-4e0f-9a77-5b1d2c3e4f60", b.identity.installId)
        assertEquals("4d853cd5e7d688e75b3dca9abc2fa52ac8bafb750b6d4dc01b78e2e7bb335f8f", b.identity.hwId)
        assertEquals("exclude", b.perApp!!.mode)
        assertEquals(listOf("org.telegram.messenger"), b.perApp!!.include)
        assertEquals(listOf("ru.ozon.app.android", "ru.sberbankmobile", "com.idamob.tinkoff.android"), b.perApp!!.exclude)
        assertEquals(1L, b.skippedLocalProfiles)
        assertTrue(b.hasContent)
        assertEquals(1L, b.prefs["update_mode"])
        assertEquals(1764400000000L, b.prefs["pixellnet.referral.cached_at"])
        assertEquals(true, b.prefs["pixellnet.welcome.shown"])
    }

    @Test
    fun `minimal - nothing to carry`() {
        val b = MigrationBundle.parse(Fixtures.read("valid/minimal.json"))
        assertFalse(b.hasContent)
        assertTrue(b.prefs.isEmpty())
        assertNull(b.perApp)
        assertEquals(0L, b.skippedLocalProfiles)
        assertNull(b.identity.installId)
        assertNull(b.identity.hwId)
    }

    @Test
    fun `install_id alone without profiles is something to carry`() {
        assertTrue(MigrationBundle.parse(Fixtures.read("valid/identity-no-hw-id-no-profiles.json")).hasContent)
    }

    @Test
    fun `length boundary - exactly 200000 chars is fine, 200001 is too large`() {
        val base = Fixtures.read("canonical/minimal.json")
        val pad = " ".repeat(MigrationLimits.MAX_BUNDLE_CHARS - base.length)
        assertTrue(MigrationBundle.parse(base + pad).profiles.isEmpty())
        assertEquals("too_large", code { MigrationBundle.parse("$base$pad ") })
    }

    @Test
    fun `huge document is too large`() {
        assertEquals("too_large", code { MigrationBundle.parse("{\"schema\":1,\"x\":\"" + "a".repeat(MigrationLimits.MAX_BUNDLE_CHARS) + "\"}") })
    }

    @Test
    fun `BOM at the start is bad_json (Gson would swallow it silently, Dart would not - the contract says the same for both)`() {
        assertEquals("bad_json", code { MigrationBundle.parse("﻿" + Fixtures.read("valid/minimal.json")) })
    }

    @Test
    fun `expected bridge package - match is fine, mismatch is bad_bridge`() {
        val text = Fixtures.read("valid/bridge-beta-pair.json")
        assertEquals("com.pixellnet.vpn.mig", MigrationBundle.parse(text, "com.pixellnet.vpn.mig").bridge.`package`)
        assertEquals("bad_bridge", code { MigrationBundle.parse(text, "com.pixellnet.vpn") })
    }

    @Test
    fun `canonical writer - escaping`() {
        assertEquals("\"a\\\"b\\\\c/d\"", CanonicalJson.write("a\"b\\c/d"))
        assertEquals("\"\\b\\f\\n\\r\\t\"", CanonicalJson.write("\b\u000C\n\r\t"))
        assertEquals("\"\\u0000\\u0001\\u001f\"", CanonicalJson.write("\u0000\u0001\u001f"))
        assertEquals("\"\u007f é🔑\"", CanonicalJson.write("\u007f é🔑")) // не экранируются
        assertEquals("\"<>&'\"", CanonicalJson.write("<>&'"))
    }

    @Test
    fun `canonical writer - values and order`() {
        val m = linkedMapOf<String, Any?>("b" to listOf(1, -2L, true, false, null, "x"), "a" to linkedMapOf<String, Any?>())
        assertEquals("{\"b\":[1,-2,true,false,null,\"x\"],\"a\":{}}", CanonicalJson.write(m))
        assertThrows(IllegalArgumentException::class.java) { CanonicalJson.write(1.5) }
    }

    // ---------------------------------------------------------------- белый список

    @Test
    fun `whitelist equals the golden file shared with Dart`() {
        val spec = JsonParser.parseString(Fixtures.read("prefs_whitelist.json")).asJsonObject
        val wire = mapOf(
            MigrationPrefType.STRING to "string",
            MigrationPrefType.INTEGER to "int",
            MigrationPrefType.BOOLEAN to "bool",
            MigrationPrefType.HTTPS_URL to "https_url",
        )
        val expected = spec.getAsJsonArray("keys").map { it.asJsonObject.get("key").asString to it.asJsonObject.get("type").asString }
        assertEquals(expected, MigrationPrefs.whitelist.map { it.key to wire[it.type] })
        assertEquals(spec.getAsJsonArray("never").map { it.asString }, MigrationPrefs.never)
        assertEquals(spec.getAsJsonArray("never_prefixes").map { it.asString }, MigrationPrefs.neverPrefixes)
    }

    @Test
    fun `what is not carried is not on the whitelist`() {
        val keys = MigrationPrefs.whitelist.map { it.key }.toSet()
        for (k in MigrationPrefs.never) {
            assertFalse(k in keys, k)
            assertFalse(MigrationPrefs.accepts(k, "x"), k)
            assertFalse(MigrationPrefs.accepts(k, 1L), k)
            assertFalse(MigrationPrefs.accepts(k, true), k)
        }
        assertFalse(MigrationPrefs.accepts("bg_guard_miui_shown", true))
        assertFalse(MigrationPrefs.accepts("bg_guard_asked_count", 1L))
    }

    @Test
    fun `install_id and debug_mode from prefs are not applied, nor paths and ports`() {
        val b = MigrationBundle.parse(Fixtures.read("valid/full.json"))
        assertTrue(b.prefs.containsKey("debug_mode")) // разбор принимает
        val allowed = b.allowedPrefs()
        assertFalse(allowed.containsKey("debug_mode"))
        assertFalse(allowed.containsKey("mixed-port"))
        assertFalse(allowed.containsKey("pixellnet.install_id"))
        assertEquals(MigrationPrefs.whitelist.size, allowed.size)
        assertEquals(MigrationPrefs.whitelist.map { it.key }.toSet(), allowed.keys)
    }

    @Test
    fun `wrong type or non-https link - the value is not applied`() {
        assertFalse(MigrationPrefs.accepts("update_mode", "1"))
        assertTrue(MigrationPrefs.accepts("update_mode", 1L))
        assertFalse(MigrationPrefs.accepts("region", 1L))
        assertFalse(MigrationPrefs.accepts("pixellnet.welcome.shown", 1L))
        assertTrue(MigrationPrefs.accepts("pixellnet.welcome.shown", true))
        assertFalse(MigrationPrefs.accepts("pixellnet.trial.subscription_url", "http://pixellnet.com/sub/x"))
        assertTrue(MigrationPrefs.accepts("pixellnet.trial.subscription_url", "https://pixellnet.com/sub/x"))
        assertFalse(MigrationPrefs.accepts("pixellnet.trial.subscription_url", 1L))
    }

    // ---------------------------------------------------------------- hw_id

    @Test
    fun `hw_id - the same formula as TrialService, the vector is shared with Dart`() {
        assertEquals("4d853cd5e7d688e75b3dca9abc2fa52ac8bafb750b6d4dc01b78e2e7bb335f8f", MigrationHwId.fromAndroidId("9774d56d682e549c"))
        assertTrue(MigrationRules.isHwId(MigrationHwId.fromAndroidId("9774d56d682e549c")!!))
    }

    @Test
    fun `hw_id - empty, blank, missing give null, non-empty is not trimmed`() {
        assertNull(MigrationHwId.fromAndroidId(null))
        assertNull(MigrationHwId.fromAndroidId(""))
        assertNull(MigrationHwId.fromAndroidId("  \t"))
        assertEquals("3eaf1941003943dfaa935adecffcaaa217e290def6fb0181141ced6c9daabaad", MigrationHwId.fromAndroidId(" abc "))
        assertEquals("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", MigrationHwId.fromAndroidId("abc"))
    }

    // ---------------------------------------------------------------- секреты

    @Test
    fun `toString of bundle, profile and identity holds no links and no identifiers`() {
        val b = MigrationBundle.parse(Fixtures.read("valid/full.json"))
        val all = "$b ${b.profiles.first()} ${b.identity}"
        for (secret in listOf("https", "pixellnet.com", "3f2b8a52", "4d853cd5", "Тюмень", "AbCdEf")) {
            assertFalse(all.contains(secret), secret)
        }
    }

    @Test
    fun `two different bundles are not equal`() {
        val a = MigrationBundle.parse(Fixtures.read("valid/full.json"))
        val b = MigrationBundle.parse(Fixtures.read("valid/minimal.json"))
        assertNotEquals(a, b)
    }
}
