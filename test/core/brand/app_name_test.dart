// T-027, находки шага 7 (второй заход), п. 2а и 2б: имя приложения у людей.
// Новое Android-приложение — PXLLNET (Р-20, 28.11); мост, Windows, iOS — PIXELLNET. В переводах везде `PIXELLNET`, подставляется при показе.
//
// Проверки: (1) имя по режиму сборки; (2) реестр: каждая строка переводов с именем отнесена к «подставляется» или «не
// подставляется» и во всех 12 языках имя написано точно как `PIXELLNET` (иначе подстановка промолчит); (3) каждое место, где
// такая строка показывается, зовёт `.branded`; тексты про старое приложение и мост — не зовут; (4) текст с разметкой
// (`intro.info`) сохраняет стиль и нажатия; (5) «Поделиться» и приглашения (В-6): все `Share.share(...)` в `lib` — без имени
// «PIXELLNET» вручную. Сами тексты «Поделиться» по режимам — `share_name_test.dart` (рядом).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/brand/app_name.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';

const _langs = ['ru', 'en', 'az', 'be', 'hy', 'ka', 'kk', 'ky', 'tg', 'tk', 'uk', 'uz'];

/// Строки, где имя — про ЭТО приложение: показываются через `.branded` (имя сборки).
const _brandedByName = {
  'common.appTitle',
  'intro.info(rich)',
  'pages.settings.general.ignoreBatteryOptimizationsMsg',
  'pages.settings.routing.generalOptions.perAppProxy.modes.allMsg',
  'pages.settings.routing.generalOptions.perAppProxy.modes.proxyMsg',
  'pages.settings.routing.generalOptions.perAppProxy.modes.bypassMsg',
  'ui.perApp.offTitle',
  'ui.perApp.offHint',
  'ui.perApp.includeTitle',
  'ui.perApp.includeHint',
  'ui.perApp.excludeTitle',
  'ui.perApp.excludeHint',
  'ui.guard.banner',
  'ui.guard.sheetTitle',
  'ui.guard.sheetDone',
  'ui.guard.sheetText',
  'ui.home.bgHint',
  // «Поделиться» и приглашения (В-6, 08.12): в новом приложении подписываем PXLLNET, ссылки прежние
  'ui.share.keyForApp',
  'ui.share.keyForAppHint',
  'ui.share.keyForAppSheetSubtitle',
  'ui.share.appPreamble',
  'ui.share.referralSubject',
};

/// То же, но у строки есть параметры (`$url`, `$link`): имя подставляется ПОСЛЕ параметров — `t.ui.share.appText(url: …).branded`.
const _brandedWithArgs = {
  'ui.share.appText',
  'ui.share.inviteText',
};

/// Строки окна шагов телефона: имя — как в списке телефона (подпись значка), `.brandedAsLabel`.
const _brandedByLabel = {
  'ui.guard.autostartHint',
  'ui.guard.launchHint',
  'ui.guard.switchHint',
  'ui.guard.allowBgHint',
};

/// Строки, где имя НЕ подставляется — и почему.
const _kept = {
  // про старое приложение и переименование: речь именно о PIXELLNET
  'ui.migration.newName': 'старое имя названо рядом с новым',
  'ui.migration.oldFoundTitle': 'про старое приложение',
  'ui.migration.oldFoundText': 'про старое приложение',
  'ui.migration.openPixellnet': 'кнопка открывает старое приложение',
  'ui.migration.formerly': 'старое имя названо рядом с новым',
  'ui.migration.appLabelOld': 'подпись старого приложения, если телефон её не отдал',
  'ui.bridge.title': 'только мост: «PIXELLNET теперь называется PXLLNET»',
  // только Windows / нигде не показывается
  'errors.singbox.missingPrivilegeMsg': 'только Windows',
  'pages.settings.routing.routeRule.rule.outbound(map).proxy': 'выбор правила маршрута у Hiddify, нигде не показывается',
};

