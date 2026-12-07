// T-027, шаг 4 — что человек видит после переноса (пункт 4 §3.4 и дополнение психолога текстов от 06.12):
//   «Ключ доступа перенесён» → «Подключить» → только после первого подключения «Старое приложение больше не нужно»;
//   «Позже» → баннер ≤ 3 показов → «О приложении»; отмена в системном окне — не ошибка.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/fallback_localizations.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/migration/migration_channel_peer.dart';
import 'package:hiddify/features/migration/migration_date.dart';
import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hiddify/features/migration/migration_importer.dart';
import 'package:hiddify/features/migration/migration_messages.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/migration/migration_ui_state.dart';
import 'package:hiddify/features/migration/widget/migration_widgets.dart';
import 'package:hiddify/features/profile/data/profile_parser.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:intl/intl.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart' show OutboundInfo;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Подставной канал к мосту: что установлено и что ответит окно удаления.
class FakeChannelPeer implements ChannelMigrationPeer {
  FakeChannelPeer({this.state = PeerState.trusted, this.removal = PeerRemoval.removed});

  PeerState state;
  PeerRemoval removal;
  String? label;
  int uninstallCalls = 0;
  int openCalls = 0;

  @override
  Future<PeerState?> peerState() async => state;

  @override
  Future<String?> oldAppLabel() async => label;

  @override
  Future<PeerRemoval> uninstallPeer() async {
    uninstallCalls++;
    if (removal == PeerRemoval.removed) state = PeerState.notInstalled;
    return removal;
  }

  @override
  Future<bool> openPeer() async {
    openCalls++;
    return true;
  }

  @override
  Future<Object?> status() async => {'ok': true, 'state': state.wire};

  @override
  Future<Object?> hello() async => throw UnimplementedError();

  @override
  Future<Object?> getBundle() async => throw UnimplementedError();

  @override
  Future<Object?> ack({required int importedProfiles, required String newVersion}) async => throw UnimplementedError();
}

class FakeConnection extends ConnectionNotifier {
  FakeConnection(this.controller, {this.initial});

  final StreamController<ConnectionStatus> controller;

  /// Состояние, которое уже было к моменту первой подписки (ядро работало до запуска окна).
  final ConnectionStatus? initial;
  int toggles = 0;

  @override
  Stream<ConnectionStatus> build() async* {
    if (initial != null) yield initial!;
    yield* controller.stream;
  }

  @override
  Future<void> toggleConnection() async => toggles++;
}

/// Задержка ВЫБРАННОГО канала, какой её отдаёт ядро: 0 — ещё не ответил, 1…64999 — ответил, 65535 — не ответил.
/// Новому подписчику сразу отдаётся текущее значение (как кэш последних групп у настоящего сервиса).
class FakeChannelFeed {
  FakeChannelFeed(this.delay);

  int delay;
  final StreamController<OutboundInfo> _updates = StreamController<OutboundInfo>.broadcast();

  Stream<OutboundInfo> get stream async* {
    yield OutboundInfo(tag: 'vega', urlTestDelay: delay);
    yield* _updates.stream;
  }

  void answer(int ms) {
    delay = ms;
    _updates.add(OutboundInfo(tag: 'vega', urlTestDelay: ms));
  }

  Future<void> close() => _updates.close();
}

class FakeActiveProxy extends ActiveProxyNotifier {
  FakeActiveProxy(this.feed);

  final FakeChannelFeed feed;

  @override
  Stream<OutboundInfo> build() => feed.stream;
}

class FakeActive extends ActiveProfile {
  FakeActive(this.profile);

  final ProfileEntity? profile;

  @override
  Stream<ProfileEntity?> build() => Stream.value(profile);
}

ProfileEntity profileWith({DateTime? expire}) => ProfileEntity.remote(
  id: '1',
  active: true,
  name: 'user',
  url: 'https://pixellnet.com/sub/TOKEN',
  lastUpdate: DateTime(2026),
  subInfo: expire == null ? null : SubscriptionInfo(upload: 0, download: 0, total: 1, expire: expire),
);

const imported = MigrationImported(imported: 1, skippedLocal: 0, skippedOther: 0, ackSent: true, installIdMoved: true);

class _Env {
  _Env(this.container, this.flags, this.peer, this.status, this.feed, this.initialStatus);

  final ProviderContainer container;
  final MigrationFlags flags;
  final FakeChannelPeer peer;
  final StreamController<ConnectionStatus> status;
  final FakeChannelFeed feed;
  final ConnectionStatus? initialStatus;

