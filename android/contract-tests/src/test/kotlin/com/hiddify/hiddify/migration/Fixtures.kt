package com.hiddify.hiddify.migration

import com.google.gson.JsonArray
import com.google.gson.JsonElement
import com.google.gson.JsonNull
import com.google.gson.JsonObject
import com.google.gson.JsonPrimitive
import java.io.File

/** Эталонные файлы договора (test/fixtures/migration) — общие с Dart. */
object Fixtures {
    val dir: File = File(System.getProperty("fixtures.dir") ?: error("нет system property fixtures.dir"))

    fun read(path: String): String = File(dir, path).readText(Charsets.UTF_8)

    fun names(sub: String): List<String> =
        File(dir, sub).listFiles()!!.filter { it.isFile && it.name.endsWith(".json") }.map { it.name }.sorted()

    /** JSON → обычные значения Kotlin; целые — Long (как после разбора пакета). */
    fun toKotlin(e: JsonElement?): Any? = when (e) {
        null, is JsonNull -> null
        is JsonObject -> LinkedHashMap<String, Any?>().also { m -> for ((k, v) in e.entrySet()) m[k] = toKotlin(v) }
        is JsonArray -> e.map { toKotlin(it) }
        is JsonPrimitive -> when {
            e.isBoolean -> e.asBoolean
            e.isNumber -> e.asString.toLong()
            else -> e.asString
        }
        else -> error("неожиданный элемент")
    }

    /** Int → Long, чтобы сравнивать ответ диспетчера (Int) с JSON (Long). */
    fun norm(v: Any?): Any? = when (v) {
        is Int -> v.toLong()
        is Map<*, *> -> LinkedHashMap<Any?, Any?>().also { m -> for ((k, x) in v) m[k] = norm(x) }
        is List<*> -> v.map { norm(it) }
        else -> v
    }
}
