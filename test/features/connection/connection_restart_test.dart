import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/router/dialog/dialog_notifier.dart';
import 'package:hiddify/features/connection/data/connection_data_providers.dart';
import 'package:hiddify/features/connection/data/connection_repository.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/features/connection/model/connection_presentation.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/profile/data/profile_parser.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/features/proxy/data/proxy_repository.dart';
import 'package:hiddify/features/proxy/model/proxy_failure.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-027, сверка каталога состояний с ядром, п. 3: приложение само переподключает связь (смена ключа, настроек) —
/// остановка → пауза → запуск. Внутри этого перезапуска окно, значок у часов и уведомление не показывают «Не подключено»
/// (для них это «Переподключаемся», каталог В5.9 раздел 4), а когда запуск кончился — всё как обычно.
/// Настоящий ConnectionNotifier; подменено хранилище ядра. Пауза перезапуска настоящая (1,5 с).

class _Repo implements ConnectionRepository {
  final status = StreamController<ConnectionStatus>();
  Completer<Either<ConnectionFailure, Unit>>? pending;
  int connects = 0;
  int disconnects = 0;

  @override
  SingboxConfigOption? get configOptionsSnapshot => null;

  @override
  TaskEither<ConnectionFailure, Unit> setup() => TaskEither.right(unit);

  @override
  Stream<ConnectionStatus> watchConnectionStatus() => status.stream;

  @override
  TaskEither<ConnectionFailure, Unit> connect(ProfileEntity activeProfile, bool disableMemoryLimit) => TaskEither(() {
    connects++;
    pending = Completer();
    return pending!.future;
  });

  /// Как ядро: «Отключаемся…», потом «Не подключено».
  @override
  TaskEither<ConnectionFailure, Unit> disconnect() => TaskEither(() async {
    disconnects++;
    status.add(const Disconnecting());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    status.add(const Disconnected());
    return right(unit);
  });

  @override
  TaskEither<ConnectionFailure, Unit> reconnect(ProfileEntity activeProfile, bool disableMemoryLimit) =>
      TaskEither.right(unit);
}

final _profile = ProfileEntity.remote(
  id: '1',
  active: true,
  name: 'user_1234',
  url: 'https://pixellnet.com/sub/TOKEN',
  lastUpdate: DateTime(2026),
  subInfo: SubscriptionInfo(upload: 0, download: 0, total: 1, expire: DateTime(2030)),
);

class _FakeActive extends ActiveProfile {
  @override
  Stream<ProfileEntity?> build() => Stream.value(_profile);
}

/// Настоящий ActiveProxyNotifier читает каналы через репозиторий. На каждое подключение — свой поток, как у ядра:
/// пока оно не ответило, данных нет. Так проверяется и то, что Riverpod хранит прежнее значение при пересборке.
class _FakeProxyRepo extends Fake implements ProxyRepository {
  final streams = <StreamController<Either<ProxyFailure, List<OutboundGroup>>>>[];

  @override
  Stream<Either<ProxyFailure, List<OutboundGroup>>> watchActiveProxies() {
    final c = StreamController<Either<ProxyFailure, List<OutboundGroup>>>();
    streams.add(c);
    return c.stream;
  }
}

class _SpyDialog extends DialogNotifier {
  int shown = 0;

  @override
  Future<void> showCustomAlertFromErr(({String type, String? message}) err) async {
    shown++;
  }
}

class _Rig {
  final repo = _Repo();
  final dialog = _SpyDialog();
  final proxies = _FakeProxyRepo();
  late final ProviderContainer container;
  final presented = <ConnectionStatus?>[];

  ConnectionNotifier get notifier => container.read(connectionNotifierProvider.notifier);
  bool get restarting => container.read(connectionRestartingProvider);

