package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File
import java.util.Properties

/**
 * T-027, шаг 4: сторона НОВОГО приложения — звонки мосту. Система и провайдер подставные: проверяется логика
 * (кто доверенный, что и в каком виде уходит наружу, что с ошибками), а не настоящий ContentResolver (он — на шаге 7).
 */
class PeerClientTest {
    private val ids = Properties().apply { File(System.getProperty("identities.file")).reader(Charsets.UTF_8).use { load(it) } }
    private val v2 = ids.getProperty("bridge.cert.sha256").replace(":", "").lowercase()
    private val v3 = ids.getProperty("app.cert.sha256").replace(":", "").lowercase()
    private val bridge = "com.pixellnet.vpn"
    private val authority = "com.pixellnet.vpn.migration"

    private class FakeSource(var signers: List<String>?, var provider: String?) : PeerSource {
        override fun packagesForUid(uid: Int): List<String> = emptyList()
        override fun signerSha256(packageName: String): List<String>? = signers
        override fun providerPackage(authority: String): String? = provider
    }

    private class FakeCaller(
        var reply: Map<String, Any?>? = null,
        var failure: Throwable? = null,
        var sleepMs: Long = 0,
    ) : ProviderCaller {
        val calls = mutableListOf<Pair<String, Map<String, Any?>>>()
        override fun call(method: String, extras: Map<String, Any?>): Map<String, Any?>? {
            calls.add(method to extras)
            if (sleepMs > 0) Thread.sleep(sleepMs)
            failure?.let { throw it }
            return reply
        }
    }

    private fun client(
        source: FakeSource = FakeSource(listOf(v2), bridge),
        caller: FakeCaller = FakeCaller(),
        label: String? = null,
        timeoutMs: Long = 2_000,
    ) = PeerClient(
        verifier = PeerVerifier(bridge, v2),
        source = source,
        caller = caller,
        bridgeVersionOf = { "0.1.106" },
        bridgeLabelOf = { label },
        helloTimeoutMs = timeoutMs,
        getBundleTimeoutMs = timeoutMs,
        ackTimeoutMs = timeoutMs,
    )

    private fun err(code: String) = mapOf("ok" to false, "error" to code)
    private val minimalBundle = Fixtures.read("valid/minimal.json")

    // ---------------------------------------------------------------- peer_status

    @Test
    fun `status - trusted bridge is reported with its package, version and the label the phone shows`() {
        val r = client(label = "PIXELLNET (старое)").status()
        assertEquals(true, r["ok"])
        assertEquals("trusted", r["state"])
        assertEquals(bridge, r["peer_package"])
        assertEquals("0.1.106", r["bridge_version"])
        assertEquals("PIXELLNET (старое)", r["peer_label"])
    }

    @Test
    fun `status - the label is left out when it cannot be shown as text`() {
        for (bad in listOf(null, "", "   ", "x".repeat(65), "a\nb", "a\u0000b")) {
            assertNull(client(label = bad).status()["peer_label"], "label=${bad?.take(10)}")
        }
        assertEquals("PIXELLNET (ескі)", client(label = "  PIXELLNET (ескі)  ").status()["peer_label"])
        assertEquals("x".repeat(64), client(label = "x".repeat(64)).status()["peer_label"])
    }

    @Test
    fun `status - the four states`() {
        assertEquals("not_installed", client(FakeSource(null, null)).status()["state"])
        assertEquals("no_provider", client(FakeSource(listOf(v2), null)).status()["state"])
        assertEquals("untrusted", client(FakeSource(listOf(v3), bridge)).status()["state"], "подпись v3 вместо v2 — не мост")
        assertEquals("untrusted", client(FakeSource(listOf(v2), "com.evil.app")).status()["state"], "провайдер принадлежит чужому пакету")
        assertEquals("untrusted", client(FakeSource(listOf(v2, v3), bridge)).status()["state"], "два подписанта")
    }

    @Test
    fun `status - when the bridge is not installed there is no version and no label`() {
        val r = client(FakeSource(null, null), label = "PIXELLNET").status()
        assertNull(r["bridge_version"])
        assertNull(r["peer_label"])
    }

    // ---------------------------------------------------------------- не доверенный мост — звонка нет

    @Test
    fun `not trusted - no call is made, each method answers with its code`() {
        val cases = mapOf(
            FakeSource(null, null) to "peer_not_installed",
            FakeSource(listOf(v2), null) to "peer_too_old",
            FakeSource(listOf(v3), bridge) to "peer_untrusted",
        )
        for ((src, code) in cases) {
            val caller = FakeCaller(reply = mapOf("ok" to true))
            val c = client(src, caller)
            assertEquals(err(code), c.hello(1), code)
            assertEquals(err(code), c.getBundle(), code)
            assertEquals(err(code), c.ack(1, "0.1.107"), code)
            assertTrue(caller.calls.isEmpty(), "мосту не звонили: $code")
        }
    }

    @Test
    fun `the bridge is checked before EVERY call - a swap between two calls is caught`() {
        val src = FakeSource(listOf(v2), bridge)
        val caller = FakeCaller(reply = mapOf("ok" to true, "proto" to 1))
        val c = client(src, caller)
        assertEquals(true, c.hello(1)["ok"])
        src.signers = listOf(v3) // мост подменили между звонками
        assertEquals(err("peer_untrusted"), c.hello(1))
        assertEquals(1, caller.calls.size)
    }

    // ---------------------------------------------------------------- hello

    @Test
    fun `hello - proto goes to the bridge, the reply is passed through`() {
        val reply = mapOf("ok" to true, "proto" to 1, "schema" to 1, "bridge_version" to "0.1.106", "has_bundle" to true, "migrated" to false)
        val caller = FakeCaller(reply = reply)
        assertEquals(reply, client(caller = caller).hello(1))
        assertEquals(listOf("hello" to mapOf<String, Any?>("proto" to 1)), caller.calls)
    }

