import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface_mobile.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello_service.pbgrpc.dart';
import 'package:hiddify/singbox/model/core_status.dart';

/// Первое «Подключить» после системного окна «Запрос на подключение» (сборка 0.1.107-2, POCO M3 Pro, 14.12.2026).
///
/// Что было в журнале телефона: окно (Dart) ждёт службу 4 с (20 × 200 мс) и ещё ≈ 2 с порт фона — всего ≈ 6 с, а человек ответил на системное
/// окно через ≈ 13 с. На 6-й секунде «Непредвиденный сбой: startService - starting background core...», подключение провалено; после
/// «Разрешить» служба встала (Started), но ядру `Start` никто не послал — туннеля нет. Второе «Подключить» (разрешение уже есть) работало.
/// Возврат окна с системного диалога (`setup()` окна, замена потока состояния) попадает ровно в промежуток между запуском службы и `Started`.
///
/// Теперь Kotlin отвечает на `start`: `true` — запуск запрошен, `false` — человек отвечает на системное окно. На `false` окно ждёт
/// ответа человека (`_waitForPersonsAnswer`): `Started` — идём дальше, отказ в разрешении — отдаём ошибку сразу.
///
/// Здесь настоящий `CoreInterfaceMobile`; Kotlin — заглушка каналов; порт фона — настоящий сокет, который «открывает» заглушка в момент
/// запуска службы. Сроки сжаты: обычное ожидание ≈ 1 с (3 × 200 мс на Started + 3 × 200 мс на порт), «человек думает» — секунды.

const _secret = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

const _methodChannel = MethodChannel('com.hiddify.app/method');
const _statusChannel = MethodChannel('com.hiddify.app/service.status', JSONMethodCodec());
const _alertsChannel = MethodChannel('com.hiddify.app/service.alerts', JSONMethodCodec());

final Directories _dirs = (baseDir: Directory('base'), workingDir: Directory('work'), tempDir: Directory('temp'));

class _Hello extends HelloServiceBase {
  @override
  Future<HelloResponse> sayHello(ServiceCall call, HelloRequest request) async => HelloResponse(message: 'hi ${request.name}');

  @override
  Stream<HelloResponse> sayHelloStream(ServiceCall call, Stream<HelloRequest> request) async* {}
}

/// Заглушка Kotlin: методы канала и два события службы. Как LiveData в `MainActivity`: при подписке на `service.status` повторяет
/// текущее состояние, на `service.alerts` — последнюю ошибку (в этих тестах её нет: Kotlin забывает прежнюю ошибку при новом запуске).
class _Kotlin {
  String serviceStatus = 'Stopped';
  Object? startReply = true;
  final asked = <String>[];

  void install() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_methodChannel, (call) async {
      asked.add(call.method);
      switch (call.method) {
        case 'get_grpc_secret':
          return _secret;
        case 'setup':
          return '';
        case 'start':
          // как на телефоне: запуск (`connection.reconnect()` в `startService0`) сразу шлёт текущее состояние «Stopped» — у окна после
          // `_status.clean()` появляется значение, и цикл ожидания крутится по 200 мс, а не по секундному таймауту без событий
          Timer.run(() => _send(_statusChannel.name, {'status': serviceStatus}));
          return startReply;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_statusChannel, (call) async {
      if (call.method == 'listen') Timer.run(() => _send(_statusChannel.name, {'status': serviceStatus}));
      return null;
    });
    messenger.setMockMethodCallHandler(_alertsChannel, (call) async => null);
  }

  void uninstall() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final c in [_methodChannel, _statusChannel, _alertsChannel]) {
      messenger.setMockMethodCallHandler(c, null);
    }
  }

  void _send(String channel, Map<String, Object?> event) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      channel,
      const JSONMethodCodec().encodeSuccessEnvelope(event),
      (_) {},
    );
  }

  Future<void> emit(String status) async {
    serviceStatus = status;
    _send(_statusChannel.name, {'status': status});
    await pumpEventQueue();
  }

  /// Отказ в разрешении: Kotlin `onServiceAlert(Alert.RequestVPNPermission)`.
  Future<void> deny() async {
    _send(_alertsChannel.name, {'status': 'Stopped', 'alert': 'RequestVPNPermission'});
    await pumpEventQueue();
  }
}

class _Rig {
  _Rig._();

  final kotlin = _Kotlin();
  late final Server _front;
  late final CoreInterfaceMobile core;
  late final int backPort;
  ServerSocket? _backSocket;

  /// [dialogPatience] — сколько окно ждёт человека; обычное ожидание сжато до ≈ 1 с.
  static Future<_Rig> create({Duration dialogPatience = const Duration(seconds: 20)}) async {
    final rig = _Rig._();
    rig.kotlin.install();
    rig._front = Server.create(services: [_Hello()]);
    await rig._front.serve(address: InternetAddress.loopbackIPv4, port: 0);
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    rig.backPort = probe.port;
    await probe.close();
    rig.core = CoreInterfaceMobile(
      isAndroid: true,
      frontPort: rig._front.port,
      backPort: rig.backPort,
      dialogPatience: dialogPatience,
      startWaitTries: 3,
      portWaitTries: 3,
    );
    addTearDown(() async {
      rig.kotlin.uninstall();
      await rig._backSocket?.close();
      await rig._front.shutdown().timeout(const Duration(seconds: 5), onTimeout: () {});
    });
    return rig;
  }

  /// Окно «поднимает» вход ядра: `setup()` заменяет поток состояния новым (как при возврате окна).
  Future<void> windowSetup() async {
    final result = await core.setup(_dirs, false, 3);
    expect(result, isEmpty, reason: 'setup() окна должен пройти');
  }

