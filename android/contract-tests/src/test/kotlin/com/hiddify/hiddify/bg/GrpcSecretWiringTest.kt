package com.hiddify.hiddify.bg

import com.hiddify.hiddify.bg.policy.Src
import com.hiddify.hiddify.migration.MigrationPrefs
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File

/**
 * T-027, Б-1, шаг 2: ворота по тексту для склейки пароля внутреннего входа ядра с платформенным Kotlin
 * (BoxService, MethodHandler, GrpcProvider, пароль в хранилище). Платформенный Kotlin без Android SDK не собрать — читаем
 * исходники как текст (Src.code — без строк-комментариев); логика пароля — в GrpcSecretTest; сторона Dart — test/hiddifycore/
 * core_auth_test.dart; настоящая проверка — на телефоне (шаг 4 брифа Б-1: вызов без пароля — отказ, с паролем всё работает).
 *
 * Что здесь охраняется: ядро Android без пароля не поднимается (`Setup` вернёт ошибку), поэтому достаточно ОДНОГО места, где
 * `secret=""` вернулся, чтобы связь не запускалась; а значение пароля, попавшее в журнал, снова открыло бы вход чужим программам.
 */
class GrpcSecretWiringTest {
    private val kotlinDir = File(System.getProperty("kotlin.dir"))

    /** Символ двойной кавычки — для регулярных выражений в сырых строках. */
    private val Q = "\""

    /** Все исходники приложения (без комментариев) — чтобы «N из N» считалось по всему дереву, а не по трём файлам. */
    private val allCode: Map<String, String> = kotlinDir.walkTopDown()
        .filter { it.isFile && it.extension == "kt" }
        .associate { it.relativeTo(kotlinDir).invariantSeparatorsPath to Src.code(it.relativeTo(kotlinDir).invariantSeparatorsPath) }

    private val box = Src.code("bg/BoxService.kt")
    private val handler = Src.code("MethodHandler.kt")
    private val provider = Src.code("utils/GrpcProvider.kt")

    private fun count(text: String, pattern: String) = Regex(pattern).findAll(text).count()

    // --- пароль ядру: «N из N» ---------------------------------------------------------------------------------------------

    @Test
    fun `no place gives the core an empty or literal secret`() {
        for ((file, code) in allCode) {
            assertFalse(Regex("""\.secret\s*=\s*[$Q][$Q]""").containsMatchIn(code), "$file: ядру передан пустой пароль (secret=пустая строка)")
            assertFalse(Regex("""\.secret\s*=\s*[$Q][^$Q]""").containsMatchIn(code), "$file: ядру передан пароль-литерал")
        }
    }

    @Test
    fun `every Mobile setup call hands the core the secret - N of N over the whole tree`() {
        val setups = allCode.filter { (_, c) -> c.contains("Mobile.setup(") }
        // сейчас их два (служба и обработчик канала): новый третий вызов без пароля ядро не запустит — тест заставит назвать его здесь
        assertEquals(setOf("bg/BoxService.kt", "MethodHandler.kt"), setups.keys, "вызовы Mobile.setup( изменились: проверь, что у каждого есть пароль")
        for ((file, code) in setups) {
            val calls = count(code, """Mobile\.setup\(""")
            val options = count(code, """SetupOptions\(\)""")
            val secrets = count(code, """\bit\.secret\s*=\s*""")
            assertEquals(calls, options, "$file: у каждого Mobile.setup( свой SetupOptions()")
            assertEquals(options, secrets, "$file: у каждого SetupOptions() задан пароль (it.secret = …)")
        }
        // и откуда пароль: только из GrpcSecret.get() (в службе — через локальную переменную, получаемую до цикла повторов)
        assertTrue(Regex("""it\.secret = GrpcSecret\.get\(\)""").containsMatchIn(handler), "MethodHandler: it.secret = GrpcSecret.get()")
        assertTrue(Regex("""it\.secret = grpcSecret\b""").containsMatchIn(box), "BoxService: it.secret = grpcSecret")
        assertTrue(Regex("""val grpcSecret = try \{\s*GrpcSecret\.get\(\)""").containsMatchIn(box), "grpcSecret берётся из GrpcSecret.get()")
    }

