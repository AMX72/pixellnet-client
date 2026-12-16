// T-027, шаг 4 (находка шага 7 от 07.12; Р-20; план переезда 1.3 «Схемы ссылок», 3.7, тест 14): схема ссылок `pxllnet://` у нового
// приложения, прежняя `pixellnet://` остаётся. Манифест и Kotlin проверяет `PxllnetLinksGuardTest` (android/contract-tests); здесь —
// Dart: разбор ссылок, роутер, приветствие и то, что список схем для реестра Windows не расширен.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/utils/link_parsers.dart';
import 'package:hiddify/utils/own_key.dart';

String _src(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n');

const _sub = 'https://pixellnet.com/sub/TOKEN123';

void main() {
  group('разбор ссылок: pxllnet:// принимается так же, как pixellnet://', () {
    test('pxllnet://import?url=… даёт тот же ключ доступа и имя, что pixellnet://import?url=…', () {
      final fresh = LinkParser.deep('pxllnet://import?url=${Uri.encodeComponent(_sub)}&name=Test');
      final old = LinkParser.deep('pixellnet://import?url=${Uri.encodeComponent(_sub)}&name=Test');
      expect(fresh, isNotNull);
      expect(fresh, (url: _sub, name: 'Test'));
      expect(fresh, old);
    });

    test('вид со ссылкой в пути: pxllnet://import/https://…#Имя', () {
      final fresh = LinkParser.parse('pxllnet://import/$_sub#Test');
      final old = LinkParser.parse('pixellnet://import/$_sub#Test');
      expect(fresh, isNotNull);
      expect(fresh, old);
      expect(fresh!.url, _sub);
      expect(fresh.name, 'Test');
    });

    test('схема в любом регистре (Uri приводит к нижнему)', () {
      expect(LinkParser.deep('PXLLNET://import?url=${Uri.encodeComponent(_sub)}'), isNotNull);
    });

    test('прежние схемы работают как раньше', () {
      expect(LinkParser.deep('pixellnet://import?url=${Uri.encodeComponent(_sub)}')?.url, _sub);
      expect(LinkParser.deep('hiddify://import?url=${Uri.encodeComponent(_sub)}')?.url, _sub);
      expect(LinkParser.deep('v2rayng://install-sub?url=${Uri.encodeComponent(_sub)}')?.url, _sub);
    });

    test('похожая схема не наша: pxllnetx://, xpxllnet://, pxlnet://', () {
      for (final s in ['pxllnetx', 'xpxllnet', 'pxlnet', 'pxllnet2']) {
        expect(LinkParser.deep('$s://import?url=${Uri.encodeComponent(_sub)}'), isNull, reason: s);
        expect(LinkParser.isAppScheme(s), isFalse, reason: s);
      }
    });
  });

  group('какие схемы приложение считает своими', () {
    test('isAppScheme: восемь прежних и pxllnet, в любом регистре; обычные ссылки — нет', () {
      for (final s in ['pixellnet', 'hiddify', 'v2ray', 'v2rayn', 'v2rayng', 'clash', 'clashmeta', 'sing-box', 'pxllnet', 'PXLLNET', 'PixellNet']) {
        expect(LinkParser.isAppScheme(s), isTrue, reason: s);
      }
      for (final s in ['http', 'https', '', 'file', 'vless', 'mailto', 'tg']) {
        expect(LinkParser.isAppScheme(s), isFalse, reason: s);
      }
    });

    test('список для реестра Windows не расширен: те же восемь схем, без pxllnet (ПК остаётся как был)', () {
      expect(LinkParser.protocols, ['pixellnet', 'hiddify', 'v2ray', 'v2rayn', 'v2rayng', 'clash', 'clashmeta', 'sing-box']);
      expect(LinkParser.protocols, isNot(contains('pxllnet')));
      expect(LinkParser.acceptedSchemes, [...LinkParser.protocols, 'pxllnet']);
      final links = _src('lib/core/router/deep_linking/my_app_links.dart');
      expect(links, contains('for (final protocol in LinkParser.protocols) {'), reason: 'реестр Windows пишется по старому списку');
      expect(links, isNot(contains('acceptedSchemes')));
    });

    test('то, что приложение раздаёт («Поделиться»), пока pixellnet:// — получатель может сидеть на старом приложении', () {
      final link = LinkParser.generatePixellnetDeepLink(_sub, 'Test');
      expect(link, startsWith('pixellnet://import?'));
      expect(LinkParser.deep(link)?.url, _sub);
    });
  });

  group('роутер и приветствие', () {
    test('роутер узнаёт ссылку по общему правилу isAppScheme (иначе pxllnet:// ушла бы на несуществующую страницу)', () {
      final router = _src('lib/core/router/go_router/routing_config_notifier.dart');
      expect(router, contains('if (LinkParser.isAppScheme(state.uri.scheme)) {'));
      expect(router, isNot(contains('LinkParser.protocols.contains(state.uri.scheme)')));
    });

    test('приветствие подхватывает ссылку pxllnet:// из буфера обмена, как и pixellnet://', () {
      // A-4 (15.12.2026): «что считать ключом» — одно правило `OwnKey` (было: разбор по началу строки прямо в `welcome_page.dart`).
      // Приветствие берёт буфер только через него; обе схемы — наши ключи, любая чужая — нет.
      final welcome = _src('lib/features/onboarding/welcome_page.dart');
      expect(welcome, contains('OwnKey.pick(data?.text)'));
      expect(welcome, isNot(contains('startsWith(')), reason: 'своего разбора «по началу строки» в приветствии больше нет');
      const link = 'import?url=https%3A%2F%2Fpixellnet.com%2Fsub%2FTOKEN123';
      expect(OwnKey.isOwn('pixellnet://$link'), isTrue);
      expect(OwnKey.isOwn('pxllnet://$link'), isTrue);
      expect(OwnKey.isOwn('pxllnetx://$link'), isFalse, reason: 'схема сравнивается целиком, а не по началу');
    });
  });
}