  /// Служба встала после ответа человека: порт фона открыт, состояния Starting → Started.
  Future<void> serviceUp() async {
    await kotlin.emit('Starting');
    _backSocket = await ServerSocket.bind(InternetAddress.loopbackIPv4, backPort);
    await kotlin.emit('Started');
  }
}

/// Человек отвечает на системное окно через [seconds] с: окно (Dart) за это время успевает несколько раз «сдаться».
Future<void> _personThinks(double seconds) => Future<void>.delayed(Duration(milliseconds: (seconds * 1000).round()));

const _startServiceFailure = CoreStatus.stopped(alert: CoreAlert.startService, message: 'starting background core...');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Kotlin сказал «человек отвечает на системное окно» (start → false)', () {
    test('человек ответил позже обычного ожидания: запуск не сорван, ядро получит Start', () async {
      final rig = await _Rig.create();
      await rig.windowSetup();
      rig.kotlin.startReply = false; // «Запрос на подключение» на экране
      final watch = Stopwatch()..start();

      final started = rig.core.setupBackground('config.json', 'name');
      await _personThinks(2.5); // обычного ожидания (≈ 1 с) хватило бы на сдачу; на телефоне — 13 с против 6
      await rig.serviceUp(); // «Разрешить»: служба встала

      expect(await started, const CoreStarted());
      expect(rig.core.isBackgroundServing, isTrue);
      expect(watch.elapsed, lessThan(const Duration(seconds: 8)), reason: 'ответ человека замечен сразу, а не по концу срока (20 с)');
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('окно вернулось с системного диалога раньше Started (setup окна посреди запуска службы): запуск всё равно доходит', () async {
      final rig = await _Rig.create();
      await rig.windowSetup();
      rig.kotlin.startReply = false;
      final watch = Stopwatch()..start();

      final started = rig.core.setupBackground('config.json', 'name');
      await _personThinks(2.5);
      // порядок из журнала POCO: «starting service» → setup окна → Started (12.532 → 12.534 → 12.574)
      await rig.kotlin.emit('Starting');
      await rig.windowSetup(); // окно подменило `_status` новым потоком, пока служба ещё поднимается
      await rig.serviceUp();

      expect(await started, const CoreStarted());
      expect(rig.core.isBackgroundServing, isTrue);
      // старый поток после подмены событий не получает: кто держит его, дождался бы только конца срока (20 с)
      expect(watch.elapsed, lessThan(const Duration(seconds: 8)), reason: 'состояние читается из текущего потока `_status`');
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('человек отказал в разрешении: окно получает отказ сразу, не дожидаясь конца срока', () async {
      final rig = await _Rig.create();
      await rig.windowSetup();
      rig.kotlin.startReply = false;
      final watch = Stopwatch()..start();

      final started = rig.core.setupBackground('config.json', 'name');
      await _personThinks(0.4);
      await rig.kotlin.deny();

      final result = await started;
      expect(result, isA<CoreStopped>());
      expect((result as CoreStopped).alert, CoreAlert.requestVPNPermission);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)), reason: 'отказ — сразу, а не через 20 с терпения');
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('после ответа человека порт фона и признак «служба запущена» проверяются, как всегда: Started без открытого порта — не запуск', () async {
      final rig = await _Rig.create();
      await rig.windowSetup();
      rig.kotlin.startReply = false;

      final started = rig.core.setupBackground('config.json', 'name');
      await _personThinks(1.5);
      await rig.kotlin.emit('Started'); // событие есть, а порт никто не слушает: ядру `Start` слать некому

      expect(await started, _startServiceFailure);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('человек не ответил за весь срок: дальше обычное ожидание и тот же сбой, что и раньше', () async {
      final rig = await _Rig.create(dialogPatience: const Duration(milliseconds: 700));
      await rig.windowSetup();
      rig.kotlin.startReply = false;
      final watch = Stopwatch()..start();

      final result = await rig.core.setupBackground('config.json', 'name');

      expect(result, _startServiceFailure);
      expect(watch.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 700)), reason: 'срок ожидания человека прошёл целиком');
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('Kotlin сказал «запуск запрошен» (start → true / нет значения): обычное ожидание не растянуто', () {
    test('служба встала сразу: запуск идёт без задержки', () async {
      final rig = await _Rig.create();
      await rig.windowSetup();
      rig.kotlin.startReply = true;

      final started = rig.core.setupBackground('config.json', 'name');
      await _personThinks(0.1);
      await rig.serviceUp();

      expect(await started, const CoreStarted());
    }, timeout: const Timeout(Duration(seconds: 60)));

    for (final reply in <Object?>[true, null]) {
      test('ответ «$reply», а служба не встала в обычный срок: сбой, как раньше (долгое ожидание только по false)', () async {
        final rig = await _Rig.create();
        await rig.windowSetup();
        rig.kotlin.startReply = reply;
        final watch = Stopwatch()..start();

        final started = rig.core.setupBackground('config.json', 'name');
        await _personThinks(2.5);
        await rig.serviceUp(); // поздно: окно уже сдалось

        expect(await started, _startServiceFailure);
        expect(watch.elapsed, lessThan(const Duration(seconds: 10)), reason: 'терпение человека сюда не относится');
        expect(rig.kotlin.asked.where((m) => m == 'stop').length, 2, reason: 'сдача останавливает службу, как раньше');
      }, timeout: const Timeout(Duration(seconds: 60)));
    }
  });
}
