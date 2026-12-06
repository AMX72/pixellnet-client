package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File
import java.util.Properties

/**
 * T-027, шаг 4 — требования ревью безопасности (`T-027_shag-6-bezopasnost.md`):
 *  - R-2: вложенность JSON проверяется до разбора, Error разбора не убивает поток канала;
 *  - Р-7: обновление самого себя принимает файл, подписанный новым ключом, если установленный сертификат есть в истории
 *    подписи файла (смена ключа v3 → v4); мост (PEER) историю не принимает.
 */
class ReviewRequirementsTest {
    private val ids = Properties().apply { File(System.getProperty("identities.file")).reader(Charsets.UTF_8).use { load(it) } }
    private val v2 = ids.getProperty("bridge.cert.sha256")
    private val v3 = ids.getProperty("app.cert.sha256")
    private val v4 = "cd".repeat(32) // будущий ключ: в реестре его нет, для проверки нужна только форма
    private val app = "com.pxllnet.app"
    private val bridge = "com.pixellnet.vpn"

    // ---------------------------------------------------------------------------------------------- R-2

    @Test
    fun `json depth - a real package is three levels, nesting inside strings does not count`() {
        assertEquals(0, PeerClient.jsonDepth("""   """))
        assertEquals(1, PeerClient.jsonDepth("""{"a":1}"""))
        assertEquals(3, PeerClient.jsonDepth("""{"per_app":{"include":["a","b"]}}"""))
        assertEquals(1, PeerClient.jsonDepth("""{"a":"[[[[[[[[[[{{{{{{{"}"""), "скобки в строке не считаются")
        assertEquals(1, PeerClient.jsonDepth("""{"a":"\"[[[[[[[[[["}"""), "экранированная кавычка не закрывает строку")
        assertEquals(1, PeerClient.jsonDepth("""{"a":"\\"}"""), "обратная косая в конце строки")
        assertEquals(9, PeerClient.jsonDepth("[".repeat(9)))
    }

    private val verifierKeys = ids.getProperty("bridge.cert.sha256").replace(":", "").lowercase()

    private class Src(val signer: String) : PeerSource {
        override fun packagesForUid(uid: Int): List<String> = emptyList()
        override fun signerSha256(packageName: String): List<String>? = listOf(signer)
        override fun providerPackage(authority: String): String? = "com.pixellnet.vpn"
    }

    private class Caller(val reply: Map<String, Any?>) : ProviderCaller {
        override fun call(method: String, extras: Map<String, Any?>): Map<String, Any?>? = reply
    }

    private fun client(json: String) = PeerClient(PeerVerifier(bridge, verifierKeys), Src(verifierKeys), Caller(mapOf("ok" to true, "json" to json)))

    @Test
    fun `get_bundle - too deep a package is refused before parsing, with a code`() {
        val deep = "[".repeat(100_000) + "]".repeat(100_000)
        assertEquals(mapOf<String, Any?>("ok" to false, "error" to "bad_json"), client(deep).getBundle())
        val nine = """{"schema":1,"x":""" + "[".repeat(8) + "]".repeat(8) + "}"
        assertEquals("bad_json", client(nine).getBundle()["error"])
    }

    @Test
    fun `get_bundle - a real package of three levels is not affected by the depth limit`() {
        val ok = Fixtures.read("valid/full.json")
        assertTrue(PeerClient.jsonDepth(ok) <= PeerClient.MAX_JSON_DEPTH)
        assertEquals(true, client(ok).getBundle()["ok"])
    }

    // ---------------------------------------------------------------------------------------------- Р-7

    private fun file(current: String, history: List<String>?, pkg: String = app) = ApkFacts(pkg, listOf(current), "0.1.108", history)

    @Test
    fun `self update - a file signed by the same key is accepted, as before`() {
        assertEquals(ApkVerdict.OK, ApkVerification.check(file(v3, null), app, v3, acceptHistory = true))
        assertEquals(ApkVerdict.OK, ApkVerification.check(file(v3, listOf(v3)), app, v3, acceptHistory = true))
    }

    @Test
    fun `self update - a key change v3 to v4 is accepted when the installed certificate is in the history of the file`() {
        assertEquals(ApkVerdict.OK, ApkVerification.check(file(v4, listOf(v3, v4)), app, v3, acceptHistory = true))
        assertEquals(ApkVerdict.OK, ApkVerification.check(file(v4, listOf(v3.replace(":", "").lowercase(), v4)), app, v3, acceptHistory = true), "в любой записи отпечатка")
    }

    @Test
    fun `self update - history without the installed certificate, or no history, is refused`() {
        assertEquals(ApkVerdict.WRONG_SIGNATURE, ApkVerification.check(file(v4, listOf(v4)), app, v3, acceptHistory = true))
        assertEquals(ApkVerdict.WRONG_SIGNATURE, ApkVerification.check(file(v4, listOf(v2, v4)), app, v3, acceptHistory = true), "опубликованный v2 в цепочке не наш")
        assertEquals(ApkVerdict.WRONG_SIGNATURE, ApkVerification.check(file(v4, null), app, v3, acceptHistory = true))
        assertEquals(ApkVerdict.WRONG_SIGNATURE, ApkVerification.check(file(v4, emptyList()), app, v3, acceptHistory = true))
    }

    @Test
    fun `the bridge (PEER) does not accept a history - only the current signer counts`() {
        assertEquals(ApkVerdict.WRONG_SIGNATURE, ApkVerification.check(file(v4, listOf(v3, v4)), app, v3), "acceptHistory по умолчанию выключен")
        assertEquals(ApkVerdict.WRONG_SIGNATURE, ApkVerification.check(file(v4, listOf(v3, v4)), app, v3, acceptHistory = false))
    }

    @Test
    fun `history never rescues a wrong package, several signers or no signer`() {
        assertEquals(ApkVerdict.WRONG_PACKAGE, ApkVerification.check(file(v4, listOf(v3, v4), pkg = bridge), app, v3, acceptHistory = true))
        assertEquals(ApkVerdict.WRONG_PACKAGE, ApkVerification.check(file(v4, listOf(v3, v4), pkg = "com.evil.app"), app, v3, acceptHistory = true))
        assertEquals(
            ApkVerdict.MULTIPLE_SIGNERS,
            ApkVerification.check(ApkFacts(app, listOf(v3, v4), "1", listOf(v3, v4)), app, v3, acceptHistory = true),
        )
        assertEquals(ApkVerdict.NO_SIGNATURE, ApkVerification.check(ApkFacts(app, emptyList(), "1", listOf(v3)), app, v3, acceptHistory = true))
        assertEquals(ApkVerdict.NOT_AN_APK, ApkVerification.check(null, app, v3, acceptHistory = true))
    }

    @Test
    fun `the facts of a file do not print any fingerprint (log safety)`() {
        assertFalse(file(v4, listOf(v3, v4)).toString().contains(v4))
        assertFalse(file(v4, listOf(v3, v4)).toString().contains(v3))
    }
}
