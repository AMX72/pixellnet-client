import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/fallback_localizations.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/prolong/prolong_controller.dart';
import 'package:hiddify/features/prolong/prolong_page.dart';
import 'package:hiddify/features/prolong/prolong_service.dart';
import 'package:hiddify/features/trial/widget/trial_expired_page.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-028: экран «Продлить доступ» — каждое состояние показывает свой текст из `ui.prolong.*`.
class _FakeController extends ProlongController {
  _FakeController(super.ref, this.outcomes, {this.memo, this.gate});

  final List<ProlongOutcome> outcomes;
  final ProlongMemo? memo;

  /// Если задан — ответ ждёт, пока его не завершат (видно состояние «Отправляем…»).
  final Completer<void>? gate;
  int calls = 0;

  @override
  Future<ProlongMemo?> remembered() async => memo;

  @override
  Future<ProlongOutcome> request() async {
    calls++;
    await gate?.future;
    return outcomes[(calls - 1).clamp(0, outcomes.length - 1)];
  }
}

Future<ProviderContainer> _container(WidgetTester tester, {AppLocale locale = AppLocale.ru, _FakeController Function(Ref)? fake}) async {
  final container = ProviderContainer(
    overrides: [
      translationsProvider.overrideWith((ref) => locale.buildTranslations()),
      if (fake != null) prolongControllerProvider.overrideWith(fake),
    ],
  );
  addTearDown(container.dispose);
  await tester.runAsync(() => container.read(translationsProvider.future));
  return container;
}

Widget _app(ProviderContainer container, Widget home, {AppLocale locale = AppLocale.ru}) => UncontrolledProviderScope(
  container: container,
  child: MaterialApp(
    locale: locale.flutterLocale,
    supportedLocales: AppLocaleUtils.supportedLocales,
    localizationsDelegates: appLocalizationsDelegates,
    home: home,
  ),
);