    @Test
    fun `the service takes the secret before the retry loop and does not start the core without it`() {
        val start = Src.between("bg/BoxService.kt", "private suspend fun startService() {", "fun serviceReload()")
        val take = start.indexOf("val grpcSecret = try {")
        val loop = start.indexOf("for (attempt in 1..5)")
        assertTrue(take in 0 until loop, "пароль берётся до цикла повторов Mobile.setup")
        val failure = start.substring(take, loop).substringAfter("catch (e: Exception) {").substringBefore("var setupError")
        assertTrue(failure.contains("""stopAndAlert(Alert.CreateService, "grpc secret unavailable")"""), failure)
        assertTrue(failure.contains("return"), "нет пароля — службу не поднимаем")
        // в сообщении ни переменной, ни исключения: значения там и быть не может, но и текст исключения не уходит окну
        assertFalse(failure.contains("e.message") || failure.contains("\$e") || failure.contains("grpcSecret"), failure)
        // и пароль не берётся нигде в обход (например, из Settings)
        assertEquals(1, count(box, """GrpcSecret\.get\(\)"""), "в службе одно место, где берётся пароль")
    }

    @Test
    fun `Setup of the channel answers the window on failure - kotlin error() no longer swallows it`() {
        val setupBranch = handler.substringAfter("Trigger.Setup.method -> {").substringBefore("Trigger.Start.method -> {")
        // T-027, Б-1, Н-1: работа и ответ разделены — ChannelOutcome.of("setup_failed") { … }.deliverOnMain(result);
        // что ровно один ответ и на главном потоке, держит MethodHandlerReplyTest, а поведение — ChannelReplyTest
        assertTrue(setupBranch.contains("""ChannelOutcome.of("setup_failed") {"""), setupBranch)
        assertTrue(setupBranch.contains("}.deliverOnMain(result)"), setupBranch)
        // kotlin.error(it) бросал исключение, которое глотал внешний runCatching: окно висело на invokeMethod("setup")
        assertFalse(Regex("""(?<![.\w])error\(it\)""").containsMatchIn(handler), "голый error(it) вернулся")
        assertFalse(Regex("""\brunCatching\b""").containsMatchIn(handler), "runCatching в обработчике канала глотает сбой до ответа")
        // текст ошибки ядра окну идёт как есть, из исключения; в самом обработчике он ничем не дополняется
        assertFalse(setupBranch.contains("it.message"), "текст ошибки собирает ChannelOutcome, обработчик его не трогает")
    }

    // --- get_grpc_secret ------------------------------------------------------------------------------------------------

    @Test
    fun `get_grpc_secret is one branch of the channel, same name as Dart, and always answers on the main thread`() {
        assertTrue(handler.contains("GetGrpcSecret(GrpcSecretNames.METHOD),"), "Trigger.GetGrpcSecret(GrpcSecretNames.METHOD)")
        assertEquals("get_grpc_secret", GrpcSecretNames.METHOD)
        assertEquals(1, count(handler, """Trigger\.GetGrpcSecret\.method ->"""), "одна ветка")
        val branch = handler.substringAfter("Trigger.GetGrpcSecret.method -> {").substringBefore("else -> result.notImplemented()")
        // чтение пароля — вне главного потока (диск), ответ — на главном, и в обеих ветках
        assertTrue(branch.contains("GlobalScope.launch(Dispatchers.IO)"), branch)
        val answer = branch.substringAfter("withContext(Dispatchers.Main) {")
        assertTrue(branch.indexOf("GrpcSecret.get()") < branch.indexOf("withContext(Dispatchers.Main) {"), "чтение раньше ответа")
        assertTrue(answer.contains("result.success(secret)"), answer)
        assertTrue(answer.contains("""result.error("grpc_secret_unavailable", null, null)"""), "ошибка без текста и без подробностей")
        assertEquals(1, count(branch, """result\.success\("""), "ровно один успешный ответ")
        assertEquals(1, count(branch, """result\.error\("""), "ровно один ответ-ошибка")
        // нет Log. ни одной строки: значение не должно попасть в журнал, а в ветке без значения журнал не нужен
        assertFalse(branch.contains("Log."), "в ветке get_grpc_secret не должно быть Log.")
        assertFalse(branch.contains("printStackTrace") || branch.contains("println"), branch)
    }

    // --- клиент службы к ядру ----------------------------------------------------------------------------------------------

