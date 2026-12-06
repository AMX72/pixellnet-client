package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-027, шаг 3: запасной слой — пакет из FlutterSharedPreferences, пока Flutter моста ещё не писал `bundle.json`.
 * Такой пакет обязан проходить ту же строгую модель, что и обычный.
 */
class BundleFallbackTest {
    private val own = "com.pixellnet.vpn"
    private val installId = "3f2b8a52-6c1d-4e0f-9a77-5b1d2c3e4f60"
    private val trialUrl = "https://pixellnet.com/sub/AbCdEf0123456789"
    private val androidId = "9774d56d682e549c"
    private val hwId = "4d853cd5e7d688e75b3dca9abc2fa52ac8bafb750b6d4dc01b78e2e7bb335f8f"

    private fun build(prefs: Map<String, Any?>, id: String? = androidId) =
        BundleFallback.build(prefs, own, "0.1.106", id)

    @Test
    fun `trial link, install id, hw id and settings from the whitelist go into the package`() {
        val b = build(
            mapOf(
                "flutter.pixellnet.trial.subscription_url" to trialUrl,
                "flutter.pixellnet.install_id" to installId,
                "flutter.region" to "ru",
                "flutter.update_mode" to 1, // Int: у Android целые Dart лежат как Long, но Int тоже не должен ломать
                "flutter.update_check_hour" to 3L,
                "flutter.pixellnet.trial.expired" to false,
            ),
        )!!
        assertEquals(1, b.profiles.size)
        assertEquals(trialUrl, b.profiles[0].url)
        assertTrue(b.profiles[0].active)
        assertEquals(BundleFallback.TRIAL_PROFILE_NAME, b.profiles[0].name)
        assertEquals(installId, b.identity.installId)
        assertEquals(hwId, b.identity.hwId)
        assertEquals("ru", b.prefs["region"])
        assertEquals(1L, b.prefs["update_mode"])
        assertEquals(3L, b.prefs["update_check_hour"])
        assertEquals(false, b.prefs["pixellnet.trial.expired"])
        assertTrue(b.hasContent)
        // обязан пройти ту же строгую модель, что и обычный пакет
        assertEquals(b.toJsonString(), MigrationBundle.parse(b.toJsonString(), own).toJsonString())
    }

    @Test
    fun `nothing in the settings - the package exists but has no content`() {
        val b = build(emptyMap(), id = null)!!
        assertFalse(b.hasContent)
        assertNull(b.identity.hwId)
        assertTrue(b.profiles.isEmpty())
    }

    @Test
    fun `what is not on the whitelist never goes out - debug mode, paths, ports, install id as a setting`() {
        val b = build(
            mapOf(
                "flutter.debug_mode" to true,
                "working_dir" to "/data/data/com.pixellnet.vpn/files",
                "flutter.working_dir" to "/data/x",
                "flutter.mixed-port" to 12334L,
                "flutter.grpc_port" to 17078L,
                "flutter.bg_guard_snooze_until" to 5L,
                "flutter.pixellnet.install_id" to installId,
                "flutter.region" to "ru",
            ),
        )!!
        assertEquals(setOf("region"), b.prefs.keys)
        assertFalse(b.toJsonString().contains("debug_mode"))
        assertFalse(b.toJsonString().contains("/data/"))
    }

    @Test
    fun `wrong types and wrong links are dropped, not repaired`() {
        val b = build(
            mapOf(
                "flutter.pixellnet.trial.subscription_url" to "http://pixellnet.com/sub/x", // не https
                "flutter.region" to 5L, // не строка
                "flutter.update_mode" to "1", // не целое
                "flutter.pixellnet.welcome.shown" to "true",
                "flutter.pixellnet.install_id" to "not-a-uuid",
                "flutter.pixellnet.referral.bonus_days" to 2.5, // не целое
            ),
        )!!
        assertTrue(b.profiles.isEmpty())
        assertTrue(b.prefs.isEmpty())
        assertNull(b.identity.installId)
    }

    @Test
    fun `a trial link with credentials or odd characters is not taken`() {
        for (bad in listOf("https://user:pass@pixellnet.com/sub/x", "https://pixellnet.com/sub/x y", "ftp://pixellnet.com/x", "")) {
            val b = build(mapOf("flutter.pixellnet.trial.subscription_url" to bad))!!
            assertTrue(b.profiles.isEmpty(), bad)
            assertFalse(b.prefs.containsKey("pixellnet.trial.subscription_url"), bad)
        }
    }

    @Test
    fun `per-app lists are read the way Dart writes them - joined by semicolon`() {
        val b = build(
            mapOf(
                "flutter.per_app_proxy_mode" to "exclude",
                "flutter.per_app_proxy_exclude_list" to "ru.ozon.app.android;com.idamob.tinkoff.android;;not a package;ru.ozon.app.android",
                "flutter.per_app_proxy_include_list" to "",
            ),
        )!!
        val p = b.perApp!!
        assertEquals("exclude", p.mode)
        assertEquals(listOf("ru.ozon.app.android", "com.idamob.tinkoff.android"), p.exclude)
        assertTrue(p.include.isEmpty())
    }

    @Test
    fun `an unknown per-app mode or none means no per-app block`() {
        assertNull(build(mapOf("flutter.per_app_proxy_mode" to "everything"))!!.perApp)
        assertNull(build(emptyMap())!!.perApp)
    }

    @Test
    fun `hw id is computed exactly as TrialService does - sha256 of ANDROID_ID, blank is none`() {
        assertEquals(hwId, build(emptyMap(), "9774d56d682e549c")!!.identity.hwId)
        assertNull(build(emptyMap(), "")!!.identity.hwId)
        assertNull(build(emptyMap(), "   ")!!.identity.hwId)
        // непустое не обрезается
        assertEquals(MigrationDigest.sha256Hex(" x ".toByteArray()), build(emptyMap(), " x ")!!.identity.hwId)
    }

    @Test
    fun `a broken own package or version gives no package at all`() {
        assertNull(BundleFallback.build(emptyMap(), "bad package", "0.1.106", null))
        assertNull(BundleFallback.build(emptyMap(), own, "", null))
    }

    @Test
    fun `values are not printed by toString`() {
        val b = build(mapOf("flutter.pixellnet.trial.subscription_url" to trialUrl, "flutter.pixellnet.install_id" to installId))!!
        assertNotNull(b)
        assertFalse(b.toString().contains(trialUrl))
        assertFalse(b.toString().contains(installId))
    }
}
