package com.hiddify.hiddify.migration

// T-027, правка «до первого RC», ревью безопасности Р-5 — отладка до первого запуска Dart.
//
// Kotlin при каждом `setup`/`start` записывал в `FlutterSharedPreferences` ключ `flutter.debug_mode` тем значением, что передал Dart,
// а выпуски до 0.1.105 собирались в режиме разработки и передавали `true`. Службу связи может поднять и не Dart (плитка, «Постоянная
// сеть» после обновления пакета, ярлык, перезагрузка), и `BoxService` передаст ядру `debug = Settings.debugMode` — то есть сохранённое
// `true`: порт `pprof` на 127.0.0.1:6060 и весь конфиг каналов в журнале ядра. Миграция настроек Dart (`PreferencesVersion2Migration`)
// стирает значение только при первом запуске Dart — для службы это поздно.
//
// Поэтому ту же работу делает Kotlin, в `Application.onCreate` (раньше службы, раньше Flutter): один раз стирает сохранённое
// `flutter.debug_mode` и ставит метку в `pixellnet_native`. Дальше значение пишет только то, что передал Dart (в рабочей сборке — `false`).
// Чистый Kotlin: хранилища подставляются (на устройстве — SharedPreferences, `commit()`), тесты — android/contract-tests.

/** Минимум от хранилища настроек. Запись обязана быть синхронной и бросать исключение, если не удалась. */
interface KeyValueStore {
    fun getBoolean(key: String, default: Boolean): Boolean
    fun putBoolean(key: String, value: Boolean)
    fun remove(key: String)
}

class DebugModeReset(
    /** `FlutterSharedPreferences` — ключи Dart с префиксом `flutter.`. */
    private val flutterPrefs: KeyValueStore,
    /** `pixellnet_native` — своё хранилище приложения: там метка «уже стёрто». */
    private val nativePrefs: KeyValueStore,
) {
    /**
     * Первый запуск этого выпуска: стереть сохранённую отладку и поставить метку. Следующие запуски ничего не трогают — иначе
     * отладка, которую человек (в режиме разработки) включил после, исчезала бы при каждом старте.
     * Метка ставится ПОСЛЕ стирания: не удалось стереть (исключение) — на следующем запуске попробуем снова.
     * @return true — стёрли сейчас
     */
    fun runOnce(): Boolean {
        if (nativePrefs.getBoolean(MARKER, false)) return false
        flutterPrefs.remove(FLUTTER_DEBUG_KEY)
        nativePrefs.putBoolean(MARKER, true)
        return true
    }

    companion object {
        /** Тот же ключ, что `SettingsKey.DEBUG_MODE` (тест сверяет с исходником). */
        const val FLUTTER_DEBUG_KEY = "flutter.debug_mode"

        /** Метка в `pixellnet_native`; суффикс — номер правки: понадобится ещё раз стереть — новый номер. */
        const val MARKER = "debug_mode_reset_v1"
    }
}
