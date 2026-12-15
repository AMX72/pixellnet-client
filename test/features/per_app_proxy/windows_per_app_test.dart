// T-035 (15.12): «Отключить для приложений» на Windows — отмеченные программы идут напрямую.
//
// До правки на ПК строка была, а списка никто не читал: экран висел на кружке (список «установленных пакетов» — плагин Android),
// отметки никуда не шли. Теперь: программы с открытым окном (по названию) → отметки в базе → настройки приложения
// (`WindowsPerAppService`) → настройки ядра (`per-app-process`, одно правило маршрута; сторона ядра — `pixellnet_per_app.go`
// и `v2/config/pixellnettest/per_app_test.go`) и переподключение A-2 (один раз после последней отметки).
//
// Настоящие здесь: настройки (SharedPreferences), `ConfigOptions.singboxConfigOptions`, `ConfigOptionNotifier`,
// `ConnectionNotifier` (стоп → пауза → запуск), `PerAppReconnect`, `WindowsPerAppService`, экран. Подменены: хранилище ядра, база
// (поток отметок), открытые окна.
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/db/db.dart';
import 'package:hiddify/core/localization/fallback_localizations.dart';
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
import 'package:hiddify/features/per_app_proxy/data/app_proxy_data_source.dart';
import 'package:hiddify/features/per_app_proxy/data/selected_data_provider.dart';
import 'package:hiddify/features/per_app_proxy/data/windows_programs.dart';
import 'package:hiddify/features/per_app_proxy/model/app_package_info.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_by_process.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_proxy_mode.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_setting.dart';
import 'package:hiddify/features/per_app_proxy/model/pkg_flag.dart';
import 'package:hiddify/features/per_app_proxy/model/windows_process_name.dart';
import 'package:hiddify/features/per_app_proxy/overview/per_app_proxy_page.dart';
import 'package:hiddify/features/per_app_proxy/overview/per_app_reconnect.dart';
import 'package:hiddify/features/per_app_proxy/overview/windows_per_app_service.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/route_rules/notifier/rules_notifier.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/features/settings/notifier/config_option/config_option_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/config/route_rule.pb.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:win32/win32.dart' as w32;

const _max = 'Max.exe';
const _chrome = 'chrome.exe';
const _bankApp = 'sber.exe';
const _androidPkg = 'ru.oneme.app';

const _delay = Duration(milliseconds: 300);
const _tap = Duration(milliseconds: 50);

AppProxyEntry _entry(AppProxyMode mode, String name, [int flags = 1]) =>
    AppProxyEntry(mode: mode, pkgName: name, flags: flags);

/// База отметок: поток на режим, как у настоящей (`watchAll`), и запись отметки (`updatePkg`) — как у настоящей.
class _FakeData implements AppProxyDataSource {
  _FakeData([Map<AppProxyMode, List<AppProxyEntry>>? rows]) {
    for (final mode in AppProxyMode.values) {
      _rows[mode] = [...?rows?[mode]];
    }
  }

  final _rows = <AppProxyMode, List<AppProxyEntry>>{};
  final _streams = {
    AppProxyMode.include: StreamController<List<AppProxyEntry>>.broadcast(),
    AppProxyMode.exclude: StreamController<List<AppProxyEntry>>.broadcast(),
  };
  final updates = <(AppProxyMode, String)>[];

  @override
  Stream<List<AppProxyEntry>> watchAll({required AppProxyMode mode}) async* {
    yield [..._rows[mode]!];
    yield* _streams[mode]!.stream;
  }

  void set(AppProxyMode mode, List<AppProxyEntry> rows) {
    _rows[mode] = rows;
    _streams[mode]!.add([...rows]);
  }

