package com.hiddify.hiddify.bg

import android.os.Process
import android.util.Log
import com.hiddify.hiddify.Application
import com.hiddify.hiddify.bg.policy.ServiceEventDraft
import com.hiddify.hiddify.bg.policy.ServiceEventFormat
import com.hiddify.hiddify.bg.policy.ServiceEventRing
import com.hiddify.hiddify.bg.policy.ServiceEventStore
import java.io.File
import java.util.TimeZone

/**
 * П-0 (разбор «связь отключается сама», 14.12.2026): склейка записи «кто запускал и останавливал службу» с Android.
 * Логика (вид записи, кольцо на 20 штук, коды источников) — чистый Kotlin в `bg/policy/ServiceEvents.kt`, её гоняют тесты.
 *
 * Куда пишется:
 *  - одна строка в logcat на событие, тег `PXL-SVC` (`adb logcat -s PXL-SVC`);
 *  - последние 20 строк — файл `service-events.log` в `getExternalFilesDir(null)`
 *    (`/sdcard/Android/data/<пакет>/files/service-events.log`, снять без root: `adb pull`), а если внешней папки нет —
 *    во внутренней `filesDir`. Выпускная сборка не «debuggable», поэтому `run-as` для неё не работает; внешняя папка — работает.
 *    Файл переживает смерть процесса: по смене `pid=` между соседними строками видно, что процесс умер и его подняли заново.
 *  - тот же список отдаёт окно диагностики (`PlatformSettingsHandler`, метод `service_events`).
 *
 * В записи нет ничего личного: время, вид события, короткий код источника, номер процесса. Запись никогда не бросает исключение:
 * это диагностика, она не должна влиять на связь.
 */
object ServiceEventLog {
    const val TAG = "PXL-SVC"
    const val FILE_NAME = "service-events.log"

    private val ring: ServiceEventRing by lazy {
        val dir = Application.application.getExternalFilesDir(null) ?: Application.application.filesDir
        ServiceEventRing(FileServiceEventStore(File(dir, FILE_NAME)))
    }

    /** Записать событие: строка в logcat и в файл. [source] — код из `ServiceSource`; чужой текст превратится в `unknown`. */
    fun record(draft: ServiceEventDraft, source: String) {
        try {
            val line = ServiceEventFormat.format(
                timeMs = System.currentTimeMillis(),
                tz = TimeZone.getDefault(),
                kind = draft.kind,
                source = source,
                pid = Process.myPid(),
                why = draft.why,
            )
            Log.i(TAG, line)
            ring.append(line)
        } catch (e: Exception) {
            Log.w(TAG, "event not recorded: ${e.javaClass.simpleName}")
        }
    }

    /** Последние записи от старых к новым (для окна диагностики); при любом сбое — пусто. */
    fun lines(): List<String> =
        try {
            ring.lines()
        } catch (e: Exception) {
            emptyList()
        }
}

/** Файл-хранилище кольца: пишем во временный и переименовываем, чтобы смерть процесса посреди записи не оставила обрывок. */
class FileServiceEventStore(private val file: File) : ServiceEventStore {
    override fun read(): String = if (file.exists()) file.readText(Charsets.UTF_8) else ""

    override fun write(value: String) {
        file.parentFile?.mkdirs()
        val tmp = File(file.path + ".tmp")
        tmp.writeText(value, Charsets.UTF_8)
        if (!tmp.renameTo(file)) {
            file.writeText(value, Charsets.UTF_8)
            tmp.delete()
        }
    }
}
