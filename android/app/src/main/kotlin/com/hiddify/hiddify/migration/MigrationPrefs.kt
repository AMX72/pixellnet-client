package com.hiddify.hiddify.migration

/** Тип значения настройки в белом списке. */
enum class MigrationPrefType { STRING, INTEGER, BOOLEAN, HTTPS_URL }

data class MigrationPrefSpec(val key: String, val type: MigrationPrefType)

/**
 * Белый список настроек (§3.6 проекта переезда). Мост кладёт в пакет только их; новое приложение применяет только их.
 * Список и типы сверяются с Dart по файлу test/fixtures/migration/prefs_whitelist.json.
 */
object MigrationPrefs {
    val whitelist: List<MigrationPrefSpec> = listOf(
        MigrationPrefSpec("region", MigrationPrefType.STRING),
        MigrationPrefSpec("service-mode", MigrationPrefType.STRING),
        MigrationPrefSpec("update_mode", MigrationPrefType.INTEGER),
        MigrationPrefSpec("update_check_hour", MigrationPrefType.INTEGER),
        // 06.12, решение 4 брифа T-027 (§12): как часто обновлять список каналов — человек не должен заметить перемены
        MigrationPrefSpec("profile_refresh_mode", MigrationPrefType.INTEGER),
        MigrationPrefSpec("profile_refresh_hour", MigrationPrefType.INTEGER),
        MigrationPrefSpec("pixellnet.welcome.shown", MigrationPrefType.BOOLEAN),
        MigrationPrefSpec("pixellnet.device.id_hash", MigrationPrefType.STRING),
        MigrationPrefSpec("pixellnet.trial.subscription_url", MigrationPrefType.HTTPS_URL),
        MigrationPrefSpec("pixellnet.trial.expires_at", MigrationPrefType.STRING),
        MigrationPrefSpec("pixellnet.trial.id", MigrationPrefType.STRING),
        MigrationPrefSpec("pixellnet.trial.expired", MigrationPrefType.BOOLEAN),
        MigrationPrefSpec("pixellnet.referral.ref_code", MigrationPrefType.STRING),
        MigrationPrefSpec("pixellnet.referral.bonus_days", MigrationPrefType.INTEGER),
        MigrationPrefSpec("pixellnet.referral.pending", MigrationPrefType.INTEGER),
        MigrationPrefSpec("pixellnet.referral.confirmed", MigrationPrefType.INTEGER),
        MigrationPrefSpec("pixellnet.referral.cached_at", MigrationPrefType.INTEGER),
    )

    /**
     * Что НЕ переносится (§3.6): пути старого пакета, порты, отладка, служебные метки. Для тестов и ревью;
     * в проверке не участвует (всё, чего нет в [whitelist], и так отбрасывается).
     */
    val never: List<String> = listOf(
        "debug_mode", "pixellnet.install_id", "working_dir", "base_dir", "tmp_dir", "grpc_port", "active_config_path",
        "config_options_json", "started_by_user", "mixed-port", "tproxy-port", "redirect-port", "direct-port",
        "clash-api-port", "pixellnet.updater.last_check", "pixellnet.updater.banner_dismissed_until",
        "update_last_installed_at", "update_last_installed_version", "notifications_asked",
        // T-027, Б-1: пароль внутреннего входа ядра (bg/GrpcSecret.kt) лежит в pixellnet_native и никуда не переносится: у моста и нового свои
        "grpc_secret_v1",
    )
    val neverPrefixes: List<String> = listOf("bg_guard_")

    private val byKey: Map<String, MigrationPrefSpec> = whitelist.associateBy { it.key }

    /** Ключ есть в белом списке и значение нужного типа (целые — Long, как после разбора; для ссылок — ещё и правильная ссылка). */
    fun accepts(key: String, value: Any): Boolean {
        val spec = byKey[key] ?: return false
        return when (spec.type) {
            MigrationPrefType.STRING -> value is String
            MigrationPrefType.INTEGER -> value is Long || value is Int
            MigrationPrefType.BOOLEAN -> value is Boolean
            MigrationPrefType.HTTPS_URL -> value is String && MigrationRules.isHttpsUrl(value)
        }
    }

    /** Только разрешённое. Порядок ключей сохраняется. */
    fun filter(prefs: Map<String, Any>): Map<String, Any> {
        val out = LinkedHashMap<String, Any>()
        for ((k, v) in prefs) if (accepts(k, v)) out[k] = v
        return out
    }
}
