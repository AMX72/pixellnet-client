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
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/profile/data/profile_parser.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-027, находка 3 каталога состояний В5.9: «Отмена» при «Подключение…» действительно отменяет —
/// и не оставляет за собой ни окна с ошибкой, ни подключения, которое поднялось после отмены.
/// Здесь настоящий ConnectionNotifier; подменено только хранилище ядра (ConnectionRepository).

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

  @override
  TaskEither<ConnectionFailure, Unit> disconnect() => TaskEither(() async {
    disconnects++;
    status.add(const Disconnected());
    return right(unit);
  });

  @override
  TaskEither<ConnectionFailure, Unit> reconnect(ProfileEntity activeProfile, bool disableMemoryLimit) =>
      TaskEither.right(unit);
}

class _FakeActive extends ActiveProfile {
  @override
  Stream<ProfileEntity?> build() => Stream.value(
    ProfileEntity.remote(
      id: '1',
      active: true,
      name: 'user_1234',
      url: 'https://pixellnet.com/sub/TOKEN',
      lastUpdate: DateTime(2026),
      subInfo: SubscriptionInfo(upload: 0, download: 0, total: 1, expire: DateTime(2030)),
    ),
  );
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
  late final ProviderContainer container;

  ConnectionNotifier get notifier => container.read(connectionNotifierProvider.notifier);
  bool get startedByUser => container.read(Preferences.startedByUser);
  AsyncValue<ConnectionStatus> get state => container.read(connectionNotifierProvider);

  Future<void> start({bool startedByUser = false}) async {
    // звук/вибрацию в тесте выключаем: HapticFeedback без платформы не нужен
    SharedPreferences.setMockInitialValues({'haptic_feedback': false, 'started_by_user': startedByUser});
    container = ProviderContainer(
      overrides: [
        connectionRepositoryProvider.overrideWithValue(repo),
        activeProfileProvider.overrideWith(_FakeActive.new),
        dialogNotifierProvider.overrideWith(() => dialog),
        translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(() => unawaited(repo.status.close()));
    await container.read(sharedPreferencesProvider.future);
    await container.read(translationsProvider.future);
    container.listen(connectionNotifierProvider, (_, _) {}, fireImmediately: true);
    repo.status.add(const Disconnected());
    await pumpEventQueue();
  }

  Future<void> push(ConnectionStatus s) async {
    repo.status.add(s);
    await pumpEventQueue();
  }

  /// «Подключить»: человек нажал, запуск пошёл и «застрял» (ядро ещё поднимается).
  Future<void> pressConnect() async {
    await notifier.toggleConnection();
    await pumpEventQueue();
  }

  void finishStart(Either<ConnectionFailure, Unit> result) => repo.pending!.complete(result);
}

void main() {
  test('«Отмена» во время запуска: связь останавливается, повторять запрос не нужно, ошибки на экране нет', () async {
    final rig = _Rig();
    await rig.start();
    await rig.pressConnect();
    expect(rig.repo.connects, 1);
    expect(rig.startedByUser, isTrue, reason: 'человек нажал «Подключить»');
    await rig.push(const Connecting());

    await rig.notifier.cancelConnecting();
    expect(rig.repo.disconnects, 1);
    expect(rig.state.valueOrNull, const Disconnected());
    expect(rig.startedByUser, isFalse, reason: 'как у «Отключить»: связь не нужна, при следующем запуске сама не включится');

    // запуск, который шёл в это время, закончился сбоем (его оборвала сама остановка) — это не ошибка для человека
    rig.finishStart(left(ConnectionFailure.unexpected('background core is not started yet!')));
    await pumpEventQueue();
    expect(rig.dialog.shown, 0, reason: 'после «Отмены» окна «Непредвиденная ошибка» быть не должно');
    expect(rig.state is AsyncError, isFalse);
    expect(rig.state.valueOrNull, const Disconnected());
  });

  test('«Отмена» во время запуска, а запуск всё же дошёл до конца: связь гасится ещё раз, а не включается после отмены', () async {
    final rig = _Rig();
    await rig.start();
    await rig.pressConnect();
    await rig.push(const Connecting());

    await rig.notifier.cancelConnecting();
    expect(rig.repo.disconnects, 1);

    rig.finishStart(right(unit));
    await pumpEventQueue();
    expect(rig.repo.disconnects, 2, reason: 'остановка, ушедшая до подъёма ядра, могла ничего не остановить');
    expect(rig.dialog.shown, 0);
  });

  test('«Отмена», пока ядро уже работает, а канал молчит (запуск закончился): останавливает, без повторной остановки', () async {
    final rig = _Rig();
    await rig.start();
    await rig.pressConnect();
    rig.finishStart(right(unit)); // запуск вернулся: ядро поднято, ждёт ответа каналов
    await pumpEventQueue();
    await rig.push(const Connected()); // ядро: WAITING

    await rig.notifier.cancelConnecting();
    await pumpEventQueue();
    expect(rig.repo.disconnects, 1);
    expect(rig.state.valueOrNull, const Disconnected());
    expect(rig.startedByUser, isFalse);
  });

  test('отметка «человек отменил» не прилипает: следующее подключение, которое не вышло, показывает ошибку как раньше', () async {
    final rig = _Rig();
    await rig.start();
    // прежний запуск вернулся, потом «Отмена»
    await rig.pressConnect();
    rig.finishStart(right(unit));
    await pumpEventQueue();
    await rig.push(const Connected());
    await rig.notifier.cancelConnecting();
    await pumpEventQueue();
    expect(rig.repo.disconnects, 1);

    // новое подключение с настоящим сбоем
    await rig.pressConnect();
    expect(rig.repo.connects, 2);
    rig.finishStart(left(ConnectionFailure.unexpected('boom')));
    await pumpEventQueue();
    expect(rig.dialog.shown, 1, reason: 'настоящий сбой человек обязан увидеть');
    expect(rig.state is AsyncError, isTrue);
  });

  test('«Отмена» посреди запуска не гасит ошибки следующего подключения (отметка сбрасывается с новым запуском)', () async {
    final rig = _Rig();
    await rig.start();
    await rig.pressConnect();
    await rig.push(const Connecting());
    await rig.notifier.cancelConnecting();
    rig.finishStart(left(ConnectionFailure.unexpected('оборван остановкой')));
    await pumpEventQueue();
    expect(rig.dialog.shown, 0);

    await rig.pressConnect();
    expect(rig.repo.connects, 2);
    rig.finishStart(left(ConnectionFailure.unexpected('настоящий сбой')));
    await pumpEventQueue();
    expect(rig.dialog.shown, 1, reason: 'новый запуск, новая отметка: настоящий сбой должен быть виден');
  });

  test('без «Отмены» сбой запуска, как раньше: окно с ошибкой, отметка «запускал человек» снята', () async {
    final rig = _Rig();
    await rig.start();
    await rig.pressConnect();
    expect(rig.startedByUser, isTrue);
    rig.finishStart(left(ConnectionFailure.unexpected('boom')));
    await pumpEventQueue();
    expect(rig.dialog.shown, 1);
    expect(rig.state is AsyncError, isTrue);
    expect(rig.startedByUser, isFalse);
  });

  test('toggleConnection при «Подключение…» по-прежнему молчит (поэтому «Отмена» ходит через cancelConnecting)', () async {
    final rig = _Rig();
    await rig.start();
    await rig.pressConnect();
    await rig.push(const Connecting());
    await rig.notifier.toggleConnection();
    await pumpEventQueue();
    expect(rig.repo.disconnects, 0);
  });
}
