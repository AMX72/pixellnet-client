import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/features/connection/model/connection_presentation.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/features/system_tray/notifier/system_tray_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-027, находки 1–2 и 8 каталога состояний В5.9 (docs/app2/dizajn/sostoyaniya.md, 5.2):
///  «Подключено» — только когда выбранный канал ответил (задержка больше 0); до ответа — «Подключение…»;
///  окно и значок у часов берут ответ из одного места; в подсказке у часов нет лишней кавычки.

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

void main() {
  group('presentedConnection - «Подключено» только по ответу канала', () {
    test('ядро работает, канал ещё не ответил (задержки нет) - «Подключение…»', () {
      expect(presentedConnection(const Connected(), 0), const Connecting());
    });

    test('ядро работает, канал не ответил (отрицательная и «таймаут» 65535 / 65000) - «Подключение…»', () {
      for (final d in [-1, 65000, 65001, 65535, 100000]) {
        expect(presentedConnection(const Connected(), d), const Connecting(), reason: 'задержка $d');
      }
    });

    test('канал ответил (1…64999) - «Подключено»', () {
      for (final d in [1, 84, 131, 1000, 64999]) {
        expect(presentedConnection(const Connected(), d), const Connected(), reason: 'задержка $d');
      }
    });

    test('граница канала ответил: ровно 0 - нет, ровно 1 - да; 64999 - да, 65000 - нет', () {
      expect(channelAnswered(0), isFalse);
      expect(channelAnswered(1), isTrue);
      expect(channelAnswered(64999), isTrue);
      expect(channelAnswered(65000), isFalse);
    });

    test('остальные состояния показываются как есть, какой бы ни была задержка', () {
      final failure = ConnectionFailure.unexpected('x');
      for (final d in [0, 131, 65535]) {
        expect(presentedConnection(const Disconnected(), d), const Disconnected(), reason: 'задержка $d');
        expect(presentedConnection(Disconnected(failure), d), Disconnected(failure));
        expect(presentedConnection(const Connecting(), d), const Connecting());
        expect(presentedConnection(const Disconnecting(), d), const Disconnecting());
      }
    });
  });

  group('presentedConnection - свой перезапуск (смена ключа, настроек) это «Подключение…», а не «Не подключено»', () {
    test('в перезапуске: «Отключаемся…» и «Не подключено» без ошибки показываются как «Подключение…»', () {
      for (final d in [0, 131]) {
        expect(presentedConnection(const Disconnecting(), d, restarting: true), const Connecting());
        expect(presentedConnection(const Disconnected(), d, restarting: true), const Connecting());
      }
    });

    test('отказ с причиной показывается и в перезапуске; «Подключение…» и «Подключено» не меняются', () {
      final failure = ConnectionFailure.unexpected('x');
      expect(presentedConnection(Disconnected(failure), 0, restarting: true), Disconnected(failure));
      expect(presentedConnection(const Connecting(), 0, restarting: true), const Connecting());
      expect(presentedConnection(const Connected(), 120, restarting: true), const Connected());
      expect(presentedConnection(const Connected(), 0, restarting: true), const Connecting());
    });

    test('без перезапуска «Отключаемся…» и «Не подключено» — как есть (человек нажал «Отключить» сам)', () {
      expect(presentedConnection(const Disconnecting(), 0), const Disconnecting());
      expect(presentedConnection(const Disconnected(), 0), const Disconnected());
    });
  });

  group('presentedConnectionProvider - то, что видят окно, значок у часов и уведомление', () {
    test('идёт по ходу подключения: до ответа «Подключение…», по ответу «Подключено», канал пропал - снова «Подключение…»', () async {
      final connection = StreamController<ConnectionStatus>();
      final active = StreamController<OutboundInfo>();
      addTearDown(() => unawaited(connection.close()));
      addTearDown(() => unawaited(active.close()));
      final container = ProviderContainer(
        overrides: [
          connectionNotifierProvider.overrideWith(() => _FakeConnection(connection)),
          activeProxyNotifierProvider.overrideWith(() => _FakeActiveProxy(active)),
        ],
      );
      addTearDown(container.dispose);
      final seen = <ConnectionStatus?>[];
      container.listen(presentedConnectionProvider, (_, next) => seen.add(next), fireImmediately: true);
      expect(seen, [null], reason: 'пока статус не пришёл, ничего не показываем и не придумываем');

      connection.add(const Disconnected());
      await pumpEventQueue();
      expect(container.read(presentedConnectionProvider), const Disconnected());

      connection.add(const Connecting());
      await pumpEventQueue();
      expect(container.read(presentedConnectionProvider), const Connecting());

      // ядро объявило «работает» (WAITING), ни один канал ещё не ответил
      connection.add(const Connected());
      await pumpEventQueue();
      expect(container.read(presentedConnectionProvider), const Connecting(), reason: 'ядро работает, а канал молчит');

      active.add(OutboundInfo(tag: 'vega', urlTestDelay: 0));
      await pumpEventQueue();
      expect(container.read(presentedConnectionProvider), const Connecting());

      active.add(OutboundInfo(tag: 'vega', urlTestDelay: 131));
      await pumpEventQueue();
      expect(container.read(presentedConnectionProvider), const Connected(), reason: 'канал ответил');

      active.add(OutboundInfo(tag: 'vega', urlTestDelay: 65535));
      await pumpEventQueue();
      expect(container.read(presentedConnectionProvider), const Connecting(), reason: 'канал перестал отвечать');

      active.add(OutboundInfo(tag: 'vega', urlTestDelay: 90));
      await pumpEventQueue();
      expect(container.read(presentedConnectionProvider), const Connected());

      connection.add(const Disconnecting());
      await pumpEventQueue();
      expect(container.read(presentedConnectionProvider), const Disconnecting());
    });
  });

  group('значок у часов берёт то же правило, а не своё (ворота: исходник читаем как текст, сам значок без ОС не собрать)', () {
    // без строк-комментариев: в конце файла лежит старая закомментированная версия, она не должна срабатывать
    final tray = File('lib/features/system_tray/notifier/system_tray_notifier.dart')
        .readAsStringSync()
        .replaceAll('\r\n', '\n')
        .split('\n')
        .where((line) => !line.trimLeft().startsWith('//'))
        .join('\n');

    test('правило из connection_presentation.dart, своей копии «задержка больше 0» там нет', () {
      expect(tray.contains("import 'package:hiddify/features/connection/model/connection_presentation.dart';"), isTrue);
      expect(tray.contains('presentedConnection(connection, urlTestDelay, restarting: restarting)'), isTrue);
      expect(tray.contains('ref.watch(connectionRestartingProvider)'), isTrue, reason: 'значок у часов тоже знает про свой перезапуск');
      expect(RegExp(r'urlTestDelay\s*>\s*0').hasMatch(tray), isFalse, reason: 'второго правила быть не должно');
      expect(tray.contains('< 65000'), isFalse);
    });

    test('подсказка строится функцией trayTooltipText, прежней строки с кавычкой нет', () {
      expect(tray.contains('return trayTooltipText('), isTrue);
      // прежняя строка: return '$r : ${urlTestDelay}ms"';  — кавычка перед закрывающим апострофом
      expect(RegExp('ms"\'').hasMatch(tray), isFalse);
    });
  });

  group('кэш групп каналов не переживает остановку (ворота: исходник читаем как текст)', () {
    // `watchActiveGroups` отдаёт кэш первым (`startWith(latest)`): после остановки это задержки ПРОШЛОГО подключения
    final service = File('lib/hiddifycore/hiddify_core_service.dart').readAsStringSync().replaceAll('\r\n', '\n');

    test('start() и stop() его сбрасывают', () {
      final start = service.substring(service.indexOf('TaskEither<ConnectionFailure, Unit> start('));
      expect(start.substring(0, start.indexOf('statusController.add')).contains('latest = [];'), isTrue, reason: 'start()');
      final stop = service.substring(service.indexOf('TaskEither<String, Unit> stop() {'));
      expect(stop.substring(0, stop.indexOf('return right(unit);')).contains('latest = [];'), isTrue, reason: 'stop()');
    });
  });

  group('trayTooltipText - подсказка у значка у часов (находка 8)', () {
    test('подключено: «PXLLNET - Подключено : 131ms» и ничего после «ms»', () {
      final text = trayTooltipText(appName: 'PXLLNET', status: 'Подключено', connected: true, delayMs: 131);
      expect(text, 'PXLLNET - Подключено : 131ms');
      expect(text.endsWith('"'), isFalse, reason: 'раньше в конце стояла лишняя кавычка');
      expect(text.contains('"'), isFalse);
    });

    test('не подключено и «Подключение…»: без задержки, без кавычек', () {
      expect(
        trayTooltipText(appName: 'PXLLNET', status: 'Не подключено', connected: false, delayMs: 0),
        'PXLLNET - Не подключено',
      );
      expect(
        trayTooltipText(appName: 'PXLLNET', status: 'Подключение…', connected: false, delayMs: 0),
        'PXLLNET - Подключение…',
      );
    });
  });
}
