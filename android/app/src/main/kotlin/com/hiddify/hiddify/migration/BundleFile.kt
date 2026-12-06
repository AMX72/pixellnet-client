package com.hiddify.hiddify.migration

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction

// T-027, шаг 3 (А2.7) — файл пакета передачи у моста: `noBackupFilesDir/migration/bundle.json`.
// Пишет Dart моста (при запуске и при изменении профилей) через канал `publish_bundle`, читает провайдер.
// Чистый Kotlin (java.io): тесты — android/contract-tests, настоящий каталог во временной папке.

/**
 * Договор, раздел 2.5 п. 4: перед записью текст разбирается `MigrationBundle.parse(text, <свой applicationId>)`;
 * не прошёл — файл НЕ пишется и старый остаётся. Пишется каноническая запись разобранного пакета (лишнее не сохраняем).
 * Запись атомарная: временный файл рядом + переименование. Файл лежит в приватном каталоге приложения (`noBackupFilesDir`).
 */
class BundleFile(private val dir: File, private val ownPackage: String) {
    val file: File get() = File(dir, BridgeFiles.BUNDLE)

    /** Текст файла или null (нет файла, он слишком велик, не UTF-8, не читается). Разбор — дело вызывающего. */
    fun readText(): String? {
        val f = file
        return try {
            if (!f.isFile || f.length() > MAX_BYTES) return null
            val decoder = Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
            decoder.decode(ByteBuffer.wrap(f.readBytes())).toString()
        } catch (e: CharacterCodingException) {
            null
        } catch (e: IOException) {
            null
        } catch (e: SecurityException) {
            null
        }
    }

    /**
     * @throws MigrationBundleException пакет не годится (файл не тронут)
     * @throws IOException запись не удалась (прежний файл цел)
     */
    fun write(text: String): MigrationBundle {
        val bundle = MigrationBundle.parse(text, ownPackage)
        val bytes = bundle.toJsonString().toByteArray(Charsets.UTF_8)
        if (!dir.isDirectory && !dir.mkdirs() && !dir.isDirectory) throw IOException("mkdirs")
        val tmp = File(dir, BridgeFiles.BUNDLE + ".tmp")
        try {
            FileOutputStream(tmp).use { out ->
                out.write(bytes)
                out.flush()
                out.fd.sync()
            }
            val target = file
            if (!tmp.renameTo(target)) {
                // Некоторые файловые системы не заменяют существующий файл переименованием.
                if (target.exists() && !target.delete()) throw IOException("delete old")
                if (!tmp.renameTo(target)) throw IOException("rename")
            }
        } finally {
            if (tmp.exists()) tmp.delete()
        }
        return bundle
    }

    companion object {
        /** Предел текста 200 000 единиц UTF-16; в UTF-8 не больше 3 байт на единицу — больше такого файла быть не может. */
        const val MAX_BYTES: Long = MigrationLimits.MAX_BUNDLE_CHARS * 3L
    }
}