    @Test
    fun `the service client of the core sends the secret on every request`() {
        assertEquals(1, count(provider, """\.addInterceptor\("""), "один перехватчик OkHttp")
        val interceptor = provider.substringAfter(".addInterceptor(").substringBefore("val grpcClient")
        assertTrue(interceptor.contains("GrpcSecretNames.HEADER"), "заголовок — общая константа")
        assertTrue(interceptor.contains("GrpcSecret.get()"), "пароль читается ВНУТРИ перехватчика, на каждом запросе")
        assertTrue(interceptor.contains("chain.proceed("), interceptor)
        assertTrue(interceptor.contains(".header(GrpcSecretNames.HEADER, secret)"), "заголовок ставится (одно значение), а не добавляется")
        assertFalse(interceptor.contains(".addHeader("), "addHeader дал бы второе значение: ядро принимает ровно одно")
        // не успели ли прочитать пароль раньше, при создании объекта (служба могла поднять объект до создания пароля)
        val beforeInterceptor = provider.substringBefore(".addInterceptor(")
        assertFalse(beforeInterceptor.contains("GrpcSecret.get()"), "пароль не читается при инициализации объекта")
        // нет пароля — IOException с фиксированным текстом, а не необработанное исключение в потоке OkHttp
        assertTrue(interceptor.contains("""throw IOException("grpc secret unavailable")"""), interceptor)
        // и других клиентов к ядру в Kotlin нет: GrpcClient создаётся один раз
        assertEquals(1, allCode.values.sumOf { count(it, """GrpcClient\.Builder\(\)""") }, "второй клиент ядра в Kotlin — ему нужен пароль")
    }

    // --- хранение и журнал --------------------------------------------------------------------------------------------------

    @Test
    fun `the secret lives in pixellnet_native, is written with commit, and is never carried to the new app`() {
        val platform = Src.code("bg/GrpcSecretPlatform.kt")
        assertTrue(platform.contains("GrpcSecretNames.PREF_KEY"), platform)
        assertTrue(platform.contains(".commit()"), "запись синхронная")
        assertFalse(platform.contains(".apply()"), "apply() вернулся бы раньше записи на диск")
        assertTrue(platform.contains("getSharedPreferences(BridgeFiles.PREFS_NAME, Context.MODE_PRIVATE)"), "pixellnet_native, не FlutterSharedPreferences")
        assertFalse(platform.contains("FlutterSharedPreferences"))
        assertEquals("pixellnet_native", com.hiddify.hiddify.migration.BridgeFiles.PREFS_NAME)
        // ни в белом списке переноса, ни под каким видом не принимается; в списке «не переносим» — есть
        assertFalse(MigrationPrefs.whitelist.any { it.key == GrpcSecretNames.PREF_KEY })
        assertFalse(MigrationPrefs.accepts(GrpcSecretNames.PREF_KEY, "0".repeat(64)))
        assertTrue(MigrationPrefs.never.contains(GrpcSecretNames.PREF_KEY), "grpc_secret_v1 — в MigrationPrefs.never")
        assertEquals(1, MigrationPrefs.never.count { it == GrpcSecretNames.PREF_KEY })
        // пароль не в Settings (FlutterSharedPreferences): их читает окно и пакет переноса
        assertFalse(Src.code("Settings.kt").contains(GrpcSecretNames.PREF_KEY))
        assertFalse(Src.code("constant/SettingsKey.kt").contains("grpc_secret"))
    }

    @Test
    fun `the secret is in no log line and in no alert text`() {
        for ((file, code) in allCode) {
            for (line in code.lines()) {
                if (!Regex("""\bLog\.[a-z]\(""").containsMatchIn(line) && !line.contains("println(") && !line.contains("printStackTrace")) continue
                assertFalse(
                    line.contains("GrpcSecret") || line.contains("grpcSecret") || line.contains(".secret") || line.contains("it.secret"),
                    "$file: значение пароля в журнале: ${line.trim()}",
                )
            }
        }
        // в службе единственное упоминание — сообщение о том, что пароля нет, без значения
        assertTrue(box.lines().filter { it.contains("grpc secret") }.all { it.contains("\"grpc secret unavailable\"") })
    }

    @Test
    fun `the secret code is pure Kotlin that the tests compile, and the platform part is separate`() {
        val pure = Src.raw("bg/GrpcSecret.kt")
        assertFalse(pure.contains("import android."), "GrpcSecret.kt — чистый Kotlin (его компилируют contract-tests)")
        assertFalse(pure.contains("Log."), "в чистой части журнала нет")
        val platform = Src.raw("bg/GrpcSecretPlatform.kt")
        assertTrue(platform.contains("object GrpcSecret {") && platform.contains("fun get(): String = store.get()"))
    }

    // --- общие имена с Dart --------------------------------------------------------------------------------------------------

    @Test
    fun `the header, the method and the length match the Dart side`() {
        val dart = File(System.getProperty("core.auth.dart")).readText(Charsets.UTF_8).replace("\r\n", "\n")
        assertTrue(dart.contains("const coreSecretHeader = '${GrpcSecretNames.HEADER}';"), "заголовок в Dart")
        assertTrue(dart.contains("const coreSecretMethod = '${GrpcSecretNames.METHOD}';"), "имя метода канала в Dart")
        assertTrue(dart.contains("const coreSecretLength = ${GrpcSecretNames.LENGTH};"), "длина пароля в Dart")
    }
}
