package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-038 (ревью): переходы актора `DefaultNetworkListener` (`NetworkTracker`) — прежние (колбэки сети Android) и новый `adopt`.
 * Главное: сеть, которую сторож взял у системы, актор ЗНАЕТ, поэтому `onLost` по ней доходит до слушателя («сети нет» → ядру).
 */
class NetworkTrackerTest {
    private class Rig {
        var registers = 0
        var unregisters = 0
        val tracker = NetworkTracker<String>(register = { registers++ }, unregister = { unregisters++ })

        /** То, что слушатели получили, по порядку. */
        val heard = mutableListOf<String?>()
        val key = Any()

        fun listen() = tracker.start(key) { heard.add(it) }
    }

    // ------------------------------------------------------------ прежние переходы (поведение актора не изменилось)

    @Test
    fun `the first listener registers the callback of the system, the second one does not`() {
        val r = Rig()
        r.listen()
        r.tracker.start(Any()) { }
        assertEquals(1, r.registers)
    }

    @Test
    fun `a listener that starts late hears the network the actor already knows`() {
        val r = Rig()
        r.listen()
        r.tracker.put("wlan0")
        val late = mutableListOf<String?>()
        r.tracker.start(Any()) { late.add(it) }
        assertEquals(listOf<String?>("wlan0"), late)
    }

    @Test
    fun `put tells every listener and wakes those who wait for the network`() {
        val r = Rig()
        r.listen()
        val got = mutableListOf<String>()
        r.tracker.get { got.add(it) }
        assertTrue(got.isEmpty())
        r.tracker.put("wlan0")
        assertEquals(listOf("wlan0"), got)
        assertEquals(listOf<String?>("wlan0"), r.heard)
        // следующий get отвечает сразу
        r.tracker.get { got.add(it + "!") }
        assertEquals(listOf("wlan0", "wlan0!"), got)
    }

    @Test
    fun `get without a listener is a bug of the caller and it throws as before`() {
        assertThrows(IllegalStateException::class.java) { Rig().tracker.get { } }
    }

    @Test
    fun `update and lost act only on the network the actor knows`() {
        val r = Rig()
        r.listen()
        r.tracker.put("wlan0")
        r.heard.clear()
        r.tracker.update("rmnet0") // чужая
        r.tracker.lost("rmnet0")
        assertTrue(r.heard.isEmpty(), "по чужой сети слушатели молчат")
        r.tracker.update("wlan0")
        assertEquals(listOf<String?>("wlan0"), r.heard)
        r.tracker.lost("wlan0")
        assertEquals(listOf<String?>("wlan0", null), r.heard, "потеря известной сети — слушателям null")
        assertNull(r.tracker.current)
    }

    @Test
    fun `the last listener leaving unregisters the callback and forgets the network, a leaving non-last one does not`() {
        val r = Rig()
        val other = Any()
        r.listen()
        r.tracker.start(other) { }
        r.tracker.put("wlan0")
        r.tracker.stop(other)
        assertEquals(0, r.unregisters)
        assertEquals("wlan0", r.tracker.current)
        r.tracker.stop(r.key)
        assertEquals(1, r.unregisters)
        assertNull(r.tracker.current)
        r.tracker.stop(r.key) // повторная остановка ничего не ломает
        assertEquals(1, r.unregisters)
    }

    // ------------------------------------------------------------ adopt: ради него это и затевалось

    @Test
    fun `THE REVIEW CASE - a network taken from the system by the watchdog is known to the actor, so its onLost reaches the listener`() {
        val r = Rig()
        r.listen() // монитор запущен, колбэк onAvailable потерялся: актор сети не знает
        assertTrue(r.tracker.adopt("wlan0"), "сеть принята")
        assertEquals("wlan0", r.tracker.current)
        r.heard.clear()
        r.tracker.lost("wlan0") // система сообщила: сеть пропала
        assertEquals(listOf<String?>(null), r.heard, "до правки здесь было пусто: актор не знал сеть и onLost отбрасывал, ядру «сети нет» не уходило")
        assertNull(r.tracker.current)
    }

    @Test
    fun `without adopt the same onLost is thrown away - this is the bug the review found`() {
        val r = Rig()
        r.listen()
        r.tracker.lost("wlan0") // сторож «взял» сеть только у себя, актору не сказал
        assertTrue(r.heard.isEmpty())
    }

