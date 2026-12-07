// T-027, шаг 4 — приём ключа доступа от моста (пункты 1–3 §3.4): порядок, личность, отказы разбора, слияние профилей.
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hiddify/features/migration/migration_importer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'importer_fakes.dart';

class _Rig {
  _Rig._(this.prefs, this.flags, this.peer, this.profiles, this.perApp, this.events, this.delays, this.importer);

  final SharedPreferences prefs;
  final MigrationFlags flags;
  final FakePeer peer;
  final FakeProfiles profiles;
  final FakePerApp perApp;
  final List<(String, Map<String, Object?>?)> events;
  final List<Duration> delays;
  final MigrationImporter importer;

  static Future<_Rig> make({
    FakePeer? peer,
    FakeProfiles? profiles,
    Map<String, Object> initial = const {},
    String package = ownPkg,
    Duration inlineBudget = const Duration(seconds: 20),
    DateTime Function()? now,
    int prefsWrites = 0,
  }) async {
    SharedPreferences.setMockInitialValues(initial);
    final prefs = await SharedPreferences.getInstance();
    final flags = MigrationFlags(prefs, now: now);
    final p = peer ?? FakePeer();
    final prof = profiles ?? FakeProfiles();
    final pa = FakePerApp();
    final events = <(String, Map<String, Object?>?)>[];
    final delays = <Duration>[];
    final importer = MigrationImporter(
      peer: p,
      prefs: prefs,
      flags: flags,
      profiles: prof,
      perApp: pa,
      ownPackage: package,
      appVersion: '0.1.107',
      onEvent: (n, [d]) => events.add((n, d)),
      delay: (d) async => delays.add(d),
      inlineBudget: inlineBudget,
      now: now,
    );
    return _Rig._(prefs, flags, p, prof, pa, events, delays, importer);
  }
}

