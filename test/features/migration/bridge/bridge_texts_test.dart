import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// T-027, шаг 3: решения владельца о словах экранов перехода (06.12).
///  - «Отвечает живой человек» (`ui.bridge.supportHuman`) — «нет»: нигде не показывать, ключа в переводах нет ни у одного языка;
///  - поддержка в этих экранах — бот `@pixellnet_bot`, а не `@pixellnet_support` (канал новостей);
///  - в строках экранов нет слов из словаря запретов (VPN, обход, блокировки…).
const _langs = ['ru', 'en', 'kk', 'ky', 'uk', 'be', 'az', 'hy', 'ka', 'tg', 'tk', 'uz'];

Map<String, dynamic> _bridge(String lang) {
  final raw = File('assets/translations/$lang.i18n.json').readAsStringSync();
  final json = jsonDecode(raw.startsWith('﻿') ? raw.substring(1) : raw) as Map<String, dynamic>;
  return (json['ui'] as Map<String, dynamic>)['bridge'] as Map<String, dynamic>;
}

String _read(String path) => File(path).readAsStringSync();

void main() {
  test('«Отвечает живой человек» удалена из переводов всех 12 языков', () {
    for (final lang in _langs) {
      expect(_bridge(lang).containsKey('supportHuman'), isFalse, reason: lang);
    }
  });

  test('и из кода: ключ нигде не используется, экран его не показывает', () {
    final dirs = [Directory('lib')];
    for (final d in dirs) {
      for (final f in d.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart') && !f.path.contains('.g.dart'))) {
        if (f.path.contains('${Platform.pathSeparator}gen${Platform.pathSeparator}')) continue;
        final text = f.readAsStringSync();
        // слово в комментарии с пояснением решения допустимо; обращения `b.supportHuman` и `.supportHuman` — нет
        expect(RegExp(r'\.supportHuman\b').hasMatch(text), isFalse, reason: f.path);
      }
    }
  });

  test('у всех 12 языков один и тот же набор ключей раздела ui.bridge', () {
    final ru = _bridge('ru').keys.toSet();
    for (final lang in _langs) {
      expect(_bridge(lang).keys.toSet(), ru, reason: lang);
    }
    expect(ru.length, greaterThanOrEqualTo(38));
  });

  test('поддержка на экранах моста — бот, а не канал новостей', () {
    final page = _read('lib/features/migration/bridge/bridge_offer_page.dart');
    expect(page.contains('Constants.supportBotUrl'), isTrue);
    expect(page.contains('pixellnet_support'), isFalse);
    expect(_read('lib/core/model/constants.dart'), contains('https://t.me/pixellnet_bot?start=support'));
  });

  test('в строках экранов моста нет запретных слов словаря (VPN, обход, блокировки, названия технологий)', () {
    final bad = RegExp(r'vpn|впн|обход|обойти|блокировк|прокси|proxy|туннел|vless|reality|xray|sing-box|hysteria|amnezia', caseSensitive: false);
    for (final lang in _langs) {
      _bridge(lang).forEach((k, v) {
        expect(bad.hasMatch('$v'), isFalse, reason: '$lang ui.bridge.$k: $v');
      });
    }
  });
}
