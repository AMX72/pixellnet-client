import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/migration/migration_contract.dart';

/// T-027, шаг 2: договор передачи ключа (docs/kontrakt-perenosa.md), сторона Dart.
/// Те же эталонные файлы читает Kotlin (android/contract-tests): круговая проверка «Kotlin ↔ Dart» —
/// обе стороны обязаны дать каноническую запись байт в байт, как у независимого генератора.
const _dir = 'test/fixtures/migration';

String _read(String path) => File('$_dir/$path').readAsStringSync(encoding: utf8);

List<String> _names(String sub) =>
    Directory('$_dir/$sub').listSync().whereType<File>().map((f) => f.uri.pathSegments.last).where((n) => n.endsWith('.json')).toList()..sort();

void main() {
  group('valid: разбор и каноническая запись', () {
    final names = _names('valid');

    test('эталонов достаточно', () {
      expect(names.length, greaterThanOrEqualTo(19));
      expect(_names('canonical'), names);
    });

    for (final n in names) {
      test('valid/$n: разобрался, каноническая запись = эталону байт в байт, повторный разбор не меняет её', () {
        final bundle = MigrationBundle.parse(_read('valid/$n'));
        final canonical = _read('canonical/$n');
        expect(bundle.toJsonString(), canonical);
        final again = MigrationBundle.parse(canonical);
        expect(again.toJsonString(), canonical);
        expect(again, bundle);
        expect(again.hashCode, bundle.hashCode);
      });
    }

    test('full: поля разобраны, лишние поля проигнорированы', () {
      final b = MigrationBundle.parse(_read('valid/full.json'), expectedBridgePackage: 'com.pixellnet.vpn');
      expect(b.schema, 1);
      expect(b.bridge.package, 'com.pixellnet.vpn');
      expect(b.bridge.version, '0.1.106');
      expect(b.profiles.length, 2);
      expect(b.profiles[0].name, 'PIXELLNET · Тюмень');
      expect(b.profiles[0].url, 'https://pixellnet.com/sub/AbCdEf0123456789');
      expect(b.profiles[0].active, isTrue);
      expect(b.profiles[1].name, 'Резерв "B" \\ / A&B <c> \'d\'');
      expect(b.profiles[1].active, isFalse);
      expect(b.identity.installId, '3f2b8a52-6c1d-4e0f-9a77-5b1d2c3e4f60');
      expect(b.identity.hwId, '4d853cd5e7d688e75b3dca9abc2fa52ac8bafb750b6d4dc01b78e2e7bb335f8f');
      expect(b.perApp!.mode, 'exclude');
      expect(b.perApp!.include, ['org.telegram.messenger']);
      expect(b.perApp!.exclude, ['ru.ozon.app.android', 'ru.sberbankmobile', 'com.idamob.tinkoff.android']);
      expect(b.skippedLocalProfiles, 1);
      expect(b.hasContent, isTrue);
      expect(b.prefs['update_mode'], 1);
      expect(b.prefs['pixellnet.referral.cached_at'], 1764400000000);
      expect(b.prefs['pixellnet.welcome.shown'], true);
    });

    test('пустой пакет: данных переносить нет', () {
      final b = MigrationBundle.parse(_read('valid/minimal.json'));
      expect(b.hasContent, isFalse);
      expect(b.prefs, isEmpty);
      expect(b.perApp, isNull);
      expect(b.skippedLocalProfiles, 0);
      expect(b.identity.installId, isNull);
      expect(b.identity.hwId, isNull);
    });

    test('только install_id, без профилей — переносить есть что', () {
      final b = MigrationBundle.parse(_read('valid/identity-no-hw-id-no-profiles.json'));
      expect(b.hasContent, isTrue);
    });

    test('граница длины: ровно 200000 знаков можно, 200001 — слишком большой', () {
      final base = _read('canonical/minimal.json');
      final pad = ' ' * (MigrationLimits.maxBundleChars - base.length);
      expect(MigrationBundle.parse(base + pad).profiles, isEmpty);
      expect(() => MigrationBundle.parse('$base$pad '), throwsA(isA<MigrationBundleException>().having((e) => e.code, 'code', 'too_large')));
    });

    test('ожидаемый пакет моста: совпал — можно, не совпал — bad_bridge', () {
      final text = _read('valid/bridge-beta-pair.json');
      expect(MigrationBundle.parse(text, expectedBridgePackage: 'com.pixellnet.vpn.mig').bridge.package, 'com.pixellnet.vpn.mig');
      expect(
        () => MigrationBundle.parse(text, expectedBridgePackage: 'com.pixellnet.vpn'),
        throwsA(isA<MigrationBundleException>().having((e) => e.code, 'code', 'bad_bridge')),
      );
    });
  });

  group('invalid: каждый случай даёт ровно свой код', () {
    final names = _names('invalid');

    test('набор отказов достаточно широк и покрывает все коды разбора (кроме too_large — он проверяется отдельно)', () {
      expect(names.length, greaterThanOrEqualTo(120));
      final codes = names.map((n) => n.split('--').first).toSet();
      for (final c in codes) {
        expect(MigrationErrors.bundle, contains(c), reason: 'неизвестный код в имени файла: $c');
      }
      for (final c in MigrationErrors.bundle.difference({MigrationErrors.tooLarge})) {
        expect(codes, contains(c), reason: 'нет ни одного отказного эталона для $c');
      }
    });

    for (final n in names) {
      final code = n.split('--').first;
      test('invalid/$n → $code', () {
        final text = _read('invalid/$n');
        try {
          MigrationBundle.parse(text);
          fail('разбор принял то, что должен был отвергнуть');
        } on MigrationBundleException catch (e) {
          expect(e.code, code);
          // в тексте ошибки — только код и путь поля, значений нет
          final s = e.toString();
          expect(s.contains('http'), isFalse);
          expect(s.contains('3f2b8a52'), isFalse);
          expect(s.contains('4d853cd5'), isFalse);
        }
      });
    }

    test('слишком большой пакет', () {
      final huge = '{"schema":1,"x":"${'a' * MigrationLimits.maxBundleChars}"}';
      expect(() => MigrationBundle.parse(huge), throwsA(isA<MigrationBundleException>().having((e) => e.code, 'code', 'too_large')));
    });

    test('BOM в начале — bad_json (Gson его молча съел бы, Dart нет — договор требует одинаково)', () {
      expect(
        () => MigrationBundle.parse('﻿${_read('valid/minimal.json')}'),
        throwsA(isA<MigrationBundleException>().having((e) => e.code, 'code', 'bad_json')),
      );
    });
  });

  group('канонический писатель', () {
    test('экранирование', () {
      expect(canonicalJson('a"b\\c/d'), r'"a\"b\\c/d"');
      expect(canonicalJson('\b\f\n\r\t'), r'"\b\f\n\r\t"');
      expect(canonicalJson('\u0000\u0001\u001f'), r'"\u0000\u0001\u001f"');
      expect(canonicalJson('\u007f é🔑'), '"\u007f é🔑"'); // не экранируются
      expect(canonicalJson('<>&\''), '"<>&\'"');
    });

    test('значения и порядок', () {
      expect(canonicalJson({'b': [1, -2, true, false, null, 'x'], 'a': {}}), '{"b":[1,-2,true,false,null,"x"],"a":{}}');
      expect(() => canonicalJson(1.5), throwsArgumentError);
    });
  });

  group('белый список настроек', () {
    test('совпадает с эталоном, общим с Kotlin', () {
      final spec = jsonDecode(_read('prefs_whitelist.json')) as Map<String, dynamic>;
      final wire = {
        MigrationPrefType.string: 'string',
        MigrationPrefType.integer: 'int',
        MigrationPrefType.boolean: 'bool',
        MigrationPrefType.httpsUrl: 'https_url',
      };
      final fromCode = [for (final s in MigrationPrefs.whitelist) {'key': s.key, 'type': wire[s.type]}];
      expect(fromCode, spec['keys']);
      expect(MigrationPrefs.never, spec['never']);
      expect(MigrationPrefs.neverPrefixes, spec['never_prefixes']);
    });

    test('то, что не переносим, в белом списке не стоит', () {
      final keys = MigrationPrefs.whitelist.map((s) => s.key).toSet();
      for (final k in MigrationPrefs.never) {
        expect(keys, isNot(contains(k)), reason: k);
        expect(MigrationPrefs.accepts(k, 'x'), isFalse);
        expect(MigrationPrefs.accepts(k, 1), isFalse);
        expect(MigrationPrefs.accepts(k, true), isFalse);
      }
      expect(MigrationPrefs.accepts('bg_guard_miui_shown', true), isFalse);
      expect(MigrationPrefs.accepts('bg_guard_asked_count', 1), isFalse);
    });

    test('install_id и debug_mode из prefs не применяются, пути и порты — тоже', () {
      final b = MigrationBundle.parse(_read('valid/full.json'));
      expect(b.prefs.containsKey('debug_mode'), isTrue); // разбор принимает
      final allowed = b.allowedPrefs();
      expect(allowed.containsKey('debug_mode'), isFalse);
      expect(allowed.containsKey('mixed-port'), isFalse);
      expect(allowed.containsKey('pixellnet.install_id'), isFalse);
      expect(allowed.length, MigrationPrefs.whitelist.length);
      expect(allowed.keys.toSet(), MigrationPrefs.whitelist.map((s) => s.key).toSet());
    });

    test('тип не тот или ссылка не https — значение не применяется', () {
      expect(MigrationPrefs.accepts('update_mode', '1'), isFalse);
      expect(MigrationPrefs.accepts('update_mode', 1), isTrue);
      expect(MigrationPrefs.accepts('region', 1), isFalse);
      expect(MigrationPrefs.accepts('pixellnet.welcome.shown', 1), isFalse);
      expect(MigrationPrefs.accepts('pixellnet.welcome.shown', true), isTrue);
      expect(MigrationPrefs.accepts('pixellnet.trial.subscription_url', 'http://pixellnet.com/sub/x'), isFalse);
      expect(MigrationPrefs.accepts('pixellnet.trial.subscription_url', 'https://pixellnet.com/sub/x'), isTrue);
      expect(MigrationPrefs.accepts('pixellnet.trial.subscription_url', 1), isFalse);
    });
  });

  group('hw_id', () {
    test('та же формула, что у TrialService: SHA-256 (hex) от ANDROID_ID — эталон общий с Kotlin', () {
      expect(MigrationHwId.fromAndroidId('9774d56d682e549c'), '4d853cd5e7d688e75b3dca9abc2fa52ac8bafb750b6d4dc01b78e2e7bb335f8f');
      expect(MigrationHwId.fromAndroidId('9774d56d682e549c'), matches(MigrationRules.hwId));
    });

    test('пустой, из пробелов, отсутствующий — null; непустой не обрезается', () {
      expect(MigrationHwId.fromAndroidId(null), isNull);
      expect(MigrationHwId.fromAndroidId(''), isNull);
      expect(MigrationHwId.fromAndroidId('  \t'), isNull);
      // sha256(" abc ") — с пробелами, как в TrialService (он проверяет trim() только на «пусто»)
      expect(MigrationHwId.fromAndroidId(' abc '), '3eaf1941003943dfaa935adecffcaaa217e290def6fb0181141ced6c9daabaad');
      expect(MigrationHwId.fromAndroidId('abc'), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
    });
  });

  group('без секретов в тексте', () {
    test('toString пакета, профиля, подлинности не содержит ссылок и идентификаторов', () {
      final b = MigrationBundle.parse(_read('valid/full.json'));
      final all = '$b ${b.profiles.first} ${b.identity}';
      expect(all.contains('https'), isFalse);
      expect(all.contains('pixellnet.com'), isFalse);
      expect(all.contains('3f2b8a52'), isFalse);
      expect(all.contains('4d853cd5'), isFalse);
      expect(all.contains('Тюмень'), isFalse);
      expect(all.contains('AbCdEf'), isFalse);
    });
  });
}
