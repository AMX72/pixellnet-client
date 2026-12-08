// В-6 (08.12.2026): «Поделиться» и приглашения в новом приложении подписаны PXLLNET (как на значке, Р-20), в мосте — PIXELLNET;
// ссылки (download.pixellnet.com, pixellnet.com/i/…, pixellnet://) остаются прежними.
//
// Проверяется то, что уходит наружу, а не строки перевода: тексты и тема, которые приложение отдаёт системному «Поделиться»
// (канал share_plus `dev.fluttercommunity.plus/share` — на Android это `EXTRA_TEXT` и `EXTRA_SUBJECT`), и тексты плиток
// «Что отправить?». Режим сборки задаёт Kotlin (`BuildInfo`), здесь он подставной. Ожидаемое значение собирается из СЫРОГО
// перевода заменой имени вручную, а не вызовом `.branded`: иначе тест подтверждал бы сам себя.
//
// Проверка проверки: «жёстко прописать одно имя» (в `AppName.display`, `PixellnetBrand.shareText`, `inviteText`,
// `shareSubject`, `keyShareSubject`, `ReferralProfile.fromJson`, плитки `keyForApp*`, `appPreamble`, `referralSubject`) —
// тест красный; список мутаций — в отчёте.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/brand/pixellnet_brand.dart';
import 'package:hiddify/core/localization/fallback_localizations.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';
import 'package:hiddify/features/share/data/referral_api_service.dart';
import 'package:hiddify/features/share/widget/share_bottom_sheet.dart';
import 'package:hiddify/features/share/widget/share_referral_sheet.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _newName = 'PXLLNET';
const _oldName = 'PIXELLNET';

/// Адреса и имена ботов — не имя приложения (как в `app_name_test.dart`).
String _withoutAddresses(String s) => s.replaceAll(RegExp('pixellnet(\\.com|_bot|_support|://)', caseSensitive: false), '');

/// Что видит человек (или получатель) в тексте `s` при режиме `app` / `bridge`: имя есть, чужого имени нет.
void _expectName(String s, {required bool isApp, required String where}) {
  final stripped = _withoutAddresses(s);
  final mine = isApp ? _newName : _oldName;
  final other = isApp ? _oldName : _newName;
  expect(stripped.contains(mine), isTrue, reason: '$where: нет «$mine» в «$s»');
  expect(stripped.contains(other), isFalse, reason: '$where: есть «$other» в «$s»');
  expect(RegExp('pixellnet|pxllnet', caseSensitive: false).allMatches(stripped).every((m) => m.group(0) == mine), isTrue,
      reason: '$where: имя в другом написании в «$s»');
}

Future<void> _setMode(String mode) async {
  const ch = MethodChannel('test/build_info');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
    ch,
    (call) async => {'mode': mode, 'application_id': 'x', 'peer_app_id': 'y', 'version_name': '1', 'app_label': ''},
  );
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
    BuildInfo.resetCacheForTest();
  });
  BuildInfo.resetCacheForTest();
  await BuildInfo.read(channel: ch, android: true, force: true);
}

/// Вызовы системного «Поделиться» (share_plus → Android `ACTION_SEND`): текст и тема, как их увидит получатель.
class _ShareSpy {
  final calls = <({String? text, String? subject})>[];

  _ShareSpy() {
    const ch = MethodChannel('dev.fluttercommunity.plus/share');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
      if (call.method == 'share') {
        final a = Map<String, dynamic>.from(call.arguments as Map);
        calls.add((text: a['text'] as String?, subject: a['subject'] as String?));
      }
      return 'dev.fluttercommunity.plus/share/unavailable';
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null));
  }
}

Map<String, dynamic> _rawShare(String lang) {
  var text = utf8.decode(File('assets/translations/$lang.i18n.json').readAsBytesSync());
  if (text.startsWith('﻿')) text = text.substring(1);
  final ui = (jsonDecode(text) as Map<String, dynamic>)['ui'] as Map<String, dynamic>;
  return ui['share'] as Map<String, dynamic>;
}

