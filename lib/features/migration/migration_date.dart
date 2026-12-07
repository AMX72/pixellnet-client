/// T-027, шаг 4 — дата окончания доступа на экране «Ключ доступа перенесён» (`ui.migration.until`).
///
/// Через `intl`; если для языка формата дат нет (таджикский, туркменский) — числом `14.12.2026` (чистовик текстов, §1).
library;

import 'package:intl/date_symbol_data_local.dart';
import 'package:intl/intl.dart';

/// Данные дат `intl` загружаются один раз; до этого дата пишется числом.
Future<bool> initMigrationDateFormats() async {
  await initializeDateFormatting();
  return true;
}

/// Строка вида «Доступ до $date.»: у ru, be и uk формат даты сам кончается точкой («30 дек. 2026 г.», «р.»), а шаблон перевода
/// добавляет свою — выходило «г..». Лишняя точка снимается; многоточие («...») не трогается.
String closeSentence(String text) => text.endsWith('..') && !text.endsWith('...') ? text.substring(0, text.length - 1) : text;

/// [ready] — данные `intl` загружены (`initMigrationDateFormats`). Нет формата для языка — число `дд.мм.гггг`.
String formatAccessDate(DateTime date, String languageCode, {required bool ready}) {
  if (ready && DateFormat.localeExists(languageCode)) {
    try {
      return DateFormat.yMMMd(languageCode).format(date);
    } on Object {
      // падаем на число ниже
    }
  }
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(date.day)}.${two(date.month)}.${date.year}';
}