    @Test
    fun `hello - a wrong proto argument never reaches the bridge`() {
        for (bad in listOf(null, 0, -1, "1", 1.0)) {
            val caller = FakeCaller(reply = mapOf("ok" to true))
            assertEquals(err("bad_arguments"), client(caller = caller).hello(bad), "proto=$bad")
            assertTrue(caller.calls.isEmpty())
        }
    }

    // ---------------------------------------------------------------- get_bundle

    @Test
    fun `get_bundle - a valid package passes AS IS`() {
        val caller = FakeCaller(reply = mapOf("ok" to true, "json" to minimalBundle))
        val r = client(caller = caller).getBundle()
        assertEquals(true, r["ok"])
        assertEquals(minimalBundle, r["json"])
    }

    @Test
    fun `get_bundle - a package that does not parse is NOT passed on, the answer is the parse code`() {
        val cases = mapOf(
            """{"schema":1,""" to "bad_json",
            """{"schema":2,"bridge":{"package":"$bridge","version":"0.1.106"},"profiles":[],"identity":{"install_id":null,"hw_id":null}}""" to "unsupported_schema",
            minimalBundle.replace(bridge, "com.evil.app") to "bad_bridge",
            minimalBundle.replace("\"profiles\": []", "\"profiles\": [{\"name\":\"x\",\"url\":\"http://pixellnet.com/s\",\"active\":false}]") to "bad_profile_url",
        )
        for ((json, code) in cases) {
            val r = client(caller = FakeCaller(reply = mapOf("ok" to true, "json" to json))).getBundle()
            assertEquals(err(code), r, code)
            assertFalse(r.containsKey("json"))
        }
    }

    @Test
    fun `get_bundle - the reply of the bridge is judged strictly`() {
        assertEquals(err("bad_reply"), client(caller = FakeCaller(reply = mapOf("ok" to true))).getBundle(), "нет json")
        assertEquals(err("bad_reply"), client(caller = FakeCaller(reply = mapOf("ok" to true, "json" to 5))).getBundle(), "json не строка")
        assertEquals(err("no_bundle"), client(caller = FakeCaller(reply = err("no_bundle"))).getBundle())
        assertEquals(err("bundle_unavailable"), client(caller = FakeCaller(reply = err("bundle_unavailable"))).getBundle())
        assertEquals(err("bad_reply"), client(caller = FakeCaller(reply = err("Not A Code!"))).getBundle(), "код неизвестного вида")
        assertEquals(err("bad_reply"), client(caller = FakeCaller(reply = mapOf("error" to "no_bundle"))).getBundle(), "нет ok")
        assertEquals(err("bad_reply"), client(caller = FakeCaller(reply = mapOf("ok" to "true"))).getBundle(), "ok не булево")
    }

    // ---------------------------------------------------------------- ack

    @Test
    fun `ack - arguments are checked here, then forwarded`() {
        val caller = FakeCaller(reply = mapOf("ok" to true, "migrated" to true, "core_stopped" to true))
        val c = client(caller = caller)
        assertEquals(true, c.ack(3, "0.1.107")["ok"])
        assertEquals(listOf("ack" to mapOf<String, Any?>("imported_profiles" to 3, "new_version" to "0.1.107")), caller.calls)
        for ((n, v) in listOf<Pair<Any?, Any?>>(null to "0.1.107", 21 to "0.1.107", -1 to "0.1.107", "3" to "0.1.107", 1 to null, 1 to "bad version", 1 to 5)) {
            val c2 = FakeCaller(reply = mapOf("ok" to true))
            assertEquals(err("bad_arguments"), client(caller = c2).ack(n, v), "n=$n v=$v")
            assertTrue(c2.calls.isEmpty())
        }
    }

    // ---------------------------------------------------------------- сбои

    @Test
    fun `a bridge that refuses our fingerprint gives denied, any other failure unavailable`() {
        assertEquals(err("denied"), client(caller = FakeCaller(failure = SecurityException("denied"))).hello(1))
        assertEquals(err("unavailable"), client(caller = FakeCaller(failure = IllegalStateException("boom"))).hello(1))
        assertEquals(err("unavailable"), client(caller = FakeCaller(failure = IllegalArgumentException("Unknown URI"))).hello(1))
        assertEquals(err("unavailable"), client(caller = FakeCaller(reply = null)).hello(1))
        assertEquals(err("bad_reply"), client(caller = FakeCaller(reply = mapOf("proto" to 1))).hello(1))
    }

    @Test
    fun `a bridge that does not answer in time gives timeout`() {
        val c = client(caller = FakeCaller(reply = mapOf("ok" to true), sleepMs = 400), timeoutMs = 60)
        assertEquals(err("timeout"), c.hello(1))
        assertEquals(err("timeout"), c.getBundle())
        assertEquals(err("timeout"), c.ack(1, "0.1.107"))
    }

    @Test
    fun `the text of an exception never reaches the reply`() {
        val secret = "https://pixellnet.com/sub/SECRET-TOKEN 3f2b8a52-6c1d-4e0f-9a77-5b1d2c3e4f60"
        for (e in listOf<Throwable>(SecurityException(secret), IllegalStateException(secret), RuntimeException(secret))) {
            val r = client(caller = FakeCaller(failure = e)).getBundle()
            assertFalse(r.toString().contains("SECRET"), r.toString())
            assertFalse(r.toString().contains("3f2b8a52"), r.toString())
        }
    }

    @Test
    fun `authority of the provider is built from the bridge package`() {
        assertEquals(authority, MigrationContract.authorityFor(bridge))
    }
}
