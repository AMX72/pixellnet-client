package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File

/**
 * T-027, шаг 3: пересылка ссылок `pixellnet://…` в «надгробии» (проект переезда 3.3 п. 9; тест 14).
 */
class TombstoneLinksTest {
    private val view = "android.intent.action.VIEW"

    @Test
    fun `a tombstone forwards our link schemes, any case`() {
        for (u in listOf(
            "pixellnet://import?url=https%3A%2F%2Fpixellnet.com%2Fsub%2Fx",
            "PIXELLNET://import",
            "hiddify://import/https://x",
            "v2ray://abc",
            "clashmeta://install-config?url=x",
            "sing-box://import-remote-profile?url=x",
        )) {
            assertTrue(TombstoneLinks.shouldForward(true, view, u), u)
        }
    }

    @Test
    fun `not a tombstone - nothing is forwarded, the bridge handles its own links`() {
        assertFalse(TombstoneLinks.shouldForward(false, view, "pixellnet://import?url=x"))
    }

    @Test
    fun `other links and other actions are left alone`() {
        assertFalse(TombstoneLinks.shouldForward(true, view, "https://pixellnet.com/"))
        assertFalse(TombstoneLinks.shouldForward(true, view, "http://pixellnet.com/"))
        assertFalse(TombstoneLinks.shouldForward(true, view, "tel:+7000"))
        assertFalse(TombstoneLinks.shouldForward(true, view, "content://x/y"))
        assertFalse(TombstoneLinks.shouldForward(true, view, "javascript:alert(1)"))
        assertFalse(TombstoneLinks.shouldForward(true, view, "//pixellnet"))
        assertFalse(TombstoneLinks.shouldForward(true, view, null))
        assertFalse(TombstoneLinks.shouldForward(true, view, ""))
        assertFalse(TombstoneLinks.shouldForward(true, "android.intent.action.MAIN", "pixellnet://import"))
        assertFalse(TombstoneLinks.shouldForward(true, null, "pixellnet://import"))
        assertFalse(TombstoneLinks.shouldForward(true, "android.intent.action.SEND", "pixellnet://import"))
    }

    @Test
    fun `a scheme that only starts like ours is not ours`() {
        assertFalse(TombstoneLinks.shouldForward(true, view, "pixellnetx://import"))
        assertFalse(TombstoneLinks.shouldForward(true, view, "xpixellnet://import"))
        assertNull(TombstoneLinks.schemeOf("no scheme here"))
        assertEquals("sing-box", TombstoneLinks.schemeOf("sing-box://a"))
    }

    @Test
    fun `the list of schemes is exactly the list of the manifest - a new scheme there must be forwarded here`() {
        val manifest = File(System.getProperty("manifest.file")).readText(Charsets.UTF_8)
        // Схемы MainActivity (их занимает и мост). Схема нового приложения pxllnet:// лежит в отдельном <activity-alias>, который в
        // мосте выключен (PxllnetLinksGuardTest): мост такую ссылку получить не может, пересылать ему нечего.
        val mainActivity = Regex("""<activity\b[^>]*android:name="\.MainActivity".*?</activity>""", RegexOption.DOT_MATCHES_ALL)
            .find(manifest)?.value ?: error("в манифесте нет MainActivity")
        val inManifest = Regex("""<data\s+android:scheme="([^"]+)"\s*/>""").findAll(mainActivity).map { it.groupValues[1] }.toSet()
        assertEquals(inManifest, TombstoneLinks.schemes)
    }
}
