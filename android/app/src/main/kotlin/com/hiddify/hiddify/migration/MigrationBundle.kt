package com.hiddify.hiddify.migration

import com.google.gson.JsonArray
import com.google.gson.JsonElement
import com.google.gson.JsonNull
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.google.gson.JsonPrimitive
import com.google.gson.Strictness
import com.google.gson.stream.JsonReader
import com.google.gson.stream.JsonToken
import com.google.gson.stream.MalformedJsonException
import java.io.StringReader

/**
 * Пакет передачи, схема 1 (docs/kontrakt-perenosa.md, раздел 3). Зеркало Dart: lib/features/migration/migration_bundle.dart.
 *
 * Разбор СТРОГИЙ: любое отклонение — [MigrationBundleException] с кодом из [MigrationErrors], пакет отвергается целиком.
 * Каноническая запись ([toJsonString]) одинакова байт в байт у Kotlin и Dart и у независимого генератора эталонов.
 *
 * Секретность: ссылки подписки и install_id — секреты. Ни toString, ни текст исключения значений не содержат.
 */
class MigrationBundleException(val code: String, val field: String = "") :
    Exception(if (field.isEmpty()) code else "$code at $field")

data class MigrationBridgeInfo(val `package`: String, val version: String)

data class MigrationProfile(val name: String, val url: String, val active: Boolean) {
    override fun toString(): String = "MigrationProfile(active=$active)" // имя и ссылка — не в журнал
}

/** Блок identity (С-07, С-08). Любое из двух значений может быть null («не известно мосту»). */
data class MigrationIdentity(val installId: String?, val hwId: String?) {
    override fun toString(): String = "MigrationIdentity(installId=${installId != null}, hwId=${hwId != null})"
}

data class MigrationPerApp(val mode: String, val include: List<String>, val exclude: List<String>)

