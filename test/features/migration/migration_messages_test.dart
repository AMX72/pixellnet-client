import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/migration/migration_contract.dart';
import 'package:hiddify/features/migration/migration_messages.dart';

/// T-027, шаг 2: запросы и ответы (docs/kontrakt-perenosa.md, раздел 4), сторона Dart.
/// Сценарии — `messages_v1.json`; Kotlin (MigrationDispatcher) выдаёт ровно эти ответы, Dart обязан ровно их разобрать.
const _dir = 'test/fixtures/migration';

String _read(String path) => File('$_dir/$path').readAsStringSync(encoding: utf8);

Matcher _code(String code) => throwsA(isA<MigrationException>().having((e) => e.code, 'code', code));

void main() {
  final spec = jsonDecode(_read('messages_v1.json')) as Map<String, dynamic>;
  final scenarios = (spec['scenarios'] as List).cast<Map<String, dynamic>>();

  test('имена и версии договора', () {
    expect(MigrationContract.proto, 1);
    expect(MigrationContract.schema, 1);
    expect(MigrationContract.authorityFor('com.pixellnet.vpn'), 'com.pixellnet.vpn.migration');
    expect(MigrationContract.authorityFor('com.pixellnet.vpn.mig'), 'com.pixellnet.vpn.mig.migration');
    expect({MigrationContract.methodHello, MigrationContract.methodGetBundle, MigrationContract.methodAck}, {'hello', 'get_bundle', 'ack'});
  });

  group('сценарии messages_v1.json', () {
    test('сценариев достаточно', () => expect(scenarios.length, greaterThanOrEqualTo(30)));

    for (final s in scenarios) {
      final name = s['name'] as String;
      final method = s['method'] as String;
      final extras = (s['extras'] as Map).cast<String, Object?>();
      final reply = (s['reply'] as Map).cast<String, Object?>();
      final ok = reply['ok'] == true;

      test('$method: $name', () {
        // 1. Что отвечает мост — то Dart обязан разобрать так же.
        if (method == MigrationContract.methodHello) {
          if (extras['proto'] == 1) expect(MigrationHello.request(), extras);
          if (ok) {
            final h = MigrationHello.fromReply(reply);
            expect(h.proto, 1);
            expect(h.schema, 1);
            expect(h.bridgeVersion, spec['bridge_version']);
            expect(h.hasBundle, reply['has_bundle']);
            expect(h.migrated, reply['migrated']);
          } else {
            expect(() => MigrationHello.fromReply(reply), _code(reply['error'] as String));
          }
        } else if (method == MigrationContract.methodGetBundle) {
          if (ok) {
            final json = MigrationGetBundle.jsonFromReply(reply.map((k, v) => MapEntry(k, v is String && v.startsWith('@canonical/') ? _read('canonical/${v.substring(11)}.json') : v)));
            final expected = _read('canonical/${(reply['json'] as String).substring(11)}.json');
            expect(json, expected);
            expect(MigrationBundle.parse(json).toJsonString(), expected);
          } else {
            expect(() => MigrationGetBundle.jsonFromReply(reply), _code(reply['error'] as String));
          }
        } else if (method == MigrationContract.methodAck) {
          final imported = extras['imported_profiles'];
          final version = extras['new_version'];
          if (imported is int && version is String) {
            // 2. Запрос Dart совпадает с тем, что мост считает верным; неверное Dart не отправит вовсе.
            if (ok) {
              expect(MigrationAck.request(importedProfiles: imported, newVersion: version), extras);
            } else {
              expect(() => MigrationAck.request(importedProfiles: imported, newVersion: version), throwsArgumentError);
            }
          }
          if (ok) {
            final a = MigrationAck.fromReply(reply);
            expect(a.migrated, isTrue);
            expect(a.coreStopped, reply['core_stopped']);
          } else {
            expect(() => MigrationAck.fromReply(reply), _code(reply['error'] as String));
          }
        } else {
          // неизвестный метод: мост отвечает bad_method, Dart такого метода не вызывает
          expect(reply['error'], 'bad_method');
        }
      });
    }
  });

  group('MigrationReply.unwrap — строго', () {
    test('не словарь, нет ok, ok не булево, ok:false без кода — bad_reply', () {
      for (final raw in <Object?>[null, 'ok', 1, [], <String, Object?>{}, {'ok': 1}, {'ok': 'true'}, {'ok': false}, {'ok': false, 'error': 5}]) {
        expect(() => MigrationReply.unwrap(raw), _code('bad_reply'), reason: '$raw');
      }
    });

    test('код ответа — только строчные буквы, цифры и «_»; иначе bad_reply', () {
      expect(() => MigrationReply.unwrap({'ok': false, 'error': 'Bad Code!'}), _code('bad_reply'));
      expect(() => MigrationReply.unwrap({'ok': false, 'error': ''}), _code('bad_reply'));
      expect(() => MigrationReply.unwrap({'ok': false, 'error': 'a' * 41}), _code('bad_reply'));
      expect(() => MigrationReply.unwrap({'ok': false, 'error': 'rate_limited'}), _code('rate_limited')); // новый код моста проходит как есть
    });

    test('ok:true — словарь как есть', () {
      expect(MigrationReply.unwrap({'ok': true, 'x': 1}), {'ok': true, 'x': 1});
    });
  });

  group('hello — типы и совместимость', () {
    Map<String, Object?> good() => {'ok': true, 'proto': 1, 'schema': 1, 'bridge_version': '0.1.106', 'has_bundle': true, 'migrated': false};

    test('верный ответ', () {
      final h = MigrationHello.fromReply(good());
      expect((h.proto, h.schema, h.bridgeVersion, h.hasBundle, h.migrated), (1, 1, '0.1.106', true, false));
    });

    test('чужой тип поля — bad_reply', () {
      for (final k in ['proto', 'schema', 'bridge_version', 'has_bundle', 'migrated']) {
        final m = good()..[k] = k == 'bridge_version' ? 5 : (k == 'has_bundle' || k == 'migrated' ? 1 : '1');
        expect(() => MigrationHello.fromReply(m), _code('bad_reply'), reason: k);
        final missing = good()..remove(k);
        expect(() => MigrationHello.fromReply(missing), _code('bad_reply'), reason: 'нет $k');
      }
    });

    test('версия моста с пробелом — bad_reply', () {
      expect(() => MigrationHello.fromReply(good()..['bridge_version'] = '0.1 106'), _code('bad_reply'));
    });

    test('чужая версия вызовов — proto_mismatch; чужая схема пакета — unsupported_schema', () {
      expect(() => MigrationHello.fromReply(good()..['proto'] = 2), _code('proto_mismatch'));
      expect(() => MigrationHello.fromReply(good()..['proto'] = 0), _code('proto_mismatch'));
      expect(() => MigrationHello.fromReply(good()..['schema'] = 2), _code('unsupported_schema'));
    });
  });

  group('get_bundle и ack — типы', () {
    test('json: не строка или пусто — bad_reply', () {
      expect(() => MigrationGetBundle.jsonFromReply({'ok': true, 'json': 5}), _code('bad_reply'));
      expect(() => MigrationGetBundle.jsonFromReply({'ok': true}), _code('bad_reply'));
      expect(() => MigrationGetBundle.jsonFromReply({'ok': true, 'json': ''}), _code('bad_reply'));
    });

    test('ack: migrated=false или чужие типы — bad_reply', () {
      expect(() => MigrationAck.fromReply({'ok': true, 'migrated': false, 'core_stopped': true}), _code('bad_reply'));
      expect(() => MigrationAck.fromReply({'ok': true, 'migrated': true, 'core_stopped': 'yes'}), _code('bad_reply'));
      expect(() => MigrationAck.fromReply({'ok': true, 'migrated': true}), _code('bad_reply'));
    });

    test('ack: запрос проверяет пределы', () {
      expect(() => MigrationAck.request(importedProfiles: -1, newVersion: '0.1.107'), throwsArgumentError);
      expect(() => MigrationAck.request(importedProfiles: 21, newVersion: '0.1.107'), throwsArgumentError);
      expect(() => MigrationAck.request(importedProfiles: 0, newVersion: ''), throwsArgumentError);
      expect(MigrationAck.request(importedProfiles: 20, newVersion: '0.1.107'), {'imported_profiles': 20, 'new_version': '0.1.107'});
    });
  });

  group('PeerStatus — мост с чужой подписью отвергается (сторона Dart)', () {
    PeerStatus status(String s) => PeerStatus.fromReply({'ok': true, 'state': s, 'bridge_version': '0.1.106'});

    test('доверенный — пропускает', () {
      final p = status('trusted');
      expect(p.isTrusted, isTrue);
      expect(p.bridgeVersion, '0.1.106');
      p.requireTrusted();
    });

    test('чужая подпись, чужой владелец провайдера — peer_untrusted', () {
      expect(status('untrusted').isTrusted, isFalse);
      expect(() => status('untrusted').requireTrusted(), _code('peer_untrusted'));
    });

    test('моста нет — peer_not_installed; мост без провайдера (0.1.105 и ниже) — peer_too_old', () {
      expect(() => status('not_installed').requireTrusted(), _code('peer_not_installed'));
      expect(() => status('no_provider').requireTrusted(), _code('peer_too_old'));
    });

    test('незнакомое состояние — недоверие (закрыто по умолчанию)', () {
      for (final s in ['', 'TRUSTED', 'trusted ', 'yes', 'ok', 'true']) {
        expect(status(s).isTrusted, isFalse, reason: '"$s"');
        expect(() => status(s).requireTrusted(), _code('peer_untrusted'), reason: '"$s"');
      }
      expect(PeerStatus.fromReply({'ok': true}).isTrusted, isFalse);
      expect(PeerStatus.fromReply({'ok': true, 'state': 5}).isTrusted, isFalse);
    });

    test('ответ Kotlin с ошибкой — исключение с её кодом, а не «доверенный»', () {
      expect(() => PeerStatus.fromReply({'ok': false, 'error': 'peer_untrusted'}), _code('peer_untrusted'));
      expect(() => PeerStatus.fromReply(null), _code('bad_reply'));
    });

    test('версия моста неразумного вида отбрасывается', () {
      expect(PeerStatus.fromReply({'ok': true, 'state': 'trusted', 'bridge_version': 'x y'}).bridgeVersion, isNull);
      expect(PeerStatus.fromReply({'ok': true, 'state': 'trusted', 'bridge_version': 5}).bridgeVersion, isNull);
    });
  });
}
