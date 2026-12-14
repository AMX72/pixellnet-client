package com.hiddify.hiddify.bg

import com.hiddify.hiddify.bg.policy.Src
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * T-027, Б-1, находка Н-1 (мелочи ревью): проводка ответов окну в `MethodHandler.kt`. Платформенный Kotlin без Android SDK не собрать,
 * поэтому исходник читается как текст (Src.code — без строк-комментариев); поведение самих ответов — `policy/ChannelReplyTest`.
 *
 * Что охраняется: любой сбой работы (разбор аргументов, `Mobile.setup`, `startService()`) доходит до окна ошибкой — иначе окно висит на
 * `invokeMethod`; ответ ровно один и на главном потоке; голых `result.success(…)` / `result.error(…)` / `error(it)` в ветках нет.
 */
class MethodHandlerReplyTest {
    private val handler = Src.code("MethodHandler.kt")

    private fun count(text: String, pattern: String) = Regex(pattern).findAll(text).count()

    /** Ветка канала: от её заголовка до заголовка следующей (в коде без комментариев закомментированный Restart не виден). */
    private fun branch(name: String): String =
        handler.substringAfter("Trigger.$name.method -> {").substringBefore("Trigger.")

    /** Ветка → код ошибки, которым она отвечает окну. */
    private val branches = linkedMapOf(
        "AddGrpcClientPublicKey" to "add_grpc_client_public_key_failed",
        "GetGrpcServerPublicKey" to "get_grpc_server_public_key_failed",
        "Setup" to "setup_failed",
        "Start" to "start_failed",
        "Stop" to "stop_failed",
    )

    @Test
    fun `no runCatching is left in the channel handler - it swallowed a failure before the answer`() {
        assertEquals(0, count(handler, """\brunCatching\b"""), "runCatching в MethodHandler: сбой до ответа глотается, окно ждёт вечно")
        assertFalse(Regex("""(?<![.\w])error\(it\)""").containsMatchIn(handler), "голый error(it) — это kotlin.error(), он бросает исключение")
    }

    @Test
    fun `each of the five branches does its work in ChannelOutcome-of and answers once through deliverOnMain`() {
        for ((name, code) in branches) {
            val b = branch(name)
            assertEquals(1, count(b, Regex.escape("""ChannelOutcome.of("$code")""") + """\s*\{"""), "$name: ровно одна работа в ChannelOutcome.of(\"$code\") { … }")
            assertEquals(1, count(b, """\}\.deliverOnMain\(result\)"""), "$name: ровно один ответ — }.deliverOnMain(result)")
            assertTrue(b.indexOf("ChannelOutcome.of(") < b.indexOf(".deliverOnMain("), "$name: сначала работа, потом ответ")
            // никаких других путей ответа: ни прямых, ни через receiver `runCatching`
            assertFalse(b.contains("result.success(") || b.contains("result.error(") || b.contains("result.notImplemented("), "$name: прямой ответ мимо ChannelOutcome")
            assertFalse(Regex("""(?<![.\w])(success|error)\(""").containsMatchIn(b), "$name: голый success(/error( внутри ветки")
        }
    }

    @Test
    fun `N of N - every ChannelOutcome-of and every deliverOnMain in the file belongs to those five branches`() {
        assertEquals(branches.size, count(handler, """ChannelOutcome\.of\("""), "ChannelOutcome.of( во всём файле")
        assertEquals(branches.size, count(handler, """\}\.deliverOnMain\(result\)"""), "}.deliverOnMain(result) во всём файле")
        assertEquals(1, count(handler, """fun ChannelOutcome\.deliverOnMain\("""), "определение — одно")
        assertEquals(1, count(handler, """\bdeliverTo\("""), "ответ окну уходит из одного места")
        // коды ошибок разные: по коду окно (и журнал) отличают, какой вызов не удался
        assertEquals(branches.size, branches.values.toSet().size)
    }

    @Test
    fun `the answer goes out on the main thread, once, and a failed send does not crash the app`() {
        val deliver = handler.substringAfter("private suspend fun ChannelOutcome.deliverOnMain(result: MethodChannel.Result) {")
        assertTrue(deliver.contains("withContext(Dispatchers.Main) {"), deliver)
        assertEquals(1, count(deliver, """deliverTo\(result\.asSink\(\)\)"""), "один вызов deliverTo")
        // сбой самой отправки (окна уже нет) не роняет приложение, а в журнал уходит только имя класса
        assertTrue(deliver.contains("catch (e: Exception)"), deliver)
        val log = deliver.substringAfter("catch (e: Exception) {")
        assertTrue(log.contains("e.javaClass.simpleName"), log)
        assertFalse(log.contains("e.message") || log.contains("\$e") || log.contains("e.toString"), "в журнал — без текста исключения")
    }

    @Test
    fun `the adapter passes success and error to the real Result unchanged`() {
        val adapter = handler.substringAfter("private fun MethodChannel.Result.asSink(): ReplySink {").substringBefore("private suspend fun")
        assertTrue(adapter.contains("override fun success(value: Any?) {"), adapter)
        assertTrue(adapter.contains("result.success(value)"), adapter)
        assertTrue(adapter.contains("override fun error(code: String, message: String?, details: Any?) {"), adapter)
        assertTrue(adapter.contains("result.error(code, message, details)"), adapter)
        assertEquals(1, count(adapter, """result\.success\("""))
        assertEquals(1, count(adapter, """result\.error\("""))
    }

    @Test
    fun `Setup and the key branches work off the main thread, Start and Stop on the activity scope, and Mobile setup sits inside the one answered block`() {
        for (name in listOf("AddGrpcClientPublicKey", "GetGrpcServerPublicKey", "Setup")) {
            assertTrue(branch(name).contains("GlobalScope.launch {"), "$name: тяжёлая работа не на главном потоке")
        }
        for (name in listOf("Start", "Stop")) {
            assertTrue(branch(name).contains("scope.launch {"), "$name: на области действия окна")
        }
        val setup = branch("Setup")
        val work = setup.substringAfter("""ChannelOutcome.of("setup_failed") {""").substringBefore("}.deliverOnMain(result)")
        // и разбор аргументов, и ядро, и перенаправление stderr — внутри одной работы: любой сбой — один ответ-ошибка
        for (step in listOf("args[\"baseDir\"] as String", "args[\"mode\"] as Int", "Mobile.setup(", "it.secret = GrpcSecret.get()", "Libbox.redirectStderr(")) {
            assertTrue(work.contains(step), "Setup: «$step» вне ChannelOutcome.of")
        }
        assertEquals(1, count(setup, """Mobile\.setup\("""), "Mobile.setup( в ветке один раз")
        // у Start сбой startService() — тоже внутри
        assertTrue(branch("Start").substringAfter("""ChannelOutcome.of("start_failed") {""").substringBefore("}.deliverOnMain(result)").contains("mainActivity.startService(ServiceSource.DART_START)"))
        assertTrue(branch("Stop").substringAfter("""ChannelOutcome.of("stop_failed") {""").substringBefore("}.deliverOnMain(result)").contains("BoxService.stop(ServiceSource.DART_STOP)"))
    }

    @Test
    fun `get_grpc_secret and link_state keep answering directly - they have no work that can fail before the answer`() {
        val link = branch("LinkState")
        assertTrue(link.contains("result.success(true)"), link)
        assertFalse(link.contains("ChannelOutcome"), link)
        // get_grpc_secret: ветка и её ворота — в GrpcSecretWiringTest (ответ на главном потоке в обеих ветках)
        assertTrue(handler.contains("Trigger.GetGrpcSecret.method -> {"))
    }
}
