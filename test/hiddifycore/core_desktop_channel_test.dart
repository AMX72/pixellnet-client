import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface_desktop.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart' hide LogLevel;
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:loggy/loggy.dart';

/// T-040: `setup()` зовётся на каждый возврат фокуса окна. Раньше каждый раз открывались новые соединения к ядру, а старые не
/// закрывались (29 за 10 ч на ПК владельца). Здесь настоящий `CoreInterfaceDesktop.setup` против настоящего gRPC-сервера; между ними —
/// посредник, считающий TCP-соединения. DLL ядра не грузится: вызов `_box.setup` подменён.

final Directories _dirs = (baseDir: Directory('base'), workingDir: Directory('work'), tempDir: Directory('temp'));

class _Hello extends HelloServiceBase {
  int calls = 0;

  @override
  Future<HelloResponse> sayHello(ServiceCall call, HelloRequest request) async {
    calls++;
    return HelloResponse(message: 'hi');
  }

  @override
  Stream<HelloResponse> sayHelloStream(ServiceCall call, Stream<HelloRequest> request) async* {}
}

class _Core extends CoreServiceBase {
  int statusListeners = 0;
  final _events = <StreamController<CoreInfoResponse>>[];

  @override
  Stream<CoreInfoResponse> coreInfoListener(ServiceCall call, Empty request) {
    statusListeners++;
    final events = StreamController<CoreInfoResponse>(onCancel: () => statusListeners--);
    _events.add(events);
    events.add(CoreInfoResponse(coreState: CoreStates.STARTED));
    return events.stream;
  }

  @override
  Future<SystemInfo> getSystemInfo(ServiceCall call, Empty request) async => SystemInfo();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Сервер «ядра» и посредник перед ним: сколько соединений принято и сколько живо.
class _Rig {
  final hello = _Hello();
  final core = _Core();
  Server? _server;
  ServerSocket? _proxy;
  final _sockets = <Socket>[];
  int accepted = 0;
  int open = 0;
  late final int port;

  /// Занять свободный порт, ничего на нём не оставляя (ядро «ещё не поднято»).
  Future<void> reservePort() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    port = s.port;
    await s.close();
  }

  Future<void> start() async {
    final server = Server.create(services: [hello, core]);
    await server.serve(address: InternetAddress.loopbackIPv4, port: 0);
    _server = server;
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    _proxy = proxy;
    proxy.listen((client) async {
      accepted++;
      open++;
      final upstream = await Socket.connect(InternetAddress.loopbackIPv4, server.port!);
      _sockets.addAll([client, upstream]);
      var closed = false;
      void close() {
        if (closed) return;
        closed = true;
        open--;
        client.destroy();
        upstream.destroy();
      }

      client.listen(upstream.add, onDone: close, onError: (_) => close());
      upstream.listen(client.add, onDone: close, onError: (_) => close());
      client.done.catchError((_) {});
      upstream.done.catchError((_) {});
    });
  }

  Future<void> stop() async {
    await _proxy?.close();
    _proxy = null;
    for (final s in _sockets) {
      s.destroy();
    }
    _sockets.clear();
    await _server?.shutdown().timeout(const Duration(seconds: 5), onTimeout: () {});
    _server = null;
  }
}

class _Records extends LoggyPrinter {
  final records = <LogRecord>[];

  @override
  void onLog(LogRecord record) => records.add(record);
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 200));

