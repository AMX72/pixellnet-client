// Правки UI 0.1.107 (ветка fix/ui-0107), решение владельца 14.12.2026 («Хорошо делаем» — да на оба):
//   1. Подсказка «Обновите PIXELLNET — ключ перенесётся сюда сам» не показывается, пока моста нет (П-4): один флаг
//      `kShowOldAppCard`; карточка и её тексты на месте — возвращаются одной правкой.
//   2. «У меня уже есть ключ» не запускает пробный период («Готовим пробный период» + `POST /api/trial`); только
//      «Попробовать 7 дней» (как раньше).
//
// ignore_for_file: depend_on_referenced_packages
//
// Настоящие виджеты и провайдеры: `WelcomePage`, `MigrationNoticeSliver`, `startupDecisionProvider`, `startupAutoTrialProvider`,
// `autoTrialProvider`. Подставные — сервис пробного периода, профили, окно добавления ключа, перенос от моста.
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/localization/fallback_localizations.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/router/bottom_sheets/bottom_sheets_notifier.dart';
import 'package:hiddify/core/router/go_router/go_router_notifier.dart' show rootNavKey;
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/migration/migration_channel_peer.dart';
import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hiddify/features/migration/migration_importer.dart';
import 'package:hiddify/features/migration/migration_messages.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/migration/migration_ui_state.dart';
import 'package:hiddify/features/migration/widget/migration_widgets.dart';
import 'package:hiddify/features/onboarding/startup_providers.dart';
import 'package:hiddify/features/onboarding/welcome_page.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/data/profile_repository.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/features/shortcut/shortcut_wrapper.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart' show OutboundInfo;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _cardTitle = 'Обновите PIXELLNET — ключ перенесётся сюда сам';
const _cardOpen = 'Открыть PIXELLNET';
const _trialButton = 'Попробовать 7 дней бесплатно';
const _haveKey = 'У меня уже есть ключ';
const _splash = 'Готовим пробный период';
const _welcomeShownKey = 'pixellnet.welcome.shown';
const _trialUrl = 'https://pixellnet.com/sub/NEW-TRIAL';

/// Сервис пробного периода: считает обращения к серверу.
class _FakeTrial implements TrialService {
  int obtainCalls = 0;

  @override
  Future<TrialInfo?> loadCached() async => null;