void main() {
  testWidgets('idle: title, explanation, one button; sending disables it; 200 gives "request sent" and "Got it"', (tester) async {
    final semantics = tester.ensureSemantics();
    final gate = Completer<void>();
    final container = await _container(tester, fake: (ref) => _FakeController(ref, [ProlongOutcome.sent], gate: gate));
    await tester.pumpWidget(_app(container, const ProlongPage()));
    await tester.pump();

    expect(find.text('Продлить доступ'), findsOneWidget); // заголовок экрана
    expect(find.textContaining('Продлим бесплатно'), findsOneWidget);
    expect(find.text('Попросить продление'), findsOneWidget);
    expect(find.bySemanticsIdentifier('prolong_send'), findsOneWidget);
    // Ни полей ввода, ни ссылок на поддержку.
    expect(find.byType(TextField), findsNothing);

    await tester.tap(find.text('Попросить продление'));
    await tester.pump();
    expect(find.text('Отправляем…'), findsOneWidget);
    final sendButton = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(sendButton.onPressed, isNull, reason: 'second tap while waiting must be impossible');

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('Заявка отправлена'), findsOneWidget);
    expect(find.textContaining('Новый срок появится в приложении сам'), findsOneWidget);
    expect(find.text('Понятно'), findsOneWidget);
    expect(find.text('Попросить продление'), findsNothing);
    expect(find.bySemanticsIdentifier('prolong_close'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('already sent (429 already_sent): its own text, "Got it"', (tester) async {
    final container = await _container(tester, fake: (ref) => _FakeController(ref, [ProlongOutcome.alreadySent]));
    await tester.pumpWidget(_app(container, const ProlongPage()));
    await tester.pump();
    await tester.tap(find.text('Попросить продление'));
    await tester.pumpAndSettle();
    expect(find.text('Заявка уже отправлена'), findsOneWidget);
    expect(find.textContaining('Ещё раз отправлять не нужно'), findsOneWidget);
    expect(find.text('Понятно'), findsOneWidget);
  });

  testWidgets('404: "write to support" with the support button', (tester) async {
    final container = await _container(tester, fake: (ref) => _FakeController(ref, [ProlongOutcome.notFound]));
    await tester.pumpWidget(_app(container, const ProlongPage()));
    await tester.pump();
    await tester.tap(find.text('Попросить продление'));
    await tester.pumpAndSettle();
    expect(find.text('Напишите в поддержку'), findsOneWidget);
    expect(find.textContaining('Мы не смогли найти ваш ключ'), findsOneWidget);
    expect(find.text('Написать в поддержку'), findsOneWidget);
    expect(find.bySemanticsIdentifier('prolong_support'), findsOneWidget);
    expect(find.text('Попросить продление'), findsNothing);
  });

  testWidgets('400, 429 rate_limited, no network, 5xx: one error text; "Try again" comes back after 60 seconds', (tester) async {
    late _FakeController fake; // создаётся при первом обращении экрана; ответы — по порядку нажатий
    final container = await _container(
      tester,
      fake: (ref) => fake = _FakeController(ref, const [
        ProlongOutcome.unavailable,
        ProlongOutcome.rateLimited,
        ProlongOutcome.badRequest,
        ProlongOutcome.sent,
      ]),
    );
    await tester.pumpWidget(_app(container, const ProlongPage()));
    await tester.pump();

    await tester.tap(find.text('Попросить продление'));
    await tester.pumpAndSettle();
    expect(find.text('Не получилось отправить'), findsOneWidget);
    expect(find.textContaining('через минуту'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);

    await tester.pump(const Duration(seconds: 59));
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNotNull);
    expect(find.text('Повторить'), findsOneWidget);

    // 429 rate_limited и 400 — тот же текст ошибки, а не «уже отправлена»
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.text('Повторить'));
      await tester.pumpAndSettle();
      expect(find.text('Не получилось отправить'), findsOneWidget);
      expect(find.text('Заявка уже отправлена'), findsNothing);
      await tester.pump(const Duration(seconds: 61));
    }

    await tester.tap(find.text('Повторить'));
    await tester.pumpAndSettle();
    expect(find.text('Заявка отправлена'), findsOneWidget);
    expect(fake.calls, 4);
  });

  testWidgets('opened again the same day: "request sent today at HH:mm", no send button', (tester) async {
    final now = DateTime.now();
    final at = DateTime(now.year, now.month, now.day, 9, 7);
    final container = await _container(
      tester,
      fake: (ref) => _FakeController(ref, const [ProlongOutcome.sent], memo: ProlongMemo(ProlongOutcome.sent, at)),
    );
    await tester.pumpWidget(_app(container, const ProlongPage()));
    await tester.pumpAndSettle();
    expect(find.text('Заявка отправлена сегодня в 09:07'), findsOneWidget);
    expect(find.text('Понятно'), findsOneWidget);
    expect(find.text('Попросить продление'), findsNothing);
  });

  testWidgets('opened again the next day: "request sent yesterday at HH:mm"', (tester) async {
    final now = DateTime.now();
    final at = DateTime(now.year, now.month, now.day).subtract(const Duration(hours: 1)).copyWith(hour: 23, minute: 10);
    final container = await _container(
      tester,
      locale: AppLocale.en,
      fake: (ref) => _FakeController(ref, const [ProlongOutcome.sent], memo: ProlongMemo(ProlongOutcome.sent, at)),
    );
    await tester.pumpWidget(_app(container, const ProlongPage(), locale: AppLocale.en));
    await tester.pumpAndSettle();
    expect(find.text('Request sent yesterday at 23:10'), findsOneWidget);
    expect(find.text('Got it'), findsOneWidget);
  });

  testWidgets('server said "already sent" earlier (no time known): "request already sent" at once', (tester) async {
    final container = await _container(
      tester,
      fake: (ref) => _FakeController(ref, const [ProlongOutcome.sent], memo: const ProlongMemo(ProlongOutcome.alreadySent, null)),
    );
    await tester.pumpWidget(_app(container, const ProlongPage()));
    await tester.pumpAndSettle();
    expect(find.text('Заявка уже отправлена'), findsOneWidget);
    expect(find.text('Попросить продление'), findsNothing);
  });

  testWidgets('"trial is over" screen: the button leads to the new screen and no longer to the bot', (tester) async {
    final container = await _container(tester, fake: (ref) => _FakeController(ref, const [ProlongOutcome.sent]));
    await tester.pumpWidget(_app(container, const Scaffold(body: TrialExpiredPage())));
    await tester.pump();
    expect(find.text('Пробный период закончился'), findsOneWidget);
    // Текст — ответ владельца 28.11: «Попросите», а не «Напишите нам» (заявка отправляется из приложения).
    expect(find.text('Попросите — продлим бесплатно. Платных тарифов пока нет.'), findsOneWidget);
    expect(find.textContaining('Напишите нам'), findsNothing);
    expect(find.text('Продлить доступ'), findsOneWidget); // кнопка (экрана ещё нет)
    expect(find.text('Написать в поддержку'), findsNothing);

    await tester.tap(find.text('Продлить доступ'));
    await tester.pumpAndSettle();
    expect(find.byType(ProlongPage), findsOneWidget);
    expect(find.text('Попросить продление'), findsOneWidget);
  });

  for (final locale in AppLocale.values) {
    testWidgets('screen builds on ${locale.languageTag}: no empty text, no exception', (tester) async {
      final container = await _container(tester, locale: locale, fake: (ref) => _FakeController(ref, const [ProlongOutcome.notFound]));
      await tester.pumpWidget(_app(container, const ProlongPage(), locale: locale));
      await tester.pump();
      expect(tester.takeException(), isNull);
      final t = container.read(translationsProvider).requireValue.ui.prolong;
      for (final s in [t.title, t.text, t.send, t.sending, t.sentTitle, t.sentText, t.close, t.alreadyTitle, t.alreadyText, t.notFoundTitle, t.notFoundText, t.support, t.errorTitle, t.errorText, t.retry, t.homeHint, t.trialButton]) {
        expect(s.trim(), isNotEmpty);
      }
      expect(t.sentToday(time: '09:07'), contains('09:07'));
      expect(t.sentYesterday(time: '23:10'), contains('23:10'));
    });
  }
}
