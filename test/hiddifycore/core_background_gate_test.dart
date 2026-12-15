import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart' hide Response;
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/core/model/environment.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/hiddifycore/core_interface/core_auth.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface_mobile.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-027, Б-1, остаток находки Н-1: пароль внутреннего входа ядра окно не отдаёт в порты, которые сейчас может держать чужой процесс.
///
/// Фоновый порт (17079 у моста, 17089 у нового) свободен, пока наша служба связи не запущена; раньше окно открывало на нём потоки с
/// паролем при каждом `setup()` (журнал, состояние) и слало вызовы (`stop`, `changeOptions`, `selectOutbound`…) — приложение-перехватчик
/// на этом порту получало пароль. Теперь окно говорит с фоном только пока Kotlin сообщил `Status.Started` (канал `service.status`,
/// а не gRPC фона): до этого к фону не подключаемся вовсе; по `Started` потоки (пере)открываются; по `Stopped` закрываются.
/// Передний вход после `closeFront` занят «сквоттером» так же: вызовы с паролем только после успешного `setup()`.
///
/// Здесь настоящие `CoreInterfaceMobile` и `HiddifyCoreService`; Kotlin — заглушка каналов (она же повторяет текущее состояние при
/// подписке, как LiveData); на портах настоящие gRPC-серверы dart:io, записывающие заголовок каждого вызова. Порт, на котором «никого
/// нет», в этих тестах — сервер, который пишет всё, что к нему пришло: пустой журнал = к порту не обращались.

const _secret = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

const _methodChannel = MethodChannel('com.hiddify.app/method');
const _statusChannel = MethodChannel('com.hiddify.app/service.status', JSONMethodCodec());
const _alertsChannel = MethodChannel('com.hiddify.app/service.alerts', JSONMethodCodec());

final Directories _dirs = (baseDir: Directory('base'), workingDir: Directory('work'), tempDir: Directory('temp'));

class _Dirs extends AppDirectories {
  @override
  Future<Directories> build() async => _dirs;
}

class _FakeOptions extends Fake implements SingboxConfigOption {
  @override
  Map<String, dynamic> toJson() => <String, dynamic>{};
}

/// Один порт ядра: gRPC-сервер, записывающий заголовок пароля каждого вызова и имя каждого обработчика, до которого вызов дошёл.
class _Port {
  _Port({this.requiredSecret, this.log});

  /// `null` — принимает всё (фон и «сквоттер»); иначе — как ядро: чужой или пустой пароль — Unauthenticated, до обработчика не доходит.
  final String? requiredSecret;
  final List<String>? log;

  final headers = <String?>[];
  final reached = <String>[];
  final cancelled = <String>[];
  final closeModes = <SetupMode>[];
  final _openStreams = <StreamController<dynamic>>[];
  Server? _server;
  int port = 0;

  bool get listening => _server != null;

  void enter(ServiceCall call, String method) {
    final header = call.clientMetadata?[coreSecretHeader];
    headers.add(header);
    if (requiredSecret != null && header != requiredSecret) {
      throw GrpcError.unauthenticated('invalid core credentials');
    }
    reached.add(method);
    log?.add(method);
  }

  Stream<T> hold<T>(ServiceCall call, String method, T? first) {
    enter(call, method);
    late StreamController<T> controller;
    controller = StreamController<T>(
      onCancel: () {
        cancelled.add(method);
        _openStreams.remove(controller);
      },
    );
    _openStreams.add(controller);
    if (first != null) controller.add(first);
    return controller.stream;
  }

  Future<_Port> start({int? atPort}) async {
    final server = Server.create(services: [_Hello(this), _Core(this)]);
    await server.serve(address: InternetAddress.loopbackIPv4, port: atPort ?? port);
    _server = server;
    port = server.port!;
    return this;
  }

  Future<void> stop() async {
    for (final c in List.of(_openStreams)) {
      unawaited(c.close());
    }
    final server = _server;
    _server = null;
    await server?.shutdown().timeout(const Duration(seconds: 5), onTimeout: () {});
  }
}

class _Hello extends HelloServiceBase {
  _Hello(this.port);
  final _Port port;

  @override
  Future<HelloResponse> sayHello(ServiceCall call, HelloRequest request) async {
    port.enter(call, 'sayHello');
    return HelloResponse(message: 'hi ${request.name}');
  }

