// T-027, шаг 4 (находка шага 7 от 07.12; план переезда §2.2 п. 1): порты ядра нового приложения не совпадают с портами моста и
// прежнего приложения. Два приложения на одном телефоне делят 127.0.0.1: на общих портах новое находит ядро моста
// («core is already started!»), пишет в него свои настройки и не может поднять своё.
//
// Что проверяем:
//  1. наборы: прежний — ровно то, что занимает рабочее приложение; новый — на 10 больше и ни одного общего порта;
//  2. набор выбирается РЕЖИМОМ СБОРКИ (мост и новое приложение собираются из одних исходников), на ПК и в iOS — прежний;
//  3. значения по умолчанию в настройках и то, что уходит ядру, берутся из набора; сохранённое значение человека сильнее;
//  4. перенос настроек из моста не тащит ни одного порта;
//  5. в исходниках нет числа порта вне набора (так порты и остались общими на шаге 4: их просто не искали).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';
import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/route_rules/notifier/rules_notifier.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/core_ports.dart';
import 'package:hiddify/hiddifycore/generated/v2/config/route_rule.pb.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoRules extends RulesNotifier {
  @override
  List<Rule> build() => <Rule>[];
}

Future<ProviderContainer> _container([Map<String, Object> saved = const {}]) async {
  SharedPreferences.setMockInitialValues(saved);
  final c = ProviderContainer(overrides: [rulesNotifierProvider.overrideWith(_NoRules.new)]);
  addTearDown(c.dispose);
  await c.read(sharedPreferencesProvider.future);
  return c;
}