  @override
  Future<TrialInfo> obtainTrial() async {
    obtainCalls++;
    return TrialInfo(subscriptionUrl: _trialUrl, expiresAt: DateTime.now().add(const Duration(days: 7)), trialId: 't');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

/// Профили: «есть ли хоть один» — поток; добавление по ссылке (пробный или свой ключ) включает «есть».
class _Profiles {
  final StreamController<bool> has = StreamController<bool>.broadcast();
  final List<String> urls = [];
  bool value = false;

  Stream<bool> stream() async* {
    yield value;
    yield* has.stream;
  }

  void add(String url) {
    urls.add(url);
    value = true;
    has.add(true);
  }
}

class _FakeRepo implements ProfileRepository {
  _FakeRepo(this.profiles);

  final _Profiles profiles;

  @override
  TaskEither<ProfileFailure, Unit> upsertRemote(String url, {UserOverride? userOverride, CancelToken? cancelToken}) => TaskEither(() async {
    profiles.add(url);
    return right(unit);
  });

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

/// Окно добавления ключа: только считает вызовы (настоящее открывается поверх маршрутов приложения).
class _FakeSheets extends BottomSheetsNotifier {
  int addProfileCalls = 0;
  String? lastUrl;

  @override
  Future<void> showAddProfile({String? url, bool triggeredByDeepLink = false}) async {
    addProfileCalls++;
    lastUrl = url;
  }
}

/// Связь, канал и активный ключ — «выключено, ничего нет»: главный экран читает их через баннер «старое можно удалить»,
/// а настоящие лезут в ядро и базу данных.
class _FakeConnection extends ConnectionNotifier {
  @override
  Stream<ConnectionStatus> build() => Stream.value(const ConnectionStatus.disconnected());
}

class _FakeActiveProxy extends ActiveProxyNotifier {
  @override
  Stream<OutboundInfo> build() => const Stream<OutboundInfo>.empty();
}

class _FakeActiveProfile extends ActiveProfile {
  @override
  Stream<ProfileEntity?> build() => Stream.value(null);
}

/// Старого приложения на телефоне нет.
class _FakePeer implements ChannelMigrationPeer {
  @override
  Future<PeerState?> peerState() async => PeerState.notInstalled;

  @override
  Future<String?> oldAppLabel() async => null;

  @override
  Future<bool> openPeer() async => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

/// Кусок главного экрана, который решает судьбу приветствия и пробного периода: те же провайдеры, что в `HomePage`
/// (`startupDecisionProvider`, `startupAutoTrialProvider`); заставка — как в `HomePage` при `autoTrial.isLoading`.
class _StartupHost extends ConsumerWidget {
  const _StartupHost();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final startup = ref.watch(startupDecisionProvider);
    final hasProfile = ref.watch(hasAnyProfileProvider).value ?? false;
    final autoTrial = ref.watch(startupAutoTrialProvider);
    return Stack(
      children: [
        const Center(child: Text('главный экран')),
        if (startup.showWelcome && !hasProfile) const Positioned.fill(child: WelcomePage()),
        if (autoTrial.isLoading) Center(child: Text(t.ui.trial.preparing)),
      ],
    );
  }
}

class _Rig {
  _Rig(this.container, this.prefs, this.trial, this.profiles, this.sheets);

  final ProviderContainer container;
  final SharedPreferences prefs;
  final _FakeTrial trial;
  final _Profiles profiles;
  final _FakeSheets sheets;
}

Future<_Rig> _rig(
  WidgetTester tester, {
  MigrationOutcome gate = const MigrationNotApplicable('bridge_not_installed'),
  Map<String, Object> prefs = const {},
  bool? oldCardEnabled,
  String clipboard = '',
}) async {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.getData') return <String, dynamic>{'text': clipboard};
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

  final r = await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues(prefs);
    final p = await SharedPreferences.getInstance();
    final trial = _FakeTrial();
    final profiles = _Profiles();
    final sheets = _FakeSheets();
    final c = ProviderContainer(
      overrides: [
        translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
        migrationGateProvider.overrideWith((ref) => Future<MigrationOutcome>.value(gate)),
        migrationFlagsProvider.overrideWith((ref) => Future<MigrationFlags>.value(MigrationFlags(p))),
        trialServiceProvider.overrideWithValue(trial),
        profileRepositoryProvider.overrideWith((ref) => Future<ProfileRepository>.value(_FakeRepo(profiles))),
        hasAnyProfileProvider.overrideWith((ref) => profiles.stream()),
        bottomSheetsNotifierProvider.overrideWith(() => sheets),
        migrationPeerProvider.overrideWithValue(_FakePeer()),
        connectionNotifierProvider.overrideWith(_FakeConnection.new),
        activeProxyNotifierProvider.overrideWith(_FakeActiveProxy.new),
        activeProfileProvider.overrideWith(_FakeActiveProfile.new),
        if (oldCardEnabled != null) oldAppCardEnabledProvider.overrideWithValue(oldCardEnabled),
      ],
    );
    await c.read(translationsProvider.future);
    await c.read(migrationGateProvider.future);
    return _Rig(c, p, trial, profiles, sheets);
  });
  final rig = r!;
  addTearDown(() async {
    rig.container.dispose();
    await rig.profiles.has.close();
  });
  return rig;
}

Widget _app(ProviderContainer c, Widget home) => UncontrolledProviderScope(
  container: c,
  child: MaterialApp(
    locale: AppLocale.ru.flutterLocale,
    supportedLocales: AppLocaleUtils.supportedLocales,
    localizationsDelegates: appLocalizationsDelegates,
    home: Scaffold(body: home),
  ),
);

/// Дать дойти всему асинхронному (профили, настройки, ответ подставного сервера) и перерисоваться.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 5));
  }
}

