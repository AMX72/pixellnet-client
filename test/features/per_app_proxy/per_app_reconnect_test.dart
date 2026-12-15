// A-2 (15.12): «Отключить для приложений» — служба Android читает режим и список ОДИН раз, при включении связи
// (`VPNService.openTun`). Приложение, добавленное при включённой связи, оставалось в туннеле до переподключения
// (случай Max). Теперь правка при включённой связи переподключает связь один раз, через паузу после последней правки.
//
// Настоящий ConnectionNotifier (стоп → пауза 1,5 с → запуск), подменено только хранилище ядра; настоящие настройки
// (SharedPreferences) и настоящий PerAppReconnect. Цепочка «база → PerAppProxyService → настройки» здесь не гоняется
// (ей нужны база и плагин списка приложений): проверка начинается с записи в `Preferences.includeApps/excludeApps`.
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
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
import 'package:hiddify/features/per_app_proxy/model/per_app_by_process.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_proxy_mode.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_setting.dart';
import 'package:hiddify/features/per_app_proxy/overview/per_app_reconnect.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  _FakeActive([this.gate]);

  /// Задан — активный профиль «приходит» только когда тест завершит [gate] (окно между «пора» и «профиль прочитан»).
  final Completer<ProfileEntity?>? gate;

  @override
  Stream<ProfileEntity?> build() => gate == null ? Stream.value(_profile) : Stream.fromFuture(gate!.future);
}

class _NoDialog extends DialogNotifier {
  @override
  Future<void> showCustomAlertFromErr(({String type, String? message}) err) async {}
}

/// Пауза до переподключения в тестах (настоящая — 2 с). Правки в тестах идут с шагом [_tap], много меньшим паузы.
const _delay = Duration(milliseconds: 300);
const _tap = Duration(milliseconds: 50);

const _max = 'ru.oneme.app';
const _bank = 'ru.sberbankmobile';

class _Rig {
  _Rig({this.enabled = true});

  final bool enabled;
  final repo = _Repo();
  late final ProviderContainer container;
  Completer<ProfileEntity?>? profileGate;

