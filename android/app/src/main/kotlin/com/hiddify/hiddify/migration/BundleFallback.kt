package com.hiddify.hiddify.migration

// T-027, шаг 3 (А2.7) — запасной слой пакета передачи.
//
// Провайдер может ответить, когда Flutter не запускался (процесс моста поднят только ради вызова нового приложения,
// например после обновления до 0.1.106, пока человек не открыл приложение): `bundle.json` ещё нет. Тогда провайдер
// собирает минимум прямо из `FlutterSharedPreferences` (проект переезда, 3.5): пробная ссылка, `install_id`, настройки
// из белого списка, раздельное подключение. Профили из базы (drift) здесь НЕ читаются — это делает Dart моста при первом запуске.
// Результат обязан пройти `MigrationBundle.parse` (и проходит: собирается той же моделью).

object BundleFallback {
    /** Ключи Flutter в `FlutterSharedPreferences` начинаются с этого (`flutter.region`). Ключи пакета — без него. */
    const val FLUTTER_PREFIX = "flutter."

    /** Имя профиля пробной подписки в запасном слое (настоящее имя лежит в базе, а её здесь не читаем). */
    const val TRIAL_PROFILE_NAME = "PIXELLNET"

    private const val INSTALL_ID_KEY = "pixellnet.install_id"
    private const val TRIAL_URL_KEY = "pixellnet.trial.subscription_url"
    private const val PER_APP_MODE_KEY = "per_app_proxy_mode"
    private const val PER_APP_INCLUDE_KEY = "per_app_proxy_include_list"
    private const val PER_APP_EXCLUDE_KEY = "per_app_proxy_exclude_list"

    /**
     * @param flutterPrefs всё содержимое `FlutterSharedPreferences` (`SharedPreferences.getAll()`): ключи с `flutter.`,
     *   значения String / Int / Long / Boolean (прочее игнорируется)
     * @param androidId `Settings.Secure.ANDROID_ID` или null — из него считается `hw_id` ровно как в `TrialService`
     * @return пакет (у него может не быть содержимого: `hasContent=false`) или null, если собрать не вышло
     */
    fun build(
        flutterPrefs: Map<String, Any?>,
        ownPackage: String,
        bridgeVersion: String,
        androidId: String?,
    ): MigrationBundle? {
        if (!MigrationRules.isPackageName(ownPackage) || !MigrationRules.isVersion(bridgeVersion)) return null

        fun raw(key: String): Any? = flutterPrefs[FLUTTER_PREFIX + key]

        // Настройки из белого списка нужного типа (целые приводятся к Long, как после разбора).
        val prefs = LinkedHashMap<String, Any>()
        for (spec in MigrationPrefs.whitelist) {
            val v = normalize(raw(spec.key)) ?: continue
            if (MigrationPrefs.accepts(spec.key, v)) prefs[spec.key] = v
        }

        val profiles = ArrayList<MigrationProfile>()
        (raw(TRIAL_URL_KEY) as? String)?.let { url ->
            if (MigrationRules.isHttpsUrl(url)) profiles.add(MigrationProfile(TRIAL_PROFILE_NAME, url, true))
        }

        val installId = (raw(INSTALL_ID_KEY) as? String)?.takeIf { MigrationRules.isInstallId(it) }
        val identity = MigrationIdentity(installId, MigrationHwId.fromAndroidId(androidId))

        return try {
            MigrationBundle(
                bridge = MigrationBridgeInfo(ownPackage, bridgeVersion),
                profiles = profiles,
                identity = identity,
                prefs = prefs,
                perApp = perApp(raw(PER_APP_MODE_KEY), raw(PER_APP_INCLUDE_KEY), raw(PER_APP_EXCLUDE_KEY)),
                skippedLocalProfiles = 0,
            ).also { MigrationBundle.parse(it.toJsonString(), ownPackage) } // самопроверка: отдаём только то, что разберётся
        } catch (e: MigrationBundleException) {
            null
        }
    }

    /** Int → Long (как после разбора); String/Boolean как есть; всё остальное (Float, множества) — не наше. */
    private fun normalize(v: Any?): Any? = when (v) {
        is String, is Boolean, is Long -> v
        is Int -> v.toLong()
        is Short -> v.toLong()
        is Byte -> v.toLong()
        else -> null
    }

    /** Dart хранит списки пакетов строкой `a;b;c` (`PreferencesEntry.write`), Kotlin читает так же (`Settings.perAppProxyList`). */
    private fun perApp(mode: Any?, include: Any?, exclude: Any?): MigrationPerApp? {
        val m = mode as? String ?: return null
        if (m !in MigrationRules.perAppModes) return null
        return MigrationPerApp(m, packages(include), packages(exclude))
    }

    private fun packages(raw: Any?): List<String> {
        val s = raw as? String ?: return emptyList()
        return s.split(';').filter { MigrationRules.isPackageName(it) }.distinct().take(MigrationLimits.MAX_PACKAGE_LIST)
    }
}
