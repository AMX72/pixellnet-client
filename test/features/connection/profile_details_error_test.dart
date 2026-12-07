import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/fallback_localizations.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/profile/details/profile_details_notifier.dart';
import 'package:hiddify/features/profile/details/profile_details_page.dart';
import 'package:hiddify/features/profile/details/profile_details_state.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-027, находка шага 7 (07.12), второе место того же рода: страница сведений о ключе при ошибке загрузки
/// под переведённой причиной печатала ещё и сырой текст ошибки («ProfileFailure.notFound()»).
/// Переведённая причина остаётся, сырая строка убрана.

class _FakeDetails extends ProfileDetailsNotifier {
  _FakeDetails(this.error);
  final Object error;

  @override
  Future<ProfileDetailsState> build(String id) => Future.error(error);
}

Future<(Translations, List<String>)> _pumpError(WidgetTester tester, AppLocale locale, Object error) async {
  final container = ProviderContainer(
    overrides: [
      translationsProvider.overrideWith((ref) => locale.buildTranslations()),
      profileDetailsNotifierProvider('p1').overrideWith(() => _FakeDetails(error)),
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
        home: const ProfileDetailsPage(id: 'p1'),
      ),
    ),
  );
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
  final texts = [for (final w in tester.widgetList<Text>(find.byType(Text))) w.data ?? w.textSpan?.toPlainText() ?? ''];
  return (t, texts);
}

void main() {
  for (final locale in AppLocale.values) {
    testWidgets('${locale.languageTag}: «ключ не найден» — только переведённая причина', (tester) async {
      final (t, texts) = await _pumpError(tester, locale, const ProfileFailure.notFound());

      expect(t.errors.profiles.notFound.trim(), isNotEmpty);
      expect(texts, contains(t.errors.profiles.notFound), reason: 'переведённая причина должна остаться');
      // В окне ровно два текста: заголовок и причина. Третьего (сырого) нет.
      expect(texts.toSet(), {t.pages.profileDetails.title, t.errors.profiles.notFound}, reason: 'лишний текст: $texts');
    });
  }

  testWidgets('сбой с подробностью исключения: подробность не показывается', (tester) async {
    final (t, texts) = await _pumpError(tester, AppLocale.ru, ProfileFailure.unexpected(Exception('секретная-подробность-123')));

    for (final s in texts) {
      expect(s, isNot(contains('секретная')), reason: 'текст исключения попал в окно: «$s»');
      expect(s.toLowerCase(), isNot(contains('failure')), reason: 'сырой текст ошибки: «$s»');
      expect(s, isNot(contains('()')), reason: 'сырой текст ошибки: «$s»');
    }
    expect(texts, contains(t.errors.unexpected), reason: 'вместо подробности — общая переведённая причина');
  });

  testWidgets('не наш тип ошибки (StateError): сырого текста нет', (tester) async {
    final (t, texts) = await _pumpError(tester, AppLocale.ru, StateError('boom-детали'));

    for (final s in texts) {
      expect(s, isNot(contains('boom')), reason: 'текст исключения попал в окно: «$s»');
    }
    expect(texts, contains(t.errors.unexpected));
  });
}
