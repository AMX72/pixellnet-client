package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Test
import java.io.File
import java.util.Properties

/**
 * T-027, шаг 4, п. 8: проверка скачанного APK перед установкой — пакет и подпись свои — и итог окна удаления моста.
 * Данные о файле даёт система (подставные здесь); сама логика — чистая.
 */
class ApkCheckTest {
    private val ids = Properties().apply { File(System.getProperty("identities.file")).reader(Charsets.UTF_8).use { load(it) } }
    private val v3 = ids.getProperty("app.cert.sha256") // с двоеточиями, как в keytool
    private val v2 = ids.getProperty("bridge.cert.sha256")
    private val me = "com.pxllnet.app"

    private fun verdict(pkg: String?, file: List<String>?, own: List<String>? = listOf(v3), expected: String = me) =
        ApkCheck.verdict(pkg, file, expected, own)

    @Test
    fun `our package signed with our own key is accepted, in any notation of the digest`() {
        assertEquals(ApkVerdict.OK, verdict(me, listOf(v3)))
        assertEquals(ApkVerdict.OK, verdict(me, listOf(v3.replace(":", "").lowercase())))
        assertEquals(ApkVerdict.OK, verdict(me, listOf(v3.replace(":", "").uppercase()), own = listOf(v3.lowercase())))
    }

    @Test
    fun `a file that did not parse is refused`() {
        assertEquals(ApkVerdict.NOT_READABLE, verdict(null, listOf(v3)))
        assertEquals(ApkVerdict.NOT_READABLE, verdict(me, null))
        assertEquals(ApkVerdict.NOT_READABLE, verdict(null, null))
    }

    @Test
    fun `another package is refused even when the signature is ours - the bridge file on the mirror must not be installed as an update`() {
        assertEquals(ApkVerdict.WRONG_PACKAGE, verdict("com.pixellnet.vpn", listOf(v3)))
        assertEquals(ApkVerdict.WRONG_PACKAGE, verdict("com.pxllnet.app.mig", listOf(v3)))
        assertEquals(ApkVerdict.WRONG_PACKAGE, verdict("com.pxllnet.app", listOf(v3), expected = "com.pxllnet.app.mig"))
    }

    @Test
    fun `our package with the old published key v2 or a foreign key is refused`() {
        assertEquals(ApkVerdict.WRONG_SIGNATURE, verdict(me, listOf(v2)))
        assertEquals(ApkVerdict.WRONG_SIGNATURE, verdict(me, listOf("ab".repeat(32))))
        // один изменённый знак отпечатка
        val almost = v3.replace(":", "").lowercase().let { it.dropLast(1) + (if (it.last() == '0') '1' else '0') }
        assertEquals(ApkVerdict.WRONG_SIGNATURE, verdict(me, listOf(almost)))
    }

    @Test
    fun `no signer or several signers are refused`() {
        assertEquals(ApkVerdict.NO_SIGNERS, verdict(me, emptyList()))
        assertEquals(ApkVerdict.MULTIPLE_SIGNERS, verdict(me, listOf(v3, v3)))
        assertEquals(ApkVerdict.MULTIPLE_SIGNERS, verdict(me, listOf(v3, v2)))
    }

    @Test
    fun `when our own signature is unknown there is nothing to compare with - refused, not let through`() {
        assertEquals(ApkVerdict.WRONG_SIGNATURE, verdict(me, listOf(v3), own = null))
        assertEquals(ApkVerdict.WRONG_SIGNATURE, verdict(me, listOf(v3), own = emptyList()))
        assertEquals(ApkVerdict.WRONG_SIGNATURE, verdict(me, listOf(v3), own = listOf(v3, v2)))
    }

    @Test
    fun `the package is judged before the signers`() {
        assertEquals(ApkVerdict.WRONG_PACKAGE, verdict("com.evil.app", emptyList()))
    }

    @Test
    fun `reply for the channel - ok without error, refusal with a code`() {
        assertEquals(mapOf<String, Any?>("ok" to true), ApkCheck.reply(ApkVerdict.OK))
        assertFalse(ApkCheck.reply(ApkVerdict.OK).containsKey("error"))
        val codes = ApkVerdict.values().filter { it != ApkVerdict.OK }.map { ApkCheck.reply(it)["error"] }
        assertEquals(listOf("not_readable", "wrong_package", "no_signers", "multiple_signers", "wrong_signature"), codes)
        assertEquals(false, ApkCheck.reply(ApkVerdict.WRONG_PACKAGE)["ok"])
        assertNull(ApkVerdict.OK.wire)
    }

    // ---------------------------------------------------------------- окно удаления моста

    @Test
    fun `uninstall - the package is gone means removed, whatever code the firmware gave`() {
        assertEquals("removed", PeerUninstall.wire(PeerUninstall.RESULT_OK, stillInstalled = false))
        assertEquals("removed", PeerUninstall.wire(PeerUninstall.RESULT_OK, stillInstalled = true), "система сказала OK")
        assertEquals("removed", PeerUninstall.wire(PeerUninstall.RESULT_CANCELED, stillInstalled = false), "прошивка не отдала результат, пакета нет")
        assertEquals("removed", PeerUninstall.wire(1, stillInstalled = false))
    }

    @Test
    fun `uninstall - Cancel is cancelled (not an error), another code with the package still there is failed`() {
        assertEquals("cancelled", PeerUninstall.wire(PeerUninstall.RESULT_CANCELED, stillInstalled = true))
        assertEquals("failed", PeerUninstall.wire(1, stillInstalled = true))
        assertEquals("failed", PeerUninstall.wire(7, stillInstalled = true))
    }
}
