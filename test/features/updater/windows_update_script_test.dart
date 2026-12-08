import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/updater/windows_update_script.dart';

/// T-027, прогон 3 (08.12.2026): обновление Windows через `updater.bat`.
///
/// Раньше bat ждал 3 с и делал `xcopy` поверх рабочей папки: если приложение ещё не вышло или его запустили снова, файлы были
/// заняты, `xcopy` падал на середине (смесь старых и новых файлов), окно висело на `pause`. Здесь проверяется, что новый bat:
///  - ждёт выхода приложения циклом с пределом и закрывает его ещё раз перед копированием и перед подменой;
///  - собирает новую версию в папке рядом и подменяет папку переименованием, с повтором при занятости;
///  - при неудаче оставляет прежнюю версию целой (без смеси) и запускает её;
///  - пишет журнал.
/// Три слоя: (1) структура текста + мутации (ломаем текст — ворота должны заметить), (2) параметры и экранирование,
/// (3) настоящий запуск bat на Windows с подставным «приложением» (копия PING.EXE под своим именем: убивается только оно).

/// Всё, что обязано быть в тексте. Пустой список — всё на месте; иначе короткие описания, чего не хватает.
List<String> scriptProblems(String bat) {
  final problems = <String>[];
  final text = bat.replaceAll('\r\n', '\n');

  int at(Pattern p, [int start = 0]) => text.indexOf(p, start);
  bool has(Pattern p) => at(p) >= 0;

  /// Тело метки: от строки `:name` до следующей метки в начале строки.
  String? label(String name, {String? until}) {
    final start = at('\n:$name\n');
    if (start < 0) return null;
    // `until` — для метки с внутренним циклом (`:closeapp` содержит `:closeloop`)
    final next = until != null ? at('\n:$until\n', start + 2) : at(RegExp(r'\n:'), start + 2);
    return text.substring(start, next < 0 ? text.length : next);
  }

  if (bat.contains('\n') && bat.replaceAll('\r\n', '').contains('\n')) {
    problems.add('line endings: bare LF (goto/call labels may be missed)');
  }

  // 1. ожидание выхода: цикл с пределом
  final wait = label('waitexit');
  if (wait == null ||
      !wait.contains('call :checklock') ||
      !wait.contains('goto waitexit') ||
      !RegExp(r'if %N% GEQ \d+ goto forceclose').hasMatch(wait)) {
    problems.add('wait loop: no bounded wait for the app to exit');
  }
  if (has('xcopy') || has('pause') || has(RegExp('timeout /T 3'))) {
    problems.add('old pattern: xcopy / pause / fixed 3 s sleep is back');
  }

  // 2. закрытие: ограниченный повтор с taskkill, точная проверка по блокировке exe
  final close = label('closeapp', until: 'appendrobocopy');
  if (close == null || !close.contains('taskkill /F /IM "%EXE%"')) {
    problems.add('closeapp: no taskkill of the app');
  }
  if (close == null || !RegExp(r'if %K% GTR \d+ exit /b 1').hasMatch(close)) {
    problems.add('closeapp: not bounded');
  }
  final lock = label('checklock');
  if (lock == null || !lock.contains(r'>>"%DST%\%EXE%" (call )') || !lock.contains('set "LOCKED=1"')) {
    problems.add('checklock: the app is not detected by the lock on its exe');
  }

  // 3. закрыть ещё раз прямо перед копированием
  final firstClose = at('call :closeapp');
  final firstCopy = at('robocopy ');
  if (firstClose < 0 || firstCopy < 0 || firstClose > firstCopy) {
    problems.add('close before copy: the app is not closed again before copying');
  }
  if (firstClose < 0 || at('call :closeapp\nif defined LOCKED goto cannotclose') != firstClose) {
    problems.add('close before copy: no stop when the app cannot be closed');
  }

  // 4. сборка новой версии рядом, установленная папка не трогается
  if (!has('set "NEW=%DST%.pxl-new"') || !has('set "OLD=%DST%.pxl-old"')) {
    problems.add('staging: .pxl-new / .pxl-old folders next to the install folder are not defined');
  }
  final copies = RegExp(r'^robocopy .*$', multiLine: true).allMatches(text).map((m) => m.group(0)!).toList();
  if (copies.length != 2 || !copies.every((c) => c.contains('"%NEW%"'))) {
    problems.add('staging: both copies must go into %NEW%');
  }
  if (has(RegExp('robocopy "[^"]*" "%DST%"')) || has(RegExp('xcopy .*"%DST%'))) {
    problems.add('staging: something is copied straight into the install folder');
  }
  if (RegExp('if %RC% GEQ 8 goto prepfail').allMatches(text).length != 2 || !has(r'if not exist "%NEW%\%EXE%" goto prepfail')) {
    problems.add('staging: copy errors do not stop the update');
  }
  if (!has(r'if not exist "%SRC%\%EXE%" goto prepfail')) {
    problems.add('staging: no check that the new files contain the exe');
  }
  if (!has('cd /d "%SystemRoot%"') || at('cd /d "%SystemRoot%"') > at('move ')) {
    problems.add('cwd: the script must leave the install folder before renaming it');
  }

  // 5. подмена: переименование после копирования, повтор с закрытием, предел
  final swap = label('swap');
  final moveAway = at('move "%DST%" "%OLD%"');
  final moveIn = at('move "%NEW%" "%DST%"');
  final staged = at(r'if not exist "%NEW%\%EXE%" goto prepfail');
  if (moveAway < 0 || moveIn < 0 || staged < 0 || moveAway < staged || moveIn < moveAway) {
    problems.add('swap: the folders must be swapped by renaming, after the new version is complete');
  }
  if (swap == null ||
      !swap.contains('call :closeapp') ||
      swap.indexOf('call :closeapp') > swap.indexOf('move "%DST%" "%OLD%"') ||
      !swap.contains('goto swap\n') ||
      !RegExp(r'if %S% GEQ \d+ goto swapfail').hasMatch(swap)) {
    problems.add('swap: no bounded retry that closes the app again');
  }

  // 6. откат и «прежняя версия остаётся и запускается»
  if (!has(RegExp(r'move "%NEW%" "%DST%" > nul 2>&1\nif errorlevel 1 goto rollback'))) {
    problems.add('rollback: a failed second rename does not lead to rollback');
  }
  final rollback = label('rollback');
  if (rollback == null || !rollback.contains('move "%OLD%" "%DST%"') || !rollback.contains('goto startapp')) {
    problems.add('rollback: the previous folder is not put back and started');
  }
  for (final name in ['swapfail', 'prepfail']) {
    final body = label(name);
    if (body == null || !body.contains('goto startapp')) problems.add('failure path $name: the previous version is not started');
  }
  final start = label('startapp');
  if (start == null || !start.contains(r'start "" /D "%DST%" "%DST%\%EXE%"')) {
    problems.add('startapp: the app is not started from its own folder');
  }
  if (!has('if not exist "%DST%" if exist "%OLD%" call :restoreold')) {
    problems.add('restore: an interrupted earlier run is not repaired');
  }

  // 7. журнал и уборка
  if (!has('>>"%LOG%" echo') || !has('call :log "RESULT: %RESULT%"')) problems.add('log: no log / no result line');
  if (!has('(goto) 2>nul & del "%~f0"')) problems.add('cleanup: the script does not delete itself');
  return problems;
}