    @Test
    fun `adopt does not call the listeners, the watchdog tells the core itself, and it wakes those who wait for the network`() {
        val r = Rig()
        r.listen()
        val got = mutableListOf<String>()
        r.tracker.get { got.add(it) }
        assertTrue(r.tracker.adopt("wlan0"))
        assertTrue(r.heard.isEmpty(), "слушатель (монитор) не зовётся: иначе он сообщил бы ядру второй раз")
        assertEquals(listOf("wlan0"), got)
    }

    @Test
    fun `after adopt the system updates and the real callbacks work as for any known network`() {
        val r = Rig()
        r.listen()
        r.tracker.adopt("wlan0")
        r.heard.clear()
        r.tracker.update("wlan0")
        assertEquals(listOf<String?>("wlan0"), r.heard)
        r.tracker.put("rmnet0") // настоящий колбэк о другой сети: ему верим
        assertEquals("rmnet0", r.tracker.current)
        assertEquals(listOf<String?>("wlan0", "rmnet0"), r.heard)
    }

    @Test
    fun `adopt does not overwrite a network that a real callback has delivered, and tells the caller so`() {
        val r = Rig()
        r.listen()
        r.tracker.put("wlan0") // настоящий onAvailable успел раньше
        assertFalse(r.tracker.adopt("rmnet0"))
        assertEquals("wlan0", r.tracker.current)
    }

    @Test
    fun `adopt is refused when the monitor is stopped, a stale network is never replayed to the next start`() {
        val r = Rig()
        assertFalse(r.tracker.adopt("wlan0"), "слушателей нет")
        assertNull(r.tracker.current)
        r.listen()
        r.tracker.stop(r.key)
        assertFalse(r.tracker.adopt("wlan0"), "монитор остановлен")
        val next = mutableListOf<String?>()
        r.tracker.start(Any()) { next.add(it) }
        assertTrue(next.isEmpty(), "новый запуск не получает сеть из прошлого")
    }

    @Test
    fun `an adopted network is forgotten when the last listener leaves`() {
        val r = Rig()
        r.listen()
        r.tracker.adopt("wlan0")
        r.tracker.stop(r.key)
        assertNull(r.tracker.current)
    }

    // ------------------------------------------------------------ ворота: актор и монитор действительно ходят этой дорогой

    private val listenerSrc = Src.code("bg/DefaultNetworkListener.kt")
    private val monitorSrc = Src.code("bg/DefaultNetworkMonitor.kt")

    @Test
    fun `the actor is a thin queue over the tracker - it has no state of its own to drift from the tested one`() {
        val actor = listenerSrc.substringAfter("private val networkActor =").substringBefore("suspend fun start(")
        assertTrue(actor.contains("NetworkTracker<Network>("), actor)
        for (call in listOf(
            "tracker.start(message.key, message.listener)", "tracker.get { message.response.complete(it) }", "tracker.stop(message.key)",
            "tracker.put(message.network)", "tracker.update(message.network)", "tracker.lost(message.network)",
            "message.response.complete(tracker.adopt(message.network))",
        )) assertTrue(actor.contains(call), "нет $call в\n$actor")
        assertFalse(actor.contains("var network"), "собственного состояния сети у актора нет")
        assertFalse(actor.contains("val listeners"), actor)
    }

    @Test
    fun `adopt of the listener goes through the actor and waits for its answer`() {
        val adopt = listenerSrc.substringAfter("fun adopt(network: Network): Boolean = runBlocking {").substringBefore("}\n")
        assertTrue(adopt.contains("NetworkMessage.Adopt(network)"), adopt)
        assertTrue(adopt.contains("networkActor.send(message)"), adopt)
        assertTrue(adopt.contains("message.response.await()"), adopt)
    }

    @Test
    fun `the watchdog gives the network to the actor BEFORE it writes it down and tells the core`() {
        val current = monitorSrc.substringAfter("private fun reportCurrent(): NetReport {").substringBefore("private fun systemDefaultNetwork()")
        val adopt = current.indexOf("DefaultNetworkListener.adopt(network)")
        val write = current.indexOf("defaultNetwork = network")
        val tell = current.indexOf("checkDefaultInterfaceUpdate(network)")
        assertTrue(adopt in 0 until write && write < tell, current)
        assertTrue(current.contains("if (!DefaultNetworkListener.adopt(network)) return NetReport.Waiting"), "актор не принял — ничего не берём\n$current")
    }
}
