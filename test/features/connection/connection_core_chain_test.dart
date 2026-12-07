import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/connection/data/connection_repository.dart';
import 'package:hiddify/features/connection/model/connection_presentation.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/profile/data/profile_path_resolver.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-027, сверка каталога состояний с ядром (docs/app2/dizajn/sostoyaniya-svyerka-yadra.md, п. 1–3):
/// ядро моста 5.9.1 уже честное — WAITING до живого пинга, STARTED только по ответу, но
///  * STARTED считается по любому участнику «⚡ Автовыбора», а не по выбранному каналу;
///  * AWG/WireGuard из Автовыбора выведены (`pixellnetAutoTags`), поэтому при ручном выборе AWG и мёртвых остальных ядро шлёт
///    NO_AVAILABLE_PROXIES, хотя трафик идёт — вечное «Подключение…» было бы ложью в другую сторону;
///  * перезапуск публикует STOPPING → STOPPED → STARTING → WAITING → STARTED.
/// Здесь цепочка целиком: настоящие `CoreStatus.fromCoreInfo` и `ConnectionRepositoryImpl.watchConnectionStatus`
/// (подменено только ядро) → то, что показывают окно, значок у часов и уведомление.

class _FakeCore extends Fake implements HiddifyCoreService {
  final events = StreamController<CoreStatus>();

  @override
  Stream<CoreStatus> watchStatus() => events.stream;
}

class _FakeConfigOptions extends Fake implements ConfigOptionRepository {}

class _FakeResolver extends Fake implements ProfilePathResolver {}

CoreStatus _core(CoreStates state, [MessageType type = MessageType.EMPTY]) =>
    CoreStatus.fromCoreInfo(CoreInfoResponse(coreState: state, messageType: type));

class _Chain {
  final core = _FakeCore();
  late final ConnectionRepositoryImpl repo;
  final raw = <ConnectionStatus>[];

  _Chain() {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    addTearDown(() => unawaited(core.events.close()));
    repo = container.read(
      Provider(
        (ref) => ConnectionRepositoryImpl(
          ref: ref,
          directories: (baseDir: Directory('.'), workingDir: Directory('.'), tempDir: Directory('.')),
          singbox: core,
          configOptionRepository: _FakeConfigOptions(),
          profilePathResolver: _FakeResolver(),
        ),
      ),
    );
    repo.watchConnectionStatus().listen(raw.add);
  }

  Future<void> emit(CoreStates state, [MessageType type = MessageType.EMPTY]) async {
    core.events.add(_core(state, type));
    await pumpEventQueue();
  }
}