String build({
  String sourceRoot = r'C:\Users\Test User\AppData\Local\Temp\pixellnet-update\extracted',
  String installDir = r'C:\Program Files\PIXELLNET',
  String exeName = 'pixellnet.exe',
  String workDir = r'C:\Users\Test User\AppData\Local\Temp\pixellnet-update',
  String logPath = r'C:\Users\Test User\AppData\Roaming\PixellNet\PIXELLNET\update-windows.log',
  int waitExitSeconds = 20,
  int closeAttempts = 10,
  int swapAttempts = 10,
}) =>
    buildWindowsUpdateScript(
      sourceRoot: sourceRoot,
      installDir: installDir,
      exeName: exeName,
      workDir: workDir,
      logPath: logPath,
      waitExitSeconds: waitExitSeconds,
      closeAttempts: closeAttempts,
      swapAttempts: swapAttempts,
    );

void main() {
  group('текст updater.bat: всё на месте', () {
    test('исправный скрипт проходит все проверки', () {
      expect(scriptProblems(build()), isEmpty);
    });

    test('пути подставлены в кавычках, пробелы и скобки в пути не ломают структуру', () {
      final bat = build(installDir: r'C:\Program Files (x86)\PIXELLNET', sourceRoot: r'D:\Temp (1)\up date\extracted');
      expect(bat, contains(r'set "DST=C:\Program Files (x86)\PIXELLNET"'));
      expect(bat, contains(r'set "SRC=D:\Temp (1)\up date\extracted"'));
      expect(bat, contains(r'set "LOG=C:\Users\Test User\AppData\Roaming\PixellNet\PIXELLNET\update-windows.log"'));
      expect(scriptProblems(bat), isEmpty);
    });

    test('пределы из параметров попадают в текст', () {
      final bat = build(waitExitSeconds: 7, closeAttempts: 4, swapAttempts: 3);
      expect(bat, contains('if %N% GEQ 7 goto forceclose'));
      expect(bat, contains('if %K% GTR 4 exit /b 1'));
      expect(bat, contains('if %S% GEQ 3 goto swapfail'));
    });

    test('«%» в пути удваивается, замыкающий «\\» убирается, имя exe не трогается', () {
      final bat = build(installDir: r'C:\Apps\100%\PIXELLNET\', logPath: r'C:\logs\100%.log');
      expect(bat, contains(r'set "DST=C:\Apps\100%%\PIXELLNET"'));
      expect(bat, contains(r'set "LOG=C:\logs\100%%.log"'));
    });

    test('кавычка или перевод строки в пути, корень диска и нулевые пределы отвергаются', () {
      expect(() => build(installDir: 'C:\\Pro"gram'), throwsArgumentError);
      expect(() => build(sourceRoot: 'C:\\a\nb'), throwsArgumentError);
      expect(() => build(installDir: r'C:\'), throwsArgumentError);
      expect(() => build(installDir: 'C:'), throwsArgumentError);
      expect(() => build(waitExitSeconds: 0), throwsArgumentError);
      expect(() => build(swapAttempts: 0), throwsArgumentError);
    });

    test('концы строк CRLF, символов вне ASCII в тексте нет (кроме подставленных путей)', () {
      final bat = build();
      expect(bat.contains('\r\n'), isTrue);
      expect(bat.replaceAll('\r\n', '').contains('\n'), isFalse);
      expect(bat.codeUnits.every((c) => c < 128), isTrue);
    });
  });

  group('мутации: поломанный текст ворота должны заметить', () {
    final good = build().replaceAll('\r\n', '\n');
    final mutations = <String, (String, String, String)>{
      // имя: (что заменить, на что, что должно быть названо в проблемах)
      'нет цикла ожидания выхода': ('goto waitexit\n', 'rem\n', 'wait loop'),
      'ожидание без предела': ('if %N% GEQ 20 goto forceclose', 'rem', 'wait loop'),
      'вернулся xcopy': (':cleanup\n', ':cleanup\nxcopy /Y /E /Q /I "%SRC%\\*" "%DST%\\" > nul\n', 'old pattern'),
      'вернулся pause': (':cleanup\n', ':cleanup\npause\n', 'old pattern'),
      'нет повторного закрытия перед копированием': ('rem 2. close it again right before copying (it may have been started again, e.g. from a shortcut)\n:closeagain\ncall :closeapp\n', ':closeagain\nrem\n', 'close before copy'),
      'закрытие не останавливает обновление': ('call :closeapp\nif defined LOCKED goto cannotclose\n\nrem 3.', 'call :closeapp\n\nrem 3.', 'close before copy'),
      'taskkill убран': ('taskkill /F /IM "%EXE%"', 'rem', 'closeapp'),
      'закрытие без предела': ('if %K% GTR 10 exit /b 1', 'rem', 'closeapp'),
      'приложение не определяется по блокировке exe': ('set "LOCKED=1"', 'rem', 'checklock'),
      'копия сразу в рабочую папку': ('robocopy "%SRC%" "%NEW%" /E', 'robocopy "%SRC%" "%DST%" /E', 'staging'),
      'ошибки копирования игнорируются': ('if %RC% GEQ 8 goto prepfail', 'rem', 'staging'),
      'нет проверки exe в новых файлах': (r'if not exist "%SRC%\%EXE%" goto prepfail', 'rem', 'staging'),
      'подмена без закрытия приложения': ('rem 4. swap: the old folder becomes .pxl-old, the new one takes its place (retry while the folder is in use)\nset /a S=0\n:swap\ncall :closeapp\n', 'set /a S=0\n:swap\nrem\n', 'swap'),
      'подмена без повтора': ('goto swap\n', 'goto swapfail\n', 'swap'),
      'подмена без предела': ('if %S% GEQ 10 goto swapfail', 'rem', 'swap'),
      'откат не вызывается': ('if errorlevel 1 goto rollback', 'rem', 'rollback'),
      'откат не возвращает старую папку': ('move "%OLD%" "%DST%" > nul 2>&1\ngoto startapp', 'goto startapp', 'rollback'),
      'при занятой папке прежняя версия не запускается': (':swapfail\ncall :log "ERROR: the install folder stayed in use, keeping the previous version"\ngoto startapp', ':swapfail\ncall :log "x"\ngoto cleanup', 'swapfail'),
      'при ошибке копирования прежняя версия не запускается': (':prepfail\ncall :log "ERROR: could not prepare the new version (see the lines above), keeping the previous version"\ngoto startapp', ':prepfail\ncall :log "x"\ngoto cleanup', 'prepfail'),
      'приложение запускается из чужой текущей папки': (r'start "" /D "%DST%" "%DST%\%EXE%"', r'start "" "%DST%\%EXE%"', 'startapp'),
      'не очищены остатки прерванного запуска': ('if not exist "%DST%" if exist "%OLD%" call :restoreold', 'rem', 'restore'),
      'скрипт остаётся в папке установки (cwd)': ('cd /d "%SystemRoot%"', 'rem', 'cwd'),
      'нет итога в журнале': ('call :log "RESULT: %RESULT%"', 'rem', 'log'),
      'скрипт не удаляет себя': ('(goto) 2>nul & del "%~f0"', 'rem', 'cleanup'),
    };

    for (final entry in mutations.entries) {
      test(entry.key, () {
        final (from, to, expected) = entry.value;
        expect(good, contains(from), reason: 'эталон изменился — обновите мутацию');
        final mutated = good.replaceAll(from, to);
        expect(mutated, isNot(good));
        final problems = scriptProblems(mutated.replaceAll('\n', '\r\n'));
        expect(problems, isNotEmpty, reason: 'ворота не заметили поломку: ${entry.key}');
        expect(problems.join('\n'), contains(expected));
      });
    }

    test('LF вместо CRLF замечается', () {
      expect(scriptProblems(good), contains(startsWith('line endings')));
    });
  });

  group('настоящий запуск bat (только Windows)', () {
    final onWindows = Platform.isWindows;
    final rnd = Random();
    late Directory root;
    late String exeName;
    final spawned = <Process>[];

    setUp(() {
      if (!onWindows) return;
      root = Directory.systemTemp.createTempSync('pxl-upd-');
      // уникальное имя «приложения»: updater убивает только его
      exeName = 'pxlfake-${rnd.nextInt(1 << 30)}.exe';
      for (final d in ['inst/sub', 'src/sub', 'work']) {
        Directory('${root.path}/$d').createSync(recursive: true);
      }
      File('${root.path}/inst/a.txt').writeAsStringSync('old');
      File('${root.path}/inst/extra.txt').writeAsStringSync('only-in-old');
      File('${root.path}/inst/sub/c.txt').writeAsStringSync('old-c');
      File('${root.path}/src/a.txt').writeAsStringSync('new');
      File('${root.path}/src/b.txt').writeAsStringSync('new-b');
      File('${root.path}/src/sub/c.txt').writeAsStringSync('new-c');
      final ping = '${Platform.environment['SystemRoot']}\\System32\\PING.EXE';
      File(ping).copySync('${root.path}/inst/$exeName');
      File(ping).copySync('${root.path}/src/$exeName');
    });

    tearDown(() {
      if (!onWindows) return;
      for (final p in spawned) {
        p.kill();
      }
      spawned.clear();
      try {
        root.deleteSync(recursive: true);
      } catch (_) {}
      for (final suffix in ['.pxl-new', '.pxl-old']) {
        try {
          Directory('${root.path}\\inst$suffix').deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    String p(String rel) => '${root.path}\\${rel.replaceAll('/', '\\')}';
    String read(String rel) => File(p(rel)).readAsStringSync();
    bool exists(String rel) => File(p(rel)).existsSync() || Directory(p(rel)).existsSync();
    String log() => File(p('update.log')).existsSync() ? File(p('update.log')).readAsStringSync() : '';
    List<String> logLines() => log().split('\n').where((l) => l.startsWith('[')).toList();

    Future<Process> startApp() async {
      final app = await Process.start(p('inst/$exeName'), ['-t', '127.0.0.1']);
      spawned.add(app);
      // exit-коды читать не нужно, но потоки надо слить, иначе процесс может повиснуть на полном буфере
      unawaited(app.stdout.drain<void>());
      unawaited(app.stderr.drain<void>());
      await Future<void>.delayed(const Duration(milliseconds: 700));
      return app;
    }

    /// Запускает bat так же, как приложение (`cmd /C start "" /MIN cmd /C bat`), но с `/WAIT`, чтобы дождаться конца.
    Future<void> runUpdate({int waitExitSeconds = 3, int closeAttempts = 3, int swapAttempts = 3}) async {
      final bat = File(p('work/updater.bat'));
      bat.writeAsStringSync(buildWindowsUpdateScript(
        sourceRoot: p('src'),
        installDir: p('inst'),
        exeName: exeName,
        workDir: p('work'),
        logPath: p('update.log'),
        waitExitSeconds: waitExitSeconds,
        closeAttempts: closeAttempts,
        swapAttempts: swapAttempts,
      ));
      await Process.run('cmd.exe', ['/C', 'start', '""', '/WAIT', '/MIN', 'cmd.exe', '/C', bat.path]).timeout(const Duration(seconds: 60));
      expect(exists('work'), isFalse, reason: 'работа окончена: папка и bat убраны');
    }

    void expectNothingLeft() {
      expect(exists('inst.pxl-new'), isFalse, reason: 'остаток подготовленной папки');
      expect(exists('inst.pxl-old'), isFalse, reason: 'остаток старой папки');
    }

    final skip = onWindows ? null : 'нужен Windows (cmd, robocopy, ping)';

    test('приложение не запущено: файлы заменены, лишнее из старой папки сохранено, остатков нет, запуск и итог в журнале', () async {
      await runUpdate();
      expect(read('inst/a.txt').trim(), 'new');
      expect(read('inst/b.txt').trim(), 'new-b');
      expect(read('inst/sub/c.txt').trim(), 'new-c');
      expect(read('inst/extra.txt').trim(), 'only-in-old', reason: 'файл, которого нет в архиве (деинсталлятор и т. п.), не теряется');
      expectNothingLeft();
      expect(log(), contains('RESULT: updated'));
      expect(log(), contains('starting $exeName'));
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('приложение запущено и не выходит: bat закрывает его, потом обновляет', () async {
      final app = await startApp();
      await runUpdate(waitExitSeconds: 2);
      await app.exitCode.timeout(const Duration(seconds: 5));
      expect(read('inst/a.txt').trim(), 'new');
      expectNothingLeft();
      expect(log(), contains('did not exit in 2 s, closing it'));
      expect(log(), contains('closing $exeName'));
      expect(log(), contains('RESULT: updated'));
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('приложение выходит само во время ожидания: принудительного закрытия нет', () async {
      final app = await startApp();
      unawaited(Future<void>.delayed(const Duration(milliseconds: 1500)).then((_) => app.kill()));
      await runUpdate(waitExitSeconds: 15);
      expect(read('inst/a.txt').trim(), 'new');
      expect(log(), contains('the app has exited'));
      expect(log(), isNot(contains('closing $exeName')));
      expectNothingLeft();
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('папка установки занята (чей-то процесс стоит в ней): прежняя версия цела, смеси нет, она же запущена', () async {
      // процесс с текущей папкой внутри установки: переименовать папку нельзя; он не «приложение», его не закрывают
      final holder = await Process.start('${Platform.environment['SystemRoot']}\\System32\\PING.EXE', ['-t', '127.0.0.1'],
          workingDirectory: p('inst'));
      spawned.add(holder);
      unawaited(holder.stdout.drain<void>());
      unawaited(holder.stderr.drain<void>());
      await Future<void>.delayed(const Duration(milliseconds: 500));

      await runUpdate(swapAttempts: 2);

      expect(read('inst/a.txt').trim(), 'old', reason: 'прежние файлы целы');
      expect(read('inst/sub/c.txt').trim(), 'old-c');
      expect(exists('inst/b.txt'), isFalse, reason: 'ни одного нового файла в рабочей папке — смеси нет');
      expectNothingLeft();
      expect(log(), contains('it is in use (attempt 2 of 2)'));
      expect(log(), contains('keeping the previous version'));
      expect(log(), contains('RESULT: previous version kept'));
      expect(log(), contains('starting $exeName'), reason: 'прежняя версия запускается');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('прерванный прошлый запуск (папки установки нет, есть .pxl-old): сначала возвращается, потом обновляется', () async {
      Directory(p('inst')).renameSync(p('inst.pxl-old'));
      await runUpdate();
      expect(read('inst/a.txt').trim(), 'new');
      expect(read('inst/extra.txt').trim(), 'only-in-old');
      expect(log(), contains('the install folder is missing, restoring the previous one'));
      expectNothingLeft();
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('в новых файлах нет exe: ничего не копируется, прежняя версия остаётся и запускается', () async {
      File(p('src/$exeName')).deleteSync();
      await runUpdate();
      expect(read('inst/a.txt').trim(), 'old');
      expect(exists('inst/b.txt'), isFalse);
      expectNothingLeft();
      expect(log(), contains('RESULT: previous version kept'));
      expect(logLines().where((l) => l.contains('copying the new version')), isEmpty);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));
  });
}
