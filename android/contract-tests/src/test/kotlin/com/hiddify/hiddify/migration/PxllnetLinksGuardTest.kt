package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File

/**
 * T-027, шаг 4 (находка шага 7 от 07.12; Р-20; план переезда 1.3 «Схемы ссылок», 3.7, тест 14): схема ссылок `pxllnet://` есть ТОЛЬКО у
 * нового приложения, прежняя `pixellnet://` остаётся у обоих.
 *
 * Манифест один на мост и новое приложение (режим — Gradle `pixellnetMode`). Поэтому новая схема лежит в отдельном
 * `<activity-alias>`, включённом плейсхолдером `pxllnetLinksEnabled` только в режиме `app`. Тесты читают манифест, Gradle и Dart как
 * текст; на устройстве то же видно из `cmd package query-activities -a android.intent.action.VIEW -d pxllnet://import`
 * (у моста — пусто, у нового — одна запись, шаг 7, тест 14).
 */
class PxllnetLinksGuardTest {
    private val manifest = File(System.getProperty("manifest.file")).readText(Charsets.UTF_8)
    private val gradle = File(System.getProperty("app.gradle")).readText(Charsets.UTF_8)
    private val parsers = File(System.getProperty("link.parsers.dart")).readText(Charsets.UTF_8)

    private val alias: String = Regex("""<activity-alias\b.*?</activity-alias>""", RegexOption.DOT_MATCHES_ALL).find(manifest)?.value
        ?: error("в манифесте нет <activity-alias> со схемой pxllnet")
    private val mainActivity: String = Regex("""<activity\b[^>]*android:name="\.MainActivity".*?</activity>""", RegexOption.DOT_MATCHES_ALL)
        .find(manifest)?.value ?: error("в манифесте нет MainActivity")

    private fun schemes(xml: String) = Regex("""<data\s+android:scheme="([^"]+)"\s*/>""").findAll(xml).map { it.groupValues[1] }.toList()

    @Test
    fun `manifest - exactly one alias, to MainActivity, exported, with the VIEW filter for pxllnet and nothing else`() {
        assertEquals(1, Regex("<activity-alias\\b").findAll(manifest).count(), "алиас один")
        assertTrue(alias.contains("""android:name=".PxllnetLinks""""), alias)
        assertTrue(alias.contains("""android:targetActivity=".MainActivity""""), "алиас ведёт в ту же MainActivity (там разбор ссылок)")
        assertTrue(alias.contains("""android:exported="true""""), "без exported=true чужие приложения и браузер ссылку не откроют")
        assertTrue(alias.contains("""<action android:name="android.intent.action.VIEW" />"""))
        assertTrue(alias.contains("""<category android:name="android.intent.category.DEFAULT" />"""))
        assertTrue(alias.contains("""<category android:name="android.intent.category.BROWSABLE" />"""), "из браузера и мессенджера ссылка тоже должна открываться")
        assertEquals(listOf("pxllnet"), schemes(alias), "в алиасе только новая схема")
    }

    @Test
    fun `manifest - the alias is switched by the build mode placeholder, never a literal`() {
        assertTrue(alias.contains("""android:enabled="${'$'}{pxllnetLinksEnabled}""""), "включается только режимом сборки: $alias")
    }

    @Test
    fun `manifest - the alias comes after its target activity`() {
        assertTrue(manifest.indexOf("<activity-alias") > manifest.indexOf("""android:name=".MainActivity""""), "алиас объявляется после цели")
    }

    @Test
    fun `manifest - MainActivity keeps the old schemes and does not take pxllnet - the bridge must not claim it`() {
        val main = schemes(mainActivity)
        assertTrue("pixellnet" in main, "старые ссылки pixellnet:// работают у обоих приложений (и пересылаются из «надгробия»)")
        assertFalse("pxllnet" in main, "pxllnet в фильтре MainActivity занял бы и мост: при двух установленных — окно выбора на новых ссылках")
        assertEquals(setOf("pixellnet", "hiddify", "v2ray", "v2rayn", "v2rayng", "clash", "clashmeta", "sing-box"), main.toSet(), "прежние схемы не убраны")
    }

    @Test
    fun `gradle - the alias is on only in the new app mode, and the placeholder reaches the manifest`() {
        assertTrue(
            Regex("""pxllnetLinksEnabled\s*=\s*pixellnetMode\s*==\s*'app'\s*\?\s*'true'\s*:\s*'false'""").containsMatchIn(gradle),
            "режим app → true, иначе false",
        )
        assertTrue(Regex("""pxllnetLinksEnabled\s*:\s*pxllnetLinksEnabled""").containsMatchIn(gradle), "плейсхолдер передан в манифест")
        // вывод быстрой проверки режима (её читает android-gradle-smoke.yml)
        assertTrue(gradle.contains("""println "pixellnet.pxllnetLinksEnabled=${'$'}{pxllnetLinksEnabled}""""))
    }

    @Test
    fun `the bridge does not forward pxllnet - it can never receive it`() {
        assertFalse("pxllnet" in TombstoneLinks.schemes)
        assertTrue("pixellnet" in TombstoneLinks.schemes, "а прежнюю схему «надгробие» новому приложению пересылает (тест 14)")
        assertFalse(TombstoneLinks.shouldForward(true, "android.intent.action.VIEW", "pxllnet://import?url=x"))
    }

    @Test
    fun `Dart accepts the same scheme the manifest declares, and the old one stays`() {
        assertTrue(Regex("""static const pxllnetScheme = 'pxllnet';""").containsMatchIn(parsers), "схема в Dart = схема в манифесте")
        assertTrue(parsers.contains("""case 'pixellnet' || 'pxllnet' || 'hiddify':"""), "разбор принимает обе")
        assertTrue(parsers.contains("static const acceptedSchemes = [...protocols, pxllnetScheme];"))
        assertTrue(parsers.contains("""static const protocols = ['pixellnet', 'hiddify', 'v2ray', 'v2rayn', 'v2rayng', 'clash', 'clashmeta', 'sing-box'];"""),
            "список схем для реестра Windows не расширен")
    }
}
