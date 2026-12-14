import 'dart:async';
import 'dart:io';

import 'package:basic_utils/basic_utils.dart';
import 'package:flutter/services.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/core/utils/laststeam.dart';
import 'package:hiddify/hiddifycore/core_interface/core_auth.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface.dart';
import 'package:hiddify/hiddifycore/core_ports.dart';
import 'package:hiddify/hiddifycore/core_interface/mtls_channel_cred.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello_service.pbgrpc.dart';
import 'package:hiddify/singbox/model/core_status.dart';

import 'package:hiddify/utils/utils.dart';
import 'package:loggy/loggy.dart';
import 'package:rxdart/rxdart.dart';

final _logger = Loggy('FFIHiddifyCoreService');

/// T-027, Б-1 (остаток Н-1): к фоновому клиенту обратились, а наша служба связи не `Started` — фоновый порт свободен (или его держит
/// не она), пароль туда отдавать нельзя. Исключение без значения пароля.
class BackgroundNotServing implements Exception {
  const BackgroundNotServing();

  @override
  String toString() => 'BackgroundNotServing: the background service is not running, the core is not contacted';
}

class CoreInterfaceMobile extends CoreInterface with InfraLogger {
  static const channelPrefix = "com.hiddify.app";
  static const methodChannel = MethodChannel("$channelPrefix/method");
  static const statusChannel = EventChannel("$channelPrefix/service.status", JSONMethodCodec());
  static const alertsChannel = EventChannel("$channelPrefix/service.alerts", JSONMethodCodec());

  late Uint8List serverPublicKey;
  static final cert = CryptoUtils.generateEcKeyPair();

  // T-027 (шаг 4): порты gRPC зависят от режима сборки — у нового приложения 17088/17089, у моста и прежних сборок 17078/17079
  // (`CorePorts`). Числа здесь не пишем: общие порты у двух приложений на одном телефоне — это «core is already started!».
  int get portBack => CorePorts.current.grpcBack;
  int get portFront => CorePorts.current.grpcFront;

  // T-027, Б-1: пароль внутреннего входа ядра (Android). Создаёт и хранит Kotlin; здесь он запрашивается один раз за процесс.
  static final _secrets = CoreSecretSource(methodChannel);

  bool _isBgClientAvailable = false;
  bool _debug = false;

  late LastStream<CoreStatus> _status;

  /// Сколько ждём, пока человек ответит на системное окно перед запуском службы (разрешение «Запрос на подключение», уведомления на
  /// Android 13+), — см. [_waitForPersonsAnswer]. Обычное ожидание старта службы (20 × 200 мс + 10 × 200 мс на порт ≈ 6 с) ответа человека
  /// не ждёт: первое «Подключить» на свежей установке срывалось «Непредвиденный сбой: startService - starting background core...»,
  /// а служба поднималась уже после ответа и без ядра (сборка 0.1.107-2, POCO: окно открыто ≈ 13 с).
  static const defaultDialogPatience = Duration(minutes: 2);

  /// Для тестов (test/hiddifycore/core_front_order_test.dart): [isAndroid] подменяет платформу, [frontPort] и [backPort] — порты
  /// фальшивых серверов. Приложение зовёт `CoreInterfaceMobile()` без параметров (core_interface_wrapper.dart).
  /// [dialogPatience], [startWaitTries], [portWaitTries] — сроки ожиданий запуска; в тестах секунды заменены на миллисекунды.
  CoreInterfaceMobile({
    bool? isAndroid,
    int? frontPort,
    int? backPort,
    Duration dialogPatience = defaultDialogPatience,
    int startWaitTries = 20,
    int portWaitTries = 10,
  }) : _isAndroid = isAndroid ?? Platform.isAndroid,
       _frontPortOverride = frontPort,
       _backPortOverride = backPort,
       _dialogPatience = dialogPatience,
       _startWaitTries = startWaitTries,
       _portWaitTries = portWaitTries;

  final bool _isAndroid;
  final int? _frontPortOverride;
  final int? _backPortOverride;
  final Duration _dialogPatience;
  final int _startWaitTries;
  final int _portWaitTries;
  int get _backPort => _backPortOverride ?? portBack;

