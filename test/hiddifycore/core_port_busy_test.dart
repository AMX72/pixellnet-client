import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/core/model/environment.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/hiddifycore/core_interface/core_auth.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface_mobile.dart';
import 'package:hiddify/hiddifycore/core_setup_problem.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hiddify/hiddifycore/init_signal.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:toastification/toastification.dart';

/// T-027, Б-1, мелочи проверки на POCO (#228), ветка fix/port-busy-ux.
///
/// 1. Передний порт занят чужой программой: окно показывало только «Не подключено». Теперь причина узнаётся, на главный экран и в тост
///    идёт понятный текст (без номера порта, без пароля), а при «Подключить» — окно с тем же текстом.
/// 2. Чужой ушёл с порта, а вход поднимался только при следующем возврате окна. Теперь `setup()` повторяется с отступами (2/5/10 с в
///    приложении), по одному, не больше трёх за показ окна, только пока окно на экране; пароль чужому не уходит ни в одной попытке.
/// 3. «Подключить»: после `Started` цикл ожидания в `setupBackground` не выходил (`break` в `switch` выходит из `switch`) — лишние 4 с.
///    И «остановлено» из первого события потока состояния (оно приходит до вызова `Start`) мигало «Не подключено» на ≈ 11 мс.
///
/// Здесь настоящие `CoreInterfaceMobile` и `HiddifyCoreService`; Kotlin — заглушка каналов (`setup` ведёт себя как ядро: порт занят —
/// ошибка «port … is already in use», свободен — поднимает наш сервер); на портах настоящие gRPC-серверы dart:io, записывающие
/// заголовок каждого вызова. «Чужая программа» — сервер, принимающий всё: пустой журнал = к порту не обращались и пароль не уходил.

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

/// Ядро без пароля, как настольное: отказ `setup()` приходит строкой (на Android — исключением платформы).
class _StringCore extends CoreInterface {
  _StringCore(this.answer);
  String answer;
  int calls = 0;

  @override
  Future<String> setup(Directories directories, bool debug, int mode) async {
    calls++;
    return answer;
  }
}

/// Тост, который записывает текст (настоящий вызывает `toastification`, которому в тесте негде показаться).
class _Toast extends InAppNotificationController {
  final errors = <String>[];

  @override
  ToastificationItem? showErrorToast(String message) {
    errors.add(message);
    return null;
  }
}

/// Один порт: gRPC-сервер, записывающий заголовок пароля каждого вызова. `requiredSecret == null` — «чужой» (принимает всё).
class _Port {
  _Port({this.requiredSecret});

  final String? requiredSecret;
  final headers = <String?>[];
  final reached = <String>[];
  final _infoStreams = <StreamController<CoreInfoResponse>>[];
  final _open = <StreamController<dynamic>>[];

  /// Что ядро говорит первым, когда к нему подключается слушатель состояния (hcore/coreinfo.go: `stream.Send(currentCoreInfo())`).
  CoreInfoResponse infoSnapshot = CoreInfoResponse(coreState: CoreStates.STOPPED);

  /// Что делает вызов `Start`: по умолчанию ядро сообщает STARTING и STARTED через поток состояния.
  List<CoreInfoResponse> onStartPublish = [
    CoreInfoResponse(coreState: CoreStates.STARTING),
    CoreInfoResponse(coreState: CoreStates.STARTED),
  ];
  Server? _server;
  int port = 0;

  bool get listening => _server != null;

  void enter(ServiceCall call, String method) {
    final header = call.clientMetadata?[coreSecretHeader];
    headers.add(header);
    if (requiredSecret != null && header != requiredSecret) throw GrpcError.unauthenticated('invalid core credentials');
    reached.add(method);
  }

  Stream<T> hold<T>(ServiceCall call, String method, T? first, {List<StreamController<T>>? register}) {
    enter(call, method);
    final controller = StreamController<T>();
    _open.add(controller);
    register?.add(controller);
    if (first != null) controller.add(first);
    return controller.stream;
  }

