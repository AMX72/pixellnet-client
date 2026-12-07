package com.hiddify.hiddify.constant

object Action {
    const val SERVICE = "com.hiddify.app.SERVICE"
    const val SERVICE_CLOSE = "com.hiddify.app.SERVICE_CLOSE"

    // T-027: приложение (Dart) сообщает службе, ответил ли выбранный канал; от этого зависит строка уведомления.
    // Тот же ключ аргумента у метода канала `link_state` (MethodHandler) и у lib/features/connection/notifier/link_notice_sync.dart.
    const val LINK_STATE = "com.hiddify.app.LINK_STATE"
    const val EXTRA_LINK_ANSWERED = "answered"
}