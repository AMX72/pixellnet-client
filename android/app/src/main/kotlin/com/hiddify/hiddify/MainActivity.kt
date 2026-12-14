package com.hiddify.hiddify

import android.annotation.SuppressLint
import android.content.Intent
import android.Manifest
import android.content.pm.PackageManager
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.MutableLiveData
import androidx.lifecycle.lifecycleScope
import com.hiddify.hiddify.bg.ServiceConnection
import com.hiddify.hiddify.bg.ServiceEventLog
import com.hiddify.hiddify.bg.ServiceNotification
import com.hiddify.hiddify.bg.policy.ServiceEventRules
import com.hiddify.hiddify.bg.policy.ServiceSource
import com.hiddify.hiddify.bg.policy.StartDialogs
import com.hiddify.hiddify.constant.Alert
import com.hiddify.hiddify.constant.ServiceMode
import com.hiddify.hiddify.constant.Status
import com.hiddify.hiddify.migration.platform.MigrationPeerHandler
import com.hiddify.hiddify.migration.TombstoneLinks
import com.hiddify.hiddify.migration.platform.BridgeRuntime
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.LinkedList


class MainActivity : FlutterFragmentActivity(), ServiceConnection.Callback {
    companion object {
        private const val TAG = "ANDROID/MyActivity"
        lateinit var instance: MainActivity

        const val VPN_PERMISSION_REQUEST_CODE = 1001
        const val NOTIFICATION_PERMISSION_REQUEST_CODE = 1010
    }

    private val connection = ServiceConnection(this, this)

    // П-0: кто просил запуск (код из ServiceSource). Диалоги уведомлений и разрешения возвращаются в startService0 позже,
    // поэтому источник ждёт в поле; он уходит службе дополнением к Intent и попадает в запись PXL-SVC.
    @Volatile
    private var startSource = ServiceSource.DART_START

    val logList = LinkedList<String>()
    var logCallback: ((Boolean) -> Unit)? = null
    val serviceStatus = MutableLiveData(Status.Stopped)
    val serviceAlerts = MutableLiveData<ServiceEvent?>(null)

    // T-027 (А2.7): в режиме «надгробие» ссылки pixellnet:// (и остальные наши схемы) уходят новому приложению явным Intent.
    // Обычные ссылки мост обрабатывает сам. Возвращает true, если ссылка переслана (тогда экран не нужен).
    private fun forwardLinkIfTombstone(i: Intent?): Boolean {
        if (i == null) return false
        val data = i.dataString
        if (!TombstoneLinks.shouldForward(BridgeRuntime.isTombstone(this), i.action, data)) return false
        return try {
            startActivity(
                Intent(Intent.ACTION_VIEW, Uri.parse(data)).setPackage(BuildConfig.PEER_APP_ID).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            true
        } catch (e: Exception) {
            Log.w(TAG, "forward to the new app failed: ${e.javaClass.simpleName}")
            false // не вышло — остаётся экран «надгробия»: человек откроет новое приложение кнопкой
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (forwardLinkIfTombstone(intent)) finish()
    }

    override fun onNewIntent(intent: Intent) {
        if (forwardLinkIfTombstone(intent)) return
        super.onNewIntent(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        instance = this
        reconnect()
        flutterEngine.plugins.add(MethodHandler(lifecycleScope))
        flutterEngine.plugins.add(PlatformSettingsHandler())
        flutterEngine.plugins.add(EventHandler())
        flutterEngine.plugins.add(LogHandler())
        // T-027: канал com.hiddify.app/migration. В каждом режиме сборки ровно один обработчик: у моста — его методы
        // (publish_bundle, migration_state, tombstone_release…), у нового приложения — peer_* (звонки мосту, окно удаления).
        if (BridgeRuntime.isBridgeMode()) {
            flutterEngine.plugins.add(com.hiddify.hiddify.migration.platform.BridgeMigrationHandler())
        } else {
            flutterEngine.plugins.add(MigrationPeerHandler())
        }
        // v0.1.102: спросить уведомления один раз при запуске, а не посреди первого подключения
        lifecycleScope.launch {
            delay(1500)
            askNotificationsEarly()
        }
//        flutterEngine.plugins.add(GroupsChannel(lifecycleScope))
//        flutterEngine.plugins.add(ActiveGroupsChannel(lifecycleScope))
//        flutterEngine.plugins.add(StatsChannel(lifecycleScope))
    }

    fun reconnect() {
        connection.reconnect()
    }

    // v0.1.102: системный вопрос «Разрешить уведомления?» посреди первого подключения съедал
    // время ожидания старта ядра → «Непредвиденный сбой: startService - starting background core...»
    // (CHANGELOG 2026-11-14 part 15, 2026-11-21 part 43). Теперь спрашиваем один раз при запуске
    // приложения, а подключение уведомлениями не блокируем: служба работает и без них.
    private val nativePrefs by lazy { getSharedPreferences("pixellnet_native", MODE_PRIVATE) }

    private fun notificationsAskedBefore() = nativePrefs.getBoolean("notifications_asked", false)

    private fun markNotificationsAsked() = nativePrefs.edit().putBoolean("notifications_asked", true).apply()

    private val earlyNotificationPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            Log.d(TAG, "notification permission asked at start: granted=$granted")
        }

    private fun askNotificationsEarly() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (ServiceNotification.checkPermission() || notificationsAskedBefore()) return
        if (!lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) return
        markNotificationsAsked()
        runCatching { earlyNotificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS) }
    }