  /// Отметка так, как делает база: нет записи — «выбрано человеком»; есть и не из автовыбора — запись удаляется.
  @override
  Future<void> updatePkg({required String pkg, required AppProxyMode mode}) async {
    updates.add((mode, pkg));
    final rows = [..._rows[mode]!];
    final at = rows.indexWhere((e) => e.pkgName == pkg);
    if (at < 0) {
      rows.add(_entry(mode, pkg));
    } else {
      rows.removeAt(at);
    }
    set(mode, rows);
  }

  void close() {
    for (final s in _streams.values) {
      unawaited(s.close());
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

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

class _NoDialog extends DialogNotifier {
  @override
  Future<void> showCustomAlertFromErr(({String type, String? message}) err) async {}
}

/// Своих правил маршрутов у человека нет (настоящий список читает файл в папке приложения).
class _NoRules extends RulesNotifier {
  @override
  List<Rule> build() => <Rule>[];
}

class _Rig {
  _Rig({
    this.byProcess = true,
    this.mode = PerAppProxyMode.exclude,
    Map<AppProxyMode, List<AppProxyEntry>>? rows,
    Map<String, Object> prefs = const {},
  }) : data = _FakeData(rows),
       _prefs = prefs;

  final bool byProcess;
  final PerAppProxyMode mode;
  final _FakeData data;
  final Map<String, Object> _prefs;
  final repo = _Repo();
  late final ProviderContainer container;

  Future<void> start({bool service = true, bool configNotifier = true}) async {
    SharedPreferences.setMockInitialValues({
      'haptic_feedback': false,
      'started_by_user': false,
      'per_app_proxy_mode': mode.name,
      ..._prefs,
    });
    container = ProviderContainer(
      overrides: [
        connectionRepositoryProvider.overrideWithValue(repo),
        activeProfileProvider.overrideWith(_FakeActive.new),
        dialogNotifierProvider.overrideWith(_NoDialog.new),
        translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
        rulesNotifierProvider.overrideWith(_NoRules.new),
        appProxyDataSourceProvider.overrideWithValue(data),
        perAppByProcessProvider.overrideWithValue(byProcess),
        perAppReconnectEnabledProvider.overrideWithValue(byProcess),
        perAppReconnectDelayProvider.overrideWithValue(_delay),
      ],
    );
    addTearDown(() {
      container.dispose();
      data.close();
    });
    addTearDown(() => unawaited(repo.status.close()));
    await container.read(sharedPreferencesProvider.future);
    await container.read(translationsProvider.future);
    container.listen(connectionNotifierProvider, (_, _) {}, fireImmediately: true);
    repo.status.add(const Disconnected());
    await pumpEventQueue();
    // как в app.dart: слушатели держат провайдеры живыми
    if (configNotifier) container.listen(configOptionNotifierProvider, (_, _) {}, fireImmediately: true);
    if (service) container.listen(windowsPerAppServiceProvider, (_, _) {}, fireImmediately: true);
    container.listen(perAppReconnectProvider, (_, _) {}, fireImmediately: true);
    await pumpEventQueue();
  }

  Future<void> push(ConnectionStatus s) async {
    repo.status.add(s);
    await pumpEventQueue();
  }

  Future<void> connect() async {
    await push(const Connecting());
    await push(const Connected());
  }

  Future<void> finishRestart() async {
    await push(const Connecting());
    await push(const Connected());
    repo.pending?.complete(right(unit));
    await pumpEventQueue();
  }

  /// Отметка человека: запись в базу → поток → служба → настройки.
  Future<void> tick(String name, {AppProxyMode m = AppProxyMode.exclude}) async {
    await data.updatePkg(pkg: name, mode: m);
    await pumpEventQueue();
  }

  List<String> get excludeSaved => container.read(Preferences.excludeApps);
  List<String> get includeSaved => container.read(Preferences.includeApps);
  SingboxConfigOption get options => container.read(ConfigOptions.singboxConfigOptions);

  /// Дождаться конца переподключения (стоп → пауза → запуск) и дойти до «Подключено», чтобы тест не оставлял работу после себя.
  Future<void> settle() async {
    await until(() => repo.pending != null);
    await finishRestart();
  }

  Future<void> waitDelay([Duration extra = const Duration(milliseconds: 250)]) => Future<void>.delayed(_delay + extra);

  Future<void> until(bool Function() test, {Duration within = const Duration(seconds: 6)}) async {
    final end = DateTime.now().add(within);
    while (!test() && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('имя процесса Windows', () {
    test('настоящие имена программ принимаются', () {
      for (final name in ['chrome.exe', 'Max.exe', 'Telegram.EXE', 'my app.exe', 'a.exe', 'ПрограммаРФ.exe', 'x-y_z (1).exe']) {
        expect(isWindowsProcessName(name), isTrue, reason: name);
      }
    });

    test('пакеты Android, пути, пустое и чужие расширения — нет', () {
      for (final name in [
        'ru.oneme.app',
        'com.android.chrome',
        'chrome',
        'chrome.exe.bak',
        r'C:\Program Files\x\chrome.exe',
        'dir/chrome.exe',
        '.exe',
        ' .exe',
        'a .exe',
        'a..exe',
        'a*.exe',
        'a?.exe',
        'a:b.exe',
        '',
        'run.bat',
      ]) {
        expect(isWindowsProcessName(name), isFalse, reason: name);
      }
    });

    test('список: без повторов, по алфавиту, без пакетов, пробелы по краям срезаны', () {
      expect(windowsProcessNames([' chrome.exe', _max, 'chrome.exe', _androidPkg, '', 'a.exe']), ['Max.exe', 'a.exe', 'chrome.exe']);
    });
  });

  group('что видит туннель на Windows (PerAppSetting.of, byProcess)', () {
    PerAppSetting win(PerAppProxyMode mode, {List<String> include = const [], List<String> exclude = const []}) =>
        PerAppSetting.of(mode: mode, include: include, exclude: exclude, byProcess: true);

    test('«Исключить»: берутся программы, порядок и повторы не в счёт', () {
      expect(win(PerAppProxyMode.exclude, exclude: [_max, _chrome]), win(PerAppProxyMode.exclude, exclude: [_chrome, _max, _max]));
      expect(win(PerAppProxyMode.exclude, exclude: [_max]), isNot(win(PerAppProxyMode.exclude, exclude: [_max, _chrome])));
    });

    test('пакеты Android в списке Windows не в счёт: из них не получается ни одной программы', () {
      expect(win(PerAppProxyMode.exclude, exclude: [_androidPkg]), win(PerAppProxyMode.off));
      expect(win(PerAppProxyMode.exclude, exclude: [_androidPkg, _max]), win(PerAppProxyMode.exclude, exclude: [_max]));
    });

    test('«Исключить» без программ и «Только эти» без программ — то же, что «Выключено»: ядру нечего менять', () {
      expect(win(PerAppProxyMode.exclude), win(PerAppProxyMode.off));
      expect(win(PerAppProxyMode.include), win(PerAppProxyMode.off));
    });

    test('«Только эти» с программами — отдельное значение, список берётся свой', () {
      expect(win(PerAppProxyMode.include, include: [_max]), isNot(win(PerAppProxyMode.exclude, exclude: [_max])));
      expect(win(PerAppProxyMode.include, include: [_max], exclude: [_chrome]), win(PerAppProxyMode.include, include: [_max]));
    });

    test('Android не изменился: «Только эти» без пакетов — отдельное значение, пакеты как есть', () {
      expect(
        PerAppSetting.of(mode: PerAppProxyMode.include, include: const [], exclude: const []),
        isNot(PerAppSetting.of(mode: PerAppProxyMode.off, include: const [], exclude: const [])),
      );
      expect(
        PerAppSetting.of(mode: PerAppProxyMode.exclude, include: const [], exclude: const [_androidPkg]).apps,
        {_androidPkg},
      );
    });
  });

  group('настройки ядра (per-app-process)', () {
    Future<_Rig> rig({
      bool byProcess = true,
      PerAppProxyMode mode = PerAppProxyMode.exclude,
      List<String> exclude = const [],
      List<String> include = const [],
    }) async {
      final r = _Rig(
        byProcess: byProcess,
        mode: mode,
        prefs: {'per_app_proxy_exclude_list': exclude.join(';'), 'per_app_proxy_include_list': include.join(';')},
      );
      await r.start(service: false);
      return r;
    }

    test('«Исключить»: режим и имена программ, по алфавиту', () async {
      final r = await rig(exclude: [_chrome, _max]);
      expect(r.options.perAppProcess, const SingboxPerAppProcess(mode: 'exclude', names: [_max, _chrome]));
    });

    test('«Только эти»: режим include и имена из своего списка', () async {
      final r = await rig(mode: PerAppProxyMode.include, include: [_max], exclude: [_chrome]);
      expect(r.options.perAppProcess, const SingboxPerAppProcess(mode: 'include', names: [_max]));
    });

    test('нечего отдавать ядру — правила нет (null): «Выключено», пустые списки, одни пакеты Android', () async {
      expect((await rig(mode: PerAppProxyMode.off, exclude: [_max])).options.perAppProcess, isNull);
      expect((await rig()).options.perAppProcess, isNull);
      expect((await rig(mode: PerAppProxyMode.include)).options.perAppProcess, isNull);
      expect((await rig(exclude: [_androidPkg])).options.perAppProcess, isNull);
    });

    test('не Windows (Android, iOS, Linux, macOS): списка в настройках ядра нет, как и раньше', () async {
      final r = await rig(byProcess: false, exclude: [_max]);
      expect(r.options.perAppProcess, isNull);
      expect(HiddifyCoreService.settingsJson(r.options), isNot(contains('per-app-process')));
    });

    test('в JSON для ядра: ключ per-app-process, режим и имена; без списка ключа нет вовсе (не null)', () async {
      final withList = jsonDecode(HiddifyCoreService.settingsJson((await rig(exclude: [_max, _chrome])).options)) as Map;
      expect(withList['per-app-process'], {
        'mode': 'exclude',
        'names': [_max, _chrome],
      });
      final without = jsonDecode(HiddifyCoreService.settingsJson((await rig()).options)) as Map;
      expect(without.containsKey('per-app-process'), isFalse);
      // правила из «своих правил» (route-rule) этим не затрагиваются: пустой список по-прежнему не отправляется
      expect(without.containsKey('route-rule'), isFalse);
    });

    test('список программ — не route-rule: «свои правила» остаются пустыми (иначе ядро выбросило бы правила региона)', () async {
      final r = await rig(exclude: [_max]);
      expect((r.options.routeRule['rules'] as List?) ?? const [], isEmpty);
    });
  });

  group('выбор человека → настройки приложения (WindowsPerAppService)', () {
    test('отметки из базы попадают в настройки: только программы, по алфавиту', () async {
      final r = _Rig(
        rows: {
          AppProxyMode.exclude: [_entry(AppProxyMode.exclude, _chrome), _entry(AppProxyMode.exclude, _max)],
          AppProxyMode.include: [_entry(AppProxyMode.include, _bankApp)],
        },
      );
      await r.start();
      expect(r.excludeSaved, [_max, _chrome]);
      expect(r.includeSaved, [_bankApp]);
    });

    test('пакеты Android (из «Автовыбора» или импорта с телефона) в настройки Windows не идут', () async {
      final r = _Rig(rows: {AppProxyMode.exclude: [_entry(AppProxyMode.exclude, _androidPkg), _entry(AppProxyMode.exclude, _max)]});
      await r.start();
      expect(r.excludeSaved, [_max]);
    });

    test('программа, с которой человек снял отметку автовыбора, в список не идёт', () async {
      final flags = PkgFlag.forceDeselection.add(PkgFlag.autoSelection.add(0));
      final r = _Rig(rows: {AppProxyMode.exclude: [_entry(AppProxyMode.exclude, _chrome, flags), _entry(AppProxyMode.exclude, _max)]});
      await r.start();
      expect(r.excludeSaved, [_max]);
    });

    test('отметка при запущенном приложении: база → настройки сразу', () async {
      final r = _Rig();
      await r.start();
      expect(r.excludeSaved, isEmpty);
      await r.tick(_max);
      expect(r.excludeSaved, [_max]);
      await r.tick(_max); // снял
      expect(r.excludeSaved, isEmpty);
    });

    test('тот же набор не пишется заново (список в настройках остаётся тем же объектом)', () async {
      final r = _Rig(
        rows: {AppProxyMode.exclude: [_entry(AppProxyMode.exclude, _max)]},
        prefs: {'per_app_proxy_exclude_list': <String>[_max]},
      );
      await r.start();
      final before = r.excludeSaved;
      expect(before, [_max]);
      r.data.set(AppProxyMode.exclude, [_entry(AppProxyMode.exclude, _max)]);
      await pumpEventQueue();
      expect(identical(r.excludeSaved, before), isTrue);
    });

    test('не Windows: службы нет', () async {
      final r = _Rig(byProcess: false);
      await r.start();
      expect(r.container.read(windowsPerAppServiceProvider), isNull);
    });
  });

  group('переподключение на Windows (A-2)', () {
    test('отметили при включённой связи: одно переподключение, не раньше паузы; в настройках ядра — новая программа', () async {
      final r = _Rig();
      await r.start();
      await r.connect();
      await r.tick(_max);
      await Future<void>.delayed(_delay ~/ 2);
      expect(r.repo.disconnects, 0, reason: 'пауза ещё идёт: ни ядро по настройкам, ни A-2 связь не рвут');
      await r.waitDelay();
      expect(r.repo.disconnects, 1);
      await r.settle();
      expect(r.repo.connects, 1);
      expect(r.options.perAppProcess, const SingboxPerAppProcess(mode: 'exclude', names: [_max]));
    });

    test('пять отметок подряд — одно переподключение (а не по одному на отметку)', () async {
      final r = _Rig();
      await r.start();
      await r.connect();
      for (final name in [_max, _chrome, _bankApp, 'a.exe', 'b.exe']) {
        await r.tick(name);
        await Future<void>.delayed(_tap);
      }
      expect(r.repo.disconnects, 0);
      await r.waitDelay();
      expect(r.repo.disconnects, 1);
      await r.settle();
      await r.waitDelay();
      expect(r.repo.disconnects, 1, reason: 'после переподключения тишина');
    });

    test('вернули отметку к прежней до конца паузы — переподключения нет', () async {
      final r = _Rig();
      await r.start();
      await r.connect();
      await r.tick(_max);
      await Future<void>.delayed(_tap);
      await r.tick(_max);
      await r.waitDelay();
      expect(r.repo.disconnects, 0);
    });

    test('связь выключена: ничего не рвём; при включении ядро получает уже новый список', () async {
      final r = _Rig();
      await r.start();
      await r.tick(_max);
      await r.waitDelay();
      expect(r.repo.disconnects, 0);
      expect(r.options.perAppProcess, const SingboxPerAppProcess(mode: 'exclude', names: [_max]));
    });

    test('в базе только пакет Android: туннель не меняется — связь не трогаем', () async {
      final r = _Rig();
      await r.start();
      await r.connect();
      await r.tick(_androidPkg);
      await r.waitDelay();
      expect(r.repo.disconnects, 0);
    });

    test('открыли экран при «Выключено» (он сам переключает на «Исключить» без программ) — связь не трогаем', () async {
      final r = _Rig(mode: PerAppProxyMode.off);
      await r.start();
      await r.connect();
      await r.container.read(Preferences.perAppProxyMode.notifier).update(PerAppProxyMode.exclude);
      await r.waitDelay();
      expect(r.repo.disconnects, 0);
    });

    test('«Только эти» без отмеченных программ — всё идёт через туннель, как при «Выключено»: связь не трогаем', () async {
      final r = _Rig();
      await r.start();
      await r.connect();
      await r.container.read(Preferences.perAppProxyMode.notifier).update(PerAppProxyMode.include);
      await r.waitDelay();
      expect(r.repo.disconnects, 0);
    });

    test('смена режима при тех же программах — это другое правило, связь переподключается', () async {
      final r = _Rig(rows: {AppProxyMode.exclude: [_entry(AppProxyMode.exclude, _max)], AppProxyMode.include: [_entry(AppProxyMode.include, _max)]});
      await r.start();
      await r.connect();
      await r.container.read(Preferences.perAppProxyMode.notifier).update(PerAppProxyMode.include);
      await r.waitDelay();
      expect(r.repo.disconnects, 1);
      await r.settle();
    });

    test('другая настройка ядра при включённой связи по-прежнему переподключает сразу (как раньше)', () async {
      final r = _Rig();
      await r.start();
      await r.connect();
      await r.container.read(ConfigOptions.mtu.notifier).update(1400);
      await r.until(() => r.repo.disconnects == 1, within: const Duration(seconds: 2));
      expect(r.repo.disconnects, 1);
      await r.settle();
    });
  });

  group('список программ на экране', () {
    AppPackageInfo p(String exe, String name) => AppPackageInfo(packageName: exe, name: name, icon: null);

    test('само приложение, его ядро и оболочка Windows не показываются; по названию', () {
      final all = [
        p('Telegram.exe', 'Telegram Desktop'),
        p('pixellnet.exe', 'PIXELLNET'),
        p('HiddifyCli.exe', 'x'),
        p('ApplicationFrameHost.exe', 'x'),
        p('chrome.exe', 'Google Chrome'),
        p('explorer.exe', 'Проводник'),
      ];
      final shown = WindowsPrograms.visible(all, own: {'pixellnet.exe'});
      expect(shown.map((e) => e.packageName), ['chrome.exe', 'Telegram.exe', 'explorer.exe'], reason: 'по названию: Google Chrome, Telegram Desktop, Проводник');
      expect(WindowsPrograms.visible(all, hideSystem: true, own: {'pixellnet.exe'}).map((e) => e.packageName), ['chrome.exe', 'Telegram.exe']);
    });

    test('под другим именем файла самого приложения (бета) — тоже скрыто', () {
      expect(WindowsPrograms.visible([p('pixellnet-beta.exe', 'x'), p('chrome.exe', 'y')], own: {'Pixellnet-Beta.exe'}).map((e) => e.packageName), ['chrome.exe']);
    });

    test('отмеченная закрытая программа остаётся в списке (с названием по имени файла); пакеты Android и снятые — нет', () {
      final shown = WindowsPrograms.withSelected(
        [p('chrome.exe', 'Google Chrome')],
        {
          'chrome.exe': 1,
          'Max.exe': 1,
          'sber.exe': PkgFlag.forceDeselection.add(PkgFlag.autoSelection.add(0)),
          _androidPkg: 1,
        },
      );
      expect(shown.map((e) => e.packageName), ['chrome.exe', 'Max.exe']);
      expect(shown.last.name, 'Max');
    });

    test('закрытая программа с тем же именем в другом регистре — не дубль', () {
      final shown = WindowsPrograms.withSelected([p('Chrome.exe', 'Google Chrome')], {'chrome.exe': 1});
      expect(shown, hasLength(1));
    });
  });

  group('экран «Отключить для приложений» на Windows', () {
    Future<(_FakeData, ProviderContainer)> pumpPage(WidgetTester tester, {required List<AppPackageInfo> open, Map<AppProxyMode, List<AppProxyEntry>>? rows}) async {
      SharedPreferences.setMockInitialValues({'haptic_feedback': false, 'started_by_user': false});
      final data = _FakeData(rows);
      final container = ProviderContainer(
        overrides: [
          translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
          appProxyDataSourceProvider.overrideWithValue(data),
          perAppByProcessProvider.overrideWithValue(true),
          windowsProgramsScanProvider.overrideWithValue(() async => open),
        ],
      );
      addTearDown(() {
        container.dispose();
        data.close();
      });
      await tester.runAsync(() async {
        await container.read(sharedPreferencesProvider.future);
        await container.read(translationsProvider.future);
      });
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: AppLocale.ru.flutterLocale,
            supportedLocales: AppLocaleUtils.supportedLocales,
            localizationsDelegates: appLocalizationsDelegates,
            home: const PerAppProxyPage(),
          ),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      return (data, container);
    }

    testWidgets('показывает открытые программы по названию и ставит отметку; экран не висит на кружке', (tester) async {
      final (data, container) = await pumpPage(
        tester,
        open: [
          AppPackageInfo(packageName: 'chrome.exe', name: 'Google Chrome', icon: null),
          AppPackageInfo(packageName: 'Max.exe', name: 'Max', icon: null),
        ],
      );
      expect(find.byType(CircularProgressIndicator), findsNothing, reason: 'раньше на Windows здесь был вечный кружок');
      expect(find.text('Google Chrome'), findsOneWidget);
      expect(find.text('chrome.exe'), findsOneWidget);
      expect(find.text('Max'), findsOneWidget);
      // экран при открытии сам переводит «Выключено» в «Исключить»
      expect(container.read(Preferences.perAppProxyMode), PerAppProxyMode.exclude);

      await tester.tap(find.text('Max'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(data.updates, [(AppProxyMode.exclude, 'Max.exe')], reason: 'в базу пишется имя файла, а не название');
    });

    testWidgets('отмеченная программа, которая сейчас закрыта, остаётся в списке и снимается', (tester) async {
      final (data, _) = await pumpPage(
        tester,
        open: [AppPackageInfo(packageName: 'chrome.exe', name: 'Google Chrome', icon: null)],
        rows: {
          AppProxyMode.exclude: [_entry(AppProxyMode.exclude, 'Max.exe'), _entry(AppProxyMode.exclude, _androidPkg)],
        },
      );
      expect(find.text('Max'), findsOneWidget, reason: 'закрытая, но отмеченная');
      expect(find.text(_androidPkg), findsNothing, reason: 'пакет Android в списке Windows не показываем');
      await tester.tap(find.text('Max'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(data.updates, [(AppProxyMode.exclude, 'Max.exe')]);
    });

    testWidgets('окна прочитать не удалось — пустой список, а не вечный кружок и не падение', (tester) async {
      SharedPreferences.setMockInitialValues({'haptic_feedback': false, 'started_by_user': false});
      final container = ProviderContainer(
        overrides: [
          translationsProvider.overrideWith((ref) => AppLocale.ru.buildTranslations()),
          appProxyDataSourceProvider.overrideWithValue(_FakeData()),
          perAppByProcessProvider.overrideWithValue(true),
          windowsProgramsScanProvider.overrideWithValue(() async => throw StateError('нет доступа')),
        ],
      );
      addTearDown(container.dispose);
      await tester.runAsync(() async {
        await container.read(sharedPreferencesProvider.future);
        await container.read(translationsProvider.future);
      });
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: AppLocale.ru.flutterLocale,
            supportedLocales: AppLocaleUtils.supportedLocales,
            localizationsDelegates: appLocalizationsDelegates,
            home: const PerAppProxyPage(),
          ),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.takeException(), isNull);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  });

  group('ворота по исходникам (то, что на другой системе тестом не увидеть)', () {
    String read(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n');

    test('по умолчанию список по имени процесса — на Windows, переподключение — на Android и Windows', () {
      expect(
        read('lib/features/per_app_proxy/model/per_app_by_process.dart'),
        contains('final perAppByProcessProvider = Provider<bool>((ref) => PlatformUtils.isWindows);'),
      );
      expect(
        read('lib/features/per_app_proxy/overview/per_app_reconnect.dart'),
        contains('Provider<bool>((ref) => PlatformUtils.isAndroid || PlatformUtils.isWindows);'),
      );
    });

    test('ядро не переподключает связь само на каждую отметку: это делает `PerAppReconnect` (одно, через паузу)', () {
      final src = read('lib/features/settings/notifier/config_option/config_option_notifier.dart');
      expect(src, contains('ref.read(perAppReconnectEnabledProvider) &&'));
      expect(src, contains('next.copyWith(perAppProcess: null) == previous.copyWith(perAppProcess: null)'));
    });

    test('список программ — свой ключ per-app-process; «route-rule» для него не используется (оно выбрасывает правила региона)', () {
      expect(read('lib/singbox/model/singbox_config_option.dart'), contains('SingboxPerAppProcess? perAppProcess,'));
      final repo = read('lib/features/settings/data/config_option_repository.dart');
      expect(repo, contains('perAppProcess: ref.watch(perAppProcessOptionProvider),'));
      final byProcess = read('lib/features/per_app_proxy/model/per_app_by_process.dart');
      expect(byProcess, isNot(contains('RouteRule(')));
    });

    test('ядро: патч добавляет правило из «per-app-process» и не трогает «route-rule»', () {
      final patch = read('hiddify-core-pixellnet.patch');
      expect(patch, contains('PerAppProcess *PerAppProcessOptions `json:"per-app-process,omitempty"`'));
      expect(patch, contains('routeRules = append(routeRules, pixellnetPerAppProcessRules(hopt)...)'));
      expect(patch, contains('func TestPerAppExcludeIsOneDirectRuleAfterTheDNSHijack'));
    });

    test('ядро: шаг проверки правила стоит в сборке Windows', () {
      expect(read('.github/workflows/build-windows.yml'), contains('-run PerApp ./v2/config/pixellnettest/'));
    });
  });

  group('открытые окна этого ПК (только Windows)', () {
    /// Есть ли окно Блокнота — другим путём (`FindWindow` по имени класса), не тем, которым перебирает список: иначе сломанный
    /// перебор, который ничего не находит, выглядел бы как «нет рабочего стола».
    bool notepadWindowExists() {
      final className = 'Notepad'.toNativeUtf16();
      try {
        return w32.FindWindow(className, nullptr) != 0;
      } finally {
        malloc.free(className);
      }
    }

    test('запущенный Блокнот попадает в список с названием и именем файла', () async {
      if (!Platform.isWindows) {
        markTestSkipped('только Windows');
        return;
      }
      final notepad = await Process.start('notepad.exe', const []);
      addTearDown(notepad.kill);
      var windowShown = false;
      final end = DateTime.now().add(const Duration(seconds: 10));
      while (!windowShown && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        windowShown = notepadWindowExists();
      }
      if (!windowShown) {
        markTestSkipped('у этого сеанса нет рабочего стола: окно Блокнота не открылось');
        return;
      }
      final all = await WindowsPrograms.scan();
      final found = all.where((e) => e.packageName.toLowerCase() == 'notepad.exe').firstOrNull;
      expect(found, isNotNull, reason: 'окно Блокнота есть, а перебор окон его не нашёл');
      expect(isWindowsProcessName(found!.packageName), isTrue);
      expect(found.name, isNotEmpty);
      expect(found.name.toLowerCase(), isNot(endsWith('.exe')), reason: 'название из свойств файла, а не имя файла');
    }, timeout: const Timeout(Duration(seconds: 40)));
  });
}