void main() {
  late _Rig rig;

  setUp(() async {
    rig = _Rig();
    await rig.reservePort();
  });
  tearDown(() => rig.stop());

  test('20 возвратов фокуса - одно соединение с ядром, ядро заново не поднимается', () async {
    await rig.start();
    var nativeCalls = 0;
    final desktop = CoreInterfaceDesktop(
      port: rig.port,
      nativeSetup: (_, _) {
        nativeCalls++;
        return '';
      },
    );

    for (var i = 0; i < 20; i++) {
      expect(await desktop.setup(_dirs, false, 3), '');
      await desktop.fgClient.getSystemInfo(Empty());
    }
    await _settle();

    expect(nativeCalls, 0, reason: 'ветка «core is already started»');
    expect(rig.accepted, 1);
    expect(rig.open, 1);
    expect(identical(desktop.fgClient, desktop.bgClient), isTrue);
  });

  test('ядро ещё не поднято: вызывается DLL, затем тот же канал работает', () async {
    var nativeCalls = 0;
    final desktop = CoreInterfaceDesktop(
      port: rig.port,
      nativeSetup: (_, _) {
        nativeCalls++;
        return '';
      },
    );
    // первый заход: порт молчит, «DLL» ничего не поднимает - ошибка вызова наружу, как раньше
    await expectLater(desktop.setup(_dirs, false, 3), throwsA(isA<GrpcError>()));
    expect(nativeCalls, 1);

    await rig.start();
    expect(await desktop.setup(_dirs, false, 3), '');
    await desktop.bgClient.getSystemInfo(Empty());
    expect(nativeCalls, 1);
  });

  test('ошибка DLL возвращается текстом', () async {
    final desktop = CoreInterfaceDesktop(port: rig.port, nativeSetup: (_, _) => 'port is busy');
    expect(await desktop.setup(_dirs, false, 3), 'port is busy');
  });

  test('сервер ядра перезапустился (или связь оборвалась): тот же клиент соединяется снова', () async {
    await rig.start();
    final desktop = CoreInterfaceDesktop(port: rig.port, nativeSetup: (_, _) => '');
    await desktop.setup(_dirs, false, 3);
    final client = desktop.fgClient;

    await rig.stop();
    await _settle();
    await rig.start();

    expect(await desktop.setup(_dirs, false, 3), '');
    expect(identical(desktop.fgClient, client), isTrue);
    await client.getSystemInfo(Empty());
  });

  /// Как в приложении: на соединении всё время висит поток, его переподписывают, между делом идут вызовы — дольше, чем живёт соединение.
  Future<void> cycles(CoreInterfaceDesktop desktop) async {
    await desktop.setup(_dirs, false, 3);
    StreamSubscription<CoreInfoResponse>? status;
    for (var i = 0; i < 6; i++) {
      final next = desktop.bgClient.coreInfoListener(Empty()).listen((_) {}, onError: (_) {});
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await desktop.setup(_dirs, false, 3);
      await status?.cancel();
      status = next;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await desktop.setup(_dirs, false, 3);
    }
    await status?.cancel();
    await _settle();
  }

  test('долгая работа: соединения не копятся (обновление соединения по времени отодвинуто)', () async {
    expect(CoreInterfaceDesktop.channelOptions.connectionTimeout, greaterThan(const Duration(days: 30)));
    await rig.start();
    await cycles(CoreInterfaceDesktop(port: rig.port, nativeSetup: (_, _) => ''));
    expect(rig.accepted, 1);
    expect(rig.open, 1);
  });

  test('зачем это: с коротким connectionTimeout grpc 4.3.1 копит соединения (перестало - обход можно убрать)', () async {
    await rig.start();
    await cycles(
      CoreInterfaceDesktop(
        port: rig.port,
        nativeSetup: (_, _) => '',
        options: const ChannelOptions(credentials: ChannelCredentials.insecure(), connectionTimeout: Duration(seconds: 1)),
      ),
    );
    expect(rig.open, greaterThan(2));
  });

  test('переподписка на состояние не рвёт соединение и не пишет ошибку «status Canceld»', () async {
    final records = _Records();
    Loggy.initLoggy(logPrinter: records);
    await rig.start();
    final desktop = CoreInterfaceDesktop(port: rig.port, nativeSetup: (_, _) => '');
    await desktop.setup(_dirs, false, 3);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final service = container.read(Provider((ref) => HiddifyCoreService(ref, coreInterface: desktop)));
    addTearDown(() => service.stopListenSingle('bg'));

    for (var i = 0; i < 5; i++) {
      await service.startListeningStatus('bg', desktop.bgClient);
      await _settle();
    }

    expect(rig.core.statusListeners, 1, reason: 'прежние подписки отменены, сервер это увидел');
    expect(rig.accepted, 1);
    expect(records.records.where((r) => r.level == LogLevel.error), isEmpty);
  });
}