  // T-027, Б-1 (остаток Н-1): состояние службы связи по событию Kotlin (`service.status`; gRPC фона для этого не годится — в свободный
  // порт сам пароль и уходит). Каждое состояние в `Status` Kotlin: Stopped, Starting, Started, Stopping. Живёт дольше `setup()`
  // (его вызывают при каждом возврате окна); повтор текущего значения при новой подписке (LiveData) смены не даёт.
  // Только на Android: у iOS другое ядро и вход без пароля.
  final BehaviorSubject<CoreStatus> _service = BehaviorSubject<CoreStatus>.seeded(const CoreStatus.stopped());

  @override
  ValueStream<CoreStatus>? get serviceStatus => _isAndroid ? _service : null;

  void _noteServiceStatus(CoreStatus status) {
    if (!_isAndroid || status == _service.value) return;
    _service.add(status);
  }

  // Клиенты хранятся в полях, а `bgClient` отдаётся только пока служба `Started`: так любой вызов окна к фону, в том числе
  // будущий, до события «служба запущена» упирается в исключение, а не в чужой процесс на свободном порту.
  CoreClient? _fgClient;
  CoreClient? _bgClient;

  @override
  CoreClient get fgClient => _fgClient ?? (throw StateError('the core front client is not ready'));

  @override
  set fgClient(CoreClient client) => _fgClient = client;

  @override
  CoreClient get bgClient {
    final client = _bgClient ?? (throw StateError('the core background client is not ready'));
    if (!isBackgroundServing) throw const BackgroundNotServing();
    return client;
  }

  @override
  set bgClient(CoreClient client) => _bgClient = client;

  @override
  bool isInitialized() => _bgClient != null;

  @override
  bool isSingleChannel() => _fgClient != null && identical(_fgClient, _bgClient);

  @override
  Future<String> setup(Directories directories, bool debug, int mode) async {
    // Обычно набор уже определён в bootstrap; здесь — на случай, если ядро поднимают раньше (повтор после неудачной попытки).
    await CorePorts.resolve();
    final channelOption = [1, 2].contains(mode)
        ? MTLSChannelCredentials(serverPublicKey: serverPublicKey, clientKey: cert)
        : const ChannelCredentials.insecure();
    _debug = debug;
    final front = _frontPortOverride ?? portFront;
    final back = _backPortOverride ?? portBack;
    // T-027, Б-1: на Android ядро отвечает только с паролем — он на каждом вызове всех трёх клиентов (core_auth.dart). Нет пароля — исключение
    // (PlatformException из канала или StateError), его превращает в отказ запуска HiddifyCoreService.setup; ядро без пароля не стартует.
    // iOS сюда тоже приходит, но у него другой вход: заголовок не нужен.
    final secret = _isAndroid ? await _secrets.get() : null;
    CoreClients clientsWith(String? key) => CoreClients.create(secret: key, front: front, back: back, credentials: channelOption);
    final clients = clientsWith(secret);
    final helloClient = clients.hello;
    // Признак «служба запущена» берём только из канала состояния: в канале ошибок LiveData Kotlin хранит ПОСЛЕДНЮЮ ошибку и повторяет её
    // при каждой подписке как `Stopped` — по нему «служба остановлена» было бы ложным.
    final status = statusChannel.receiveBroadcastStream().map(CoreStatus.fromEvent).doOnData(_noteServiceStatus);
    final alerts = alertsChannel.receiveBroadcastStream().map(CoreStatus.fromEvent);

    _status = LastStream(ValueConnectableStream(Rx.merge([status, alerts])).autoConnect());
    try {
      // T-027, Б-1, Н-1 (ревью безопасности): СНАЧАЛА наш процесс поднимает вход (Kotlin → Mobile.setup), и только потом окно говорит с ним.
      // Пока окно свёрнуто, `closeFront` закрыл передний вход, порт свободен, и его мог занять чужой процесс. Раньше здесь первым шёл
      // `sayHello` с паролем («ядро уже поднято?») — захватчик получал пароль, которым потом бил в фоновый порт. Теперь:
      //  * вход уже поднят — ядро на `Setup` отвечает «готово», ничего не пересоздавая (hcore/grpc_server.go:63-66);
      //  * порт занят чужим — `Setup` возвращает ошибку «port … is already in use» (grpc_server.go:239-241), Kotlin отвечает
      //    PlatformException("setup_failed"), и ни один байт с паролем в этот порт не уходит;
      //  * вход закрыт нами же (`closeFront`) — `Setup` снова слушает порт (grpc_server.go:411-418, 243-247).
      await methodChannel.invokeMethod("setup", {
        "baseDir": directories.baseDir.path,
        "workingDir": directories.workingDir.path,
        "tempDir": directories.tempDir.path,
        "grpcPort": front,
        "mode": mode,
        "debug": debug,
      });
      final res = await helloClient.sayHello(HelloRequest(name: "test"));
      loggy.info(res.toString());
    } catch (e) {
      // Вход не подтверждён. Клиенты с паролем, оставшиеся от прошлого раза, остались бы в `fgClient`/`bgClient` и унесли бы пароль
      // захватчику первым же вызовом окна (настройки, разбор профиля, закрытие) — заменяем их клиентами без пароля.
      // Первого раза нет — клиентов и не было, окно видит «ядро не поднято», как раньше.
      if (isInitialized()) {
        final unauthenticated = clientsWith(null);
        fgClient = unauthenticated.fg;
        bgClient = unauthenticated.bg;
      }
      rethrow;
    }

    // serverPublicKey = await methodChannel.invokeMethod<Uint8List>("get_grpc_server_public_key") ?? Uint8List.fromList([]);
    // await methodChannel.invokeMethod(
    //   "add_grpc_client_public_key",
    //   {
    //     "clientPublicKey": ascii.encode(CryptoUtils.encodeEcPublicKeyToPem(cert.publicKey as ECPublicKey)),
    //   },
    // );
    // serverPublicKey = X509Utils.x509CertificateFromPem(String.fromCharCodes(serverPublicKey));
    // var chanelOption = ChannelOptions(
    //   credentials: MTLSChannelCredentials(serverPublicKey: serverPublicKey, clientPrivateKey: cert.privateKey as ECPrivateKey),
    // );
    fgClient = clients.fg;
    bgClient = clients.bg;
    return "";
  }

