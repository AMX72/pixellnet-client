package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Test
import java.io.File
import java.util.Properties

/**
 * T-027, шаг 3: проверка скачанного файла до установки. Вердикт по тому, что ответила система про файл
 * (`getPackageArchiveInfo`); сам вызов — на устройстве (шаг 7). Ожидания зашиты в сборку, не берутся из файла.
 */
class ApkVerificationTest {
    private val ids = Properties().apply { File(System.getProperty("identities.file")).reader(Charsets.UTF_8).use { load(it) } }
    private val v2 = ids.getProperty("bridge.cert.sha256")
    private val v3 = ids.getProperty("app.cert.sha256")
    private val app = "com.pxllnet.app"
    private val bridge = "com.pixellnet.vpn"

    private fun facts(pkg: String? = app, vararg signers: String, version: String? = "0.1.107") =
        ApkFacts(pkg, signers.toList(), version)

    private fun check(f: ApkFacts?, pkg: String = app, cert: String = v3) = ApkVerification.check(f, pkg, cert)

    @Test
    fun `the right package with the right single signer is accepted, in any notation of the digest`() {
        for (n in listOf(v3, v3.replace(":", "").lowercase(), v3.replace(":", "").uppercase(), v3.lowercase())) {
            assertEquals(ApkVerdict.OK, check(facts(app, n)), n)
            assertEquals(ApkVerdict.OK, ApkVerification.check(facts(app, v3), app, n), n)
        }
    }

    @Test
    fun `another package with the right signature is refused`() {
        assertEquals(ApkVerdict.WRONG_PACKAGE, check(facts("com.evil.app", v3)))
        assertEquals(ApkVerdict.WRONG_PACKAGE, check(facts(bridge, v3)), "мост вместо нового — не то")
        assertEquals(ApkVerdict.WRONG_PACKAGE, check(facts("com.pxllnet.app.mig", v3)), "с суффиксом пары β — тоже другой пакет")
        assertEquals(ApkVerdict.WRONG_PACKAGE, check(facts("com.pxllnet.application", v3)))
    }

    @Test
    fun `the right package with another signature is refused - the published v2 key must not pass for the new app`() {
        assertEquals(ApkVerdict.WRONG_SIGNATURE, check(facts(app, v2)))
        // один знак отпечатка
        val last = v3.last()
        val one = v3.dropLast(1) + (if (last == '0') '1' else '0')
        assertEquals(ApkVerdict.WRONG_SIGNATURE, check(facts(app, one)))
    }

    @Test
    fun `no signature, several signers and an unreadable file are refused`() {
        assertEquals(ApkVerdict.NO_SIGNATURE, check(ApkFacts(app, emptyList())))
        assertEquals(ApkVerdict.NO_SIGNATURE, check(ApkFacts(app, null)))
        assertEquals(ApkVerdict.MULTIPLE_SIGNERS, check(facts(app, v3, v2)))
        assertEquals(ApkVerdict.MULTIPLE_SIGNERS, check(facts(app, v3, v3)))
        assertEquals(ApkVerdict.NOT_AN_APK, check(null))
        assertEquals(ApkVerdict.NOT_AN_APK, check(ApkFacts(null, listOf(v3))))
        assertEquals(ApkVerdict.NOT_AN_APK, check(ApkFacts("", listOf(v3))))
    }

    @Test
    fun `the regular updater checks the own package and the own signature - same function with other expectations`() {
        assertEquals(ApkVerdict.OK, ApkVerification.check(facts(bridge, v2), bridge, v2))
        assertEquals(ApkVerdict.WRONG_PACKAGE, ApkVerification.check(facts(app, v3), bridge, v2), "мост не ставит «обновлением» новое приложение")
        assertEquals(ApkVerdict.WRONG_SIGNATURE, ApkVerification.check(facts(bridge, v3), bridge, v2))
    }

    @Test
    fun `broken expectations fail closed - an exception, never an accepted file`() {
        assertThrows(IllegalArgumentException::class.java) { ApkVerification.check(facts(app, v3), app, "") }
        assertThrows(IllegalArgumentException::class.java) { ApkVerification.check(facts(app, v3), app, "0E:59") }
        assertThrows(IllegalArgumentException::class.java) { ApkVerification.check(facts(app, v3), "bad package", v3) }
        // пустая подпись файла не равна пустому ожиданию
        assertThrows(IllegalArgumentException::class.java) { ApkVerification.check(ApkFacts(app, listOf("")), app, "") }
    }

    @Test
    fun `wire names are fixed - Dart reads them`() {
        assertEquals(
            listOf("ok", "not_an_apk", "wrong_package", "no_signature", "multiple_signers", "wrong_signature"),
            ApkVerdict.values().map { it.wire },
        )
    }

    @Test
    fun `digests are not printed`() {
        assertFalse(facts(app, v3).toString().contains(v3))
        assertFalse(facts(app, v3).toString().contains(v3.replace(":", "").lowercase()))
    }
}
