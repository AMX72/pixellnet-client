package com.hiddify.hiddify.bg.policy

import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-038 (ревью, п. 4): сеть системы сторож берёт только со второго взгляда подряд; запись «adopted» — только после того, как
 * ядро её узнало (ворота по тексту — в [NetworkMonitorWiringTest]).
 */
class AdoptionConfirmTest {
    @Test
    fun `the first look only remembers, the second look at the same network says take it`() {
        val a = AdoptionConfirm<String>()
        assertFalse(a.seen("wlan0"), "первый взгляд: колбэк мог просто запаздывать")
        assertTrue(a.seen("wlan0"), "второй взгляд на ту же сеть: колбэк потерян")
    }

    @Test
    fun `after the network is taken the candidate is forgotten, the next look is a first one again`() {
        val a = AdoptionConfirm<String>()
        a.seen("wlan0")
        a.seen("wlan0")
        assertFalse(a.seen("wlan0"))
    }

    @Test
    fun `a different network at the second look is a new first look`() {
        val a = AdoptionConfirm<String>()
        a.seen("wlan0")
        assertFalse(a.seen("rmnet0"), "система переключилась: подтверждения нет")
        assertTrue(a.seen("rmnet0"))
    }

    @Test
    fun `the system has no network at the second look - the candidate is forgotten`() {
        val a = AdoptionConfirm<String>()
        a.seen("wlan0")
        assertFalse(a.seen(null))
        assertFalse(a.seen("wlan0"), "после пропажи сети отсчёт снова с первого взгляда")
    }

    @Test
    fun `a real callback between the looks forgets the candidate`() {
        val a = AdoptionConfirm<String>()
        a.seen("wlan0")
        a.clear() // пришёл настоящий onAvailable (или монитор остановлен)
        assertFalse(a.seen("wlan0"))
    }

    @Test
    fun `no network at all never says take it`() {
        val a = AdoptionConfirm<String>()
        repeat(5) { assertFalse(a.seen(null)) }
    }
}
