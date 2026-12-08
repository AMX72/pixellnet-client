import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/hiddifycore/core_interface/core_auth.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface_mobile.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-027, Б-1, находка Н-1 (ревью безопасности): пока окно свёрнуто, `closeFront` закрывает передний вход ядра, и его порт свободен.
/// Чужое приложение с доступом в интернет может его занять. Раньше при возврате окна `setup()` первым делом слал `sayHello` с паролем
/// (проверить «ядро уже поднято?») и только потом просил Kotlin поднять вход — пароль получал захватчик порта.
///
/// Теперь порядок обратный: сначала `invokeMethod("setup")` (наш процесс поднимает сервер; порт занят чужим — ядро отвечает ошибкой
/// «port … is already in use»), и только потом первый вызов с паролем. Здесь это проверяется настоящим `CoreInterfaceMobile.setup`:
///  - канал методов подменён заглушкой (`setup` отвечает успехом или ошибкой, `get_grpc_secret` — паролем);
///  - на портах стоят настоящие gRPC-серверы dart:io: «захватчик» (принимает всё и записывает заголовки) и «наше ядро» (требует пароль);
///  - платформа и порты подменяются параметрами конструктора (на ПК `Platform.isAndroid` ложь, а 17078 может быть занят самим окном).
/// Что ядро на занятом чужим порту отвечает ошибкой, на поднятом режиме — «готово» без пересоздания, а после `Close` слушает снова,
/// проверено в самом ядре (Go, v2/grpcguard/hcoretest и разбор grpc_server.go:44-66, 239-241, 411-418 — отчёт Н-1).

const _secret = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

const _methodChannel = MethodChannel('com.hiddify.app/method');
const _statusChannel = MethodChannel('com.hiddify.app/service.status', JSONMethodCodec());
const _alertsChannel = MethodChannel('com.hiddify.app/service.alerts', JSONMethodCodec());

final Directories _dirs = (baseDir: Directory('base'), workingDir: Directory('work'), tempDir: Directory('temp'));

/// Один «порт ядра»: настоящий gRPC-сервер, записывает заголовок пароля каждого вызова. `requiredSecret == null` — захватчик
/// (принимает любой вызов), иначе — как ядро (чужой или пустой пароль — Unauthenticated, до обработчика не доходит).
class _Port {
  _Port({this.requiredSecret, this.log});

  final String? requiredSecret;

  /// Общий журнал событий теста: сюда пишут и заглушка канала (`setup`), и сервер (`sayHello`).
  final List<String>? log;
  final headers = <String?>[];
  final reached = <String>[];
  final closeModes = <SetupMode>[];
  late final Server _server;
  late final int port;

  void enter(ServiceCall call, String method) {
    final header = call.clientMetadata?[coreSecretHeader];
    headers.add(header);
    if (requiredSecret != null && header != requiredSecret) {
      throw GrpcError.unauthenticated('invalid core credentials');
    }
    reached.add(method);
    log?.add(method);
  }

  Future<_Port> start() async {
    _server = Server.create(services: [_Hello(this), _Core(this)]);
    await _server.serve(address: InternetAddress.loopbackIPv4, port: 0);
    port = _server.port!;
    return this;
  }

  Future<void> stop() => _server.shutdown().timeout(const Duration(seconds: 5), onTimeout: () {});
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
  Future<SystemInfo> getSystemInfo(ServiceCall call, Empty request) async {
    port.enter(call, 'getSystemInfo');
    return SystemInfo();
  }

