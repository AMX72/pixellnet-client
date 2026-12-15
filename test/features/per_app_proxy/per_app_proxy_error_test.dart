// T-027, шаг 7 (второй заход) и просьба координатора: экран «Раздельное подключение» («Отключить для приложений») падал в ветке
// ошибки — `SliverErrorBodyPlaceholder` лежал прямо в `Scaffold.body` (коробка), а не в `CustomScrollView`.
// Заодно ветка была недостижима: если список приложений не читался, человек видел бесконечный кружок.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/failures.dart';
import 'package:hiddify/features/per_app_proxy/overview/per_app_proxy_page.dart';
import 'package:hiddify/utils/placeholders.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

Future<void> _pump(WidgetTester tester, Widget body) => tester.pumpWidget(
  ProviderScope(
    child: MaterialApp(home: Scaffold(body: body)),
  ),
);

void main() {
  testWidgets('так было: sliver прямо в Scaffold.body роняет экран', (tester) async {
    await _pump(tester, const SliverErrorBodyPlaceholder('ошибка'));
    final e = tester.takeException();
    expect(e, isNotNull, reason: 'RenderSliver в RenderBox — это и было падением');
    expect(e.toString(), contains('RenderSliver'));
  });

  testWidgets('сейчас: ветка ошибки — обычная коробка, исключения нет, текст и значок на месте', (tester) async {
    await _pump(tester, const PerAppProxyErrorBody('Не удалось получить список приложений'));
    expect(tester.takeException(), isNull);
    expect(find.text('Не удалось получить список приложений'), findsOneWidget);
    expect(find.byType(Icon), findsOneWidget);
  });

  testWidgets('длинный текст на узком экране не переполняет коробку', (tester) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _pump(tester, PerAppProxyErrorBody('Очень длинное сообщение об ошибке ' * 12));
    expect(tester.takeException(), isNull);
  });

  test('человеку — переведённый текст ошибки, а не сырое error.toString()', () async {
    final t = await AppLocale.ru.buildTranslations();
    final shown = t.presentShortError(Exception('PlatformException(error, getInstalledApps, null, null)'));
    expect(shown, isNot(contains('PlatformException')));
    expect(shown, isNot(contains('getInstalledApps')));
  });

  group('исходник страницы (ворота: читаем как текст)', () {
    final src = File('lib/features/per_app_proxy/overview/per_app_proxy_page.dart').readAsStringSync();
    final code = src.split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');

    test('ветка ошибки в Scaffold.body — не sliver и без сырого текста', () {
      expect(RegExp(r'error:\s*\([^)]*\)\s*=>\s*Sliver').hasMatch(code), isFalse);
      expect(code, contains('error: (error, _) => PerAppProxyErrorBody(t.presentShortError(error)),'));
      expect(code, isNot(contains('error.toString()')));
    });

    test('ошибка чтения списка приложений доходит до этой ветки, а не гасится в кружок', () {
      expect(code, contains('if (asyncFilteredApps.connectionState == ConnectionState.done && asyncFilteredApps.hasError) {'));
      expect(code, contains('AsyncValue.error(asyncFilteredApps.error!'));
    });
  });
}
