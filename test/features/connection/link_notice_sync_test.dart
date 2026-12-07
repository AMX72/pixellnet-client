import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/connection/notifier/link_notice_sync.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-027, находки 1–2 каталога состояний В5.9: уведомление Android («Запуск…» → «Работает») меняется тогда же, когда окно
/// пишет «Подключено». Сторона Dart: что и когда уходит службе по каналу методов (`link_state`).
/// Сторона Kotlin — android/contract-tests: LinkAnswerTest.

class _FakeConnection extends ConnectionNotifier {
  _FakeConnection(this.events);
  final StreamController<ConnectionStatus> events;

  @override
  Stream<ConnectionStatus> build() => events.stream;
}

class _FakeActiveProxy extends ActiveProxyNotifier {
  _FakeActiveProxy(this.events);
  final StreamController<OutboundInfo> events;

  @override
  Stream<OutboundInfo> build() => events.stream;
}

class _Rig {
  final connection = StreamController<ConnectionStatus>();
  final active = StreamController<OutboundInfo>();
  final sent = <bool>[];
  late final ProviderContainer container;

  void start({bool enabled = true}) {
    container = ProviderContainer(
      overrides: [
        connectionNotifierProvider.overrideWith(() => _FakeConnection(connection)),
        activeProxyNotifierProvider.overrideWith(() => _FakeActiveProxy(active)),
        linkNoticeEnabledProvider.overrideWithValue(enabled),
        linkStateSenderProvider.overrideWithValue((answered) async => sent.add(answered)),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(() => unawaited(connection.close()));
    addTearDown(() => unawaited(active.close()));
    container.read(linkNoticeSyncProvider);
  }

  Future<void> status(ConnectionStatus s) async {
    connection.add(s);
    await pumpEventQueue();
  }

  Future<void> delay(int ms) async {
    active.add(OutboundInfo(tag: 'vega', urlTestDelay: ms));
    await pumpEventQueue();
  }
}

void main() {
  test('службе уходит только смена «канал ответил / не ответил», по одному разу', () async {
    final rig = _Rig()..start();
    expect(rig.sent, isEmpty, reason: 'пока статус не известен — ничего не сообщаем');

    await rig.status(const Disconnected());
    expect(rig.sent, [false]);

    await rig.status(const Connecting());
    await rig.status(const Connected()); // ядро работает, ни один канал не ответил
    await rig.delay(0);
    expect(rig.sent, [false], reason: 'ядро работает, а канал молчит — уведомление остаётся «Запуск…»');

    await rig.delay(131);
    expect(rig.sent, [false, true], reason: 'канал ответил — «Работает»');

    await rig.delay(120);
    await rig.delay(95);
    expect(rig.sent, [false, true], reason: 'тот же ответ ещё раз — службе не пишем (уведомление не мигает)');

    await rig.delay(65535);
    expect(rig.sent, [false, true, false], reason: 'канал перестал отвечать — строка возвращается');

    await rig.delay(90);
    expect(rig.sent, [false, true, false, true]);

    await rig.status(const Disconnecting());
    await rig.status(const Disconnected());
    expect(rig.sent, [false, true, false, true, false]);
  });

  test('приложение открыли, когда связь уже работает и канал ответил - службе сразу уходит «ответил»', () async {
    final rig = _Rig()..start();
    rig.active.add(OutboundInfo(tag: 'vega', urlTestDelay: 77));
    await rig.status(const Connected());
    // «Подключено» от ядра может прийти раньше, чем задержка канала: тогда сначала «ещё нет», сразу за ним «ответил»
    expect(rig.sent.last, isTrue);
    expect(rig.sent.length, lessThanOrEqualTo(2));
  });

  test('синхронизация включена один раз на приложение - в ConnectionWrapper (ворота: исходник читаем как текст)', () {
    final wrapper = File('lib/features/connection/widget/connection_wrapper.dart')
        .readAsStringSync()
        .replaceAll('\r\n', '\n')
        .split('\n')
        .where((line) => !line.trimLeft().startsWith('//'))
        .join('\n');
    expect(wrapper.contains('ref.watch(linkNoticeSyncProvider);'), isTrue, reason: 'без этого служба никогда не узнает об ответе канала');
  });

  test('не на Android ничего не отправляется', () async {
    final rig = _Rig()..start(enabled: false);
    await rig.status(const Disconnected());
    await rig.status(const Connected());
    await rig.delay(100);
    expect(rig.sent, isEmpty);
  });

  test('имя метода и ключ аргумента - те, что ждёт Kotlin (MethodHandler.Trigger.LinkState, Action.EXTRA_LINK_ANSWERED)', () {
    expect(linkStateMethod, 'link_state');
    expect(linkStateArgAnswered, 'answered');
  });
}
