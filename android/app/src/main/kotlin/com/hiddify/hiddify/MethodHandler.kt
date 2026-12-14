package com.hiddify.hiddify

import android.util.Log
import com.hiddify.hiddify.bg.BoxService
//import com.hiddify.hiddify.bg.BoxService.Companion.workingDir
import com.hiddify.hiddify.constant.Action
import com.hiddify.hiddify.constant.Status
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

import com.hiddify.core.libbox.Libbox
import com.hiddify.core.mobile.Mobile
import com.hiddify.core.mobile.SetupOptions
import com.hiddify.hiddify.bg.Bugs
import com.hiddify.hiddify.bg.GrpcSecret
import com.hiddify.hiddify.bg.GrpcSecretNames
import com.hiddify.hiddify.bg.policy.ChannelOutcome
import com.hiddify.hiddify.bg.policy.ReplySink
import com.hiddify.hiddify.bg.policy.ServiceSource
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class MethodHandler(private val scope: CoroutineScope) : FlutterPlugin,
    MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null

    companion object {
        const val TAG = "A/MethodHandler"
        const val channelName = "com.hiddify.app/method"

        enum class Trigger(val method: String) {
            Setup("setup"),
            Start("start"),
            Stop("stop"),
            Restart("restart"),
            AddGrpcClientPublicKey("add_grpc_client_public_key"),
            GetGrpcServerPublicKey("get_grpc_server_public_key"),
            // T-027: приложение сообщает, ответил ли выбранный канал (строка уведомления службы)
            LinkState("link_state"),
            // T-027, Б-1: окно получает пароль внутреннего входа ядра (Dart: lib/hiddifycore/core_interface/core_auth.dart)
            GetGrpcSecret(GrpcSecretNames.METHOD),

        }
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(
            flutterPluginBinding.binaryMessenger,
            channelName,
        )
        channel!!.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            Trigger.AddGrpcClientPublicKey.method -> {
                GlobalScope.launch {
                    ChannelOutcome.of("add_grpc_client_public_key_failed") {
                        val args = call.arguments as Map<*, *>
                        val clientPub = args["clientPublicKey"] as ByteArray
//                        Mobile.addGrpcClientPublicKey(clientPub)
                        Settings.grpcFlutterPublicKey = clientPub
                        ""
                    }.deliverOnMain(result)
                }
            }

            Trigger.GetGrpcServerPublicKey.method -> {
                GlobalScope.launch {
                    ChannelOutcome.of("get_grpc_server_public_key_failed") {
                        Mobile.getServerPublicKey()
                    }.deliverOnMain(result)
                }
            }

            Trigger.Setup.method -> {
                GlobalScope.launch {
                    // T-027, Б-1, Н-1: одна работа — один ответ окну (ChannelOutcome), и на главном потоке, как у get_grpc_secret.
                    // Раньше внешний `result.runCatching` глотал сбой разбора аргументов (`args["baseDir"] as String`, …): ответа не было,
                    // окно висело на invokeMethod("setup"); внутренний `error(it)` был kotlin.error() и тоже ничего не отвечал.
                    // Порт занят чужим — Mobile.setup бросает «port … is already in use», окно получает setup_failed и не отправляет
                    // в этот порт ничего с паролем. Текст ошибки ядра пароля не содержит (v2/grpcguard.ValidateSecret и Setup его не называют).
                    ChannelOutcome.of("setup_failed") {
                        val args = call.arguments as Map<*, *>
                        Settings.baseDir = args["baseDir"] as String
                        Settings.workingDir = args["workingDir"] as String
                        Settings.tempDir = args["tempDir"] as String
                        Settings.debugMode = args["debug"] as Boolean? ?: false
                        val mode = args["mode"] as Int
                        val grpcPort = args["grpcPort"] as Int
                        Log.d("debugmode","${Settings.debugMode}")
                        Mobile.setup(
                            SetupOptions().also {
                                it.basePath = Settings.baseDir
                                it.workingDir = Settings.workingDir
                                it.tempDir = Settings.tempDir
                                it.fixAndroidStack = Bugs.fixAndroidStack
                                it.mode=mode.toLong()
                                it.listen= "127.0.0.1:" + grpcPort
                                // T-027, Б-1: пароль внутреннего входа ядра; нет пароля — исключение (без значения), ядро не поднимется
                                it.secret = GrpcSecret.get()
                                it.debug = Settings.debugMode
                            },null)

//                            Libbox.setup(Settings.baseDir, Settings.workingDir, Settings.tempDir, false)
                        Libbox.redirectStderr(File(Settings.workingDir, "stderr2.log").path)

                        ""
                    }.deliverOnMain(result)
                }
            }


            Trigger.Start.method -> {
                scope.launch {
                    // T-027, Б-1, Н-1: как у Setup — сбой разбора аргументов или startService() отвечает окну ошибкой, а не молчанием
                    ChannelOutcome.of("start_failed") {
                        val args = call.arguments as Map<*, *>
                        Settings.activeConfigPath = args["path"] as String? ?: ""
                        Settings.activeProfileName = args["name"] as String? ?: ""
                        Settings.debugMode = args["debug"] as Boolean? ?: false
                        Settings.grpcServiceModePort = args["grpcPort"] as Int

                        val mainActivity = MainActivity.instance
//                        val started = mainActivity.serviceStatus.value == Status.Started
//                        if (started) {
//                            Log.w(TAG, "service is already running")
//                            return@launch success(true)
//                        }
                        Settings.startCoreAfterStartingService = false

                        // Первое «Подключить»: до запуска службы человек отвечает на системное окно («Запрос на подключение», уведомления),
                        // а окно (Dart) ждёт службу считанные секунды. Спрашиваем у системы ДО запуска и отвечаем окну: true — запуск
                        // службы запрошен, false — ждите ответа человека (core_interface_mobile.dart: _waitForPersonsAnswer).
                        val dialogExpected = mainActivity.systemDialogExpected()
                        mainActivity.startService(ServiceSource.DART_START)
                        !dialogExpected
                    }.deliverOnMain(result)
                }
            }

            Trigger.Stop.method -> {
                scope.launch {
                    ChannelOutcome.of("stop_failed") {
                        val mainActivity = MainActivity.instance
                        val started = mainActivity.serviceStatus.value == Status.Started
                        if (!started) {
                            Log.w(TAG, "service is not running")
                            //    return@launch success(true)
                        }
                        BoxService.stop(ServiceSource.DART_STOP)
                        true
                    }.deliverOnMain(result)
                }
            }

//            Trigger.Restart.method -> {
//                scope.launch(Dispatchers.IO) {
//                    result.runCatching {
//                        val args = call.arguments as Map<*, *>
//                        Settings.activeConfigPath = args["path"] as String? ?: ""
//                        Settings.activeProfileName = args["name"] as String? ?: ""
//                        val mainActivity = MainActivity.instance
//                        val started = mainActivity.serviceStatus.value == Status.Started
//                        if (!started) return@launch success(true)
//                        val restart = Settings.rebuildServiceMode()
//                        if (restart) {
//                            mainActivity.reconnect()
//                            BoxService.stop()
//                            delay(1000L)
//                            mainActivity.startService()
//                            return@launch success(true)
//                        }
//                        runCatching {
//                            Libbox.newStandaloneCommandClient().serviceReload()
//                            success(true)
//                        }.onFailure {
//                            error(it)
//                        }
//                    }
//                }
//            }

            Trigger.LinkState.method -> {
                val answered = (call.arguments as? Map<*, *>)?.get(Action.EXTRA_LINK_ANSWERED) as? Boolean ?: false
                BoxService.reportLink(answered)
                result.success(true)
            }

            // T-027, Б-1: пароль внутреннего входа ядра для окна. Создаёт и хранит Kotlin (GrpcSecret); Dart только получает.
            // Ответ уходит на главном потоке в обеих ветках; значение в журнал не пишем и в тексте ошибки его нет.
            Trigger.GetGrpcSecret.method -> {
                GlobalScope.launch(Dispatchers.IO) {
                    val secret = try {
                        GrpcSecret.get()
                    } catch (e: Exception) {
                        null
                    }
                    withContext(Dispatchers.Main) {
                        if (secret != null) {
                            result.success(secret)
                        } else {
                            result.error("grpc_secret_unavailable", null, null)
                        }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }
}


/** `MethodChannel.Result` в узком виде [ReplySink]: окну отвечают только через [ChannelOutcome.deliverTo]. */
private fun MethodChannel.Result.asSink(): ReplySink {
    val result = this
    return object : ReplySink {
        override fun success(value: Any?) {
            result.success(value)
        }

        override fun error(code: String, message: String?, details: Any?) {
            result.error(code, message, details)
        }
    }
}

/**
 * T-027, Б-1, Н-1: ровно один ответ окну и на главном потоке (как у `get_grpc_secret`). Сбой самой отправки (окна уже нет) не роняет
 * приложение; в журнал идёт только имя класса исключения.
 */
private suspend fun ChannelOutcome.deliverOnMain(result: MethodChannel.Result) {
    withContext(Dispatchers.Main) {
        try {
            deliverTo(result.asSink())
        } catch (e: Exception) {
            Log.w(MethodHandler.TAG, "channel reply not delivered: ${e.javaClass.simpleName}")
        }
    }
}
