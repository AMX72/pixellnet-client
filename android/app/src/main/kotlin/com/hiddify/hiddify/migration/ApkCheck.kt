package com.hiddify.hiddify.migration

// T-027, шаг 4, п. 8 §3.4 — проверка скачанного APK перед установкой: имя пакета и подпись — свои.
// Чистая логика без android.*: проверяется обычным JUnit (android/contract-tests). Данные о файле даёт
// platform/ArchiveApkSource (PackageManager.getPackageArchiveInfo).

/** Вердикт по скачанному файлу. [wire] — строка для Dart (`ApkVerdict.fromWire`). */
enum class ApkVerdict(val wire: String?) {
    OK(null),

    /** Файл не открылся как APK (нет данных пакета). */
    NOT_READABLE("not_readable"),

    /** Имя пакета в файле — не наше. */
    WRONG_PACKAGE("wrong_package"),

    /** У файла нет подписанта. */
    NO_SIGNERS("no_signers"),

    /** У файла несколько подписантов. */
    MULTIPLE_SIGNERS("multiple_signers"),

    /** Подпись файла не совпала с подписью установленного приложения. */
    WRONG_SIGNATURE("wrong_signature"),
}

object ApkCheck {
    /**
     * @param archivePackage имя пакета из файла (`PackageInfo.packageName`), null — файл не разобран
     * @param archiveSigners SHA-256 (hex) каждого текущего сертификата подписи ФАЙЛА, null — не удалось получить
     * @param expectedPackage наш пакет (`context.packageName`)
     * @param installedSigners SHA-256 текущих сертификатов установленного приложения (его ключ v3)
     *
     * Порядок строгий: файл не разобран → пакет → подписанты (ровно один) → совпадение. Любая неясность — отказ.
     */
    fun verdict(
        archivePackage: String?,
        archiveSigners: List<String>?,
        expectedPackage: String,
        installedSigners: List<String>?,
    ): ApkVerdict {
        if (archivePackage == null || archiveSigners == null) return ApkVerdict.NOT_READABLE
        if (archivePackage != expectedPackage) return ApkVerdict.WRONG_PACKAGE
        if (archiveSigners.isEmpty()) return ApkVerdict.NO_SIGNERS
        if (archiveSigners.size > 1) return ApkVerdict.MULTIPLE_SIGNERS
        // Своя подпись неизвестна или не одна — нечем сверять: отказ, а не пропуск.
        if (installedSigners == null || installedSigners.size != 1) return ApkVerdict.WRONG_SIGNATURE
        val file = PeerVerifier.normalizeSha256(archiveSigners[0])
        val own = PeerVerifier.normalizeSha256(installedSigners[0])
        return if (file == own) ApkVerdict.OK else ApkVerdict.WRONG_SIGNATURE
    }

    /** Ответ канала: `{ok:true}` или `{ok:false, error:<код>}`. */
    fun reply(v: ApkVerdict): Map<String, Any?> =
        if (v == ApkVerdict.OK) linkedMapOf(MigrationContract.KEY_OK to true)
        else linkedMapOf(MigrationContract.KEY_OK to false, MigrationContract.KEY_ERROR to v.wire)
}

/** Результат системного окна удаления моста (`ACTION_UNINSTALL_PACKAGE` + `EXTRA_RETURN_RESULT`). */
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