    // Первое «Подключить» с системным окном: «Запрос на подключение» (разрешение VPN) и на Android 13+ вопрос про уведомления.
    // Человек отвечает секунды, а окно (Dart) ждёт службу ≈ 6 с — раньше сдавалось с «starting background core...», и служба вставала
    // после «Разрешить» без ядра (сборка 0.1.107-2). Метод Dart `start` отвечает: `true` — запуск запрошен, `false` — ждите ответа
    // человека (см. MethodHandler, StartDialogs). Спрашивать — ДО startService: он помечает вопрос про уведомления «заданным».
    @SuppressLint("NewApi")
    fun systemDialogExpected(): Boolean = StartDialogs.expected(
        tombstone = BridgeRuntime.isTombstone(this),
        notificationQuestionPending = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            !ServiceNotification.checkPermission() && !notificationsAskedBefore(),
        vpnMode = Settings.serviceMode == ServiceMode.VPN,
        vpnPermissionMissing = {
            try {
                VpnService.prepare(this) != null
            } catch (e: Exception) {
                // startService0 → prepare() сам покажет причину (alert)
                false
            }
        },
    )

    @SuppressLint("NewApi")
    fun startService(source: String) {
        startSource = source
        // T-027: «надгробие» — связь не запускаем, даже если Dart попросил
        if (BridgeRuntime.isTombstone(this)) {
            Log.w(TAG, "startService refused: the bridge is a tombstone")
            ServiceEventLog.record(ServiceEventRules.TOMBSTONE_REFUSED, source)
            return
        }
        // Прежняя ошибка (отказ в разрешении, сбой прошлого запуска) к новому запуску не относится. LiveData повторяет её каждому новому
        // подписчику, а окно подписывается заново при каждом возврате — в том числе с системного окна, посреди этого самого запуска, —
        // и принимало бы старую ошибку за новую. EventHandler пустое значение пропускает.
        serviceAlerts.value = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !ServiceNotification.checkPermission() &&
            !notificationsAskedBefore()
        ) {
            markNotificationsAsked()
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
            return
        }
        startService0()
    }

    private fun startService0() {
        lifecycleScope.launch(Dispatchers.IO) {
            if (Settings.rebuildServiceMode()) {
                connection.reconnect()
            }
            if (Settings.serviceMode == ServiceMode.VPN) {
                if (prepare()) {
                    return@launch
                }
            }
            val intent = Intent(Application.application, Settings.serviceClass()).putExtra(ServiceSource.EXTRA, startSource)
            withContext(Dispatchers.Main) {
                ContextCompat.startForegroundService(this@MainActivity, intent)
            }
            Settings.startedByUser = true
        }
    }

    private suspend fun prepare() = withContext(Dispatchers.Main) {
        try {
            val intent = VpnService.prepare(this@MainActivity)
            if (intent != null) {
                prepareLauncher.launch(intent)
                true
            } else {
                false
            }
        } catch (e: Exception) {
            onServiceAlert(Alert.RequestVPNPermission, e.message)
            true
        }
    }
    private val notificationPermissionLauncher =
        registerForActivityResult(
            ActivityResultContracts.RequestPermission(),
        ) { isGranted ->
            // v0.1.102: отказ от уведомлений больше не блокирует подключение
            Log.d(TAG, "notification permission at connect: granted=$isGranted")
            startService0()
        }

    private val prepareLauncher =
        registerForActivityResult(
            ActivityResultContracts.StartActivityForResult(),
        ) { result ->
            if (result.resultCode == RESULT_OK) {
                startService0()
            } else {
                onServiceAlert(Alert.RequestVPNPermission, null)
            }
        }

    // v0.1.34: вызывается из PlatformSettingsHandler по MethodChannel "vpn_request_permission".
    // Показывает системный диалог "Разрешить VPN?" и после accept перезапускает сервис.
    // Используется двумя путями:
    //   1. Авто-recover: Flutter получил alert VpnPermissionRevoked → вызывает этот метод
    //   2. Ручной: кнопка "Переподключить" на HomePage
    fun requestVpnPermissionAndRetry() {
        startSource = ServiceSource.DART_RECOVERY
        lifecycleScope.launch(Dispatchers.Main) {
            try {
                val intent = VpnService.prepare(this@MainActivity)
                if (intent != null) {
                    // Разрешение отозвано — показываем системный диалог.
                    prepareForRetryLauncher.launch(intent)
                } else {
                    // Уже есть разрешение — сразу стартуем.
                    startService0()
                }
            } catch (e: Exception) {
                onServiceAlert(Alert.RequestVPNPermission, e.message)
            }
        }
    }

    private val prepareForRetryLauncher =
        registerForActivityResult(
            ActivityResultContracts.StartActivityForResult(),
        ) { result ->
            if (result.resultCode == RESULT_OK) {
                // Юзер нажал "Разрешить" → запускаем сервис.
                startService0()
            } else {
                // Юзер отказал — показываем стандартный alert.
                onServiceAlert(Alert.RequestVPNPermission, null)
            }
        }

    override fun onServiceStatusChanged(status: Status) {
        serviceStatus.postValue(status)
    }

    override fun onServiceAlert(type: Alert, message: String?) {
        serviceAlerts.postValue(ServiceEvent(Status.Stopped, type, message))
    }




    override fun onDestroy() {
        connection.disconnect()
        super.onDestroy()
    }

    @SuppressLint("NewApi")
    private fun grantNotificationPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_PERMISSION_REQUEST_CODE
            )
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        if (requestCode == NOTIFICATION_PERMISSION_REQUEST_CODE) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                startService(startSource)
            } else onServiceAlert(Alert.RequestNotificationPermission, null)
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == VPN_PERMISSION_REQUEST_CODE) {
            if (resultCode == RESULT_OK) startService(startSource)
            else onServiceAlert(Alert.RequestVPNPermission, null)
        } else if (requestCode == NOTIFICATION_PERMISSION_REQUEST_CODE) {
            if (resultCode == RESULT_OK) startService(startSource)
            else onServiceAlert(Alert.RequestNotificationPermission, null)
        }
    }
}
