import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/model/environment.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-027, шаг 7в: сборка для профиля ядра (`--dart-define=PIXELLNET_PPROF=true`, вход CI `pprof`).
///
/// Тест гоняется ДВАЖДЫ (Build Android, шаг «pprof build tests»): без определения и с ним. Свой собственный `bool.fromEnvironment`
/// стоит здесь, а не берётся из `Environment`: так видно, что определение вообще доходит до сборки и что `Environment.pprof` его читает.
///   flutter test test/core/model/environment_pprof_test.dart
///   flutter test --dart-define=PIXELLNET_PPROF=true test/core/model/environment_pprof_test.dart
const bool _defined = bool.fromEnvironment('PIXELLNET_PPROF');

String _read(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n');

Future<ProviderContainer> _container(Environment env, Map<String, Object> saved) async {
  SharedPreferences.setMockInitialValues(saved);
  final c = ProviderContainer(overrides: [environmentProvider.overrideWithValue(env)]);
  addTearDown(c.dispose);
  await c.read(sharedPreferencesProvider.future);
  return c;
}

void main() {
  group('определение PIXELLNET_PPROF', () {
    test('Environment.pprof читает именно его (без определения — false, с ним — true)', () {
      expect(Environment.pprof, _defined);
    });

    test('метка для CI: строка есть только у сборки с pprof, пустая у обычной', () {
      expect(Environment.pprofMarker, _defined ? 'PIXELLNET-PPROF-BUILD' : '');
    });

    test('метку ищет scripts/ci_check_pprof.sh — строка в нём та же, что в коде', () {
      final script = _read('scripts/ci_check_pprof.sh');
      expect(script, contains('MARKER="PIXELLNET-PPROF-BUILD"'));
      // значение метки в коде — ровно одно, в environment.dart
      final env = _read('lib/core/model/environment.dart');
      expect('PIXELLNET-PPROF-BUILD'.allMatches(env).length, 1);
    });
  });

  group('отладка ядра по умолчанию', () {
    test('режим разработки — всегда включена, как и было', () {
      expect(Environment.debugModeDefault(Environment.dev, pprofBuild: false), isTrue);
      expect(Environment.debugModeDefault(Environment.dev, pprofBuild: true), isTrue);
    });

    test('обычная сборка (prod) без pprof — выключена; сборка с pprof — включена', () {
      expect(Environment.debugModeDefault(Environment.prod, pprofBuild: false), isFalse);
      expect(Environment.debugModeDefault(Environment.prod, pprofBuild: true), isTrue);
    });

    test('без явного параметра берётся определение сборки', () {
      expect(Environment.debugModeDefault(Environment.prod), _defined);
    });

    test('настройка debug_mode у prod: по умолчанию как определение, у dev — включена', () async {
      final prod = await _container(Environment.prod, {});
      expect(prod.read(debugModeNotifierProvider), _defined);
      final dev = await _container(Environment.dev, {});
      expect(dev.read(debugModeNotifierProvider), isTrue);
    });
  });

  group('enforceDebugModeForPprof (шаг bootstrap)', () {
    test('сборка с pprof: сохранённое «выключено» не мешает — отладка включается и записывается', () async {
      final c = await _container(Environment.prod, {'debug_mode': false});
      expect(c.read(debugModeNotifierProvider), isFalse, reason: 'до шага настройка стоит «выключено»');
      await enforceDebugModeForPprof(c, pprofBuild: true);
      expect(c.read(debugModeNotifierProvider), isTrue);
      expect(c.read(sharedPreferencesProvider).requireValue.getBool('debug_mode'), isTrue, reason: 'записано, а не только в памяти');
    });

    test('сборка с pprof: уже включено — ничего не переписывается', () async {
      final c = await _container(Environment.prod, {'debug_mode': true});
      await enforceDebugModeForPprof(c, pprofBuild: true);
      expect(c.read(debugModeNotifierProvider), isTrue);
    });

    test('обычная сборка: шаг не трогает ни выключенное, ни включённое человеком', () async {
      final off = await _container(Environment.prod, {'debug_mode': false});
      await enforceDebugModeForPprof(off, pprofBuild: false);
      expect(off.read(debugModeNotifierProvider), isFalse);
      expect(off.read(sharedPreferencesProvider).requireValue.getBool('debug_mode'), isFalse);
      final on = await _container(Environment.prod, {'debug_mode': true});
      await enforceDebugModeForPprof(on, pprofBuild: false);
      expect(on.read(debugModeNotifierProvider), isTrue);
    });

    test('без параметра шаг следует определению сборки', () async {
      final c = await _container(Environment.prod, {'debug_mode': false});
      await enforceDebugModeForPprof(c);
      expect(c.read(debugModeNotifierProvider), _defined);
    });
  });

  group('ворота по исходникам: pprof не просачивается в обычную сборку', () {
    test('метка pprofMarker используется только в bootstrap.dart — под условием Environment.pprof', () {
      final users = <String>[];
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
        if (!f.path.endsWith('.dart')) continue;
        final text = _read(f.path);
        if (text.contains('pprofMarker') && !f.path.replaceAll('\\', '/').endsWith('lib/core/model/environment.dart')) {
          users.add(f.path.replaceAll('\\', '/'));
        }
      }
      expect(users, ['lib/bootstrap.dart']);
      final boot = _read('lib/bootstrap.dart');
      final at = boot.indexOf('Environment.pprofMarker');
      expect(at, greaterThan(0));
      final guard = boot.lastIndexOf('if (Environment.pprof) {', at);
      expect(guard, greaterThan(0), reason: 'без условия метка попала бы в снимок обычной сборки');
      expect(at - guard, lessThan(200), reason: 'метка — внутри этого же условия');
    });

    test('определение читают только Environment и этот тест; точки входа о нём не знают', () {
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
        if (!f.path.endsWith('.dart')) continue;
        final p = f.path.replaceAll('\\', '/');
        final has = _read(f.path).contains('PIXELLNET_PPROF');
        // строка с именем определения — только в environment.dart (и в комментариях bootstrap.dart)
        if (p != 'lib/core/model/environment.dart') {
          final code = _read(f.path).split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');
          expect(code.contains('fromEnvironment("PIXELLNET_PPROF")'), isFalse, reason: p);
          expect(code.contains("fromEnvironment('PIXELLNET_PPROF')"), isFalse, reason: p);
        }
        if (p == 'lib/main_prod.dart' || p == 'lib/main.dart') expect(has, isFalse, reason: p);
      }
    });

    test('bootstrap зовёт шаг до выбора уровня журнала, и debug учитывает сборку с pprof', () {
      final boot = _read('lib/bootstrap.dart');
      final step = boot.indexOf('await enforceDebugModeForPprof(container);');
      final debug = boot.indexOf('final debug = container.read(debugModeNotifierProvider)');
      expect(step, greaterThan(0));
      expect(debug, greaterThan(step));
      expect(boot.substring(debug, boot.indexOf(';', debug)), contains('Environment.pprof'));
    });
  });
}