void main() {
  group('быстрое «Отключить → Подключить»: INSTANCE_NOT_STOPPED — не сбой запуска (ворота: исходник читаем как текст)', () {
    // у HiddifyCoreService нет шва для подмены ядра (core = getCoreInterface() в поле), поэтому проверяем исходник
    final service = File('lib/hiddifycore/hiddify_core_service.dart').readAsStringSync().replaceAll('\r\n', '\n');
    final start = service.substring(service.indexOf('TaskEither<ConnectionFailure, Unit> start('));
    final retry = start.substring(start.indexOf('MessageType.INSTANCE_NOT_STOPPED') - 200, start.indexOf('if (lastError != null) {'));

    test('перед разбором ответа старт ждёт остановку и просит снова: до 10 раз по 500 мс', () {
      expect(retry.contains('wait < 10'), isTrue);
      expect(retry.contains('res?.messageType == MessageType.INSTANCE_NOT_STOPPED'), isTrue);
      expect(retry.contains('Duration(milliseconds: 500)'), isTrue);
      expect(retry.contains('core.bgClient.start('), isTrue);
    });

    test('повтор стоит раньше, чем ответ превращается в отказ (ALREADY_STARTED / EMPTY иначе — «не получилось запустить»)', () {
      expect(start.indexOf('MessageType.INSTANCE_NOT_STOPPED') < start.indexOf('res!.messageType != MessageType.ALREADY_STARTED'), isTrue);
    });
  });

  group('сигнал ядра остаётся «ядро работает» — на него опирается перепроверка каналов, статистика, список каналов', () {
    test('WAITING, NO_AVAILABLE_PROXIES, HOT_RELOADING по-прежнему CoreStarted (а не «Подключение…» на уровне статуса)', () {
      for (final s in [CoreStates.STARTED, CoreStates.WAITING, CoreStates.NO_AVAILABLE_PROXIES, CoreStates.HOT_RELOADING]) {
        expect(_core(s), const CoreStatus.started(), reason: '$s');
      }
      expect(_core(CoreStates.STARTING), const CoreStatus.starting());
      expect(_core(CoreStates.STOPPING), const CoreStatus.stopping());
    });
  });

  group('что видит человек при разных ответах ядра и выбранного канала', () {
    test('запуск: STARTING → WAITING (никто не ответил) → STARTED + задержка выбранного канала', () async {
      final c = _Chain();
      await c.emit(CoreStates.STOPPED);
      await c.emit(CoreStates.STARTING);
      await c.emit(CoreStates.WAITING);
      expect(c.raw.last, const Connected(), reason: 'ядро работает');
      expect(presentedConnection(c.raw.last, 0), const Connecting(), reason: 'но ни один канал не ответил');
      await c.emit(CoreStates.STARTED);
      expect(presentedConnection(c.raw.last, 131), const Connected());
    });

    test('ловушка: ручной выбор AWG, остальные мёртвые — ядро NO_AVAILABLE_PROXIES, но выбранный канал отвечает → «Подключено»', () async {
      final c = _Chain();
      await c.emit(CoreStates.STARTING);
      await c.emit(CoreStates.NO_AVAILABLE_PROXIES); // участники «⚡ Автовыбора» молчат; AWG в нём нет
      expect(c.raw.last, const Connected());
      expect(presentedConnection(c.raw.last, 90), const Connected(), reason: 'трафик идёт через выбранный AWG');
    });

    test('обратный случай: ядро STARTED (кто-то из Автовыбора ответил), а выбранный вручную канал мёртв → «Подключение…», не «Подключено»', () async {
      final c = _Chain();
      await c.emit(CoreStates.STARTING);
      await c.emit(CoreStates.STARTED);
      for (final dead in [0, 65535]) {
        expect(presentedConnection(c.raw.last, dead), const Connecting(), reason: 'задержка выбранного канала $dead');
      }
    });

    test('перезапуск самого приложения: STOPPING → STOPPED → STARTING → WAITING → STARTED без «Не подключено» внутри', () async {
      final c = _Chain();
      await c.emit(CoreStates.STARTING);
      await c.emit(CoreStates.STARTED);
      c.raw.clear();

      final seen = <ConnectionStatus>[];
      void see(int delay) => seen.add(presentedConnection(c.raw.last, delay, restarting: true));
      await c.emit(CoreStates.STOPPING);
      see(131); // канал ещё «жив» в памяти, но ядро уже останавливается
      await c.emit(CoreStates.STOPPED, MessageType.ALREADY_STOPPED);
      see(0);
      await c.emit(CoreStates.STARTING);
      see(0);
      await c.emit(CoreStates.WAITING);
      see(0);
      await c.emit(CoreStates.STARTED);
      see(120);

      expect(seen, const [Connecting(), Connecting(), Connecting(), Connecting(), Connected()]);
      // а без пометки «перезапуск» человек видел бы это (сырой ход ядра): Disconnecting, Disconnected, Connecting, Connected, Connected
      expect(c.raw.map((s) => s.format()).toList(), ['DISCONNECTING', 'DISCONNECTED', 'CONNECTING', 'CONNECTED', 'CONNECTED']);
    });

    test('человек сам нажал «Отключить» (перезапуска нет) — «Не подключено» показывается сразу', () async {
      final c = _Chain();
      await c.emit(CoreStates.STARTING);
      await c.emit(CoreStates.STARTED);
      await c.emit(CoreStates.STOPPING);
      expect(presentedConnection(c.raw.last, 120), const Disconnecting());
      await c.emit(CoreStates.STOPPED, MessageType.ALREADY_STOPPED);
      expect(presentedConnection(c.raw.last, 0), const Disconnected());
    });
  });
}