  /// Дождаться, пока клиент откроет поток состояния, и разослать в него [events].
  Future<void> publish(List<CoreInfoResponse> events) async {
    final end = DateTime.now().add(const Duration(seconds: 2));
    while (_infoStreams.isEmpty && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    for (final e in events) {
      for (final s in _infoStreams) {
        s.add(e);
      }
    }
  }

  Future<_Port> start({int? atPort}) async {
    final server = Server.create(services: [_Hello(this), _Core(this)]);
    await server.serve(address: InternetAddress.loopbackIPv4, port: atPort ?? port);
    _server = server;
    port = server.port!;
    return this;
  }

  Future<void> stop() async {
    for (final c in List.of(_open)) {
      unawaited(c.close());
    }
    _open.clear();
    _infoStreams.clear();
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
    await port.publish(port.onStartPublish);
    return CoreInfoResponse(messageType: MessageType.EMPTY);
  }

  @override
  Stream<CoreInfoResponse> coreInfoListener(ServiceCall call, Empty request) =>
      port.hold<CoreInfoResponse>(call, 'coreInfoListener', port.infoSnapshot, register: port._infoStreams);

  @override
  Stream<LogMessage> logListener(ServiceCall call, LogRequest request) => port.hold<LogMessage>(call, 'logListener', null);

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
  Future<Empty> close(ServiceCall call, CloseRequest request) async {
    port.enter(call, 'close');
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

PlatformException _portInUse([int port = 17088]) =>
    PlatformException(code: 'setup_failed', message: 'port $port is already in use');

/// Заглушка Kotlin. `setup` ведёт себя как ядро (`Setup` в grpc_server.go): занят чужим — ошибка «port … is already in use»,
/// свободен — наш сервер встаёт на порт.
class _Kotlin {
  _Kotlin(this.rig);
  final _Rig rig;

  int setupCalls = 0;
  PlatformException? setupFails;
  Future<void> Function()? onStart;

  void install() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_methodChannel, (call) async {
      switch (call.method) {
        case 'get_grpc_secret':
          return _secret;
        case 'setup':
          setupCalls++;
          final failure = setupFails;
          if (failure != null) throw failure;
          final squatter = rig.squatter;
          if (squatter != null && squatter.listening) throw _portInUse(squatter.port);
          if (!rig.front.listening) await rig.front.start(atPort: rig.front.port);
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
    messenger.setMockMethodCallHandler(_alertsChannel, (call) async => null);
  }

  String serviceStatus = 'Stopped';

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
}

Future<int> _freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

Future<void> _until(bool Function() condition, String what, {int seconds = 6}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('не дождались: $what');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await pumpEventQueue();
  }
}

Future<void> _wait(int ms) async {
  await Future<void>.delayed(Duration(milliseconds: ms));
  await pumpEventQueue();
}

/// Отступы повторов в тестах: те же три попытки, что и в приложении (2/5/10 с), только в миллисекундах.
const _retryDelays = [Duration(milliseconds: 40), Duration(milliseconds: 80), Duration(milliseconds: 120)];

class _Rig {
  _Rig._();

  late final _Kotlin kotlin;
  late final _Port front;
  late final _Port back;
  _Port? squatter;
  late final CoreInterfaceMobile core;
  late final HiddifyCoreService service;
  late final ProviderContainer container;
  final toast = _Toast();
  final restarts = <int>[];
  late final Translations t;

  /// [squatFront] — передний порт с самого начала занят чужой программой. [backListening] — фоновый порт уже слушает (иначе его
  /// откроет `onStart`, как поднявшаяся служба).
  static Future<_Rig> create({
    bool squatFront = false,
    bool backListening = true,
    List<Duration> retryDelays = _retryDelays,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final rig = _Rig._();
    rig.kotlin = _Kotlin(rig)..install();
    rig.front = _Port(requiredSecret: _secret);
    rig.front.port = await _freePort();
    if (squatFront) {
      rig.squatter = _Port();
      rig.squatter!.port = rig.front.port;
      await rig.squatter!.start();
    }
    rig.back = _Port();
    if (backListening) {
      await rig.back.start();
    } else {
      rig.back.port = await _freePort();
    }
    rig.core = CoreInterfaceMobile(isAndroid: true, frontPort: rig.front.port, backPort: rig.back.port);
    rig.container = ProviderContainer(
      overrides: [
        environmentProvider.overrideWithValue(Environment.prod),
        appDirectoriesProvider.overrideWith(_Dirs.new),
        translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
        inAppNotificationControllerProvider.overrideWithValue(rig.toast),
      ],
    );
    final container = rig.container;
    await container.read(sharedPreferencesProvider.future);
    await container.read(appDirectoriesProvider.future);
    rig.t = await container.read(translationsProvider.future);
    container.listen(coreRestartSignalProvider, (_, next) => rig.restarts.add(next));
    rig.service = container.read(
      Provider(
        (ref) => HiddifyCoreService(
          ref,
          coreInterface: rig.core,
          stoppedDelay: const Duration(milliseconds: 60),
          frontRetryDelays: retryDelays,
        ),
      ),
    );
    addTearDown(() async {
      await rig.service.stopListenSingle('');
      container.dispose();
      rig.kotlin.uninstall();
      await rig.front.stop();
      await rig.back.stop();
      await rig.squatter?.stop();
    });
    return rig;
  }

  CoreSetupProblem? get problem => container.read(coreSetupProblemProvider);

  /// Чужая программа ушла с порта.
  Future<void> squatterLeaves() async {
    await squatter!.stop();
  }

  /// Передний вход поднят нашим сервером и ответил на `sayHello` с паролем.
  bool get frontUp => front.listening && front.reached.contains('sayHello');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('причина отказа узнаётся по ответу ядра', () {
    test('PlatformException(setup_failed, port N is already in use) — порт занят', () {
      expect(classifyCoreSetupError(_portInUse()), CoreSetupProblem.portBusy);
      expect(classifyCoreSetupError(_portInUse(17078)), CoreSetupProblem.portBusy, reason: 'мост: другой номер порта');
    });

    test('тот же отказ строкой (так он приходит из TaskEither и из настольного ядра)', () {
      expect(
        classifyCoreSetupError('PlatformException(setup_failed, port 17088 is already in use, null, null)'),
        CoreSetupProblem.portBusy,
      );
      expect(classifyCoreSetupError('port 17088 is already in use'), CoreSetupProblem.portBusy);
    });

    test('другие отказы причиной не считаются: пароля нет, служба не поднялась, пусто', () {
      expect(classifyCoreSetupError(PlatformException(code: 'setup_failed', message: 'grpc secret unavailable')), isNull);
      expect(classifyCoreSetupError('Bad state: the core front client is not ready'), isNull);
      expect(classifyCoreSetupError(StateError('x')), isNull);
      expect(classifyCoreSetupError(null), isNull);
      expect(classifyCoreSetupError(''), isNull);
    });

    test('текст для человека: на языке приложения, без номера порта, без слов «порт» и «PlatformException», без пароля', () async {
      for (final locale in AppLocale.values) {
        final t = await locale.buildTranslations();
        final text = CoreSetupProblem.portBusy.message(t);
        final title = CoreSetupProblem.portBusy.title(t);
        expect(text, isNotEmpty, reason: locale.languageTag);
        expect(title, isNotEmpty, reason: locale.languageTag);
        expect(RegExp(r'\d').hasMatch(text + title), isFalse, reason: '${locale.languageTag}: без номера порта');
        expect(text.toLowerCase().contains('vpn'), isFalse);
        expect(text.contains('PlatformException'), isFalse);
        expect(text.contains(_secret), isFalse);
      }
      final ru = await AppLocale.ru.buildTranslations();
      expect(CoreSetupProblem.portBusy.message(ru), contains('Другое приложение'));
      expect(CoreSetupProblem.portBusy.message(ru).toLowerCase(), isNot(contains('порт')));
      final en = await AppLocale.en.buildTranslations();
      expect(CoreSetupProblem.portBusy.message(en), contains('Another app'));
    });

    test('ConnectionFailure.otherAppBusy: окно ошибки «Подключить» говорит тем же текстом', () async {
      final ru = await AppLocale.ru.buildTranslations();
      final shown = const ConnectionFailure.otherAppBusy().present(ru);
      expect(shown.type, CoreSetupProblem.portBusy.title(ru));
      expect(shown.message, CoreSetupProblem.portBusy.message(ru));
    });
  });

  group('передний порт занят: человеку понятный текст, пароль чужому не уходит', () {
    test('setup() отказал: причина — «порт занят», чужому ни одного заголовка, окно «ядро не поднято»', () async {
      final rig = await _Rig.create(squatFront: true);

      final result = await rig.service.setup().run();

      expect(result.isLeft(), isTrue);
      expect(rig.problem, CoreSetupProblem.portBusy);
      expect(rig.squatter!.headers, isEmpty, reason: 'ни пароля, ни вызова чужому процессу');
      expect(rig.squatter!.reached, isEmpty);
      expect(rig.core.isInitialized(), isFalse);
    });

    test('init(): тост говорит словами для человека, а не «PlatformException(setup_failed, …)»', () async {
      final rig = await _Rig.create(squatFront: true);

      await rig.service.init();

      expect(rig.toast.errors, [CoreSetupProblem.portBusy.message(rig.t)]);
      expect(rig.toast.errors.single.contains('PlatformException'), isFalse);
      expect(rig.service.statusController.valueOrNull, const CoreStatus.stopped());
    });

    test('другой отказ (нет пароля): причины нет, тост — как был, повторов нет', () async {
      final rig = await _Rig.create();
      rig.kotlin.setupFails = PlatformException(code: 'setup_failed', message: 'grpc secret unavailable');

      await rig.service.init();
      await _wait(400);

      expect(rig.problem, isNull);
      expect(rig.toast.errors.single, contains('grpc secret unavailable'));
      expect(rig.kotlin.setupCalls, 1, reason: 'повторять нечего: чужой порт ни при чём');
      // и «Подключить» отвечает, как раньше, а не словами про чужую программу, которой нет
      await expectLater(rig.service.changeOptions(_FakeOptions()).run(), throwsA(isA<StateError>()));
    });

    test('«Подключить» при чужом на порту: changeOptions отвечает понятным отказом, а не StateError', () async {
      final rig = await _Rig.create(squatFront: true);
      await rig.service.init();

      await expectLater(rig.service.changeOptions(_FakeOptions()).run(), throwsA(isA<OtherAppBusy>()));
      expect(rig.squatter!.headers, isEmpty);
    });
  });

  group('чужой ушёл с порта: вход поднимается сам, пока окно на экране', () {
    test('2-я попытка: чужой ушёл — вход поднят с паролем, подсказка снята, окно переподписывается, чужому ни байта', () async {
      final rig = await _Rig.create(squatFront: true);
      await rig.service.init();
      expect(rig.problem, CoreSetupProblem.portBusy);

      await _until(() => rig.kotlin.setupCalls >= 2, 'первый повтор');
      await rig.squatterLeaves();
      await _until(() => rig.frontUp, 'вход поднят повтором');
      await _until(() => rig.problem == null, 'подсказка снята');
      await _until(() => rig.front.reached.contains('logListener'), 'журнал переднего входа');

      expect(rig.front.headers.every((h) => h == _secret), isTrue, reason: 'наш вход — с паролем');
      expect(rig.front.reached, containsAll(['sayHello', 'logListener']));
      expect(rig.squatter!.headers, isEmpty, reason: 'за все попытки чужой не получил ни одного заголовка');
      expect(rig.restarts, isNotEmpty, reason: 'как после init(): окно заново подписывается на состояние');
      expect(rig.core.isInitialized(), isTrue);
    });

    test('после успеха повторов больше нет', () async {
      final rig = await _Rig.create(squatFront: true);
      await rig.service.init();
      await rig.squatterLeaves();
      await _until(() => rig.frontUp, 'вход поднят');
      final calls = rig.kotlin.setupCalls;

      await _wait(400);

      expect(rig.kotlin.setupCalls, calls);
    });

    test('чужой не уходит: ровно три повтора (всего 4 setup), без пачек, чужому ни байта', () async {
      final rig = await _Rig.create(squatFront: true);
      await rig.service.init();

      await _until(() => rig.kotlin.setupCalls >= 4, 'три повтора');
      await _wait(500);

      expect(rig.kotlin.setupCalls, 4, reason: '1 первая + 3 повтора с отступами, дальше тишина');
      expect(rig.problem, CoreSetupProblem.portBusy, reason: 'подсказка остаётся, пока вход не поднят');
      expect(rig.squatter!.headers, isEmpty);
      expect(rig.toast.errors.length, 1, reason: 'тост один — от init(), повторы не шумят');
    });

    test('повторы идут по одному с отступами, а не разом', () async {
      final rig = await _Rig.create(squatFront: true);
      final stamps = <int>[];
      final watch = Stopwatch()..start();
      // отмечаем моменты вызовов `setup` (счётчик растёт в заглушке)
      var seen = 0;
      final ticker = Timer.periodic(const Duration(milliseconds: 2), (_) {
        while (seen < rig.kotlin.setupCalls) {
          seen++;
          stamps.add(watch.elapsedMilliseconds);
        }
      });
      addTearDown(ticker.cancel);

      await rig.service.init();
      await _until(() => rig.kotlin.setupCalls >= 4, 'три повтора');
      await _wait(20);

      expect(stamps.length, 4);
      // отступы растут: между 2-й и 1-й попыткой >= 40 мс, между 3-й и 2-й >= 80 мс, между 4-й и 3-й >= 120 мс (с запасом на таймер)
      expect(stamps[1] - stamps[0], greaterThanOrEqualTo(30));
      expect(stamps[2] - stamps[1], greaterThanOrEqualTo(70));
      expect(stamps[3] - stamps[2], greaterThanOrEqualTo(110));
    });

    test('окно свернули (closeFront): повторы обрываются', () async {
      final rig = await _Rig.create(squatFront: true, retryDelays: const [Duration(milliseconds: 150)]);
      await rig.service.init();
      expect(rig.kotlin.setupCalls, 1);

      await rig.service.closeFront();
      await _wait(500);

      expect(rig.kotlin.setupCalls, 1, reason: 'окна на экране нет — вход не трогаем');
      expect(rig.squatter!.headers, isEmpty);
    });

    test('возврат окна (init) начинает новую серию: после трёх неудач ещё три', () async {
      final rig = await _Rig.create(squatFront: true);
      await rig.service.init();
      await _until(() => rig.kotlin.setupCalls >= 4, 'первая серия');
      await _wait(300);
      expect(rig.kotlin.setupCalls, 4);

      await rig.service.closeFront();
      await rig.service.init();
      await _until(() => rig.kotlin.setupCalls >= 8, 'вторая серия');
      await _wait(300);

      expect(rig.kotlin.setupCalls, 8, reason: '1 + 3 + 1 + 3');
      expect(rig.squatter!.headers, isEmpty);
    });

    test('setup() без окна на экране (вызов из фона) повторов не заводит', () async {
      final rig = await _Rig.create(squatFront: true);

      final result = await rig.service.setup().run();
      await _wait(400);

      expect(result.isLeft(), isTrue);
      expect(rig.problem, CoreSetupProblem.portBusy, reason: 'причина известна и без окна');
      expect(rig.kotlin.setupCalls, 1, reason: 'повторы — только пока окно на экране');
    });

    test('повтор не мешает ручному вызову: оба идут через один setup (single-flight)', () async {
      final rig = await _Rig.create(squatFront: true, retryDelays: const [Duration(milliseconds: 30)]);
      await rig.service.init();
      await rig.squatterLeaves();

      // повтор по таймеру и вызов, которому нужен передний вход, совпали по времени
      await Future.wait([
        rig.service.getLANIP().run(),
        Future<void>.delayed(const Duration(milliseconds: 30)),
      ]);
      await _until(() => rig.frontUp, 'вход поднят');
      await _wait(200);

      expect(rig.front.reached.where((m) => m == 'sayHello').length, 1, reason: 'вход поднят один раз, а не дважды');
      expect(rig.squatter!.headers, isEmpty);
    });
  });

  group('ядро без пароля (настольное) и свёрнутое окно', () {
    Future<(HiddifyCoreService, _StringCore, ProviderContainer)> desktopLike(String answer) async {
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer(
        overrides: [
          environmentProvider.overrideWithValue(Environment.prod),
          appDirectoriesProvider.overrideWith(_Dirs.new),
          translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
          inAppNotificationControllerProvider.overrideWithValue(_Toast()),
        ],
      );
      addTearDown(container.dispose);
      await container.read(sharedPreferencesProvider.future);
      await container.read(appDirectoriesProvider.future);
      final core = _StringCore(answer);
      final service = container.read(Provider((ref) => HiddifyCoreService(ref, coreInterface: core, frontRetryDelays: _retryDelays)));
      return (service, core, container);
    }

    test('отказ строкой «port N is already in use» — та же причина; другой отказ её снимает', () async {
      final (service, core, container) = await desktopLike('port 17088 is already in use');

      expect((await service.setup().run()).isLeft(), isTrue);
      expect(container.read(coreSetupProblemProvider), CoreSetupProblem.portBusy);

      core.answer = 'something else';
      expect((await service.setup().run()).isLeft(), isTrue);
      expect(container.read(coreSetupProblemProvider), isNull);
    });

    test('окно свернули, а потом setup() отказал (вызов из фона): новых повторов нет', () async {
      final (service, core, container) = await desktopLike('port 17088 is already in use');
      await service.init();
      await service.closeFront();
      final calls = core.calls;

      await service.setup().run();
      await _wait(400);

      expect(container.read(coreSetupProblemProvider), CoreSetupProblem.portBusy);
      expect(core.calls, calls + 1, reason: 'один вызов, а повторов нет: окна на экране нет');
    });
  });

  group('«Подключить»: без лишних 4 секунд и без «Не подключено» посреди «Подключения…»', () {
    Future<_Rig> readyToStart() async {
      final rig = await _Rig.create(backListening: false);
      rig.kotlin.onStart = () async {
        await rig.back.start(atPort: rig.back.port);
        await rig.kotlin.emit('Starting');
        await rig.kotlin.emit('Started');
      };
      final result = await rig.service.setup().run();
      expect(result.isRight(), isTrue, reason: '$result');
      return rig;
    }

    test('Started пришло сразу: запуск занимает меньше трёх секунд (раньше цикл ожидания крутился все 4 с)', () async {
      final rig = await readyToStart();
      final watch = Stopwatch()..start();

      final result = await rig.service.start('config.json', 'name', false).run();

      expect(result.isRight(), isTrue, reason: '$result');
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)),
          reason: '`break` внутри `switch` выходил только из `switch`: цикл ждал впустую 20 × 200 мс');
      expect(rig.back.reached, contains('start'));
      expect(rig.back.headers.every((h) => h == _secret), isTrue);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('выход по Started не отменяет настоящих проверок: Started не пришло — запуск не удался, как и раньше', () async {
      final rig = await _Rig.create(backListening: false);
      rig.kotlin.onStart = () async {
        await rig.back.start(atPort: rig.back.port); // порт открыт (кто-то слушает), а наша служба не поднялась
        await rig.kotlin.emit('Starting');
      };
      await rig.service.setup().run();

      final result = await rig.service.start('config.json', 'name', false).run();

      expect(result.isLeft(), isTrue);
      expect(rig.back.reached, isEmpty, reason: 'чужому ни вызова start, ни пароля');
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('«остановлено» из первого события потока состояния (до вызова Start) окну не показывается', () async {
      final rig = await readyToStart();
      final shown = <CoreStatus>[];
      final sub = rig.service.statusController.stream.listen(shown.add);
      addTearDown(sub.cancel);

      final result = await rig.service.start('config.json', 'name', false).run();
      await _wait(100);

      expect(result.isRight(), isTrue, reason: '$result');
      final firstStarting = shown.indexWhere((s) => s is CoreStarting);
      expect(firstStarting, greaterThanOrEqualTo(0), reason: 'было: $shown');
      expect(shown.skip(firstStarting).whereType<CoreStopped>(), isEmpty,
          reason: 'между «Подключение…» и «Подключено» не должно быть «Не подключено» (было ≈ 11 мс): $shown');
      expect(shown.last, const CoreStatus.started());
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('отказ ядра с причиной в первом событии потока по-прежнему доходит до окна', () async {
      final rig = await readyToStart();
      rig.back.infoSnapshot = CoreInfoResponse(coreState: CoreStates.STOPPED, messageType: MessageType.START_SERVICE, message: 'boom');
      rig.back.onStartPublish = [];
      final shown = <CoreStatus>[];
      final sub = rig.service.statusController.stream.listen(shown.add);
      addTearDown(sub.cancel);

      await rig.service.start('config.json', 'name', false).run();
      await _wait(100);

      expect(shown.whereType<CoreStopped>().any((s) => s.alert == CoreAlert.startService), isTrue,
          reason: 'причина сбоя — не «снимок до Start», её человеку показываем: $shown');
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('пропускается только первое событие: настоящая остановка следом показывается', () async {
      final rig = await readyToStart();
      rig.back.onStartPublish = [
        CoreInfoResponse(coreState: CoreStates.STARTING),
        CoreInfoResponse(coreState: CoreStates.STOPPED), // второе «остановлено» — уже не снимок
      ];
      final shown = <CoreStatus>[];
      final sub = rig.service.statusController.stream.listen(shown.add);
      addTearDown(sub.cancel);

      await rig.service.start('config.json', 'name', false).run();
      await _wait(100);

      final firstStarting = shown.indexWhere((s) => s is CoreStarting);
      expect(shown.skip(firstStarting).whereType<CoreStopped>(), isNotEmpty, reason: 'второе «остановлено» не прячем: $shown');
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('ворота по исходникам', () {
    String code(String path) => File(path)
        .readAsStringSync()
        .replaceAll('\r\n', '\n')
        .split('\n')
        .where((l) => !l.trimLeft().startsWith('//'))
        .join('\n');

    test('цикл ожидания Started выходит из цикла по метке, а не `break` из `switch`', () {
      final mobile = code('lib/hiddifycore/core_interface/core_interface_mobile.dart');
      final loop = mobile.substring(mobile.indexOf('Future<CoreStatus> setupBackground('), mobile.indexOf('Future<bool> _waitServing('));
      expect(loop.contains('waitStarted:'), isTrue);
      expect(loop.contains('case CoreStarted():\n            break waitStarted;'), isTrue);
      expect(RegExp(r'case CoreStarted\(\):\s*break;').hasMatch(loop), isFalse);
    });

    test('поток состояния при запуске открывается с пропуском снимка «остановлено», остальные места — как были', () {
      final service = code('lib/hiddifycore/hiddify_core_service.dart');
      expect('skipStoppedSnapshot: true'.allMatches(service).length, 1, reason: 'только `start()`');
      expect('startListeningStatus('.allMatches(service).length, 6, reason: 'определение, setup(), _openBackgroundStreams, start(), watchStatus, переподписка после обрыва (T-040)');
    });

    test('причина отказа снимается только при успехе или другой причине; повтор планируется только для «порт занят»', () {
      final service = code('lib/hiddifycore/hiddify_core_service.dart');
      expect('_noteSetupProblem('.allMatches(service).length, 4, reason: 'определение и три места в setup(): отказ ответом, успех, отказ исключением');
      expect('_scheduleFrontRetry()'.allMatches(service).length, 2, reason: 'определение и вызов из _noteSetupProblem');
    });
  });
}
