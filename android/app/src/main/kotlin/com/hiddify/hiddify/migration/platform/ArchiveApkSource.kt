package com.hiddify.hiddify.migration.platform

import android.content.pm.PackageManager
import android.content.pm.PackageInfo
import android.os.Build
import com.hiddify.hiddify.migration.MigrationDigest

/**
 * Что система сообщает о скачанном файле APK (`getPackageArchiveInfo`). Логики сверки здесь нет — она в ApkCheck и
 * проверена тестами без Android. Этот класс на устройстве проверяется на шаге 7.
 *
 * API 28+: `GET_SIGNING_CERTIFICATES` → `signingInfo.apkContentsSigners` (текущие подписанты файла);
 * API 26–27: `GET_SIGNATURES` → `signatures`. Любая ошибка — «файл не разобран» (отказ), а не пропуск.
 */
object ArchiveApkSource {
    class Info(val packageName: String, val signerSha256: List<String>)

    @Suppress("DEPRECATION")
    fun read(pm: PackageManager, path: String): Info? = try {
        val info: PackageInfo? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            pm.getPackageArchiveInfo(path, PackageManager.GET_SIGNING_CERTIFICATES)
        } else {
            pm.getPackageArchiveInfo(path, PackageManager.GET_SIGNATURES)
        }
        if (info == null) {
            null
        } else {
            val signers = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.signingInfo?.apkContentsSigners
            } else {
                info.signatures
            }
            // Подписантов нет — пустой список (ApkCheck отвергнет как NO_SIGNERS), а не «не разобран».
            Info(info.packageName, signers?.map { MigrationDigest.sha256Hex(it.toByteArray()) } ?: emptyList())
        }
    } catch (e: Exception) {
        null
    }
}
