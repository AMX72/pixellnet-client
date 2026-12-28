import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/core/model/environment.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/connection/windows_dns_guard.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface_desktop.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hiddify/singbox/model/singbox_config_enum.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-040, прогон 17 на ПК (β 266): возврат фокуса окна убивал соединение с ядром вместе с потоком состояния
/// («HTTP/2 error: Connection is being forcefully terminated. (errorCode: 1)»), окно показывало «Подключение…»/«Не подключено»
/// при живом туннеле и снимало правило DNS. Причина — package:http2: заголовки, пришедшие на уже отменённый клиентом поток,
/// считались ошибкой всего соединения (third_party/http2). Здесь настоящие `CoreInterfaceDesktop`, `HiddifyCoreService` и
/// `WindowsDnsGuard`; ответы «ядра» задерживает посредник, чтобы гонка случалась каждый раз.
final Directories _dirs = (baseDir: Directory('base'), workingDir: Directory('work'), tempDir: Directory('temp'));

class _Dirs extends AppDirectories {
  @override
  Future<Directories> build() async => _dirs;
}

class _Hello extends HelloServiceBase {
  @override
  Future<HelloResponse> sayHello(ServiceCall call, HelloRequest request) async => HelloResponse(message: 'hi');

  @override
  Stream<HelloResponse> sayHelloStream(ServiceCall call, Stream<HelloRequest> request) async* {}
}

/// Как настоящее ядро (hcore/coreinfo.go): подписчику первым делом текущее состояние, затем изменения.
class _Core extends CoreServiceBase {
  CoreStates state = CoreStates.STARTED;
  final listeners = <StreamController<CoreInfoResponse>>{};

  /// Сколько раз на состояние подписывались. Число живых подписок на сервере не проверяем: сервер gRPC на Dart иногда не замечает
  /// отмену, пришедшую вместе с запросом (настоящее ядро на Go это видит по контексту вызова).
  int opened = 0;

  void emit(CoreStates next) {
    state = next;
    for (final l in listeners) {
      l.add(CoreInfoResponse(coreState: next));
    }
  }

  /// Оборвать ошибкой только потоки состояния; соединение и остальные вызовы живы.
  void failListeners() {
    for (final l in listeners.toList()) {
      l.addError(const GrpcError.unknown('status stream failed'));
      unawaited(l.close());
    }
    listeners.clear();
  }

  /// Пока не завершён, `Start` не отвечает.
  Completer<void>? startGate;

  @override
  Future<CoreInfoResponse> start(ServiceCall call, StartRequest request) async {
    await startGate?.future;
    emit(CoreStates.STARTED);
    return CoreInfoResponse();
  }

  @override
  Stream<CoreInfoResponse> coreInfoListener(ServiceCall call, Empty request) {
    late final StreamController<CoreInfoResponse> events;
    events = StreamController<CoreInfoResponse>(onCancel: () => listeners.remove(events));
    listeners.add(events);
    opened++;
    events.add(CoreInfoResponse(coreState: state));
    return events.stream;
  }