  Future<void> start({
    PerAppProxyMode mode = PerAppProxyMode.exclude,
    List<String> exclude = const [],
    List<String> include = const [],
    bool overrideEnabled = true,
  }) async {
    SharedPreferences.setMockInitialValues({
      'haptic_feedback': false,
      'started_by_user': false,
      'per_app_proxy_mode': mode.name,
      'per_app_proxy_exclude_list': exclude.join(';'),
      'per_app_proxy_include_list': include.join(';'),
    });
    container = ProviderContainer(
      overrides: [
        connectionRepositoryProvider.overrideWithValue(repo),
        activeProfileProvider.overrideWith(() => _FakeActive(profileGate)),
        dialogNotifierProvider.overrideWith(_NoDialog.new),
        translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
        if (overrideEnabled) perAppReconnectEnabledProvider.overrideWithValue(enabled),
        // пакеты Android (этот файл — про Android); Windows — `windows_per_app_test.dart`
        perAppByProcessProvider.overrideWithValue(false),
        perAppReconnectDelayProvider.overrideWithValue(_delay),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(() => unawaited(repo.status.close()));
    addTearDown(() => WidgetsBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await container.read(sharedPreferencesProvider.future);
    await container.read(translationsProvider.future);
    container.listen(connectionNotifierProvider, (_, _) {}, fireImmediately: true);
    repo.status.add(const Disconnected());
    await pumpEventQueue();
    // как в app.dart: `ref.listen(perAppReconnectProvider, …)` держит провайдер живым
    container.listen(perAppReconnectProvider, (_, _) {}, fireImmediately: true);
  }

  PerAppReconnect? get controller => container.read(perAppReconnectProvider);

  Future<void> push(ConnectionStatus s) async {
    repo.status.add(s);
    await pumpEventQueue();
  }

  /// Связь пошла и дошла до «Подключено» (служба открыла туннель с тем, что сохранено СЕЙЧАС).
  Future<void> connect() async {
    await push(const Connecting());
    await push(const Connected());
  }

  /// Конец перезапуска, как у ядра: запуск → «Подключено».
  Future<void> finishRestart() async {
    await push(const Connecting());
    await push(const Connected());
    repo.pending?.complete(right(unit));
    await pumpEventQueue();
  }

  Future<void> setExclude(List<String> v) => container.read(Preferences.excludeApps.notifier).update(v);

  Future<void> setInclude(List<String> v) => container.read(Preferences.includeApps.notifier).update(v);

  Future<void> setMode(PerAppProxyMode m) => container.read(Preferences.perAppProxyMode.notifier).update(m);

  /// Подождать, пока пройдёт пауза до переподключения с запасом.
  Future<void> waitDelay([Duration extra = const Duration(milliseconds: 250)]) =>
      Future<void>.delayed(_delay + extra);

  Future<void> until(bool Function() test, {Duration within = const Duration(seconds: 6)}) async {
    final end = DateTime.now().add(within);
    while (!test() && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('что видит туннель (PerAppSetting)', () {
    test('«Выключено»: списки не в счёт', () {
      final a = PerAppSetting.of(mode: PerAppProxyMode.off, include: const ['a'], exclude: const ['b']);
      final b = PerAppSetting.of(mode: PerAppProxyMode.off, include: const [], exclude: const []);
      expect(a, b);
    });

    test('берётся список ТОЛЬКО своего режима', () {
      final base = PerAppSetting.of(mode: PerAppProxyMode.exclude, include: const ['x'], exclude: const [_max]);
      final otherInclude = PerAppSetting.of(mode: PerAppProxyMode.exclude, include: const ['y', 'z'], exclude: const [_max]);
      final otherExclude = PerAppSetting.of(mode: PerAppProxyMode.exclude, include: const ['x'], exclude: const [_max, _bank]);
      expect(otherInclude, base, reason: 'в режиме «Исключить» список «Только эти» туннель не читает');
      expect(otherExclude, isNot(base));
    });

    test('порядок, повторы и пустые строки не в счёт (пустой список читается обратно как [""])', () {
      final a = PerAppSetting.of(mode: PerAppProxyMode.exclude, include: const [], exclude: const [_max, _bank]);
      final b = PerAppSetting.of(mode: PerAppProxyMode.exclude, include: const [], exclude: const [_bank, '', _max, _max]);
      expect(b, a);
      expect(b.hashCode, a.hashCode);
    });

    test('«Исключить» с пустым списком — то же, что «Выключено» (экран при открытии сам ставит «Исключить»)', () {
      final off = PerAppSetting.of(mode: PerAppProxyMode.off, include: const [], exclude: const []);
      final emptyExclude = PerAppSetting.of(mode: PerAppProxyMode.exclude, include: const [], exclude: const ['']);
      expect(emptyExclude, off);
      expect(
        PerAppSetting.of(mode: PerAppProxyMode.exclude, include: const [], exclude: const [_max]),
        isNot(off),
        reason: 'с приложением в списке это уже другой туннель',
      );
    });

    test('«Только эти» с пустым списком от «Выключено» отличается (Kotlin не исключает само приложение)', () {
      final off = PerAppSetting.of(mode: PerAppProxyMode.off, include: const [], exclude: const []);
      final emptyInclude = PerAppSetting.of(mode: PerAppProxyMode.include, include: const [], exclude: const []);
      expect(emptyInclude, isNot(off));
    });
  });

  group('связь включена', () {
    test('добавили приложение: через паузу связь переподключается один раз (стоп → запуск)', () async {
      final rig = _Rig();
      await rig.start();
      await rig.connect();
      await rig.setExclude([_max]);
      expect(rig.repo.disconnects, 0, reason: 'сразу не рвём: ждём, не будет ли ещё правок');
      await rig.until(() => rig.repo.connects == 1);
      expect(rig.repo.disconnects, 1);
      expect(rig.repo.connects, 1, reason: 'после стопа — запуск');
      expect(rig.container.read(Preferences.startedByUser), isTrue);
    });

    test('несколько правок подряд (дребезг): связь рвётся один раз и только после ПОСЛЕДНЕЙ правки', () async {
      final rig = _Rig();
      await rig.start();
      await rig.connect();
      await rig.setExclude([_max]);
      await Future<void>.delayed(_tap);
      await rig.setExclude([_max, _bank]);
      await Future<void>.delayed(_tap);
      await rig.setExclude([_max, _bank, 'com.vk.vkclient']);
      // с первой правки прошло больше паузы, с последней — меньше
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(rig.repo.disconnects, 0, reason: 'отсчёт идёт от последней правки, а не от первой');
      await rig.until(() => rig.repo.connects == 1);
      expect(rig.repo.disconnects, 1);
      expect(rig.repo.connects, 1);
      await rig.finishRestart();
      await rig.waitDelay();
      expect(rig.repo.disconnects, 1, reason: 'второго переподключения за те же правки нет');
      expect(rig.repo.connects, 1);
    });

    test('вернули список к прежнему до конца паузы: переподключения нет', () async {
      final rig = _Rig();
      await rig.start(exclude: [_bank]);
      await rig.connect();
      await rig.setExclude([_bank, _max]);
      await Future<void>.delayed(_tap);
      expect(rig.controller!.pending, isTrue);
      await rig.setExclude([_bank]);
      expect(rig.controller!.pending, isFalse, reason: 'вернули как было — отсчёт снят сразу, а не «сработал и ничего не сделал»');
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
      expect(rig.repo.connects, 0);
    });

    test('связь только что включилась, список не трогали: отсчёта нет', () async {
      final rig = _Rig();
      await rig.start(exclude: [_max]);
      await rig.connect();
      expect(rig.controller!.pending, isFalse);
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
      expect(rig.repo.connects, 0);
    });

    test('пора переподключать, но пока читается активный профиль человек отключил связь: связь не включаем', () async {
      final rig = _Rig();
      rig.profileGate = Completer<ProfileEntity?>();
      await rig.start();
      await rig.connect();
      await rig.setExclude([_max]);
      await Future<void>.delayed(_delay + const Duration(milliseconds: 100)); // отсчёт прошёл, ждём профиль
      expect(rig.repo.disconnects, 0);
      await rig.push(const Disconnected()); // человек сам отключил
      rig.profileGate!.complete(_profile);
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0, reason: 'после «Отключить» переподключение не должно вернуть связь');
      expect(rig.repo.connects, 0);
    });

    test('убрали приложение из списка: переподключение (оно вернётся в туннель)', () async {
      final rig = _Rig();
      await rig.start(exclude: [_max, _bank]);
      await rig.connect();
      await rig.setExclude([_bank]);
      await rig.until(() => rig.repo.connects == 1);
      expect(rig.repo.disconnects, 1);
      expect(rig.repo.connects, 1);
    });

    test('сменили только режим (в обоих списках одно и то же приложение): переподключение', () async {
      final rig = _Rig();
      await rig.start(exclude: [_max], include: [_max]);
      await rig.connect();
      await rig.setMode(PerAppProxyMode.include);
      await rig.until(() => rig.repo.connects == 1);
      expect(rig.repo.disconnects, 1);
      expect(rig.repo.connects, 1);
    });

    test('выключили раздельное подключение при непустом списке: переподключение', () async {
      final rig = _Rig();
      await rig.start(exclude: [_max]);
      await rig.connect();
      await rig.setMode(PerAppProxyMode.off);
      await rig.until(() => rig.repo.connects == 1);
      expect(rig.repo.disconnects, 1);
    });

    test('правка списка ДРУГОГО режима туннель не меняет: переподключения нет', () async {
      final rig = _Rig();
      await rig.start(exclude: [_max]);
      await rig.connect();
      await rig.setInclude([_bank]);
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
      expect(rig.repo.connects, 0);
    });

    test('тот же список записан заново (служба при возвращении в приложение пишет его снова): переподключения нет', () async {
      final rig = _Rig();
      await rig.start(exclude: [_max, _bank]);
      await rig.connect();
      await rig.setExclude([_max, _bank]);
      await rig.setExclude([_bank, _max]);
      await rig.setExclude([_bank, _max, '']);
      expect(rig.controller!.pending, isFalse, reason: 'набор тот же — отсчёт даже не начинаем');
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
      expect(rig.repo.connects, 0);
    });

    test('экран при открытии сам переключает «Выключено» на «Исключить», ничего не отмечено: связь не рвём', () async {
      final rig = _Rig();
      await rig.start(mode: PerAppProxyMode.off);
      await rig.connect();
      await rig.setMode(PerAppProxyMode.exclude);
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
      expect(rig.repo.connects, 0);
    });

    test('экран открыт, режим «Выключено» → сам «Исключить» → человек отметил приложение: одно переподключение', () async {
      final rig = _Rig();
      await rig.start(mode: PerAppProxyMode.off);
      await rig.connect();
      await rig.setMode(PerAppProxyMode.exclude);
      await Future<void>.delayed(_tap);
      await rig.setExclude([_max]);
      await rig.until(() => rig.repo.connects == 1);
      expect(rig.repo.disconnects, 1);
      expect(rig.repo.connects, 1);
    });

    test('связь отключили, пока шла пауза: переподключать нечего', () async {
      final rig = _Rig();
      await rig.start();
      await rig.connect();
      await rig.setExclude([_max]);
      expect(rig.controller!.pending, isTrue);
      await rig.push(const Disconnected());
      expect(rig.controller!.pending, isFalse, reason: 'отсчёт снят вместе со связью');
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
      expect(rig.repo.connects, 0);
    });

    test('идёт запуск (Connecting): ждём «Подключено», потом сверяем и переподключаем', () async {
      final rig = _Rig();
      await rig.start();
      await rig.push(const Connecting()); // служба поднимается, туннель открыт со старым списком
      await rig.setExclude([_max]);
      expect(rig.controller!.pending, isFalse, reason: 'пока идёт запуск, связь не трогаем');
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
      await rig.push(const Connected());
      await rig.until(() => rig.repo.connects == 1);
      expect(rig.repo.disconnects, 1);
      expect(rig.repo.connects, 1);
    });

    test('после переподключения «с чем открыт туннель» обновлено: без новых правок тихо, новая правка — ещё одно', () async {
      final rig = _Rig();
      await rig.start();
      await rig.connect();
      await rig.setExclude([_max]);
      await rig.until(() => rig.repo.connects == 1);
      await rig.finishRestart();
      await rig.waitDelay();
      expect(rig.repo.disconnects, 1, reason: 'нового списка никто не менял');
      expect(rig.repo.connects, 1);

      await rig.setExclude([_max, _bank]);
      await rig.until(() => rig.repo.connects == 2);
      expect(rig.repo.disconnects, 2);
      expect(rig.repo.connects, 2);
    });
  });

  group('связь выключена', () {
    test('правка при выключенной связи: ничего не делаем, и при следующем включении переподключения нет', () async {
      final rig = _Rig();
      await rig.start();
      await rig.setExclude([_max]);
      await rig.setMode(PerAppProxyMode.include);
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
      expect(rig.repo.connects, 0);

      await rig.connect(); // служба читает свежие значения сама
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0, reason: 'туннель открыт уже с новым списком');
      expect(rig.repo.connects, 0);
    });

    test('связь включили, выключили, поменяли список, включили снова: старая сверка не тянется', () async {
      final rig = _Rig();
      await rig.start();
      await rig.connect();
      await rig.push(const Disconnecting());
      await rig.push(const Disconnected());
      await rig.setExclude([_max]);
      await rig.connect();
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
      expect(rig.repo.connects, 0);
    });
  });

  group('приложение уходит в фон и возвращается', () {
    test('ушли из приложения до конца паузы: переподключаем сразу (из фона службу Android 12+ может не дать запустить)', () async {
      final rig = _Rig();
      await rig.start();
      await rig.connect();
      await rig.setExclude([_max]);
      expect(rig.controller!.pending, isTrue);
      WidgetsBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await pumpEventQueue();
      expect(rig.repo.disconnects, 1, reason: 'отсчёт не ждём — приложение ещё считается передним');
      expect(rig.controller!.pending, isFalse);
      await rig.until(() => rig.repo.connects == 1);
      expect(rig.repo.connects, 1);
    });

    test('ушли из приложения, отсчёта нет: ничего не делаем', () async {
      final rig = _Rig();
      await rig.start();
      await rig.connect();
      WidgetsBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
    });

    test('правка пришла уже в фоне: из фона не запускаем; вернулись — переподключаем через паузу', () async {
      final rig = _Rig();
      await rig.start();
      await rig.connect();
      WidgetsBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await pumpEventQueue();
      await rig.setExclude([_max]);
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0, reason: 'в фоне службу не перезапускаем');
      expect(rig.controller!.pending, isFalse);

      WidgetsBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(rig.controller!.pending, isTrue, reason: 'вернулись: отсчёт пошёл');
      await rig.until(() => rig.repo.connects == 1);
      expect(rig.repo.disconnects, 1);
      expect(rig.repo.connects, 1);
    });
  });

  group('только Android и Windows', () {
    test('не Android и не Windows (Linux, macOS, iOS): ничего не слушаем, связь не трогаем', () async {
      final rig = _Rig(enabled: false);
      await rig.start();
      expect(rig.controller, isNull);
      await rig.connect();
      await rig.setExclude([_max]);
      await rig.waitDelay();
      expect(rig.repo.disconnects, 0);
      expect(rig.repo.connects, 0);
    });

    test('по умолчанию включено на Android и Windows (T-035)', () async {
      final rig = _Rig();
      await rig.start(overrideEnabled: false);
      final expected = PlatformUtils.isAndroid || PlatformUtils.isWindows;
      expect(rig.container.read(perAppReconnectEnabledProvider), expected);
      expect(rig.controller == null, !expected);
      if (!expected) {
        await rig.connect();
        await rig.setExclude([_max]);
        await rig.waitDelay();
        expect(rig.repo.disconnects, 0, reason: 'на этой системе (не Android и не Windows) раздельного подключения нет');
      }
    });

    test('пауза в приложении — 2 секунды', () {
      expect(kPerAppReconnectDelay, const Duration(seconds: 2));
    });
  });

  group('ворота по исходникам', () {
    String read(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n');

    test('app.dart включает переподключение на Android и Windows рядом со службами списка', () {
      final src = read('lib/features/app/widget/app.dart');
      expect(src, contains('if (PlatformUtils.isAndroid || PlatformUtils.isWindows) ref.listen(perAppReconnectProvider, (_, _) {});'));
      expect(src, contains('if (PlatformUtils.isAndroid) ref.listen(perAppProxyServiceProvider, (_, _) {});'));
      expect(src, contains('if (PlatformUtils.isWindows) ref.listen(windowsPerAppServiceProvider, (_, _) {});'));
    });

    test('переподключение — штатное (ConnectionNotifier.reconnect), а не своя остановка и запуск', () {
      final src = read('lib/features/per_app_proxy/overview/per_app_reconnect.dart');
      expect(src, contains('connectionNotifierProvider.notifier).reconnect(profile)'));
      expect(src, isNot(contains('toggleConnection')));
    });

    test('Dart и Kotlin читают одни и те же ключи: режим и два списка («что видит туннель» — это они)', () async {
      final kt = read('android/app/src/main/kotlin/com/hiddify/hiddify/constant/SettingsKey.kt');
      final prefix = RegExp(r'KEY_PREFIX\s*=\s*"([^"]*)"').firstMatch(kt)!.group(1)!;
      String key(String name) => RegExp('$name\\s*=\\s*"\\\${KEY_PREFIX}([^"]+)"').firstMatch(kt)!.group(1)!;
      expect(prefix, 'flutter.', reason: 'тот же файл, что у плагина shared_preferences');
      SharedPreferences.setMockInitialValues({});
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await c.read(sharedPreferencesProvider.future);
      expect(key('PER_APP_PROXY_MODE'), c.read(Preferences.perAppProxyMode.notifier).entry.key);
      expect(key('PER_APP_PROXY_INCLUDE_LIST'), c.read(Preferences.includeApps.notifier).entry.key);
      expect(key('PER_APP_PROXY_EXCLUDE_LIST'), c.read(Preferences.excludeApps.notifier).entry.key);
    });

    test('служба читает режим и список при открытии туннеля (на этом держится вся правка)', () {
      final vpn = read('android/app/src/main/kotlin/com/hiddify/hiddify/bg/VPNService.kt');
      final open = vpn.substring(vpn.indexOf('override fun openTun'));
      expect(open, contains('Settings.perAppProxyEnabled'));
      expect(open, contains('Settings.perAppProxyList'));
      expect(open, contains('Settings.perAppProxyMode == PerAppProxyMode.INCLUDE'));
    });
  });
}