  @override
  Stream<HelloResponse> sayHelloStream(ServiceCall call, Stream<HelloRequest> request) async* {
    port.enter(call, 'sayHelloStream');
  }
}

class _Core extends CoreServiceBase {
  _Core(this.port);
  final _Port port;

  @override
  Future<CoreInfoResponse> start(ServiceCall call, StartRequest request) async {
    port.enter(call, 'start');
    return CoreInfoResponse(messageType: MessageType.EMPTY);
  }

  @override
  Stream<CoreInfoResponse> coreInfoListener(ServiceCall call, Empty request) =>
      port.hold<CoreInfoResponse>(call, 'coreInfoListener', CoreInfoResponse(coreState: CoreStates.STARTED));

  @override
  Stream<OutboundGroupList> outboundsInfo(ServiceCall call, Empty request) =>
      port.hold<OutboundGroupList>(call, 'outboundsInfo', null);

  @override
  Stream<OutboundGroupList> mainOutboundsInfo(ServiceCall call, Empty request) =>
      port.hold<OutboundGroupList>(call, 'mainOutboundsInfo', null);

  @override
  Future<SystemInfo> getSystemInfo(ServiceCall call, Empty request) async {
    port.enter(call, 'getSystemInfo');
    return SystemInfo();
  }

  @override
  Stream<SystemInfo> getSystemInfoStream(ServiceCall call, Empty request) =>
      port.hold<SystemInfo>(call, 'getSystemInfoStream', null);

  @override
  Future<ParseResponse> parse(ServiceCall call, ParseRequest request) async {
    port.enter(call, 'parse');
    return ParseResponse(responseCode: ResponseCode.OK, content: 'config');
  }

  @override
  Future<CoreInfoResponse> changeHiddifySettings(ServiceCall call, ChangeHiddifySettingsRequest request) async {
    port.enter(call, 'changeHiddifySettings');
    return CoreInfoResponse(messageType: MessageType.EMPTY);
  }

  @override
  Future<CoreInfoResponse> stop(ServiceCall call, Empty request) async {
    port.enter(call, 'stop');
    return CoreInfoResponse(messageType: MessageType.EMPTY);
  }

  @override
  Future<CoreInfoResponse> restart(ServiceCall call, StartRequest request) async {
    port.enter(call, 'restart');
    return CoreInfoResponse(messageType: MessageType.EMPTY);
  }

  @override
  Future<Response> selectOutbound(ServiceCall call, SelectOutboundRequest request) async {
    port.enter(call, 'selectOutbound');
    return Response(code: ResponseCode.OK);
  }

  @override
  Future<Response> urlTest(ServiceCall call, UrlTestRequest request) async {
    port.enter(call, 'urlTest');
    return Response(code: ResponseCode.OK);
  }

  @override
  Stream<LogMessage> logListener(ServiceCall call, LogRequest request) =>
      port.hold<LogMessage>(call, 'logListener', null);

  @override
  Future<Empty> close(ServiceCall call, CloseRequest request) async {
    port.enter(call, 'close');
    port.closeModes.add(request.mode);
    return Empty();
  }