  @override
  Stream<LogMessage> logListener(ServiceCall call, LogRequest request) {
    final events = StreamController<LogMessage>();
    events.add(LogMessage(message: 'log'));
    return events.stream;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Окно читает статус из службы так же, как `ConnectionRepository.watchConnectionStatus`.
class _Connection extends ConnectionNotifier {
  _Connection(this.service);
  final HiddifyCoreService Function() service;

  @override
  Stream<ConnectionStatus> build() => service().statusController.map(
    (s) => switch (s) {
      CoreStopped() => const Disconnected(),
      CoreStarting() => const Connecting(),
      CoreStarted() => const Connected(),
      CoreStopping() => const Disconnecting(),
    },
  );
}

class _Rig {
  final core = _Core();
  late final Server _server;
  late final ServerSocket _proxy;
  final _sockets = <Socket>[];
  int accepted = 0;
  late final CoreInterfaceDesktop desktop;
  late final HiddifyCoreService service;
  late final ProviderContainer container;
  final shown = <CoreStatus>[];
  final dns = <String>[];

  static Future<_Rig> create() async {
    SharedPreferences.setMockInitialValues({'service-mode': ServiceMode.tun.key});
    final rig = _Rig();
    rig._server = Server.create(services: [_Hello(), rig.core]);
    await rig._server.serve(address: InternetAddress.loopbackIPv4, port: 0);
    rig._proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    rig._proxy.listen((client) async {
      rig.accepted++;
      final upstream = await Socket.connect(InternetAddress.loopbackIPv4, rig._server.port!);
      rig._sockets.addAll([client, upstream]);
      client.done.catchError((_) {});
      upstream.done.catchError((_) {});
      client.listen(upstream.add, onDone: upstream.destroy, onError: (_) => upstream.destroy());
      upstream.listen(
        (data) => Timer(const Duration(milliseconds: 80), () {
          try {
            client.add(data);
          } catch (_) {}
        }),
        onDone: client.destroy,
        onError: (_) => client.destroy(),
      );
    });
    rig.desktop = CoreInterfaceDesktop(port: rig._proxy.port, nativeSetup: (_, _) => '');
    rig.container = ProviderContainer(
      overrides: [
        environmentProvider.overrideWithValue(Environment.prod),
        appDirectoriesProvider.overrideWith(_Dirs.new),
        connectionNotifierProvider.overrideWith(() => _Connection(() => rig.service)),
      ],
    );
    await rig.container.read(sharedPreferencesProvider.future);
    await rig.container.read(appDirectoriesProvider.future);
    rig.service = rig.container.read(
      Provider(
        (ref) => HiddifyCoreService(
          ref,
          coreInterface: rig.desktop,
          stoppedDelay: const Duration(milliseconds: 100),
          retryStaleTun: false,
        ),
      ),
    );
    rig.service.statusController.listen(rig.shown.add);
    rig.container.read(
      Provider(
        (ref) => WindowsDnsGuard.forTest(ref, (script) async {
          rig.dns.add(script.contains('Add-DnsClientNrptRule') ? 'on' : 'off');
          return 10;
        }),
      ),
    );
    addTearDown(() async {
      await rig.service.stopListenSingle('');
      rig.container.dispose();
      await rig._proxy.close();
      await rig._server.shutdown().timeout(const Duration(seconds: 5), onTimeout: () {});
    });
    await rig.focus();
    await _wait(600);
    expect(rig.shown.last, const CoreStarted());
    expect(rig.dns, ['on']);
    return rig;
  }

  /// Что происходит на возврат фокуса: `init()` (setup — журналы и состояние), затем перестроение `connectionNotifierProvider`,
  /// а с ним `watchStatus()` — ещё одна подписка на состояние сразу следом.
  Future<void> focus() async {
    await service.init();
    await _wait(20);
    await service.startListeningStatus('bg', desktop.bgClient);
  }

  /// Обрыв самого соединения (не по вине туннеля).
  void cut() {
    for (final s in _sockets) {
      s.destroy();
    }
    _sockets.clear();
  }
}

Future<void> _wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  test('20 возвратов фокуса: соединений не больше трёх, статус не меняется, правило DNS не трогается', () async {
    final rig = await _Rig.create();
    final before = rig.shown.length;

    for (var i = 0; i < 20; i++) {
      await rig.focus();
      await _wait(150);
    }
    await _wait(3500); // таймер снятия правила — 3 с

    expect(rig.shown.skip(before).where((s) => s is! CoreStarted), isEmpty);
    expect(rig.dns, ['on']);
    expect(rig.accepted, lessThanOrEqualTo(3));
  });

  test('обрыв потока при живом ядре: статус и правило DNS на месте, подписка восстановлена', () async {
    final rig = await _Rig.create();
    final before = rig.shown.length;
    final opened = rig.core.opened;

    rig.cut();
    await _wait(50); // ошибка уже пришла, новой подписки ещё нет
    await rig.service.setup().run(); // возврат фокуса показывает `currentState` - он должен остаться «работает»
    await _wait(1500);
    expect(rig.core.opened, greaterThan(opened));
    expect(rig.service.currentState, const CoreStarted());
    await rig.focus(); // раньше именно он показывал «не подключено»
    await _wait(3500);

    expect(rig.shown.skip(before).where((s) => s is! CoreStarted), isEmpty);
    expect(rig.dns, ['on']);
  });

  test('после обрыва настоящая остановка ядра всё равно доходит до окна, правило DNS снимается', () async {
    final rig = await _Rig.create();

    rig.cut();
    rig.core.state = CoreStates.STOPPED; // остановилось, пока окно не слышало
    await _wait(1500);
    expect(rig.shown.last, isA<CoreStopped>(), reason: 'состояние взято у ядра новой подпиской, без возврата фокуса');
    await _wait(3500);

    expect(rig.dns, ['on', 'off']);
  });

  test('обрывы один за другим: после удачной переподписки отступ снова короткий', () async {
    final rig = await _Rig.create();

    for (var i = 1; i <= 4; i++) {
      final opened = rig.core.opened;
      rig.core.failListeners();
      await _wait(700); // первый отступ 200 мс, второй уже 1 с
      expect(rig.core.opened, greaterThan(opened), reason: 'обрыв $i');
    }
  });

  test('обрыв потока посреди запуска: «Подключение…» не сменяется на «Не подключено»', () async {
    final rig = await _Rig.create();
    rig.core.emit(CoreStates.STOPPED);
    await _wait(600);
    final before = rig.shown.length;
    rig.core.startGate = Completer<void>();

    final started = rig.service.start('config.json', 'name', false).run();
    await _wait(400);
    final opened = rig.core.opened;
    rig.core.failListeners();
    await _wait(800);
    expect(rig.core.opened, greaterThan(opened), reason: 'переподписались, пока `Start` ещё не ответил');
    expect(rig.shown.skip(before), everyElement(const CoreStarting()));

    rig.core.startGate!.complete();
    expect((await started).isRight(), isTrue);
    await _wait(600);
    expect(rig.shown.last, const CoreStarted());
  });

  test('остановка потоков отменяет отложенную переподписку', () async {
    final rig = await _Rig.create();

    rig.cut();
    await _wait(100); // ошибка пришла, таймер переподписки (200 мс) ещё идёт
    await rig.service.stopListenSingle('bg');
    final opened = rig.core.opened;
    await _wait(1500);

    expect(rig.service.subscriptions.containsKey('bgStatusListener'), isFalse);
    expect(rig.core.opened, opened);
  });
}
