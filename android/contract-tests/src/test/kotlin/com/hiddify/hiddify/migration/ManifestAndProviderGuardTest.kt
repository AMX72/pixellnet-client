package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File
import java.util.Properties

/**
 * T-027, шаг 3: ворота на то, что НЕ проверить без Android SDK, но легко испортить правкой: манифест, Gradle, исходник
 * провайдера, метки на значке. Читаем файлы как текст. Настоящая проверка на устройстве — шаг 7 (тесты 7, 15).
 */
class ManifestAndProviderGuardTest {
    private val manifest = File(System.getProperty("manifest.file")).readText(Charsets.UTF_8)
    private val gradle = File(System.getProperty("app.gradle")).readText(Charsets.UTF_8)
    private val kotlinDir = File(System.getProperty("kotlin.dir"))
    private val res = File(System.getProperty("res.dir"))

    private fun src(rel: String) = File(kotlinDir, rel).readText(Charsets.UTF_8)

    private fun element(tag: String): String {
        val m = Regex("""<$tag\b[^>]*?/>|<$tag\b[^>]*?>.*?</$tag>""", RegexOption.DOT_MATCHES_ALL).find(manifest)
        return m?.value ?: error("в манифесте нет <$tag>")
    }

    // ------------------------------------------------------------ манифест

