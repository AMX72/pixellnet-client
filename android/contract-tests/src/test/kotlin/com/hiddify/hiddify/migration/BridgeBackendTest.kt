package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File

/**
 * T-027, шаг 3: провайдер моста целиком (без проверки вызывающего и без Android): диспетчер + настоящий файл + состояние.
 * Что делает мост на `ack`, в каком порядке, и что остаётся после «надгробия».
 */
class BridgeBackendTest {
    @TempDir
    lateinit var tmp: File

    private val own = "com.pixellnet.vpn"
    private val peer = "com.pxllnet.app"

    private class Events {
        val log = mutableListOf<String>()
    }

    private class MemoryStorage(val ev: Events, var state: BridgeStoredState = BridgeStoredState()) : BridgeStateStorage {
        var failWrites = false
        override fun read() = state
        override fun write(state: BridgeStoredState) {
            if (failWrites) throw java.io.IOException("disk full")
            ev.log.add("state-written")
            this.state = state
        }
    }

    private class FakeCore(val ev: Events, val result: Boolean = true, val throws: Boolean = false) : CoreStopper {
        override fun stopCore(): Boolean {
            ev.log.add("core-stop")
            if (throws) throw IllegalStateException("libbox: https://secret.example/sub/zzz")
            return result
        }
    }

    private class FakeExit(val ev: Events) : ProcessExit {
        val delays = mutableListOf<Long>()
        override fun scheduleExit(delayMs: Long) {
            ev.log.add("exit-scheduled")
            delays.add(delayMs)
        }
    }

    private class FakeFallback(val prefs: Map<String, Any?>, val id: String? = "9774d56d682e549c") : FallbackSource {
        override fun flutterPrefs() = prefs
        override fun androidId() = id
    }

    private class Rig(
        val ev: Events,
        val storage: MemoryStorage,
        val exit: FakeExit,
        val file: BundleFile,
        val dispatcher: MigrationDispatcher,
        val state: BridgeState,
    )

    private fun rig(
        fallback: FallbackSource? = null,
        core: CoreStopper? = null,
        stateInit: BridgeStoredState = BridgeStoredState(),
    ): Rig {
        val ev = Events()
        val storage = MemoryStorage(ev, stateInit)
        val state = BridgeState(storage) { 42L }
        val exit = FakeExit(ev)
        val file = BundleFile(File(tmp, "migration"), own)
        val backend = BridgeMigrationBackend("0.1.106", own, peer, file, fallback, state, core ?: FakeCore(ev), exit)
        return Rig(ev, storage, exit, file, MigrationDispatcher(backend, own), state)
    }

    private fun ack(r: Rig) = r.dispatcher.handle(MigrationContract.METHOD_ACK, mapOf("imported_profiles" to 1, "new_version" to "0.1.107"))

    // ------------------------------------------------------------ чтение пакета

    @Test
    fun `file present - hello says has_bundle and get_bundle returns the canonical record`() {
        val r = rig()
        r.file.write(Fixtures.read("valid/full.json"))
        val hello = r.dispatcher.handle("hello", mapOf("proto" to 1))
        assertEquals(true, hello["ok"])
        assertEquals(true, hello["has_bundle"])
        assertEquals(false, hello["migrated"])
        val got = r.dispatcher.handle("get_bundle", emptyMap())
        assertEquals(Fixtures.read("canonical/full.json").trimEnd('\n', '\r'), got["json"])
    }

    @Test
    fun `no file and no fallback - no_bundle`() {
        val r = rig()
        assertEquals(MigrationErrors.NO_BUNDLE, r.dispatcher.handle("get_bundle", emptyMap())["error"])
        assertEquals(false, r.dispatcher.handle("hello", mapOf("proto" to 1))["has_bundle"])
    }

    @Test
    fun `no file but trial link in prefs - the fallback answers and the answer parses`() {
        val prefs = mapOf(
            "flutter.pixellnet.trial.subscription_url" to "https://pixellnet.com/sub/AbCdEf0123456789",
            "flutter.region" to "ru",
        )
        val r = rig(fallback = FakeFallback(prefs))
        assertEquals(true, r.dispatcher.handle("hello", mapOf("proto" to 1))["has_bundle"])
        val json = r.dispatcher.handle("get_bundle", emptyMap())["json"] as String
        val b = MigrationBundle.parse(json, own)
        assertEquals("https://pixellnet.com/sub/AbCdEf0123456789", b.profiles.single().url)
        assertFalse(r.file.file.exists(), "запасной слой файла не создаёт")
    }

    @Test
    fun `no file and an empty fallback - nothing to move`() {
        val r = rig(fallback = FakeFallback(emptyMap(), id = null))
        assertEquals(MigrationErrors.NO_BUNDLE, r.dispatcher.handle("get_bundle", emptyMap())["error"])
    }