  @override
  Future<Empty> close(ServiceCall call, CloseRequest request) async {
    port.enter(call, 'close');
    port.closeModes.add(request.mode);
    return Empty();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Заглушка канала: что ответил Kotlin и что у него спросили.
class _Kotlin {
  _Kotlin({this.log});
  final List<String>? log;

  /// `null` — `setup` успешен; иначе ошибка, которую отдаёт Kotlin (`result.error("setup_failed", …)`).
  PlatformException? setupFails;
  final asked = <String>[];
  final setupArguments = <Map<Object?, Object?>>[];

  void install() {
    final binding = TestDefaultBinaryMessengerBinding.instance;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_methodChannel, (call) async {
      asked.add(call.method);
      switch (call.method) {
        case 'get_grpc_secret':
          return _secret;
        case 'setup':
          log?.add('setup');
          setupArguments.add(Map<Object?, Object?>.from(call.arguments as Map));
          final failure = setupFails;
          if (failure != null) throw failure;
          return '';
      }
      return null;
    });
    // потоки состояния службы: `setup()` подписывается на них сразу; событий в этих тестах нет
    for (final c in [_statusChannel, _alertsChannel]) {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(c, (call) async => null);
    }
  }

  /// Служба связи сообщила состояние (Kotlin `service.status`, как LiveData: `Stopped`, `Starting`, `Started`, `Stopping`).
  Future<void> emitStatus(String status) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      _statusChannel.name,
      const JSONMethodCodec().encodeSuccessEnvelope({'status': status}),
      (_) {},
    );
    await pumpEventQueue();
  }

  void uninstall() {
    final binding = TestDefaultBinaryMessengerBinding.instance;
    for (final c in [_methodChannel, _statusChannel, _alertsChannel]) {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(c, null);
    }
  }
}

Matcher _isSetupFailed = isA<PlatformException>().having((e) => e.code, 'code', 'setup_failed');

PlatformException _portInUse() => PlatformException(code: 'setup_failed', message: 'port 17078 is already in use');

