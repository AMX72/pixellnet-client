// A-4 (выпуск 0.1.107, решение владельца 15.12.2026: «Только наши ключи»): что экран приветствия, «Вставить ключ» и Ctrl+V
// считают нашим ключом, когда берут текст из буфера обмена.
//
// Находка теста β 15.12 (POCO): «У меня уже есть ключ» брал из буфера ЛЮБУЮ ссылку `http(s)://` и сразу грузил её →
// «Не удалось добавить профиль: тайм-аут». Здесь — чистое правило (`OwnKey`), без Flutter и без сети; экраны — в
// `welcome_have_key_test.dart` / `welcome_and_old_card_test.dart`.
//
// ignore_for_file: depend_on_referenced_packages
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/utils/own_key.dart';

/// Исходник без строк-комментариев (для проверок «по тексту»).
String _code(String path) =>
    File(path).readAsStringSync().replaceAll('\r\n', '\n').split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');

void main() {
  group('наши ключи: распознаются и подставляются', () {
    test('ссылка подписки: три наших хоста, путь /sub/<токен>', () {
      for (final host in ['pixellnet.com', 'www.pixellnet.com', 'download.pixellnet.com']) {
        expect(OwnKey.isOwn('https://$host/sub/AbCdEf0123456789'), isTrue, reason: host);
      }
    });

    test('ссылка подписки: хвосты, которые бывают у настоящих ссылок', () {
      expect(OwnKey.isOwn('https://pixellnet.com/sub/TOKEN/sing-box'), isTrue, reason: 'формат в конце пути');
      expect(OwnKey.isOwn('https://pixellnet.com/sub/TOKEN?name=Мой'), isTrue, reason: 'имя в запросе');
      expect(OwnKey.isOwn('https://pixellnet.com/sub/TOKEN#PIXELLNET'), isTrue, reason: 'имя после #');
      expect(OwnKey.isOwn('https://pixellnet.com:443/sub/TOKEN'), isTrue, reason: 'порт 443 назван явно');
      expect(OwnKey.isOwn('HTTPS://PixellNet.COM/sub/TOKEN'), isTrue, reason: 'схема и хост без учёта регистра');
    });

    test('код PXN-XXXX-XXXX (прежнее правило экрана, без изменений)', () {
      for (final code in ['PXN-ABCD-1234', 'PXN_ABCD_1234', 'pxn-abcd-1234', 'PXN-ABCDEF-123456', 'PXN-A1B2-C3D4']) {
        expect(OwnKey.isOwn(code), isTrue, reason: code);
      }
    });

    test('схемы приложения: pixellnet://, pxllnet://, hiddify://', () {
      expect(OwnKey.isOwn('pixellnet://import?url=https%3A%2F%2Fpixellnet.com%2Fsub%2FTOKEN&name=Test'), isTrue);
      expect(OwnKey.isOwn('pxllnet://import?url=https%3A%2F%2Fpixellnet.com%2Fsub%2FTOKEN'), isTrue);
      expect(OwnKey.isOwn('pxllnet://import/https://pixellnet.com/sub/TOKEN#Test'), isTrue);
      expect(OwnKey.isOwn('hiddify://import/https://pixellnet.com/sub/TOKEN#Test'), isTrue);
      expect(OwnKey.isOwn('PIXELLNET://import?url=x'), isTrue, reason: 'регистр схемы не важен');
    });

    test('ссылки на узел: vless, vmess, trojan, ss, hy2, hysteria2, tuic', () {
      const links = {
        'vless': 'vless://11111111-2222-3333-4444-555555555555@example.org:443?type=tcp&security=reality#Узел 1',
        'vmess': 'vmess://eyJhZGQiOiJleGFtcGxlLm9yZyIsInBvcnQiOiI0NDMifQ==',
        'trojan': 'trojan://password@example.org:443?sni=example.org#t',
        'ss': 'ss://YWVzLTI1Ni1nY206cGFzcw@example.org:8388#s',
        'hy2': 'hy2://password@example.org:443?sni=example.org#h',
        'hysteria2': 'hysteria2://password@example.org:443#h',
        'tuic': 'tuic://uuid:password@example.org:443?congestion_control=bbr#t',
      };
      for (final e in links.entries) {
        expect(OwnKey.isOwn(e.value), isTrue, reason: e.key);
      }
      expect(OwnKey.isOwn('VLESS://x@y:1'), isTrue, reason: 'регистр схемы не важен');
    });

    test('подставляется текст без пробелов и переводов строки по краям', () {
      expect(OwnKey.pick('  https://pixellnet.com/sub/TOKEN\r\n'), 'https://pixellnet.com/sub/TOKEN');
      expect(OwnKey.pick('\nPXN-ABCD-1234 '), 'PXN-ABCD-1234');
      expect(OwnKey.pick('vless://a@b:1#x'), 'vless://a@b:1#x');
    });
  });

  group('не наши ключи: подсказки нет, подставлять нечего', () {
    test('посторонняя https-ссылка — это и было дефектом теста β (POCO)', () {
      for (final url in [
        'https://example.com/',
        'https://example.com/sub/TOKEN',
        'https://www.google.com/search?q=pixellnet.com/sub/x',
        'https://t.me/pixellnet_bot',
        'https://github.com/AMX72/pixellnet-client/releases/latest',
        'https://sub.provider.example/api/v1/client/subscribe?token=abc',
      ]) {
        expect(OwnKey.isOwn(url), isFalse, reason: url);
        expect(OwnKey.pick(url), isNull, reason: url);
      }
    });

    test('посторонняя http-ссылка и ссылка нашего хоста по http', () {
      expect(OwnKey.isOwn('http://example.com/'), isFalse);
      expect(OwnKey.isOwn('http://pixellnet.com/sub/TOKEN'), isFalse, reason: 'ключ по голому http не принимаем');
    });

    test('чужой адрес, похожий на наш', () {
      for (final url in [
        'https://pixellnet.com.evil.io/sub/TOKEN', // наш хост — лишь начало чужого
        'https://evil-pixellnet.com/sub/TOKEN',
        'https://sub.pixellnet.com/sub/TOKEN', // поддомен «на глаз»
        'https://pixellnet.com@evil.io/sub/TOKEN', // наш хост в «логине»
        'https://user:pw@pixellnet.com/sub/TOKEN',
        'https://evil.io/sub/TOKEN?u=https://pixellnet.com/sub/TOKEN',
        'https://evil.io/sub/TOKEN#pixellnet.com',
        'https://pixellnet.com:8443/sub/TOKEN',
        'https://pixellnet.com:80/sub/TOKEN',
        'https://pixellnet.ru/sub/TOKEN',
        'https://pіxellnet.com/sub/TOKEN', // кириллическая «і»
      ]) {
        expect(OwnKey.isOwn(url), isFalse, reason: url);
      }
    });

    test('наш хост, но не подписка', () {
      for (final url in [
        'https://pixellnet.com',
        'https://pixellnet.com/',
        'https://pixellnet.com/sub',
        'https://pixellnet.com/sub/',
        'https://pixellnet.com/subscribe/TOKEN',
        'https://pixellnet.com/api/trial/status',
        'https://pixellnet.com/dashboard/',
        'https://download.pixellnet.com/latest.apk',
      ]) {
        expect(OwnKey.isOwn(url), isFalse, reason: url);
      }
    });

    test('в ссылке подписки есть пробел или перевод строки — это не один адрес', () {
      expect(OwnKey.isOwn('https://pixellnet.com/sub/TOKEN и ещё слова'), isFalse);
      expect(OwnKey.isOwn('https://pixellnet.com/sub/TOKEN\nhttps://example.com/'), isFalse);
      expect(OwnKey.isOwn('https://pixellnet.com/sub/TO KEN'), isFalse);
    });

    test('код не в формате PXN-XXXX-XXXX', () {
      for (final code in [
        'PXN-ABC-1234',
        'PXN-ABCD-123',
        'PXN-ABCDEFG-1234',
        'PXN-ABCD-1234567',
        'PXN-ABCD-1234-5678',
        'XPXN-ABCD-1234',
        'PXN ABCD 1234',
        'PXN-ABCD-1234 вот ключ',
        'PXN-',
        'PXN',
      ]) {
        expect(OwnKey.isOwn(code), isFalse, reason: code);
      }
    });

    test('чужие и «обёрточные» схемы, схема без содержимого, схема не в начале', () {
      for (final text in [
        'clash://install-config?url=https%3A%2F%2Fexample.com%2Fsub',
        'v2rayng://install-sub?url=https%3A%2F%2Fexample.com%2Fsub',
        'sing-box://import-remote-profile?url=https%3A%2F%2Fexample.com%2Fsub',
        'karing://install-config?url=https%3A%2F%2Fexample.com',
        'ftp://example.com/sub/TOKEN',
        'file:///sdcard/Download/config.json',
        'tg://resolve?domain=pixellnet_bot',
        'vless://',
        'vless://   ',
        'pixellnet://',
        'Мой ключ: vless://a@b:1#x',
        'смотри https://pixellnet.com/sub/TOKEN',
      ]) {
        expect(OwnKey.isOwn(text), isFalse, reason: text);
      }
    });

    test('пустой буфер и обычный текст', () {
      for (final text in <String?>[null, '', '   ', '\n', '\t\r\n', 'привет', 'pixellnet', 'pixellnet.com/sub/TOKEN', 'www.pixellnet.com/sub/TOKEN', '{"outbounds": []}', '123456']) {
        expect(OwnKey.isOwn(text), isFalse, reason: '$text');
        expect(OwnKey.pick(text), isNull, reason: '$text');
      }
    });
  });

  group('списки: изменение — осознанная правка (и этого теста)', () {
    test('хосты подписки: ровно три', () {
      expect(OwnKey.subscriptionHosts, {'pixellnet.com', 'www.pixellnet.com', 'download.pixellnet.com'});
      expect(OwnKey.subscriptionPathPrefix, '/sub/');
    });

    test('схемы: приложение — три, узлы — семь', () {
      expect(OwnKey.appSchemes, ['pixellnet', 'pxllnet', 'hiddify']);
      expect(OwnKey.proxySchemes, ['vless', 'vmess', 'trojan', 'ss', 'hy2', 'hysteria2', 'tuic']);
    });
  });

  group('места, где буфер подставляется без вопроса, берут текст только через OwnKey (исходники)', () {
    test('экран приветствия: подсказка и подстановка только через OwnKey.pick; префикса http в коде нет', () {
      final welcome = _code('lib/features/onboarding/welcome_page.dart');
      final check = RegExp(r'Future<void> _checkClipboard\(\)\s*async\s*\{[\s\S]*?\n  \}').firstMatch(welcome)?.group(0) ?? '';
      expect(check, isNotEmpty, reason: 'метод _checkClipboard не найден');
      expect(check, contains('OwnKey.pick('));
      expect(check, isNot(contains('startsWith')), reason: 'прежний разбор «по началу строки» не должен вернуться');
      expect(check, isNot(contains("'http")));
      expect(welcome, contains('onTap: () => _enterKey(prefilledUrl: _clipboardHint)'), reason: 'в окно уходит только подсказка');
    });

    test('Ctrl+V / Cmd+V: в окно добавления уходит только наш ключ', () {
      final shortcut = _code('lib/features/shortcut/shortcut_wrapper.dart');
      expect(shortcut, contains('showAddProfile(url: OwnKey.pick('));
      expect(shortcut, isNot(contains('showAddProfile(url: captureResult)')), reason: 'любой текст из буфера в окно — это и был дефект');
    });
  });
}
