package com.hiddify.hiddify.bg.policy

/**
 * T-027, «первое подключение после разрешения» (14.12.2026, сборка 0.1.107-2, POCO M3 Pro): будет ли ДО запуска службы системное
 * окно, на которое отвечает человек.
 *
 * Чистый Kotlin, без android.*: файлы этой папки компилирует и приложение, и проект тестов `android/contract-tests`. Спрашивает у
 * системы платформенная склейка (`MainActivity.systemDialogExpected`), здесь только решение.
 *
 * Зачем. На свежей установке первое «Подключить» показывает «Запрос на подключение» (`VpnService.prepare`), а на Android 13+ ещё и вопрос
 * про уведомления. Служба поднимается только после ответа человека — через секунды (13 с в журнале POCO). Окно (Dart) ждало службу
 * ≈ 6 с, сдавалось с «Непредвиденный сбой: startService - starting background core...», а служба вставала после «Разрешить» без ядра:
 * туннеля нет, второе «Подключить» работало. Теперь Kotlin отвечает окну на `start`: `true` — запуск службы запрошен, `false` — человек
 * отвечает на вопрос, ждите его (`core_interface_mobile.dart`: `_waitForPersonsAnswer`).
 *
 * Спрашивать надо ДО `startService`: он сам помечает вопрос про уведомления «заданным», а запрос разрешения идёт позже, в другом потоке.
 */
object StartDialogs {
    /**
     * `true` — человек будет отвечать на системное окно до запуска службы.
     *
     * [tombstone] — мост-«надгробие»: службу не запускаем, окон не будет. [notificationQuestionPending] — Android 13+, уведомления
     * не разрешены и ещё не спрашивали (тот же признак, что в `startService`). [vpnMode] — служба в режиме VPN (в других режимах
     * `prepare()` не зовут). [vpnPermissionMissing] — спросить систему, нет ли у приложения разрешения VPN; вызывается только если
     * ответ ещё нужен (вызов — обращение к системе).
     */
    fun expected(
        tombstone: Boolean,
        notificationQuestionPending: Boolean,
        vpnMode: Boolean,
        vpnPermissionMissing: () -> Boolean,
    ): Boolean {
        if (tombstone) return false
        if (notificationQuestionPending) return true
        if (!vpnMode) return false
        return vpnPermissionMissing()
    }
}