void main() {
  group('порядок: status → hello → get_bundle → запись → ack', () {
    test('ack уходит только после того, как всё записано у себя', () async {
      late _Rig rig;
      String? idAtAck;
      bool? doneFlagAtAck;
      var profilesAtAck = -1;
      final peer = FakePeer(
        onAck: () {
          idAtAck = rig.prefs.getString('pixellnet.install_id');
          doneFlagAtAck = rig.flags.done;
          profilesAtAck = rig.profiles.urls.length;
        },
      );
      rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run();
      expect(peer.calls, ['status', 'hello', 'get_bundle', 'ack']);
      expect(out, isA<MigrationImported>());
      expect(idAtAck, installIdValue, reason: 'install_id записан до ack');
      expect(doneFlagAtAck, isTrue, reason: 'состояние «перенесено» записано до ack');
      expect(profilesAtAck, 1, reason: 'профиль записан до ack');
      expect(peer.lastAckProfiles, 1);
    });

    test('install_id записан ДО первого обращения к сети за профилем', () async {
      late _Rig rig;
      String? idWhenNetworkTouched;
      final profiles = FakeProfiles(onAdd: (_) => idWhenNetworkTouched = rig.prefs.getString('pixellnet.install_id'));
      rig = await _Rig.make(profiles: profiles, initial: {'pixellnet.install_id': 'aaaaaaaa-0000-4000-8000-000000000000'});
      await rig.importer.run();
      expect(idWhenNetworkTouched, installIdValue, reason: 'собственный install_id нового приложения заменён идентификатором моста');
    });

    test('ссылки записаны в очередь на диск до сети (процесс могут убить посреди загрузки)', () async {
      late _Rig rig;
      List<PendingProfile>? queueWhenNetworkTouched;
      final profiles = FakeProfiles(onAdd: (_) => queueWhenNetworkTouched = rig.flags.pending);
      rig = await _Rig.make(profiles: profiles);
      await rig.importer.run();
      expect(queueWhenNetworkTouched?.map((p) => p.url), [subA]);
      expect(rig.flags.pending, isEmpty, reason: 'скачалось — из очереди убрано');
    });

    test('профили, которые не скачались, остаются в очереди, а перенос завершается и ack уходит', () async {
      final rig = await _Rig.make(profiles: FakeProfiles(failing: {subA}));
      final out = await rig.importer.run() as MigrationImported;
      expect(out.ackSent, isTrue);
      expect(rig.flags.done, isTrue);
      expect(rig.flags.pending.map((p) => p.url), [subA]);
      expect(rig.flags.pending.single.active, isTrue);
    });

    test('has_bundle=false: переносить нечего, get_bundle и ack не зовём', () async {
      final peer = FakePeer(helloReplies: [helloOk(hasBundle: false)]);
      final rig = await _Rig.make(peer: peer);
      expect(await rig.importer.run(), isA<MigrationNothingToMove>());
      expect(peer.calls, ['status', 'hello']);
      expect(rig.flags.done, isFalse);
    });

    test('пакет без профилей и без install_id — переносить нечего, ack не шлём, ничего не записано', () async {
      final peer = FakePeer(bundleReplies: [bundleOk(bundleJson(profiles: [], identity: {'install_id': null, 'hw_id': null}))]);
      final rig = await _Rig.make(peer: peer);
      expect(await rig.importer.run(), isA<MigrationNothingToMove>());
      expect(peer.calls, ['status', 'hello', 'get_bundle']);
      expect(rig.flags.done, isFalse);
    });

    test('уже перенесено: мосту не звоним (кроме повтора ack, если он не дошёл)', () async {
      final rig = await _Rig.make(initial: {MigrationKeys.done: true});
      expect(await rig.importer.run(), isA<MigrationAlreadyDone>());
      expect(rig.peer.calls, isEmpty);
    });

    test('не новое приложение (мост, другая сборка): не звоним никому', () async {
      final rig = await _Rig.make(package: 'com.pixellnet.vpn');
      expect(await rig.importer.run(), isA<MigrationNotApplicable>());
      expect(rig.peer.calls, isEmpty);
    });

    test('пара β: пакет моста берётся с тем же суффиксом, поэтому bridge.package из обычного моста отвергается', () async {
      final rig = await _Rig.make(package: 'com.pxllnet.app.mig');
      final out = await rig.importer.run();
      expect(out, isA<MigrationFailed>());
      expect((out as MigrationFailed).code, 'bad_bridge');
      final ok = await _Rig.make(
        package: 'com.pxllnet.app.mig',
        peer: FakePeer(bundleReplies: [bundleOk(bundleJson(package: 'com.pixellnet.vpn.mig'))]),
      );
      expect(await ok.importer.run(), isA<MigrationImported>());
    });
  });

  group('что за мост', () {
    test('моста нет — обычный первый запуск', () async {
      final rig = await _Rig.make(peer: FakePeer(statusReply: okStatus('not_installed')));
      expect(await rig.importer.run(), isA<MigrationNotApplicable>());
      expect(rig.peer.calls, ['status']);
    });

    test('мост старый (0.1.105, провайдера нет) — подсказка в приветствии', () async {
      final rig = await _Rig.make(peer: FakePeer(statusReply: okStatus('no_provider')));
      expect(await rig.importer.run(), isA<MigrationBridgeTooOld>());
      expect(rig.peer.calls, ['status']);
    });

    test('чужая подпись или чужой провайдер — не звоним, ручной путь', () async {
      final rig = await _Rig.make(peer: FakePeer(statusReply: okStatus('untrusted')));
      final out = await rig.importer.run() as MigrationFailed;
      expect(out.code, 'peer_untrusted');
      expect(out.retryable, isFalse);
      expect(rig.peer.calls, ['status']);
    });

    test('незнакомое состояние моста читается как недоверие', () async {
      final rig = await _Rig.make(peer: FakePeer(statusReply: okStatus('hacked')));
      final out = await rig.importer.run() as MigrationFailed;
      expect(out.code, 'peer_untrusted');
    });

    test('сбой самой проверки пакетов не поднимает тревогу «ключ не перенёсся»', () async {
      final rig = await _Rig.make(peer: FakePeer(statusReply: err('unavailable')));
      expect(await rig.importer.run(), isA<MigrationNotApplicable>());
    });
  });

  group('отказы разбора — пакет отвергается ЦЕЛИКОМ, у себя ничего не записано, ack не шлётся', () {
    Future<void> expectRejected(String json, String code, {Map<String, Object> initial = const {}}) async {
      final peer = FakePeer(bundleReplies: [bundleOk(json)]);
      final rig = await _Rig.make(peer: peer, initial: initial);
      final out = await rig.importer.run();
      expect(out, isA<MigrationFailed>(), reason: code);
      expect((out as MigrationFailed).code, code);
      expect(out.retryable, isFalse);
      expect(peer.calls, ['status', 'hello', 'get_bundle'], reason: 'ack не уходит');
      expect(rig.prefs.getString('pixellnet.install_id'), initial['pixellnet.install_id'], reason: 'install_id не тронут');
      expect(rig.prefs.getBool(MigrationKeys.done), isNull);
      expect(rig.profiles.added, isEmpty);
      expect(rig.flags.pending, isEmpty);
      expect(rig.flags.legacyHwId, isNull);
    }

    test('чужая схема', () => expectRejected(bundleJson(schema: 2), 'unsupported_schema'));
    test('схема не целая', () => expectRejected(bundleJson(schema: '1'), 'bad_schema'));
    test('чужой пакет моста в пакете передачи', () => expectRejected(bundleJson(package: 'com.evil.app'), 'bad_bridge'));
    test('http вместо https', () => expectRejected(bundleJson(profiles: [{'name': 'x', 'url': 'http://pixellnet.com/sub/a', 'active': true}]), 'bad_profile_url'));
    test(
      'больше 20 профилей',
      () => expectRejected(
        bundleJson(profiles: [for (var i = 0; i < 21; i++) {'name': 'n$i', 'url': 'https://pixellnet.com/sub/k$i', 'active': false}]),
        'too_many_profiles',
      ),
    );
    test(
      'два активных профиля',
      () => expectRejected(
        bundleJson(
          profiles: [
            {'name': 'a', 'url': subA, 'active': true},
            {'name': 'b', 'url': subB, 'active': true},
          ],
        ),
        'multiple_active',
      ),
    );
    test('испорченный install_id', () => expectRejected(bundleJson(identity: {'install_id': 'not-a-uuid', 'hw_id': null}), 'bad_identity'));
    test('не JSON', () => expectRejected('{"schema":1,', 'bad_json'));
    test('слишком большой', () => expectRejected('{"x":"${'a' * 200001}"}', 'too_large'));
    test(
      'собственный install_id нового приложения не трогается',
      () => expectRejected(bundleJson(schema: 7), 'unsupported_schema', initial: {'pixellnet.install_id': 'keep-me'}),
    );

    test('hello: чужая версия вызовов — proto_mismatch, не повторяем', () async {
      final peer = FakePeer(helloReplies: [helloOk(proto: 2)]);
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run() as MigrationFailed;
      expect(out.code, 'proto_mismatch');
      expect(peer.calls, ['status', 'hello']);
    });

    test('hello: схема пакета чужая — до get_bundle не доходим', () async {
      final peer = FakePeer(helloReplies: [helloOk(schema: 2)]);
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run() as MigrationFailed;
      expect(out.code, 'unsupported_schema');
      expect(peer.calls, ['status', 'hello']);
    });

    test('мост ответил не словарём или без ok — bad_reply', () async {
      for (final bad in [garbage, <String, Object?>{'proto': 1}, null]) {
        final peer = FakePeer(helloReplies: [bad]);
        final rig = await _Rig.make(peer: peer);
        final out = await rig.importer.run() as MigrationFailed;
        expect(out.code, 'bad_reply');
      }
    });

    test('denied — не повторяем, ручной путь', () async {
      final peer = FakePeer(helloReplies: [err('denied')]);
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run() as MigrationFailed;
      expect(out.code, 'denied');
      expect(out.retryable, isFalse);
      expect(peer.calls.where((c) => c == 'hello'), hasLength(1));
      expect(rig.delays, isEmpty);
    });
  });

  group('повторы (договор §6.3)', () {
    test('hello: timeout, unavailable, потом успех — паузы 1 и 3 с', () async {
      final peer = FakePeer(helloReplies: [err('timeout'), err('unavailable'), helloOk()]);
      final rig = await _Rig.make(peer: peer);
      expect(await rig.importer.run(), isA<MigrationImported>());
      expect(peer.calls.where((c) => c == 'hello'), hasLength(3));
      expect(rig.delays.take(2), [const Duration(seconds: 1), const Duration(seconds: 3)]);
    });

    test('hello: три попытки не помогли — можно повторить позже (retryable)', () async {
      final peer = FakePeer(helloReplies: [err('timeout')]);
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run() as MigrationFailed;
      expect(out.code, 'timeout');
      expect(out.retryable, isTrue);
      expect(peer.calls.where((c) => c == 'hello'), hasLength(3));
      expect(rig.flags.done, isFalse);
    });

    test('get_bundle: две попытки с паузой 2 с', () async {
      final peer = FakePeer(bundleReplies: [err('unavailable'), bundleOk(bundleJson())]);
      final rig = await _Rig.make(peer: peer);
      expect(await rig.importer.run(), isA<MigrationImported>());
      expect(peer.calls.where((c) => c == 'get_bundle'), hasLength(2));
      expect(rig.delays, contains(const Duration(seconds: 2)));
    });

    test('no_bundle и bundle_unavailable не повторяются', () async {
      for (final code in ['no_bundle', 'bundle_unavailable']) {
        final peer = FakePeer(bundleReplies: [err(code)]);
        final rig = await _Rig.make(peer: peer);
        final out = await rig.importer.run() as MigrationFailed;
        expect(out.code, code);
        expect(peer.calls.where((c) => c == 'get_bundle'), hasLength(1), reason: code);
      }
    });

    test('ack не дошёл: данные у нас остаются, перенос засчитан, повтор — потом (1, 2, 4, 8 с)', () async {
      final peer = FakePeer(ackReplies: [err('timeout')]);
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run() as MigrationImported;
      expect(out.ackSent, isFalse);
      expect(rig.flags.done, isTrue);
      expect(rig.flags.ackPending, isTrue);
      expect(rig.profiles.urls, [subA]);

      final ok = await rig.importer.retryAck();
      expect(ok, isFalse);
      expect(rig.delays.where((d) => d.inSeconds <= 8).toList().sublist(rig.delays.length - 4), [
        const Duration(seconds: 1),
        const Duration(seconds: 2),
        const Duration(seconds: 4),
        const Duration(seconds: 8),
      ]);
    });

    test('повтор ack: успех сбрасывает признак «ack не дошёл»', () async {
      final peer = FakePeer(ackReplies: [err('unavailable'), err('unavailable'), ackOk()]);
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      expect(rig.flags.ackPending, isTrue);
      expect(await rig.importer.retryAck(), isTrue);
      expect(rig.flags.ackPending, isFalse);
    });

    test('в следующий запуск после неудачного ack — снова ack, но данные не пишутся второй раз', () async {
      final peer = FakePeer(ackReplies: [err('timeout'), ackOk()]);
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      final addedBefore = rig.profiles.added.length;
      final again = await rig.importer.run();
      expect(again, isA<MigrationAlreadyDone>());
      await Future<void>.delayed(Duration.zero);
      expect(peer.calls.where((c) => c == 'ack').length, greaterThanOrEqualTo(2));
      expect(rig.profiles.added.length, addedBefore);
    });
  });

  group('личность: install_id и прежний hw_id (пункт 2 §3.4)', () {
    test('install_id из пакета записан; прежний hw_id — отдельным служебным значением', () async {
      final rig = await _Rig.make();
      await rig.importer.run();
      expect(rig.prefs.getString('pixellnet.install_id'), installIdValue);
      expect(rig.flags.legacyHwId, legacyHwValue);
      expect(rig.prefs.getString('pixellnet.install_id'), isNot(legacyHwValue));
    });

    test('у моста install_id нет (null): собственный install_id нового приложения остаётся (К-7а), hw_id всё равно сохранён', () async {
      final peer = FakePeer(bundleReplies: [bundleOk(bundleJson(identity: {'install_id': null, 'hw_id': legacyHwValue}))]);
      final rig = await _Rig.make(peer: peer, initial: {'pixellnet.install_id': 'own-id'});
      final out = await rig.importer.run() as MigrationImported;
      expect(out.installIdMoved, isFalse);
      expect(rig.prefs.getString('pixellnet.install_id'), 'own-id');
      expect(rig.flags.legacyHwId, legacyHwValue);
    });

    test('hw_id нет (null): служебное значение не создаётся и не стирает прежнее', () async {
      final peer = FakePeer(bundleReplies: [bundleOk(bundleJson(identity: {'install_id': installIdValue, 'hw_id': null}))]);
      final rig = await _Rig.make(peer: peer, initial: {MigrationKeys.legacyHwId: legacyHwValue});
      await rig.importer.run();
      expect(rig.flags.legacyHwId, legacyHwValue);
    });

    test('install_id из настроек пакета не принимается: единственный источник — identity', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(bundleJson(identity: {'install_id': null, 'hw_id': null}, prefs: {'pixellnet.install_id': 'ffffffff-0000-4000-8000-000000000000', 'region': 'ru'})),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      expect(rig.prefs.getString('pixellnet.install_id'), isNull);
    });
  });

  group('настройки и раздельное подключение', () {
    test('применяется только белый список нужного типа', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(
            bundleJson(
              prefs: {
                'region': 'ru',
                'update_mode': 1,
                'pixellnet.trial.expired': false,
                'debug_mode': true,
                'mixed-port': 12334,
                'grpc_port': 1,
                'working_dir': '/data/old',
                'bg_guard_x': 1,
                'update_check_hour': 'three', // не тот тип
              },
            ),
          ),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      expect(rig.prefs.getString('region'), 'ru');
      expect(rig.prefs.getInt('update_mode'), 1);
      expect(rig.prefs.getBool('pixellnet.trial.expired'), isFalse);
      for (final k in ['debug_mode', 'mixed-port', 'grpc_port', 'working_dir', 'bg_guard_x', 'update_check_hour']) {
        expect(rig.prefs.containsKey(k), isFalse, reason: k);
      }
    });

    test('ни один порт прежнего приложения не переносится: ни gRPC, ни порты ядра, ни Clash API (у нового свои)', () async {
      const oldPorts = {
        'grpc_port': 17078,
        'mixed-port': 12334,
        'tproxy-port': 12335,
        'redirect-port': 12336,
        'direct-port': 12337,
        'clash-api-port': 16756,
      };
      final peer = FakePeer(bundleReplies: [bundleOk(bundleJson(prefs: {...oldPorts, 'region': 'ru'}))]);
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      expect(rig.prefs.getString('region'), 'ru', reason: 'перенос прошёл, остальные настройки на месте');
      for (final k in oldPorts.keys) {
        expect(rig.prefs.containsKey(k), isFalse, reason: k);
      }
      final storedInts = rig.prefs.getKeys().map(rig.prefs.get).whereType<int>().toSet();
      expect(storedInts.intersection(oldPorts.values.toSet()), isEmpty, reason: 'число порта прежнего приложения не должно оказаться в настройках нового');
    });

    test('ссылка пробного периода с чужого адреса в настройки не попадает', () async {
      final peer = FakePeer(bundleReplies: [bundleOk(bundleJson(prefs: {'pixellnet.trial.subscription_url': evil}))]);
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run() as MigrationImported;
      expect(rig.prefs.getString('pixellnet.trial.subscription_url'), isNull);
      expect(out.skippedOther, 1);
    });

    test('приветствие помечено пройденным, чтобы оно не вмешалось, пока профили грузятся', () async {
      final rig = await _Rig.make(profiles: FakeProfiles(failing: {subA}));
      await rig.importer.run();
      expect(rig.prefs.getBool('pixellnet.welcome.shown'), isTrue);
    });

    test('раздельное подключение передаётся как есть', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(
            bundleJson(perApp: {'mode': 'exclude', 'include': <String>[], 'exclude': ['ru.ozon.app.android', 'ru.sberbankmobile']}),
          ),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      expect(rig.perApp.applied, hasLength(1));
      expect(rig.perApp.applied.single.mode, 'exclude');
      expect(rig.perApp.applied.single.exclude, ['ru.ozon.app.android', 'ru.sberbankmobile']);
    });

    test('счётчик «файл без ссылки» из пакета сохранён для экрана «часть не перенеслась»', () async {
      final peer = FakePeer(bundleReplies: [bundleOk(bundleJson(skipped: {'local_profiles': 2}))]);
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run() as MigrationImported;
      expect(out.skippedLocal, 2);
      expect(rig.flags.skippedLocal, 2);
      expect(rig.flags.hasSkipped, isTrue);
    });
  });

  group('адрес подписки для сервера (sub_token)', () {
    test('запоминается адрес активного профиля из моста; чужой адрес не запоминается', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(
            bundleJson(
              profiles: [
                {'name': 'a', 'url': subA, 'active': false},
                {'name': 'b', 'url': subB, 'active': true},
                {'name': 'чужой', 'url': evil, 'active': false},
              ],
            ),
          ),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      expect(rig.flags.linkSubUrl, subB);
    });

    test('нет активного — берётся первый наш; профилей нет — адреса нет', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(bundleJson(profiles: [{'name': 'a', 'url': evil, 'active': true}, {'name': 'b', 'url': subA, 'active': false}])),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      expect(rig.flags.linkSubUrl, subA);

      final empty = await _Rig.make(peer: FakePeer(bundleReplies: [bundleOk(bundleJson(profiles: []))]));
      await empty.importer.run();
      expect(empty.flags.linkSubUrl, isNull);
    });

    test('в событиях адреса нет', () async {
      final rig = await _Rig.make();
      await rig.importer.run();
      expect(eventsAsText(rig.events), isNot(contains('AbCdEf0123456789')));
    });
  });

  group('ссылки только с наших адресов (решение 2)', () {
    test('чужая ссылка пропускается, наши переносятся, перенос засчитан', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(
            bundleJson(
              profiles: [
                {'name': 'чужой', 'url': evil, 'active': true},
                {'name': 'наш', 'url': subA, 'active': false},
              ],
            ),
          ),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run() as MigrationImported;
      expect(rig.profiles.added, [subA]);
      expect(rig.profiles.urls, isNot(contains(evil)));
      expect(out.skippedOther, 1);
      expect(rig.flags.skippedOther, 1);
      expect(peer.lastAckProfiles, 1);
    });

    test('похожие адреса не проходят', () async {
      for (final bad in [
        'https://pixellnet.com.evil.io/sub/a',
        'https://evilpixellnet.com/sub/a',
        'https://evil.io/pixellnet.com',
        'https://pixellnet.com@evil.io/sub/a',
        'https://pixellnet.io/sub/a',
      ]) {
        final peer = FakePeer(bundleReplies: [bundleOk(bundleJson(profiles: [{'name': 'x', 'url': bad, 'active': true}]))]);
        final rig = await _Rig.make(peer: peer);
        await rig.importer.run();
        expect(rig.profiles.added, isEmpty, reason: bad);
      }
    });
  });

  group('слияние с уже существующим профилем (пункт 3 §3.4)', () {
    test('та же ссылка не добавляется второй раз (дубли пропускаются)', () async {
      final profiles = FakeProfiles(existing: [subA], active: subA);
      final rig = await _Rig.make(profiles: profiles);
      final out = await rig.importer.run() as MigrationImported;
      expect(profiles.added, isEmpty);
      expect(profiles.urls, [subA]);
      expect(out.imported, 1);
      expect(rig.flags.pending, isEmpty);
    });

    test('у нового только автоматический пробный → активным становится профиль из моста', () async {
      final profiles = FakeProfiles(existing: [trialOwn], active: trialOwn);
      final rig = await _Rig.make(profiles: profiles, initial: {'pixellnet.trial.subscription_url': trialOwn});
      await rig.importer.run();
      expect(profiles.urls, containsAll([trialOwn, subA]));
      expect(profiles.activeUrl, subA);
    });

    test('человек сам ввёл ключ в новом приложении → его выбор сохраняется, ключ моста добавляется рядом', () async {
      final profiles = FakeProfiles(existing: [userKey], active: userKey);
      final rig = await _Rig.make(profiles: profiles, initial: {'pixellnet.trial.subscription_url': trialOwn});
      await rig.importer.run();
      expect(profiles.urls, containsAll([userKey, subA]));
      expect(profiles.activeUrl, userKey);
    });

    test('профилей не было — активным становится активный профиль моста', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(
            bundleJson(
              profiles: [
                {'name': 'a', 'url': subA, 'active': false},
                {'name': 'b', 'url': subB, 'active': true},
              ],
            ),
          ),
        ],
      );
      final profiles = FakeProfiles();
      final rig = await _Rig.make(peer: peer, profiles: profiles);
      await rig.importer.run();
      expect(profiles.urls, containsAll([subA, subB]));
      expect(profiles.activeUrl, subB);
    });

    test('в пакете нет активного — активным становится первый', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(
            bundleJson(
              profiles: [
                {'name': 'a', 'url': subA, 'active': false},
                {'name': 'b', 'url': subB, 'active': false},
              ],
            ),
          ),
        ],
      );
      final profiles = FakeProfiles();
      final rig = await _Rig.make(peer: peer, profiles: profiles);
      await rig.importer.run();
      expect(profiles.activeUrl, subA);
    });

    test('дозагрузка из очереди: профиль моста добавляется позже и заменяет автоматический пробный, но не выбор человека', () async {
      // 1) сеть недоступна: профиль встал в очередь, у нового остался автоматический пробный
      final profiles = FakeProfiles(existing: [trialOwn], active: trialOwn, failing: {subA});
      final rig = await _Rig.make(profiles: profiles, initial: {'pixellnet.trial.subscription_url': trialOwn});
      await rig.importer.run();
      expect(profiles.activeUrl, trialOwn);
      expect(rig.flags.pending.map((p) => p.url), [subA]);
      // 2) сеть появилась
      profiles.failing.clear();
      expect(await rig.importer.retryPending(), 0);
      expect(profiles.activeUrl, subA, reason: 'автоматический пробный заменён профилем из моста');
      expect(rig.flags.pending, isEmpty);

      // то же, но человек успел выбрать свой ключ
      final profiles2 = FakeProfiles(existing: [userKey], active: userKey, failing: {subA});
      final rig2 = await _Rig.make(profiles: profiles2, initial: {'pixellnet.trial.subscription_url': trialOwn});
      await rig2.importer.run();
      profiles2.failing.clear();
      await rig2.importer.retryPending();
      expect(profiles2.urls, contains(subA));
      expect(profiles2.activeUrl, userKey);
    });

    test('дозагрузка: что не скачалось, остаётся в очереди', () async {
      final profiles = FakeProfiles(failing: {subA});
      final rig = await _Rig.make(profiles: profiles);
      await rig.importer.run();
      expect(await rig.importer.retryPending(), 1);
      expect(rig.flags.pending.map((p) => p.url), [subA]);
    });

    test('расписание дозагрузки: 15 с, 30 с, 1 мин… пока очередь не опустеет', () async {
      final profiles = FakeProfiles(failing: {subA});
      final rig = await _Rig.make(profiles: profiles);
      await rig.importer.run();
      final waits = <Duration>[];
      var round = 0;
      final runner = MigrationPendingRunner(
        importer: rig.importer,
        delay: (d) async {
          waits.add(d);
          round++;
          if (round == 3) profiles.failing.clear();
        },
      );
      expect(await runner.run(), 0);
      expect(waits, [const Duration(seconds: 15), const Duration(seconds: 30), const Duration(minutes: 1)]);
    });

    test('загрузка не уложилась в бюджет до ack: ссылка остаётся в очереди, перенос не зависает', () async {
      var t = DateTime(2026, 12, 6, 12);
      final profiles = FakeProfiles(onAdd: (_) => t = t.add(const Duration(seconds: 30)), failing: {subA});
      final rig = await _Rig.make(profiles: profiles, now: () => t, inlineBudget: const Duration(seconds: 20));
      final out = await rig.importer.run() as MigrationImported;
      expect(out.ackSent, isTrue);
      expect(rig.flags.pending, hasLength(1));
    });
  });

  group('журнал и события не содержат секретов', () {
    test('ни ссылок, ни install_id, ни hw_id в событиях', () async {
      final rig = await _Rig.make(
        peer: FakePeer(bundleReplies: [bundleOk(bundleJson(profiles: [{'name': 'x', 'url': evil, 'active': true}, {'name': 'y', 'url': subA, 'active': false}]))]),
        profiles: FakeProfiles(failing: {subA}),
      );
      await rig.importer.run();
      final text = eventsAsText(rig.events);
      for (final secret in [subA, evil, installIdValue, legacyHwValue, 'AbCdEf0123456789', 'steal']) {
        expect(text, isNot(contains(secret)), reason: secret);
      }
      expect(rig.events.map((e) => e.$1), containsAll(['migration.status', 'migration.applied']));
    });

    test('события отказов — только коды', () async {
      final rig = await _Rig.make(peer: FakePeer(bundleReplies: [bundleOk(bundleJson(package: 'com.evil.app'))]));
      await rig.importer.run();
      final text = eventsAsText(rig.events);
      expect(text, contains('bad_bridge'));
      expect(text, isNot(contains('com.evil.app')));
    });

    test('toString очереди не раскрывает ссылку и имя', () {
      const p = PendingProfile(url: subA, name: 'Секретное имя', active: true);
      expect(p.toString(), isNot(contains('pixellnet')));
      expect(p.toString(), isNot(contains('Секретное')));
    });
  });

  group('очередь и флаги', () {
    test('очередь переживает перезапуск (читается из хранилища)', () async {
      final rig = await _Rig.make(profiles: FakeProfiles(failing: {subA}));
      await rig.importer.run();
      final again = MigrationFlags(rig.prefs);
      expect(again.pending.map((p) => p.url), [subA]);
      expect(again.hasPending, isTrue);
    });

    test('пока в очереди есть перенесённая ссылка — это «профиль перенесён»: не через 10 минут, не через сутки (без окна)', () async {
      var t = DateTime(2026, 12, 6, 12);
      final rig = await _Rig.make(profiles: FakeProfiles(failing: {subA}), now: () => t);
      await rig.importer.run();
      expect(rig.flags.hasPending, isTrue);
      t = t.add(const Duration(days: 2));
      expect(rig.flags.hasPending, isTrue);
    });

    test('очередь разобрана — граница снимается', () async {
      final profiles = FakeProfiles(failing: {subA});
      final rig = await _Rig.make(profiles: profiles);
      await rig.importer.run();
      profiles.failing.clear();
      await rig.importer.retryPending();
      expect(rig.flags.hasPending, isFalse);
    });

    test('испорченная очередь читается как пустая, а не роняет запуск', () async {
      SharedPreferences.setMockInitialValues({MigrationKeys.pending: '{"not":"a list"'});
      final flags = MigrationFlags(await SharedPreferences.getInstance());
      expect(flags.pending, isEmpty);
    });
  });

  group('ревью безопасности: R-2, R-5, R-6, R-7', () {
    test('R-2: слишком глубокая вложенность отвергается ДО разбора, ничего не записано, ack не идёт', () async {
      final deep = '{"schema":1,"x":${'[' * 9}${']' * 9}}';
      final peer = FakePeer(bundleReplies: [bundleOk(deep)]);
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run() as MigrationFailed;
      expect(out.code, 'bad_json');
      expect(peer.calls, ['status', 'hello', 'get_bundle']);
      expect(rig.prefs.getString('pixellnet.install_id'), isNull);
      expect(rig.flags.done, isFalse);
    });

    test('R-2: гигантская вложенность не роняет приложение (Error тоже перехвачен, итог — отказ, не исключение)', () async {
      final deep = '[' * 150000 + ']' * 150000;
      final rig = await _Rig.make(peer: FakePeer(bundleReplies: [bundleOk(deep)]));
      expect(await rig.importer.run(), isA<MigrationFailed>());
    });

    test('R-5: активный профиль отброшен (чужой адрес) — другой профиль сам активным НЕ становится', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(
            bundleJson(
              profiles: [
                {'name': 'чужой активный', 'url': evil, 'active': true},
                {'name': 'наш', 'url': subA, 'active': false},
              ],
            ),
          ),
        ],
      );
      final profiles = FakeProfiles(existing: [trialOwn], active: trialOwn);
      final rig = await _Rig.make(peer: peer, profiles: profiles, initial: {'pixellnet.trial.subscription_url': trialOwn});
      await rig.importer.run();
      expect(profiles.urls, containsAll([trialOwn, subA]), reason: 'наш профиль перенесён');
      expect(profiles.activeUrl, trialOwn, reason: 'активным остался прежний: отброшенный активный ничего не назначает');
      expect(profiles.activated, isNot(contains(subA)));
    });

    test('R-5: в пакете активного не было вовсе — активным становится первый принятый (как раньше)', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(bundleJson(profiles: [{'name': 'a', 'url': subA, 'active': false}, {'name': 'b', 'url': subB, 'active': false}])),
        ],
      );
      final profiles = FakeProfiles();
      final rig = await _Rig.make(peer: peer, profiles: profiles);
      await rig.importer.run();
      expect(profiles.activeUrl, subA);
    });

    test('R-6: ссылка с перенаправлением на чужой адрес не качается, из очереди убрана, считается «не перенеслось»', () async {
      final profiles = FakeProfiles(blocked: {subA});
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(bundleJson(profiles: [{'name': 'a', 'url': subA, 'active': true}, {'name': 'b', 'url': subB, 'active': false}])),
        ],
      );
      final rig = await _Rig.make(peer: peer, profiles: profiles);
      final out = await rig.importer.run() as MigrationImported;
      expect(profiles.urls, [subB]);
      expect(out.imported, 1);
      expect(out.skippedOther, 1);
      expect(rig.flags.pending, isEmpty);
      expect(rig.flags.linkSubUrl, subB, reason: 'на сервер уходит не заблокированный адрес');
      expect(profiles.activeUrl, subB, reason: 'активный отброшен — другой сам не назначается; новый профиль занял место, прежнего не было');
      expect(peer.lastAckProfiles, 1);
      expect(eventsAsText(rig.events), isNot(contains('AbCdEf0123456789')));
    });

    test('R-6: при дозагрузке из очереди заблокированная ссылка убирается и считается', () async {
      final profiles = FakeProfiles(failing: {subA});
      final rig = await _Rig.make(profiles: profiles);
      await rig.importer.run();
      expect(rig.flags.pending, hasLength(1));
      profiles.failing.clear();
      profiles.blocked.add(subA);
      expect(await rig.importer.retryPending(), 0);
      expect(rig.flags.pending, isEmpty);
      expect(rig.flags.skippedOther, 1);
      expect(rig.flags.linkSubUrl, isNull);
      expect(profiles.urls, isEmpty);
    });

    test('R-7: значения настроек вне допустимых множеств и диапазонов не применяются', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(
            bundleJson(
              prefs: {
                'region': 'mars',
                'service-mode': 'proxy',
                'update_mode': 9,
                'update_check_hour': 99,
                'profile_refresh_mode': -1,
                'profile_refresh_hour': 25,
                'pixellnet.device.id_hash': 'not-hex',
                'pixellnet.trial.expires_at': 'вчера',
                'pixellnet.trial.id': '<script>',
                'pixellnet.referral.ref_code': 'a b',
                'pixellnet.referral.bonus_days': 999999999,
              },
            ),
          ),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      for (final k in [
        'region', 'service-mode', 'update_mode', 'update_check_hour', 'profile_refresh_mode', 'profile_refresh_hour',
        'pixellnet.device.id_hash', 'pixellnet.trial.expires_at', 'pixellnet.trial.id', 'pixellnet.referral.ref_code',
        'pixellnet.referral.bonus_days',
      ]) {
        expect(rig.prefs.containsKey(k), isFalse, reason: k);
      }
      expect(rig.events.map((e) => e.$1), contains('migration.pref_rejected'));
    });

    test('R-7: допустимые значения применяются (и profile_refresh_* — в белом списке моста)', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(
            bundleJson(
              prefs: {
                'region': 'ru',
                'service-mode': 'vpn',
                'update_mode': 2,
                'update_check_hour': 24,
                'profile_refresh_mode': 1,
                'profile_refresh_hour': 3,
                'pixellnet.device.id_hash': '9f9f5111f7b27a781f1f1ddde5ebc2dd2b796bfc7365c9c28b548e564176929f',
                'pixellnet.trial.expires_at': '2026-12-05T10:00:00.000Z',
                'pixellnet.trial.id': 't_123',
                'pixellnet.referral.ref_code': 'PXN-ABCD',
              },
            ),
          ),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      expect(rig.prefs.getString('region'), 'ru');
      expect(rig.prefs.getString('service-mode'), 'vpn');
      expect(rig.prefs.getInt('update_mode'), 2);
      expect(rig.prefs.getInt('profile_refresh_mode'), 1);
      expect(rig.prefs.getInt('profile_refresh_hour'), 3);
      expect(rig.prefs.getString('pixellnet.referral.ref_code'), 'PXN-ABCD');
    });

    test('R-8: «пробный не закончился» из пакета ничего не разблокирует — пробный период всё равно берётся у сервера', () async {
      // пакет без профилей, но с trial.expired=false и «срок завтра»: автоматический пробный по-прежнему идёт на сервер
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(bundleJson(profiles: [], prefs: {'pixellnet.trial.expired': false, 'pixellnet.trial.expires_at': '2099-01-01T00:00:00Z'})),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run() as MigrationImported;
      expect(out.imported, 0);
      expect(rig.profiles.urls, isEmpty, reason: 'профиль появляется только из ссылки или от сервера');
    });
  });

  group('раздельное подключение — как есть, сразу (решение владельца 06.12 по R-10)', () {
    test('include («только эти — через защиту») передаётся писателю как есть: режим и список', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(bundleJson(perApp: {'mode': 'include', 'include': ['org.telegram.messenger', 'com.whatsapp'], 'exclude': <String>[]})),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      expect(rig.perApp.applied, hasLength(1));
      expect(rig.perApp.applied.single.mode, 'include');
      expect(rig.perApp.applied.single.include, ['org.telegram.messenger', 'com.whatsapp']);
    });

    test('exclude передаётся как раньше', () async {
      final peer = FakePeer(
        bundleReplies: [
          bundleOk(bundleJson(perApp: {'mode': 'exclude', 'include': <String>[], 'exclude': ['ru.ozon.app.android']})),
        ],
      );
      final rig = await _Rig.make(peer: peer);
      await rig.importer.run();
      expect(rig.perApp.applied.single.mode, 'exclude');
      expect(rig.perApp.applied.single.exclude, ['ru.ozon.app.android']);
    });

    test('предел списка — ровно 1000 имён принимается', () async {
      final names = [for (var i = 0; i < 1000; i++) 'com.app.n$i'];
      final peer = FakePeer(bundleReplies: [bundleOk(bundleJson(perApp: {'mode': 'include', 'include': names, 'exclude': <String>[]}))]);
      final rig = await _Rig.make(peer: peer);
      expect(await rig.importer.run(), isA<MigrationImported>());
      expect(rig.perApp.applied.single.include, hasLength(1000));
    });

    Future<void> expectWholeBundleRejected(Object? perApp, {String label = ''}) async {
      final peer = FakePeer(bundleReplies: [bundleOk(bundleJson(perApp: perApp))]);
      final rig = await _Rig.make(peer: peer);
      final out = await rig.importer.run();
      expect(out, isA<MigrationFailed>(), reason: label);
      expect((out as MigrationFailed).code, 'bad_per_app', reason: label);
      expect(out.retryable, isFalse, reason: label);
      // пакет отвергнут ЦЕЛИКОМ: ни раздельного подключения, ни ключа, ни личности; ack мосту не уходит, мост работает как раньше
      expect(rig.perApp.applied, isEmpty, reason: label);
      expect(rig.profiles.urls, isEmpty, reason: label);
      expect(rig.prefs.getString('pixellnet.install_id'), isNull, reason: label);
      expect(rig.flags.done, isFalse, reason: label);
      expect(peer.calls, ['status', 'hello', 'get_bundle'], reason: label);
    }

    test('битый список отвергает весь пакет: имя не по формату', () => expectWholeBundleRejected({'mode': 'include', 'include': ['Ozon app'], 'exclude': <String>[]}, label: 'пробел'));
    test('битый список: имя из одного сегмента', () => expectWholeBundleRejected({'mode': 'exclude', 'include': <String>[], 'exclude': ['ozon']}, label: 'одно слово'));
    test('битый список: слишком длинное имя', () => expectWholeBundleRejected({'mode': 'exclude', 'include': <String>[], 'exclude': ['a.${'b' * 260}']}, label: '260 знаков'));
    test('битый список: элемент не строка', () => expectWholeBundleRejected({'mode': 'exclude', 'include': <Object>[5], 'exclude': <String>[]}, label: 'число'));
    test('битый список: 1001 имя', () => expectWholeBundleRejected({'mode': 'include', 'include': [for (var i = 0; i < 1001; i++) 'com.app.n$i'], 'exclude': <String>[]}, label: '1001'));
    test('битый список: список не массив', () => expectWholeBundleRejected({'mode': 'include', 'include': 'a.b', 'exclude': <String>[]}, label: 'строка'));
    test('битый режим', () => expectWholeBundleRejected({'mode': 'all', 'include': <String>[], 'exclude': <String>[]}, label: 'all'));
    test('per_app — не объект', () => expectWholeBundleRejected(['a.b'], label: 'массив'));
  });
}
