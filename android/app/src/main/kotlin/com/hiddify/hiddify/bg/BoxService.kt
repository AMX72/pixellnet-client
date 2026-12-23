package com.hiddify.hiddify.bg

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.MutableLiveData
import com.hiddify.hiddify.Application
import com.hiddify.hiddify.R
import com.hiddify.hiddify.Settings
import com.hiddify.hiddify.constant.Action
import com.hiddify.hiddify.constant.Alert
import com.hiddify.hiddify.constant.Status
import com.hiddify.hiddify.bg.policy.StartPolicy
import com.hiddify.hiddify.bg.policy.ServiceEventRules
import com.hiddify.hiddify.bg.policy.ServiceSource
import com.hiddify.hiddify.bg.policy.SystemStartGuard
import com.hiddify.hiddify.migration.platform.BridgeRuntime
import com.hiddify.core.mobile.SetupOptions

import go.Seq
import com.hiddify.core.libbox.Libbox
import com.hiddify.core.mobile.Mobile


import com.hiddify.core.libbox.CommandServer
import com.hiddify.core.libbox.CommandServerHandler
import com.hiddify.core.libbox.Notification
import com.hiddify.core.libbox.PlatformInterface
import com.hiddify.core.libbox.SystemProxyStatus
import com.hiddify.hiddify.BuildConfig
import com.hiddify.hiddify.MainActivity
import com.hiddify.hiddify.constant.Bugs
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import java.io.File

