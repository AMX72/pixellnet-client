import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/fallback_localizations.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/home/widget/home_page.dart';
import 'package:hiddify/features/profile/data/profile_parser.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/prolong/prolong_controller.dart';
import 'package:hiddify/features/prolong/prolong_home_button.dart';
import 'package:hiddify/features/prolong/prolong_page.dart';
import 'package:hiddify/features/prolong/prolong_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-028, ответы владельца 28.11: «Продлить» в листе срока и видимая кнопка у строки «Срок» —
/// только когда осталось 3 дня и меньше или срок истёк. При большем остатке — ни кнопки, ни «продлим».
class _FakeActive extends ActiveProfile {
  _FakeActive(this.profile);
  final ProfileEntity? profile;

  @override
  Stream<ProfileEntity?> build() => Stream.value(profile);
}

class _FakeProlong extends ProlongController {
  _FakeProlong(super.ref);

  @override
  Future<ProlongMemo?> remembered() async => null;

  @override
  Future<ProlongOutcome> request() async => ProlongOutcome.sent;
}

ProfileEntity _profile(DateTime expire) => ProfileEntity.remote(
  id: '1',
  active: true,
  name: 'user_1234',
  url: 'https://pixellnet.com/sub/TOKEN',
  lastUpdate: DateTime(2026),
  subInfo: SubscriptionInfo(upload: 0, download: 0, total: 1, expire: expire),
);

Future<ProviderContainer> _container(WidgetTester tester, DateTime expire, {AppLocale locale = AppLocale.ru}) async {
  final container = ProviderContainer(
    overrides: [
      translationsProvider.overrideWith((ref) => locale.buildTranslations()),
      activeProfileProvider.overrideWith(() => _FakeActive(_profile(expire))),
      prolongControllerProvider.overrideWith(_FakeProlong.new),
    ],
  );
  addTearDown(container.dispose);
  await tester.runAsync(() => container.read(translationsProvider.future));
  return container;
}

Future<void> _pumpSection(WidgetTester tester, ProviderContainer container, {AppLocale locale = AppLocale.ru}) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: locale.flutterLocale,
        supportedLocales: AppLocaleUtils.supportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: const Scaffold(body: SingleChildScrollView(child: ExpirySection())),
      ),
    ),
  );
  await tester.pump(); // поток активного профиля отдаёт значение
  await tester.pump();
}

void main() {
  final now = DateTime.now();

  group('more than 3 days left: the row as before, no button, no promise', () {
    for (final days in [4, 7, 25]) {
      testWidgets('$days days', (tester) async {
        final container = await _container(tester, now.add(Duration(days: days, hours: 2)));
        final t = container.read(translationsProvider).requireValue;
        await _pumpSection(tester, container);

        expect(find.text(t.ui.home.expiry), findsOneWidget);
        expect(find.byType(ProlongHomeButton), findsNothing);
        expect(find.text(t.ui.prolong.homeButton), findsNothing);

        await tester.tap(find.text(t.ui.home.expiry));
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.text(t.ui.home.renewTitle), findsOneWidget);
        // В листе нет «Продлить» и нет обещания «продлим».
        expect(find.text(t.ui.home.renew), findsNothing);
        expect(find.text(t.ui.prolong.homeHint), findsNothing);
        expect(find.byIcon(Icons.autorenew_outlined), findsNothing);
        expect(find.text(t.ui.common.close), findsOneWidget);

        await tester.tap(find.text(t.ui.common.close));
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsNothing);
      });
    }
  });

  testWidgets('unlimited subscription: no button', (tester) async {
    final unlimited = DateTime.fromMillisecondsSinceEpoch(ProfileParser.infiniteTimeThreshold * 1000);
    final container = await _container(tester, unlimited);
    await _pumpSection(tester, container);
    expect(find.byType(ProlongHomeButton), findsNothing);
  });

  group('3 days and less, or expired: a visible "Extend" button under the row', () {
    final cases = <String, Duration>{
      '3 days 23 hours (the row says "3 days")': const Duration(days: 3, hours: 23),
      '2 days': const Duration(days: 2),
      '5 hours': const Duration(hours: 5),
      'expired 5 hours ago': const Duration(hours: -5),
      'expired 3 days ago': const Duration(days: -3),
      'expired a year ago': const Duration(days: -365),
    };
    cases.forEach((name, left) {
      testWidgets(name, (tester) async {
        final container = await _container(tester, now.add(left));
        final t = container.read(translationsProvider).requireValue;
        await _pumpSection(tester, container);

        // Строка «Срок» осталась (в том числе красное «срок истёк ›»).
        expect(find.text(t.ui.home.expiry), findsOneWidget);
        // 29.11: «срок истёк» — только когда срок прошёл; меньше суток — «остался меньше дня».
        if (left.isNegative) expect(find.text(t.ui.home.expired), findsOneWidget);
        if (!left.isNegative && left.inDays == 0) {
          expect(find.text(t.ui.home.lessThanDay), findsOneWidget);
          expect(find.text(t.ui.home.expired), findsNothing);
        }
        expect(find.byIcon(Icons.chevron_right_outlined), findsOneWidget);

        // Кнопка видна, цель нажатия — не меньше 48.
        final button = find.byType(ProlongHomeButton);
        expect(button, findsOneWidget);
        expect(find.text(t.ui.prolong.homeButton), findsOneWidget);
        expect(find.bySemanticsIdentifier('home_prolong'), findsOneWidget);
        // `FilledButton.tonalIcon` — подкласс, `find.byType` подклассы не ищет.
        final filled = find.descendant(of: button, matching: find.byWidgetPredicate((w) => w is FilledButton));
        expect(tester.getSize(filled).height, greaterThanOrEqualTo(48));
      });
    });

    testWidgets('the button leads to the screen "Extend access"', (tester) async {
      final container = await _container(tester, now.add(const Duration(days: 2)));
      final t = container.read(translationsProvider).requireValue;
      await _pumpSection(tester, container);
      await tester.tap(find.text(t.ui.prolong.homeButton));
      await tester.pumpAndSettle();
      expect(find.byType(ProlongPage), findsOneWidget);
      expect(find.text(t.ui.prolong.send), findsOneWidget);
    });

    testWidgets('the row still opens the sheet; there "Extend" and the promise are shown and lead to the same screen', (tester) async {
      final container = await _container(tester, now.add(const Duration(days: 1)));
      final t = container.read(translationsProvider).requireValue;
      await _pumpSection(tester, container);

      await tester.tap(find.text(t.ui.home.expiry));
      await tester.pumpAndSettle();
      final sheet = find.byType(BottomSheet);
      expect(sheet, findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.text(t.ui.home.renew)), findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.text(t.ui.prolong.homeHint)), findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.text(t.ui.common.cancel)), findsOneWidget);

      await tester.tap(find.descendant(of: sheet, matching: find.text(t.ui.home.renew)));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.byType(ProlongPage), findsOneWidget);
    });

    testWidgets('narrow screen, big text, longest language names: no overflow', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final locale in AppLocale.values) {
        final container = await _container(tester, now.add(const Duration(days: 2)), locale: locale);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              locale: locale.flutterLocale,
              supportedLocales: AppLocaleUtils.supportedLocales,
              localizationsDelegates: appLocalizationsDelegates,
              builder: (context, child) =>
                  MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(2)), child: child!),
              home: const Scaffold(body: SingleChildScrollView(child: ExpirySection())),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(tester.takeException(), isNull, reason: locale.languageTag);
        expect(find.byType(ProlongHomeButton), findsOneWidget, reason: locale.languageTag);
      }
    });
  });
}