Map<String, String> _flatten(Object? node, [String path = '']) {
  final out = <String, String>{};
  if (node is Map) {
    node.forEach((k, v) => out.addAll(_flatten(v, path.isEmpty ? '$k' : '$path.$k')));
  } else if (node is String) {
    out[path] = node;
  }
  return out;
}

Map<String, String> _load(String lang) {
  var text = utf8.decode(File('assets/translations/$lang.i18n.json').readAsBytesSync());
  if (text.startsWith('﻿')) text = text.substring(1);
  return _flatten(jsonDecode(text));
}

/// Адреса и имена ботов — не имя приложения.
String _withoutAddresses(String s) => s.replaceAll(RegExp('pixellnet(\\.com|_bot|_support|://)', caseSensitive: false), '');

Future<void> _setBuildInfo(String mode, {String label = ''}) async {
  const ch = MethodChannel('test/build_info');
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('имя по режиму сборки', () {
    test('Kotlin ещё не отвечал или ответил «не наше» — PIXELLNET (мост, Windows, iOS)', () {
      BuildInfo.resetCacheForTest();
      expect(AppName.display, 'PIXELLNET');
      expect('Через PIXELLNET'.branded, 'Через PIXELLNET');
    });

    test('новое приложение — PXLLNET; мост — PIXELLNET', () async {
      await _setBuildInfo(BuildInfo.modeApp);
      expect(AppName.display, 'PXLLNET');
      expect('Чтобы PIXELLNET не отключался'.branded, 'Чтобы PXLLNET не отключался');
      await _setBuildInfo(BuildInfo.modeBridge);
      expect(AppName.display, 'PIXELLNET');
      expect('Чтобы PIXELLNET не отключался'.branded, 'Чтобы PIXELLNET не отключался');
    });

    test('подпись как в списке телефона: у β «PXLLNET β», у выпуска «PXLLNET»; не прочиталась — имя сборки', () async {
      await _setBuildInfo(BuildInfo.modeApp, label: 'PXLLNET β');
      expect(AppName.label, 'PXLLNET β');
      expect('Найдите PIXELLNET (можно через поиск)'.brandedAsLabel, 'Найдите PXLLNET β (можно через поиск)');
      await _setBuildInfo(BuildInfo.modeApp, label: 'PXLLNET');
      expect('Найдите PIXELLNET'.brandedAsLabel, 'Найдите PXLLNET');
      await _setBuildInfo(BuildInfo.modeApp);
      expect(AppName.label, 'PXLLNET', reason: 'пусто — имя сборки');
      await _setBuildInfo(BuildInfo.modeApp, label: '   ');
      expect(AppName.label, 'PXLLNET', reason: 'одни пробелы — тоже пусто');
      BuildInfo.resetCacheForTest();
      expect(AppName.label, 'PIXELLNET');
    });

    test('адреса и схемы замена не трогает', () async {
      await _setBuildInfo(BuildInfo.modeApp);
      const s = 'pixellnet.com, t.me/pixellnet_bot, pixellnet://import, https://download.pixellnet.com';
      expect(s.branded, s, reason: 'в адресах имя строчными, а замена ищет заглавные');
    });
  });

  group('реестр строк с именем во всех 12 языках', () {
    final all = {for (final l in _langs) l: _load(l)};

    test('в каждом языке одни и те же ключи несут имя, и написано оно точно `PIXELLNET`', () {
      final perLang = <String, Set<String>>{};
      for (final l in _langs) {
        final keys = <String>{};
        all[l]!.forEach((path, text) {
          final rest = _withoutAddresses(text);
          final hits = RegExp('pixellnet', caseSensitive: false).allMatches(rest).map((m) => m.group(0)!).toList();
          if (hits.isEmpty) return;
          keys.add(path);
          expect(hits.every((h) => h == 'PIXELLNET'), isTrue, reason: '$l $path: имя написано иначе, чем PIXELLNET («${hits.join(', ')}») — подстановка его не найдёт');
        });
        perLang[l] = keys;
      }
      // en: «Checked apps connect directly» — переведено без имени; остальные языки совпадают с ru
      const exempt = {'en': {'pages.settings.routing.generalOptions.perAppProxy.modes.bypassMsg'}};
      for (final l in _langs) {
        expect(perLang[l], perLang['ru']!.difference(exempt[l] ?? {}), reason: '$l: набор строк с именем не такой, как в ru');
      }
    });

    test('каждая такая строка отнесена к «подставляется» или «не подставляется», и ни одна лишняя в реестре не стоит', () {
      final found = <String>{};
      for (final l in _langs) {
        all[l]!.forEach((path, text) {
          if (RegExp('pixellnet', caseSensitive: false).hasMatch(_withoutAddresses(text))) found.add(path);
        });
      }
      final registry = {..._brandedByName, ..._brandedByLabel, ..._brandedWithArgs, ..._kept.keys};
      expect(found.difference(registry), isEmpty, reason: 'новая строка с именем: решите, подставляется ли оно (отчёт, раздел про имя)');
      expect(registry.difference(found), isEmpty, reason: 'в реестре есть строка, которой нет в переводах');
      expect(_brandedByName.intersection(_brandedByLabel), isEmpty);
      expect(_brandedByName.union(_brandedByLabel).intersection(_brandedWithArgs), isEmpty);
      expect(_brandedByName.union(_brandedByLabel).union(_brandedWithArgs).intersection(_kept.keys.toSet()), isEmpty);
    });

    test('в новом приложении у подставляемых строк на всех языках нет PIXELLNET, есть PXLLNET; у моста строка не меняется', () async {
      final paths = {..._brandedByName, ..._brandedByLabel, ..._brandedWithArgs};
      var checked = 0;
      await _setBuildInfo(BuildInfo.modeApp, label: 'PXLLNET');
      for (final l in _langs) {
        for (final path in paths) {
          final raw = all[l]![path]!;
          if (!raw.contains('PIXELLNET')) continue; // en: bypassMsg переведена без имени
          final app = _brandedByLabel.contains(path) ? raw.brandedAsLabel : raw.branded;
          expect(app.contains('PIXELLNET'), isFalse, reason: '$l $path → $app');
          expect(app.contains('PXLLNET'), isTrue, reason: '$l $path → $app');
          checked++;
        }
      }
      expect(checked, greaterThan(200), reason: '12 языков × 21 строка, без одной английской');
      await _setBuildInfo(BuildInfo.modeBridge);
      for (final l in _langs) {
        for (final path in paths) {
          final raw = all[l]![path]!;
          expect(raw.branded, raw, reason: '$l $path: у моста текст не должен меняться');
        }
      }
    });

    test('тексты про старое приложение и для других людей остаются как есть: PIXELLNET в них виден и в новом приложении', () async {
      await _setBuildInfo(BuildInfo.modeApp);
      for (final l in _langs) {
        for (final path in _kept.keys) {
          final raw = all[l]![path]!;
          expect(raw.contains('PIXELLNET'), isTrue, reason: '$l $path');
        }
      }
    });
  });

  group('места показа', () {
    final libFiles = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') &&
            !f.path.contains('${Platform.pathSeparator}gen${Platform.pathSeparator}') &&
            !f.path.endsWith('.g.dart') &&
            !f.path.endsWith('.freezed.dart'))
          f,
    ];

    // как строка адресуется в коде: хвост пути (последние два-три звена)
    String tail(String path) => switch (path) {
      'common.appTitle' => r'common\.appTitle',
      'pages.settings.general.ignoreBatteryOptimizationsMsg' => r'general\.ignoreBatteryOptimizationsMsg',
      _ when path.contains('perAppProxy.modes.') => r'perAppProxy\.modes\.' + path.split('.').last,
      _ => path.replaceAll('.', r'\.'),
    };

    test('каждое место, где показывается подставляемая строка, зовёт .branded / .brandedAsLabel', () {
      final offenders = <String>[];
      for (final path in {..._brandedByName, ..._brandedByLabel}.where((p) => !p.contains('('))) {
        final re = RegExp('${tail(path)}(?!\\.branded(AsLabel)?\\b)\\b');
        for (final f in libFiles) {
          final lines = f.readAsLinesSync();
          for (var i = 0; i < lines.length; i++) {
            final line = lines[i].trimLeft();
            if (line.startsWith('//')) continue;
            if (re.hasMatch(line)) offenders.add('${f.path}:${i + 1}  $path');
          }
        }
      }
      expect(offenders, isEmpty, reason: 'показывается без подстановки имени');
    });

    test('места найдены (проверка не пустая): у каждой подставляемой строки есть хотя бы одно место с .branded', () {
      final text = libFiles.map((f) => f.readAsStringSync()).join('\n');
      for (final path in {..._brandedByName, ..._brandedByLabel}.where((p) => !p.contains('('))) {
        expect(RegExp('${tail(path)}\\.branded(AsLabel)?\\b').hasMatch(text), isTrue, reason: path);
      }
      expect(text, contains(').branded,'), reason: 'intro.info');
    });

    test('строки с параметрами («Поделиться», приглашение) показываются как `…(…).branded`: имя — после подстановки параметров', () {
      final offenders = <String>[];
      var places = 0;
      for (final path in _brandedWithArgs) {
        final name = tail(path);
        final used = RegExp('$name\\(');
        final ok = RegExp('$name\\([^)]*\\)\\.branded\\b');
        for (final f in libFiles) {
          final lines = f.readAsLinesSync();
          for (var i = 0; i < lines.length; i++) {
            final line = lines[i].trimLeft();
            if (line.startsWith('//') || !used.hasMatch(line)) continue;
            places++;
            if (!ok.hasMatch(line)) offenders.add('${f.path}:${i + 1}  $path');
          }
        }
      }
      expect(places, greaterThanOrEqualTo(_brandedWithArgs.length), reason: 'места найдены: проверка не пустая');
      expect(offenders, isEmpty, reason: 'показывается без подстановки имени');
    });

    test('экраны переноса и моста подстановку не зовут (там имя называется как есть)', () {
      final offenders = <String>[];
      for (final f in libFiles) {
        final p = f.path.replaceAll(r'\', '/');
        if (!p.contains('lib/features/migration/')) continue;
        if (RegExp(r'\.branded(AsLabel)?\b').hasMatch(f.readAsStringSync())) offenders.add(p);
      }
      expect(offenders, isEmpty);
    });

    // «Поделиться» и приглашения (В-6). Каждый `Share.share(` в `lib` отнесён сюда; новый вызов без отнесения роняет тест.
    // Значение — что обязано стоять в аргументах (тема берётся от режима сборки, а не пишется вручную).
    const shareSites = <String, String>{
      'lib/core/brand/pixellnet_brand.dart': 'subject: shareSubject',
      'lib/features/home/widget/home_page.dart': 'PixellnetBrand.keyShareSubject(',
      'lib/features/share/widget/share_action_sheet.dart': 'PixellnetBrand.shareSubject',
      'lib/features/share/widget/share_referral_sheet.dart': 'referralSubject.branded',
    };
    // не «Поделиться»: отчёт для поддержки, тема по-английски, уходит владельцу
    const shareKept = <String, String>{'lib/features/developer/widget/developer_page.dart': 'отчёт диагностики для поддержки'};

    /// Аргументы всех `Share.share(…)` в тексте файла (по скобкам, вложенные скобки учтены).
    List<String> shareCalls(String src) {
      final out = <String>[];
      for (final m in RegExp(r'\bShare\.share\(').allMatches(src)) {
        var depth = 1;
        var i = m.end;
        while (i < src.length && depth > 0) {
          final c = src[i];
          if (c == '(') depth++;
          if (c == ')') depth--;
          i++;
        }
        out.add(src.substring(m.end, i - 1));
      }
      return out;
    }

    test('«Поделиться» (В-6): каждый Share.share отнесён, тема не пишется вручную как PIXELLNET', () {
      final found = <String, List<String>>{};
      for (final f in libFiles) {
        final calls = shareCalls(f.readAsStringSync());
        if (calls.isNotEmpty) found[f.path.replaceAll(r'\', '/')] = calls;
      }
      final known = {...shareSites.keys, ...shareKept.keys};
      expect(found.keys.toSet().difference(known), isEmpty, reason: 'новый Share.share: решите, подставляется ли имя (В-6)');
      expect(known.difference(found.keys.toSet()), isEmpty, reason: 'в реестре есть файл без Share.share');
      shareSites.forEach((file, marker) {
        for (final args in found[file]!) {
          expect(args, contains(marker), reason: '$file: в аргументах Share.share нет $marker');
          expect(args, isNot(contains('PIXELLNET')), reason: '$file: имя вручную');
          expect(args, isNot(contains('PixellnetBrand.appName')), reason: '$file: appName всегда PIXELLNET (старое приложение)');
          expect(args, isNot(contains('Constants.appName')), reason: '$file: Constants.appName всегда PIXELLNET');
        }
      });
    });

    test('«Поделиться приложением» с главного экрана и из «О программе» идёт через PixellnetBrand.shareApp', () {
      for (final file in ['lib/features/home/widget/home_page.dart', 'lib/features/about/widget/about_page.dart']) {
        final src = File(file).readAsStringSync();
        expect(src, contains('PixellnetBrand.shareApp(t)'), reason: file);
        expect(src, isNot(contains('PixellnetBrand.shareText(')), reason: '$file: текст собирается внутри shareApp');
        expect(src, isNot(contains('PixellnetBrand.appName')), reason: file);
      }
    });

    test('заголовок окна в списке недавних (MaterialApp.title) — имя сборки', () {
      final text = File('lib/features/app/widget/app.dart').readAsStringSync();
      expect(text, contains('title: AppName.display,'));
    });
  });

  group('текст с разметкой (intro.info)', () {
    test('на всех 12 языках: имя заменено, стиль и нажатия остались', () async {
      await _setBuildInfo(BuildInfo.modeApp);
      for (final l in AppLocale.values) {
        final t = await l.buildTranslations();
        final tap = TapGestureRecognizer();
        addTearDown(tap.dispose);
        final span = t
            .intro
            .info(
              tap_source: (text) => TextSpan(text: text, style: const TextStyle(color: Colors.blue), recognizer: tap),
              tap_license: (text) => TextSpan(text: text),
            )
            .branded;
        final plain = span.toPlainText();
        expect(plain.contains('PIXELLNET'), isFalse, reason: '${l.name}: $plain');
        expect(plain.contains('PXLLNET'), isTrue, reason: '${l.name}: $plain');
        var kept = false;
        span.visitChildren((s) {
          if (s is TextSpan && identical(s.recognizer, tap)) kept = s.style?.color == Colors.blue;
          return true;
        });
        expect(kept, isTrue, reason: '${l.name}: нажатие и цвет ссылки потеряны');
      }
    });

    test('у моста текст не меняется', () async {
      await _setBuildInfo(BuildInfo.modeBridge);
      final t = await AppLocale.ru.buildTranslations();
      final span = t.intro.info(tap_source: (x) => TextSpan(text: x), tap_license: (x) => TextSpan(text: x)).branded;
      expect(span.toPlainText(), contains('PIXELLNET'));
    });
  });
}