/// Фальшивое ядро для `HiddifyCoreService.closeFront`: два настоящих клиента (передний и фоновый) на разные порты.
class _TwoClientCore extends CoreInterface {
  _TwoClientCore(CoreClients clients) {
    fgClient = clients.fg;
    bgClient = clients.bg;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoreInterfaceMobile.setup на Android: сначала setup, потом первый вызов с паролем', () {
    late _Port front;
    late _Port back;
    late _Kotlin kotlin;
    late List<String> log;

    setUp(() {
      log = [];
      kotlin = _Kotlin(log: log)..install();
    });

    tearDown(() async {
      kotlin.uninstall();
      await front.stop();
      await back.stop();
    });

    test('захватчик порта (setup ответил «port … is already in use») не получает ни пароля, ни вызова', () async {
      front = await _Port().start(); // чужое приложение слушает порт переднего входа
      back = await _Port().start();
      kotlin.setupFails = _portInUse();
      final core = CoreInterfaceMobile(isAndroid: true, frontPort: front.port, backPort: back.port);

      await expectLater(core.setup(_dirs, false, 3), throwsA(_isSetupFailed));

      expect(front.headers, isEmpty, reason: 'захватчик не должен получить заголовок с паролем');
      expect(front.reached, isEmpty, reason: 'и ни одного вызова: hello не отправлялся');
      expect(back.headers, isEmpty);
      expect(kotlin.asked, containsAll(['get_grpc_secret', 'setup']));
    });

    test('порядок: «setup» раньше первого «sayHello», setup один, hello один — даже если вход уже поднят', () async {
      front = await _Port(requiredSecret: _secret, log: log).start(); // вход уже поднят (окно вернулось, closeFront не успел)
      back = await _Port(requiredSecret: _secret, log: log).start();
      final core = CoreInterfaceMobile(isAndroid: true, frontPort: front.port, backPort: back.port);

      expect(await core.setup(_dirs, false, 3), '');

      expect(log, ['setup', 'sayHello']);
      expect(front.headers, [_secret], reason: 'первый вызов с паролем — в уже подтверждённый вход');
      // и в Kotlin ушли настоящие порт и режим, а не числа по умолчанию
      expect(kotlin.setupArguments.single['grpcPort'], front.port);
      expect(kotlin.setupArguments.single['mode'], 3);
    });

    test('вход поднят после setup (порт был свободен): hello идёт уже в него', () async {
      front = await _Port(requiredSecret: _secret, log: log).start();
      back = await _Port(requiredSecret: _secret, log: log).start();
      final core = CoreInterfaceMobile(isAndroid: true, frontPort: front.port, backPort: back.port);

      await core.setup(_dirs, false, 3);

      // клиенты рабочие и несут пароль; фоновый клиент отдаётся только когда служба связи сообщила `Started` (остаток Н-1)
      await kotlin.emitStatus('Started');
      await core.fgClient.getSystemInfo(Empty());
      await core.bgClient.getSystemInfo(Empty());
      expect(front.reached, ['sayHello', 'getSystemInfo']);
      expect(back.reached, ['getSystemInfo']);
    });

    test('после неудачного setup клиенты, оставшиеся от прошлого раза, пароль больше не шлют', () async {
      // оба порта принимают всё и записывают заголовки: так видно, ушёл ли пароль
      front = await _Port(log: log).start();
      back = await _Port(log: log).start();
      final core = CoreInterfaceMobile(isAndroid: true, frontPort: front.port, backPort: back.port);
      await core.setup(_dirs, false, 3);
      await kotlin.emitStatus('Started'); // служба работает: к фону окно может обращаться, и после отказа переднего входа тоже
      await core.fgClient.getSystemInfo(Empty());
      expect(front.headers.every((h) => h == _secret), isTrue, reason: 'пока вход подтверждён, пароль идёт');
      front.headers.clear();
      back.headers.clear();

      // окно свернули, порт занят чужим, окно вернулось: setup отказал
      kotlin.setupFails = _portInUse();
      await expectLater(core.setup(_dirs, false, 3), throwsA(_isSetupFailed));

      await core.fgClient.getSystemInfo(Empty());
      await core.bgClient.getSystemInfo(Empty());
      await core.fgClient.close(CloseRequest(mode: SetupMode.GRPC_NORMAL_INSECURE));
      expect(front.headers, [null, null], reason: 'передний клиент после отказа — без пароля');
      expect(back.headers, [null], reason: 'фоновый — тоже: вход не подтверждён');
    });

    test('первый setup отказал: клиентов нет вовсе (окно, как и раньше, видит «ядро не поднято»)', () async {
      front = await _Port().start();
      back = await _Port().start();
      kotlin.setupFails = _portInUse();
      final core = CoreInterfaceMobile(isAndroid: true, frontPort: front.port, backPort: back.port);
      await expectLater(core.setup(_dirs, false, 3), throwsA(_isSetupFailed));
      expect(core.isInitialized(), isFalse);
      expect(front.headers, isEmpty);
    });

    test('ошибка Kotlin доходит как PlatformException с кодом setup_failed и без пароля в тексте', () async {
      front = await _Port().start();
      back = await _Port().start();
      kotlin.setupFails = _portInUse();
      final core = CoreInterfaceMobile(isAndroid: true, frontPort: front.port, backPort: back.port);
      Object? error;
      try {
        await core.setup(_dirs, false, 3);
      } catch (e) {
        error = e;
      }
      expect(error, isA<PlatformException>());
      expect(error.toString(), isNot(contains(_secret)));
    });
  });

  group('iOS и прочие: пароль не спрашивается и не шлётся, порядок тот же', () {
    test('isAndroid == false: get_grpc_secret не вызывается, заголовка нет, setup раньше hello', () async {
      final log = <String>[];
      final kotlin = _Kotlin(log: log)..install();
      final front = await _Port(log: log).start();
      final back = await _Port(log: log).start();
      addTearDown(() async {
        kotlin.uninstall();
        await front.stop();
        await back.stop();
      });
      final core = CoreInterfaceMobile(isAndroid: false, frontPort: front.port, backPort: back.port);

      await core.setup(_dirs, false, 3);

      expect(kotlin.asked, ['setup']);
      expect(front.headers, [null]);
      expect(log, ['setup', 'sayHello']);
    });
  });

  group('ворота по исходникам: порядок и закрытие переднего входа', () {
    String code(String path) => File(path)
        .readAsStringSync()
        .replaceAll('\r\n', '\n')
        .split('\n')
        .where((l) => !l.trimLeft().startsWith('//'))
        .join('\n');

    test('мобильный интерфейс: invokeMethod("setup") раньше единственного sayHello(, запасного «hello первым» нет', () {
      final mobile = code('lib/hiddifycore/core_interface/core_interface_mobile.dart');
      final body = mobile.substring(mobile.indexOf('Future<String> setup('), mobile.indexOf('Future<CoreStatus> setupBackground'));
      expect('sayHello('.allMatches(body).length, 1);
      expect('invokeMethod("setup"'.allMatches(body).length, 1);
      final setupAt = body.indexOf('invokeMethod("setup"');
      expect(setupAt, greaterThan(0));
      expect(setupAt, lessThan(body.indexOf('sayHello(')));
      expect(body.substring(0, setupAt).contains('sayHello('), isFalse, reason: 'до setup к порту никто не обращается');
      expect(body.contains('already started'), isFalse, reason: 'запасной путь «ядро уже поднято» (hello первым) не вернулся');
    });

    test('sayHello( зовут ровно два файла во всём lib/: настольный интерфейс (Windows не тронут) и мобильный (N из N)', () {
      final owners = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .map((f) => f.path.replaceAll('\\', '/'))
          .where((p) => !p.contains('/hiddifycore/generated/'))
          .where((p) => code(p).contains('.sayHello('))
          .toList()
        ..sort();
      expect(owners, [
        'lib/hiddifycore/core_interface/core_interface_desktop.dart',
        'lib/hiddifycore/core_interface/core_interface_mobile.dart',
      ]);
    });

    test('closeFront: признак «закрыт», режим GRPC_NORMAL (mTLS) только не на Android, признак сбрасывает setup()', () {
      final service = code('lib/hiddifycore/hiddify_core_service.dart');
      final close = service.substring(service.indexOf('Future<void> closeFront()'), service.indexOf('TaskEither<String, LANIPResponse> getLANIP()'));
      expect(close.contains('if (_frontClosed) return;'), isTrue);
      expect(close.indexOf('if (_frontClosed) return;'), lessThan(close.indexOf('core.fgClient.close(')));
      expect(close.indexOf('_frontClosed = true;'), lessThan(close.indexOf('core.fgClient.close(')));
      expect(RegExp(r'if \(!PlatformUtils\.isAndroid\) \{\s*try \{\s*await core\.fgClient\.close\(CloseRequest\(mode: SetupMode\.GRPC_NORMAL\)\)').hasMatch(close), isTrue);
      expect('GRPC_NORMAL_INSECURE'.allMatches(close).length, 1);
      // setup() сбрасывает признак только после успешного core.setup
      // Конец метода — его закрывающая скобка на отступе класса (в мосте и в новом приложении соседние методы разные).
      final setupStart = service.indexOf('TaskEither<String, Unit> setup()');
      expect(setupStart, greaterThanOrEqualTo(0));
      final setupEnd = service.indexOf(RegExp(r'\r?\n  \}\r?\n'), setupStart);
      expect(setupEnd, greaterThan(setupStart));
      final setup = service.substring(setupStart, setupEnd);
      expect(setup.indexOf('final setupResponse = await core.setup('), lessThan(setup.indexOf('_frontClosed = false;')));
      expect(setup.indexOf('return left(setupResponse);'), lessThan(setup.indexOf('_frontClosed = false;')));
    });
  });

  group('HiddifyCoreService.closeFront: порт, который сами закрыли, второй раз не трогаем', () {
    late _Port front;
    late _Port back;
    late HiddifyCoreService service;

    setUp(() async {
      front = await _Port(requiredSecret: _secret).start();
      back = await _Port(requiredSecret: _secret).start();
      final clients = CoreClients.create(
        secret: _secret,
        front: front.port,
        back: back.port,
        credentials: const ChannelCredentials.insecure(),
      );
      final container = ProviderContainer();
      service = container.read(Provider((ref) => HiddifyCoreService(ref, coreInterface: _TwoClientCore(clients))));
      addTearDown(() async {
        await clients.shutdown(); // клиентов закрываем первыми: сервер не должен рвать живое соединение
        container.dispose();
        await front.stop();
        await back.stop();
      });
    });

    test('closeFront дважды подряд (inactive, затем paused): Close уходит один раз за закрытие', () async {
      await service.closeFront();
      final first = front.closeModes.length;
      expect(first, greaterThan(0), reason: 'закрытие переднего входа отправлено');
      expect(front.closeModes.first, SetupMode.GRPC_NORMAL_INSECURE);
      expect(front.headers.every((h) => h == _secret), isTrue, reason: 'пока вход наш, закрываем его с паролем');

      await service.closeFront();
      await service.closeFront();

      expect(front.closeModes.length, first, reason: 'порт уже свободен: второй раз пароль туда не посылаем');
      expect(back.headers, isEmpty, reason: 'фоновый вход закрытие не трогает');
    });
  });
}
