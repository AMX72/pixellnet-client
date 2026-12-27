import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// T-040: проверка автозапуска (reg, schtasks) не задерживает первый экран. `lazyBootstrap` целиком в тесте не запустить (плагины,
/// ядро), поэтому проверяется порядок в самом коде: запуск сервиса - после `runApp`, без ожидания и после очистки app.log.
void main() {
  test('автозапуск проверяется после runApp и без ожидания', () {
    final code = File('lib/bootstrap.dart')
        .readAsLinesSync()
        .map((l) => l.trim())
        .where((l) => !l.startsWith('//'))
        .join('\n');
    const start = 'container.read(autoStartNotifierProvider.future)';
    expect(start.allMatches(code), hasLength(1));
    final at = code.indexOf(start);
    expect(at, greaterThan(code.indexOf('runApp(')));
    expect(at, greaterThan(code.indexOf('container.read(logRepositoryProvider.future)')));
    final line = code.substring(code.lastIndexOf('\n', at) + 1, code.indexOf('\n', at));
    expect(line, startsWith('unawaited(_safeInit('));
  });
}