  @override
  Future<CoreStatus> setupBackground(String path, String name) async {
    // if (!await waitUntilPort(portBack, false, stop)) return const CoreStatus.stopped(alert: CoreAlert.createService);
    if (!await stop()) return const CoreStatus.stopped(alert: CoreAlert.createService);
    _status.clean();
    // Ответ Kotlin: `true` — запуск службы запрошен; `false` — до запуска человек отвечает на системное окно (уведомления, «Запрос на
    // подключение»), служба поднимется только после его ответа. Нет ответа (iOS отвечает `true`, старые сборки — без значения) — `true`.
    final reply = await methodChannel.invokeMethod<bool>("start", {
      "path": path,
      "name": name,
      "grpcPort": _backPort,
      "startBg": true,
      "debug": _debug,
    });
    final launched = reply ?? true;

    _isBgClientAvailable = true;
    loggy.info("Waiting for starting core");
    if (!launched) {
      final answer = await _waitForPersonsAnswer();
      if (answer != null) return answer;
    }
    // T-027, Б-1 (мелочи #228): `break` внутри `switch` выходит только из `switch`, а не из цикла, поэтому после `Started` (Kotlin дал его
    // за 0,07 с) цикл всё равно крутился до конца — 20 × 200 мс = лишние 4 с на каждое «Подключить». Выходим из цикла по метке.
    // Гонки это не открывает: дальше стоят настоящие проверки — порт фона открыт (`waitUntilPort`) и признак «служба запущена»
    // из того же потока состояния (`_waitServing`); «Подключение…» не ждёт ничего, кроме них.
    waitStarted:
    for (var i = 0; i < _startWaitTries; i++) {
      try {
        final res = await _status.get(timeout: const Duration(seconds: 1));

        switch (res) {
          case CoreStarted():
            break waitStarted;
          case CoreStopped():
            if (res.alert != null) {
              return res;
            }

          case CoreStopping():
          // return res;
          case CoreStarting():
        }
        await Future.delayed(const Duration(milliseconds: 200));
      } on TimeoutException {
        // just retry
      }
    }
    loggy.info("Waiting for starting core finished");

    if (!await waitUntilPort(_backPort, true, null, maxTry: _portWaitTries)) {
      await stopMethodChannel();
      return const CoreStatus.stopped(alert: CoreAlert.startService, message: "starting background core...");
    }
    // T-027, Б-1 (остаток Н-1): порт открыт, но чей он? Открытый порт — это ещё не наша служба: пока Kotlin не сообщил `Started`, на нём
    // мог сидеть чужой процесс, и первый же вызов с паролем (`start`) отдал бы ему пароль. Событие приходит сразу после открытия порта —
    // ждём его до 2 секунд, иначе запуск не удался. Без защиты паролем (iOS) признак всегда «да».
    if (!await _waitServing()) {
      await stopMethodChannel();
      return const CoreStatus.stopped(alert: CoreAlert.startService, message: "starting background core...");
    }
    return const CoreStarted();
  }

