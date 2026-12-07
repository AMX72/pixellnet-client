import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/fallback_localizations.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/home/widget/home_page.dart';
import 'package:hiddify/features/proxy/model/proxy_failure.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-027, находка шага 7 (07.12): в окне «Выбор канала» при выключенной связи человек читал
/// «Ошибка загрузки: ProxyFailure.serviceNotRunning()».
/// Причина: окно искало в тексте ошибки `ServiceNotRunning` с большой буквы, а freezed пишет `serviceNotRunning` с маленькой —
/// условие не срабатывало никогда, и в ветку «ошибка загрузки» уходило всё, вместе с сырым текстом.
/// Здесь — настоящий виджет `ServerPickerBody` с подменённым потоком каналов:
///  * связь выключена — подсказка «Подключитесь, чтобы увидеть список каналов» (готовая строка, есть на 12 языках);
///  * любой другой сбой — никакого текста ошибки (ни «ProxyFailure», ни сообщения исключения, ни «Ошибка загрузки»);
///  * когда каналы есть, список показывается как прежде.

class _FakeProxies extends ProxiesOverviewNotifier {
  _FakeProxies(this.stream);
  final Stream<OutboundGroup?> stream;

  @override
  Stream<OutboundGroup?> build() => stream;
}

OutboundGroup _group() => OutboundGroup(
  tag: 'select',
  type: 'selector',
  selected: 'vega',
  items: [
    OutboundInfo(tag: 'vega', tagDisplay: 'Vega', urlTestDelay: 131),
    OutboundInfo(tag: 'sirius', tagDisplay: 'Sirius', urlTestDelay: 0),
  ],
);

Future<Translations> _pump(WidgetTester tester, AppLocale locale, Stream<OutboundGroup?> stream) async {
  final container = ProviderContainer(
    overrides: [
      translationsProvider.overrideWith((ref) => locale.buildTranslations()),
      proxiesOverviewNotifierProvider.overrideWith(() => _FakeProxies(stream)),
    ],
  );
  addTearDown(container.dispose);
  await tester.runAsync(() => container.read(translationsProvider.future));
  final t = container.read(translationsProvider).requireValue;
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: locale.flutterLocale,
        supportedLocales: AppLocaleUtils.supportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: const Scaffold(body: ServerPickerBody()),
      ),
    ),
  );
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
  return t;
}

/// Всё, что в окне написано текстом (включая подсказки значков).
Iterable<String> _texts(WidgetTester tester) => [
  for (final w in tester.widgetList<Text>(find.byType(Text))) w.data ?? w.textSpan?.toPlainText() ?? '',
  for (final w in tester.widgetList<IconButton>(find.byType(IconButton))) w.tooltip ?? '',
];

