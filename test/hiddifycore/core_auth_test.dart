import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/hiddifycore/core_interface/core_auth.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello_service.pbgrpc.dart';

/// T-027, Б-1, шаг 2: пароль внутреннего входа ядра на Android, сторона окна (lib/hiddifycore/core_interface/core_auth.dart).
///
/// Ядро (v2/grpcguard) отвечает на каждый вызов — обычный и потоковый, на обоих портах — только с заголовком `x-hiddify-secret`.
/// Здесь настоящий gRPC-сервер dart:io на порту 0 с проверкой заголовка, как у ядра, и фальшивые сервисы Hello и Core:
///  - клиенты из фабрики `CoreClients.create` проходят: обычный вызов, потоковый, вызов со своими `CallOptions(timeout: …)`;
///  - клиент без `options` и клиент с чужим паролем получают Unauthenticated;
///  - ворота по исходникам: каналы к ядру на мобильных системах создаёт только фабрика, а на Windows ничего не изменилось;
///  - заглушка канала методов: нет пароля / ошибка канала — исключение без пароля, неудача не запоминается, успех — один раз.
/// Настоящая проверка — на телефоне (шаг 4 брифа Б-1: вызов без пароля — отказ, с паролем всё работает).

const _secret = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

/// Фальшивое ядро: отвечает пустыми сообщениями. Проверку пароля делает первой строкой каждого обработчика (`port.enter`):
/// непрошедший вызов отвечает Unauthenticated и в `reached` не попадает. (У настоящего ядра проверка стоит перехватчиком до обработчика;
/// клиенту видно то же самое. Перехватчик grpc-dart здесь не годится: отвечая ошибкой до чтения запроса, он иногда роняет assert
/// пакета http2 при закрытии соединения — флаки на нагруженной машине.)
class _FakeHello extends HelloServiceBase {
  _FakeHello(this.port);
  final _CorePort port;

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

class _FakeCore extends CoreServiceBase {
  _FakeCore(this.port);
  final _CorePort port;

  @override
  Future<SystemInfo> getSystemInfo(ServiceCall call, Empty request) async {
    port.enter(call, 'getSystemInfo');
    return SystemInfo();
  }

  @override
  Stream<CoreInfoResponse> coreInfoListener(ServiceCall call, Empty request) async* {
    port.enter(call, 'coreInfoListener');
    yield CoreInfoResponse();
  }

  // остальные методы ядра этому тесту не нужны
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Один «порт ядра»: сервер с той же проверкой, что v2/grpcguard.Authenticate (ровно одно значение заголовка, точное совпадение).
class _CorePort {
  _CorePort({required this.requiredSecret});

  /// `null` — проверки нет (так стоит настольное ядро и iOS): видно, что клиент заголовок НЕ шлёт.
  final String? requiredSecret;
  final reached = <String>[];
  final headersSeen = <String?>[];
  late final Server _server;
  late final int port;

  /// Первая строка каждого обработчика: запоминает заголовок, чужого или пустого не пускает дальше.
  void enter(ServiceCall call, String method) {
    final header = call.clientMetadata?[coreSecretHeader];
    headersSeen.add(header);
    if (requiredSecret != null && header != requiredSecret) {
      throw GrpcError.unauthenticated('invalid core credentials');
    }
    reached.add(method);
  }

  Future<_CorePort> start() async {
    _server = Server.create(services: [_FakeHello(this), _FakeCore(this)]);
    await _server.serve(address: InternetAddress.loopbackIPv4, port: 0);
    port = _server.port!;
    return this;
  }