  Future<void> start() async {
    SharedPreferences.setMockInitialValues({'haptic_feedback': false, 'started_by_user': false});
    container = ProviderContainer(
      overrides: [
        connectionRepositoryProvider.overrideWithValue(repo),
        activeProfileProvider.overrideWith(_FakeActive.new),
        proxyRepositoryProvider.overrideWithValue(proxies),
        dialogNotifierProvider.overrideWith(() => dialog),
        translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(() => unawaited(repo.status.close()));
    addTearDown(() {
      for (final c in proxies.streams) {
        unawaited(c.close());
      }
    });
    await container.read(sharedPreferencesProvider.future);
    await container.read(translationsProvider.future);
    container.listen(connectionNotifierProvider, (_, _) {}, fireImmediately: true);
    container.listen(presentedConnectionProvider, (_, next) => presented.add(next), fireImmediately: true);
    repo.status.add(const Disconnected());
    await pumpEventQueue();
  }

  Future<void> push(ConnectionStatus s) async {
    repo.status.add(s);
    await pumpEventQueue();
  }

  /// Ядро сообщило задержку выбранного канала (в потоке ТЕКУЩЕГО подключения).
  Future<void> answer(int ms) async {
    proxies.streams.last.add(
      right([
        OutboundGroup(tag: 'select', items: [OutboundInfo(tag: 'vega', urlTestDelay: ms)]),
      ]),
    );
    await pumpEventQueue();
  }

  /// Связь уже работает и канал ответил — то, с чего начинается перезапуск.
  Future<void> connected() async {
    await push(const Connected());
    await answer(90);
  }
}

void main() {
  test('перезапуск: от «Подключено» до «Подключено» ни разу не «Отключаемся…» и не «Не подключено»; флаг снимается по концу запуска', () async {
    final rig = _Rig();
    await rig.start();
    await rig.connected();
    expect(rig.presented.last, const Connected());
    final mark = rig.presented.length;

    final restart = rig.notifier.reconnect(_profile); // остановка → пауза 1,5 с → запуск
    await pumpEventQueue();
    expect(rig.restarting, isTrue);
    await restart; // дошло до запуска
    expect(rig.repo.disconnects, 1);
    expect(rig.repo.connects, 1, reason: 'запуск пошёл');
    expect(rig.restarting, isTrue, reason: 'запуск ещё идёт — флаг держится до его конца');
    expect(rig.presented.last, const Connecting());

    await rig.push(const Connecting()); // ядро: STARTING
    await rig.push(const Connected()); // ядро: WAITING (никто не ответил)
    rig.repo.pending!.complete(right(unit));
    await pumpEventQueue();
    expect(rig.restarting, isFalse, reason: 'запуск кончился');
    expect(rig.presented.last, const Connecting(), reason: 'ядро работает, канал ещё не ответил');
    await rig.answer(77);
    expect(rig.presented.last, const Connected());

    final during = rig.presented.sublist(mark);
    expect(during.whereType<Disconnected>(), isEmpty, reason: 'внутри своего перезапуска «Не подключено» не показываем');
    expect(during.whereType<Disconnecting>(), isEmpty);
    expect(during.contains(const Connecting()), isTrue);
  });

  test('запуск после перезапуска не удался: флаг снят, ошибка видна как обычно', () async {
    final rig = _Rig();
    await rig.start();
    await rig.connected();
    await rig.notifier.reconnect(_profile);
    expect(rig.restarting, isTrue);
    rig.repo.pending!.complete(left(ConnectionFailure.unexpected('boom')));
    await pumpEventQueue();
    expect(rig.restarting, isFalse, reason: 'иначе экран остался бы на «Подключение…» навсегда');
    expect(rig.dialog.shown, 1);
    // ядро остановлено (как после сбоя запуска) — человек видит «Не подключено», а не «Подключение…»
    await rig.push(const Disconnected());
    expect(rig.presented.last, anyOf(isNull, const Disconnected()));
  });

  test('«Отмена» в паузе между остановкой и запуском: запуска нет, флаг снят, видно «Не подключено»', () async {
    final rig = _Rig();
    await rig.start();
    await rig.connected();
    final restart = rig.notifier.reconnect(_profile);
    await Future<void>.delayed(const Duration(milliseconds: 300)); // остановка прошла, идёт пауза
    expect(rig.restarting, isTrue);
    expect(rig.presented.last, const Connecting());

    await rig.notifier.cancelConnecting();
    await restart;
    await pumpEventQueue();
    expect(rig.repo.connects, 0, reason: 'после «Отмены» запускать нечего');
    expect(rig.restarting, isFalse);
    expect(rig.presented.last, const Disconnected());
    expect(container(rig).read(Preferences.startedByUser), isFalse);
  });

  test('второе подключение подряд: задержка прошлого подключения не даёт «Подключено» до первого ответа нового', () async {
    final rig = _Rig();
    await rig.start();
    await rig.connected(); // первое подключение, канал ответил (90)
    expect(rig.presented.last, const Connected());
    await rig.push(const Disconnected()); // человек отключился
    expect(rig.presented.last, const Disconnected());

    await rig.push(const Connecting());
    await rig.push(const Connected()); // ядро: WAITING; новый поток каналов пока молчит
    expect(rig.presented.last, const Connecting(), reason: 'прошлые 90 мс — не ответ нового подключения');
    expect(rig.presented.where((s) => s == const Connected()).length, 1, reason: '«Подключено» было только в первом подключении');
    await rig.answer(120);
    expect(rig.presented.last, const Connected());
  });

  test('обычное «Отключить» (не перезапуск) показывается сразу: «Отключаемся…», потом «Не подключено»', () async {
    final rig = _Rig();
    await rig.start();
    await rig.connected();
    final mark = rig.presented.length;
    await rig.notifier.toggleConnection(); // Connected → отключить
    await pumpEventQueue();
    final during = rig.presented.sublist(mark);
    expect(rig.restarting, isFalse);
    expect(during, containsAllInOrder(const [Disconnecting(), Disconnected()]));
  });
}

ProviderContainer container(_Rig rig) => rig.container;
