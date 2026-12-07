// T-027, находка шага 7 (второй заход), п. 2а: окно шагов телефона называет приложение так, как его видно в списке телефона
// (подпись значка: у β «PXLLNET β», у выпуска «PXLLNET»), а не строкой с зашитым брендом. Заголовок и текст окна — имя сборки.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/fallback_localizations.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/background_guard/background_guard.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _buildInfo(String mode, String label) async {
  const ch = MethodChannel('test/guard_build_info');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
    ch,
    (call) async => {'mode': mode, 'application_id': 'x', 'peer_app_id': 'y', 'version_name': '1', 'app_label': label},
  );
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
    BuildInfo.resetCacheForTest();
  });
  BuildInfo.resetCacheForTest();
  await BuildInfo.read(channel: ch, android: true, force: true);
}

/// Окно шагов, как его видит человек, на языке [locale]; [oem] — какой телефон (xiaomi, huawei, oppo, vivo).
Future<void> _openSheet(WidgetTester tester, {required AppLocale locale, String oem = 'xiaomi'}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWith((ref) async => prefs),
      translationsProvider.overrideWith((ref) => locale.buildTranslations()),
      backgroundStatusProvider.overrideWith((ref) async => BackgroundStatus(oem: oem, batteryOk: false, autostart: 'denied')),
    ],
  );
  addTearDown(container.dispose);
  await tester.runAsync(() async {
    await container.read(translationsProvider.future);
    await container.read(sharedPreferencesProvider.future);
    await container.read(backgroundStatusProvider.future);
  });
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: locale.flutterLocale,
        supportedLocales: AppLocaleUtils.supportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(onPressed: () => showBackgroundGuardSheet(context), child: const Text('open')),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

String _allText(WidgetTester tester) => tester.widgetList<Text>(find.byType(Text)).map((t) => t.data ?? t.textSpan?.toPlainText() ?? '').join('\n');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Xiaomi, β: «Найдите PXLLNET β», как в списке автозапуска; заголовок — PXLLNET', (tester) async {
    await _buildInfo(BuildInfo.modeApp, 'PXLLNET β');
    await _openSheet(tester, locale: AppLocale.ru);
    final text = _allText(tester);
    expect(text, contains('Найдите PXLLNET β (можно через поиск)'));
    expect(text, contains('Чтобы PXLLNET не отключался'));
    expect(text, isNot(contains('PIXELLNET')), reason: 'нигде в окне не должно остаться старое имя');
  });

  testWidgets('Xiaomi, выпуск: подпись «PXLLNET»', (tester) async {
    await _buildInfo(BuildInfo.modeApp, 'PXLLNET');
    await _openSheet(tester, locale: AppLocale.ru);
    final text = _allText(tester);
    expect(text, contains('Найдите PXLLNET (можно через поиск)'));
    expect(text, isNot(contains('PXLLNET β')));
    expect(text, isNot(contains('PIXELLNET')));
  });

  testWidgets('мост: имя как в его списке («PIXELLNET β»), заголовок — PIXELLNET', (tester) async {
    await _buildInfo(BuildInfo.modeBridge, 'PIXELLNET β');
    await _openSheet(tester, locale: AppLocale.ru);
    final text = _allText(tester);
    expect(text, contains('Найдите PIXELLNET β (можно через поиск)'));
    expect(text, contains('Чтобы PIXELLNET не отключался'));
    expect(text, isNot(contains('PXLLNET')));
  });

  testWidgets('подпись не прочиталась: берётся имя сборки (новое — PXLLNET)', (tester) async {
    await _buildInfo(BuildInfo.modeApp, '');
    await _openSheet(tester, locale: AppLocale.ru);
    expect(_allText(tester), contains('Найдите PXLLNET (можно через поиск)'));
  });

  for (final oem in ['huawei', 'oppo', 'vivo']) {
    testWidgets('$oem: шаг называет приложение подписью значка', (tester) async {
      await _buildInfo(BuildInfo.modeApp, 'PXLLNET β');
      await _openSheet(tester, locale: AppLocale.en, oem: oem);
      final text = _allText(tester);
      expect(text, contains('PXLLNET β'), reason: text);
      expect(text, isNot(contains('PIXELLNET')));
    });
  }

  testWidgets('английский язык: те же имена', (tester) async {
    await _buildInfo(BuildInfo.modeApp, 'PXLLNET β');
    await _openSheet(tester, locale: AppLocale.en);
    final text = _allText(tester);
    expect(text, contains('Find PXLLNET β (you can use search) and turn on the switch'));
    expect(text, contains('Keep PXLLNET running'));
    expect(text, isNot(contains('PIXELLNET')));
  });
}
