/// Имя приложения у людей (T-027, находки шага 7: Р-20, 28.11 — у людей новое приложение называется PXLLNET).
///
/// Одни и те же исходники собираются как новое приложение (`com.pxllnet.app`, режим `app`), как мост (`com.pixellnet.vpn`, режим
/// `bridge`) и как Windows/iOS. Мост, Windows и iOS остаются PIXELLNET, поэтому имя нельзя «зашить» в переводы: в переводах
/// оно везде написано латиницей `PIXELLNET` (так у моста и в тексте для других людей), а там, где текст говорит об ЭТОМ
/// приложении, имя подставляется при показе ([BrandedText.branded]).
///
/// Какие тексты подставляются, а какие нет — по смыслу:
/// - подставляются: шапка и «О программе», окна «Чтобы … не отключался» и баннер, раздельное подключение, подсказка про
///   экономию батареи, заголовок окна в списке недавних (`MaterialApp.title`); «Поделиться» и приглашения (В-6, 08.12:
///   текст, тема сообщения, плитки «Ключ для …», приглашение друга, в том числе текст с сервера `invite_text`);
/// - окно шагов телефона (Xiaomi и др.) называет приложение так, как его пишет список телефона — подписью значка
///   ([AppName.label], `getApplicationLabel`: у β «PXLLNET β», у выпуска «PXLLNET»);
/// - не подставляются: тексты про старое приложение и мост (`ui.migration.*`, `ui.bridge.*`), адреса и схемы
///   (`pixellnet.com`, `pixellnet://`, `download.pixellnet.com`), Windows-тексты, отчёт для поддержки (`developer_page.dart`).
///   Подставляет не «Поделиться» целиком, а только имя: у моста (`com.pixellnet.vpn`) оно остаётся PIXELLNET.
library;

import 'package:flutter/painting.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';

abstract final class AppName {
  /// Имя нового приложения (Р-20).
  static const String newName = 'PXLLNET';

  /// Имя в переводах: у моста, Windows и iOS оно же — настоящее.
  static const String legacyName = 'PIXELLNET';

  /// Имя ЭТОЙ сборки: новое Android-приложение — [newName]; мост, Windows, iOS и «Kotlin не ответил» — [legacyName].
  /// Режим сборки решает Gradle (`BuildInfo`), а не имя пакета и не константа.
  static String get display => (BuildInfo.cached?.isApp ?? false) ? newName : legacyName;

  /// Как телефон пишет имя приложения в своих списках («Автозапуск», «Контроль активности»): подпись значка.
  /// Не прочиталась — [display].
  static String get label {
    final l = BuildInfo.cached?.appLabel.trim() ?? '';
    return l.isEmpty ? display : l;
  }

  /// [text] с именем из перевода, заменённым на [name] (по умолчанию [display]).
  static String brand(String text, {String? name}) => text.replaceAll(legacyName, name ?? display);
}

extension BrandedText on String {
  /// Текст перевода про ЭТО приложение: `PIXELLNET` → имя сборки ([AppName.display]).
  String get branded => AppName.brand(this);

  /// То же, но имя — как в списках телефона ([AppName.label]).
  String get brandedAsLabel => AppName.brand(this, name: AppName.label);
}

extension BrandedSpan on TextSpan {
  /// Текст с разметкой (`t.intro.info(...)`): имя заменяется в каждом куске, стиль и нажатия остаются.
  TextSpan get branded => TextSpan(
    text: text?.branded,
    children: children?.map((c) => c is TextSpan ? c.branded : c).toList(),
    style: style,
    recognizer: recognizer,
    mouseCursor: mouseCursor,
    onEnter: onEnter,
    onExit: onExit,
    semanticsLabel: semanticsLabel?.branded,
    locale: locale,
    spellOut: spellOut,
  );
}
