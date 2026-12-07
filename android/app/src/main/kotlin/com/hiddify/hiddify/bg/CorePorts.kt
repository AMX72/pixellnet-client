package com.hiddify.hiddify.bg

/**
 * T-027, шаг 4 (находка шага 7 от 07.12; план переезда §2.2 п. 1): порты gRPC ядра по режиму сборки.
 *
 * Мост (`com.pixellnet.vpn`) и новое приложение (`com.pxllnet.app`) стоят на одном телефоне, и до удаления старого оба
 * живут. Ядро слушает 127.0.0.1; на общих портах новое находит ядро моста и пишет в него свои настройки. У нового свои:
 * 17088 / 17089 вместо 17078 / 17079. Мост и все прежние сборки остаются на 17078 / 17079.
 *
 * Режим — `BuildConfig.PIXELLNET_MODE` (Gradle `pixellnetMode`): одни исходники собираются и мостом, и новым приложением,
 * поэтому число не может быть просто константой. Те же значения в Dart: `lib/hiddifycore/core_ports.dart` (сверяет
 * `CorePortsTest`). Остальные порты ядра (mixed, tproxy, redirect, direct, Clash API, «Делиться по сети») Kotlin не знает:
 * их присылает Dart.
 *
 * Чистый Kotlin, без android.*: его компилирует и проект тестов (`android/contract-tests`).
 */
object CorePorts {
    const val MODE_APP = "app"

    data class Grpc(val front: Int, val back: Int)

    /** Мост и прежние сборки. Менять нельзя: ровно эти порты занимает рабочее приложение у людей. */
    val LEGACY = Grpc(front = 17078, back = 17079)

    /** Новое приложение. */
    val APP = Grpc(front = 17088, back = 17089)

    /** `app` → [APP]; всё остальное (`bridge`, пусто, неизвестное) → [LEGACY]. */
    fun forMode(mode: String?): Grpc = if (mode == MODE_APP) APP else LEGACY
}
