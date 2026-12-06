package com.hiddify.hiddify.migration.platform

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.provider.Settings
import android.util.Log
import com.hiddify.hiddify.BuildConfig
import com.hiddify.hiddify.migration.ApkFacts
import com.hiddify.hiddify.migration.ApkVerdict
import com.hiddify.hiddify.migration.ApkVerification
import com.hiddify.hiddify.migration.MigrationBundleException
import com.hiddify.hiddify.migration.MigrationContract
import com.hiddify.hiddify.migration.MigrationErrors
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

/**
 * T-027, шаг 3 (А2.7) — платформенный канал МОСТА `com.hiddify.app/migration` (Dart ↔ Kotlin внутри одного приложения).
 * Регистрируется только в режиме моста (MainActivity.configureFlutterEngine). Методы нового приложения (`peer_*`) — другой
 * обработчик на том же имени канала в другом режиме сборки (шаг 4).
 *
 * Договор, раздел 5: `publish_bundle`, `migration_state`, `tombstone_release`. Сверх договора для экранов моста (договор дополнен):
 * `peer_info`, `open_peer`, `uninstall_self`, `free_space`. Ответы — словарь `ok` + поля или `ok:false` + `error` (код без текста
 * исключений). Всё про второе приложение берётся из сборки (BuildConfig), а не из аргументов.
 *
 * Секреты: ссылки и `install_id` в журнал не пишутся; метод `publish_bundle` не логирует тело.
 */
class BridgeMigrationHandler : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var appContext: Context? = null
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, MigrationContract.CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val ctx = appContext
        if (ctx == null || !BridgeRuntime.isBridgeMode()) {
            result.success(err(MigrationErrors.INTERNAL))
            return
        }
        when (call.method) {
            MigrationContract.CH_PUBLISH_BUNDLE -> {
                val text = call.argument<String>("json")
                if (text == null) {
                    result.success(err(MigrationErrors.BAD_ARGUMENTS))
                    return
                }
                runIo(result) {
                    try {
                        BridgeRuntime.bundleFile(ctx).write(text)
                        ok()
                    } catch (e: MigrationBundleException) {
                        err(e.code) // код разбора и путь поля, значений нет
                    } catch (e: IOException) {
                        err(MigrationErrors.INTERNAL)
                    }
                }
            }

            MigrationContract.CH_MIGRATION_STATE -> runIo(result) {
                val v = BridgeRuntime.state(ctx).view(BridgeRuntime.peerInstalled(ctx))
                ok(
                    "migrated" to v.migrated,
                    "tombstone" to v.tombstone,
                    "migrated_to" to v.migratedTo,
                    "migrated_at" to v.migratedAtMs,
                    "peer_installed" to v.peerInstalled,
                )
            }

            MigrationContract.CH_TOMBSTONE_RELEASE -> runIo(result) {
                val released = BridgeRuntime.state(ctx).release()
                ok("released" to released)
            }

            // Стоит ли новое приложение и наше ли оно (подпись v3). Нужен экрану, пока человек ставит: «слежение за появлением пакета».
            "peer_info" -> runIo(result) { peerInfo(ctx) }

            // Открыть новое приложение — только если подпись наша (чужое с тем же именем не открываем).
            "open_peer" -> runIo(result) {
                val info = peerInfo(ctx)
                if (info["trusted"] != true) {
                    err("peer_untrusted")
                } else {
                    val intent = ctx.packageManager.getLaunchIntentForPackage(BuildConfig.PEER_APP_ID)
                    if (intent == null) {
                        err("peer_not_installed")
                    } else {
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        try {
                            ctx.startActivity(intent)
                            ok()
                        } catch (e: Exception) {
                            err(MigrationErrors.UNAVAILABLE)
                        }
                    }
                }
            }

            // «Удалить это приложение»: системное окно удаления СВОЕГО пакета (нужно REQUEST_DELETE_PACKAGES). Чужой пакет — нельзя.
            "uninstall_self" -> runIo(result) {
                try {
                    val intent = Intent(Intent.ACTION_DELETE, Uri.parse("package:" + ctx.packageName)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    ctx.startActivity(intent)
                    ok()
                } catch (e: Exception) {
                    err(MigrationErrors.UNAVAILABLE)
                }
            }

            // Р-6 (проект переезда §5): у моста включена «Постоянная сеть» — после «надгробия» служба не поднимется, и при включённой
            // блокировке Android не пустит в интернет совсем. Читаем настройки системы; не прочиталось — «не включена».
            // blocking = мост назначен «постоянной сетью» и блокировка не выключена явно ("0"); неизвестное считаем включённой.
            "always_on_info" -> runIo(result) {
                val cr = ctx.contentResolver
                val app = try { Settings.Secure.getString(cr, "always_on_vpn_app") } catch (e: Exception) { null }
                val lockdown = try { Settings.Secure.getString(cr, "always_on_vpn_lockdown") } catch (e: Exception) { null }
                val ours = app != null && app == ctx.packageName
                ok("always_on" to ours, "blocking" to (ours && lockdown != "0"))
            }

            // Открыть системный экран сетевых подключений (там «Постоянная сеть» выключается у приложения).
            "open_vpn_settings" -> runIo(result) {
                try {
                    ctx.startActivity(Intent(Settings.ACTION_VPN_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    ok()
                } catch (e: Exception) {
                    err(MigrationErrors.UNAVAILABLE)
                }
            }

            // Свободное место на разделе, где лежит [path] (каталог загрузки). Число байт.
            "free_space" -> {
                val path = call.argument<String>("path")
                if (path == null) {
                    result.success(err(MigrationErrors.BAD_ARGUMENTS))
                    return
                }
                runIo(result) {
                    try {
                        ok("free_bytes" to StatFs(existingParent(File(path)).path).availableBytes)
                    } catch (e: Exception) {
                        err(MigrationErrors.INTERNAL)
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun peerInfo(ctx: Context): Map<String, Any?> {
        val peer = BuildConfig.PEER_APP_ID
        val pm = ctx.packageManager
        val signers = PackageManagerPeerSource(pm).signerSha256(peer)
            ?: return ok("installed" to false, "trusted" to false, "version_name" to null)
        val verdict = try {
            ApkVerification.check(ApkFacts(peer, signers), peer, BuildConfig.PEER_CERT_SHA256)
        } catch (e: IllegalArgumentException) {
            ApkVerdict.WRONG_SIGNATURE
        }
        @Suppress("DEPRECATION")
        val version = try { pm.getPackageInfo(peer, 0).versionName } catch (e: Exception) { null }
        return ok("installed" to true, "trusted" to (verdict == ApkVerdict.OK), "version_name" to version)
    }

    private fun existingParent(f: File): File {
        var cur: File? = f
        while (cur != null && !cur.exists()) cur = cur.parentFile
        return cur ?: f
    }

    private fun runIo(result: MethodChannel.Result, block: () -> Map<String, Any?>) {
        io.execute {
            val reply = try {
                block()
            } catch (e: Exception) {
                Log.w(TAG, "channel call failed: ${e.javaClass.simpleName}")
                err(MigrationErrors.INTERNAL)
            }
            main.post { result.success(reply) }
        }
    }

    private fun ok(vararg fields: Pair<String, Any?>): Map<String, Any?> {
        val m = linkedMapOf<String, Any?>(MigrationContract.KEY_OK to true)
        for ((k, v) in fields) m[k] = v
        return m
    }

    private fun err(code: String): Map<String, Any?> =
        linkedMapOf(MigrationContract.KEY_OK to false, MigrationContract.KEY_ERROR to code)

    private companion object {
        const val TAG = "PixellnetBridge"
    }
}
