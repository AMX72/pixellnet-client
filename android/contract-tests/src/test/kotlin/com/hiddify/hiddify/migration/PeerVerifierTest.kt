package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File
import java.util.Properties

/**
 * T-027, шаг 2: проверка вызывающего (сторона моста) и проверка моста (сторона нового приложения).
 * Система подставная: что она ответила — единственный источник правды. Настоящий PackageManager — на шаге 7.
 */
class PeerVerifierTest {
    // Настоящие отпечатки из android/pixellnet-identities.properties: v2 у моста, v3 у нового приложения.
    private val ids = Properties().apply { File(System.getProperty("identities.file")).reader(Charsets.UTF_8).use { load(it) } }
    private val v2 = ids.getProperty("bridge.cert.sha256")
    private val v3 = ids.getProperty("app.cert.sha256")

    private val newApp = "com.pxllnet.app"
    private val bridge = "com.pixellnet.vpn"
    private val own = 10_050
    private val peerUid = 10_077

    private class FakeSource(
        val uids: Map<Int, List<String>> = emptyMap(),
        val signers: Map<String, List<String>?> = emptyMap(),
        val providers: Map<String, String?> = emptyMap(),
    ) : PeerSource {
        val askedAuthorities = mutableListOf<String>()
        override fun packagesForUid(uid: Int): List<String> = uids[uid] ?: emptyList()
        override fun signerSha256(packageName: String): List<String>? = signers[packageName]
        override fun providerPackage(authority: String): String? {
            askedAuthorities.add(authority)
            return providers[authority]
        }
    }

    /** Мост проверяет звонящего: ждёт новое приложение с подписью v3 (как BuildConfig моста). */
    private fun bridgeSide() = PeerVerifier(newApp, v3.replace(":", "").lowercase())

    /** Новое приложение проверяет мост: ждёт пакет моста с подписью v2 (как BuildConfig нового). */
    private fun appSide() = PeerVerifier(bridge, v2.replace(":", "").lowercase())

    // ------------------------------------------------------------ сторона моста: кто звонит

    @Test
    fun `caller - the new app with the pinned certificate is allowed, in any notation of the digest`() {
        for (notation in listOf(v3, v3.replace(":", "").lowercase(), v3.replace(":", "").uppercase(), v3.lowercase())) {
            val src = FakeSource(uids = mapOf(peerUid to listOf(newApp)), signers = mapOf(newApp to listOf(notation)))
            assertEquals(CallerCheck.ALLOWED, bridgeSide().checkCaller(peerUid, own, src), notation)
        }
    }

    @Test
    fun `caller - another package with the pinned certificate is refused`() {
        val src = FakeSource(uids = mapOf(peerUid to listOf("com.evil.app")), signers = mapOf("com.evil.app" to listOf(v3), newApp to listOf(v3)))
        assertEquals(CallerCheck.WRONG_PACKAGE, bridgeSide().checkCaller(peerUid, own, src))
    }

    @Test
    fun `caller - the right package with a foreign certificate is refused`() {
        val src = FakeSource(uids = mapOf(peerUid to listOf(newApp)), signers = mapOf(newApp to listOf("ab".repeat(32))))
        assertEquals(CallerCheck.WRONG_SIGNATURE, bridgeSide().checkCaller(peerUid, own, src))
    }

    @Test
    fun `caller - the right package signed with the OLD published key v2 is refused (the new app must be v3)`() {
        val src = FakeSource(uids = mapOf(peerUid to listOf(newApp)), signers = mapOf(newApp to listOf(v2)))
        assertEquals(CallerCheck.WRONG_SIGNATURE, bridgeSide().checkCaller(peerUid, own, src))
    }

    @Test
    fun `caller - one changed character of the digest is refused`() {
        val good = v3.replace(":", "").lowercase()
        val tampered = (if (good[0] == '0') "1" else "0") + good.substring(1)
        assertNotEquals(good, tampered)
        val src = FakeSource(uids = mapOf(peerUid to listOf(newApp)), signers = mapOf(newApp to listOf(tampered)))
        assertEquals(CallerCheck.WRONG_SIGNATURE, bridgeSide().checkCaller(peerUid, own, src))
    }

    @Test
    fun `caller - several signers are refused even if one of them is the pinned one`() {
        val src = FakeSource(uids = mapOf(peerUid to listOf(newApp)), signers = mapOf(newApp to listOf(v3, "ab".repeat(32))))
        assertEquals(CallerCheck.MULTIPLE_SIGNERS, bridgeSide().checkCaller(peerUid, own, src))
    }

    @Test
    fun `caller - shared uid is refused in either order`() {
        for (pkgs in listOf(listOf(newApp, "com.other.app"), listOf("com.other.app", newApp))) {
            val src = FakeSource(uids = mapOf(peerUid to pkgs), signers = mapOf(newApp to listOf(v3)))
            assertEquals(CallerCheck.SHARED_UID, bridgeSide().checkCaller(peerUid, own, src))
        }
    }

