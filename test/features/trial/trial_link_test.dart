// T-027, шаг 4, п. 2 §3.4 и согласование с сервером (T-027_shag-5-server.md, §4):
//  - прежний hw_id уходит серверу полем `legacy_hw_id` (только в теле POST; в адресе его нет);
//  - после переноса с профилем — один `POST /api/trial/link`, а не `POST /api/trial`;
//  - ответ 200 стирает служебное значение; сбой — тихо, без исключения, значение остаётся.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hiddify/features/migration/migration_importer.dart';
import 'package:hiddify/features/migration/migration_link.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/data/profile_repository.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/trial/auto_trial_provider.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../migration/importer_fakes.dart';

const _newHw = 'a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90';
const _legacy = '4d853cd5e7d688e75b3dca9abc2fa52ac8bafb750b6d4dc01b78e2e7bb335f8f';
const _installId = '3f2b8a52-6c1d-4e0f-9a77-5b1d2c3e4f60';

class _Seen {
  final List<http.Request> requests = [];
  List<String> get paths => [for (final r in requests) r.url.path];
}

Future<(_Seen, SharedPreferences)> _setup({Map<String, Object> prefs = const {}, String? hw = _newHw}) async {
  SharedPreferences.setMockInitialValues({
    'pixellnet.install_id': _installId,
    MigrationKeys.legacyHwId: _legacy,
    ...prefs,
  });
  TrialService.debugHwIdHash = () async => hw;
  addTearDown(() => TrialService.debugHwIdHash = null);
  return (_Seen(), await SharedPreferences.getInstance());
}

Future<T> _withServer<T>(_Seen seen, Future<T> Function() body, http.Response Function(http.Request) answer) =>
    http.runWithClient(body, () => MockClient((req) async {
      seen.requests.add(req);
      return answer(req);
    }));