  MigrationStage get stage => container.read(migrationStageProvider);
  MigrationStageNotifier get notifier => container.read(migrationStageProvider.notifier);

  Future<void> settle() async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }
}

Future<_Env> _env({
  MigrationOutcome outcome = imported,
  Map<String, Object> prefs = const {MigrationKeys.done: true, MigrationKeys.screenPending: true},
  FakeChannelPeer? peer,
  ProfileEntity? profile,
  bool listen = true,
  // Задержка выбранного канала с самого начала: по умолчанию канал уже ответил («Подключено» = ядро работает и канал отвечает);
  // 0 — канал ещё молчит (ядро в WAITING, окно говорит «Подключение…»).
  int channelDelay = 90,
  ConnectionStatus? initialStatus,
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final flags = MigrationFlags(await SharedPreferences.getInstance());
  final fakePeer = peer ?? FakeChannelPeer();
  final status = StreamController<ConnectionStatus>.broadcast();
  final feed = FakeChannelFeed(channelDelay);
  final container = ProviderContainer(
    overrides: [
      migrationGateProvider.overrideWith((ref) async => outcome),
      migrationFlagsProvider.overrideWith((ref) async => flags),
      migrationPeerProvider.overrideWithValue(fakePeer),
      connectionNotifierProvider.overrideWith(() => FakeConnection(status, initial: initialStatus)),
      activeProxyNotifierProvider.overrideWith(() => FakeActiveProxy(feed)),
      activeProfileProvider.overrideWith(() => FakeActive(profile)),
    ],
  );
  addTearDown(() async {
    container.dispose();
    await status.close();
    await feed.close();
  });
  final env = _Env(container, flags, fakePeer, status, feed, initialStatus);
  if (listen) {
    container.listen(migrationStageProvider, (_, _) {});
    container.listen(connectionNotifierProvider, (_, _) {}); // как на главном экране: связь всегда под наблюдением
  }
  await container.read(migrationGateProvider.future);
  await env.settle();
  return env;
}

/// Виджет-тест с уборкой: дерево убирается, таймеры riverpod (отложенное удаление провайдеров) дожимаются до проверки
/// «таймеров не осталось».
void uiTest(String name, Future<void> Function(WidgetTester tester) body) => testWidgets(name, (tester) async {
  await body(tester);
  await tester.pumpWidget(const SizedBox());
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 5));
  }
});