/// Сырой перевод `key` языка `lang` с именем, подставленным вручную (ожидание теста).
String _expected(String lang, String key, String name, {Map<String, String> args = const {}}) {
  var s = _rawShare(lang)[key] as String;
  args.forEach((k, v) => s = s.replaceAll('\$$k', v));
  return s.replaceAll(_oldName, name);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('языков 12 — проверка идёт по всем', () {
    expect(AppLocale.values.length, 12);
  });

  group('тексты «Поделиться» и приглашения: PixellnetBrand', () {
    for (final isApp in [true, false]) {
      final label = isApp ? 'новое приложение (PXLLNET)' : 'мост (PIXELLNET)';
      test('$label: shareText, inviteText, тема — на всех 12 языках', () async {
        await _setMode(isApp ? BuildInfo.modeApp : BuildInfo.modeBridge);
        final name = isApp ? _newName : _oldName;
        for (final l in AppLocale.values) {
          final t = await l.buildTranslations();
          final share = PixellnetBrand.shareText(t);
          _expectName(share, isApp: isApp, where: '${l.name} shareText');
          expect(share, contains('https://download.pixellnet.com'), reason: '${l.name}: ссылка скачивания должна остаться прежней');
          expect(share, _expected(l.name, 'appText', name, args: {'url': PixellnetBrand.downloadUrl}), reason: '${l.name} shareText');

          const link = 'https://pixellnet.com/i/ABC12';
          final invite = PixellnetBrand.inviteText(t, link);
          _expectName(invite, isApp: isApp, where: '${l.name} inviteText');
          expect(invite, contains(link), reason: '${l.name}: реферальная ссылка должна остаться прежней');
          expect(invite, _expected(l.name, 'inviteText', name, args: {'link': link}), reason: '${l.name} inviteText');
        }
        expect(PixellnetBrand.shareSubject, name);
        expect(PixellnetBrand.keyShareSubject('Ключ Ивана'), '$name · Ключ Ивана');
      });
    }

    test('имя берётся из режима при КАЖДОМ вызове, а не запоминается: сначала мост, потом новое', () async {
      final t = await AppLocale.ru.buildTranslations();
      await _setMode(BuildInfo.modeBridge);
      _expectName(PixellnetBrand.shareText(t), isApp: false, where: 'мост');
      await _setMode(BuildInfo.modeApp);
      _expectName(PixellnetBrand.shareText(t), isApp: true, where: 'новое');
    });

    test('Kotlin не ответил (Windows, iOS, первый кадр) — PIXELLNET, как было', () async {
      BuildInfo.resetCacheForTest();
      final t = await AppLocale.ru.buildTranslations();
      _expectName(PixellnetBrand.shareText(t), isApp: false, where: 'без режима');
      expect(PixellnetBrand.shareSubject, _oldName);
    });
  });

  group('текст приглашения с сервера (invite_text)', () {
    const link = 'https://pixellnet.com/i/ABC12';
    const server = 'Пользуюсь PIXELLNET — стабильная связь одной кнопкой. По моей ссылке — 7 дней бесплатно: $link';
    Map<String, dynamic> json(String text) => {'ref_code': 'ABC12', 'ref_link': link, 'invite_text': text};

    test('новое приложение: PXLLNET, ссылка прежняя', () async {
      await _setMode(BuildInfo.modeApp);
      final p = ReferralProfile.fromJson(json(server));
      _expectName(p.inviteText, isApp: true, where: 'сервер, новое');
      expect(p.inviteText, contains(link));
      expect(p.refLink, link);
    });

    test('мост: текст сервера как есть', () async {
      await _setMode(BuildInfo.modeBridge);
      final p = ReferralProfile.fromJson(json(server));
      expect(p.inviteText, server);
    });

    test('пустой текст остаётся пустым (тогда экран берёт свой, на языке приложения)', () async {
      await _setMode(BuildInfo.modeApp);
      expect(ReferralProfile.fromJson(json('')).inviteText, '');
      expect(ReferralProfile.fromJson({'ref_code': 'X'}).inviteText, '');
    });
  });

  group('то, что уходит в системное «Поделиться» (EXTRA_TEXT / EXTRA_SUBJECT)', () {
    for (final isApp in [true, false]) {
      final label = isApp ? 'новое приложение' : 'мост';
      test('$label: «Поделиться приложением» (главный экран и «О программе») — текст и тема, 12 языков', () async {
        await _setMode(isApp ? BuildInfo.modeApp : BuildInfo.modeBridge);
        final spy = _ShareSpy();
        final name = isApp ? _newName : _oldName;
        for (final l in AppLocale.values) {
          final t = await l.buildTranslations();
          spy.calls.clear();
          await PixellnetBrand.shareApp(t);
          expect(spy.calls, hasLength(1), reason: l.name);
          final c = spy.calls.single;
          _expectName(c.text!, isApp: isApp, where: '${l.name} текст');
          expect(c.text, contains('https://download.pixellnet.com'), reason: l.name);
          expect(c.subject, name, reason: '${l.name} тема');
        }
      });
    }
  });

  group('экраны «Поделиться»', () {
    Future<ProviderContainer> container(WidgetTester tester, AppLocale locale) async {
      final c = ProviderContainer(overrides: [translationsProvider.overrideWith((ref) => locale.buildTranslations())]);
      addTearDown(c.dispose);
      await tester.runAsync(() => c.read(translationsProvider.future));
      return c;
    }

    Widget host(ProviderContainer c, AppLocale locale, void Function(BuildContext) open) => UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        locale: locale.flutterLocale,
        supportedLocales: AppLocaleUtils.supportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: Scaffold(
          body: Builder(
            builder: (ctx) => Center(child: TextButton(onPressed: () => open(ctx), child: const Text('host-open'))),
          ),
        ),
      ),
    );

    Future<void> settle(WidgetTester tester, {int ms = 600}) async {
      await tester.pump();
      await tester.pump(Duration(milliseconds: ms));
    }

    String visibleText(WidgetTester tester) =>
        tester.widgetList<Text>(find.byType(Text)).map((w) => w.data ?? w.textSpan?.toPlainText() ?? '').join('\n');

    void bigScreen(WidgetTester tester) {
      tester.view.physicalSize = const Size(900, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
    }

    Future<void> cleanUp(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 5));
      }
    }

    for (final isApp in [true, false]) {
      final label = isApp ? 'новое приложение' : 'мост';

      testWidgets('$label: «Что отправить?» → «Ключ для …» → отправить: плитки, превью и сообщение, 12 языков', (tester) async {
        bigScreen(tester);
        await _setMode(isApp ? BuildInfo.modeApp : BuildInfo.modeBridge);
        final spy = _ShareSpy();
        final name = isApp ? _newName : _oldName;
        const deepLink = 'pixellnet://import?url=https%3A%2F%2Fpixellnet.com%2Fsub%2FTOKEN';
        for (final l in AppLocale.values) {
          spy.calls.clear();
          final c = await container(tester, l);
          await tester.pumpWidget(
            host(c, l, (ctx) => ShareBottomSheet.show(ctx, subUrl: 'https://pixellnet.com/sub/TOKEN', profileName: '')),
          );
          await tester.tap(find.text('host-open'));
          await settle(tester);

          // плитки первого окна
          final first = visibleText(tester);
          final title = _expected(l.name, 'keyForApp', name);
          final hint = _expected(l.name, 'keyForAppHint', name);
          expect(first, contains(title), reason: '${l.name} ($label): плитка «Ключ для …»');
          expect(first, contains(hint), reason: '${l.name} ($label): подпись плитки');
          _expectName(first, isApp: isApp, where: '${l.name} ($label) плитки');

          // второе окно: превью и отправка
          await tester.tap(find.text(title));
          await settle(tester);
          final second = visibleText(tester);
          expect(second, contains(title), reason: '${l.name} ($label): заголовок второго окна');
          expect(second, contains(_expected(l.name, 'keyForAppSheetSubtitle', name)), reason: '${l.name} ($label): подзаголовок второго окна');
          _expectName(second, isApp: isApp, where: '${l.name} ($label) второе окно');

          await tester.tap(find.text(_expected(l.name, 'sendViaMessenger', name)));
          await settle(tester);
          expect(spy.calls, hasLength(1), reason: '${l.name} ($label): сообщение не ушло');
          final sent = spy.calls.single;
          _expectName(sent.text!, isApp: isApp, where: '${l.name} ($label) сообщение');
          expect(sent.text, startsWith(_expected(l.name, 'appPreamble', name)), reason: '${l.name} ($label): вступление');
          expect(sent.text, endsWith(deepLink), reason: '${l.name} ($label): ссылка pixellnet:// должна остаться прежней');
          expect(sent.subject, name, reason: '${l.name} ($label): тема (имя ключа пустое — имя приложения)');
          await cleanUp(tester);
        }
      });

      testWidgets('$label: «Пригласить друга» → отправить: текст и тема, без сети (запасной текст), 12 языков', (tester) async {
        bigScreen(tester);
        SharedPreferences.setMockInitialValues({});
        await _setMode(isApp ? BuildInfo.modeApp : BuildInfo.modeBridge);
        final spy = _ShareSpy();
        final name = isApp ? _newName : _oldName;
        for (final l in AppLocale.values) {
          spy.calls.clear();
          final c = await container(tester, l);
          await tester.pumpWidget(host(c, l, (ctx) => ShareReferralSheet.show(ctx, profileName: 'Ключ')));
          await tester.tap(find.text('host-open'));
          await tester.pump(); // окно строится — начинается запрос профиля
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
          await settle(tester);

          final sendLabel = _expected(l.name, 'sendInvite', name);
          expect(find.text(sendLabel), findsOneWidget, reason: '${l.name} ($label): кнопка «Отправить приглашение»');
          expect(visibleText(tester), isNot(contains(_nameFor(!isApp))), reason: '${l.name} ($label): чужое имя на экране');

          await tester.tap(find.text(sendLabel));
          await settle(tester);
          expect(spy.calls, hasLength(1), reason: '${l.name} ($label): приглашение не ушло');
          final sent = spy.calls.single;
          final link = RegExp(r'https://pixellnet\.com/i/\w+').firstMatch(sent.text!)?.group(0);
          expect(link, isNotNull, reason: '${l.name} ($label): в приглашении нет реферальной ссылки');
          _expectName(sent.text!, isApp: isApp, where: '${l.name} ($label) приглашение');
          expect(sent.text, _expected(l.name, 'inviteText', name, args: {'link': link!}), reason: '${l.name} ($label): текст приглашения');
          expect(sent.subject, _expected(l.name, 'referralSubject', name), reason: '${l.name} ($label): тема приглашения');
          await cleanUp(tester);
        }
      });
    }
  });
}

String _nameFor(bool isApp) => isApp ? _newName : _oldName;
