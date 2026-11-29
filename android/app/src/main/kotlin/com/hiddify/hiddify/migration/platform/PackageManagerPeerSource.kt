package com.hiddify.hiddify.migration.platform

import android.content.pm.PackageManager
import android.content.pm.Signature
import android.os.Build
import com.hiddify.hiddify.migration.MigrationDigest
import com.hiddify.hiddify.migration.PeerSource

/**
 * Сведения о пакетах от системы (PackageManager) для PeerVerifier. Логики сверки здесь нет — она в PeerVerifier и проверена
 * тестами без Android. ЭТОТ класс на устройстве проверяется на шаге 7 (тесты 7 и 15 раздела 6 проекта переезда).
 *
 * Требования к манифесту (шаг 3 для моста, шаг 4 для нового приложения):
 *  - `<queries><package android:name="${pixellnetPeerAppId}"/></queries>` — иначе на Android 11+ второй пакет не виден
 *    (getPackageInfo и resolveContentProvider вернут «нет»), а мост не увидит и того, кто звонит;
 *  - у моста — `<provider ... android:authorities="${applicationId}.migration" android:exported="true"
 *    android:grantUriPermissions="false"/>`.
 *
 * Любая ошибка системы — «не видно / нет» (отказ), а не пропуск.
 */
class PackageManagerPeerSource(private val pm: PackageManager) : PeerSource {

    override fun packagesForUid(uid: Int): List<String> = try {
        pm.getPackagesForUid(uid)?.toList() ?: emptyList()
    } catch (e: Exception) {
        emptyList()
    }

    @Suppress("DEPRECATION")
    override fun signerSha256(packageName: String): List<String>? {
        val signatures: Array<Signature>? = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                // Текущие подписанты APK (при ротации ключа — новый сертификат; историю не смотрим).
                pm.getPackageInfo(packageName, PackageManager.GET_SIGNING_CERTIFICATES).signingInfo?.apkContentsSigners
            } else {
                // API 26–27: только старый способ.
                pm.getPackageInfo(packageName, PackageManager.GET_SIGNATURES).signatures
            }
        } catch (e: PackageManager.NameNotFoundException) {
            return null
        } catch (e: Exception) {
            return null
        }
        // Пакет виден, но подписей система не дала — пустой список (PeerVerifier отвергнет).
        return signatures?.map { MigrationDigest.sha256Hex(it.toByteArray()) } ?: emptyList()
    }

    override fun providerPackage(authority: String): String? = try {
        pm.resolveContentProvider(authority, 0)?.packageName
    } catch (e: Exception) {
        null
    }
}
