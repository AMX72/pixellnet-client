import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/fallback_localizations.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/home/widget/home_page.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/profile/overview/profiles_notifier.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/hiddifycore/core_setup_problem.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-027, находки 1–3 каталога состояний В5.9: главный экран.
///  1–2: «Подключено» — только когда выбранный канал ответил; до ответа «Подключение…» и кнопка «Отмена»;
///  3: «Отмена» при «Подключение…» действительно отменяет (раньше звала toggleConnection, а он молча выходил).

class _FakeConnection extends ConnectionNotifier {
  _FakeConnection(this.events, this.calls);
  final StreamController<ConnectionStatus> events;
  final List<String> calls;

  @override
  Stream<ConnectionStatus> build() => events.stream;

  @override
  Future<void> toggleConnection() async => calls.add('toggle');

  @override
  Future<void> cancelConnecting() async => calls.add('cancel');

  @override
  Future<void> abortConnection() async => calls.add('abort');
}

class _FakeActiveProxy extends ActiveProxyNotifier {
  _FakeActiveProxy(this.events);
  final StreamController<OutboundInfo> events;

  @override
  Stream<OutboundInfo> build() => events.stream;
}

class _FakeActiveProfile extends ActiveProfile {
  @override
  Stream<ProfileEntity?> build() => Stream.value(null);
}

class _FakeProfiles extends ProfilesNotifier {
  @override
  Stream<List<ProfileEntity>> build() => Stream.value(const []);
}

class _Rig {
  _Rig(this.tester);
  final WidgetTester tester;
  final connection = StreamController<ConnectionStatus>();
  final active = StreamController<OutboundInfo>();
  final calls = <String>[];
  late final ProviderContainer container;
  late final Translations t;

  Future<void> start() async {
    container = ProviderContainer(
      overrides: [
        translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
        connectionNotifierProvider.overrideWith(() => _FakeConnection(connection, calls)),
        activeProxyNotifierProvider.overrideWith(() => _FakeActiveProxy(active)),
        activeProfileProvider.overrideWith(_FakeActiveProfile.new),
        profilesNotifierProvider.overrideWith(_FakeProfiles.new),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(() => unawaited(connection.close()));
    addTearDown(() => unawaited(active.close()));
    await tester.runAsync(() => container.read(translationsProvider.future));
    t = container.read(translationsProvider).requireValue;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: AppLocale.ru.flutterLocale,
          supportedLocales: AppLocaleUtils.supportedLocales,
          localizationsDelegates: appLocalizationsDelegates,
          home: const Scaffold(body: SingleChildScrollView(child: StatusHero())),
        ),
      ),
    );
    await settle();
  }

  /// Не pumpAndSettle: у «Подключение…» бесконечно мигает точка.
  Future<void> settle() async {
    for (var i = 0; i < 3; i++) {
      await tester.pump();
    }
  }

  Future<void> emit(ConnectionStatus s, {int? delay}) async {
    connection.add(s);
    if (delay != null) active.add(OutboundInfo(tag: 'vega', tagDisplay: 'Vega', urlTestDelay: delay));
    await settle();
  }

  Future<void> answer(int delay) async {
    active.add(OutboundInfo(tag: 'vega', tagDisplay: 'Vega', urlTestDelay: delay));
    await settle();
  }

  Finder get word => find.text(t.connection.connected);
  Finder get connecting => find.text(t.connection.connecting);
  Finder get cancel => find.text(t.pages.home.cancel);
  Finder get disconnect => find.text(t.connection.disconnect);
  Finder get connect => find.text(t.connection.connect);
  Finder get notConnected => find.text(t.pages.home.notConnected);
  Finder get busyHint => find.text(t.errors.connectivity.otherAppBusy);
}