    @Test
    fun `manifest - the provider is exported, off by a placeholder in the new app, without any permission or uri grants`() {
        // провайдер моста; FileProvider приложения — другой элемент
        val mine = Regex("""<provider\b[^>]*?MigrationProvider[^>]*?/>""", RegexOption.DOT_MATCHES_ALL).find(manifest)?.value
            ?: error("в манифесте нет провайдера MigrationProvider")
        assertTrue(mine.contains("""android:name=".migration.platform.MigrationProvider""""), mine)
        assertTrue(mine.contains("""android:exported="true""""), "без exported=true новое приложение не дозвонится")
        assertTrue(mine.contains("""android:grantUriPermissions="false""""), mine)
        assertTrue(mine.contains("""android:enabled="${'$'}{pixellnetMigrationProviderEnabled}""""), "провайдер включается только режимом сборки")
        for (forbidden in listOf("android:permission", "android:readPermission", "android:writePermission", "grantUriPermission>", "path-permission")) {
            assertFalse(mine.contains(forbidden), "у провайдера моста не должно быть $forbidden: защита — явная сверка подписи, договор 2.2")
        }
        // authority = <applicationId>.migration, как требует MigrationContract.authorityFor (у пары β — со своим суффиксом)
        assertTrue(mine.contains("""android:authorities="${'$'}{applicationId}.${MigrationContract.AUTHORITY_SUFFIX}""""), mine)
        // и класс на месте
        assertTrue(File(kotlinDir, "migration/platform/MigrationProvider.kt").isFile)
    }

    @Test
    fun `manifest - both apps of the pair are visible to each other, the delete permission is there`() {
        val queries = element("queries")
        assertTrue(queries.contains("""<package android:name="${'$'}{pixellnetQueryBridgeId}""""), queries)
        assertTrue(queries.contains("""<package android:name="${'$'}{pixellnetQueryAppId}""""), queries)
        assertTrue(manifest.contains("""<uses-permission android:name="android.permission.REQUEST_DELETE_PACKAGES" />"""))
        // прежнее не потеряли
        assertTrue(queries.contains("application/vnd.android.package-archive"))
        assertTrue(manifest.contains("android.permission.REQUEST_INSTALL_PACKAGES"))
        // только один <queries>: два элемента Android не объединяет предсказуемо
        assertEquals(1, Regex("<queries>").findAll(manifest).count())
    }

    @Test
    fun `manifest - the label of the icon comes from the placeholder, never a literal`() {
        assertTrue(manifest.contains("""android:label="${'$'}{pixellnetLabel}""""))
    }

    // ------------------------------------------------------------ Gradle

    @Test
    fun `gradle - the provider is enabled only in the bridge mode, queries have both packages with the same suffix`() {
        assertTrue(Regex("""migrationProviderEnabled\s*=\s*pixellnetMode\s*==\s*'bridge'\s*\?\s*'true'\s*:\s*'false'""").containsMatchIn(gradle), "режим → enabled")
        assertTrue(gradle.contains("pixellnetMigrationProviderEnabled : migrationProviderEnabled"))
        assertTrue(gradle.contains("pixellnetQueryBridgeId : queryBridgeId"))
        assertTrue(gradle.contains("pixellnetQueryAppId    : queryAppId"))
        assertTrue(gradle.contains("""queryBridgeId = identities.getProperty("bridge.package") + pixellnetIdSuffixValue"""))
        assertTrue(gradle.contains("""queryAppId = identities.getProperty("app.package") + pixellnetIdSuffixValue"""))
        // BuildConfig для кода: режим и «второй в паре» (читают провайдер, обновлятор, новое приложение)
        for (f in listOf("PIXELLNET_MODE", "PEER_APP_ID", "PEER_CERT_SHA256")) assertTrue(gradle.contains("buildConfigField 'String', '$f'"), f)
    }

    @Test
    fun `gradle - the bridge label is a resource only for the plain bridge, test copies keep one literal`() {
        assertTrue(
            Regex("""labelFromResource\s*=\s*pixellnetMode\s*==\s*'bridge'\s*&&\s*!pixellnetIdSuffixValue\s*&&\s*!project\.findProperty\('pixellnetLabel'\)""").containsMatchIn(gradle),
        )
        assertTrue(gradle.contains("labelFromResource ? '@string/app_label_old' : pixellnetLabelValue"))
    }

    // ------------------------------------------------------------ исходник провайдера: правила договора 2.5

    @Test
    fun `provider - every entry point starts with the caller check`() {
        val code = src("migration/platform/MigrationProvider.kt")
        // тела без комментариев
        val noComments = code.replace(Regex("""/\*.*?\*/""", RegexOption.DOT_MATCHES_ALL), "").replace(Regex("""//[^\n]*"""), "")
        val entries = listOf("call", "query", "getType", "insert", "delete", "update", "openFile")
        for (name in entries) {
            val m = Regex("""override fun $name\(([^{]*)\)[^{]*\{\s*([^\n]*)""").find(noComments)
                ?: error("нет override fun $name в MigrationProvider")
            assertEquals("enforceCaller()", m.groupValues[2].trim(), "первая строка $name — проверка вызывающего")
        }
        // в проверке нет ни корутин, ни потоков, ни смены личности вызывающего
        for (bad in listOf("clearCallingIdentity", "launch", "async", "Thread(", "Executor", "Handler(")) {
            assertFalse(noComments.contains(bad), "в провайдере не должно быть $bad")
        }
        // чужому — SecurityException, причина без имён
        assertTrue(noComments.contains("""throw SecurityException("denied")"""))
        // проверка идёт по системе: uid вызывающего и свой
        assertTrue(noComments.contains("Binder.getCallingUid()") && noComments.contains("Process.myUid()"))
        // и закрыта режимом: в новом приложении отказывает сама
        assertTrue(noComments.contains("BridgeRuntime.isBridgeMode()"))
        // ответ только через диспетчер договора
        assertTrue(noComments.contains("MigrationDispatcher("))
        // без журнала с аргументами: log.* получает только имя результата проверки
        assertFalse(Regex("""Log\.[a-z]\([^)]*\b(arg|extras|method)\b""").containsMatchIn(noComments))
    }

    @Test
    fun `provider - it hands out only what the three methods need`() {
        val code = src("migration/platform/MigrationProvider.kt")
        assertTrue(code.contains("MigrationContract.KEY_PROTO") && code.contains("MigrationContract.KEY_IMPORTED_PROFILES") && code.contains("MigrationContract.KEY_NEW_VERSION"))
    }

    // ------------------------------------------------------------ служба и «надгробие»

    @Test
    fun `service - a tombstone stops the service at once and asks for no restart, before anything else`() {
        val code = src("bg/BoxService.kt").replace("\r\n", "\n")
        val body = code.substringAfter("internal fun onStartCommand(intent: Intent?): Int {").substringBefore("GlobalScope.launch")
        val firstCode = body.lines().map { it.trim() }.first { it.isNotEmpty() && !it.startsWith("//") }
        assertEquals("if (BridgeRuntime.isTombstone(service)) {", firstCode, "надгробие — первая строка onStartCommand")
        val block = body.substringAfter("if (BridgeRuntime.isTombstone(service)) {").substringBefore("}")
        assertTrue(block.contains("service.stopSelf()"), block)
        assertTrue(block.contains("return Service.START_NOT_STICKY"), block)
        // и запуск «снаружи» (плитка, автозапуск, Dart) тоже не стартует службу
        assertTrue(code.substringAfter("fun start(source: String) {").substringBefore("runBlocking").contains("BridgeRuntime.isTombstone"))
        assertTrue(src("MainActivity.kt").substringAfter("fun startService(source: String) {").substringBefore("Build.VERSION").contains("BridgeRuntime.isTombstone(this)"))
    }

    @Test
    fun `main activity - links are forwarded in onCreate and in onNewIntent`() {
        val code = src("MainActivity.kt").replace("\r\n", "\n")
        assertTrue(code.contains("TombstoneLinks.shouldForward(BridgeRuntime.isTombstone(this), i.action, data)"))
        assertTrue(code.substringAfter("override fun onCreate(savedInstanceState: Bundle?) {").substringBefore("}").contains("forwardLinkIfTombstone(intent)"))
        assertTrue(code.substringAfter("override fun onNewIntent(intent: Intent) {").substringBefore("}").contains("forwardLinkIfTombstone(intent)"))
        // явный Intent на второе приложение пары из сборки, а не на то, что назвала ссылка
        assertTrue(code.contains(".setPackage(BuildConfig.PEER_APP_ID)"))
    }

    @Test
    fun `channel - the bridge handler answers every method of the contract and is registered only in the bridge mode`() {
        val handler = src("migration/platform/BridgeMigrationHandler.kt")
        for (m in listOf("CH_PUBLISH_BUNDLE", "CH_MIGRATION_STATE", "CH_TOMBSTONE_RELEASE")) assertTrue(handler.contains("MigrationContract.$m"), m)
        for (m in listOf("peer_info", "open_peer", "uninstall_self", "free_space", "always_on_info", "open_vpn_settings")) {
            assertTrue(handler.contains("\"$m\""), m)
        }
        assertTrue(handler.contains("BridgeRuntime.isBridgeMode()"))
        val main = src("MainActivity.kt")
        assertTrue(main.substringAfter("if (BridgeRuntime.isBridgeMode()) {").substringBefore("}").contains("BridgeMigrationHandler()"))
        // чужой пакет «Удалить» нельзя: только свой, имя берётся из контекста, не из аргументов
        assertTrue(handler.contains(""""package:" + ctx.packageName"""))
        assertFalse(handler.contains("""call.argument<String>("package")"""))
    }

    @Test
    fun `apk check - the expectations are the build ones, the arguments only choose self or peer, and a bad file is deleted`() {
        val inspector = src("migration/platform/ApkInspector.kt")
        assertTrue(inspector.contains("BuildConfig.PEER_APP_ID to BuildConfig.PEER_CERT_SHA256"))
        assertTrue(inspector.contains("PackageManager.GET_SIGNING_CERTIFICATES"))
        assertTrue(inspector.contains("file.delete()"))
        val platform = src("PlatformSettingsHandler.kt")
        assertTrue(platform.contains("""call.argument<String>("target")"""))
        assertFalse(platform.contains("expect_package"), "ожидаемый пакет и подпись из Dart не принимаются")
        assertFalse(platform.contains("expect_cert"))
    }

    // ------------------------------------------------------------ метка на значке

    @Test
    fun `label - app_label_old is in the default and in all 11 language folders, English by default, native words per language`() {
        // подписи значка из чистовика мастера слов (06.12, ключ app_label_old); ждут «да» владельца — при смене правят и здесь
        val expected = mapOf(
            "values" to "PIXELLNET (old)",
            "values-ru" to "PIXELLNET (старое)",
            "values-kk" to "PIXELLNET (ескі)",
            "values-ky" to "PIXELLNET (эски)",
            "values-uk" to "PIXELLNET (старий)",
            "values-be" to "PIXELLNET (старая)",
            "values-az" to "PIXELLNET (köhnə)",
            "values-hy" to "PIXELLNET (հին)",
            "values-ka" to "PIXELLNET (ძველი)",
            "values-tg" to "PIXELLNET (кӯҳна)",
            "values-tk" to "PIXELLNET (köne)",
            "values-uz" to "PIXELLNET (eski)",
        )
        val re = Regex("""<string name="app_label_old">([^<]*)</string>""")
        for ((d, want) in expected) {
            val f = File(res, "$d/strings.xml")
            assertTrue(f.isFile, "$d/strings.xml")
            val got = re.find(f.readText(Charsets.UTF_8))?.groupValues?.get(1) ?: error("нет app_label_old в $d")
            assertEquals(want, got, d)
            assertTrue(got.startsWith("PIXELLNET (") && got.endsWith(")"), d)
        }
        // у английской и «запасной» системы на значке не должно быть русского слова
        assertFalse(Regex("[А-Яа-яЁё]").containsMatchIn(expected["values"]!!))
    }

    @Test
    fun `label - the Russian label in the resources is the one the CI expects`() {
        val ids = Properties().apply { File(System.getProperty("identities.file")).reader(Charsets.UTF_8).use { load(it) } }
        val ru = Regex("""<string name="app_label_old">([^<]*)</string>""").find(File(res, "values-ru/strings.xml").readText(Charsets.UTF_8))!!.groupValues[1]
        assertEquals(ids.getProperty("bridge.label"), ru)
    }
}
