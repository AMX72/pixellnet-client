import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart' hide Response;
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/core/model/environment.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/hiddifycore/core_interface/core_auth.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hiddify/hiddifycore/tun_cleanup_service.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// W-1 (15.12.2026): остаток TUN-адаптера убитого сеанса, сторона службы ядра в окне (Windows).
///
/// Что было (прогон 2 тестировщика, 0.1.108 поверх 0.1.105): первый запуск ядра после установки ждал 15 с внутри Wintun и кончался
/// `start inbound/tun[tun-in]: configure tun interface: (create adapter: Cannot create a file when that file already exists. | open
/// existing adapter: Element not found.)`; вторая попытка (повтор автоподключения) проходила за доли секунды. Человеку, нажавшему
/// «Подключить», эта ошибка показывалась, и нужно было нажать ещё раз.
///
/// Теперь: перед первым запуском ядра снимаются скрытые устройства sing-tun (`TunCleanupService`); если ядро всё же ответило такой
/// ошибкой, посреди нашего «Подключение…» запуск повторяется один раз сразу (после очистки), ошибка не показывается; вторая такая же
/// ошибка, чужие ошибки TUN, «Отключить» посреди повтора — как обычно / без повтора.
///
/// Здесь настоящие `HiddifyCoreService` и клиенты gRPC; ядро — gRPC-сервер dart:io со сценарием ответов на `Start`; `pnputil` —
/// заглушка, которая записывает вызовы. Платформа ядра в тесте задаётся параметром (`retryStaleTun`), поэтому тесты идут и на Linux в CI.

const _staleMessage =
    'start inbound/tun[tun-in]: configure tun interface: (create adapter: Cannot create a file when that file already exists. '
    '| open existing adapter: Element not found.)';
const _otherMessage = 'start inbound/tun[tun-in]: configure tun interface: Access is denied.';
const _stale = r'SWD\Wintun\{0DCCC63E-5622-3880-1E09-7CC9C46AD7B4}';

final Directories _dirs = (baseDir: Directory('base'), workingDir: Directory('work'), tempDir: Directory('temp'));

class _Dirs extends AppDirectories {
  @override
  Future<Directories> build() async => _dirs;
}

/// Ядро со сценарием: на каждый `Start` — следующий шаг. `ok` — запуск принят и пришло «запущено», `stale` / `other` — запуск принят и
/// через 30 мс пришла ошибка запуска ядра (как в журнале: сначала `STARTING`, потом `STOPPED` с текстом), `notstopped` — ядро ещё
/// останавливает прежний запуск (`INSTANCE_NOT_STOPPED`). Шагов больше нет — `ok`.
class _ScriptedCore extends CoreServiceBase {
  _ScriptedCore(this.script);
  final List<String> script;
  final starts = <StartRequest>[];
  final _listeners = <StreamController<CoreInfoResponse>>[];

  void _push(CoreInfoResponse r) {
    for (final c in List.of(_listeners)) {
      if (!c.isClosed) c.add(r);
    }
  }

  CoreInfoResponse _failed(String message) =>
      CoreInfoResponse(coreState: CoreStates.STOPPED, messageType: MessageType.START_SERVICE, message: message);

  /// Ядро само (не в ответ на наш `Start`) сообщает ту же ошибку, например после своего перезапуска.
  void pushStaleFailure() {
    _push(CoreInfoResponse(coreState: CoreStates.STARTING));
    _push(_failed(_staleMessage));
  }

  @override
  Future<CoreInfoResponse> start(ServiceCall call, StartRequest request) async {
    starts.add(request);
    final step = script.isEmpty ? 'ok' : script.removeAt(0);
    if (step == 'notstopped') {
      return CoreInfoResponse(
        coreState: CoreStates.STOPPED,
        messageType: MessageType.INSTANCE_NOT_STOPPED,
        message: 'the core can be started only once it is stopped',
      );
    }
    Timer(const Duration(milliseconds: 30), () {
      _push(CoreInfoResponse(coreState: CoreStates.STARTING));
      _push(switch (step) {
        'stale' => _failed(_staleMessage),
        'other' => _failed(_otherMessage),
        _ => CoreInfoResponse(coreState: CoreStates.STARTED),
      });
    });
    return CoreInfoResponse(coreState: CoreStates.STARTING, messageType: MessageType.EMPTY);
  }

  @override
  Stream<CoreInfoResponse> coreInfoListener(ServiceCall call, Empty request) {
    late StreamController<CoreInfoResponse> controller;
    controller = StreamController<CoreInfoResponse>(onCancel: () => _listeners.remove(controller));
    _listeners.add(controller);
    controller.add(CoreInfoResponse(coreState: CoreStates.STOPPED)); // как ядро: текущее состояние при подключении слушателя
    return controller.stream;
  }

  @override
  Stream<LogMessage> logListener(ServiceCall call, LogRequest request) => StreamController<LogMessage>().stream;