  Future<void> stop() => _server.shutdown().timeout(const Duration(seconds: 5), onTimeout: () {});
}

Matcher get _unauthenticated =>
    throwsA(isA<GrpcError>().having((e) => e.code, 'code', StatusCode.unauthenticated));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('клиенты ядра из фабрики несут пароль на каждом вызове', () {
    late _CorePort front;
    late _CorePort back;
    late CoreClients clients;

    setUp(() async {
      front = await _CorePort(requiredSecret: _secret).start();
      back = await _CorePort(requiredSecret: _secret).start();
      clients = CoreClients.create(
        secret: _secret,
        front: front.port,
        back: back.port,
        credentials: const ChannelCredentials.insecure(),
      );
    });

    tearDown(() async {
      await clients.shutdown(); // клиенты закрываем первыми: сервер не должен рвать живое соединение с недочитанным запросом
      await front.stop();
      await back.stop();
    });

    test('обычный вызов: hello и передний клиент', () async {
      final hello = await clients.hello.sayHello(HelloRequest(name: 'test'));
      expect(hello.message, 'hi test');
      await clients.fg.getSystemInfo(Empty());
      expect(front.reached, ['sayHello', 'getSystemInfo']);
    });

    test('потоковый вызов: фоновый клиент идёт на фоновый порт и тоже с паролем', () async {
      final first = await clients.bg.coreInfoListener(Empty()).first;
      expect(first, isA<CoreInfoResponse>());
      expect(back.reached, ['coreInfoListener']);
      expect(front.reached, isEmpty, reason: 'фон не должен попасть на порт переднего плана');
    });

    test('обычный вызов фонового клиента', () async {
      await clients.bg.getSystemInfo(Empty());
      expect(back.reached, ['getSystemInfo']);
    });

    test('вызов со своими CallOptions(timeout) заголовок сохраняет (обычный и потоковый)', () async {
      await clients.fg.getSystemInfo(Empty(), options: CallOptions(timeout: const Duration(seconds: 5)));
      final first = await clients.bg
          .coreInfoListener(Empty(), options: CallOptions(timeout: const Duration(seconds: 5)))
          .first;
      expect(first, isA<CoreInfoResponse>());
      expect(front.reached, ['getSystemInfo']);
      expect(back.reached, ['coreInfoListener']);
      expect(front.headersSeen.every((h) => h == _secret), isTrue);
      expect(back.headersSeen.every((h) => h == _secret), isTrue);
    });

    test('вызов со своим заголовком другого имени пароль не вытесняет', () async {
      await clients.fg.getSystemInfo(Empty(), options: CallOptions(metadata: {'x-other': '1'}));
      expect(front.headersSeen.single, _secret);
    });

    test('клиент без options — Unauthenticated, и до обработчика ничего не дошло (обычный и потоковый)', () async {
      final channel = ClientChannel(
        '127.0.0.1',
        port: back.port,
        options: const ChannelOptions(credentials: ChannelCredentials.insecure()),
      );
      final bare = CoreClient(channel);
      await expectLater(bare.getSystemInfo(Empty()), _unauthenticated);
      await expectLater(bare.coreInfoListener(Empty()).first, _unauthenticated);
      expect(back.reached, isEmpty);
      await channel.shutdown();
    });

    test('клиент с чужим паролем — Unauthenticated', () async {
      final other = CoreClients.create(
        secret: 'f' * coreSecretLength,
        front: front.port,
        back: back.port,
        credentials: const ChannelCredentials.insecure(),
      );
      await expectLater(other.fg.getSystemInfo(Empty()), _unauthenticated);
      await expectLater(other.hello.sayHello(HelloRequest(name: 'x')), _unauthenticated);
      await expectLater(other.bg.coreInfoListener(Empty()).first, _unauthenticated);
      expect(front.reached, isEmpty);
      expect(back.reached, isEmpty);
      await other.shutdown();
    });
  });

  group('без пароля (iOS): заголовок не шлётся', () {
    test('secret == null — ни одного заголовка пароля, вызовы проходят к ядру без проверки', () async {
      final port = await _CorePort(requiredSecret: null).start();
      try {
        final clients = CoreClients.create(
          secret: null,
          front: port.port,
          back: port.port,
          credentials: const ChannelCredentials.insecure(),
        );
        await clients.fg.getSystemInfo(Empty());
        await clients.bg.coreInfoListener(Empty()).first;
        expect(port.headersSeen, [null, null]);
        expect(coreAuthOptions(null), isNull);
        await clients.shutdown();
      } finally {
        await port.stop();
      }
    });

    test('coreAuthOptions(secret) кладёт ровно один заголовок', () {
      final o = coreAuthOptions(_secret)!;
      expect(o.metadata, {coreSecretHeader: _secret});
    });
  });