/// Тест с уборкой: дерево убирается, таймеры riverpod дожимаются (как `uiTest` в migration_ui_test.dart).
void _uiTest(String name, Future<void> Function(WidgetTester tester) body) => testWidgets(name, (tester) async {
  await body(tester);
  await tester.pumpWidget(const SizedBox());
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 5));
  }
});

void main() {
  // ------------------------------------------------------------------------------------------------ находка 1
  group('«Обновите PIXELLNET — ключ перенесётся сюда сам» скрыта, пока моста нет (П-4)', () {
    test('флаг выключен, и экраны берут значение именно из него', () {
      expect(kShowOldAppCard, isFalse, reason: 'моста людям нет: обещание «ключ перенесётся сам» было бы неправдой');
      final c = ProviderContainer();
      addTearDown(c.dispose);
      expect(c.read(oldAppCardEnabledProvider), kShowOldAppCard);
    });

    test('решение «показать»: нужны все три — флаг, «мост слишком старый», «не закрыто»', () async {
      ProviderContainer make({required bool enabled, required MigrationOutcome gate, bool dismissed = false}) {
        final c = ProviderContainer(
          overrides: [
            oldAppCardEnabledProvider.overrideWithValue(enabled),
            migrationGateProvider.overrideWith((ref) => Future<MigrationOutcome>.value(gate)),
          ],
        );
        addTearDown(c.dispose);
        if (dismissed) c.read(migrationNoticeDismissedProvider.notifier).state = true;
        return c;
      }

      Future<bool> visible(ProviderContainer c) async {
        await c.read(migrationGateProvider.future);
        return c.read(oldAppCardVisibleProvider);
      }

      expect(await visible(make(enabled: true, gate: const MigrationBridgeTooOld())), isTrue);
      expect(await visible(make(enabled: false, gate: const MigrationBridgeTooOld())), isFalse, reason: 'флаг выключен');
      expect(await visible(make(enabled: true, gate: const MigrationBridgeTooOld(), dismissed: true)), isFalse, reason: 'закрыто крестиком');
      expect(await visible(make(enabled: true, gate: const MigrationNotApplicable('x'))), isFalse, reason: 'мост не «слишком старый»');
      expect(await visible(make(enabled: true, gate: const MigrationFailed('timeout', retryable: true))), isFalse, reason: 'сбой переноса — своя карточка');
    });

    _uiTest('главный экран: у старого моста (0.1.105) плашки и кнопки «Открыть PIXELLNET» нет', (tester) async {
      final rig = await _rig(tester, gate: const MigrationBridgeTooOld());
      await tester.pumpWidget(_app(rig.container, const MigrationNoticeSliver()));
      await _settle(tester);
      expect(find.text(_cardTitle), findsNothing);
      expect(find.text(_cardOpen), findsNothing);
      expect(find.textContaining('старое приложение PIXELLNET'), findsNothing);
      expect(find.text(_haveKey), findsNothing, reason: 'вторая кнопка — часть той же карточки');
    });

    _uiTest('приветствие: у старого моста плашки нет, остаются две обычные строки выбора', (tester) async {
      final rig = await _rig(tester, gate: const MigrationBridgeTooOld());
      await tester.pumpWidget(_app(rig.container, const WelcomePage()));
      await _settle(tester);
      expect(find.text(_cardTitle), findsNothing);
      expect(find.text(_cardOpen), findsNothing);
      expect(find.text(_trialButton), findsOneWidget);
      expect(find.text(_haveKey), findsOneWidget, reason: 'только строка приветствия, без второй кнопки из карточки');
    });

    _uiTest('флаг включён (мост выпущен): плашка на месте — и на главном экране, и в приветствии; код карточки жив', (tester) async {
      final rig = await _rig(tester, gate: const MigrationBridgeTooOld(), oldCardEnabled: true);
      await tester.pumpWidget(_app(rig.container, const MigrationNoticeSliver()));
      await _settle(tester);
      expect(find.text(_cardTitle), findsOneWidget);
      expect(find.text(_cardOpen), findsOneWidget);
      expect(find.text(_haveKey), findsOneWidget);

      await tester.pumpWidget(_app(rig.container, const WelcomePage()));
      await _settle(tester);
      expect(find.text(_cardTitle), findsOneWidget);
      expect(find.text(_cardOpen), findsOneWidget);
      expect(find.text(_haveKey), findsNWidgets(2), reason: 'карточка и строка приветствия');
    });

    _uiTest('флаг включён: крестик закрывает плашку до конца сеанса, как раньше', (tester) async {
      final rig = await _rig(tester, gate: const MigrationBridgeTooOld(), oldCardEnabled: true);
      await tester.pumpWidget(_app(rig.container, const MigrationNoticeSliver()));
      await _settle(tester);
      expect(find.text(_cardTitle), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close));
      await _settle(tester);
      expect(find.text(_cardTitle), findsNothing);
    });

    test('исходники: оба места показа спрашивают общее решение, а не `MigrationNoticeTooOld` напрямую', () {
      String code(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n').split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');
      for (final path in ['lib/features/onboarding/welcome_page.dart', 'lib/features/migration/widget/migration_widgets.dart']) {
        final src = code(path);
        expect(src, contains('ref.watch(oldAppCardVisibleProvider)'), reason: path);
        expect(src, isNot(contains('notice is MigrationNoticeTooOld')), reason: '$path: свой путь в обход флага');
        expect(src, isNot(contains('is MigrationNoticeTooOld &&')), reason: '$path: свой путь в обход флага');
      }
    });
  });

  // ------------------------------------------------------------------------------------------------ находка 2
  group('приветствие: пробный период только по «Попробовать 7 дней»', () {
    _uiTest('«У меня уже есть ключ»: окно добавления ключа открывается, пробного нет — ни заставки, ни запроса к серверу', (tester) async {
      final rig = await _rig(tester);
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
      await _settle(tester);
      expect(find.text(_trialButton), findsOneWidget);
      expect(find.text(_haveKey), findsOneWidget);
      expect(rig.trial.obtainCalls, 0, reason: 'до выбора пробный не стартует (как и раньше)');

      await tester.tap(find.text(_haveKey));
      await _settle(tester);
      await tester.pump(const Duration(seconds: 2));

      expect(rig.sheets.addProfileCalls, 1, reason: 'окно «Буфер/Файл/Сканировать/Вручную» открыто');
      expect(find.text(_splash), findsNothing, reason: 'заставки «Готовим пробный период» нет');
      expect(rig.trial.obtainCalls, 0, reason: 'к серверу за пробным не ходили');
      expect(rig.profiles.urls, isEmpty, reason: 'второй ключ устройства не добавлен');
      expect(rig.prefs.getBool(_welcomeShownKey), isNull, reason: '«приветствие пройдено» ставит только пробный период');
      expect(rig.container.read(startupAutoTrialProvider).isLoading, isFalse);
    });

    _uiTest('«У меня уже есть ключ»: человек вводит свой ключ — на этом всё, пробного нет и после появления ключа', (tester) async {
      final rig = await _rig(tester);
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
      await _settle(tester);
      await tester.tap(find.text(_haveKey));
      await _settle(tester);

      rig.profiles.add('https://pixellnet.com/sub/MY-OWN-KEY'); // «Добавить» в окне ключа
      await _settle(tester);
      await tester.pump(const Duration(seconds: 2));

      expect(find.text(_trialButton), findsNothing, reason: 'ключ есть — приветствие скрыто');
      expect(find.text('главный экран'), findsOneWidget);
      expect(find.text(_splash), findsNothing);
      expect(rig.trial.obtainCalls, 0);
      expect(rig.profiles.urls, ['https://pixellnet.com/sub/MY-OWN-KEY'], reason: 'в приложении один ключ — свой');
    });

    _uiTest('«У меня уже есть ключ» с ссылкой в буфере: ссылка уходит в окно, пробного по-прежнему нет', (tester) async {
      final rig = await _rig(tester, clipboard: 'https://pixellnet.com/sub/FROM-CLIPBOARD');
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
      await _settle(tester);
      expect(find.text('В буфере обмена найдена ссылка'), findsOneWidget);
      await tester.tap(find.text(_haveKey));
      await _settle(tester);
      expect(rig.sheets.lastUrl, 'https://pixellnet.com/sub/FROM-CLIPBOARD');
      expect(rig.trial.obtainCalls, 0);
      expect(find.text(_splash), findsNothing);
    });

    _uiTest('окно закрыли без ключа: человек снова на приветствии и может взять пробный период (тупика нет)', (tester) async {
      final rig = await _rig(tester);
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
      await _settle(tester);
      await tester.tap(find.text(_haveKey));
      await _settle(tester);
      expect(rig.trial.obtainCalls, 0);
      expect(find.text(_trialButton), findsOneWidget, reason: 'приветствие никуда не делось');

      await tester.tap(find.text(_trialButton));
      await _settle(tester);
      expect(rig.trial.obtainCalls, 1);
      expect(rig.profiles.urls, [_trialUrl]);
    });

    _uiTest('«Попробовать 7 дней бесплатно»: как раньше — один запрос пробного, ключ добавлен, приветствие скрыто', (tester) async {
      final rig = await _rig(tester);
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
      await _settle(tester);
      expect(rig.trial.obtainCalls, 0);

      await tester.tap(find.text(_trialButton));
      await _settle(tester);
      await tester.pump(const Duration(seconds: 2));

      expect(rig.trial.obtainCalls, 1, reason: 'ровно один запрос пробного');
      expect(rig.profiles.urls, [_trialUrl], reason: 'пробный ключ добавлен в приложение');
      expect(rig.prefs.getBool(_welcomeShownKey), isTrue, reason: 'приветствие пройдено — больше не покажется');
      expect(find.text(_trialButton), findsNothing);
      expect(find.text('главный экран'), findsOneWidget);
      expect(rig.sheets.addProfileCalls, 0, reason: 'окно ключа не открывалось');
    });

    _uiTest('«Попробовать»: заставка «Готовим пробный период» показывается, пока идёт запрос (как раньше)', (tester) async {
      final rig = await _rig(tester);
      final gate = Completer<void>();
      // сервер отвечает не сразу
      final slow = _SlowTrial(gate.future);
      final c = ProviderContainer(
        overrides: [
          translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
          migrationGateProvider.overrideWith((ref) => Future<MigrationOutcome>.value(const MigrationNotApplicable('x'))),
          migrationFlagsProvider.overrideWith((ref) => Future<MigrationFlags>.value(MigrationFlags(rig.prefs))),
          trialServiceProvider.overrideWithValue(slow),
          profileRepositoryProvider.overrideWith((ref) => Future<ProfileRepository>.value(_FakeRepo(rig.profiles))),
          hasAnyProfileProvider.overrideWith((ref) => rig.profiles.stream()),
          bottomSheetsNotifierProvider.overrideWith(() => rig.sheets),
          migrationPeerProvider.overrideWithValue(_FakePeer()),
          connectionNotifierProvider.overrideWith(_FakeConnection.new),
          activeProxyNotifierProvider.overrideWith(_FakeActiveProxy.new),
          activeProfileProvider.overrideWith(_FakeActiveProfile.new),
        ],
      );
      addTearDown(c.dispose);
      await tester.runAsync(() => c.read(translationsProvider.future));
      await tester.pumpWidget(_app(c, const _StartupHost()));
      await _settle(tester);
      await tester.tap(find.text(_trialButton));
      await _settle(tester);
      expect(find.text(_splash), findsOneWidget);
      expect(slow.obtainCalls, 1);
      gate.complete();
      await _settle(tester);
      expect(find.text(_splash), findsNothing);
      expect(rig.profiles.urls, [_trialUrl]);
    });

    _uiTest('приложение, где приветствие уже пройдено (пробный выбран раньше), и ключа нет: пробный подхватывается сам, как раньше', (tester) async {
      final rig = await _rig(tester, prefs: {_welcomeShownKey: true});
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
      await _settle(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(_trialButton), findsNothing, reason: 'приветствие не возвращается');
      expect(rig.trial.obtainCalls, 1);
      expect(rig.profiles.urls, [_trialUrl]);
    });

    _uiTest('у человека уже есть ключ из переноса или ссылки: ни приветствия, ни пробного', (tester) async {
      final rig = await _rig(tester);
      rig.profiles.value = true; // профиль уже есть к моменту запуска
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
      await _settle(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(_trialButton), findsNothing);
      expect(rig.trial.obtainCalls, 0);
    });

    test('исходники: главный экран берёт решение и пробный период из общих провайдеров, а не считает сам', () {
      String code(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n').split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');
      final home = code('lib/features/home/widget/home_page.dart');
      expect(home, contains('ref.watch(startupDecisionProvider)'));
      expect(home, contains('ref.watch(startupAutoTrialProvider)'));
      expect(home, isNot(contains('decideStartup(')), reason: 'своё решение в обход общего провайдера');
      expect(home, isNot(contains('ref.watch(autoTrialProvider)')), reason: 'пробный нельзя запускать мимо решения о приветствии');

      final welcome = code('lib/features/onboarding/welcome_page.dart');
      final enterKey = RegExp(r'Future<void> _enterKey\([^)]*\)\s*async\s*\{[\s\S]*?\n  \}').firstMatch(welcome)?.group(0) ?? '';
      expect(enterKey, isNotEmpty, reason: 'метод _enterKey не найден');
      expect(enterKey, isNot(contains('_markWelcomeShown')), reason: 'путь «есть ключ» не ставит отметку «приветствие пройдено»');
      expect(enterKey, isNot(contains('autoTrialProvider')));
      final startTrial = RegExp(r'Future<void> _startTrial\(\)\s*async\s*\{[\s\S]*?\n  \}').firstMatch(welcome)?.group(0) ?? '';
      expect(startTrial, contains('_markWelcomeShown'), reason: 'пробный период отмечает приветствие пройденным');
    });
  });

  // ------------------------------------------------------------------------------------------------ A-4
  // Находка теста β 15.12 (POCO): «У меня уже есть ключ» брал из буфера ЛЮБУЮ ссылку `http(s)://` и сразу грузил её →
  // «Не удалось добавить профиль: тайм-аут». Решение владельца: «Только наши ключи». Правило — `OwnKey` (чистый тест — в
  // `test/features/migration/own_key_test.dart`); здесь — что видит и что получает человек. Окно добавления подставное: оно
  // грузит всё, что ему передали в `url`, поэтому «ничего не передали» (`lastUrl == null`) и есть «ничего не грузится».
  group('A-4: из буфера обмена берётся только наш ключ', () {
    const hint = 'В буфере обмена найдена ссылка';
    const emptyHint = 'Введите ключ или ссылку подписки';

    Future<_Rig> openWelcome(WidgetTester tester, String clipboard) async {
      final rig = await _rig(tester, clipboard: clipboard);
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
      await _settle(tester);
      return rig;
    }

    const own = {
      'наша подписка': 'https://pixellnet.com/sub/AbCdEf0123',
      'наша подписка (www)': 'https://www.pixellnet.com/sub/AbCdEf0123',
      'наша подписка (зеркало)': 'https://download.pixellnet.com/sub/AbCdEf0123',
      'код PXN': 'PXN-ABCD-1234',
      'ссылка vless': 'vless://11111111-2222-3333-4444-555555555555@example.org:443?type=tcp#Node',
      'схема pixellnet': 'pixellnet://import?url=https%3A%2F%2Fpixellnet.com%2Fsub%2FAbCdEf0123',
    };
    for (final e in own.entries) {
      _uiTest('наш ключ в буфере (${e.key}): подпись есть, ключ уходит в окно как есть', (tester) async {
        final rig = await openWelcome(tester, e.value);
        expect(find.text(hint), findsOneWidget);
        expect(find.text(emptyHint), findsNothing);
        await tester.tap(find.text(_haveKey));
        await _settle(tester);
        expect(rig.sheets.addProfileCalls, 1);
        expect(rig.sheets.lastUrl, e.value);
        expect(rig.trial.obtainCalls, 0);
      });
    }

    const foreign = {
      'посторонняя https-ссылка': 'https://example.com/some/page',
      'посторонняя https-ссылка с путём /sub/': 'https://example.com/sub/AbCdEf0123',
      'посторонняя http-ссылка': 'http://example.com/',
      'похожий чужой адрес': 'https://pixellnet.com.evil.io/sub/AbCdEf0123',
      'наш хост, но не подписка': 'https://pixellnet.com/dashboard/',
      'наш хост по http': 'http://pixellnet.com/sub/AbCdEf0123',
      'чужая «обёртка» clash://': 'clash://install-config?url=https%3A%2F%2Fexample.com%2Fsub',
      'обычный текст': 'привет, как дела',
      'пустой буфер': '',
      'только пробелы и перевод строки': '  \n ',
    };
    for (final e in foreign.entries) {
      _uiTest('не наш ключ в буфере (${e.key}): подписи нет, окно открывается пустым, ничего не грузится, ошибки нет', (tester) async {
        final rig = await openWelcome(tester, e.value);
        expect(find.text(hint), findsNothing, reason: 'подпись «найдена ссылка» только для нашего ключа');
        expect(find.text(emptyHint), findsOneWidget);
        await tester.tap(find.text(_haveKey));
        await _settle(tester);
        expect(rig.sheets.addProfileCalls, 1, reason: 'окно ввода открылось (человек вставит нужное сам)');
        expect(rig.sheets.lastUrl, isNull, reason: 'чужой текст в окно не ушёл: оно грузит всё, что ему дали');
        expect(rig.profiles.urls, isEmpty);
        expect(rig.trial.obtainCalls, 0, reason: 'и пробный по этому пути не стартует');
        expect(rig.prefs.getBool(_welcomeShownKey), isNull);
        expect(find.text(_splash), findsNothing);
      });
    }

    _uiTest('ключ в буфере с пробелами и переводом строки по краям: уходит без них', (tester) async {
      final rig = await openWelcome(tester, '  https://pixellnet.com/sub/AbCdEf0123\r\n');
      expect(find.text(hint), findsOneWidget);
      await tester.tap(find.text(_haveKey));
      await _settle(tester);
      expect(rig.sheets.lastUrl, 'https://pixellnet.com/sub/AbCdEf0123');
    });

    _uiTest('«Попробовать 7 дней» от буфера не зависит: с посторонней ссылкой в буфере берётся пробный, как раньше', (tester) async {
      final rig = await openWelcome(tester, 'https://example.com/some/page');
      await tester.tap(find.text(_trialButton));
      await _settle(tester);
      expect(rig.trial.obtainCalls, 1);
      expect(rig.profiles.urls, [_trialUrl], reason: 'добавлен пробный ключ, а не ссылка из буфера');
      expect(rig.sheets.addProfileCalls, 0);
    });

    // «Вставить ключ» в шагах ручного переноса (новое приложение): та же кнопка-вставка из буфера.
    for (final c in [
      (text: 'https://pixellnet.com/sub/AbCdEf0123', url: 'https://pixellnet.com/sub/AbCdEf0123', name: 'наш ключ'),
      (text: '  PXN-ABCD-1234 \n', url: 'PXN-ABCD-1234', name: 'код PXN с пробелами'),
      (text: 'https://example.com/some/page', url: null, name: 'посторонняя ссылка'),
      (text: '', url: null, name: 'пустой буфер'),
    ]) {
      _uiTest('«Вставить ключ» (ручной перенос), ${c.name}: в окно уходит ${c.url == null ? 'ничего' : 'ключ'}', (tester) async {
        final rig = await _rig(tester, clipboard: c.text);
        await tester.pumpWidget(_app(rig.container, const SingleChildScrollView(child: MigrationManualSteps())));
        await _settle(tester);
        await tester.tap(find.text('Вставить ключ'));
        await _settle(tester);
        expect(rig.sheets.addProfileCalls, 1);
        expect(rig.sheets.lastUrl, c.url);
      });
    }

    // Ctrl+V в приложении (ПК): `ShortcutWrapper` читает буфер и открывает окно добавления.
    for (final c in [
      (text: 'https://pixellnet.com/sub/AbCdEf0123', url: 'https://pixellnet.com/sub/AbCdEf0123', name: 'наш ключ'),
      (text: 'vless://11111111-2222-3333-4444-555555555555@example.org:443#Node', url: 'vless://11111111-2222-3333-4444-555555555555@example.org:443#Node', name: 'ссылка vless'),
      (text: 'https://example.com/some/page', url: null, name: 'посторонняя ссылка'),
      (text: '', url: null, name: 'пустой буфер'),
    ]) {
      _uiTest('Ctrl+V, ${c.name}: в окно добавления уходит ${c.url == null ? 'ничего (окно пустое, ошибки нет)' : 'ключ'}', (tester) async {
        final rig = await _rig(tester, clipboard: c.text);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: rig.container,
            child: MaterialApp(
              navigatorKey: rootNavKey,
              locale: AppLocale.ru.flutterLocale,
              supportedLocales: AppLocaleUtils.supportedLocales,
              localizationsDelegates: appLocalizationsDelegates,
              home: const ShortcutWrapper(Focus(autofocus: true, child: SizedBox.expand())),
            ),
          ),
        );
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _settle(tester);
        expect(rig.sheets.addProfileCalls, 1, reason: 'Ctrl+V открывает окно добавления');
        expect(rig.sheets.lastUrl, c.url);
      });
    }

    test('исходники: вставка из буфера в шагах переноса идёт через OwnKey', () {
      String code(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n').split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');
      final widgets = code('lib/features/migration/widget/migration_widgets.dart');
      final paste = RegExp(r'Future<void> _paste\(WidgetRef ref\)\s*async\s*\{[\s\S]*?\n  \}').firstMatch(widgets)?.group(0) ?? '';
      expect(paste, isNotEmpty, reason: 'метод _paste не найден');
      expect(paste, contains('showAddProfile(url: OwnKey.pick(text))'));
    });
  });
}

/// Сервер пробного периода, который отвечает по сигналу.
class _SlowTrial extends _FakeTrial {
  _SlowTrial(this.gate);

  final Future<void> gate;

  @override
  Future<TrialInfo> obtainTrial() async {
    obtainCalls++;
    await gate;
    return TrialInfo(subscriptionUrl: _trialUrl, expiresAt: DateTime.now().add(const Duration(days: 7)), trialId: 't');
  }
}