  @override
  Future<CoreInfoResponse> stop(ServiceCall call, Empty request) async => CoreInfoResponse(messageType: MessageType.EMPTY);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Windows-подобное ядро: пароля нет, фон всегда доступен.
class _PlainCore extends CoreInterface {
  _PlainCore(int port) {
    final clients = CoreClients.create(secret: null, front: port, back: port, credentials: const ChannelCredentials.insecure());
    fgClient = clients.fg;
    bgClient = clients.bg;
  }
}

/// Заглушка `pnputil`: записывает вызовы; список скрытых устройств, который она «видит», задаётся по номеру прохода (проход = два
/// списка, `/disconnected` и `/problem`). [block] — задержать проходы, начиная с этого номера, пока не будет выполнен [gate].
class _FakePnp {
  _FakePnp({this.staleAtPass, this.block, this.gate});
  final int? staleAtPass;
  final int? block;
  final Completer<void>? gate;
  final calls = <List<String>>[];
  var _enumerations = 0;

  int get passes => (_enumerations / 2).ceil();

  Future<({int exitCode, String output})> run(List<String> args) async {
    calls.add(args);
    if (args.first == '/enum-devices') {
      _enumerations++;
      final pass = passes;
      if (block != null && pass >= block!) await gate!.future;
      final output = pass == staleAtPass && args[1] == '/disconnected'
          ? 'ИД экземпляра:  $_stale\r\nОписание устройства:  sing-tun Tunnel\r\nСостояние:  Отключено\r\n'
          : '';
      return (exitCode: 0, output: output);
    }
    return (exitCode: 0, output: '');
  }

