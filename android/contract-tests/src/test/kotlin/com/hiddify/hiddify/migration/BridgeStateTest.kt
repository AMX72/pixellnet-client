package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-027, шаг 3: когда мост — «надгробие» (проект переезда 3.3 п. 6, договор 6.2).
 * Хранилище подставное: настоящий SharedPreferences — на шаге 7.
 */
class BridgeStateTest {
    private class MemoryStorage(var state: BridgeStoredState = BridgeStoredState()) : BridgeStateStorage {
        var writes = 0
        var failWrites = false
        override fun read() = state
        override fun write(state: BridgeStoredState) {
            if (failWrites) throw java.io.IOException("disk full")
            writes++
            this.state = state
        }
    }

    private val peer = "com.pxllnet.app"
    private var now = 1_000L
    private fun make(storage: MemoryStorage = MemoryStorage()) = BridgeState(storage) { now }

    @Test
    fun `fresh bridge - not migrated and not a tombstone, even when the new app is installed`() {
        val s = make()
        assertFalse(s.isMigrated())
        assertFalse(s.isTombstone(peerInstalled = true))
        assertFalse(s.view(true).tombstone)
        assertNull(s.view(true).migratedTo)
    }

    @Test
    fun `ack - writes the package and the time and the bridge becomes a tombstone`() {
        val storage = MemoryStorage()
        val s = make(storage)
        now = 5_000
        s.markMigrated(peer)
        assertEquals(BridgeStoredState(migratedTo = peer, migratedAtMs = 5_000, tombstoneReleased = false), storage.state)
        assertTrue(s.isMigrated())
        assertTrue(s.isTombstone(peerInstalled = true))
        val v = s.view(true)
        assertTrue(v.migrated && v.tombstone && v.peerInstalled)
        assertEquals(peer, v.migratedTo)
        assertEquals(5_000L, v.migratedAtMs)
    }

    @Test
    fun `tombstone ends by itself when the new app is removed - the bridge must work again`() {
        val s = make()
        s.markMigrated(peer)
        assertTrue(s.isTombstone(true))
        assertFalse(s.isTombstone(false), "новое приложение удалено, а мост остался без связи — ловушка")
        val v = s.view(false)
        assertTrue(v.migrated, "что переход был, помним")
        assertFalse(v.tombstone)
        assertTrue(s.isTombstone(true), "новое поставили заново — надгробие вернулось (человек не нажимал «вернуться»)")
    }

    @Test
    fun `repeated ack changes nothing - not the time, not the package`() {
        val storage = MemoryStorage()
        val s = make(storage)
        now = 10
        s.markMigrated(peer)
        now = 99_999
        s.markMigrated(peer)
        s.markMigrated("com.pxllnet.app.other")
        assertEquals(1, storage.writes)
        assertEquals(10L, storage.state.migratedAtMs)
        assertEquals(peer, storage.state.migratedTo)
    }

    @Test
    fun `release - lifts the tombstone but keeps the fact of the migration`() {
        val s = make()
        s.markMigrated(peer)
        assertTrue(s.release())
        assertFalse(s.isTombstone(true))
        assertTrue(s.isMigrated(), "hello.migrated остаётся true: новое приложение не будет переносить второй раз")
        assertFalse(s.view(true).tombstone)
    }

    @Test
    fun `a late repeated ack does not undo the release the person pressed`() {
        val s = make()
        s.markMigrated(peer)
        s.release()
        s.markMigrated(peer)
        assertFalse(s.isTombstone(true))
    }

    @Test
    fun `release before the migration does nothing`() {
        val storage = MemoryStorage()
        val s = make(storage)
        assertFalse(s.release())
        assertEquals(0, storage.writes)
    }

    @Test
    fun `release twice writes once`() {
        val storage = MemoryStorage()
        val s = make(storage)
        s.markMigrated(peer)
        s.release()
        val w = storage.writes
        assertTrue(s.release())
        assertEquals(w, storage.writes)
    }

    @Test
    fun `a failed write is not swallowed - the new app must repeat ack`() {
        val storage = MemoryStorage().also { it.failWrites = true }
        val s = make(storage)
        assertThrows(java.io.IOException::class.java) { s.markMigrated(peer) }
        assertFalse(s.isMigrated())
        assertFalse(s.isTombstone(true))
    }
}