  @override
  Future<LANIPResponse> getLANIP(ServiceCall call, Empty request) async {
    port.enter(call, 'getLANIP');
    return LANIPResponse();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Заглушка Kotlin: методы канала и два события службы. Как LiveData в `MainActivity`: при каждой подписке на `service.status`
/// повторяет ТЕКУЩЕЕ состояние, при подписке на `service.alerts` — ПОСЛЕДНЮЮ ошибку (она приходит как `Stopped`).
class _Kotlin {
  _Kotlin(this.log);
  final List<String> log;

  String serviceStatus = 'Stopped';
  Map<String, Object?>? lastAlert;
  PlatformException? setupFails;
  Future<void> Function()? onStart;
  final asked = <String>[];

  void install() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_methodChannel, (call) async {
      asked.add(call.method);
      switch (call.method) {
        case 'get_grpc_secret':
          return _secret;
        case 'setup':
          log.add('setup');
          final failure = setupFails;
          if (failure != null) throw failure;
          return '';
        case 'start':
          await onStart?.call();
          return true;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_statusChannel, (call) async {
      if (call.method == 'listen') Timer.run(() => _send(_statusChannel.name, {'status': serviceStatus}));
      return null;
    });
    messenger.setMockMethodCallHandler(_alertsChannel, (call) async {
      final alert = lastAlert;
      if (call.method == 'listen' && alert != null) Timer.run(() => _send(_alertsChannel.name, alert));
      return null;
    });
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

  /// Служба сменила состояние (`Status` Kotlin: Stopped, Starting, Started, Stopping).
  Future<void> emit(String status) async {
    serviceStatus = status;
    _send(_statusChannel.name, {'status': status});
    await pumpEventQueue();
  }

  /// Несколько состояний подряд без передышки между ними (быстрый перезапуск службы): окно получает их одно за другим, пока
  /// обработчик ещё занят предыдущим.
  Future<void> emitBurst(List<String> statuses) async {
    for (final status in statuses) {
      serviceStatus = status;
      _send(_statusChannel.name, {'status': status});
    }
    await pumpEventQueue();
  }
}

PlatformException _portInUse() => PlatformException(code: 'setup_failed', message: 'port 17078 is already in use');

Future<void> _settle([int ms = 200]) async {
  await pumpEventQueue();
  await Future<void>.delayed(Duration(milliseconds: ms));
  await pumpEventQueue();
}

Future<void> _until(bool Function() condition, String what, {int seconds = 6}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('не дождались: $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await pumpEventQueue();
  }
}

Future<int> _freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

/// Всё, что нужно сценарию: заглушка Kotlin, два порта, настоящие интерфейс и служба.
class _Rig {
  _Rig._();

  final log = <String>[];
  late final _Kotlin kotlin;
  late final _Port front;
  late final _Port back;
  late final CoreInterfaceMobile core;
  late final HiddifyCoreService service;

  /// [status] — что Kotlin повторит при первой подписке; [backListening] — стоит ли на фоновом порту «кто-то» с самого начала
  /// (иначе порт зарезервирован, но свободен: его откроет `onStart`).
  static Future<_Rig> create({String status = 'Stopped', bool backListening = true, bool isAndroid = true}) async {
    SharedPreferences.setMockInitialValues({});
    final rig = _Rig._();
    rig.kotlin = _Kotlin(rig.log)..serviceStatus = status;
    rig.kotlin.install();
    rig.front = await _Port(requiredSecret: isAndroid ? _secret : null, log: rig.log).start();
    rig.back = _Port(log: rig.log);
    if (backListening) {
      await rig.back.start();
    } else {
      rig.back.port = await _freePort();
    }
    rig.core = CoreInterfaceMobile(isAndroid: isAndroid, frontPort: rig.front.port, backPort: rig.back.port);
    final container = ProviderContainer(
      overrides: [
        environmentProvider.overrideWithValue(Environment.prod),
        appDirectoriesProvider.overrideWith(_Dirs.new),
      ],
    );
    await container.read(sharedPreferencesProvider.future);
    await container.read(appDirectoriesProvider.future);
    rig.service = container.read(
      Provider((ref) => HiddifyCoreService(ref, coreInterface: rig.core, stoppedDelay: const Duration(milliseconds: 60))),
    );
    addTearDown(() async {
      await rig.service.stopListenSingle('');
      container.dispose();
      rig.kotlin.uninstall();
      await rig.front.stop();
      await rig.back.stop();
    });
    return rig;
  }

  Future<void> setup() async {
    final result = await service.setup().run();
    expect(result.isRight(), isTrue, reason: 'setup() должен пройти: $result');
  }

  bool backReached(String method) => back.reached.contains(method);
}

/// Фальшивое ядро без защиты паролем (как Windows): два настоящих клиента, события службы нет.
class _PlainCore extends CoreInterface {
  _PlainCore(int frontPort, int backPort) {
    final clients = CoreClients.create(
      secret: null,
      front: frontPort,
      back: backPort,
      credentials: const ChannelCredentials.insecure(),
    );
    fgClient = clients.fg;
    bgClient = clients.bg;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('служба Stopped: к фоновому порту нет ни одного вызова и ни одного заголовка', () {
    test('setup(): передний вход работает с паролем, фон молчит', () async {
      final rig = await _Rig.create();
      await rig.setup();
      await _settle();

      expect(rig.front.reached, containsAll(['sayHello', 'logListener']));
      expect(rig.front.headers.every((h) => h == _secret), isTrue, reason: 'передний вход наш: пароль идёт');
      expect(rig.back.headers, isEmpty, reason: 'фон мог занять чужой — ни одного заголовка');
      expect(rig.back.reached, isEmpty);
      expect(rig.core.isBackgroundServing, isFalse);
    });

    test('watchStatus() и watchLogs() не подключаются к фону', () async {
      final rig = await _Rig.create();
      await rig.setup();
      final shown = <CoreStatus>[];
      final subs = [
        rig.service.watchStatus().listen(shown.add),
        rig.service.watchLogs('x').listen((_) {}),
      ];
      addTearDown(() => Future.wait(subs.map((s) => s.cancel())));
      await _settle();

      expect(rig.back.headers, isEmpty);
      expect(rig.back.reached, isEmpty);
      expect(shown, isNotEmpty, reason: 'состояние окну отдаётся и без фона');
      expect(shown.last, const CoreStatus.stopped());
    });

    test('все остальные входы к фону: журнал, группы, статистика, выбор канала, проверка, остановка, перезапуск, настройки', () async {
      final rig = await _Rig.create();
      await rig.setup();
      final subs = [
        rig.service.watchGroup().listen((_) {}, onError: (_) {}),
        rig.service.watchActiveGroups().listen((_) {}, onError: (_) {}),
        rig.service.watchStats().listen((_) {}, onError: (_) {}),
      ];
      addTearDown(() => Future.wait(subs.map((s) => s.cancel())));

      expect((await rig.service.selectOutbound('g', 'o').run()).isLeft(), isTrue);
      expect((await rig.service.urlTest('g').run()).isLeft(), isTrue);
      expect((await rig.service.restart('p', 'n', false).run()).isRight(), isTrue, reason: 'нечего перезапускать — не сбой, как раньше');
      expect((await rig.service.changeOptions(_FakeOptions()).run()).isRight(), isTrue);
      expect((await rig.service.stop().run()).isRight(), isTrue);
      await _settle();

      expect(rig.back.headers, isEmpty);
      expect(rig.back.reached, isEmpty);
      // настройки при этом дошли до переднего входа: bg пропущен, как раньше при «фон ещё не запущен»
      expect(rig.front.reached, contains('changeHiddifySettings'));
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('клиент фона не отдаётся вовсе: любой будущий вызов упирается в исключение, а не в чужой порт', () async {
      final rig = await _Rig.create();
      await rig.setup();
      expect(() => rig.core.bgClient, throwsA(isA<BackgroundNotServing>()));
      await rig.kotlin.emit('Started');
      expect(rig.core.bgClient, isNotNull);
      await rig.kotlin.emit('Stopping');
      expect(() => rig.core.bgClient, throwsA(isA<BackgroundNotServing>()));
    });

    test('устаревшая ошибка из канала ошибок (LiveData повторяет её как Stopped) не гасит признак «служба запущена»', () async {
      final rig = await _Rig.create(status: 'Started');
      rig.kotlin.lastAlert = {'status': 'Stopped', 'alert': 'StartService', 'message': 'old failure'};
      await rig.setup();
      await _until(() => rig.backReached('coreInfoListener'), 'поток состояния фона');
      await _settle();

      expect(rig.core.isBackgroundServing, isTrue);
      expect(rig.back.headers.every((h) => h == _secret), isTrue);
    });
  });

  group('событие Started открывает потоки, Stopped закрывает', () {
    test('Stopped → Started: все пять потоков открываются с паролем; Stopped: все закрываются без ошибки', () async {
      final rig = await _Rig.create();
      await rig.setup();
      final errors = <Object>[];
      final subs = [
        rig.service.watchStatus().listen((_) {}),
        rig.service.watchLogs('x').listen((_) {}),
        rig.service.watchGroup().listen((_) {}, onError: errors.add),
        rig.service.watchActiveGroups().listen((_) {}, onError: errors.add),
        rig.service.watchStats().listen((_) {}, onError: errors.add),
      ];
      addTearDown(() => Future.wait(subs.map((s) => s.cancel())));
      await _settle();
      expect(rig.back.reached, isEmpty, reason: 'до Started — ничего');

      await rig.kotlin.emit('Started');
      const streams = ['coreInfoListener', 'logListener', 'outboundsInfo', 'mainOutboundsInfo', 'getSystemInfoStream'];
      await _until(() => streams.every(rig.backReached), 'пять потоков фона после Started');
      expect(rig.back.headers.every((h) => h == _secret), isTrue, reason: 'наша служба держит порт — пароль идёт');
      expect(rig.back.cancelled, isEmpty);

      await rig.kotlin.emit('Stopped');
      await _until(() => streams.every(rig.back.cancelled.contains), 'закрытие пяти потоков после Stopped');
      final calls = rig.back.reached.length;
      await _settle(300);
      expect(rig.back.reached.length, calls, reason: 'после Stopped новых обращений к фону нет');
      expect(errors, isEmpty, reason: 'закрытие по Stopped — не ошибка потока');

      await rig.kotlin.emit('Started');
      await _until(() => rig.back.reached.length > calls, 'потоки снова открылись по второму Started');
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('холодный старт окна при работающей службе: окно видит Stopped, потом Started — состояние доходит', () async {
      final rig = await _Rig.create(status: 'Stopped');
      await rig.setup();
      final shown = <CoreStatus>[];
      final sub = rig.service.watchStatus().listen(shown.add);
      addTearDown(sub.cancel);
      await _settle();
      expect(rig.back.reached, isEmpty);
      expect(shown.last, const CoreStatus.stopped());

      await rig.kotlin.emit('Started');
      await _until(() => shown.any((s) => s is CoreStarted), 'CoreStarted в окне');
      expect(rig.back.reached, contains('coreInfoListener'));
    });

    test('служба уже работает к первому setup(): повтор Started при подписке открывает потоки', () async {
      final rig = await _Rig.create(status: 'Started');
      await rig.setup();
      final shown = <CoreStatus>[];
      final sub = rig.service.watchStatus().listen(shown.add);
      addTearDown(sub.cancel);
      await _until(() => shown.any((s) => s is CoreStarted), 'CoreStarted в окне');
      expect(rig.back.headers.every((h) => h == _secret), isTrue);
    });

    test('Stopped после Started: окно показывает «Не подключено» (с той же задержкой, что и при конце потока); быстрый Started её отменяет', () async {
      final rig = await _Rig.create(status: 'Started');
      await rig.setup();
      final shown = <CoreStatus>[];
      final sub = rig.service.watchStatus().listen(shown.add);
      addTearDown(sub.cancel);
      await _until(() => shown.any((s) => s is CoreStarted), 'CoreStarted в окне');

      // оба события приходят подряд, пока обработчик Stopped ещё закрывает потоки: поздний «Не подключено» не должен перебить Started
      await rig.kotlin.emitBurst(['Stopped', 'Started']);
      await _settle(300);
      expect(shown.whereType<CoreStopped>().length, 1, reason: 'только исходное Stopped из setup(): «мигания» нет');
      expect(shown.last, const CoreStatus.started());
      expect(rig.core.isBackgroundServing, isTrue);

      await rig.kotlin.emit('Stopped');
      await _until(() => shown.last is CoreStopped, 'CoreStopped в окне после настоящей остановки');
    });

    test('Starting и Stopping: потоки не трогаем, но фон закрыт для новых вызовов', () async {
      final rig = await _Rig.create(status: 'Started');
      await rig.setup();
      await _until(() => rig.backReached('coreInfoListener'), 'поток состояния фона');
      final before = rig.back.reached.length;

      await rig.kotlin.emit('Stopping');
      await _settle();
      expect(rig.back.cancelled, isEmpty, reason: 'открытые потоки закончатся вместе с сервером, без вмешательства');
      expect((await rig.service.selectOutbound('g', 'o').run()).isLeft(), isTrue);
      expect(rig.back.reached.length, before, reason: 'новых вызовов нет');

      await rig.kotlin.emit('Started');
      expect((await rig.service.selectOutbound('g', 'o').run()).isRight(), isTrue);
      expect(rig.back.reached, contains('selectOutbound'));
    });

    test('окно свёрнуто (closeFront): Started потоков не открывает; возврат окна (setup) — открывает', () async {
      final rig = await _Rig.create();
      await rig.setup();
      await rig.service.closeFront();
      await rig.kotlin.emit('Started');
      await _settle();
      expect(rig.back.reached, isEmpty, reason: 'свёрнутое окно потоков не держит');

      await rig.setup();
      await _until(() => rig.backReached('coreInfoListener') && rig.backReached('logListener'), 'потоки фона после возврата окна');
      expect(rig.back.headers.every((h) => h == _secret), isTrue);
    });
  });

  group('запуск из окна: порт открыт ещё не значит «наша служба»', () {
    test('служба сообщила Started: запуск идёт, потоки открываются один раз, вызов start — с паролем', () async {
      final rig = await _Rig.create(backListening: false);
      rig.kotlin.onStart = () async {
        await rig.back.start(atPort: rig.back.port);
        await rig.kotlin.emit('Starting');
        await rig.kotlin.emit('Started');
      };
      await rig.setup();

      final result = await rig.service.start('config.json', 'name', false).run();

      expect(result.isRight(), isTrue, reason: '$result');
      expect(rig.back.reached, contains('start'));
      expect(rig.back.reached.where((m) => m == 'coreInfoListener').length, 1,
          reason: 'Started посреди запуска потоков не открывает: их откроет сам start() — иначе «Подключение…» мигнуло бы «Не подключено»');
      expect(rig.back.headers.every((h) => h == _secret), isTrue);
    }, timeout: const Timeout(Duration(seconds: 90)));

    test('порт занял чужой, а Started не пришло: запуск не удался, чужому не ушло ни одного вызова', () async {
      final rig = await _Rig.create(backListening: false);
      rig.kotlin.onStart = () async {
        await rig.back.start(atPort: rig.back.port); // кто-то слушает порт, а наша служба не поднялась
        await rig.kotlin.emit('Starting');
      };
      await rig.setup();

      final result = await rig.service.start('config.json', 'name', false).run();

      expect(result.isLeft(), isTrue);
      expect(rig.back.headers, isEmpty, reason: 'ни пароля, ни вызова start чужому процессу');
      expect(rig.back.reached, isEmpty);
      expect(rig.kotlin.asked.where((m) => m == 'stop').length, 2,
          reason: 'один stop — подготовка запуска, второй — отмена запуска, который не удался');
    }, timeout: const Timeout(Duration(seconds: 90)));
  });

  group('передний вход: между closeFront и успешным setup() вызовов с паролем нет', () {
    test('вход закрыт — сначала setup, потом вызов (parse, validate, getLANIP, настройки, журнал)', () async {
      final rig = await _Rig.create();
      await rig.setup();
      await rig.service.closeFront();
      rig.log.clear();

      expect((await rig.service.generateFullConfigByPath('/p').run()).isRight(), isTrue);
      expect(rig.log.indexOf('setup'), greaterThanOrEqualTo(0), reason: 'вход пришлось поднимать');
      expect(rig.log.indexOf('setup'), lessThan(rig.log.indexOf('parse')));
      expect(rig.log.indexOf('setup'), lessThan(rig.log.indexOf('sayHello')), reason: 'setup() и сам говорит с портом только после Kotlin');

      await rig.service.closeFront();
      rig.log.clear();
      expect((await rig.service.getLANIP().run()).isRight(), isTrue);
      expect(rig.log.indexOf('setup'), lessThan(rig.log.indexOf('getLANIP')));

      await rig.service.closeFront();
      rig.log.clear();
      expect((await rig.service.validateConfigByPath('/p', '/t', false).run()).isRight(), isTrue);
      expect(rig.log.indexOf('setup'), lessThan(rig.log.indexOf('parse')));

      await rig.service.closeFront();
      rig.log.clear();
      expect((await rig.service.changeOptions(_FakeOptions()).run()).isRight(), isTrue);
      expect(rig.log.indexOf('setup'), lessThan(rig.log.indexOf('changeHiddifySettings')));

      await rig.service.closeFront();
      rig.log.clear();
      final logs = rig.service.watchLogs('x').listen((_) {});
      addTearDown(logs.cancel);
      await _until(() => rig.log.contains('logListener'), 'передний журнал');
      expect(rig.log.indexOf('setup'), lessThan(rig.log.indexOf('logListener')));
    });

    test('setup отказал (порт занят чужим): ни одного заголовка на этот порт, результат — отказ', () async {
      final rig = await _Rig.create();
      await rig.setup();
      await rig.service.closeFront();
      rig.kotlin.setupFails = _portInUse();
      final headersBefore = rig.front.headers.length;
      final asked = rig.kotlin.asked.where((m) => m == 'setup').length;

      expect((await rig.service.generateFullConfigByPath('/p').run()).isLeft(), isTrue);
      expect((await rig.service.validateConfigByPath('/p', '/t', false).run()).isLeft(), isTrue);
      expect((await rig.service.getLANIP().run()).isLeft(), isTrue);
      // порт занят чужим — понятный отказ (T-027, мелочи #228: окно «Подключить» говорит об этом словами), не StateError
      await expectLater(rig.service.changeOptions(_FakeOptions()).run(), throwsA(isA<OtherAppBusy>()));
      final logs = rig.service.watchLogs('x').listen((_) {});
      addTearDown(logs.cancel);
      await _settle();

      expect(rig.front.headers.length, headersBefore, reason: 'свободный порт — ни одного вызова с паролем');
      expect(rig.kotlin.asked.where((m) => m == 'setup').length, greaterThan(asked), reason: 'каждый вызов пробовал поднять вход');
    });

    test('первый setup() отказал, затем порт освободился: следующий вызов сам поднимает вход и идёт', () async {
      final rig = await _Rig.create();
      rig.kotlin.setupFails = _portInUse();
      expect((await rig.service.setup().run()).isLeft(), isTrue);
      expect(rig.front.headers, isEmpty);

      rig.kotlin.setupFails = null;
      expect((await rig.service.getLANIP().run()).isRight(), isTrue);
      expect(rig.front.reached, contains('getLANIP'));
      expect(rig.front.headers.every((h) => h == _secret), isTrue);
    });

    test('два вызова разом при закрытом входе — один setup', () async {
      final rig = await _Rig.create();
      await rig.setup();
      await rig.service.closeFront();
      rig.log.clear();

      await Future.wait([rig.service.getLANIP().run(), rig.service.generateFullConfigByPath('/p').run()]);

      expect(rig.log.where((e) => e == 'setup').length, 1);
      expect(rig.log, containsAll(['getLANIP', 'parse']));
    });

    test('closeFront ещё идёт, а вызов уже пришёл: порядок close → setup → вызов', () async {
      final rig = await _Rig.create();
      await rig.setup();
      rig.log.clear();

      final closing = rig.service.closeFront();
      final lan = rig.service.getLANIP().run();
      await Future.wait([closing, lan]);

      expect(rig.log.indexOf('close'), greaterThanOrEqualTo(0));
      expect(rig.log.indexOf('close'), lessThan(rig.log.indexOf('setup')));
      expect(rig.log.indexOf('setup'), lessThan(rig.log.indexOf('getLANIP')));
    });

    test('вход открыт — вызов идёт сразу, без лишнего setup', () async {
      final rig = await _Rig.create();
      await rig.setup();
      await _settle(); // потоки, которые открыл сам setup(), уже дошли до сервера
      rig.log.clear();
      expect((await rig.service.getLANIP().run()).isRight(), isTrue);
      expect(rig.log, ['getLANIP'], reason: 'вход открыт — ни лишнего setup, ни второго hello');
    });
  });

  group('без защиты паролем (Windows, iOS) всё как раньше', () {
    test('Windows-подобное ядро: потоки фона открываются без события службы, вызовы идут', () async {
      final log = <String>[];
      final front = await _Port(log: log).start();
      final back = await _Port(log: log).start();
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer(
        overrides: [environmentProvider.overrideWithValue(Environment.prod), appDirectoriesProvider.overrideWith(_Dirs.new)],
      );
      await container.read(sharedPreferencesProvider.future);
      await container.read(appDirectoriesProvider.future);
      final service = container.read(Provider((ref) => HiddifyCoreService(ref, coreInterface: _PlainCore(front.port, back.port))));
      addTearDown(() async {
        await service.stopListenSingle('');
        container.dispose();
        await front.stop();
        await back.stop();
      });

      expect(service.core.isPasswordGuarded, isFalse);
      expect(service.core.isBackgroundServing, isTrue);
      expect((await service.setup().run()).isRight(), isTrue);
      await _until(() => back.reached.contains('coreInfoListener') && back.reached.contains('logListener'), 'потоки фона');
      expect((await service.selectOutbound('g', 'o').run()).isRight(), isTrue);
      expect(back.reached, contains('selectOutbound'));
      expect(front.headers.every((h) => h == null), isTrue, reason: 'пароля на Windows нет и не появилось');
    });

    test('iOS-подобное мобильное ядро (isAndroid: false): пароль не спрашивается, потоки фона открываются без события службы', () async {
      final rig = await _Rig.create(isAndroid: false);
      await rig.setup();
      await _until(() => rig.backReached('coreInfoListener'), 'поток состояния фона');

      expect(rig.core.isPasswordGuarded, isFalse);
      expect(rig.kotlin.asked, isNot(contains('get_grpc_secret')));
      expect(rig.back.headers.every((h) => h == null), isTrue);
      expect(rig.core.bgClient, isNotNull);
    });
  });

  group('ворота по исходникам: число мест, где окно берёт клиента ядра (N из N)', () {
    String code(String path) => File(path)
        .readAsStringSync()
        .replaceAll('\r\n', '\n')
        .split('\n')
        .where((l) => !l.trimLeft().startsWith('//'))
        .join('\n');

    int count(String text, String needle) => needle.allMatches(text).length;

    test('передний клиент: четыре места — журнал в setup(), `_front()`, два закрытия в closeFront; остальное идёт через `_front()`', () {
      final service = code('lib/hiddifycore/hiddify_core_service.dart');
      final lines = service.split('\n').where((l) => l.contains('core.fgClient')).map((l) => l.trim()).toList();
      expect(lines, unorderedEquals([
        'await startListeningLogs("fg", core.fgClient);',
        'Future<CoreClient?> _front() async => await _ensureFront() ? core.fgClient : null;',
        'await core.fgClient.close(CloseRequest(mode: SetupMode.GRPC_NORMAL_INSECURE));',
        'await core.fgClient.close(CloseRequest(mode: SetupMode.GRPC_NORMAL));',
      ]));
      // новый вызов переднего клиента обязан идти через `_front()`: он поднимает закрытый вход, а не шлёт пароль в свободный порт
      expect(count(service, 'await _front()'), 6, reason: 'validate (2), generateFull, changeOptions, watchLogs, getLANIP');
    });

    test('фоновый клиент: каждое обращение к `core.bgClient` стоит под проверкой «служба запущена» (число мест зафиксировано)', () {
      final service = code('lib/hiddifycore/hiddify_core_service.dart');
      // setup (2), _openBackgroundStreams (2), start (2 потока + 2 вызова start), changeOptions, stop, restart, watchGroup, watchActiveGroups,
      // watchStats, selectOutbound, urlTest, watchStatus, watchLogs — новое место без проверки = красный тест.
      // W-1 (15.12.2026): +1 — повтор запуска после остатка TUN-адаптера (`_retryStartAfterStaleTun`: `_mayUseBackground` проверен в цикле
      // перед каждым вызовом `start`, на Windows пароля нет, служба Kotlin не участвует).
      expect(count(service, 'core.bgClient'), 19);
      expect(count(service, '_mayUseBackground'), greaterThanOrEqualTo(12));
      expect(count(service, '_whileServing<'), 4, reason: 'определение и три потока: watchGroup, watchActiveGroups, watchStats');
    });

    test('события службы идут по очереди: обработчик вызывается только из цепочки `_serviceEvents` (поведением это не поймать: гонка узкая)', () {
      final service = code('lib/hiddifycore/hiddify_core_service.dart');
      expect(service.contains('_serviceEvents = _serviceEvents.then((_) => _handleServiceStatus(status));'), isTrue);
      expect(count(service, '_handleServiceStatus('), 2, reason: 'определение и единственный вызов — из цепочки');
    });

    test('мобильный интерфейс: `bgClient` отдаётся только при `isBackgroundServing`, признак берётся только из канала состояния', () {
      final mobile = code('lib/hiddifycore/core_interface/core_interface_mobile.dart');
      final getter = mobile.substring(mobile.indexOf('CoreClient get bgClient {'), mobile.indexOf('set bgClient('));
      expect(getter.indexOf('if (!isBackgroundServing) throw const BackgroundNotServing();'), greaterThanOrEqualTo(0));
      expect(getter.indexOf('isBackgroundServing'), lessThan(getter.indexOf('return client;')));
      // `doOnData(_noteServiceStatus)` — только на потоке состояния; у канала ошибок его нет (LiveData повторяет последнюю ошибку)
      expect(count(mobile, '_noteServiceStatus'), 2, reason: 'объявление и один вызов');
      final alertsLine = mobile.split('\n').firstWhere((l) => l.contains('final alerts ='));
      expect(alertsLine.contains('_noteServiceStatus'), isFalse);
      // setupBackground: после «порт открыт» ждёт `Started`, прежде чем вернуть «запущено»
      final back = mobile.substring(mobile.indexOf('Future<CoreStatus> setupBackground('), mobile.indexOf('Future<bool> _waitServing('));
      expect(back.indexOf('_waitServing()'), greaterThan(back.indexOf('waitUntilPort(_backPort, true')));
      expect(back.indexOf('_waitServing()'), lessThan(back.indexOf('return const CoreStarted();')));
    });
  });
}
