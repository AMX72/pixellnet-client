// T-027, шаг 4 — правила нового приложения: наши адреса, имена пакетов, порядок запуска, автоподключение, канал к мосту.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/migration/migration_autoconnect.dart';
import 'package:hiddify/features/migration/migration_channel_peer.dart';
import 'package:hiddify/features/migration/migration_contract.dart';
import 'package:hiddify/features/migration/migration_importer.dart';
import 'package:hiddify/features/migration/migration_messages.dart';
import 'package:hiddify/features/migration/migration_policy.dart';
import 'package:hiddify/features/migration/startup_gate.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('наши адреса для ссылок подписки (решение 2, R-3)', () {
    test('наши принимаются: точные имена хоста, любой регистр, порт 443 или без порта', () {
      for (final ok in [
        'https://pixellnet.com/sub/AbCd',
        'https://download.pixellnet.com/sub/xyz?x=1#f',
        'https://pixell.ru/sub/a',
        'https://PIXELLNET.COM/sub/a',
        'https://pixellnet.com:443/sub/a',
      ]) {
        expect(MigrationPolicy.isOwnSubscriptionUrl(ok), isTrue, reason: ok);
      }
    });

    test('чужие, похожие и ненадёжные — нет', () {
      for (final bad in [
        'http://pixellnet.com/sub/a', // не https
        'https://evil.example.org/sub/a',
        'https://pixellnet.com.evil.io/sub/a',
        'https://evilpixellnet.com/sub/a',
        'https://notpixell.ru/sub/a',
        'https://evil.io/pixellnet.com/sub/a',
        'https://pixellnet.com@evil.io/sub/a',
        'https://user:pw@pixellnet.com/sub/a',
        'https://pixellnet.io/sub/a',
        'https://sub.pixellnet.com/s', // поддомены — только поимённо, не «всё, что оканчивается»
        'https://apk.pixell.ru/sub/a',
        'https://www.pixellnet.com/sub/a',
        'https://pixellnet.com:8443/sub/a', // порт только 443
        'https://download.pixellnet.com:8443/sub/xyz',
        'https://pixellnet.com:80/sub/a',
        'https://127.0.0.1/sub/a', // правило договора пропускает любой хост — список обязателен
        'https://localhost/sub/a',
        'https://192.168.1.10/sub/a',
        'https://pixellnet.com.:443/sub/a',
        'ftp://pixellnet.com/a',
        'pixellnet.com/sub/a',
        '',
        'https://',
        'https://пикселлнет.рф/sub/a', // не ASCII
        'https://[::1]/sub/a',
      ]) {
        expect(MigrationPolicy.isOwnSubscriptionUrl(bad), isFalse, reason: bad);
      }
    });
  });

  group('пакеты: что считать новым приложением и каким пакетом — его мост', () {
    test('новое приложение и его пробная копия', () {
      expect(MigrationPolicy.isNewAppPackage('com.pxllnet.app'), isTrue);
      expect(MigrationPolicy.isNewAppPackage('com.pxllnet.app.mig'), isTrue);
    });

    test('мост, прежние сборки и посторонние — нет', () {
      for (final p in ['com.pixellnet.vpn', 'com.pixellnet.vpn.mig', 'com.pixellnet.vpn.core5', 'com.pxllnet.application', 'com.pxllnet.ap', 'com.evil.app', '', null]) {
        expect(MigrationPolicy.isNewAppPackage(p), isFalse, reason: '$p');
      }
    });

    test('пакет моста: тот же суффикс', () {
      expect(MigrationPolicy.bridgePackageFor('com.pxllnet.app'), 'com.pixellnet.vpn');
      expect(MigrationPolicy.bridgePackageFor('com.pxllnet.app.mig'), 'com.pixellnet.vpn.mig');
      expect(MigrationPolicy.bridgePackageFor('com.pixellnet.vpn'), isNull);
      expect(MigrationPolicy.bridgePackageFor(null), isNull);
    });
  });

  group('раздельное подключение (R-10)', () {
    test('решение владельца 06.12: режим из пакета включается сразу — и «эти — мимо», и «только эти — через защиту»', () {
      expect(MigrationPolicy.perAppModeToEnable('exclude'), 'exclude');
      expect(MigrationPolicy.perAppModeToEnable('include'), 'include');
      expect(MigrationPolicy.perAppModeToEnable('off'), isNull);
      expect(MigrationPolicy.perAppModeToEnable('что-то'), isNull);
      expect(MigrationPolicy.perAppModeToEnable('INCLUDE'), isNull, reason: 'незнакомая запись режима ничего не включает');
    });
  });

  group('порядок запуска: перенос раньше приветствия и пробного периода', () {
    test('пока идёт перенос — только экран переноса: ни приветствия, ни пробного', () {
      for (final welcomeLoading in [true, false]) {
        for (final needed in [true, false]) {
          final d = decideStartup(migrating: true, welcomeLoading: welcomeLoading, welcomeNeeded: needed);
          expect(d.showMigrationOverlay, isTrue);
          expect(d.showWelcome, isFalse);
          expect(d.startAutoTrial, isFalse, reason: 'пробный не стартует, пока ключ переносится');
        }
      }
    });

    test('пока неизвестно, нужно ли приветствие, пробный тоже не стартует (раньше `value ?? false` запускал его в первом кадре)', () {
      final d = decideStartup(migrating: false, welcomeLoading: true, welcomeNeeded: false);
      expect(d.startAutoTrial, isFalse);
      expect(d.showWelcome, isFalse);
      expect(d.showMigrationOverlay, isFalse);
    });

    test('приветствие нужно — оно показано, пробный не стартует без согласия человека', () {
      final d = decideStartup(migrating: false, welcomeLoading: false, welcomeNeeded: true);
      expect(d.showWelcome, isTrue);
      expect(d.startAutoTrial, isFalse);
    });

    test('перенос закончен и приветствие пройдено — пробный может стартовать', () {
      final d = decideStartup(migrating: false, welcomeLoading: false, welcomeNeeded: false);
      expect(d.startAutoTrial, isTrue);
      expect(d.showWelcome, isFalse);
      expect(d.showMigrationOverlay, isFalse);
    });
  });

  group('автоподключение ждёт перенос (пункт 7 §3.4)', () {
    test('connect не вызывается, пока ворота не открылись; вызывается сразу после', () async {
      final gate = Completer<MigrationOutcome>();
      final log = <String>[];
      final run = connectAfterMigration(gate: gate.future, connect: () async => log.add('connect'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(log, isEmpty, reason: 'перенос ещё идёт — ядро не стартует');
      gate.complete(const MigrationNothingToMove());
      final outcome = await run;
      expect(log, ['connect']);
      expect(outcome, isA<MigrationNothingToMove>());
    });

    test('перенос завис — ждём не дольше срока и подключаемся (связь не отнимаем)', () async {
      final log = <String>[];
      final outcome = await connectAfterMigration(
        gate: Completer<MigrationOutcome>().future,
        connect: () async => log.add('connect'),
        maxWait: const Duration(milliseconds: 40),
      );
      expect(outcome, isNull);
      expect(log, ['connect']);
    });

    test('перенос упал — подключаемся всё равно', () async {
      final log = <String>[];
      await connectAfterMigration(gate: Future<MigrationOutcome>.error(StateError('x')), connect: () async => log.add('connect'));
      expect(log, ['connect']);
    });
  });

  group('канал к мосту: сбои канала превращаются в коды договора', () {
    const channel = MethodChannel('test/migration_peer');
    ChannelMigrationPeer peer() => ChannelMigrationPeer(channel: channel);

    tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    void handle(Future<Object?> Function(MethodCall) h) =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, h);

    test('имена методов и аргументы — как в договоре', () async {
      final calls = <MethodCall>[];
      handle((c) async {
        calls.add(c);
        return {'ok': true};
      });
      final p = peer();
      await p.status();
      await p.hello();
      await p.getBundle();
      await p.ack(importedProfiles: 2, newVersion: '0.1.107');
      expect(calls.map((c) => c.method), ['peer_status', 'peer_hello', 'peer_get_bundle', 'peer_ack']);
      expect(calls[1].arguments, {'proto': MigrationContract.proto});
      expect(calls[3].arguments, {'imported_profiles': 2, 'new_version': '0.1.107'});
    });

    test('PlatformException и отсутствие обработчика → unavailable, без текста исключения', () async {
      handle((c) async => throw PlatformException(code: 'x', message: 'https://pixellnet.com/sub/SECRET'));
      final r = await peer().hello();
      expect(r, {'ok': false, 'error': 'unavailable'});
      expect(r.toString(), isNot(contains('SECRET')));

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      expect(await peer().status(), {'ok': false, 'error': 'unavailable'});
    });

    test('ack с недопустимыми аргументами не уходит в канал', () {
      expect(() => peer().ack(importedProfiles: 21, newVersion: '0.1.107'), throwsArgumentError);
      expect(() => peer().ack(importedProfiles: -1, newVersion: '0.1.107'), throwsArgumentError);
      expect(() => peer().ack(importedProfiles: 1, newVersion: 'bad version!'), throwsArgumentError);
    });

    test('удаление моста: removed / cancelled — не ошибка / failed', () async {
      handle((c) async => {'ok': true, 'result': 'removed'});
      expect(await peer().uninstallPeer(), PeerRemoval.removed);
      handle((c) async => {'ok': true, 'result': 'cancelled'});
      expect(await peer().uninstallPeer(), PeerRemoval.cancelled);
      handle((c) async => {'ok': true, 'result': 'failed'});
      expect(await peer().uninstallPeer(), PeerRemoval.failed);
      handle((c) async => throw PlatformException(code: 'x'));
      expect(await peer().uninstallPeer(), PeerRemoval.failed);
      handle((c) async => 'junk');
      expect(await peer().uninstallPeer(), PeerRemoval.failed);
    });

    test('состояние моста из ответа; не словарь — «не знаем»', () async {
      handle((c) async => {'ok': true, 'state': 'no_provider'});
      expect(await peer().peerState(), PeerState.noProvider);
      handle((c) async => {'ok': false, 'error': 'unavailable'});
      expect(await peer().peerState(), isNull);
    });
  });
}
