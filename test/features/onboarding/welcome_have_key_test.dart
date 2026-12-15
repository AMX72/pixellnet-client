// Мост 0.1.106-2, перенос из новой линии (коммит 17ddec7, часть 2; решение владельца 15.12.2026: «Да, перенести»):
// «У меня уже есть ключ» не запускает пробный период («Готовим пробный период» + `POST /api/trial`); пробный берёт только
// «Попробовать 7 дней бесплатно» (как раньше).
//
// ignore_for_file: depend_on_referenced_packages
//
// Настоящие виджеты и провайдеры: `WelcomePage`, `showWelcomeProvider`, `startupAutoTrialProvider`, `autoTrialProvider`.
// Подставные — сервис пробного периода, профили и окно добавления ключа.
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
import 'package:hiddify/features/onboarding/startup_providers.dart';
import 'package:hiddify/features/onboarding/welcome_page.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/data/profile_repository.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/shortcut/shortcut_wrapper.dart';
import 'package:hiddify/features/trial/auto_trial_provider.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

/// Сервис пробного периода, который отвечает по сигналу.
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

/// Кусок главного экрана, который решает судьбу приветствия и пробного периода: те же провайдеры и те же строки, что в
/// `HomePage` (`showWelcomeProvider`, `startupAutoTrialProvider`; исходный текст `HomePage` сверяет тест «исходники» ниже);
/// заставка — как в `HomePage` при `autoTrial.isLoading`.
class _StartupHost extends ConsumerWidget {
  const _StartupHost({this.firstBuildWelcomeLoading});