class MigrationBundle(
    val bridge: MigrationBridgeInfo,
    val profiles: List<MigrationProfile>,
    val identity: MigrationIdentity,
    /** Все настройки, пришедшие в пакете (значения: String, Long, Boolean), ключи по возрастанию. Применять — только через [allowedPrefs]. */
    val prefs: Map<String, Any> = emptyMap(),
    val perApp: MigrationPerApp? = null,
    val skippedLocalProfiles: Long = 0,
) {
    val schema: Int get() = MigrationContract.SCHEMA

    /** Есть ли что переносить: хотя бы один профиль или известный install_id. */
    val hasContent: Boolean get() = profiles.isNotEmpty() || identity.installId != null

    /** Настройки из белого списка нужного типа. */
    fun allowedPrefs(): Map<String, Any> = MigrationPrefs.filter(prefs)

    /** Каноническая запись: порядок полей — как в схеме, prefs по возрастанию ключей, значения по умолчанию написаны явно. */
    fun toJson(): Map<String, Any?> {
        val out = LinkedHashMap<String, Any?>()
        out["schema"] = schema
        out["bridge"] = linkedMapOf<String, Any?>("package" to bridge.`package`, "version" to bridge.version)
        out["profiles"] = profiles.map { linkedMapOf<String, Any?>("name" to it.name, "url" to it.url, "active" to it.active) }
        out["identity"] = linkedMapOf<String, Any?>("install_id" to identity.installId, "hw_id" to identity.hwId)
        val sorted = LinkedHashMap<String, Any?>()
        for (k in prefs.keys.sorted()) sorted[k] = prefs[k]
        out["prefs"] = sorted
        out["per_app"] = perApp?.let {
            linkedMapOf<String, Any?>("mode" to it.mode, "include" to it.include, "exclude" to it.exclude)
        }
        out["skipped"] = linkedMapOf<String, Any?>("local_profiles" to skippedLocalProfiles)
        return out
    }

    fun toJsonString(): String = CanonicalJson.write(toJson())

    override fun equals(other: Any?): Boolean = other is MigrationBundle && other.toJsonString() == toJsonString()

    override fun hashCode(): Int = toJsonString().hashCode()

    /** Без значений: ссылки и идентификаторы в журнал не попадают. */
    override fun toString(): String =
        "MigrationBundle(schema=$schema, profiles=${profiles.size}, installId=${identity.installId != null}, " +
            "hwId=${identity.hwId != null}, prefs=${prefs.size}, perApp=${perApp != null})"

    companion object {
        private val INT_TEXT = Regex("-?[0-9]+")

        private fun ex(code: String, field: String = ""): MigrationBundleException = MigrationBundleException(code, field)

        /**
         * Строгий разбор. [expectedBridgePackage] — пакет моста, проверенный системой (для нового приложения — BuildConfig.PEER_APP_ID,
         * для самого моста — свой applicationId): если в пакете другой — BAD_BRIDGE.
         */
        fun parse(text: String, expectedBridgePackage: String? = null): MigrationBundle {
            if (text.length > MigrationLimits.MAX_BUNDLE_CHARS) throw ex(MigrationErrors.TOO_LARGE)
            if (text.startsWith("﻿")) throw ex(MigrationErrors.BAD_JSON, "bom")
            val root: JsonElement = try {
                readStrict(text)
            } catch (e: Exception) {
                throw ex(MigrationErrors.BAD_JSON)
            } catch (e: StackOverflowError) {
                throw ex(MigrationErrors.BAD_JSON)
            }
            if (root !is JsonObject) throw ex(MigrationErrors.BAD_JSON, "root")

            // 1. schema — первым и без заглядывания дальше: у будущей схемы другая форма.
            val schema = root.get("schema").asLongOrNull() ?: throw ex(MigrationErrors.BAD_SCHEMA, "schema")
            if (schema != MigrationContract.SCHEMA.toLong()) throw ex(MigrationErrors.UNSUPPORTED_SCHEMA, "schema")

            val bridge = parseBridge(root.get("bridge"), expectedBridgePackage)
            val profiles = parseProfiles(root.get("profiles"))
            val identity = parseIdentity(root.get("identity"))
            val prefs = parsePrefs(root.get("prefs"))
            val perApp = parsePerApp(root.get("per_app"))
            val skipped = parseSkipped(root.get("skipped"))
            return MigrationBundle(bridge, profiles, identity, prefs, perApp, skipped)
        }

        /** Строгий режим Gson (без комментариев, одинарных кавычек, NaN, хвостовых запятых) и ровно один документ. */
        private fun readStrict(text: String): JsonElement {
            val reader = JsonReader(StringReader(text))
            reader.strictness = Strictness.STRICT
            val element = JsonParser.parseReader(reader)
            if (reader.peek() != JsonToken.END_DOCUMENT) throw MalformedJsonException("trailing data")
            return element
        }

        // ------------------------------------------------------------ вспомогательное

        private fun JsonElement?.asStringOrNull(): String? =
            if (this is JsonPrimitive && isString) asString else null

        private fun JsonElement?.asBooleanOrNull(): Boolean? =
            if (this is JsonPrimitive && isBoolean) asBoolean else null

        /** Целое со знаком 64 бита, записанное цифрами без точки и порядка (как `int` в Dart). */
        private fun JsonElement?.asLongOrNull(): Long? {
            if (this !is JsonPrimitive || !isNumber) return null
            val t = asString
            return if (INT_TEXT.matches(t)) t.toLongOrNull() else null
        }

        /** Поле не задано или `null` — одно и то же. */
        private fun JsonElement?.isAbsent(): Boolean = this == null || this is JsonNull

        // ------------------------------------------------------------ части

        private fun parseBridge(raw: JsonElement?, expectedPackage: String?): MigrationBridgeInfo {
            if (raw !is JsonObject) throw ex(MigrationErrors.BAD_BRIDGE, "bridge")
            val pkg = raw.get("package").asStringOrNull()
            val ver = raw.get("version").asStringOrNull()
            if (pkg == null || !MigrationRules.isPackageName(pkg)) throw ex(MigrationErrors.BAD_BRIDGE, "bridge.package")
            if (ver == null || !MigrationRules.isVersion(ver)) throw ex(MigrationErrors.BAD_BRIDGE, "bridge.version")
            if (expectedPackage != null && pkg != expectedPackage) throw ex(MigrationErrors.BAD_BRIDGE, "bridge.package")
            return MigrationBridgeInfo(pkg, ver)
        }

        private fun parseProfiles(raw: JsonElement?): List<MigrationProfile> {
            if (raw !is JsonArray) throw ex(MigrationErrors.BAD_PROFILES, "profiles")
            if (raw.size() > MigrationLimits.MAX_PROFILES) throw ex(MigrationErrors.TOO_MANY_PROFILES, "profiles")
            val out = ArrayList<MigrationProfile>(raw.size())
            var active = 0
            for ((i, e) in raw.withIndex()) {
                if (e !is JsonObject) throw ex(MigrationErrors.BAD_PROFILES, "profiles.$i")
                val name = e.get("name").asStringOrNull()
                val act = e.get("active").asBooleanOrNull()
                val urlElement = e.get("url")
                if (name == null || name.length > MigrationLimits.MAX_PROFILE_NAME) throw ex(MigrationErrors.BAD_PROFILES, "profiles.$i.name")
                if (act == null) throw ex(MigrationErrors.BAD_PROFILES, "profiles.$i.active")
                val url = urlElement.asStringOrNull() ?: throw ex(MigrationErrors.BAD_PROFILES, "profiles.$i.url")
                if (!MigrationRules.isHttpsUrl(url)) throw ex(MigrationErrors.BAD_PROFILE_URL, "profiles.$i.url")
                if (act) active++
                out.add(MigrationProfile(name, url, act))
            }
            if (active > 1) throw ex(MigrationErrors.MULTIPLE_ACTIVE, "profiles")
            return out
        }

        private fun parseIdentity(raw: JsonElement?): MigrationIdentity {
            if (raw !is JsonObject) throw ex(MigrationErrors.BAD_IDENTITY, "identity")
            fun pick(key: String, ok: (String) -> Boolean): String? {
                if (!raw.has(key)) throw ex(MigrationErrors.BAD_IDENTITY, "identity.$key")
                val v = raw.get(key)
                if (v is JsonNull) return null
                val s = v.asStringOrNull()
                if (s == null || !ok(s)) throw ex(MigrationErrors.BAD_IDENTITY, "identity.$key")
                return s
            }
            return MigrationIdentity(pick("install_id", MigrationRules::isInstallId), pick("hw_id", MigrationRules::isHwId))
        }

        private fun parsePrefs(raw: JsonElement?): Map<String, Any> {
            if (raw.isAbsent()) return emptyMap()
            if (raw !is JsonObject) throw ex(MigrationErrors.BAD_PREFS, "prefs")
            if (raw.size() > MigrationLimits.MAX_PREFS) throw ex(MigrationErrors.BAD_PREFS, "prefs")
            val keys = raw.keySet().toList()
            for (k in keys) {
                if (!MigrationRules.isPrefKey(k) || k.startsWith("flutter.")) throw ex(MigrationErrors.BAD_PREFS, "prefs.<key>")
            }
            val out = LinkedHashMap<String, Any>()
            for (k in keys.sorted()) {
                val v = raw.get(k)
                val value: Any? = v.asStringOrNull()?.takeIf { it.length <= MigrationLimits.MAX_PREF_STRING }
                    ?: v.asLongOrNull()
                    ?: v.asBooleanOrNull()
                out[k] = value ?: throw ex(MigrationErrors.BAD_PREFS, "prefs.$k")
            }
            return out
        }

        private fun parsePackages(raw: JsonElement?, field: String): List<String> {
            if (raw.isAbsent()) return emptyList()
            if (raw !is JsonArray || raw.size() > MigrationLimits.MAX_PACKAGE_LIST) throw ex(MigrationErrors.BAD_PER_APP, field)
            val out = ArrayList<String>(raw.size())
            for (e in raw) {
                val s = e.asStringOrNull()
                if (s == null || !MigrationRules.isPackageName(s)) throw ex(MigrationErrors.BAD_PER_APP, field)
                out.add(s)
            }
            return out
        }

        private fun parsePerApp(raw: JsonElement?): MigrationPerApp? {
            if (raw.isAbsent()) return null
            if (raw !is JsonObject) throw ex(MigrationErrors.BAD_PER_APP, "per_app")
            val mode = raw.get("mode").asStringOrNull()
            if (mode == null || mode !in MigrationRules.perAppModes) throw ex(MigrationErrors.BAD_PER_APP, "per_app.mode")
            return MigrationPerApp(
                mode,
                parsePackages(raw.get("include"), "per_app.include"),
                parsePackages(raw.get("exclude"), "per_app.exclude"),
            )
        }

        private fun parseSkipped(raw: JsonElement?): Long {
            if (raw.isAbsent()) return 0
            if (raw !is JsonObject) throw ex(MigrationErrors.BAD_SKIPPED, "skipped")
            val v = raw.get("local_profiles")
            if (v.isAbsent()) return 0 // нет поля и null — одно и то же: 0
            val n = v.asLongOrNull()
            if (n == null || n < 0) throw ex(MigrationErrors.BAD_SKIPPED, "skipped.local_profiles")
            return n
        }
    }
}
