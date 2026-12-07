package com.hiddify.hiddify.bg

/**
 * T-027, находки 1–2 каталога состояний В5.9: строка уведомления службы — «Работает» только тогда, когда выбранный
 * канал ответил, а не сразу после `Mobile.setup`.
 *
 * Служба сама не знает, ответил ли канал. Знает приложение (Dart): правило одно с окном и значком у часов
 * (`lib/features/connection/model/connection_presentation.dart`), и оно присылает его методом `link_state`
 * (MethodHandler → [BoxService.reportLink] → приёмник в BoxService → [report]).
 *
 * Чистый Kotlin, без android.*: его компилирует и проект тестов (`android/contract-tests`).
 *
 * Не путать с `Status.Started`: тот остаётся «служба поднята и её можно остановить» (плитка и ярлык по нему гасят связь,
 * поэтому он не должен ждать ответа канала — иначе во время ожидания остановить из плитки было бы нечем).
 */
class LinkAnswer {
    /** Канал ответил (или об этом некому сказать — см. [reset]). `false` — строка «Запуск…». */
    @Volatile
    var answered: Boolean = false
        private set

    /**
     * Служба запускается заново.
     *
     * [coreStartedByService] — ядро запускает сама служба (плитка быстрых настроек: `startCoreAfterStartingService`),
     * приложения с Dart, которое сообщит об ответе канала, может не быть. Тогда сказать «Запуск…» навсегда было бы
     * неправдой в другую сторону, и остаётся прежнее поведение: «Работает» — когда ядро запущено. Если приложение
     * потом откроют, оно пришлёт настоящее состояние.
     */
    fun reset(coreStartedByService: Boolean) {
        answered = coreStartedByService
    }

    /**
     * Сообщение от приложения: [value] = `true`, если канал ответил.
     * Возвращает `true`, если строку в уведомлении надо сменить (значение изменилось).
     */
    fun report(value: Boolean): Boolean {
        if (answered == value) return false
        answered = value
        return true
    }
}
