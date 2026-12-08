package com.hiddify.hiddify.bg

import com.hiddify.hiddify.Settings
import com.hiddify.hiddify.bg.policy.StartLedgerStore

/** T-027, 7б: журнал запусков службы системой лежит в настройках приложения (запись синхронная — см. [Settings.systemStartLog]). */
object SettingsStartLedger : StartLedgerStore {
    override fun read(): String = Settings.systemStartLog

    override fun write(value: String) {
        Settings.systemStartLog = value
    }
}
