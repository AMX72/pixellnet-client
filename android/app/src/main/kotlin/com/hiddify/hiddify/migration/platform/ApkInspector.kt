package com.hiddify.hiddify.migration.platform

import android.content.Context
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.os.Build
import com.hiddify.hiddify.BuildConfig
import com.hiddify.hiddify.migration.ApkFacts
import com.hiddify.hiddify.migration.ApkVerdict
import com.hiddify.hiddify.migration.ApkVerification
import com.hiddify.hiddify.migration.MigrationDigest
import java.io.File

/**
 * T-027, шаг 3 (А2.7) — проверка СКАЧАННОГО файла до установки. Вердикт — в чистом [ApkVerification] (тесты без Android);
 * здесь только вопрос системе: `getPackageArchiveInfo(путь, GET_SIGNING_CERTIFICATES)` (API 28+) или `GET_SIGNATURES` (26–27).
 * На устройстве — шаг 7 (тесты 6, 15 проекта переезда).
 *
 * Чего ждём, зашито в сборку и от вызывающего не зависит:
 *  - [Target.PEER] — мост проверяет новое приложение: пакет `BuildConfig.PEER_APP_ID`, подпись `BuildConfig.PEER_CERT_SHA256` (v3);
 *  - [Target.SELF] — обычный обновлятор: СВОЙ пакет и ровно та подпись, которой подписано установленное приложение
 *    (так подмена файла на зеркале не поставит чужой APK «обновлением»; обновление всё равно не встанет у Android
 *    с другой подписью, но здесь отказ раньше и понятным текстом).
 */
object ApkInspector {
    enum class Target(val wire: String) {
        SELF("self"),
        PEER("peer");

        companion object {
            fun fromWire(s: String?): Target? = values().firstOrNull { it.wire == s }
        }
    }

    /** Ответ в Dart: вердикт, версия из файла и удалён ли файл. Отпечатки наружу не идут. */
    data class Result(val verdict: ApkVerdict, val versionName: String?, val deleted: Boolean)

    /**
     * Проверяет и, если вердикт не `ok`, УДАЛЯЕТ файл (проект переезда 3.3 п. 3: «иначе файл удаляется»).
     * Путь обязан лежать в каталогах самого приложения: что-то постороннее не разбираем и не удаляем.
     */
    fun verifyAndDelete(ctx: Context, path: String, target: Target): Result {
        val file = File(path)
        if (!isInsideAppDirs(ctx, file)) return Result(ApkVerdict.NOT_AN_APK, null, false)
        val pm = ctx.packageManager
        val (pkg, cert) = when (target) {
            Target.PEER -> BuildConfig.PEER_APP_ID to BuildConfig.PEER_CERT_SHA256
            Target.SELF -> {
                val own = PackageManagerPeerSource(pm).signerSha256(ctx.packageName)
                // Своих подписей не видно или их несколько — «закрыто»: файл не принимаем и не удаляем (ошибка не в файле).
                if (own == null || own.size != 1) return Result(ApkVerdict.NO_SIGNATURE, null, false)
                ctx.packageName to own[0]
            }
        }
        val facts = facts(pm, file.path)
        val verdict = try {
            // Р-7: у обновления самого себя принимается и история подписи файла (смена ключа v3 → v4); мост — только текущая подпись.
            ApkVerification.check(facts, pkg, cert, acceptHistory = target == Target.SELF)
        } catch (e: IllegalArgumentException) {
            return Result(ApkVerdict.WRONG_SIGNATURE, facts?.versionName, false)
        }
        var deleted = false
        if (verdict != ApkVerdict.OK) deleted = try { file.delete() } catch (e: SecurityException) { false }
        return Result(verdict, facts?.versionName, deleted)
    }

    @Suppress("DEPRECATION")
    fun facts(pm: PackageManager, path: String): ApkFacts? {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val info = pm.getPackageArchiveInfo(path, PackageManager.GET_SIGNING_CERTIFICATES) ?: return null
                // Текущие подписанты — для проверки; история сертификатов — только для обновления самого себя (Р-7).
                val si = info.signingInfo
                val history = if (si != null && !si.hasMultipleSigners()) digests(si.signingCertificateHistory) else null
                ApkFacts(info.packageName, digests(si?.apkContentsSigners), info.versionName, history)
            } else {
                val info = pm.getPackageArchiveInfo(path, PackageManager.GET_SIGNATURES) ?: return null
                ApkFacts(info.packageName, digests(info.signatures), info.versionName)
            }
        } catch (e: Exception) {
            null
        }
    }

    private fun digests(sigs: Array<Signature>?): List<String>? = sigs?.map { MigrationDigest.sha256Hex(it.toByteArray()) }

    private fun isInsideAppDirs(ctx: Context, file: File): Boolean = try {
        val canonical = file.canonicalFile
        val roots = listOfNotNull(
            ctx.getExternalFilesDir(null),
            ctx.filesDir,
            ctx.cacheDir,
            ctx.externalCacheDir,
            ctx.noBackupFilesDir,
        ).map { it.canonicalFile }
        canonical.isFile && roots.any { canonical.path.startsWith(it.path + File.separator) }
    } catch (e: Exception) {
        false
    }
}