class BoxService(
        private val service: Service,
        private val platformInterface: PlatformInterface
)  {

    companion object {
        private const val TAG = "A/BoxService"

        // T-027, 7б: причины записи для окна (Settings.systemStartRefusedReason)
        private const val REFUSED_LIMIT = "limit"
        private const val REFUSED_FOREGROUND_DENIED = "foreground_denied"

        private var initializeOnce = false
        private lateinit var workingDir: File
        private fun initialize() {
            System.setProperty("GODEBUG", "efence=1,stacktraceback=2");
            System.setProperty("GOGC", "off");
            if (initializeOnce) return
            val baseDir = Application.application.filesDir

            baseDir.mkdirs()
            workingDir = Application.application.getExternalFilesDir(null) ?: return
            workingDir.mkdirs()
            val tempDir = Application.application.cacheDir
            tempDir.mkdirs()
            Log.d(TAG, "base dir: ${baseDir.path}")
            Log.d(TAG, "working dir: ${workingDir.path}")
            Log.d(TAG, "temp dir: ${tempDir.path}")

//
            //Mobile.setup(baseDir.path, workingDir.path, tempDir.path,  2L ,"127.0.0.1:{Setting}","",false,this)
//            Libbox.setup(baseDir.path, workingDir.path, tempDir.path, false)

//            Libbox.setup(SetupOptions().also {
//                it.basePath = baseDir.path
//                it.workingPath = workingDir.path
//                it.tempPath = tempDir.path
//                it.fixAndroidStack = Bugs.fixAndroidStack
//
//            })
            Libbox.redirectStderr(File(Settings.workingDir, "stderr.log").path)
            initializeOnce = true
            return
        }

        fun start(source: String) {
            // T-027: мост в режиме «надгробие» связь не поднимает (плитка, автозапуск после перезагрузки и т. п.)
            if (BridgeRuntime.isTombstone(Application.application)) {
                Log.w(TAG, "start refused: the bridge is a tombstone")
                ServiceEventLog.record(ServiceEventRules.TOMBSTONE_REFUSED, ServiceSource.normalize(source))
                return
            }
            val intent = runBlocking {
                withContext(Dispatchers.IO) {
                    Intent(Application.application, Settings.serviceClass()).putExtra(ServiceSource.EXTRA, ServiceSource.normalize(source))
                }
            }
            ContextCompat.startForegroundService(Application.application, intent)
        }

        fun stop(source: String) {
            Application.application.sendBroadcast(
                    Intent(Action.SERVICE_CLOSE).setPackage(
                            Application.application.packageName
                    ).putExtra(ServiceSource.EXTRA, ServiceSource.normalize(source))
            )
        }

        /** T-027: приложение сообщает, ответил ли выбранный канал (метод канала `link_state`). Доходит до приёмника ниже. */
        fun reportLink(answered: Boolean) {
            Application.application.sendBroadcast(
                    Intent(Action.LINK_STATE).setPackage(
                            Application.application.packageName
                    ).putExtra(Action.EXTRA_LINK_ANSWERED, answered)
            )
        }


    }

    var fileDescriptor: ParcelFileDescriptor? = null

    private val status = MutableLiveData(Status.Stopped)
    private val binder = ServiceBinder(status)
    private val notification = ServiceNotification(status, service)
    // T-027, 7б: прибор «куда уходит процессор при выключенном экране» (файл cpu-trace.log)
    private val cpuTrace = CpuTraceRunner(service) { notification.isPolling() }
    // T-027, 7б, (а): не больше 3 запусков системой за 15 минут (журнал — в настройках, переживает смерть процесса)
    private val startGuard = SystemStartGuard(SettingsStartLedger)
    private var stableResetJob: Job? = null
    // T-027 (находки 1–2 каталога В5.9): «Работает» в уведомлении — только когда выбранный канал ответил (сообщает Dart).
    private val link = LinkAnswer()
    // T-027 (сверка с ядром, п. 19): остановка пришла, пока служба ещё поднималась. Mobile.setup прервать нельзя, и он, закончив
    // уже после Mobile.close, оставил бы поднятый gRPC-сервер ядра и объявил службу запущенной. Ставится в stopService(),
    // сбрасывается новым запуском (onStartCommand); проверяется в startService() сразу после setup.
    @Volatile
    private var stopRequested = false
//    private var boxService: BoxService? = null
    private var commandServer: CommandServer? = null
    private var receiverRegistered = false
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                Action.SERVICE_CLOSE -> {
                    stopFrom(ServiceSource.normalize(intent.getStringExtra(ServiceSource.EXTRA)))
                }

                Action.LINK_STATE -> {
                    onLinkReported(intent.getBooleanExtra(Action.EXTRA_LINK_ANSWERED, false))
                }

                PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        serviceUpdateIdleMode()
                    }
                }

                // T-038, A3: один пересчёт «какую сеть знает ядро» на включение экрана; ядро повтор того же интерфейса отбрасывает
                Intent.ACTION_SCREEN_ON -> {
                    DefaultNetworkMonitor.recheckNow()
                }
            }
        }
    }
    


    private var activeProfileName = ""
    private suspend fun startService() {
        try {
            status.postValue(Status.Starting)
            Log.d(TAG, "starting service")
            // T-027, 7б: система могла не пустить службу на передний план (липкий перезапуск из фона, API 31+) — тогда
            // ядро не поднимаем, службу останавливаем и оставляем окну запись
            val foregroundAllowed = withContext(Dispatchers.Main) {
                notification.show(activeProfileName, R.string.status_starting)
            }
            if (!foregroundAllowed) {
                giveUpStart(REFUSED_FOREGROUND_DENIED)
                return
            }

            val selectedConfigPath = Settings.activeConfigPath
            if (selectedConfigPath.isBlank()) {
                stopAndAlert(Alert.EmptyConfiguration)
                return
            }

            activeProfileName = Settings.activeProfileName

            withContext(Dispatchers.Main) {
                notification.show(activeProfileName, R.string.status_starting)
                binder.broadcast {
                    it.onServiceResetLogs(listOf())
                }
            }

            DefaultNetworkMonitor.start()
            Libbox.setMemoryLimit(!Settings.disableMemoryLimit)
            // v0.1.93: при быстром перезапуске (смена ключа) предыдущее ядро может ещё
            // закрываться и держать gRPC-порт → Mobile.setup падал, юзер видел
            // «Непредвиденный сбой: createService». Повторяем до 5 раз, добивая остатки.
            // T-027, Б-1: без пароля ядро не поднимает вход gRPC (v2/grpcguard). Пароль один на установку и берётся здесь же:
            // служба, поднятая системой без окна, создаёт его сама. Не получили — ядро не запускаем, значение в журнал не пишем.
            val grpcSecret = try {
                GrpcSecret.get()
            } catch (e: Exception) {
                Log.e(TAG, "grpc secret unavailable")
                stopAndAlert(Alert.CreateService, "grpc secret unavailable")
                return
            }
            var setupError: Exception? = null
            for (attempt in 1..5) {
                try {
                    Mobile.setup(
                        SetupOptions().also {
                            it.basePath = Settings.baseDir
                            it.workingDir = Settings.workingDir
                            it.tempDir = Settings.tempDir
                            it.fixAndroidStack = com.hiddify.hiddify.bg.Bugs.fixAndroidStack
                            it.mode=4L//mode.toLong()
                            it.listen= "127.0.0.1:${Settings.grpcServiceModePort}"
                            it.secret = grpcSecret
                            it.debug = Settings.debugMode
                        },platformInterface)
                    setupError = null
                    break
                } catch (e: Exception) {
                    setupError = e
                    Log.w(TAG, "Mobile.setup attempt $attempt failed: ${e.message}")
                    runCatching { Mobile.close(4L) }
                    delay(500L)
                }
            }
            if (setupError != null) {
                stopAndAlert(Alert.CreateService, setupError.message)
                return
            }
            if (stopRequested) {
                Log.w(TAG, "stop requested while the core was being set up: closing it again, not announcing Started")
                runCatching { Mobile.close(4L) }
                return
            }
            status.postValue(Status.Started)
            cpuTrace.start()
            scheduleStableReset()

            if (Settings.startCoreAfterStartingService){
                Mobile.start("","")
                }
//            if (delayStart) {
//                delay(1000L)
//            }

//            newService.start()
//            boxService = newService
//            commandServer?.setService(boxService)


            // T-027: здесь было безусловное «Работает» (status_started) — сразу после Mobile.setup, ещё до запуска ядра.
            // Теперь строка зависит от ответа канала. Status.Started выше НЕ трогаем: это «службу можно остановить»
            // (плитка и ярлык гасят связь по нему), он не должен ждать канал.
            withContext(Dispatchers.Main) {
                notification.show(activeProfileName, statusText())
            }
            notification.start()
        } catch (e: Exception) {
            stopAndAlert(Alert.StartService, e.message)
            return
        }
    }

    /** Строка уведомления: «Запуск…» пока канал не ответил, «Работает» — когда ответил. */
    private fun statusText(): Int =
        if (link.answered) R.string.status_started else R.string.status_starting

    private fun onLinkReported(answered: Boolean) {
        if (!link.report(answered)) return
        // Пока служба не поднята или уже останавливается, уведомления нет или оно уходит: строку подхватит startService()
        if (status.value == Status.Started) {
            notification.show(activeProfileName, statusText())
        }
    }

    /**
     * T-027, 7б: служба не смогла встать на передний план. Ядро не поднято; гасим службу целиком (`stopSelf` сильнее
     * возвращённого ранее `START_STICKY`: остановленную службу система не перезапускает) и пишем причину для окна.
     * Флаг «запускал человек» не трогаем: это не его остановка, следующая загрузка или нажатие всё поднимут.
     */
    private suspend fun giveUpStart(reason: String) {
        Log.w(TAG, "start given up: $reason")
        ServiceEventLog.record(ServiceEventRules.STOP, ServiceSource.normalize(reason))
        Settings.recordSystemStartRefused(reason, System.currentTimeMillis())
        withContext(Dispatchers.Main) {
            if (receiverRegistered) {
                service.unregisterReceiver(receiver)
                receiverRegistered = false
            }
            status.value = Status.Stopped
            service.stopSelf()
        }
    }

    /** T-027, 7б: ядро проработало 10 минут подряд — журнал системных запусков обнуляем. */
    @OptIn(DelicateCoroutinesApi::class)
    private fun scheduleStableReset() {
        stableResetJob?.cancel()
        stableResetJob = GlobalScope.launch(Dispatchers.IO) {
            delay(SystemStartGuard.STABLE_AFTER_MS)
            if (status.value == Status.Started && !stopRequested) {
                startGuard.reset()
            }
        }
    }

    fun serviceReload() {
        runBlocking {
            serviceReload0()
        }
    }

    suspend fun serviceReload0() {
        notification.close()
        status.postValue(Status.Starting)

        val pfd = fileDescriptor
        if (pfd != null) {
            pfd.close()
            fileDescriptor = null
        }
        
//        boxService?.apply {
//            runCatching {
//                close()
//            }.onFailure {
//                writeLog("service: error when closing: $it")
//            }
//            Seq.destroyRef(refnum)
//        }
        Mobile.stop()
//        boxService = null
        
            startService()
        
    }

    fun getSystemProxyStatus(): SystemProxyStatus {
        val status = SystemProxyStatus()
        if (service is VPNService) {
            status.available = service.systemProxyAvailable
            status.enabled = service.systemProxyEnabled
        }
        return status
    }

    fun setSystemProxyEnabled(isEnabled: Boolean) {
        serviceReload()
    }

    @RequiresApi(Build.VERSION_CODES.M)
    private fun serviceUpdateIdleMode() {
        if (Application.powerManager.isDeviceIdleMode) {
//            boxService?.pause()
            //Mobile.pause()
        } else {
            Mobile.wake()
            // T-038, A3: Mobile.wake() сеть заново не проверяет; после Doze ядро могло остаться на прежнем состоянии сети
            DefaultNetworkMonitor.recheckNow()
//            boxService?.wake()
        }
    }

    /**
     * П-0: единственный вход в [stopService] — запись «кто остановил» делается ДО самой остановки (процесс может умереть на
     * её середине). Службу, которая и так стоит, пишем как `stop_skip`: просьба пришла, делать нечего.
     */
    private fun stopFrom(source: String) {
        ServiceEventLog.record(ServiceEventRules.forStop(status.value == Status.Stopped), source)
        stopService()
    }

    /** П-0: кто запустил службу — по тому, что пришло в `onStartCommand` (правило — `ServiceSource.ofStart`). */
    private fun sourceOf(intent: Intent?): String = ServiceSource.ofStart(
        intentIsNull = intent == null,
        isServiceInterface = intent?.action == VpnService.SERVICE_INTERFACE,
        extra = intent?.getStringExtra(ServiceSource.EXTRA),
    )

    private fun stopService() {
        if (status.value == Status.Stopped) return
        stopRequested = true
        // T-027, 7б: остановка человеком (кнопка, плитка, ярлык, перенос ключа) — флаг «запускал человек» снимаем ПЕРВЫМ,
        // до всего долгого: если процесс умрёт на середине остановки, липкий перезапуск увидит «не просили» и погаснет
        Settings.startedByUser = false
        stableResetJob?.cancel()
        cpuTrace.stop()
        status.value = Status.Stopping
        if (receiverRegistered) {
            service.unregisterReceiver(receiver)
            receiverRegistered = false
        }
        notification.close()
        GlobalScope.launch(Dispatchers.IO) {
            val pfd = fileDescriptor
            if (pfd != null) {
                pfd.close()
                fileDescriptor = null
            }
//            commandServer?.setService(null)
//            boxService?.apply {
//                runCatching {
//                    close()
//                }.onFailure {
//                    writeLog("service: error when closing: $it")
//                }
//                //Seq.destroyRef(refnum)
//            }

//            boxService = null
//            Libbox.registerLocalDNSTransport(null)
            DefaultNetworkMonitor.stop()

//            commandServer?.apply {
//                close()
//                Seq.destroyRef(refnum)
//            }
//            commandServer = null
            withContext(Dispatchers.Main) {
                Mobile.close(4L)
                status.value = Status.Stopped
                service.stopSelf()
            }
            notification.close()
        }
    }

    private suspend fun stopAndAlert(type: Alert, message: String? = null) {
        ServiceEventLog.record(ServiceEventRules.STOP, ServiceSource.forAlert(type.name))
        Settings.startedByUser = false
        stableResetJob?.cancel()
        cpuTrace.stop()
        withContext(Dispatchers.Main) {
            if (receiverRegistered) {
                service.unregisterReceiver(receiver)
                receiverRegistered = false
            }
            notification.close()
            binder.broadcast { callback ->
                callback.onServiceAlert(type.ordinal, message)
            }
            status.value = Status.Stopped
        }
    }

    @OptIn(DelicateCoroutinesApi::class)
    @Suppress("SameReturnValue")
    internal fun onStartCommand(intent: Intent?): Int {
        // T-027, «надгробие»: служба сразу останавливается и не просит перезапуска (проект переезда 3.3 п. 6).
        // Идёт первой строкой: до подписки на события, до ядра, до уведомления. Пустой intent от системы («Постоянная сеть») тоже сюда.
        // 7б: так же липкий перезапуск после `ack` (процесс моста завершается через 0,5 с после ответа) упирается сюда
        // и больше не просит перезапуска.
        if (BridgeRuntime.isTombstone(service)) {
            Log.w(TAG, "start refused: the bridge is a tombstone")
            ServiceEventLog.record(ServiceEventRules.TOMBSTONE_REFUSED, sourceOf(intent))
            service.stopSelf()
            return Service.START_NOT_STICKY
        }
        // T-027, 7б, (а): запуск системой — пустой intent (липкий перезапуск после убийства) или SERVICE_INTERFACE
        // («Постоянная сеть»). Решение — bg/policy/StartPolicy.kt: все ветки липкие, кроме двух отказов системе
        // (связь не просили, сверх лимита 3 запуска за 15 минут); запуск системой при просьбе человека поднимает ядро сама служба.
        val bySystem = intent == null || intent.action == VpnService.SERVICE_INTERFACE
        val decision = StartPolicy.decide(
            alreadyRunning = status.value != Status.Stopped,
            bySystem = bySystem,
            humanWants = Settings.startedByUser,
            alwaysOn = intent?.action == VpnService.SERVICE_INTERFACE,
            guard = startGuard,
            nowMs = System.currentTimeMillis(),
        )
        ServiceEventLog.record(ServiceEventRules.forStart(decision.verdict), sourceOf(intent))
        if (!decision.proceed) {
            Log.w(TAG, "start not taken: ${decision.verdict}")
            if (decision.recordRefusal) {
                Settings.recordSystemStartRefused(REFUSED_LIMIT, System.currentTimeMillis())
            }
            if (decision.stopSelf) {
                service.stopSelf()
            }
            return stickiness(decision.sticky)
        }
        if (decision.resetGuard) {
            startGuard.reset()
            Settings.clearSystemStartRefused()
        }
        if (decision.coreByService) {
            Log.w(TAG, "started by the system: the service raises the core itself")
            Settings.startCoreAfterStartingService = true
        }
        status.value = Status.Starting
        // T-027: новый запуск — канал ещё не ответил (кроме запуска плиткой без приложения, см. LinkAnswer.reset)
        link.reset(Settings.startCoreAfterStartingService)
        stopRequested = false

        if (!receiverRegistered) {
            ContextCompat.registerReceiver(service, receiver, IntentFilter().apply {
                addAction(Action.SERVICE_CLOSE)
                addAction(Action.LINK_STATE)
                addAction(Intent.ACTION_SCREEN_ON)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
                }
            }, ContextCompat.RECEIVER_NOT_EXPORTED)
            receiverRegistered = true
        }

        GlobalScope.launch(Dispatchers.IO) {
            Settings.startedByUser = true
            initialize()
//            try {
//                startCommandServer()
//            } catch (e: Exception) {
//                stopAndAlert(Alert.StartCommandServer, e.message)
//                return@launch
//            }
            startService()
        }
        return stickiness(decision.sticky)
    }

    /** `START_STICKY` — система вернёт убитую службу (пустым intent); `START_NOT_STICKY` — только у двух отказов и «надгробия». */
    private fun stickiness(sticky: Boolean): Int =
        if (sticky) Service.START_STICKY else Service.START_NOT_STICKY

    fun onBind(intent: Intent): IBinder {
        return binder
    }

    fun onDestroy() {
        if (status.value != Status.Stopped) {
            ServiceEventLog.record(ServiceEventRules.STOP, ServiceSource.DESTROYED)
        }
        stableResetJob?.cancel()
        cpuTrace.stop()
        binder.close()
    }

    fun onRevoke() {
        stopFrom(ServiceSource.REVOKE)
    }

    internal fun sendNotification(notification: Notification) {
        return
        val builder =
            NotificationCompat.Builder(service, notification.identifier).setShowWhen(false)
                .setContentTitle(notification.title).setContentText(notification.body)
                .setOnlyAlertOnce(true).setSmallIcon(R.drawable.ic_launcher_foreground)
                .setCategory(NotificationCompat.CATEGORY_EVENT)
                .setPriority(NotificationCompat.PRIORITY_HIGH).setAutoCancel(true)
        if (!notification.subtitle.isNullOrBlank()) {
            builder.setContentInfo(notification.subtitle)
        }
        if (!notification.openURL.isNullOrBlank()) {
            builder.setContentIntent(
                PendingIntent.getActivity(
                    service,
                    0,
                    Intent(
                        service,
                        MainActivity::class.java,
                    ).apply {
                        setAction(Action.SERVICE).setData(Uri.parse(notification.openURL))
                        setFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
                    },
                    ServiceNotification.flags,
                ),
            )
        }
        GlobalScope.launch(Dispatchers.Main) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Application.notification.createNotificationChannel(
                    NotificationChannel(
                        notification.identifier,
                        notification.typeName,
                        NotificationManager.IMPORTANCE_HIGH,
                    ),
                )
            }
            Application.notification.notify(notification.typeID, builder.build())
        }
    }

     fun writeDebugMessage(message: String?) {
        Log.d("BoxService", message!!)
        binder.broadcast {
            it.onServiceWriteLog(message)
        }
    }

    // v0.1.34: вызывается из VPNService.openTun() когда prepare() вернул non-null.
    // Посылаем Alert.RequestVPNPermission — Flutter уже знает этот enum и маппит
    // его в CoreAlert.requestVPNPermission → MissingVpnPermission failure.
    // VpnPermissionRevoked в Alert.kt оставляем для будущего (более детальная диагностика).
    fun notifyVpnPermissionRevoked() {
        GlobalScope.launch(Dispatchers.Main) {
            // stopAndAlert: status = Stopped + broadcast alert → EventHandler → Flutter.
            stopAndAlert(Alert.RequestVPNPermission, "Connection permission revoked or missing")
        }
    }

}