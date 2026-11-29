package com.hiddify.hiddify.migration

import java.security.MessageDigest

/**
 * Правила проверки значений. Выражения те же, что в Dart (`MigrationRules` в migration_bundle.dart);
 * общие эталоны — test/fixtures/migration.
 */
object MigrationRules {
    /** Только https, без `user:pass@`, хост из ASCII, дальше — печатные ASCII без пробелов. IPv6-адреса в скобках не принимаются. */
    val httpsUrl = Regex(
        """^https://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::[0-9]{1,5})?(?:[/?#][\x21-\x7E]*)?$""",
        RegexOption.IGNORE_CASE,
    )
    val packageName = Regex("""^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+$""")
    val version = Regex("""^[0-9A-Za-z][0-9A-Za-z.+_-]{0,63}$""")
    val installId = Regex("""^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$""")
    val hwId = Regex("""^[0-9a-f]{64}$""")
    val prefKey = Regex("""^[A-Za-z0-9._-]{1,100}$""")

    val perAppModes: Set<String> = setOf("off", "include", "exclude")

    // matchEntire: строка целиком (в Java `$` иначе сработал бы перед завершающим переводом строки).
    fun isHttpsUrl(s: String): Boolean = s.length <= MigrationLimits.MAX_URL && httpsUrl.matchEntire(s) != null
    fun isPackageName(s: String): Boolean = s.length <= MigrationLimits.MAX_PACKAGE_NAME && packageName.matchEntire(s) != null
    fun isVersion(s: String): Boolean = s.length <= MigrationLimits.MAX_VERSION && version.matchEntire(s) != null
    fun isInstallId(s: String): Boolean = installId.matchEntire(s) != null
    fun isHwId(s: String): Boolean = hwId.matchEntire(s) != null
    fun isPrefKey(s: String): Boolean = prefKey.matchEntire(s) != null
}

object MigrationDigest {
    private const val HEX = "0123456789abcdef"

    fun sha256Hex(bytes: ByteArray): String {
        val d = MessageDigest.getInstance("SHA-256").digest(bytes)
        val sb = StringBuilder(d.size * 2)
        for (b in d) {
            val v = b.toInt() and 0xff
            sb.append(HEX[v ushr 4]).append(HEX[v and 0x0f])
        }
        return sb.toString()
    }
}

/**
 * `hw_id` — SHA-256 (hex, строчные) от ANDROID_ID, ровно как `TrialService._hwIdHash` в Dart.
 * Пустой или отсутствующий — null; непустой не обрезается. Нужен мосту, когда Flutter не запущен (провайдер собирает минимум сам).
 */
object MigrationHwId {
    fun fromAndroidId(raw: String?): String? {
        if (raw == null || raw.trim().isEmpty()) return null
        return MigrationDigest.sha256Hex(raw.toByteArray(Charsets.UTF_8))
    }
}