void main() {
  group('находки 1–2: слово «Подключено» только по ответу канала', () {
    testWidgets('ядро работает, канал молчит (ядро в WAITING / NO_AVAILABLE_PROXIES) - «Подключение…» и «Отмена», не «Подключено»', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      await rig.emit(const Connected(), delay: 0);

      expect(rig.connecting, findsOneWidget);
      expect(rig.cancel, findsOneWidget);
      expect(rig.word, findsNothing, reason: 'человек не должен читать «Подключено», пока ни один канал не ответил');
      expect(rig.disconnect, findsNothing);
    });

    testWidgets('канал ответил - «Подключено» и «Отключить»', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      await rig.emit(const Connected(), delay: 131);

      expect(rig.word, findsOneWidget);
      expect(rig.disconnect, findsOneWidget);
      expect(rig.connecting, findsNothing);
      expect(rig.cancel, findsNothing);
    });

    testWidgets('«таймаут» канала (65535) - тоже «Подключение…»', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      await rig.emit(const Connected(), delay: 65535);
      expect(rig.connecting, findsOneWidget);
      expect(rig.word, findsNothing);
    });

    testWidgets('слово меняется на глазах: сначала «Подключение…», по ответу «Подключено», канал пропал - снова «Подключение…»', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      await rig.emit(const Connected(), delay: 0);
      expect(rig.connecting, findsOneWidget);

      await rig.answer(131);
      expect(rig.word, findsOneWidget);
      expect(rig.connecting, findsNothing);

      await rig.answer(65535);
      expect(rig.connecting, findsOneWidget);
      expect(rig.word, findsNothing);
    });

    testWidgets('идёт запуск (Connecting) - «Подключение…», «Отмена»', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      await rig.emit(const Connecting());
      expect(rig.connecting, findsOneWidget);
      expect(rig.cancel, findsOneWidget);
    });

    testWidgets('не подключено - «Не подключено» и «Подключить»', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      await rig.emit(const Disconnected());
      expect(rig.notConnected, findsOneWidget);
      expect(rig.connect, findsOneWidget);
      expect(rig.word, findsNothing);
    });
  });

  group('находка 3: «Отмена» отменяет', () {
    testWidgets('«Отмена» при запуске (Connecting) зовёт отмену, а не toggleConnection', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      await rig.emit(const Connecting());
      await tester.tap(rig.cancel);
      await rig.settle();
      expect(rig.calls, ['cancel']);
    });

    testWidgets('«Отмена», пока ядро работает, а канал молчит, тоже отменяет', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      await rig.emit(const Connected(), delay: 0);
      await tester.tap(rig.cancel);
      await rig.settle();
      expect(rig.calls, ['cancel']);
    });

    testWidgets('«Отключить» (канал ответил) и «Подключить» работают как раньше - toggleConnection', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      await rig.emit(const Connected(), delay: 90);
      await tester.tap(rig.disconnect);
      await rig.settle();
      expect(rig.calls, ['toggle']);

      await rig.emit(const Disconnected());
      await tester.tap(rig.connect);
      await rig.settle();
      expect(rig.calls, ['toggle', 'toggle']);
    });
  });

  // Мелочи проверки на POCO (#228): передний порт ядра занят чужой программой. Раньше под «Не подключено» не было ничего.
  group('передний порт занят: под «Не подключено» сказано, что делать', () {
    testWidgets('причина «порт занят» и не подключено - под словом статуса подсказка на языке приложения', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      rig.container.read(coreSetupProblemProvider.notifier).state = CoreSetupProblem.portBusy;
      await rig.emit(const Disconnected());

      expect(rig.notConnected, findsOneWidget);
      expect(rig.busyHint, findsOneWidget);
      expect(find.textContaining('Другое приложение'), findsOneWidget);
      expect(find.textContaining('PlatformException'), findsNothing);
      expect(find.textContaining('17088'), findsNothing);
      expect(rig.connect, findsOneWidget, reason: '«Подключить» остаётся: человек закрыл чужую программу и нажимает снова');
    });

    testWidgets('причины нет - подсказки нет', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      await rig.emit(const Disconnected());

      expect(rig.notConnected, findsOneWidget);
      expect(rig.busyHint, findsNothing);
    });

    testWidgets('чужой ушёл (причина снята) - подсказка пропадает без перезапуска окна', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      rig.container.read(coreSetupProblemProvider.notifier).state = CoreSetupProblem.portBusy;
      await rig.emit(const Disconnected());
      expect(rig.busyHint, findsOneWidget);

      rig.container.read(coreSetupProblemProvider.notifier).state = null;
      await rig.settle();

      expect(rig.busyHint, findsNothing);
      expect(rig.notConnected, findsOneWidget);
    });

    testWidgets('связь работает или запускается - подсказки нет, даже если причина ещё не снята', (tester) async {
      final rig = _Rig(tester);
      await rig.start();
      rig.container.read(coreSetupProblemProvider.notifier).state = CoreSetupProblem.portBusy;

      await rig.emit(const Connecting());
      expect(rig.busyHint, findsNothing);

      await rig.emit(const Connected(), delay: 120);
      expect(rig.busyHint, findsNothing);
      expect(rig.word, findsOneWidget);
    });
  });
}