  group('канал методов: пароль из Kotlin', () {
    const channel = MethodChannel('com.hiddify.app/method');
    final binding = TestDefaultBinaryMessengerBinding.instance;
    var asked = 0;
    final seenMethods = <String>[];
    final seenArguments = <Object?>[];

    void answer(Future<Object?>? Function(MethodCall call) handler) {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) {
        asked++;
        seenMethods.add(call.method);
        seenArguments.add(call.arguments);
        return handler(call);
      });
    }

    setUp(() {
      asked = 0;
      seenMethods.clear();
      seenArguments.clear();
    });

    tearDown(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    test('имя метода и аргументов нет: get_grpc_secret', () async {
      answer((_) async => _secret);
      expect(await CoreSecretSource(channel).get(), _secret);
      expect(seenMethods, [coreSecretMethod]);
      expect(coreSecretMethod, 'get_grpc_secret');
      expect(seenArguments, [null]);
    });

    test('два запроса подряд — канал спрашивают один раз', () async {
      answer((_) async => _secret);
      final source = CoreSecretSource(channel);
      expect(await source.get(), _secret);
      expect(await source.get(), _secret);
      expect(asked, 1);
    });

    test('два запроса одновременно (setup дважды) — тоже один вопрос', () async {
      answer((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return _secret;
      });
      final source = CoreSecretSource(channel);
      final both = await Future.wait([source.get(), source.get()]);
      expect(both, [_secret, _secret]);
      expect(asked, 1);
    });

    test('null — StateError без пароля, неудача не запоминается', () async {
      var reply = true;
      answer((_) async => reply ? null : _secret);
      final source = CoreSecretSource(channel);
      await expectLater(source.get(), throwsA(isA<StateError>().having((e) => e.message, 'message', 'grpc secret unavailable')));
      reply = false;
      expect(await source.get(), _secret, reason: 'после неудачи следующий запрос спрашивает снова');
      expect(asked, 2);
    });

    test('слишком короткое значение — отказ, и в тексте ошибки значения нет', () async {
      const short = 'abc123secretvalue';
      answer((_) async => short);
      final source = CoreSecretSource(channel);
      Object? error;
      try {
        await source.get();
      } catch (e) {
        error = e;
      }
      expect(error, isA<StateError>());
      expect(error.toString(), isNot(contains(short)));
      expect(error.toString(), isNot(contains('abc123')));
    });

    test('ошибка канала (PlatformException) уходит наружу без пароля и не запоминается', () async {
      var fail = true;
      answer((_) async {
        if (fail) throw PlatformException(code: 'grpc_secret_unavailable');
        return _secret;
      });
      final source = CoreSecretSource(channel);
      await expectLater(source.get(), throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'grpc_secret_unavailable')));
      fail = false;
      expect(await source.get(), _secret);
      expect(asked, 2);
    });
  });

  group('ворота по исходникам: все каналы к ядру — только через фабрику', () {
    String read(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n');

    /// Исходник без строк-комментариев: ворота не должны срабатывать на пояснения.
    String code(String path) =>
        read(path).split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');

    final dartFiles = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .where((f) => !f.path.replaceAll('\\', '/').contains('/hiddifycore/generated/'))
        .map((f) => f.path.replaceAll('\\', '/'))
        .toList();

    test('ClientChannel( встречается только в фабрике и в настольном интерфейсе (N из N по всему lib/)', () {
      final owners = dartFiles.where((p) => code(p).contains('ClientChannel(')).toList()..sort();
      expect(owners, [
        'lib/hiddifycore/core_interface/core_auth.dart',
        'lib/hiddifycore/core_interface/core_interface_desktop.dart',
      ]);
      // клиенты ядра — тоже только там
      final clientOwners = dartFiles
          .where((p) => RegExp(r'\b(CoreClient|HelloClient)\(').hasMatch(code(p)))
          .toList()
        ..sort();
      expect(clientOwners, owners);
    });

    test('мобильный интерфейс: нет ClientChannel(, каналы создаёт CoreClients.create, пароль берётся до него и только на Android', () {
      final mobile = code('lib/hiddifycore/core_interface/core_interface_mobile.dart');
      expect(mobile.contains('ClientChannel('), isFalse);
      expect(RegExp(r'\bCoreClient\(|\bHelloClient\(').hasMatch(mobile), isFalse);
      expect('CoreClients.create('.allMatches(mobile).length, 1);
      expect(mobile.contains("import 'package:hiddify/hiddifycore/core_interface/core_auth.dart';"), isTrue);
      // платформа — параметр конструктора (для тестов), по умолчанию настоящая; на iOS пароль не запрашивается
      expect(mobile.contains('_isAndroid = isAndroid ?? Platform.isAndroid'), isTrue, reason: 'платформа по умолчанию — настоящая');
      expect(mobile.contains('_isAndroid ? await _secrets.get() : null'), isTrue, reason: 'на iOS пароль не запрашивается');
      expect(mobile.indexOf('_secrets.get()'), lessThan(mobile.indexOf('CoreClients.create(')));
      expect(mobile.contains('static final _secrets = CoreSecretSource(methodChannel);'), isTrue, reason: 'один источник на процесс');
      // все три клиента берутся из одного набора
      expect(mobile.contains('final helloClient = clients.hello;'), isTrue);
      expect(mobile.contains('fgClient = clients.fg;'), isTrue);
      expect(mobile.contains('bgClient = clients.bg;'), isTrue);
      // пароль не печатается и не кладётся в журнал
      expect(RegExp(r'(loggy|_logger|print)[^\n]*(secret|_secrets)', caseSensitive: false).hasMatch(mobile), isFalse);
    });

    test('в фабрике options получает каждый из трёх клиентов', () {
      final auth = code('lib/hiddifycore/core_interface/core_auth.dart');
      expect(auth.contains('hello: HelloClient(channel(front), options: options),'), isTrue);
      expect(auth.contains('fg: CoreClient(channel(front), options: options),'), isTrue);
      expect(auth.contains('bg: CoreClient(channel(back), options: options),'), isTrue);
      expect(RegExp(r'\bClientChannel\(').allMatches(auth).length, 1, reason: 'фабрика создаёт каналы в одном месте');
      // и значение пароля нигде не пишется в журнал
      expect(RegExp(r'(loggy|Loggy|print|debugPrint)\(').hasMatch(auth), isFalse);
    });

    test('Windows не тронут: в настольном интерфейсе нет ни заголовка, ни метода пароля, ни фабрики (решение владельца: 0.1.108)', () {
      final desktop = code('lib/hiddifycore/core_interface/core_interface_desktop.dart');
      expect(desktop.contains('x-hiddify-secret'), isFalse);
      expect(desktop.contains('coreSecretHeader'), isFalse);
      expect(desktop.contains('get_grpc_secret'), isFalse);
      expect(desktop.contains('core_auth'), isFalse);
      expect(desktop.contains('CoreClients'), isFalse);
      expect(desktop.contains('ClientChannel('), isTrue);
    });

    test('имя метода и заголовок — те же, что в Kotlin (GrpcSecretNames) и в ядре', () {
      expect(coreSecretHeader, 'x-hiddify-secret');
      expect(coreSecretMethod, 'get_grpc_secret');
      expect(coreSecretLength, 64);
      final kotlin = read('android/app/src/main/kotlin/com/hiddify/hiddify/bg/GrpcSecret.kt');
      expect(kotlin.contains('const val HEADER = "$coreSecretHeader"'), isTrue);
      expect(kotlin.contains('const val METHOD = "$coreSecretMethod"'), isTrue);
      expect(kotlin.contains('const val LENGTH = BYTES * 2'), isTrue);
      expect(kotlin.contains('const val BYTES = 32'), isTrue);
    });
  });
}
