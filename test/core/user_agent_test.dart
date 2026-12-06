// T-027, шаг 4 (согласование с сервером): User-Agent нового приложения ОБЯЗАН остаться `Pixellnet/<версия> (...)`.
// По этой подписи nginx (регулярка регистрозависима) отдаёт людям подписку с AmneziaWG. Не `PXLLNET/…`, не `Pxllnet/…`.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/model/app_info_entity.dart';
import 'package:hiddify/core/model/environment.dart';

AppInfoEntity _info({String name = 'PXLLNET', String version = '0.1.107', String os = 'android'}) => AppInfoEntity(
  name: name,
  version: version,
  buildNumber: '1',
  release: Release.general,
  operatingSystem: os,
  operatingSystemVersion: '14',
  environment: Environment.prod,
);

void main() {
  test('формат: Pixellnet/<версия> (<система>) like ClashMeta v2ray sing-box', () {
    expect(_info().userAgent, 'Pixellnet/0.1.107 (android) like ClashMeta v2ray sing-box');
    expect(_info(os: 'windows', version: '0.1.102').userAgent, 'Pixellnet/0.1.102 (windows) like ClashMeta v2ray sing-box');
  });

  test('подпись не зависит от имени приложения: имя на значке PXLLNET её не меняет', () {
    for (final name in ['PXLLNET', 'PIXELLNET', 'Pxllnet', 'pixellnet', 'Hiddify']) {
      expect(_info(name: name).userAgent, startsWith('Pixellnet/'), reason: name);
    }
  });

  test('регистр сохранён — по ней смотрит регистрозависимая регулярка nginx', () {
    final ua = _info().userAgent;
    expect(RegExp(r'^Pixellnet/\d+\.\d+\.\d+ ').hasMatch(ua), isTrue);
    expect(RegExp(r'^PXLLNET/|^Pxllnet/|^pixellnet/|^PIXELLNET/').hasMatch(ua), isFalse);
    expect(AppInfoEntity.userAgentPrefix, 'Pixellnet/');
  });

  test('в коде приложения нет другой подписи вида `PXLLNET/` или `Pxllnet/` (строка User-Agent строится только здесь)', () {
    final bad = RegExp("[\"']\\s*(PXLLNET|Pxllnet|pxllnet|PxllNet)/");
    final hits = <String>[];
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      final p = f.path.replaceAll(r'\', '/');
      if (!p.endsWith('.dart') || p.contains('lib/gen/') || p.contains('/generated/')) continue;
      final text = f.readAsStringSync();
      if (bad.hasMatch(text)) hits.add(p);
    }
    expect(hits, isEmpty, reason: 'User-Agent вида PXLLNET/… ломает выдачу AmneziaWG: $hits');
  });
}
