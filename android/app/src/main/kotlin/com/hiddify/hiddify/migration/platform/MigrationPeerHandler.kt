package com.hiddify.hiddify.migration.platform

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import com.hiddify.hiddify.BuildConfig
import com.hiddify.hiddify.MainActivity
import com.hiddify.hiddify.migration.ApkCheck
import com.hiddify.hiddify.migration.ApkVerdict
import com.hiddify.hiddify.migration.MigrationContract
import com.hiddify.hiddify.migration.MigrationErrors
import com.hiddify.hiddify.migration.PeerClient
import com.hiddify.hiddify.migration.PeerUninstall
import com.hiddify.hiddify.migration.PeerVerifier
import com.hiddify.hiddify.migration.ProviderCaller
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * T-027, шаг 4 — платформенный канал нового приложения `com.hiddify.app/migration_peer` (имена методов — договор §5):
 * `peer_status`, `peer_hello`, `peer_get_bundle`, `peer_ack` (звонки мосту) и три действия, которых в договоре нет:
 * `uninstall_peer` (окно удаления моста), `open_peer` (открыть мост), `verify_apk` (проверка скачанного файла обновления).
 *
 * Пакет моста и его отпечаток берутся ТОЛЬКО из сборки (BuildConfig.PEER_APP_ID / PEER_CERT_SHA256): Dart пакет не называет.
 * На устройстве не проверено: PackageManager, ContentResolver, окно удаления (шаг 7).
 */
