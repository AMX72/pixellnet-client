package com.hiddify.hiddify.bg.policy

/**
 * T-027, шаг 7б, (а): что делать службе, когда её запустили, и что ответить системе (`START_STICKY` / `START_NOT_STICKY`).
 *
 * Чистый Kotlin, без android.*: файлы этой папки компилирует и приложение, и проект тестов `android/contract-tests`.
 * Склейка с системой — в `bg/BoxService.kt` (`onStartCommand`); порядок «надгробие — первой строкой» держит она, до этого
 * кода дело не доходит.
 *
 * Зачем. Разбор CPU в фоне (`docs/app2/dokazatelstva/T-027_cpu-v-fone.md`, 5.5 п. 3–4): значение, которое вернул ПОСЛЕДНИЙ
 * вызов `onStartCommand`, определяет `stopIfKilled` всей службы; во всей линии 0.1.x служба возвращала `START_NOT_STICKY` и,
 * убитая системой, не возвращалась. А поднятая системой (пустой intent после убийства, `SERVICE_INTERFACE` у «Постоянной
 * сети») без Dart оставалась без ядра (то же, что Hiddify №2534).
 *
 * Запрет бесконечных циклов — [SystemStartGuard]: не больше трёх системных запусков за 15 минут.
 */
enum class StartVerdict {
    /** Служба уже поднята или поднимается (в том числе гаснет): ничего не делаем, липкость сохраняем. */
    AlreadyRunning,

    /** Запуск человеком (окно, плитка, ярлык, автозапуск после загрузки по флагу): обычный запуск, счётчик сбрасываем. */
    UserStart,

    /** Запуск системой, связь человек просил: ядро поднимает сама служба, Dart не нужен. */
    SystemStart,

    /** Запуск системой, а связь человек не просил или сам остановил (или был сбой): службу гасим, перезапуска не просим. */
    SystemNotWanted,

    /** Запуск системой сверх лимита (больше 3 за 15 минут): службу гасим, перезапуска не просим, пишем запись для окна. */
    SystemLimit,
}

class StartDecision(val verdict: StartVerdict) {
    /** `true` — вернуть `START_STICKY`, `false` — `START_NOT_STICKY`. Все ветки, кроме двух отказов системе, липкие. */
    val sticky: Boolean
        get() = when (verdict) {
            StartVerdict.AlreadyRunning, StartVerdict.UserStart, StartVerdict.SystemStart -> true
            StartVerdict.SystemNotWanted, StartVerdict.SystemLimit -> false
        }

    /** Идти дальше: подписаться на события, поднять ядро. */
    val proceed: Boolean
        get() = verdict == StartVerdict.UserStart || verdict == StartVerdict.SystemStart

    /** Вызвать `stopSelf()`. */
    val stopSelf: Boolean
        get() = verdict == StartVerdict.SystemNotWanted || verdict == StartVerdict.SystemLimit

    /** Записать для окна «связь остановлена, нажмите». */
    val recordRefusal: Boolean
        get() = verdict == StartVerdict.SystemLimit

    /** Ядро запускает сама служба (`startCoreAfterStartingService = true`). */
    val coreByService: Boolean
        get() = verdict == StartVerdict.SystemStart

    /** Человек сам нажал: счётчик системных запусков обнуляем, прежнюю запись для окна стираем. */
    val resetGuard: Boolean
        get() = verdict == StartVerdict.UserStart
}

object StartPolicy {
    /**
     * @param alreadyRunning служба не в состоянии «Остановлена»
     * @param bySystem запуск системой: `intent == null` (липкий перезапуск после убийства) или действие `SERVICE_INTERFACE`
     *                 («Постоянная сеть»)
     * @param humanWants флаг «запускал человек»: ставится при запуске из окна/плитки, снимается при остановке человеком
     *                   и при сбое запуска
     * @param alwaysOn запуск от «Постоянной сети» (`SERVICE_INTERFACE`): человек включил её в настройках телефона —
     *                 это просьба о связи, даже если флага нет
     */
    fun decide(
        alreadyRunning: Boolean,
        bySystem: Boolean,
        humanWants: Boolean,
        alwaysOn: Boolean,
        guard: SystemStartGuard,
        nowMs: Long,
    ): StartDecision {
        if (alreadyRunning) return StartDecision(StartVerdict.AlreadyRunning)
        if (!bySystem) return StartDecision(StartVerdict.UserStart)
        if (!(humanWants || alwaysOn)) return StartDecision(StartVerdict.SystemNotWanted)
        if (!guard.tryAdmit(nowMs)) return StartDecision(StartVerdict.SystemLimit)
        return StartDecision(StartVerdict.SystemStart)
    }
}