  /// Тест «первый кадр»: сюда пишется, читалась ли ещё настройка «приветствие пройдено» в самой первой сборке экрана.
  final List<bool>? firstBuildWelcomeLoading;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    firstBuildWelcomeLoading?.add(ref.read(showWelcomeProvider).isLoading);
    final showWelcome = ref.watch(showWelcomeProvider).value ?? false;
    final hasProfile = ref.watch(hasAnyProfileProvider).value ?? false;
    final autoTrial = ref.watch(startupAutoTrialProvider);
    return Stack(
      children: [
        const Center(child: Text('главный экран')),
        if (showWelcome && !hasProfile) const Positioned.fill(child: WelcomePage()),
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

List<Override> _overrides(_FakeTrial trial, _Profiles profiles, _FakeSheets sheets) => [
  translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
  trialServiceProvider.overrideWithValue(trial),
  profileRepositoryProvider.overrideWith((ref) => Future<ProfileRepository>.value(_FakeRepo(profiles))),
  hasAnyProfileProvider.overrideWith((ref) => profiles.stream()),
  bottomSheetsNotifierProvider.overrideWith(() => sheets),
];

Future<_Rig> _rig(WidgetTester tester, {Map<String, Object> prefs = const {}, String clipboard = '', _FakeTrial? trial}) async {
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
    final fakeTrial = trial ?? _FakeTrial();
    final profiles = _Profiles();
    final sheets = _FakeSheets();
    final c = ProviderContainer(overrides: _overrides(fakeTrial, profiles, sheets));
    await c.read(translationsProvider.future);
    return _Rig(c, p, fakeTrial, profiles, sheets);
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

/// Тест с уборкой: дерево убирается, таймеры riverpod дожимаются.
void _uiTest(String name, Future<void> Function(WidgetTester tester) body) => testWidgets(name, (tester) async {
  await body(tester);
  await tester.pumpWidget(const SizedBox());
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 5));
  }
});

/// Исходник без строк-комментариев (для проверок «по тексту»).
String _code(String path) =>
    File(path).readAsStringSync().replaceAll('\r\n', '\n').split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');

void main() {
  group('приветствие: пробный период только по «Попробовать 7 дней»', () {
    _uiTest('первый кадр: пока настройка «приветствие пройдено» ещё читается, пробный не стартует (иначе он уже взят до выбора)', (tester) async {
      final rig = await _rig(tester);
      final firstBuild = <bool>[];
      await tester.pumpWidget(_app(rig.container, _StartupHost(firstBuildWelcomeLoading: firstBuild)));
      // условие теста: в самой первой сборке экрана значение настройки ещё не прочитано (так и на телефоне)
      expect(firstBuild, isNotEmpty);
      expect(firstBuild.first, isTrue, reason: 'условие теста: в первой сборке настройка ещё читается');
      expect(rig.container.exists(autoTrialProvider), isFalse, reason: 'пробный даже не создан');

      await _settle(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(_trialButton), findsOneWidget, reason: 'настройка прочитана — приветствие на месте');
      expect(rig.container.exists(autoTrialProvider), isFalse, reason: 'и пробный по-прежнему не создан: человек ещё ничего не выбрал');
      expect(rig.trial.obtainCalls, 0);
      expect(rig.profiles.urls, isEmpty, reason: 'пробный ключ в приложение не попал');
    });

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
      final gate = Completer<void>();
      final slow = _SlowTrial(gate.future); // сервер отвечает не сразу
      final rig = await _rig(tester, trial: slow);
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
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

    _uiTest('у человека уже есть ключ (обычное обновление рабочего приложения): ни приветствия, ни пробного', (tester) async {
      final rig = await _rig(tester, prefs: {_welcomeShownKey: true});
      rig.profiles.value = true; // профиль уже есть к моменту запуска
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
      await _settle(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(_trialButton), findsNothing);
      expect(rig.trial.obtainCalls, 0);
    });

    _uiTest('ключ есть, но отметки «приветствие пройдено» нет (ввёл свой ключ через «У меня уже есть ключ»): после перезапуска приветствия и пробного нет', (tester) async {
      final rig = await _rig(tester);
      rig.profiles.value = true;
      await tester.pumpWidget(_app(rig.container, const _StartupHost()));
      await _settle(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(rig.prefs.getBool(_welcomeShownKey), isNull);
      expect(find.text(_trialButton), findsNothing, reason: 'приветствие скрыто, пока ключ есть');
      expect(rig.trial.obtainCalls, 0, reason: 'пробный не берётся, пока ключ есть');
    });

    test('исходники: главный экран берёт пробный период из общего провайдера, а не запускает сам', () {
      final home = _code('lib/features/home/widget/home_page.dart');
      expect(home, contains('ref.watch(startupAutoTrialProvider)'));
      expect(home, isNot(contains('ref.watch(autoTrialProvider)')), reason: 'пробный нельзя запускать мимо решения о приветствии');
      expect(home, contains('ref.watch(showWelcomeProvider).value ?? false'), reason: 'тестовая «шапка» повторяет эти строки главного экрана');
      expect(home, contains('ref.watch(hasAnyProfileProvider).value ?? false'));
      expect(home, contains('if (showWelcome && !hasProfile)'));

      final providers = _code('lib/features/onboarding/startup_providers.dart');
      expect(providers, contains('ref.watch(autoTrialProvider)'), reason: 'единственное место, где пробный создаётся при запуске');

      final welcome = _code('lib/features/onboarding/welcome_page.dart');
      final enterKey = RegExp(r'Future<void> _enterKey\([^)]*\)\s*async\s*\{[\s\S]*?\n  \}').firstMatch(welcome)?.group(0) ?? '';
      expect(enterKey, isNotEmpty, reason: 'метод _enterKey не найден');
      expect(enterKey, isNot(contains('_markWelcomeShown')), reason: 'путь «есть ключ» не ставит отметку «приветствие пройдено»');
      expect(enterKey, isNot(contains('showWelcomeProvider')), reason: 'и не пересчитывает приветствие');
      expect(enterKey, isNot(contains('autoTrialProvider')));
      expect(enterKey, contains('showAddProfile'), reason: 'окно добавления ключа по-прежнему открывается');
      final startTrial = RegExp(r'Future<void> _startTrial\(\)\s*async\s*\{[\s\S]*?\n  \}').firstMatch(welcome)?.group(0) ?? '';
      expect(startTrial, contains('_markWelcomeShown'), reason: 'пробный период отмечает приветствие пройденным');
      expect(startTrial, contains('ref.invalidate(autoTrialProvider)'));
    });
  });

  // A-4 (перенос из новой линии; решение владельца 15.12.2026: «Только наши ключи»). Находка теста β 15.12 (POCO): «У меня уже есть
  // ключ» брал из буфера ЛЮБУЮ ссылку `http(s)://` и сразу грузил её → «Не удалось добавить профиль: тайм-аут». Правило — `OwnKey`
  // (чистый тест — `test/features/migration/own_key_test.dart`); здесь — что видит и что получает человек. Окно добавления подставное:
  // оно грузит всё, что ему передали в `url`, поэтому «ничего не передали» (`lastUrl == null`) и есть «ничего не грузится».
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
  });
}
