package com.hiddify.hiddify.migration

import com.google.gson.JsonParser
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.DynamicTest
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.TestFactory

/**
 * T-027, шаг 2: ответы провайдера моста. Сценарии — test/fixtures/migration/messages_v1.json:
 * Kotlin обязан выдать ровно эти ответы, Dart (migration_messages_test.dart) — ровно их разобрать.
 */
class MigrationDispatcherTest {

    private class FakeBackend(
        val text: String?,
        val migrated: Boolean = false,
        val coreStopped: Boolean = true,
        val throws: Boolean = false,
    ) : MigrationBackend {
        val acks = mutableListOf<Pair<Int, String>>()
        var reads = 0
        override val bridgeVersion = "0.1.106"
        override fun readBundleText(): String? {
            reads++
            if (throws) throw IllegalStateException("boom: https://secret.example/sub/zzz")
            return text
        }
        override fun isMigrated() = migrated
        override fun onAck(importedProfiles: Int, newVersion: String): Boolean {
            acks.add(importedProfiles to newVersion)
            return coreStopped
        }
    }

    private fun bundleText(spec: String?): String? = when {
        spec == null -> null
        spec.startsWith("text:") -> spec.substring(5)
        else -> Fixtures.read("$spec.json")
    }

    private val root = JsonParser.parseString(Fixtures.read("messages_v1.json")).asJsonObject

    @TestFactory
    fun `scenarios of messages_v1 - the bridge answers exactly as the file says`(): List<DynamicTest> {
        val scenarios = root.getAsJsonArray("scenarios").map { it.asJsonObject }
        assertTrue(scenarios.size >= 30, "сценариев мало: ${scenarios.size}")
        assertEquals("0.1.106", root.get("bridge_version").asString)
        return scenarios.map { s ->
            DynamicTest.dynamicTest("${s.get("method").asString}: ${s.get("name").asString}") {
                val backend = FakeBackend(
                    text = bundleText(s.get("bundle")?.takeIf { !it.isJsonNull }?.asString),
                    migrated = s.get("migrated")?.asBoolean ?: false,
                    coreStopped = s.get("ack_core_stopped")?.asBoolean ?: true,
                    throws = s.get("backend_throws")?.asBoolean ?: false,
                )
                @Suppress("UNCHECKED_CAST")
                val extras = Fixtures.toKotlin(s.get("extras")) as Map<String, Any?>
                @Suppress("UNCHECKED_CAST")
                val expected = (Fixtures.toKotlin(s.get("reply")) as Map<String, Any?>).mapValues { (_, v) ->
                    if (v is String && v.startsWith("@canonical/")) Fixtures.read("canonical/${v.substring(11)}.json") else v
                }
                val got = MigrationDispatcher(backend).handle(s.get("method").asString, extras)
                assertEquals(Fixtures.norm(expected), Fixtures.norm(got))

                val seen = s.get("ack_seen")
                if (seen != null) {
                    assertEquals(listOf(seen.asJsonObject.get("imported_profiles").asInt to seen.asJsonObject.get("new_version").asString), backend.acks)
                } else {
                    assertTrue(backend.acks.isEmpty(), "ack не должен срабатывать")
                }
                // Ошибки не выдают подробностей: в ответе только ok и error
                if (expected["ok"] == false) assertEquals(setOf("ok", "error"), got.keys)
            }
        }
    }

    @Test
    fun `hello and get_bundle never touch the tombstone`() {
        val b = FakeBackend(Fixtures.read("valid/full.json"))
        val d = MigrationDispatcher(b)
        d.handle("hello", mapOf("proto" to 1))
        d.handle("get_bundle", emptyMap())
        d.handle("evil", emptyMap())
        assertTrue(b.acks.isEmpty())
    }

    @Test
    fun `get_bundle serves the canonical form, not the raw file`() {
        val raw = Fixtures.read("valid/full.json")
        val got = MigrationDispatcher(FakeBackend(raw)).handle("get_bundle", emptyMap())["json"] as String
        assertTrue(raw.contains("future_field"))
        assertFalse(got.contains("future_field"))
        assertFalse(got.contains("\"type\""))
        assertEquals(Fixtures.read("canonical/full.json"), got)
    }

    @Test
    fun `a bundle of another package is not served (own package check)`() {
        val d = MigrationDispatcher(FakeBackend(Fixtures.read("valid/bridge-beta-pair.json")), ownPackage = "com.pixellnet.vpn")
        assertEquals(mapOf("ok" to false, "error" to "bundle_unavailable"), d.handle("get_bundle", emptyMap()))
        val hello = d.handle("hello", mapOf("proto" to 1))
        assertEquals(false, hello["has_bundle"])
        val ok = MigrationDispatcher(FakeBackend(Fixtures.read("valid/bridge-beta-pair.json")), ownPackage = "com.pixellnet.vpn.mig")
        assertEquals(true, ok.handle("get_bundle", emptyMap())["ok"])
    }

    @Test
    fun `numbers from a Bundle (Integer, Long, Short, Byte) are accepted, fractions, booleans and strings are not`() {
        val d = MigrationDispatcher(FakeBackend(Fixtures.read("valid/full.json")))
        for (n in listOf<Any>(1, 1L, 1.toShort(), 1.toByte())) assertEquals(true, d.handle("hello", mapOf("proto" to n))["ok"], n.javaClass.name)
        for (n in listOf<Any>(1.0, 1.0f, true, "1", 0, -3, 3_000_000_000L)) {
            val r = d.handle("hello", mapOf("proto" to n))
            if (n == 3_000_000_000L) {
                // Long за пределами Int — не целое для протокола
                assertEquals("bad_arguments", r["error"])
            } else {
                assertEquals("bad_arguments", r["error"], "$n")
            }
        }
    }

    @Test
    fun `exception text of the backend never reaches the reply`() {
        val r = MigrationDispatcher(FakeBackend(Fixtures.read("valid/full.json"), throws = true)).handle("get_bundle", emptyMap())
        assertEquals(mapOf("ok" to false, "error" to "internal"), r)
        assertFalse(r.toString().contains("secret"))
    }

    @Test
    fun `a misconfigured bridge version is an internal error, not a reply the new app cannot read`() {
        val b = object : MigrationBackend {
            override val bridgeVersion = "0.1 106"
            override fun readBundleText(): String? = null
            override fun isMigrated() = false
            override fun onAck(importedProfiles: Int, newVersion: String) = true
        }
        assertEquals("internal", MigrationDispatcher(b).handle("hello", mapOf("proto" to 1))["error"])
    }

    @Test
    fun `ack is repeatable - every call reaches the backend (it is idempotent there)`() {
        val b = FakeBackend(Fixtures.read("valid/full.json"), migrated = true)
        val d = MigrationDispatcher(b)
        val extras = mapOf<String, Any?>("imported_profiles" to 2, "new_version" to "0.1.107")
        assertEquals(true, d.handle("ack", extras)["ok"])
        assertEquals(true, d.handle("ack", extras)["ok"])
        assertEquals(2, b.acks.size)
    }
}