void main() {
  group('POST /api/trial/link', () {
    test('тело: install_id (из моста), новый hw_id, legacy_hw_id — и ничего больше; адрес — /api/trial/link, не /api/trial', () async {
      final (seen, prefs) = await _setup();
      final ok = await _withServer(seen, () => TrialService.instance.linkMigratedDevice(), (_) => http.Response('{"found":true,"linked":true,"active":true}', 200));
      expect(ok, isTrue);
      expect(seen.paths, ['/api/trial/link']);
      final body = jsonDecode(seen.requests.single.body) as Map<String, dynamic>;
      expect(body.keys.toSet(), {'install_id', 'hw_id', 'legacy_hw_id'});
      expect(body['install_id'], _installId);
      expect(body['hw_id'], _newHw);
      expect(body['legacy_hw_id'], _legacy);
      expect(body['hw_id'], isNot(body['legacy_hw_id']));
      expect(seen.requests.single.method, 'POST');
      expect(seen.requests.single.url.query, isEmpty, reason: 'идентификаторы в адрес не кладём');
      expect(prefs.getString(MigrationKeys.legacyHwId), isNull, reason: 'ответ 200 — служебное значение стёрто');
    });

    test('found:false — тоже успех (давняя запись без hw_id): значение стёрто, ошибки нет', () async {
      final (seen, prefs) = await _setup();
      final ok = await _withServer(seen, () => TrialService.instance.linkMigratedDevice(), (_) => http.Response('{"found":false,"linked":false,"active":false}', 200));
      expect(ok, isTrue);
      expect(prefs.getString(MigrationKeys.legacyHwId), isNull);
    });

    test('не 200 или сбой сети — false без исключения; прежний hw_id остаётся для следующего запуска', () async {
      for (final status in [404, 422, 500, 502]) {
        final (seen, prefs) = await _setup();
        final ok = await _withServer(seen, () => TrialService.instance.linkMigratedDevice(), (_) => http.Response('{}', status));
        expect(ok, isFalse, reason: '$status');
        expect(prefs.getString(MigrationKeys.legacyHwId), _legacy, reason: '$status');
      }
      final (seen, prefs) = await _setup();
      final ok = await http.runWithClient(() => TrialService.instance.linkMigratedDevice(), () => MockClient((_) async => throw http.ClientException('offline')));
      expect(ok, isFalse);
      expect(seen.requests, isEmpty);
      expect(prefs.getString(MigrationKeys.legacyHwId), _legacy);
    });

    test('нового hw_id нет (ANDROID_ID не прочитался) — запроса нет: серверу он обязателен', () async {
      final (seen, prefs) = await _setup(hw: null);
      final ok = await _withServer(seen, () => TrialService.instance.linkMigratedDevice(), (_) => http.Response('{}', 200));
      expect(ok, isFalse);
      expect(seen.requests, isEmpty);
      expect(prefs.getString(MigrationKeys.legacyHwId), _legacy);
    });

    test('прежнего hw_id нет — поле не отправляется (связь по install_id)', () async {
      SharedPreferences.setMockInitialValues({'pixellnet.install_id': _installId});
      TrialService.debugHwIdHash = () async => _newHw;
      addTearDown(() => TrialService.debugHwIdHash = null);
      final seen = _Seen();
      await _withServer(seen, () => TrialService.instance.linkMigratedDevice(), (_) => http.Response('{"found":true}', 200));
      final body = jsonDecode(seen.requests.single.body) as Map<String, dynamic>;
      expect(body.containsKey('legacy_hw_id'), isFalse);
      expect(body['install_id'], _installId);
    });
  });

  group('POST /api/trial (профиля нет) и GET /api/trial/status', () {
    test('obtainTrial шлёт те же три поля и стирает legacy_hw_id после ответа 200', () async {
      final (seen, prefs) = await _setup();
      final info = await _withServer(
        seen,
        () => TrialService.instance.obtainTrial(),
        (_) => http.Response(jsonEncode({'sub_url': 'https://pixellnet.com/sub/T', 'expires_at': '2026-12-20T10:00:00Z', 'trial_id': 7}), 200),
      );
      expect(info.subscriptionUrl, 'https://pixellnet.com/sub/T');
      expect(seen.paths, ['/api/trial']);
      final body = jsonDecode(seen.requests.single.body) as Map<String, dynamic>;
      expect(body['install_id'], _installId);
      expect(body['hw_id'], _newHw);
      expect(body['legacy_hw_id'], _legacy);
      expect(prefs.getString(MigrationKeys.legacyHwId), isNull);
    });

    test('ответ 410 (пробный уже был): legacy_hw_id остаётся — сервер ничего не подтвердил', () async {
      final (seen, prefs) = await _setup();
      await expectLater(_withServer(seen, () => TrialService.instance.obtainTrial(), (_) => http.Response('{}', 410)), throwsA(isA<TrialException>()));
      expect(prefs.getString(MigrationKeys.legacyHwId), _legacy);
    });

    test('статус пробного: прежний hw_id в адрес НЕ попадает (nginx маскирует только install_id и device_id)', () async {
      final (seen, _) = await _setup();
      await _withServer(seen, () => TrialService.instance.checkStatus(), (_) => http.Response('{"active":true,"days_left":3}', 200));
      expect(seen.requests.single.url.path, '/api/trial/status');
      expect(seen.requests.single.url.toString(), isNot(contains(_legacy)));
      expect(seen.requests.single.url.queryParameters.keys.toSet(), {'device_id', 'install_id'});
    });
  });

  group('MigrationLinker: когда звонить и сколько раз', () {
    Future<(MigrationFlags, SharedPreferences)> flags(Map<String, Object> m) async {
      SharedPreferences.setMockInitialValues(m);
      final p = await SharedPreferences.getInstance();
      return (MigrationFlags(p), p);
    }

    test('профиль перенесён → один звонок; успех запоминается и повторов в следующий запуск нет', () async {
      final (f, _) = await flags({MigrationKeys.done: true, MigrationKeys.imported: 1});
      var calls = 0;
      final linker = MigrationLinker(flags: f, link: (_) async => ++calls > 0);
      expect(linker.needed, isTrue);
      expect(await linker.run(), isTrue);
      expect(calls, 1);
      expect(f.linkDone, isTrue);
      expect(await MigrationLinker(flags: f, link: (_) async => ++calls > 0).run(), isFalse);
      expect(calls, 1, reason: 'после ответа 200 больше не звоним');
    });

    test('профиль не переносился (только install_id) или перенос не делался — /api/trial/link не зовётся', () async {
      for (final m in [
        <String, Object>{MigrationKeys.done: true, MigrationKeys.imported: 0},
        <String, Object>{MigrationKeys.imported: 1},
        <String, Object>{},
      ]) {
        final (f, _) = await flags(m);
        var calls = 0;
        expect(await MigrationLinker(flags: f, link: (_) async => ++calls > 0).run(), isFalse);
        expect(calls, 0, reason: '$m');
      }
    });

    test('нет ответа 200: три попытки (паузы 5 и 30 с), потом — при следующем запуске', () async {
      final (f, _) = await flags({MigrationKeys.done: true, MigrationKeys.imported: 1});
      final waits = <Duration>[];
      var calls = 0;
      final linker = MigrationLinker(flags: f, link: (_) async => (++calls) < 0, delay: (d) async => waits.add(d));
      expect(await linker.run(), isFalse);
      expect(calls, 3);
      expect(waits, [const Duration(seconds: 5), const Duration(seconds: 30)]);
      expect(f.linkDone, isFalse, reason: 'не получили 200 — на следующем запуске снова');
      expect(linker.needed, isTrue);
    });

    test('вторая попытка удалась — третьей нет', () async {
      final (f, _) = await flags({MigrationKeys.done: true, MigrationKeys.imported: 2});
      var calls = 0;
      expect(await MigrationLinker(flags: f, link: (_) async => ++calls == 2, delay: (_) async {}).run(), isTrue);
      expect(calls, 2);
    });

    test('исключение внутри запроса не вылетает наружу', () async {
      final (f, _) = await flags({MigrationKeys.done: true, MigrationKeys.imported: 1});
      var calls = 0;
      final r = await MigrationLinker(flags: f, link: (_) async => throw StateError('x${++calls}'), delay: (_) async {}).run();
      expect(r, isFalse);
      expect(calls, 3);
    });
  });

  group('sub_token — адрес подписки перенесённого профиля (секрет человека)', () {
    const subUrl = 'https://pixellnet.com/sub/AbCdEf0123456789SECRET';

    test('в /api/trial/link уходит целиком; порядок поиска на сервере — install_id → legacy_hw_id → sub_token → hw_id', () async {
      final (seen, _) = await _setup();
      await _withServer(seen, () => TrialService.instance.linkMigratedDevice(subUrl: subUrl), (_) => http.Response('{"found":true}', 200));
      final body = jsonDecode(seen.requests.single.body) as Map<String, dynamic>;
      expect(body['sub_token'], subUrl);
      expect(body.keys.toSet(), {'install_id', 'hw_id', 'legacy_hw_id', 'sub_token'});
      expect(seen.requests.single.url.toString(), isNot(contains('SECRET')), reason: 'в адрес запроса токен не кладём');
    });

    test('адреса нет — поле не отправляется', () async {
      final (seen, _) = await _setup();
      await _withServer(seen, () => TrialService.instance.linkMigratedDevice(), (_) => http.Response('{"found":true}', 200));
      expect((jsonDecode(seen.requests.single.body) as Map).containsKey('sub_token'), isFalse);
    });

    test('в POST /api/trial (если его когда-то зовут после переноса) поле тоже есть; после ответа 200 адрес стирается', () async {
      final (seen, prefs) = await _setup(prefs: {MigrationKeys.linkSubUrl: subUrl, MigrationKeys.done: true});
      await _withServer(
        seen,
        () => TrialService.instance.obtainTrial(),
        (_) => http.Response(jsonEncode({'sub_url': 'https://pixellnet.com/sub/T', 'expires_at': '2026-12-20T10:00:00Z', 'trial_id': 1}), 200),
      );
      expect((jsonDecode(seen.requests.single.body) as Map)['sub_token'], subUrl);
      expect(prefs.getString(MigrationKeys.linkSubUrl), isNull);
      expect(prefs.getString(MigrationKeys.legacyHwId), isNull);
    });

    test('после ответа 200 на связь адрес стирается; при сбое остаётся для следующего запуска', () async {
      final (seen, prefs) = await _setup(prefs: {MigrationKeys.linkSubUrl: subUrl});
      await _withServer(seen, () => TrialService.instance.linkMigratedDevice(subUrl: subUrl), (_) => http.Response('{}', 500));
      expect(prefs.getString(MigrationKeys.linkSubUrl), subUrl);
      await _withServer(seen, () => TrialService.instance.linkMigratedDevice(subUrl: subUrl), (_) => http.Response('{"found":false}', 200));
      expect(prefs.getString(MigrationKeys.linkSubUrl), isNull);
    });

    test('ни при связи, ни при пробном периоде адрес, install_id и hw_id не попадают в журнал и события (в том числе по частям)', () async {
      final printed = <String>[];
      final oldPrint = debugPrint;
      debugPrint = (String? m, {int? wrapWidth}) => printed.add(m ?? '');
      addTearDown(() => debugPrint = oldPrint);
      final (seen, _) = await _setup(prefs: {MigrationKeys.linkSubUrl: subUrl});
      await _withServer(seen, () => TrialService.instance.linkMigratedDevice(subUrl: subUrl), (_) => http.Response('{"found":true}', 200));
      await _withServer(seen, () => TrialService.instance.linkMigratedDevice(subUrl: subUrl), (_) => http.Response('{}', 500));
      await _withServer(seen, () async {
        try {
          await TrialService.instance.obtainTrial();
        } catch (_) {}
      }, (_) => http.Response('{}', 410));
      final text = printed.join('\n');
      expect(text, contains('trial.link'), reason: 'события пишутся — иначе проверка ничего не значит');
      for (final secret in ['AbCdEf0123456789', 'SECRET', subUrl, _installId, _legacy, _newHw, _legacy.substring(0, 12), _newHw.substring(0, 12), 'pixellnet.com/sub']) {
        expect(text, isNot(contains(secret)), reason: secret);
      }
    });
  });

  group('профиль перенесён → POST /api/trial НЕ вызывается (граница на стороне клиента)', () {
    const imported = 'https://pixellnet.com/sub/AbCdEf0123456789';

    test('цепочка целиком: ворота → связь → автоматический пробный; на сервер идёт только /api/trial/link', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      TrialService.debugHwIdHash = () async => _newHw;
      addTearDown(() => TrialService.debugHwIdHash = null);
      final seen = _Seen();
      final profiles = FakeProfiles();
      final flags = MigrationFlags(prefs);
      final importer = MigrationImporter(
        peer: FakePeer(bundleReplies: [bundleOk(bundleJson(profiles: [{'name': 'x', 'url': imported, 'active': true}]))]),
        prefs: prefs,
        flags: flags,
        profiles: profiles,
        perApp: FakePerApp(),
        ownPackage: ownPkg,
        appVersion: '0.1.107',
        delay: (_) async {},
      );
      final container = ProviderContainer(
        overrides: [
          migrationEnabledProvider.overrideWithValue(true),
          migrationImporterProvider.overrideWith((ref) async => importer),
          migrationFlagsProvider.overrideWith((ref) async => flags),
          profileRepositoryProvider.overrideWith((ref) async => _NoRepo()),
          hasAnyProfileProvider.overrideWith((ref) async* {
            yield profiles.urls.isNotEmpty;
            yield* profiles.count.stream.map((n) => n > 0);
          }),
        ],
      );
      addTearDown(container.dispose);
      await http.runWithClient(() async {
        await container.read(migrationGateProvider.future);
        expect(await container.read(autoTrialProvider.future), isNull);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }, () => MockClient((req) async {
        seen.requests.add(req);
        return http.Response('{"found":true}', 200);
      }));
      expect(seen.paths, ['/api/trial/link'], reason: 'ни одного POST /api/trial');
      expect((jsonDecode(seen.requests.single.body) as Map)['sub_token'], imported);
    });

    test('профиль перенесён, но ещё в очереди: /api/trial всё равно не зовётся, а связь идёт', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      TrialService.debugHwIdHash = () async => _newHw;
      addTearDown(() => TrialService.debugHwIdHash = null);
      final seen = _Seen();
      final flags = MigrationFlags(prefs);
      final importer = MigrationImporter(
        peer: FakePeer(bundleReplies: [bundleOk(bundleJson(profiles: [{'name': 'x', 'url': imported, 'active': true}]))]),
        prefs: prefs,
        flags: flags,
        profiles: FakeProfiles(failing: {imported}),
        perApp: FakePerApp(),
        ownPackage: ownPkg,
        appVersion: '0.1.107',
        delay: (_) async {},
      );
      final container = ProviderContainer(
        overrides: [
          migrationEnabledProvider.overrideWithValue(true),
          migrationImporterProvider.overrideWith((ref) async => importer),
          migrationFlagsProvider.overrideWith((ref) async => flags),
          profileRepositoryProvider.overrideWith((ref) async => _NoRepo()),
          hasAnyProfileProvider.overrideWith((ref) => Stream.value(false)),
        ],
      );
      addTearDown(container.dispose);
      await http.runWithClient(() async {
        await container.read(migrationGateProvider.future);
        expect(await container.read(autoTrialProvider.future), isNull);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }, () => MockClient((req) async {
        seen.requests.add(req);
        return http.Response('{"found":true}', 200);
      }));
      expect(seen.paths, ['/api/trial/link']);
    });

    test('контрольный случай: профиля из моста нет — вот тогда автоматический пробный идёт в /api/trial', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      TrialService.debugHwIdHash = () async => _newHw;
      addTearDown(() => TrialService.debugHwIdHash = null);
      final seen = _Seen();
      final flags = MigrationFlags(prefs);
      final importer = MigrationImporter(
        peer: FakePeer(statusReply: okStatus('not_installed')),
        prefs: prefs,
        flags: flags,
        profiles: FakeProfiles(),
        perApp: FakePerApp(),
        ownPackage: ownPkg,
        appVersion: '0.1.107',
        delay: (_) async {},
      );
      final container = ProviderContainer(
        overrides: [
          migrationEnabledProvider.overrideWithValue(true),
          migrationImporterProvider.overrideWith((ref) async => importer),
          migrationFlagsProvider.overrideWith((ref) async => flags),
          profileRepositoryProvider.overrideWith((ref) async => _NoRepo()),
          hasAnyProfileProvider.overrideWith((ref) => Stream.value(false)),
        ],
      );
      addTearDown(container.dispose);
      await http.runWithClient(() async {
        await container.read(autoTrialProvider.future);
      }, () => MockClient((req) async {
        seen.requests.add(req);
        return http.Response(jsonEncode({'sub_url': 'https://pixellnet.com/sub/NEW', 'expires_at': '2026-12-20T10:00:00Z', 'trial_id': 1}), 200);
      }));
      expect(seen.paths, ['/api/trial']);
    });
  });

  test('MigrationImporter.isTransient — те же коды, что и у повторов моста', () {
    expect(MigrationImporter.isTransient('timeout'), isTrue);
    expect(MigrationImporter.isTransient('denied'), isFalse);
  });
}

/// Профили для автоматического пробного периода: добавление всегда удаётся.
class _NoRepo implements ProfileRepository {
  @override
  TaskEither<ProfileFailure, Unit> upsertRemote(String url, {userOverride, cancelToken}) => TaskEither.right(unit);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}
