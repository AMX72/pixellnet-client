package com.hiddify.hiddify

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AppOpsManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.telephony.ServiceState
import android.telephony.SignalStrength
import android.telephony.TelephonyManager
import android.util.Base64
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import com.google.gson.Gson
import com.google.gson.annotations.SerializedName
import com.hiddify.hiddify.Application.Companion.packageManager
import com.hiddify.hiddify.bg.ServiceEventLog
import com.hiddify.hiddify.migration.platform.ApkInspector
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.StandardMethodCodec
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.launch
import java.io.ByteArrayOutputStream


class PlatformSettingsHandler : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware,
    PluginRegistry.ActivityResultListener {
    private var channel: MethodChannel? = null
    private var activity: Activity? = null
    private lateinit var ignoreRequestResult: MethodChannel.Result

    companion object {
        const val channelName = "com.hiddify.app/platform"

        const val REQUEST_IGNORE_BATTERY_OPTIMIZATIONS = 44

        // v0.1.31: notification для in-app APK download progress.
        // Юзер может свернуть приложение — Android не убьёт download т.к.
        // notification закрепляет процесс в foreground-like state.
        const val UPDATE_NOTIF_CHANNEL_ID = "pixellnet_updater"
        const val UPDATE_NOTIF_ID = 42

        val gson = Gson()

        enum class Trigger(val method: String) {
            IsIgnoringBatteryOptimizations("is_ignoring_battery_optimizations"),
            RequestIgnoreBatteryOptimizations("request_ignore_battery_optimizations"),
            GetInstalledPackages("get_installed_packages"),
            GetPackagesIcon("get_package_icon"),
            CanRequestPackageInstalls("can_request_package_installs"),
            OpenInstallUnknownAppsSettings("open_install_unknown_apps_settings"),
            // v0.1.31: download UI hooks
            DownloadProgressStart("download_progress_start"),
            DownloadProgressUpdate("download_progress_update"),
            DownloadProgressDone("download_progress_done"),
            OemInfo("oem_info"),
            // v0.1.33: cell-tower vs VPN broken diagnostics
            NetworkDiagnostics("network_diagnostics"),
            // v0.1.34: запросить VPN разрешение заново и перезапустить сервис.
            // Flutter вызывает это при автодетекте "permission denied" и по кнопке.
            VpnRequestPermission("vpn_request_permission"),
            // v0.1.101: «чтобы VPN не выключался» — состояние работы в фоне и
            // переход на экраны производителя (MIUI, EMUI, ColorOS, Funtouch).
            BackgroundStatus("background_status"),
            OpenBackgroundSettings("open_background_settings"),
            // 0.1.105: ANDROID_ID для device_id пробного периода (раньше был Build.ID —
            // одинаков у всех телефонов одной прошивки). Имя метода — ровно "getAndroidId".
            GetAndroidId("getAndroidId"),
            // T-027: какой это режим сборки (мост или новое приложение) и кто второй в паре. Читается из BuildConfig.
            BuildInfo("build_info"),
            // T-027: проверка скачанного APK до установки: пакет и подпись. target = "self" (обновлятор) | "peer" (мост → новое).
            VerifyApk("verify_apk"),
            // П-0: последние записи «кто запускал и останавливал службу связи» (список строк) — для окна диагностики.
            ServiceEvents("service_events"),
        }

        // MIUI: скрытая операция AppOps «Автозапуск» (видна как MIUIOP(10008)).
        const val MIUI_OP_AUTO_START = 10008
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        val taskQueue = flutterPluginBinding.binaryMessenger.makeBackgroundTaskQueue()
        channel = MethodChannel(
            flutterPluginBinding.binaryMessenger,
            channelName,
            StandardMethodCodec.INSTANCE,
            taskQueue
        )
        channel!!.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivity() {
        activity = null
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == REQUEST_IGNORE_BATTERY_OPTIMIZATIONS) {
            ignoreRequestResult.success(resultCode == Activity.RESULT_OK)
            return true
        }
        return false
    }

    data class AppItem(
        @SerializedName("package-name") val packageName: String,
        @SerializedName("name") val name: String,
        @SerializedName("is-system-app") val isSystemApp: Boolean
    )

    @SuppressLint("BatteryLife")
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            Trigger.IsIgnoringBatteryOptimizations.method -> {
                result.runCatching {
                    success(
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            Application.powerManager.isIgnoringBatteryOptimizations(Application.application.packageName)
                        } else {
                            true
                        }
                    )
                }
            }

            Trigger.RequestIgnoreBatteryOptimizations.method -> {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                    return result.success(true)
                }
                val intent = Intent(
                    android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:${Application.application.packageName}")
                )
                ignoreRequestResult = result
                activity?.startActivityForResult(intent, REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
            }

            Trigger.CanRequestPackageInstalls.method -> {
                result.runCatching {
                    success(
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            Application.application.packageManager.canRequestPackageInstalls()
                        } else {
                            true
                        }
                    )
                }
            }

            Trigger.OpenInstallUnknownAppsSettings.method -> {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                    return result.success(true)
                }
                runCatching {
                    val intent = Intent(
                        android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:${Application.application.packageName}")
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    (activity ?: Application.application).startActivity(intent)
                    result.success(true)
                }.onFailure { result.error("OPEN_SETTINGS_FAILED", it.message, null) }
            }

            Trigger.GetInstalledPackages.method -> {
                GlobalScope.launch {
                    result.runCatching {
                        val flag = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                            PackageManager.GET_PERMISSIONS or PackageManager.MATCH_UNINSTALLED_PACKAGES
                        } else {
                            @Suppress("DEPRECATION")
                            PackageManager.GET_PERMISSIONS or PackageManager.GET_UNINSTALLED_PACKAGES
                        }
                        val installedPackages =
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                packageManager.getInstalledPackages(
                                    PackageManager.PackageInfoFlags.of(
                                        flag.toLong()
                                    )
                                )
                            } else {
                                @Suppress("DEPRECATION")
                                packageManager.getInstalledPackages(flag)
                            }
                        val list = mutableListOf<AppItem>()
                        installedPackages.forEach {
                            if (it.packageName != Application.application.packageName &&
                                (it.requestedPermissions?.contains(Manifest.permission.INTERNET) == true
                                        || it.packageName == "android")
                            ) {
                                list.add(
                                    AppItem(
                                        it.packageName,
                                        it.applicationInfo?.loadLabel(packageManager).toString(),
                                        (it.applicationInfo?.flags?.and(ApplicationInfo.FLAG_SYSTEM) == 1)
                                    )
                                )
                            }
                        }
                        list.sortBy { it.name }
                        success(gson.toJson(list))
                    }
                }
            }

            Trigger.GetPackagesIcon.method -> {
                result.runCatching {
                    val args = call.arguments as Map<*, *>
                    val packageName =
                        args["packageName"] as String
                    val drawable = packageManager.getApplicationIcon(packageName)
                    val bitmap = Bitmap.createBitmap(
                        drawable.intrinsicWidth,
                        drawable.intrinsicHeight,
                        Bitmap.Config.ARGB_8888
                    )
                    val canvas = Canvas(bitmap)
                    drawable.setBounds(0, 0, canvas.width, canvas.height)
                    drawable.draw(canvas)
                    val byteArrayOutputStream = ByteArrayOutputStream()
                    bitmap.compress(Bitmap.CompressFormat.PNG, 100, byteArrayOutputStream)
                    val base64: String =
                        Base64.encodeToString(byteArrayOutputStream.toByteArray(), Base64.NO_WRAP)
                    success(base64)
                }
            }

            Trigger.DownloadProgressStart.method -> {
                val version = call.argument<String>("version") ?: "?"
                showDownloadNotification(version, 0)
                result.success(true)
            }

            Trigger.DownloadProgressUpdate.method -> {
                val version = call.argument<String>("version") ?: "?"
                val percent = call.argument<Int>("percent") ?: 0
                showDownloadNotification(version, percent)
                result.success(true)
            }

            Trigger.DownloadProgressDone.method -> {
                cancelDownloadNotification()
                result.success(true)
            }

            Trigger.OemInfo.method -> {
                val info = mapOf(
                    "manufacturer" to (Build.MANUFACTURER ?: "").lowercase(),
                    "brand" to (Build.BRAND ?: "").lowercase(),
                    "model" to (Build.MODEL ?: ""),
                    "sdk" to Build.VERSION.SDK_INT,
                )
                result.success(gson.toJson(info))
            }

            Trigger.ServiceEvents.method -> {
                result.success(ServiceEventLog.lines())
            }

            Trigger.NetworkDiagnostics.method -> {
                result.success(gson.toJson(collectNetworkDiagnostics()))
            }

            // v0.1.34: Flutter запрашивает показ системного диалога VPN permission.
            // MainActivity.requestVpnPermissionAndRetry() делает prepare() и запускает
            // prepareLauncher → после RESULT_OK автоматически стартует сервис.
            // result.success(true) возвращается сразу (диалог асинхронный).
            Trigger.VpnRequestPermission.method -> {
                try {
                    MainActivity.instance.requestVpnPermissionAndRetry()
                    result.success(true)
                } catch (e: Exception) {
                    result.error("VPN_PERMISSION_ERROR", e.message, null)
                }
            }

            Trigger.BackgroundStatus.method -> {
                result.runCatching { success(gson.toJson(collectBackgroundStatus())) }
            }

            Trigger.OpenBackgroundSettings.method -> {
                val kind = call.argument<String>("kind") ?: "autostart"
                result.runCatching { success(openBackgroundSettings(kind)) }
            }

            // 0.1.105: String ANDROID_ID или null при любой ошибке. Без новых разрешений.
            // Полное имя android.provider.Settings — в пакете есть свой объект Settings.
            Trigger.GetAndroidId.method -> {
                val androidId: String? = try {
                    android.provider.Settings.Secure.getString(
                        (activity?.applicationContext ?: Application.application).contentResolver,
                        android.provider.Settings.Secure.ANDROID_ID,
                    )
                } catch (e: Exception) {
                    null
                }
                result.success(androidId)
            }

            // T-027 (А2.7): режим сборки из BuildConfig — Dart по нему решает, мост это или новое приложение.
            Trigger.BuildInfo.method -> {
                result.success(
                    mapOf(
                        "mode" to BuildConfig.PIXELLNET_MODE,
                        "application_id" to BuildConfig.APPLICATION_ID,
                        "peer_app_id" to BuildConfig.PEER_APP_ID,
                        "version_name" to BuildConfig.VERSION_NAME,
                        // Подпись значка так, как её показывает телефон (по языку телефона): в текстах `$oldName`
                        "app_label" to (try {
                            Application.packageManager.getApplicationLabel(Application.application.applicationInfo).toString()
                        } catch (e: Exception) {
                            ""
                        }),
                    ),
                )
            }

            // T-027 (А2.7): getPackageArchiveInfo(..., GET_SIGNING_CERTIFICATES) → пакет и подпись файла. Что ждём — зашито в сборку
            // (target выбирает только «своё» или «второе приложение пары»). Не прошло — файл удаляется. Ответ: ok, verdict, version_name, deleted.
            Trigger.VerifyApk.method -> {
                val path = call.argument<String>("path")
                val target = ApkInspector.Target.fromWire(call.argument<String>("target"))
                if (path == null || target == null) {
                    result.success(mapOf("ok" to false, "verdict" to "bad_arguments"))
                } else {
                    GlobalScope.launch {
                        val reply = try {
                            val r = ApkInspector.verifyAndDelete(activity?.applicationContext ?: Application.application, path, target)
                            mapOf(
                                "ok" to (r.verdict.wire == "ok"),
                                "verdict" to r.verdict.wire,
                                "version_name" to r.versionName,
                                "deleted" to r.deleted,
                            )
                        } catch (e: Exception) {
                            mapOf("ok" to false, "verdict" to "internal")
                        }
                        android.os.Handler(android.os.Looper.getMainLooper()).post { result.success(reply) }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    // v0.1.101: производитель → какой экран «работы в фоне» у него есть.
    // MIUI/HyperOS ночью убивает VPN (ScreenOffCPUCheckKill, CHANGELOG 2026-11-21 part 42),
    // а без «Автозапуска» он уже не поднимается. Разрешить это может только юзер —
    // приложение лишь открывает нужный экран.
    private fun oemFamily(): String {
        val m = (Build.MANUFACTURER ?: "").lowercase()
        val b = (Build.BRAND ?: "").lowercase()
        return when {
            m.contains("xiaomi") || b in setOf("xiaomi", "redmi", "poco") -> "xiaomi"
            m.contains("huawei") || b == "huawei" -> "huawei"
            m.contains("honor") || b == "honor" -> "honor"
            m.contains("samsung") -> "samsung"
            m.contains("oppo") || m.contains("realme") || m.contains("oneplus") ||
                b in setOf("oppo", "realme", "oneplus") -> "oppo"
            m.contains("vivo") || b in setOf("vivo", "iqoo") -> "vivo"
            else -> "other"
        }
    }

    private fun collectBackgroundStatus(): Map<String, Any> {
        val ctx = Application.application
        val batteryOk = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            runCatching { Application.powerManager.isIgnoringBatteryOptimizations(ctx.packageName) }
                .getOrDefault(false)
        } else true
        val family = oemFamily()
        return mapOf(
            "oem" to family,
            "battery_ok" to batteryOk,
            "autostart" to if (family == "xiaomi") miuiAutostartState(ctx) else "unknown",
            "sdk" to Build.VERSION.SDK_INT,
        )
    }

    // "allowed" / "denied" / "unknown" (если MIUI не даёт прочитать операцию).
    private fun miuiAutostartState(ctx: Context): String = try {
        val ops = ctx.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
        val m = AppOpsManager::class.java.getMethod(
            "checkOpNoThrow", Int::class.javaPrimitiveType, Int::class.javaPrimitiveType, String::class.java
        )
        val mode = m.invoke(ops, MIUI_OP_AUTO_START, android.os.Process.myUid(), ctx.packageName) as Int
        if (mode == AppOpsManager.MODE_ALLOWED) "allowed" else "denied"
    } catch (e: Throwable) {
        "unknown"
    }

    // kind: "autostart" (автозапуск / запуск приложений) или "battery" (экономия батареи).
    // true — открыт экран производителя; false — открыта страница «О приложении» (запасной путь).
    private fun openBackgroundSettings(kind: String): Boolean {
        val pkg = Application.application.packageName
        fun comp(p: String, c: String) = Intent().setComponent(ComponentName(p, c))
        val candidates: List<Intent> = when (oemFamily() to kind) {
            "xiaomi" to "autostart" -> listOf(
                comp("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"),
            )
            "xiaomi" to "battery" -> listOf(
                comp("com.miui.powerkeeper", "com.miui.powerkeeper.ui.HiddenAppsConfigActivity")
                    .putExtra("package_name", pkg).putExtra("package_label", "PIXELLNET"),
            )
            "huawei" to "autostart", "huawei" to "battery" -> listOf(
                comp("com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
                comp("com.huawei.systemmanager", "com.huawei.systemmanager.appcontrol.activity.StartupAppControlActivity"),
                comp("com.huawei.systemmanager", "com.huawei.systemmanager.optimize.process.ProtectActivity"),
            )
            "honor" to "autostart", "honor" to "battery" -> listOf(
                comp("com.hihonor.systemmanager", "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
                comp("com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
            )
            "oppo" to "autostart", "oppo" to "battery" -> listOf(
                comp("com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"),
                comp("com.coloros.safecenter", "com.coloros.safecenter.startupapp.StartupAppListActivity"),
                comp("com.oplus.safecenter", "com.oplus.safecenter.permission.startup.StartupAppListActivity"),
                comp("com.oppo.safe", "com.oppo.safe.permission.startup.StartupAppListActivity"),
            )
            "vivo" to "autostart", "vivo" to "battery" -> listOf(
                comp("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"),
                comp("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager"),
                comp("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity"),
            )
            else -> emptyList()
        }
        for (intent in candidates) {
            if (startSettingsActivity(intent)) return true
        }
        val fallback = if (kind == "battery" && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Intent(android.provider.Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
        } else {
            Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$pkg"))
        }
        if (!startSettingsActivity(fallback)) {
            startSettingsActivity(Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$pkg")))
        }
        return false
    }

    private fun startSettingsActivity(intent: Intent): Boolean = try {
        val a = activity
        if (a != null) a.startActivity(intent)
        else Application.application.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        true
    } catch (e: Throwable) {
        false
    }

    // v0.1.33: диагностика "нет вышки" vs "VPN сломан". Возвращает enum:
    //   ok — cellular ИЛИ Wi-Fi работает + interfaces up
    //   no_cell_signal — SIM активна, но SERVICE_STATE_OUT_OF_SERVICE
    //                    (оператор выключил вышку — СВО в районе моста/нефтебазы)
    //   cell_signal_but_no_data — вышка есть, packets не идут (VPN сломан ИЛИ
    //                             ISP DPI режет)
    //   wifi_only — только Wi-Fi, cellular не подключен
    //   unknown — permission missing или API error
    //
    // Ключевая тонкость: getActiveNetwork() при поднятом VPN вернёт VPN-сеть.
    // Underlying cellular ищем через cm.allNetworks фильтром по TRANSPORT_CELLULAR
    // && !TRANSPORT_VPN.
    private fun collectNetworkDiagnostics(): Map<String, Any> {
        val ctx = Application.application
        val result = mutableMapOf<String, Any>(
            "state" to "unknown",
            "has_wifi" to false,
            "has_cellular" to false,
            "cellular_has_signal" to false,
            "service_state" to -1,
            "signal_rsrp" to Int.MIN_VALUE,
        )

        try {
            val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return result
            val networks = cm.allNetworks
            var hasWifi = false
            var hasCellular = false
            var cellularValidated = false

            for (n in networks) {
                val caps = cm.getNetworkCapabilities(n) ?: continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) hasWifi = true
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) {
                    hasCellular = true
                    if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) {
                        cellularValidated = true
                    }
                }
            }
            result["has_wifi"] = hasWifi
            result["has_cellular"] = hasCellular

            // Wi-Fi есть — cellular не важно, «нет вышки» не про этот случай
            if (hasWifi) {
                result["state"] = "ok"
                return result
            }

            // Без permission READ_PHONE_STATE — не можем точно сказать про вышку.
            // Fallback на ConnectivityManager: если hasCellular=false и hasWifi=false
            // → скорее всего вышка выключена (или самолётный режим).
            val hasPhonePerm = ctx.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) ==
                    PackageManager.PERMISSION_GRANTED

            if (!hasPhonePerm) {
                result["state"] = when {
                    hasCellular && cellularValidated -> "ok"
                    hasCellular && !cellularValidated -> "cell_signal_but_no_data"
                    else -> "no_cell_signal"
                }
                return result
            }

            // С permission — уточняем через TelephonyManager
            val tm = ctx.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager
                ?: return result
            val ss = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) tm.serviceState else null
            val svcState = ss?.state ?: -1
            result["service_state"] = svcState

            // RSRP только на Android 10+
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val sig = tm.signalStrength
                val cellLte = sig?.getCellSignalStrengths(
                    android.telephony.CellSignalStrengthLte::class.java
                )?.firstOrNull()
                val rsrp = cellLte?.rsrp ?: Int.MIN_VALUE
                if (rsrp != Int.MAX_VALUE) {
                    result["signal_rsrp"] = rsrp
                }
                result["cellular_has_signal"] = rsrp != Int.MIN_VALUE &&
                        rsrp != Int.MAX_VALUE && rsrp > -130
            }

            result["state"] = when {
                svcState == ServiceState.STATE_POWER_OFF -> "no_cell_signal"
                svcState == ServiceState.STATE_OUT_OF_SERVICE -> "no_cell_signal"
                svcState == ServiceState.STATE_EMERGENCY_ONLY -> "no_cell_signal"
                hasCellular && cellularValidated -> "ok"
                hasCellular -> "cell_signal_but_no_data"
                else -> "no_cell_signal"
            }
        } catch (e: Exception) {
            result["error"] = e.message ?: "unknown"
        }
        return result
    }

    // v0.1.31: notification helpers — простой прогресс-бар для download.
    // POST_NOTIFICATIONS permission на Android 13+ может отсутствовать — тогда
    // silently skip (не критично, скачивание всё равно идёт).
    // 0.1.106: тексты — из ресурсов строк (res/values*/strings.xml, 21 язык по языку телефона).
    // Канал создаём заново, если у него другое имя или описание: так у тех, у кого канал уже
    // создан с русским именем, имя сменится на язык телефона (Android обновляет имя и описание
    // существующего канала, важность не меняет). Проверка нужна, чтобы не вызывать
    // createNotificationChannel на каждое обновление полосы загрузки.
    private fun ensureNotifChannel(ctx: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
            val name = ctx.getString(R.string.update_channel_name)
            val desc = ctx.getString(R.string.update_channel_description)
            val old = nm.getNotificationChannel(UPDATE_NOTIF_CHANNEL_ID)
            if (old == null || old.name?.toString() != name || old.description != desc) {
                val ch = NotificationChannel(
                    UPDATE_NOTIF_CHANNEL_ID,
                    name,
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = desc
                    setShowBadge(false)
                }
                nm.createNotificationChannel(ch)
            }
        }
    }

    private fun showDownloadNotification(version: String, percent: Int) {
        val ctx = Application.application
        ensureNotifChannel(ctx)
        val builder = NotificationCompat.Builder(ctx, UPDATE_NOTIF_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(ctx.getString(R.string.update_download_title, version))
            .setContentText(
                if (percent > 0) "$percent%" else ctx.getString(R.string.update_download_connecting)
            )
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setProgress(100, percent.coerceIn(0, 100), percent <= 0)
        runCatching {
            NotificationManagerCompat.from(ctx).notify(UPDATE_NOTIF_ID, builder.build())
        }
    }

    private fun cancelDownloadNotification() {
        runCatching {
            NotificationManagerCompat.from(Application.application).cancel(UPDATE_NOTIF_ID)
        }
    }
}