void main() {
  group('связь выключена: подсказка вместо сырого текста', () {
    for (final locale in AppLocale.values) {
      testWidgets('${locale.languageTag}: показана строка connectToSeeServers, сырого текста нет', (tester) async {
        final t = await _pump(tester, locale, Stream<OutboundGroup?>.error(const ServiceNotRunning()));
        final hint = t.ui.home.connectToSeeServers;

        expect(hint.trim(), isNotEmpty, reason: 'у языка ${locale.languageTag} нет строки подсказки');
        expect(find.text(hint), findsOneWidget);
        expect(find.text(t.ui.home.serverTitle), findsOneWidget, reason: 'заголовок окна остаётся');
        for (final s in _texts(tester)) {
          expect(s.toLowerCase(), isNot(contains('proxyfailure')), reason: 'сырой текст ошибки: «$s»');
          expect(s.toLowerCase(), isNot(contains('servicenotrunning')), reason: 'сырой текст ошибки: «$s»');
          expect(s, isNot(contains('()')), reason: 'сырой текст ошибки: «$s»');
        }
      });
    }
  });

  group('любой другой сбой: текста ошибки нет вовсе', () {
    final errors = <String, Object>{
      'ProxyFailure.unexpected с сообщением': ProxyFailure.unexpected(Exception('секретная-подробность-123')),
      'ProxyFailure.unknownIp': const ProxyFailure.unknownIp(),
      'StateError': StateError('boom-детали'),
      'строка': 'сырая строка ошибки',
    };
    errors.forEach((name, error) {
      testWidgets(name, (tester) async {
        final t = await _pump(tester, AppLocale.ru, Stream<OutboundGroup?>.error(error));
        final all = _texts(tester).toList();

        for (final s in all) {
          expect(s, isNot(contains('секретная')), reason: 'текст исключения попал в окно: «$s»');
          expect(s, isNot(contains('boom')), reason: 'текст исключения попал в окно: «$s»');
          expect(s, isNot(contains('сырая строка')), reason: 'текст ошибки попал в окно: «$s»');
          expect(s.toLowerCase(), isNot(contains('failure')), reason: 'сырой текст ошибки: «$s»');
          expect(s, isNot(contains('()')), reason: 'сырой текст ошибки: «$s»');
          expect(s, isNot(startsWith('Ошибка загрузки')), reason: 'вернулась строка «ошибка загрузки»: «$s»');
        }
        // Подсказка «Подключитесь…» здесь была бы неправдой (связь может быть включена) — её тоже нет.
        expect(find.text(t.ui.home.connectToSeeServers), findsNothing);
        // Окно живое: заголовок и кнопка «Обновить список» на месте.
        expect(find.text(t.ui.home.serverTitle), findsOneWidget);
        expect(find.byTooltip(t.ui.home.refreshList), findsOneWidget);
      });
    });
  });

  group('когда каналы есть — список как прежде', () {
    testWidgets('показаны оба канала, подсказки и ошибки нет', (tester) async {
      final t = await _pump(tester, AppLocale.ru, Stream<OutboundGroup?>.value(_group()));

      expect(find.text('Vega'), findsOneWidget);
      expect(find.text('Sirius'), findsOneWidget);
      expect(find.text(t.ui.home.connectToSeeServers), findsNothing);
      expect(find.text(t.ui.home.noServers), findsNothing);
    });

    testWidgets('канал не пришёл (пустой ответ) — «Нет каналов…» как прежде', (tester) async {
      final t = await _pump(tester, AppLocale.ru, Stream<OutboundGroup?>.value(null));
      expect(find.text(t.ui.home.noServers), findsOneWidget);
    });
  });

  group('serverPickerErrorText — чистое правило', () {
    late final Translations t;
    setUpAll(() async => t = await AppLocale.ru.buildTranslations());

    test('связь выключена — подсказка', () {
      expect(serverPickerErrorText(t, const ServiceNotRunning()), t.ui.home.connectToSeeServers);
      expect(serverPickerErrorText(t, const ProxyFailure.serviceNotRunning()), t.ui.home.connectToSeeServers);
    });

    test('остальное — null (ничего не показывать)', () {
      expect(serverPickerErrorText(t, ProxyFailure.unexpected(Exception('x'))), isNull);
      expect(serverPickerErrorText(t, const ProxyFailure.unknownIp()), isNull);
      expect(serverPickerErrorText(t, StateError('x')), isNull);
      expect(serverPickerErrorText(t, 'ServiceNotRunning'), isNull, reason: 'строка с таким именем — не признак; признак — тип ошибки');
    });

    test('причина, по которой окно не узнавало ошибку: имя в тексте пишется с маленькой буквы', () {
      // Если эта проверка однажды позеленеет по-другому (freezed сменит вид текста), поиск по тексту всё равно не нужен: правило идёт по типу.
      expect(const ServiceNotRunning().toString(), 'ProxyFailure.serviceNotRunning()');
      expect(const ServiceNotRunning().toString().contains('ServiceNotRunning'), isFalse);
    });
  });
}