    @Test
    fun `caller - unknown uid, own uid, invisible package, no signatures - all refused, fail closed`() {
        assertEquals(CallerCheck.NO_PACKAGES, bridgeSide().checkCaller(99_999, own, FakeSource()))
        // собственный UID отвергается, даже если «система» назвала нужный пакет (потерянный Binder-поток возвращает свой UID)
        val self = FakeSource(uids = mapOf(own to listOf(newApp)), signers = mapOf(newApp to listOf(v3)))
        assertEquals(CallerCheck.OWN_UID, bridgeSide().checkCaller(own, own, self))
        val invisible = FakeSource(uids = mapOf(peerUid to listOf(newApp)), signers = mapOf(newApp to null))
        assertEquals(CallerCheck.PEER_NOT_VISIBLE, bridgeSide().checkCaller(peerUid, own, invisible))
        val none = FakeSource(uids = mapOf(peerUid to listOf(newApp)), signers = mapOf(newApp to emptyList()))
        assertEquals(CallerCheck.PEER_NOT_VISIBLE, bridgeSide().checkCaller(peerUid, own, none))
    }

    // ------------------------------------------------------------ сторона нового приложения: можно ли звонить мосту

    private val authority = MigrationContract.authorityFor(bridge)

    @Test
    fun `peer - bridge installed, certificate matches, provider belongs to it - trusted`() {
        val src = FakeSource(signers = mapOf(bridge to listOf(v2)), providers = mapOf(authority to bridge))
        assertEquals(PeerState.TRUSTED, appSide().checkPeer(src))
        assertEquals(listOf("com.pixellnet.vpn.migration"), src.askedAuthorities)
    }

    @Test
    fun `peer - no bridge - not installed`() {
        assertEquals(PeerState.NOT_INSTALLED, appSide().checkPeer(FakeSource()))
        assertEquals(PeerState.NOT_INSTALLED, appSide().checkPeer(FakeSource(signers = mapOf(bridge to null))))
    }

    @Test
    fun `peer - foreign certificate or several signers - untrusted, and the provider is not even asked`() {
        val foreign = FakeSource(signers = mapOf(bridge to listOf("ab".repeat(32))), providers = mapOf(authority to bridge))
        assertEquals(PeerState.UNTRUSTED, appSide().checkPeer(foreign))
        assertTrue(foreign.askedAuthorities.isEmpty())
        val two = FakeSource(signers = mapOf(bridge to listOf(v2, v3)), providers = mapOf(authority to bridge))
        assertEquals(PeerState.UNTRUSTED, appSide().checkPeer(two))
        val none = FakeSource(signers = mapOf(bridge to emptyList()), providers = mapOf(authority to bridge))
        assertEquals(PeerState.UNTRUSTED, appSide().checkPeer(none))
    }

    @Test
    fun `peer - the authority belongs to another package - untrusted (a substituted provider name gives nothing)`() {
        val src = FakeSource(signers = mapOf(bridge to listOf(v2)), providers = mapOf(authority to "com.evil.app"))
        assertEquals(PeerState.UNTRUSTED, appSide().checkPeer(src))
    }

    @Test
    fun `peer - old bridge without provider - no_provider, and wrong certificate wins over it`() {
        val old = FakeSource(signers = mapOf(bridge to listOf(v2)))
        assertEquals(PeerState.NO_PROVIDER, appSide().checkPeer(old))
        val foreignOld = FakeSource(signers = mapOf(bridge to listOf("ab".repeat(32))))
        assertEquals(PeerState.UNTRUSTED, appSide().checkPeer(foreignOld))
    }

    @Test
    fun `peer - the beta pair asks for its own authority`() {
        val beta = "com.pixellnet.vpn.mig"
        val v = PeerVerifier(beta, v2.replace(":", "").lowercase())
        val src = FakeSource(signers = mapOf(beta to listOf(v2)), providers = mapOf("com.pixellnet.vpn.mig.migration" to beta))
        assertEquals(PeerState.TRUSTED, v.checkPeer(src))
        assertEquals(listOf("com.pixellnet.vpn.mig.migration"), src.askedAuthorities)
    }

    @Test
    fun `wire strings of the states are the ones Dart reads`() {
        assertEquals(listOf("trusted", "not_installed", "no_provider", "untrusted"), PeerState.values().map { it.wire })
    }

    // ------------------------------------------------------------ настройка самой проверки

    @Test
    fun `the pins from the real configuration are valid and different`() {
        assertEquals(64, PeerVerifier.normalizeSha256(v2).length)
        assertEquals(64, PeerVerifier.normalizeSha256(v3).length)
        assertNotEquals(PeerVerifier.normalizeSha256(v2), PeerVerifier.normalizeSha256(v3))
        assertEquals("com.pixellnet.vpn", ids.getProperty("bridge.package"))
        assertEquals("com.pxllnet.app", ids.getProperty("app.package"))
        // как в android/app/build.gradle: в BuildConfig — без двоеточий, строчные
        bridgeSide()
        appSide()
    }

    @Test
    fun `a broken pin refuses to start instead of silently allowing everyone`() {
        assertThrows(IllegalArgumentException::class.java) { PeerVerifier(newApp, "") }
        assertThrows(IllegalArgumentException::class.java) { PeerVerifier(newApp, "ab".repeat(31) + "a") }
        assertThrows(IllegalArgumentException::class.java) { PeerVerifier(newApp, "zz".repeat(32)) }
        assertThrows(IllegalArgumentException::class.java) { PeerVerifier("not a package", "ab".repeat(32)) }
    }
}
