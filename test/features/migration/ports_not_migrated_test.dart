// T-027, шаг 4 (находка шага 7 от 07.12; план переезда §2.2 п. 1 слой 3 и §3.6): сохранённые порты моста новое приложение не принимает.
// У нового свои порты (`CorePorts.app`); число из настроек моста вернуло бы его на порты моста — то самое, ради чего порты разводили.
// Здесь — список и белый список без генерации кода (быстрые ворота). Что `ConfigOptions` не знает ключа порта вне списка и что значения по
// умолчанию берутся из набора — `test/core/preferences/core_ports_test.dart`. Сквозной случай через `MigrationImporter` — в
// `migration_importer_test.dart` («ни один порт прежнего приложения не переносится»).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/migration/migration_bundle.dart';

const _portKeys = ['grpc_port', 'mixed-port', 'tproxy-port', 'redirect-port', 'direct-port', 'clash-api-port'];

void main() {
  test('все ключи портов — в списке «не переносить» (§3.6)', () {
    for (final k in _portKeys) {
      expect(MigrationPrefs.never, contains(k), reason: k);
    }
  });

  test('белый список не принимает ключ порта ни с прежним значением, ни с чужим, ни строкой', () {
    for (final k in _portKeys) {
      for (final v in <Object>[12334, 12335, 12336, 12337, 16756, 17078, 17079, 12344, 17088, 0, '12334', true]) {
        expect(MigrationPrefs.accepts(k, v), isFalse, reason: '$k = $v');
      }
    }
  });

  test('в белом списке нет ключа, в имени которого есть «port»', () {
    final bad = MigrationPrefs.whitelist.where((s) => s.key.toLowerCase().contains('port')).map((s) => s.key).toList();
    expect(bad, isEmpty, reason: 'порт попал в белый список: $bad');
  });

  test('эталон test/fixtures/migration/prefs_whitelist.json (его читает и Kotlin) тоже держит все порты в «never»', () {
    final json = jsonDecode(File('test/fixtures/migration/prefs_whitelist.json').readAsStringSync()) as Map<String, dynamic>;
    final never = (json['never'] as List).cast<String>();
    for (final k in _portKeys) {
      expect(never, contains(k), reason: k);
    }
    final allowed = (json['keys'] as List).map((e) => (e as Map)['key'] as String);
    expect(allowed.where((k) => _portKeys.contains(k)), isEmpty);
  });
}
