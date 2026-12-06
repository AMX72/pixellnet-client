// T-027, шаг 4, п. 1 §3.4 — тест на гонку: перенос ключа от моста раньше автоматического пробного периода.
//
// Настоящие провайдеры `migrationGateProvider` и `autoTrialProvider`; подставные — мост (медленный), профили, сервис
// пробного периода. Пока мост не ответил, пробный период не стартует; когда перенос дал профиль, пробный не создаётся
// вообще, а `install_id` из моста записан до любого обращения к серверу.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hiddify/features/migration/migration_importer.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/data/profile_repository.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/trial/auto_trial_provider.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../migration/importer_fakes.dart';

class _FakeRepo implements ProfileRepository {
  @override
  TaskEither<ProfileFailure, Unit> upsertRemote(String url, {userOverride, cancelToken}) => TaskEither.right(unit);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

class _FakeTrial implements TrialService {
  _FakeTrial(this.log, this.prefs);

  final List<String> log;
  final SharedPreferences prefs;
  int obtainCalls = 0;
  int linkCalls = 0;
  String? installIdAtObtain;

  @override
  Future<TrialInfo?> loadCached() async => null;

  @override
  Future<TrialInfo> obtainTrial() async {
    obtainCalls++;
    installIdAtObtain = prefs.getString('pixellnet.install_id');
    log.add('trial:obtain');
    return TrialInfo(subscriptionUrl: 'https://pixellnet.com/sub/NEW-TRIAL', expiresAt: DateTime.now().add(const Duration(days: 7)), trialId: 't');
  }

  String? lastSubUrl;

