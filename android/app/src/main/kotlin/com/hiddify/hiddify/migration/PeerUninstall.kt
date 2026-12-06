package com.hiddify.hiddify.migration

// T-027, шаг 4 — итог системного окна удаления моста (`ACTION_UNINSTALL_PACKAGE` + `EXTRA_RETURN_RESULT`).
// Чистая логика без android.*: проверяется обычным JUnit (android/contract-tests).

/** Результат окна удаления. [wire] идёт в Dart (`PeerRemoval.fromWire`). */
object PeerUninstall {
    const val RESULT_OK = -1
    const val RESULT_CANCELED = 0

    /**
     * `removed` — пакета больше нет; `cancelled` — человек нажал «Отмена» или закрыл окно (не ошибка);
     * `failed` — система не смогла (пакет остался). Некоторые прошивки не отдают код результата, поэтому «пакета нет» главнее.
     */
    fun wire(resultCode: Int, stillInstalled: Boolean): String = when {
        resultCode == RESULT_OK -> "removed"
        !stillInstalled -> "removed"
        resultCode == RESULT_CANCELED -> "cancelled"
        else -> "failed"
    }
}