    @Test
    fun `a broken file is not replaced by the fallback - bundle_unavailable`() {
        val r = rig(fallback = FakeFallback(mapOf("flutter.pixellnet.trial.subscription_url" to "https://pixellnet.com/sub/x")))
        r.file.file.parentFile.mkdirs()
        r.file.file.writeText("{broken")
        assertEquals(MigrationErrors.BUNDLE_UNAVAILABLE, r.dispatcher.handle("get_bundle", emptyMap())["error"])
    }

    @Test
    fun `a fallback that throws is no fallback`() {
        val bad = object : FallbackSource {
            override fun flutterPrefs(): Map<String, Any?> = throw IllegalStateException("prefs")
            override fun androidId(): String? = null
        }
        val r = rig(fallback = bad)
        assertEquals(MigrationErrors.NO_BUNDLE, r.dispatcher.handle("get_bundle", emptyMap())["error"])
    }

    // ------------------------------------------------------------ ack

    @Test
    fun `ack - writes the state first, then stops the core, then schedules the exit, and answers ok`() {
        val r = rig()
        r.file.write(Fixtures.read("valid/full.json"))
        val answer = ack(r)
        assertEquals(true, answer["ok"])
        assertEquals(true, answer["migrated"])
        assertEquals(true, answer["core_stopped"])
        assertEquals(listOf("state-written", "core-stop", "exit-scheduled"), r.ev.log)
        assertEquals(listOf(500L), r.exit.delays)
        assertEquals(peer, r.storage.state.migratedTo, "пакет — из сборки, не из вызова")
        assertEquals(42L, r.storage.state.migratedAtMs)
    }

    @Test
    fun `ack - the core would not stop - still ok, core_stopped false, exit still scheduled`() {
        val ev = Events()
        val r = rig(core = FakeCore(ev, throws = true))
        val answer = ack(r)
        assertEquals(true, answer["ok"])
        assertEquals(false, answer["core_stopped"])
        assertTrue(r.exit.delays.isNotEmpty(), "процесс завершится и остановит ядро сам")
        assertTrue(r.state.isMigrated())
    }

    @Test
    fun `ack - the answer never carries the text of an exception`() {
        val ev = Events()
        val r = rig(core = FakeCore(ev, throws = true))
        assertFalse(ack(r).toString().contains("secret.example"))
    }

    @Test
    fun `ack - the state could not be written - internal, the core is NOT stopped, no exit`() {
        val r = rig()
        r.storage.failWrites = true
        val answer = ack(r)
        assertEquals(false, answer["ok"])
        assertEquals(MigrationErrors.INTERNAL, answer["error"])
        assertFalse(r.ev.log.contains("core-stop"), "новое приложение повторит ack; связь до этого не рвём")
        assertTrue(r.exit.delays.isEmpty())
        assertFalse(r.state.isMigrated())
    }

    @Test
    fun `ack is idempotent - the second one answers ok and does not touch the time`() {
        val r = rig()
        ack(r)
        val second = ack(r)
        assertEquals(true, second["ok"])
        assertEquals(1, r.ev.log.count { it == "state-written" })
        assertEquals(42L, r.storage.state.migratedAtMs)
    }

    @Test
    fun `ack with bad arguments changes nothing`() {
        val r = rig()
        assertEquals(MigrationErrors.BAD_ARGUMENTS, r.dispatcher.handle("ack", mapOf("imported_profiles" to 99, "new_version" to "0.1.107"))["error"])
        assertEquals(MigrationErrors.BAD_ARGUMENTS, r.dispatcher.handle("ack", mapOf("imported_profiles" to 1, "new_version" to "bad version"))["error"])
        assertTrue(r.ev.log.isEmpty())
        assertTrue(r.exit.delays.isEmpty())
    }

    // ------------------------------------------------------------ после «надгробия»

    @Test
    fun `after the tombstone hello says migrated, and the key can still be taken again`() {
        val r = rig()
        r.file.write(Fixtures.read("valid/full.json"))
        ack(r)
        val hello = r.dispatcher.handle("hello", mapOf("proto" to 1))
        assertEquals(true, hello["migrated"])
        assertEquals(true, hello["has_bundle"], "ключ остаётся: повторный перенос после переустановки нового")
        assertEquals(true, r.dispatcher.handle("get_bundle", emptyMap())["ok"])
        assertTrue(r.state.isTombstone(peerInstalled = true))
    }

    @Test
    fun `release keeps the data and the answers`() {
        val r = rig()
        r.file.write(Fixtures.read("valid/full.json"))
        ack(r)
        r.state.release()
        assertFalse(r.state.isTombstone(true))
        assertEquals(true, r.dispatcher.handle("get_bundle", emptyMap())["ok"])
        assertEquals(true, r.dispatcher.handle("hello", mapOf("proto" to 1))["migrated"])
    }
}