void main() {
  group('порядок после переноса: «Подключить» раньше «Удалить старое»', () {
    test('после переноса — «Ключ доступа перенесён»; удаление НЕ предлагается', () async {
      final env = await _env();
      expect(env.stage, MigrationStage.moved);
      expect(env.flags.connectedOnce, isFalse);
    });

    test('«Позже» на экране переноса не открывает удаление: до первого подключения оно не предлагается', () async {
      final env = await _env();
      await env.notifier.dismissMoved();
      expect(env.stage, MigrationStage.none);
      expect(env.flags.screenPending, isFalse);
      expect(env.flags.connectedOnce, isFalse);
      // другие поводы спросить «удалить?» не срабатывают
      await env.notifier.onConnected(); // защита: вызов без подключения не должен ничего менять... но это и есть «подключение»
    });

    test('подключение удалось → предлагается удалить старое (один раз)', () async {
      final env = await _env();
      env.status.add(const ConnectionStatus.connecting());
      await env.settle();
      expect(env.stage, MigrationStage.moved, reason: 'подключение ещё идёт');
      expect(env.flags.connectedOnce, isFalse);
      env.status.add(const ConnectionStatus.connected());
      await env.settle();
      expect(env.flags.connectedOnce, isTrue);
      expect(env.flags.screenPending, isFalse);
      expect(env.stage, MigrationStage.removeOld);
    });

    // T-027 (находки 1–2 каталога состояний В5.9): «связь есть» = выбранный канал ответил, как в окне, а не «ядро работает».
    test('ядро уже работает (WAITING), а выбранный канал молчит — удаление НЕ предлагается; канал ответил — предлагается', () async {
      final env = await _env(channelDelay: 0);
      env.status.add(const ConnectionStatus.connecting());
      env.status.add(const ConnectionStatus.connected()); // в окне при этом «Подключение…»
      await env.settle();
      expect(env.stage, MigrationStage.moved, reason: 'канал ещё не ответил');
      expect(env.flags.connectedOnce, isFalse);
      env.feed.answer(65535); // проверка провалилась: это не ответ
      await env.settle();
      expect(env.stage, MigrationStage.moved);
      expect(env.flags.connectedOnce, isFalse);
      env.feed.answer(131);
      await env.settle();
      expect(env.flags.connectedOnce, isTrue);
      expect(env.flags.screenPending, isFalse);
      expect(env.stage, MigrationStage.removeOld);
    });

    test('канал пропал после ответа и ответил снова — предложение всё равно одно', () async {
      final env = await _env(channelDelay: 0);
      env.status.add(const ConnectionStatus.connected());
      env.feed.answer(90);
      await env.settle();
      expect(env.stage, MigrationStage.removeOld);
      await env.notifier.deferRemoval();
      env.feed.answer(65535);
      await env.settle();
      env.feed.answer(70);
      await env.settle();
      expect(env.stage, MigrationStage.none);
    });

    test('при запуске ядро уже работает, канал молчит — предложения нет, «Ключ перенесён» остаётся; ответил — предложение', () async {
      final env = await _env(outcome: const MigrationAlreadyDone(), channelDelay: 0, initialStatus: const ConnectionStatus.connected());
      expect(env.flags.connectedOnce, isFalse);
      expect(env.stage, MigrationStage.moved);
      env.feed.answer(120);
      await env.settle();
      expect(env.flags.connectedOnce, isTrue);
      expect(env.stage, MigrationStage.removeOld);
    });

    test('при запуске канал уже ответил (автоподключение, быстрый «Подключить») — предложение не пропущено', () async {
      final env = await _env(outcome: const MigrationAlreadyDone(), channelDelay: 120, initialStatus: const ConnectionStatus.connected());
      expect(env.flags.connectedOnce, isTrue);
      expect(env.stage, MigrationStage.removeOld);
    });

    test('отключились и подключились снова — повторного предложения нет, если человек сказал «Позже»', () async {
      final env = await _env();
      env.status.add(const ConnectionStatus.connected());
      await env.settle();
      await env.notifier.deferRemoval();
      expect(env.stage, MigrationStage.none);
      env.status.add(const ConnectionStatus.disconnected());
      env.status.add(const ConnectionStatus.connected());
      await env.settle();
      expect(env.stage, MigrationStage.none);
    });

    test('старого приложения уже нет — удаление не предлагается', () async {
      final env = await _env(peer: FakeChannelPeer(state: PeerState.notInstalled));
      env.status.add(const ConnectionStatus.connected());
      await env.settle();
      expect(env.stage, MigrationStage.none);
    });

    test('что-то не перенеслось — вместо удаления «Часть не перенеслась», старое не удаляем', () async {
      final env = await _env(prefs: {MigrationKeys.done: true, MigrationKeys.screenPending: true, MigrationKeys.skippedLocal: 1});
      env.status.add(const ConnectionStatus.connected());
      await env.settle();
      expect(env.stage, MigrationStage.skippedInfo);
      env.notifier.acknowledgeSkipped();
      expect(env.stage, MigrationStage.none);
      await env.notifier.reopenRemoval();
      expect(env.stage, MigrationStage.none, reason: 'при неперенесённом баннер и «О приложении» тоже не зовут удалять');
    });

    test('перенос не делался (обычный запуск): подключение ничего не предлагает', () async {
      final env = await _env(outcome: const MigrationNotApplicable('bridge_not_installed'), prefs: const {});
      env.status.add(const ConnectionStatus.connected());
      await env.settle();
      expect(env.stage, MigrationStage.none);
      expect(env.flags.connectedOnce, isFalse);
    });

    test('процесс убили после подключения, не дав ответа: при следующем запуске предложение возвращается', () async {
      final env = await _env(
        outcome: const MigrationAlreadyDone(),
        prefs: {MigrationKeys.done: true, MigrationKeys.connectedOnce: true},
      );
      expect(env.stage, MigrationStage.removeOld);
    });

    test('процесс убили до подключения, экран «перенесён» не пройден: он показывается снова', () async {
      final env = await _env(outcome: const MigrationAlreadyDone(), prefs: {MigrationKeys.done: true, MigrationKeys.screenPending: true});
      expect(env.stage, MigrationStage.moved);
    });
  });

  group('удаление старого: отмена — не ошибка', () {
    Future<_Env> afterConnect(FakeChannelPeer peer) async {
      final env = await _env(peer: peer);
      env.status.add(const ConnectionStatus.connected());
      await env.settle();
      expect(env.stage, MigrationStage.removeOld);
      return env;
    }

    test('«Отмена» в системном окне → спокойный возврат «Попробовать снова», старое по-прежнему можно удалить', () async {
      final peer = FakeChannelPeer(removal: PeerRemoval.cancelled);
      final env = await afterConnect(peer);
      final r = await env.notifier.removeOld();
      expect(r, PeerRemoval.cancelled);
      expect(env.stage, MigrationStage.removeCancelled);
      expect(env.flags.oldRemoved, isFalse);
      peer.removal = PeerRemoval.removed; // второй заход: удалили
      await env.notifier.removeOld();
      expect(env.stage, MigrationStage.none);
      expect(env.flags.oldRemoved, isTrue);
      expect(peer.uninstallCalls, 2);
    });

    test('система не смогла удалить — тот же спокойный экран, без красного', () async {
      final env = await afterConnect(FakeChannelPeer(removal: PeerRemoval.failed));
      await env.notifier.removeOld();
      expect(env.stage, MigrationStage.removeCancelled);
    });

    test('прошивка не отдала результат окна, но пакета уже нет — считаем удалённым', () async {
      final peer = FakeChannelPeer(removal: PeerRemoval.cancelled);
      final env = await afterConnect(peer);
      peer.state = PeerState.notInstalled; // человека не спрашивали второй раз: он нажал «ОК», а код пришёл как «отмена»
      await env.notifier.removeOld();
      expect(env.stage, MigrationStage.none);
      expect(env.flags.oldRemoved, isTrue);
    });

    test('«Позже» в окне отмены → баннер', () async {
      final env = await afterConnect(FakeChannelPeer(removal: PeerRemoval.cancelled));
      await env.notifier.removeOld();
      await env.notifier.deferRemoval();
      expect(env.flags.removeDeferred, isTrue);
      expect(await env.container.read(migrationBannerProvider.future), isTrue);
    });
  });

  group('баннер «старое можно удалить» — не больше трёх показов, потом «О приложении»', () {
    Future<_Env> deferred() async {
      final env = await _env();
      env.status.add(const ConnectionStatus.connected());
      await env.settle();
      await env.notifier.deferRemoval();
      return env;
    }

    test('до «Позже» баннера нет; после — есть', () async {
      final env = await _env();
      expect(env.flags.bannerAllowed, isFalse);
      env.status.add(const ConnectionStatus.connected());
      await env.settle();
      expect(env.flags.bannerAllowed, isFalse, reason: 'человек ещё не отказывался');
      await env.notifier.deferRemoval();
      expect(env.flags.bannerAllowed, isTrue);
      expect(await env.container.read(migrationBannerProvider.future), isTrue);
    });

    test('три показа — и баннер больше не показывается; зато появляется пункт в «О приложении»', () async {
      final env = await deferred();
      expect(await env.container.read(migrationAboutEntryProvider.future), isTrue, reason: '«Позже» уже сказано');
      for (var i = 1; i <= 3; i++) {
        expect(env.flags.bannerAllowed, isTrue, reason: 'показ №$i разрешён');
        await env.flags.countBannerShown();
      }
      expect(env.flags.bannerShown, 3);
      expect(env.flags.bannerAllowed, isFalse, reason: 'четвёртого показа нет');
      expect(await env.container.read(migrationAboutEntryProvider.future), isTrue);
    });

    test('крестик закрывает баннер насовсем', () async {
      final env = await deferred();
      await env.flags.setBool(MigrationKeys.bannerClosed, true);
      expect(env.flags.bannerAllowed, isFalse);
    });

    test('старое удалили — ни баннера, ни пункта в «О приложении»', () async {
      final env = await deferred();
      env.peer.state = PeerState.notInstalled;
      env.container.invalidate(migrationBannerProvider);
      env.container.invalidate(migrationAboutEntryProvider);
      expect(await env.container.read(migrationBannerProvider.future), isFalse);
      expect(await env.container.read(migrationAboutEntryProvider.future), isFalse);
    });

    test('нажатие на баннер открывает то же предложение удалить', () async {
      final env = await deferred();
      await env.notifier.reopenRemoval();
      expect(env.stage, MigrationStage.removeOld);
    });

    test('показ засчитывается: счётчик растёт на 1', () async {
      final env = await deferred();
      expect(env.flags.bannerShown, 0);
      await env.flags.countBannerShown();
      expect(env.flags.bannerShown, 1);
    });
  });

  group('карточки сбоя и подсказка про старый мост', () {
    test('timeout/unavailable → «можно повторить»; остальное → ручной путь; мост без службы → подсказка в приветствии', () async {
      final cases = <MigrationOutcome, Type>{
        const MigrationFailed('timeout', retryable: true): MigrationNoticeFailed,
        const MigrationFailed('peer_untrusted', retryable: false): MigrationNoticeFailed,
        const MigrationBridgeTooOld(): MigrationNoticeTooOld,
      };
      for (final e in cases.entries) {
        final c = ProviderContainer(overrides: [migrationGateProvider.overrideWith((ref) async => e.key)]);
        addTearDown(c.dispose);
        await c.read(migrationGateProvider.future);
        final notice = c.read(migrationNoticeProvider);
        expect(notice.runtimeType, e.value);
        if (notice is MigrationNoticeFailed) expect(notice.retryable, (e.key as MigrationFailed).retryable);
      }
      for (final quiet in <MigrationOutcome>[const MigrationNotApplicable('x'), const MigrationNothingToMove(), imported, const MigrationAlreadyDone()]) {
        final c = ProviderContainer(overrides: [migrationGateProvider.overrideWith((ref) async => quiet)]);
        addTearDown(c.dispose);
        await c.read(migrationGateProvider.future);
        expect(c.read(migrationNoticeProvider), isNull);
      }
    });
  });

  // ------------------------------------------------------------------------------------------------ экраны

  group('экраны (ru)', () {
    Future<ProviderContainer> container(WidgetTester tester, _Env env, {ProfileEntity? profile, AppLocale locale = AppLocale.ru}) async {
      final c = ProviderContainer(
        overrides: [
          translationsProvider.overrideWith((ref) => locale.buildTranslations()),
          migrationGateProvider.overrideWith((ref) async => imported),
          migrationFlagsProvider.overrideWith((ref) async => env.flags),
          migrationPeerProvider.overrideWithValue(env.peer),
          connectionNotifierProvider.overrideWith(() => FakeConnection(env.status, initial: env.initialStatus)),
          activeProxyNotifierProvider.overrideWith(() => FakeActiveProxy(env.feed)),
          activeProfileProvider.overrideWith(() => FakeActive(profile)),
        ],
      );
      addTearDown(c.dispose);
      await tester.runAsync(() => c.read(translationsProvider.future));
      return c;
    }

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 5));
      }
    }

    Widget app(ProviderContainer c, Widget home, {AppLocale locale = AppLocale.ru}) => UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        locale: locale.flutterLocale,
        supportedLocales: AppLocaleUtils.supportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: Scaffold(body: home),
      ),
    );

    uiTest('«Ключ доступа перенесён»: первая кнопка — «Подключить»; про удаление — ни слова', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      final c = await container(tester, env, profile: profileWith());
      await tester.pumpWidget(app(c, const MigrationMovedPage()));
      await tester.pump();
      await tester.pump();

      expect(find.text('Ключ доступа перенесён'), findsOneWidget);
      expect(find.textContaining('PXLLNET — новое имя PIXELLNET'), findsOneWidget);
      expect(find.textContaining('нажмите «ОК»'), findsOneWidget);
      expect(find.text('Подключить'), findsOneWidget);
      expect(find.textContaining('Удалить'), findsNothing);
      expect(find.textContaining('Старое приложение'), findsNothing);
      // даты нет — строки «Доступ до» нет (в пакете переноса даты нет)
      expect(find.textContaining('Доступ до'), findsNothing);

      await tester.tap(find.text('Подключить'));
      await tester.pump();
      expect((c.read(connectionNotifierProvider.notifier) as FakeConnection).toggles, 1);
    });

    uiTest('дата срока показывается, только когда она известна (пришла с подпиской)', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      final c = await container(tester, env, profile: profileWith(expire: DateTime.now().add(const Duration(days: 20))));
      await tester.pumpWidget(app(c, const MigrationMovedPage()));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Доступ до'), findsOneWidget);
      expect(find.text('Подключить'), findsOneWidget);
    });

    uiTest('«Доступ до 30 дек. 2099 г.» — одна точка в конце, а не две (находка шага 7)', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      final c = await container(tester, env, profile: profileWith(expire: DateTime(2099, 12, 30)));
      await tester.runAsync(() => c.read(migrationDateReadyProvider.future)); // формат даты intl, а не число
      await tester.pumpWidget(app(c, const MigrationMovedPage()));
      await tester.pump();
      await tester.pump();
      final line = tester.widgetList<Text>(find.byType(Text)).map((w) => w.data ?? '').firstWhere((x) => x.startsWith('Доступ до'));
      expect(line, 'Доступ до 30 дек. 2099 г.');
    });

    uiTest('срок закончился: «Продлить доступ» вместо «Подключить», не Telegram', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      final c = await container(tester, env, profile: profileWith(expire: DateTime.now().subtract(const Duration(days: 1))));
      await tester.pumpWidget(app(c, const MigrationMovedPage()));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Пробный период закончился — продлим бесплатно'), findsOneWidget);
      expect(find.text('Продлить доступ'), findsOneWidget);
      expect(find.text('Подключить'), findsNothing);
      expect(find.textContaining('pixellnet_support'), findsNothing);
      expect(find.textContaining('t.me'), findsNothing);
    });

    uiTest('профиль ещё грузится: кнопка «Ищем каналы…» не нажимается', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      final c = await container(tester, env, profile: null);
      await tester.pumpWidget(app(c, const MigrationMovedPage()));
      await tester.pump();
      await tester.pump();
      expect(find.text('Ищем каналы…'), findsOneWidget);
      final btn = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(btn.onPressed, isNull);
    });

    uiTest('человек отменил системный запрос на подключение: тот же экран, спокойно, кнопка «Ещё раз», без ошибки', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      final c = await container(tester, env, profile: profileWith());
      await tester.pumpWidget(app(c, const MigrationMovedPage()));
      await tester.pump();
      env.status.add(const ConnectionStatus.disconnected(ConnectionFailure.missingVpnPermission()));
      await tester.pump();
      await tester.pump();
      expect(find.text('Ещё раз'), findsOneWidget);
      expect(find.text('Подключить'), findsNothing);
      expect(find.textContaining('Телефон спросит разрешение'), findsOneWidget, reason: 'подсказка про окно остаётся на месте');
      expect(find.textContaining('Ошибка'), findsNothing);
      expect(find.textContaining('ошибк'), findsNothing);
    });

    uiTest('ядро работает, а канал ещё молчит: кнопка занята и не нажимается (как «Подключение…» в окне); ответил — «Подключить» снова', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false, channelDelay: 0)))!;
      final c = await container(tester, env, profile: profileWith());
      await tester.pumpWidget(app(c, const MigrationMovedPage()));
      await tester.pump();
      env.status.add(const ConnectionStatus.connected());
      await tester.pump();
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('Подключить'), findsNothing);
      expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull, reason: 'нажатие на «занято» не должно переключать связь');
      expect(find.text('Позже'), findsOneWidget, reason: 'выход с экрана остаётся');
      expect((c.read(connectionNotifierProvider.notifier) as FakeConnection).toggles, 0);

      env.feed.answer(120);
      await tester.pump();
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    uiTest('«Удалить старое»: объясняет заранее, что телефон переспросит; «Позже» рядом', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      env.status.add(const ConnectionStatus.connected());
      final c = await container(tester, env, profile: profileWith());
      c.read(migrationStageProvider);
      await tester.runAsync(() async {
        c.listen(migrationStageProvider, (_, _) {});
        c.listen(connectionNotifierProvider, (_, _) {});
        await Future<void>.delayed(const Duration(milliseconds: 20));
        env.status.add(const ConnectionStatus.connected());
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpWidget(app(c, const MigrationFlowHost()));
      await settle(tester);
      expect(c.read(migrationStageProvider), MigrationStage.removeOld);
      expect(find.text('Старое приложение больше не нужно'), findsOneWidget);
      expect(find.textContaining('Ключ уже в PXLLNET — ничего не пропадёт'), findsOneWidget);
      expect(find.textContaining('Телефон переспросит'), findsOneWidget);
      expect(find.text('Удалить старое'), findsOneWidget);
      expect(find.text('Позже'), findsOneWidget);
    });

    Future<void> toStage(WidgetTester tester, ProviderContainer c, Future<void> Function() act) async {
      await tester.runAsync(() async {
        c.listen(migrationStageProvider, (_, _) {});
        c.listen(connectionNotifierProvider, (_, _) {});
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await act();
        await Future<void>.delayed(const Duration(milliseconds: 40));
      });
    }

    uiTest('подпись значка старого приложения — как её показывает телефон; не прочиталась — строка из переводов', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      env.peer.label = 'PIXELLNET (старый)';
      final c = await container(tester, env, profile: profileWith());
      await toStage(tester, c, () async => env.status.add(const ConnectionStatus.connected()));
      await tester.pumpWidget(app(c, const MigrationFlowHost()));
      await settle(tester);
      expect(find.textContaining('Удалите PIXELLNET (старый), чтобы не путать значки'), findsOneWidget);

      final env2 = (await tester.runAsync(() => _env(listen: false)))!;
      env2.peer.label = null;
      final c2 = await container(tester, env2, profile: profileWith());
      await toStage(tester, c2, () async => env2.status.add(const ConnectionStatus.connected()));
      await tester.pumpWidget(app(c2, const MigrationFlowHost()));
      await settle(tester);
      expect(find.textContaining('Удалите PIXELLNET (старое), чтобы не путать значки'), findsOneWidget);
    });

    uiTest('что-то не перенеслось: «Не все ключи перенеслись», удалить не предлагается, есть «Написать в поддержку»', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false, prefs: {MigrationKeys.done: true, MigrationKeys.screenPending: true, MigrationKeys.skippedLocal: 2})))!;
      final c = await container(tester, env, profile: profileWith());
      await toStage(tester, c, () async => env.status.add(const ConnectionStatus.connected()));
      await tester.pumpWidget(app(c, const MigrationFlowHost()));
      await settle(tester);
      expect(c.read(migrationStageProvider), MigrationStage.skippedInfo);
      expect(find.text('Не все ключи перенеслись'), findsOneWidget);
      expect(find.textContaining('Старое приложение пока не удаляйте'), findsOneWidget);
      expect(find.text('Удалить старое'), findsNothing);
      expect(find.textContaining('Старое приложение больше не нужно'), findsNothing);
      expect(find.text('Написать в поддержку'), findsOneWidget);
    });

    uiTest('«Ещё раз» в карточке сбоя включается через 60 секунд, не раньше', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      final c = await container(tester, env);
      await tester.pumpWidget(app(c, const MigrationFailedCard(retryable: true)));
      await tester.pump();
      expect(find.text('Ключ пока не перенёсся'), findsOneWidget);
      expect(find.text('Ещё раз'), findsOneWidget);
      var btn = tester.widget<FilledButton>(find.byWidgetPredicate((w) => w is FilledButton));
      expect(btn.onPressed, isNull);
      await tester.pump(const Duration(seconds: 59));
      btn = tester.widget<FilledButton>(find.byWidgetPredicate((w) => w is FilledButton));
      expect(btn.onPressed, isNull, reason: 'на 59-й секунде ещё рано');
      await tester.pump(const Duration(seconds: 2));
      btn = tester.widget<FilledButton>(find.byWidgetPredicate((w) => w is FilledButton));
      expect(btn.onPressed, isNotNull);
      expect(find.text('Перенести вручную'), findsOneWidget);
    });

    uiTest('ручной перенос: шаги «Ключ» → «Копировать», кнопки «Открыть старое приложение» и «Вставить ключ», поддержка — бот', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      env.peer.label = 'PIXELLNET (старое)';
      final c = await container(tester, env);
      await tester.pumpWidget(app(c, const MigrationFailedCard(retryable: false)));
      await tester.pump();
      await tester.pump();
      expect(find.text('Перенесите ключ вручную'), findsOneWidget);
      expect(find.textContaining('1. Откройте PIXELLNET (старое).'), findsOneWidget);
      expect(find.textContaining('2. Нажмите «Ключ», потом «Копировать».'), findsOneWidget);
      expect(find.textContaining('3. Вернитесь сюда и нажмите «Вставить ключ».'), findsOneWidget);
      expect(find.text('Открыть старое приложение'), findsOneWidget);
      expect(find.text('Вставить ключ'), findsOneWidget);
      expect(find.text('Написать в поддержку'), findsOneWidget);
      await tester.tap(find.text('Открыть старое приложение'));
      await tester.pump();
      expect(env.peer.openCalls, 1);
    });

    uiTest('подсказка про старый мост (0.1.105): обновить, и второй путь «У меня уже есть ключ»', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false)))!;
      final c = await container(tester, env);
      await tester.pumpWidget(app(c, const MigrationOldAppCard()));
      await tester.pump();
      expect(find.text('Обновите PIXELLNET — ключ перенесётся сюда сам'), findsOneWidget);
      expect(find.text('Открыть PIXELLNET'), findsOneWidget);
      expect(find.text('У меня уже есть ключ'), findsOneWidget);
    });

    uiTest('баннер: показывается после «Позже», засчитывается один раз; после трёх показов его нет', (tester) async {
      final env = (await tester.runAsync(() => _env(listen: false, prefs: {MigrationKeys.done: true, MigrationKeys.connectedOnce: true, MigrationKeys.removeDeferred: true})))!;
      env.peer.label = 'PIXELLNET (старое)';
      final c = await container(tester, env);
      await tester.runAsync(() => c.read(migrationBannerProvider.future));
      await tester.pumpWidget(app(c, const MigrationNoticeSliver()));
      await settle(tester);
      expect(find.text('PIXELLNET (старое) можно удалить ›'), findsOneWidget);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      expect(env.flags.bannerShown, 1);

      final env3 = (await tester.runAsync(() => _env(listen: false, prefs: {MigrationKeys.done: true, MigrationKeys.connectedOnce: true, MigrationKeys.removeDeferred: true, MigrationKeys.bannerShown: 3})))!;
      final c3 = await container(tester, env3);
      await tester.pumpWidget(app(c3, const MigrationNoticeSliver()));
      await settle(tester);
      expect(find.textContaining('можно удалить'), findsNothing);
    });
  });

  group('дата «Доступ до …»', () {
    final date = DateTime(2026, 12, 14);

    test('данные intl ещё не загружены — числом', () {
      expect(formatAccessDate(date, 'ru', ready: false), '14.12.2026');
    });

    test('«Доступ до …»: ни на одном из 12 языков нет двойной точки; у ru без исправления она была («г..»)', () async {
      await initMigrationDateFormats();
      final d = DateTime(2026, 12, 30);
      for (final l in AppLocale.values) {
        final t = await l.buildTranslations();
        final raw = t.ui.migration.until(date: formatAccessDate(d, l.languageCode, ready: true));
        final line = closeSentence(raw);
        expect(line.contains('..'), isFalse, reason: '${l.languageCode}: $line');
        expect(line, contains('2026'), reason: l.languageCode);
        if (l == AppLocale.ru) {
          expect(raw, 'Доступ до 30 дек. 2026 г..', reason: 'так было до исправления');
          expect(line, 'Доступ до 30 дек. 2026 г.');
        }
      }
    });

    test('closeSentence: снимает одну лишнюю точку, остальное не трогает', () {
      expect(closeSentence('до 30 дек. 2026 г..'), 'до 30 дек. 2026 г.');
      expect(closeSentence('до 30 дек. 2026 г.'), 'до 30 дек. 2026 г.');
      expect(closeSentence('Access until Dec 30, 2026.'), 'Access until Dec 30, 2026.');
      expect(closeSentence('Ждём...'), 'Ждём...', reason: 'многоточие не трогаем');
      expect(closeSentence(''), '');
      expect(closeSentence('.'), '.');
    });

    test('все 12 языков: либо формат intl, либо число (таджикский и туркменский, если в intl их нет)', () async {
      await initMigrationDateFormats();
      for (final lang in ['ru', 'en', 'kk', 'ky', 'uk', 'be', 'az', 'hy', 'ka', 'tg', 'tk', 'uz']) {
        final r = formatAccessDate(date, lang, ready: true);
        expect(r, contains('2026'), reason: lang);
        if (!DateFormat.localeExists(lang)) {
          expect(r, '14.12.2026', reason: '$lang: формата дат в intl нет — число');
        }
      }
      expect(formatAccessDate(date, 'xx', ready: true), '14.12.2026');
    });
  });

  // «Связь есть» в экранах переноса — одно правило с окном, значком у часов и уведомлением (connection_presentation.dart).
  // Ворота: исходники читаем как текст (без строк-комментариев) — второго правила «ядро работает = подключено» там быть не должно.
  group('экраны переноса читают состояние связи из общего правила, а не своё (ворота: исходник как текст)', () {
    String code(String path) => File(path)
        .readAsStringSync()
        .replaceAll('\r\n', '\n')
        .split('\n')
        .where((line) => !line.trimLeft().startsWith('//'))
        .join('\n');

    for (final path in ['lib/features/migration/migration_ui_state.dart', 'lib/features/migration/widget/migration_widgets.dart']) {
      test(path.split('/').last, () {
        final src = code(path);
        expect(src.contains("import 'package:hiddify/features/connection/model/connection_presentation.dart';"), isTrue);
        expect(src.contains('presentedConnectionProvider'), isTrue);
        // `ref.watch(connectionNotifierProvider)` / `ref.read(connectionNotifierProvider).valueOrNull` — сырое «ядро работает»;
        // `connectionNotifierProvider.notifier` (команда «Подключить») — можно
        expect(RegExp(r'connectionNotifierProvider\s*\)').hasMatch(src), isFalse, reason: 'сырое состояние ядра вместо общего правила');
      });
    }
  });
}