  /// Первое «Подключить»: Kotlin сказал, что до запуска службы человек отвечает на системное окно, — служба поднимется только после его
  /// ответа, а это секунды (на POCO ≈ 13 с), не доли секунды. Раньше окно ждало те же ≈ 6 с, что и без вопроса, сдавалось с
  /// «starting background core...», а служба вставала уже после «Разрешить» и без ядра: нет туннеля, второе «Подключить» работало.
  ///
  /// Ждём, пока служба сообщит `Started` (возвращаем `null` — дальше обычное ожидание, оно сразу видит `Started`) или придёт ошибка с
  /// причиной — отказ в разрешении: её возвращаем как есть. Вышел срок [_dialogPatience] — тоже `null`: обычное ожидание закончится
  /// тем же сбоем, что и раньше. Состояние читаем из `_status` каждый раз заново: окно по возврату (`setup()`) заменяет его на новый
  /// поток, а возврат окна после системного окна — как раз этот случай.
  Future<CoreStatus?> _waitForPersonsAnswer() async {
    loggy.info("Waiting for the system dialog to be answered");
    final end = DateTime.now().add(_dialogPatience);
    while (DateTime.now().isBefore(end)) {
      try {
        final res = await _status.get(timeout: const Duration(seconds: 1));
        switch (res) {
          case CoreStarted():
            loggy.info("The system dialog is answered, the service is up");
            return null;
          case CoreStopped():
            if (res.alert != null) return res;
          case CoreStopping():
          case CoreStarting():
        }
      } on TimeoutException {
        // событий пока нет — человек ещё думает
      }
      await Future.delayed(const Duration(milliseconds: 200));
    }
    loggy.warning("The system dialog was not answered in $_dialogPatience");
    return null;
  }

  /// Ждёт, пока служба сообщит `Started` (до [maxTry] раз по 200 мс). Возвращает сразу, если признак уже есть.
  Future<bool> _waitServing({int maxTry = 10}) async {
    for (var i = 0; i < maxTry; i++) {
      if (isBackgroundServing) return true;
      await Future.delayed(const Duration(milliseconds: 200));
    }
    return isBackgroundServing;
  }

  @override
  Future<bool> stop() async {
    await stopMethodChannel();
    if (!await waitUntilPort(_backPort, false, null, maxTry: 10)) {
      return false;
    }

    _isBgClientAvailable = false;
    return true;
  }

  Future stopMethodChannel() async {
    await methodChannel.invokeMethod("stop");
  }

  @override
  Future<bool> isBgClientAvailable() async {
    return _isBgClientAvailable;
  }

  @override
  Future<bool> resetTunnel() async {
    await methodChannel.invokeMethod("reset");
    return true;
  }

  @override
  Future<bool> isActiveFg() async {
    return await isPortOpen("127.0.0.1", portFront);
  }

  @override
  Future<bool> isActiveBg() async {
    return await isPortOpen("127.0.0.1", _backPort);
  }
}

Future<bool> waitUntilPort(
  int portNumber,
  bool isOpen,
  Future Function()? callFunctionAfterEachFail, {
  int maxTry = 10,
}) async {
  for (var i = 0; i < maxTry; i++) {
    if (await isPortOpen("127.0.0.1", portNumber) == isOpen) {
      return true;
    }
    if (callFunctionAfterEachFail != null) {
      await callFunctionAfterEachFail();
    }

    await Future.delayed(const Duration(milliseconds: 200));
  }
  return false;
}

Future<bool> isPortOpen(String host, int port, {Duration timeout = const Duration(milliseconds: 300)}) async {
  try {
    final socket = await Socket.connect(host, port, timeout: timeout);
    await socket.close();
    return true;
  } on SocketException catch (_) {
    return false;
  } catch (_) {
    return false;
  }
}