  List<String> get removed => [for (final c in calls) if (c.first == '/remove-device') c[1]];
}

Future<void> _until(bool Function() condition, String what, {int seconds = 6}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('не дождались: $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

class _Rig {
  _Rig._();
  late final _ScriptedCore core;
  late final Server server;
  late final HiddifyCoreService service;
  final shown = <CoreStatus>[];

  /// [script] — ответы ядра на `Start`; [retry] — включён ли повтор (на Windows — да; в тесте задаётся явно).
  static Future<_Rig> create({required List<String> script, required _FakePnp pnp, bool retry = true}) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final rig = _Rig._();
    rig.core = _ScriptedCore(List.of(script));
    rig.server = Server.create(services: [rig.core]);
    await rig.server.serve(address: InternetAddress.loopbackIPv4, port: 0);
    final container = ProviderContainer(
      overrides: [environmentProvider.overrideWithValue(Environment.prod), appDirectoriesProvider.overrideWith(_Dirs.new)],
    );
    await container.read(sharedPreferencesProvider.future);
    await container.read(appDirectoriesProvider.future);
    rig.service = container.read(
      Provider(
        (ref) => HiddifyCoreService(
          ref,
          coreInterface: _PlainCore(rig.server.port!),
          tunCleanup: TunCleanupService(runner: pnp.run, isWindows: true),
          retryStaleTun: retry,
        ),
      ),
    );
    final sub = rig.service.statusController.stream.listen(rig.shown.add);
    addTearDown(() async {
      await sub.cancel();
      await rig.service.stopListenSingle('');
      container.dispose();
      await rig.server.shutdown().timeout(const Duration(seconds: 5), onTimeout: () {});
    });
    return rig;
  }

  Future<void> start() async {
    final result = await service.start('config.json', 'test', false).run();
    expect(result.isRight(), isTrue, reason: 'start() принимает запуск: $result');
  }

  Iterable<CoreStopped> get errors => shown.whereType<CoreStopped>().where((s) => s.alert != null);
}

void main() {
  group('остаток адаптера: один повтор сразу, ошибка не показывается', () {
    test('первый запуск «already exists» → очистка → второй запуск проходит; на экране «Подключение…» → «Подключено», ошибки нет', () async {
      // проход 1 — перед первым запуском (пусто), проход 2 — перед повтором: остаток виден и снимается
      final pnp = _FakePnp(staleAtPass: 2);
      final rig = await _Rig.create(script: ['stale', 'ok'], pnp: pnp);

      await rig.start();
      await _until(() => rig.shown.isNotEmpty && rig.shown.last is CoreStarted, 'подключено после повтора');

      expect(rig.core.starts.length, 2, reason: 'ядро запущено дважды: первый запуск и один повтор');
      expect(rig.core.starts.map((s) => s.configPath).toSet(), {'config.json'}, reason: 'тот же запрос');
      expect(rig.core.starts.map((s) => s.configName).toSet(), {'test'});
      expect(rig.errors, isEmpty, reason: 'ошибка «already exists» человеку не показывается');
      expect(rig.shown.any((s) => s is CoreStopped), isFalse, reason: 'на экране не было «Не подключено» между попытками');
      expect(pnp.passes, 2, reason: 'очистка: перед первым запуском и перед повтором');
      expect(pnp.removed, [_stale], reason: 'скрытое устройство снято через /remove-device');
    });

    test('вторая такая же ошибка показывается как обычно, третьего запуска нет', () async {
      final pnp = _FakePnp();
      final rig = await _Rig.create(script: ['stale', 'stale', 'ok'], pnp: pnp);

      await rig.start();
      await _until(() => rig.errors.isNotEmpty, 'показана ошибка после повтора');

      expect(rig.core.starts.length, 2);
      expect(rig.errors.single.alert, CoreAlert.startService);
      expect(rig.errors.single.message, contains('configure tun interface'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(rig.core.starts.length, 2, reason: 'повтор один: третий запуск никто не просил');
    });

    test('ядро ещё останавливает прежний запуск (INSTANCE_NOT_STOPPED) — повтор ждёт и запускает снова', () async {
      final rig = await _Rig.create(script: ['stale', 'notstopped', 'ok'], pnp: _FakePnp());

      await rig.start();
      await _until(() => rig.shown.isNotEmpty && rig.shown.last is CoreStarted, 'подключено после ожидания остановки');

      expect(rig.core.starts.length, 3);
      expect(rig.errors, isEmpty);
    });

    test('повтор — один на запуск: новое «Подключить» снова получает свой повтор', () async {
      final rig = await _Rig.create(script: ['stale', 'ok', 'stale', 'ok'], pnp: _FakePnp());

      await rig.start();
      await _until(() => rig.shown.isNotEmpty && rig.shown.last is CoreStarted, 'первое подключение');
      expect((await rig.service.stop().run()).isRight(), isTrue);
      await rig.start();
      await _until(() => rig.core.starts.length == 4 && rig.shown.last is CoreStarted, 'второе подключение с повтором');

      expect(rig.errors, isEmpty);
    });
  });

  group('когда повтор не нужен', () {
    test('другая ошибка TUN (нет доступа) — как раньше: показана, без повтора', () async {
      final rig = await _Rig.create(script: ['other'], pnp: _FakePnp());

      await rig.start();
      await _until(() => rig.errors.isNotEmpty, 'показана ошибка');

      expect(rig.errors.single.message, contains('Access is denied'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(rig.core.starts.length, 1);
    });

    test('та же ошибка уже ПОСЛЕ подключения (ядро перезапустилось само) — показана, запуск со старым запросом не повторяется', () async {
      final rig = await _Rig.create(script: ['ok'], pnp: _FakePnp());

      await rig.start();
      await _until(() => rig.shown.isNotEmpty && rig.shown.last is CoreStarted, 'подключено');
      rig.core.pushStaleFailure();
      await _until(() => rig.errors.isNotEmpty, 'показана ошибка');

      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(rig.core.starts.length, 1, reason: 'повтор — только на исход первого запуска');
    });

    test('повтор выключен (не Windows): «already exists» показывается, ядро не запускается заново, pnputil не зовётся', () async {
      final pnp = _FakePnp();
      final rig = await _Rig.create(script: ['stale', 'ok'], pnp: pnp, retry: false);

      await rig.start();
      await _until(() => rig.errors.isNotEmpty, 'показана ошибка');

      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(rig.core.starts.length, 1);
      expect(pnp.calls, isEmpty, reason: 'очистка перед запуском — только там, где повтор включён (Windows)');
    });

    test('чистая система: очистка перед запуском ничего не находит, запуск один', () async {
      final pnp = _FakePnp();
      final rig = await _Rig.create(script: ['ok'], pnp: pnp);

      await rig.start();
      await _until(() => rig.shown.isNotEmpty && rig.shown.last is CoreStarted, 'подключено');

      expect(rig.core.starts.length, 1);
      expect(pnp.removed, isEmpty);
      expect(pnp.passes, 1);
      expect(rig.errors, isEmpty);
    });

    test('очистка перед запуском — один раз за запуск приложения, не при каждом «Подключить»', () async {
      final pnp = _FakePnp();
      final rig = await _Rig.create(script: ['ok', 'ok'], pnp: pnp);

      await rig.start();
      await _until(() => rig.shown.isNotEmpty && rig.shown.last is CoreStarted, 'первое подключение');
      await rig.service.stop().run();
      await rig.start();
      await _until(() => rig.core.starts.length == 2, 'второй запуск');

      expect(pnp.passes, 1);
    });
  });

  group('«Отключить» посреди повтора', () {
    test('остановка, пока идёт очистка перед повтором, отменяет повтор: ядро второй раз не запускается', () async {
      final gate = Completer<void>();
      // проход 1 (перед первым запуском) идёт сразу; проход 2 (перед повтором) ждёт, пока тест не отпустит
      final pnp = _FakePnp(block: 2, gate: gate);
      final rig = await _Rig.create(script: ['stale', 'ok'], pnp: pnp);

      await rig.start();
      await _until(() => pnp.passes >= 2, 'повтор дошёл до очистки');
      expect((await rig.service.stop().run()).isRight(), isTrue);
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(rig.core.starts.length, 1, reason: 'повтор отменён «Отключить»');
      expect(rig.errors, isEmpty);
      expect(rig.shown.last, isA<CoreStopped>());
    });
  });
}
