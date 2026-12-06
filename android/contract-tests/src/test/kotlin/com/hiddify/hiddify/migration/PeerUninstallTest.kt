package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Test

/** T-027, шаг 4: итог системного окна удаления моста. «Отмена» — не ошибка. */
class PeerUninstallTest {
    @Test
    fun `the package is gone means removed, whatever code the firmware gave`() {
        assertEquals("removed", PeerUninstall.wire(PeerUninstall.RESULT_OK, stillInstalled = false))
        assertEquals("removed", PeerUninstall.wire(PeerUninstall.RESULT_OK, stillInstalled = true), "система сказала OK")
        assertEquals("removed", PeerUninstall.wire(PeerUninstall.RESULT_CANCELED, stillInstalled = false), "прошивка не отдала результат, пакета нет")
        assertEquals("removed", PeerUninstall.wire(1, stillInstalled = false))
    }

    @Test
    fun `Cancel is cancelled (not an error), another code with the package still there is failed`() {
        assertEquals("cancelled", PeerUninstall.wire(PeerUninstall.RESULT_CANCELED, stillInstalled = true))
        assertEquals("failed", PeerUninstall.wire(1, stillInstalled = true))
        assertEquals("failed", PeerUninstall.wire(7, stillInstalled = true))
    }
}