String _src(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n');

/// Без однострочных комментариев (числа в пояснениях — не код).
String _code(String src) => src.split('\n').map((l) {
  final i = l.indexOf('//');
  return i < 0 ? l : l.substring(0, i);
}).join('\n');

BuildInfo _info(String mode) => BuildInfo(mode: mode, applicationId: '', peerAppId: '', versionName: '');

// Порты, которые занимают рабочее приложение и мост у людей (план переезда §1.3) + порт «Делиться по сети», который ядро держит само.
const _oldPorts = {17078, 17079, 12334, 12335, 12336, 12337, 16756};
const _coreLanDefault = 12338;

void main() {
  setUp(CorePorts.debugReset);
  tearDown(CorePorts.debugReset);

  group('1. наборы портов', () {
    test('прежний набор — ровно то, что занимает рабочее приложение; менять нельзя', () {
      const p = CorePorts.legacy;
      expect([p.grpcFront, p.grpcBack, p.mixed, p.tproxy, p.redirect, p.direct, p.clashApi], [17078, 17079, 12334, 12335, 12336, 12337, 16756]);
      expect(p.lanSharing, isNull, reason: 'у прежнего набора порт «Делиться по сети» не посылается: ядро берёт свои 12338');
      expect(p.all.toSet(), _oldPorts);
    });

    test('набор нового приложения: gRPC 17088/17089, порты ядра 12344…12347, Clash API 16766, «Делиться по сети» 12348', () {
      const p = CorePorts.app;
      expect([p.grpcFront, p.grpcBack], [17088, 17089]);
      expect([p.mixed, p.tproxy, p.redirect, p.direct], [12344, 12345, 12346, 12347]);
      expect(p.clashApi, 16766);
      expect(p.lanSharing, 12348);
    });

    test('новый набор не пересекается ни с одним портом старого (в том числе 12338 ядра), и внутри себя порты разные', () {
      final taken = {..._oldPorts, _coreLanDefault};
      for (final port in CorePorts.app.all) {
        expect(taken.contains(port), isFalse, reason: 'порт $port занят прежним приложением');
      }
      expect(CorePorts.app.all.toSet().length, CorePorts.app.all.length, reason: 'внутри нового набора порты не повторяются');
    });

    test('новый набор — прежний плюс 10 по каждому порту (как в плане)', () {
      const o = CorePorts.legacy;
      const n = CorePorts.app;
      expect(
        [n.grpcFront, n.grpcBack, n.mixed, n.tproxy, n.redirect, n.direct, n.clashApi, n.lanSharing],
        [o.grpcFront + 10, o.grpcBack + 10, o.mixed + 10, o.tproxy + 10, o.redirect + 10, o.direct + 10, o.clashApi + 10, _coreLanDefault + 10],
      );
    });

    test('режим → набор: только точное `app` даёт новые порты', () {
      expect(CorePorts.forMode('app'), same(CorePorts.app));
      for (final mode in ['bridge', 'none', '', 'APP', 'app ', 'oops']) {
        expect(CorePorts.forMode(mode), same(CorePorts.legacy), reason: '«$mode» — прежние порты');
      }
    });
  });

  group('2. набор этого запуска определяется режимом сборки', () {
    test('Android, режим app → порты нового приложения', () async {
      final got = await CorePorts.resolve(android: true, read: ({required force}) async => _info('app'));
      expect(got, same(CorePorts.app));
      expect(CorePorts.current, same(CorePorts.app));
    });

    test('Android, режим bridge → прежние порты (мост из этой же ветки их не меняет)', () async {
      final got = await CorePorts.resolve(android: true, read: ({required force}) async => _info('bridge'));
      expect(got, same(CorePorts.legacy));
      expect(CorePorts.current, same(CorePorts.legacy));
    });

    test('не Android (ПК, iOS) → прежние порты, режим не спрашивается', () async {
      var asked = 0;
      final got = await CorePorts.resolve(android: false, read: ({required force}) async {
        asked++;
        return _info('app');
      });
      expect(got, same(CorePorts.legacy));
      expect(asked, 0);
    });

    test('Kotlin не ответил три раза: остаются прежние порты, набор не считается определённым, следующий вызов спрашивает снова', () async {
      final forces = <bool>[];
      var answer = BuildInfo.none;
      Future<BuildInfo> read({required bool force}) async {
        forces.add(force);
        return answer;
      }

      final first = await CorePorts.resolve(android: true, read: read, pause: Duration.zero);
      expect(first, same(CorePorts.legacy));
      expect(forces, [false, true, true], reason: 'три попытки; после первой — с принудительным повтором (сбой не запоминается)');

      answer = _info('app'); // ответил позже, например при `setup()` ядра
      final second = await CorePorts.resolve(android: true, read: read, pause: Duration.zero);
      expect(second, same(CorePorts.app));
      expect(CorePorts.current, same(CorePorts.app));
    });

    test('определённый набор повторно не спрашивается и не меняется', () async {
      var asked = 0;
      Future<BuildInfo> read({required bool force}) async {
        asked++;
        return _info('app');
      }

      await CorePorts.resolve(android: true, read: read);
      await CorePorts.resolve(android: true, read: ({required force}) async => _info('bridge'));
      expect(asked, 1);
      expect(CorePorts.current, same(CorePorts.app));
    });
  });

  group('3. значения по умолчанию в настройках и то, что уходит ядру', () {
    test('новое приложение: mixed 12344, tproxy 12345, redirect 12346, direct 12347, Clash API 16766', () async {
      CorePorts.debugUse(CorePorts.app);
      final c = await _container();
      expect(c.read(ConfigOptions.mixedPort), 12344);
      expect(c.read(ConfigOptions.tproxyPort), 12345);
      expect(c.read(ConfigOptions.redirectPort), 12346);
      expect(c.read(ConfigOptions.directPort), 12347);
      expect(c.read(ConfigOptions.clashApiPort), 16766);
    });

    test('мост, ПК и iOS: прежние 12334…12337 и 16756', () async {
      CorePorts.debugUse(CorePorts.legacy);
      final c = await _container();
      expect(c.read(ConfigOptions.mixedPort), 12334);
      expect(c.read(ConfigOptions.tproxyPort), 12335);
      expect(c.read(ConfigOptions.redirectPort), 12336);
      expect(c.read(ConfigOptions.directPort), 12337);
      expect(c.read(ConfigOptions.clashApiPort), 16756);
    });

    test('значение, которое человек сохранил сам, сильнее набора; испорченное — возвращается к набору нового приложения', () async {
      CorePorts.debugUse(CorePorts.app);
      final c = await _container({'mixed-port': 9050, 'tproxy-port': 70000});
      expect(c.read(ConfigOptions.mixedPort), 9050);
      expect(c.read(ConfigOptions.tproxyPort), 12345, reason: '70000 — не порт: берётся значение набора, а не прежнее 12335');
    });

    test('«сбросить» возвращает к набору нового приложения, а не к прежнему значению', () async {
      CorePorts.debugUse(CorePorts.app);
      final c = await _container({'mixed-port': 9050});
      await c.read(ConfigOptions.mixedPort.notifier).reset();
      expect(c.read(ConfigOptions.mixedPort), 12344);
    });

    test('ядру уходят порты нового приложения, в том числе «Делиться по сети» (его Dart раньше не присылал)', () async {
      CorePorts.debugUse(CorePorts.app);
      final c = await _container();
      final json = jsonDecode(HiddifyCoreService.settingsJson(c.read(ConfigOptions.singboxConfigOptions))) as Map<String, dynamic>;
      expect(json['mixed-port'], 12344);
      expect(json['tproxy-port'], 12345);
      expect(json['redirect-port'], 12346);
      expect(json['direct-port'], 12347);
      expect(json['clash-api-port'], 16766);
      expect(json['lan-sharing-port'], 12348);
    });

    test('мосту и ПК порт «Делиться по сети» не посылается: ядро берёт свой, как всегда', () async {
      CorePorts.debugUse(CorePorts.legacy);
      final c = await _container();
      final json = jsonDecode(HiddifyCoreService.settingsJson(c.read(ConfigOptions.singboxConfigOptions))) as Map<String, dynamic>;
      expect(json['mixed-port'], 12334);
      expect(json['clash-api-port'], 16756);
      expect(json.containsKey('lan-sharing-port'), isFalse);
    });

    test('applyTo не затирает значение, которое уже есть', () {
      final m = <String, dynamic>{'lan-sharing-port': 4000};
      CorePorts.app.applyTo(m);
      expect(m['lan-sharing-port'], 4000);
    });
  });

  group('4. перенос настроек из моста не тащит порты', () {
    // Ключи портов, которые слушает ядро на телефоне: пять в настройках приложения (`ConfigOptions.preferences`) и gRPC-порт, который кладёт Kotlin.
    const listening = ['mixed-port', 'tproxy-port', 'redirect-port', 'direct-port', 'clash-api-port', 'grpc_port'];
    // Остальные ключи на «-port» — не порты, которые мы слушаем: выключатели (bool) и порт чужого сервера WARP. Новый ключ на «-port» упадёт
    // здесь, пока его не отнесут к одной из двух групп.
    const notListening = {'enable-mixed-port', 'enable-tproxy-port', 'enable-direct-port', 'enable-redirect-port', 'unblocker.warp.clean-port'};

    test('каждый ключ порта из настроек приложения стоит в списке «не переносить» (§3.6)', () {
      final portKeys = ConfigOptions.preferences.keys.where((k) => k.endsWith('-port')).toSet();
      expect(portKeys.difference({...listening, ...notListening}), isEmpty, reason: 'новый ключ на «-port»: слушаем ли мы этот порт? добавьте в нужную группу');
      expect(portKeys.containsAll(listening.where((k) => k != 'grpc_port')), isTrue);
      for (final k in listening) {
        expect(MigrationPrefs.never, contains(k), reason: 'ключ порта «$k» должен быть в MigrationPrefs.never');
      }
    });

    test('белый список не принимает ни один порт — ни со старым значением, ни с новым', () {
      for (final k in listening) {
        for (final v in [12334, 12344, 17078, 17088, 16756, 16766]) {
          expect(MigrationPrefs.accepts(k, v), isFalse, reason: '$k = $v');
        }
      }
    });
  });

  group('5. в исходниках нет числа порта вне набора', () {
    // Единственные места, где число порта допустимо: набор (`core_ports.dart`) и ПК (`core_interface_desktop.dart`: Windows ставится вместо
    // старого приложения, пакета там нет — порт 17078 не меняется, план §0 «Windows не затрагивается»).
    final pattern = RegExp(r'\b(17078|17079|17088|17089|1233[4-8]|1234[4-8]|16756|16766)\b');
    const allowed = {'lib/hiddifycore/core_ports.dart', 'lib/hiddifycore/core_interface/core_interface_desktop.dart'};

    test('lib/ без сгенерированных файлов: числа портов только в наборе и в ПК-ядре', () {
      final offenders = <String>[];
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
        final path = f.path.replaceAll('\\', '/');
        if (!path.endsWith('.dart')) continue;
        if (path.endsWith('.g.dart') || path.endsWith('.freezed.dart') || path.startsWith('lib/gen/') || path.startsWith('lib/hiddifycore/generated/')) continue;
        if (allowed.contains(path)) continue;
        final hits = pattern.allMatches(_code(f.readAsStringSync())).map((m) => m.group(0)).toSet();
        if (hits.isNotEmpty) offenders.add('$path: $hits');
      }
      expect(offenders, isEmpty, reason: 'число порта записано мимо CorePorts');
    });

    test('ПК не меняем: ядро Windows по-прежнему на 17078 и набор портов не знает', () {
      final desktop = _src('lib/hiddifycore/core_interface/core_interface_desktop.dart');
      expect(desktop, contains('final port = 17078;'));
      expect(desktop, isNot(contains('CorePorts')));
    });

    test('ядро телефона берёт порты gRPC из набора и сначала определяет его', () {
      final mobile = _src('lib/hiddifycore/core_interface/core_interface_mobile.dart');
      expect(mobile, contains('int get portBack => CorePorts.current.grpcBack;'));
      expect(mobile, contains('int get portFront => CorePorts.current.grpcFront;'));
      final body = mobile.substring(mobile.indexOf('Future<String> setup(')).split('\n').skip(1);
      final firstCode = body.map((l) => l.trim()).firstWhere((l) => l.isNotEmpty && !l.startsWith('//'));
      expect(firstCode, 'await CorePorts.resolve();', reason: 'первое действие setup()');
    });

    test('bootstrap определяет набор самым первым: до каталогов, настроек и запуска ядра', () {
      final b = _src('lib/bootstrap.dart');
      final resolve = b.indexOf('CorePorts.resolve()');
      expect(resolve, greaterThan(0));
      for (final later in ['container.read(appDirectoriesProvider.future)', 'container.read(sharedPreferencesProvider.future)', 'container.read(hiddifyCoreServiceProvider).init()']) {
        expect(b.indexOf(later), greaterThan(resolve), reason: '«$later» раньше определения портов');
      }
    });

    test('настройки ядру собираются через набор', () {
      final s = _src('lib/hiddifycore/hiddify_core_service.dart');
      expect(s, contains('(ports ?? CorePorts.current).applyTo(json);'));
      expect(s, contains('HiddifyCoreService.settingsJson(options)'));
    });

    test('значения по умолчанию всех пяти портов берутся из набора', () {
      final s = _src('lib/features/settings/data/config_option_repository.dart');
      for (final f in ['mixed', 'tproxy', 'redirect', 'direct', 'clashApi']) {
        expect(s, contains('defaultValueFunction: (_) => CorePorts.current.$f,'), reason: f);
        expect(s, contains('CorePorts.legacy.$f,'), reason: f);
      }
    });
  });
}