  @override
  Future<bool> linkMigratedDevice({String? subUrl}) async {
    linkCalls++;
    lastSubUrl = subUrl;
    log.add('trial:link');
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

class _Rig {
  _Rig(this.container, this.prefs, this.flags, this.profiles, this.trial, this.log);

  final ProviderContainer container;
  final SharedPreferences prefs;
  final MigrationFlags flags;
  final FakeProfiles profiles;
  final _FakeTrial trial;
  final List<String> log;

  Future<TrialInfo?> get autoTrial => container.read(autoTrialProvider.future);
  Future<void> pump([int ms = 80]) => Future<void>.delayed(Duration(milliseconds: ms));
}

Future<_Rig> _rig({
  required FakePeer Function(List<String> log) peer,
  FakeProfiles? profiles,
  DateTime Function()? now,
  Map<String, Object> initial = const {},
}) async {
  SharedPreferences.setMockInitialValues(initial);
  final prefs = await SharedPreferences.getInstance();
  final flags = MigrationFlags(prefs, now: now);
  final log = <String>[];
  final prof = profiles ?? FakeProfiles();
  final trial = _FakeTrial(log, prefs);
  final importer = MigrationImporter(
    peer: peer(log),
    prefs: prefs,
    flags: flags,
    profiles: prof,
    perApp: FakePerApp(),
    ownPackage: ownPkg,
    appVersion: '0.1.107',
    now: now,
    delay: (_) async {},
  );
  final container = ProviderContainer(
    overrides: [
      migrationEnabledProvider.overrideWithValue(true),
      migrationImporterProvider.overrideWith((ref) async => importer),
      migrationFlagsProvider.overrideWith((ref) async => flags),
      trialServiceProvider.overrideWithValue(trial),
      profileRepositoryProvider.overrideWith((ref) async => _FakeRepo()),
      hasAnyProfileProvider.overrideWith((ref) async* {
        yield prof.urls.isNotEmpty;
        yield* prof.count.stream.map((n) => n > 0);
      }),
    ],
  );
  addTearDown(container.dispose);
  return _Rig(container, prefs, flags, prof, trial, log);
}

void main() {
  test('мост медленный: пробный период НЕ стартует, пока перенос идёт; перенос дал профиль — пробного нет вовсе', () async {
    final helloGate = Completer<void>();
    final rig = await _rig(
      peer: (log) => FakePeer(
        onHello: () async {
          log.add('bridge:hello-start');
          await helloGate.future;
          log.add('bridge:hello-end');
        },
        onAck: () => log.add('bridge:ack'),
      ),
    );
    final trialFuture = rig.autoTrial;
    await rig.pump(150);
    expect(rig.trial.obtainCalls, 0, reason: 'перенос ещё идёт — к серверу за пробным не ходим');
    expect(rig.prefs.getString('pixellnet.install_id'), isNull);
    expect(rig.container.read(migrationGateProvider).isLoading, isTrue);

    helloGate.complete();
    final result = await trialFuture;
    expect(result, isNull, reason: 'профиль из моста есть — автоматический пробный не нужен');
    expect(rig.trial.obtainCalls, 0, reason: 'второй пробный период не создан');
    expect(rig.prefs.getString('pixellnet.install_id'), installIdValue);
    expect(rig.profiles.urls, [subA]);
    // порядок: мост ответил → ack → (потом) связь hw_id; обращений к /api/trial нет
    await rig.pump(20);
    expect(rig.log.indexOf('bridge:hello-end'), lessThan(rig.log.indexOf('bridge:ack')));
    expect(rig.log.where((e) => e == 'trial:obtain'), isEmpty);
  });

  test('после переноса с профилем зовётся POST /api/trial/link (один раз), а не /api/trial', () async {
    final rig = await _rig(peer: (log) => FakePeer());
    await rig.autoTrial;
    await rig.pump(60);
    expect(rig.trial.linkCalls, 1);
    expect(rig.trial.obtainCalls, 0);
    expect(rig.flags.linkDone, isTrue);
    // повторный запуск ворот в том же приложении (ручная проверка) — связь не повторяется
    rig.container.invalidate(migrationGateProvider);
    await rig.container.read(migrationGateProvider.future);
    await rig.pump(30);
    expect(rig.trial.linkCalls, 1);
  });

  test('моста нет: пробный период стартует только ПОСЛЕ ворот (порядок событий)', () async {
    final statusGate = Completer<void>();
    final rig = await _rig(
      peer: (log) => FakePeer(
        statusReply: okStatus('not_installed'),
        onStatus: () async {
          log.add('bridge:status-start');
          await statusGate.future;
          log.add('bridge:status-end');
        },
      ),
    );
    final trialFuture = rig.autoTrial;
    await rig.pump(100);
    expect(rig.trial.obtainCalls, 0);
    statusGate.complete();
    final info = await trialFuture;
    expect(info, isNotNull);
    expect(rig.trial.obtainCalls, 1);
    expect(rig.log.indexOf('bridge:status-end'), lessThan(rig.log.indexOf('trial:obtain')));
    expect(rig.trial.linkCalls, 0, reason: 'переноса не было — связывать нечего');
  });

  test('перенос не удался (мост отказал): ворота открываются и пробный создаётся автоматически (К-7а)', () async {
    final rig = await _rig(peer: (log) => FakePeer(helloReplies: [err('denied')]));
    final info = await rig.autoTrial;
    expect(info, isNotNull);
    expect(rig.trial.obtainCalls, 1);
    expect(rig.trial.linkCalls, 0);
  });

  test('битое раздельное подключение в пакете: пакет отвергнут целиком, но запуск и связь не страдают (пробный идёт как обычно, К-7а)', () async {
    final rig = await _rig(
      peer: (log) => FakePeer(
        bundleReplies: [bundleOk(bundleJson(perApp: {'mode': 'include', 'include': ['Ozon app'], 'exclude': <String>[]}))],
      ),
    );
    final info = await rig.autoTrial;
    expect(info, isNotNull, reason: 'ворота открылись, ничего не зависло');
    expect(rig.trial.obtainCalls, 1);
    expect(rig.trial.linkCalls, 0, reason: 'перенесено ничего не было');
    expect(rig.profiles.urls.where((u) => u == subA), isEmpty);
  });

  test('профиль из моста ещё докачивается: пробный не создаётся (иначе их будет два)', () async {
    final rig = await _rig(peer: (log) => FakePeer(), profiles: FakeProfiles(failing: {subA}));
    final result = await rig.autoTrial;
    expect(result, isNull);
    expect(rig.trial.obtainCalls, 0);
    expect(rig.flags.pending, isNotEmpty);
    expect(rig.trial.linkCalls, 1, reason: 'профиль в очереди — это тоже профиль из моста: связываем hw_id');
  });

  test('очередь не разбирается долго (и через сутки): `/api/trial` всё равно не зовётся — профиль из моста уже есть', () async {
    var t = DateTime(2026, 12, 6, 12);
    final rig = await _rig(peer: (log) => FakePeer(), profiles: FakeProfiles(failing: {subA}), now: () => t);
    await rig.autoTrial;
    expect(rig.trial.obtainCalls, 0);
    t = t.add(const Duration(days: 1));
    rig.container.invalidate(autoTrialProvider);
    expect(await rig.autoTrial, isNull);
    expect(rig.trial.obtainCalls, 0, reason: 'платный или «ручной» человек не получит лишний пробный');
  });

  test('связь отправляет адрес подписки перенесённого профиля (sub_token); пока профиль в очереди — тоже', () async {
    final rig = await _rig(peer: (log) => FakePeer(), profiles: FakeProfiles(failing: {subA}));
    await rig.autoTrial;
    await rig.pump(60);
    expect(rig.trial.lastSubUrl, subA);
  });

  test('обычный первый запуск без Android-переноса: ворота открыты сразу, ничто не мешает', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final log = <String>[];
    final trial = _FakeTrial(log, prefs);
    final container = ProviderContainer(
      overrides: [
        migrationEnabledProvider.overrideWithValue(false),
        migrationFlagsProvider.overrideWith((ref) async => MigrationFlags(prefs)),
        trialServiceProvider.overrideWithValue(trial),
        profileRepositoryProvider.overrideWith((ref) async => _FakeRepo()),
        hasAnyProfileProvider.overrideWith((ref) => Stream.value(false)),
      ],
    );
    addTearDown(container.dispose);
    final gate = await container.read(migrationGateProvider.future);
    expect(gate, isA<MigrationNotApplicable>());
    expect(await container.read(autoTrialProvider.future), isNotNull);
    expect(trial.obtainCalls, 1);
  });
}