class MigrationPeerHandler : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var context: Context? = null
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newCachedThreadPool { r -> Thread(r, "migration-channel").apply { isDaemon = true } }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun client(ctx: Context): PeerClient {
        val pm = ctx.packageManager
        val source = PackageManagerPeerSource(pm)
        return PeerClient(
            verifier = PeerVerifier(BuildConfig.PEER_APP_ID, BuildConfig.PEER_CERT_SHA256),
            source = source,
            caller = ContentResolverProviderCaller(ctx.contentResolver, MigrationContract.authorityFor(BuildConfig.PEER_APP_ID)),
            bridgeVersionOf = { pkg -> runCatching { pm.getPackageInfo(pkg, 0).versionName }.getOrNull() },
            // Подпись значка моста — как её видит человек на своём телефоне (язык системы): текст «Удалить $oldName».
            bridgeLabelOf = { pkg -> runCatching { pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString() }.getOrNull() },
        )
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val ctx = context
        if (ctx == null) {
            result.success(err(MigrationErrors.UNAVAILABLE))
            return
        }
        when (call.method) {
            MigrationContract.CH_PEER_STATUS -> async(result) { client(ctx).status() }
            MigrationContract.CH_PEER_HELLO -> {
                val proto = call.argument<Int>(MigrationContract.KEY_PROTO)
                async(result) { client(ctx).hello(proto) }
            }
            MigrationContract.CH_PEER_GET_BUNDLE -> async(result) { client(ctx).getBundle() }
            MigrationContract.CH_PEER_ACK -> {
                val n = call.argument<Int>(MigrationContract.KEY_IMPORTED_PROFILES)
                val v = call.argument<String>(MigrationContract.KEY_NEW_VERSION)
                async(result) { client(ctx).ack(n, v) }
            }
            "open_peer" -> async(result) { openPeer(ctx) }
            "uninstall_peer" -> uninstallPeer(ctx, result)
            "verify_apk" -> {
                val path = call.argument<String>("path")
                async(result) { verifyApk(ctx, path) }
            }
            else -> result.notImplemented()
        }
    }

    /** Блокирующую работу — на свой поток, ответ — на главный (так требует канал). Текст исключения в ответ не идёт. */
    private fun async(result: MethodChannel.Result, block: () -> Map<String, Any?>) {
        worker.execute {
            val reply = try {
                block()
            } catch (e: Exception) {
                Log.w(TAG, "migration call failed: ${e.javaClass.simpleName}")
                err(MigrationErrors.INTERNAL)
            }
            main.post { result.success(reply) }
        }
    }

    private fun err(code: String): Map<String, Any?> =
        linkedMapOf(MigrationContract.KEY_OK to false, MigrationContract.KEY_ERROR to code)

    // ------------------------------------------------------------------------------------------- открыть мост

    private fun openPeer(ctx: Context): Map<String, Any?> {
        val intent = ctx.packageManager.getLaunchIntentForPackage(BuildConfig.PEER_APP_ID) ?: return err(MigrationErrors.PEER_NOT_INSTALLED)
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        ctx.startActivity(intent)
        return linkedMapOf(MigrationContract.KEY_OK to true)
    }

    // --------------------------------------------------------------------------- окно удаления моста (п. 4 §3.4)

    /**
     * `ACTION_UNINSTALL_PACKAGE` + `EXTRA_RETURN_RESULT`. Нужен `REQUEST_DELETE_PACKAGES` в манифесте (API 28+).
     * Ответ: `{ok:true, result:'removed'|'cancelled'|'failed'}`. «Отмена» — не ошибка (человек передумал).
     */
    private fun uninstallPeer(ctx: Context, result: MethodChannel.Result) {
        val activity = try {
            MainActivity.instance
        } catch (e: UninitializedPropertyAccessException) {
            null
        }
        if (activity == null) {
            result.success(linkedMapOf(MigrationContract.KEY_OK to true, "result" to "failed"))
            return
        }
        val pkg = BuildConfig.PEER_APP_ID
        val intent = Intent(Intent.ACTION_UNINSTALL_PACKAGE, Uri.parse("package:$pkg")).apply {
            putExtra(Intent.EXTRA_RETURN_RESULT, true)
        }
        lateinit var launcher: ActivityResultLauncher<Intent>
        launcher = activity.activityResultRegistry.register(
            "pixellnet_uninstall_peer_" + System.nanoTime(),
            ActivityResultContracts.StartActivityForResult(),
        ) { r ->
            launcher.unregister()
            val installed = isInstalled(ctx, pkg)
            result.success(linkedMapOf(MigrationContract.KEY_OK to true, "result" to PeerUninstall.wire(r.resultCode, installed)))
        }
        try {
            launcher.launch(intent)
        } catch (e: Exception) {
            launcher.unregister()
            result.success(linkedMapOf(MigrationContract.KEY_OK to true, "result" to "failed"))
        }
    }

    private fun isInstalled(ctx: Context, pkg: String): Boolean = try {
        ctx.packageManager.getPackageInfo(pkg, 0)
        true
    } catch (e: PackageManager.NameNotFoundException) {
        false
    } catch (e: Exception) {
        true // не знаем — считаем, что стоит (не объявляем «удалено» наугад)
    }

    // ------------------------------------------------------------------------ проверка скачанного APK (п. 8 §3.4)

    /** Пакет файла = наш пакет; у файла один подписант, и это текущий подписант установленного приложения. */
    private fun verifyApk(ctx: Context, path: String?): Map<String, Any?> {
        if (path.isNullOrEmpty()) return ApkCheck.reply(ApkVerdict.NOT_READABLE)
        val source = PackageManagerPeerSource(ctx.packageManager)
        val archive = ArchiveApkSource.read(ctx.packageManager, path)
        val verdict = ApkCheck.verdict(
            archivePackage = archive?.packageName,
            archiveSigners = archive?.signerSha256,
            expectedPackage = ctx.packageName,
            installedSigners = source.signerSha256(ctx.packageName),
        )
        return ApkCheck.reply(verdict)
    }

    companion object {
        private const val TAG = "A/MigrationPeer"

        /**
         * Канал НОВОГО приложения. Отдельное имя от `com.hiddify.app/migration` (там методы моста: publish_bundle,
         * migration_state, tombstone_release): два плагина на одном имени канала перезаписывают друг друга.
         * Имена методов `peer_*` — те же, что в договоре §5.
         */
        const val CHANNEL = "com.hiddify.app/migration_peer"
    }
}

/** `ContentResolver.call(Uri, …)` к провайдеру моста: вариант `call(String, …)` только с API 29, у нас minSdk 26. */
class ContentResolverProviderCaller(private val resolver: ContentResolver, private val authority: String) : ProviderCaller {
    override fun call(method: String, extras: Map<String, Any?>): Map<String, Any?>? {
        val args = Bundle()
        for ((k, v) in extras) {
            when (v) {
                is Int -> args.putInt(k, v)
                is Long -> args.putLong(k, v)
                is Boolean -> args.putBoolean(k, v)
                is String -> args.putString(k, v)
                else -> Unit
            }
        }
        val reply = resolver.call(Uri.parse("content://$authority"), method, null, args) ?: return null
        val out = linkedMapOf<String, Any?>()
        @Suppress("DEPRECATION")
        for (key in reply.keySet()) {
            when (val v = reply.get(key)) {
                is Boolean, is Int, is String -> out[key] = v
                is Long -> if (v in Int.MIN_VALUE..Int.MAX_VALUE) out[key] = v.toInt()
                else -> Unit
            }
        }
        return out
    }
}
