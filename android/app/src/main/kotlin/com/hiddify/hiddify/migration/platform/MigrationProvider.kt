package com.hiddify.hiddify.migration.platform

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.Binder
import android.os.Bundle
import android.os.Process
import android.util.Log
import com.hiddify.hiddify.BuildConfig
import com.hiddify.hiddify.migration.CallerCheck
import com.hiddify.hiddify.migration.MigrationContract
import com.hiddify.hiddify.migration.MigrationDispatcher
import com.hiddify.hiddify.migration.MigrationErrors
import com.hiddify.hiddify.migration.PeerVerifier

/**
 * T-027, шаг 3 (А2.7) — служба выдачи ключа у моста. Договор: docs/kontrakt-perenosa.md, разделы 1, 2, 4.
 *
 * Звонит только новое приложение (`ContentResolver.call`), мост отвечает. Три метода: `hello`, `get_bundle`, `ack`.
 *
 * ПРАВИЛА (их держат тесты — `ManifestAndProviderGuardTest` читает этот файл как текст):
 *  1. Первая строка КАЖДОГО входа (`call`, `query`, `insert`, `update`, `delete`, `getType`, `openFile`) — [enforceCaller].
 *     До неё нет ни чтения файлов, ни журнала с аргументами, ни корутин, ни `Binder.clearCallingIdentity()`.
 *  2. Кто звонит, определяет система: `getCallingUid` → ровно один пакет → ровно один текущий подписант =
 *     отпечаток v3 из сборки (`BuildConfig.PEER_CERT_SHA256`). Разрешение уровня `signature` не используем: у моста v2, у нового v3.
 *  3. Чужому — `SecurityException("denied")` на любой метод, в том числе `hello`. Причина — число-имя [CallerCheck] в журнал, без имён.
 *  4. Ответ — только то, что отдаёт [MigrationDispatcher]: каноническая запись пакета, а не файл; ошибки — код без текста исключения.
 *  5. В новом приложении (`PIXELLNET_MODE != bridge`) провайдер выключен в манифесте и, на случай ошибки сборки, отказывает сам.
 */
class MigrationProvider : ContentProvider() {

    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle? {
        enforceCaller()
        val ctx = context ?: return toBundle(errorReply(MigrationErrors.INTERNAL))
        val reply = try {
            MigrationDispatcher(BridgeRuntime.backend(ctx), ctx.applicationContext.packageName)
                .handle(method, extrasToMap(extras))
        } catch (e: Exception) {
            errorReply(MigrationErrors.INTERNAL) // без текста исключения: в нём могла бы оказаться ссылка подписки
        }
        return toBundle(reply)
    }

    // Остальные входы провайдера не нужны. Они тоже начинаются с проверки вызывающего и ничего не отдают.

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor? {
        enforceCaller()
        throw UnsupportedOperationException("not supported")
    }

    override fun getType(uri: Uri): String? {
        enforceCaller()
        return null
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? {
        enforceCaller()
        throw UnsupportedOperationException("not supported")
    }

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int {
        enforceCaller()
        throw UnsupportedOperationException("not supported")
    }

    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int {
        enforceCaller()
        throw UnsupportedOperationException("not supported")
    }

    override fun openFile(uri: Uri, mode: String): android.os.ParcelFileDescriptor? {
        enforceCaller()
        throw UnsupportedOperationException("not supported")
    }

    /** Любая ошибка проверки — отказ («закрыто»), не пропуск. */
    private fun enforceCaller() {
        val check: CallerCheck? = try {
            val pm = context?.packageManager
            if (!BridgeRuntime.isBridgeMode() || pm == null) {
                null
            } else {
                PeerVerifier(BuildConfig.PEER_APP_ID, BuildConfig.PEER_CERT_SHA256)
                    .checkCaller(Binder.getCallingUid(), Process.myUid(), PackageManagerPeerSource(pm))
            }
        } catch (e: Exception) {
            null
        }
        if (check != CallerCheck.ALLOWED) {
            Log.w(TAG, "migration call refused: ${check?.name ?: "NOT_CHECKED"}")
            throw SecurityException("denied")
        }
    }

    /** Только то, что нужно трём методам: `proto`, `imported_profiles` (целые), `new_version` (строка). Остальное не берём. */
    @Suppress("DEPRECATION")
    private fun extrasToMap(extras: Bundle?): Map<String, Any?> {
        if (extras == null) return emptyMap()
        val out = HashMap<String, Any?>()
        for (key in listOf(MigrationContract.KEY_PROTO, MigrationContract.KEY_IMPORTED_PROFILES, MigrationContract.KEY_NEW_VERSION)) {
            if (extras.containsKey(key)) out[key] = extras.get(key)
        }
        return out
    }

    private fun toBundle(map: Map<String, Any?>): Bundle {
        val b = Bundle()
        for ((k, v) in map) {
            when (v) {
                is Boolean -> b.putBoolean(k, v)
                is Int -> b.putInt(k, v)
                is Long -> b.putLong(k, v)
                is String -> b.putString(k, v)
                null -> Unit
                else -> Unit // других видов значений диспетчер не выдаёт
            }
        }
        return b
    }

    private fun errorReply(code: String): Map<String, Any?> =
        linkedMapOf(MigrationContract.KEY_OK to false, MigrationContract.KEY_ERROR to code)

    private companion object {
        const val TAG = "PixellnetBridge"
    }
}
