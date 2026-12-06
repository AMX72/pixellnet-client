// T-027, шаг 4, решение владельца 06.12 по R-10: раздельное подключение переносится КАК ЕСТЬ и сразу —
// и «эти приложения — мимо» (exclude), и «только эти — через защиту» (include); без экрана подтверждения.
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/per_app_proxy/data/app_proxy_data_source.dart';
import 'package:hiddify/features/per_app_proxy/data/selected_data_provider.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_proxy_backup.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_proxy_mode.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Dao implements AppProxyDataSource {
  PerAppProxyBackup? imported;
  int calls = 0;

  @override
  Future<void> importPkgs({required PerAppProxyBackup backup}) async {
    imported = backup;
    calls++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

final _writerProvider = Provider<AppPerAppWriter>((ref) => AppPerAppWriter(ref));

Future<({ProviderContainer c, _Dao dao, SharedPreferences prefs})> _setup([Map<String, Object> initial = const {}]) async {
  SharedPreferences.setMockInitialValues(initial);
  final prefs = await SharedPreferences.getInstance();
  final dao = _Dao();
  final c = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWith((ref) async => prefs),
      appProxyDataSourceProvider.overrideWithValue(dao),
    ],
  );
  addTearDown(c.dispose);
  await c.read(sharedPreferencesProvider.future);
  return (c: c, dao: dao, prefs: prefs);
}

void main() {
  test('include (только эти — через защиту): режим включается сразу, список переносится', () async {
    final s = await _setup();
    await s.c.read(_writerProvider).apply(const MigrationPerApp(mode: 'include', include: ['org.telegram.messenger', 'com.whatsapp']));
    expect(s.c.read(Preferences.perAppProxyMode), PerAppProxyMode.include);
    expect(s.prefs.getString('per_app_proxy_mode'), 'include');
    expect(s.dao.imported!.include.selected, ['org.telegram.messenger', 'com.whatsapp']);
    expect(s.dao.imported!.exclude.selected, isEmpty);
  });

  test('exclude (эти — мимо; банки и магазины): как раньше — режим включается сразу, список переносится', () async {
    final s = await _setup();
    await s.c.read(_writerProvider).apply(const MigrationPerApp(mode: 'exclude', exclude: ['ru.ozon.app.android', 'ru.sberbankmobile']));
    expect(s.c.read(Preferences.perAppProxyMode), PerAppProxyMode.exclude);
    expect(s.prefs.getString('per_app_proxy_mode'), 'exclude');
    expect(s.dao.imported!.exclude.selected, ['ru.ozon.app.android', 'ru.sberbankmobile']);
    expect(s.dao.imported!.include.selected, isEmpty);
  });

  test('режим выключен, но списки были: списки переносятся, режим остаётся выключенным', () async {
    final s = await _setup();
    await s.c.read(_writerProvider).apply(const MigrationPerApp(mode: 'off', include: ['a.b'], exclude: ['c.d']));
    expect(s.c.read(Preferences.perAppProxyMode), PerAppProxyMode.off);
    expect(s.dao.imported!.include.selected, ['a.b']);
    expect(s.dao.imported!.exclude.selected, ['c.d']);
  });

  test('списков нет: в хранилище ничего не пишется, режим из пакета всё равно применяется', () async {
    final s = await _setup();
    await s.c.read(_writerProvider).apply(const MigrationPerApp(mode: 'include'));
    expect(s.dao.calls, 0);
    expect(s.c.read(Preferences.perAppProxyMode), PerAppProxyMode.include);
  });

  test('собственный выбор человека в новом приложении не затирается', () async {
    final s = await _setup({'per_app_proxy_mode': 'exclude'});
    await s.c.read(_writerProvider).apply(const MigrationPerApp(mode: 'include', include: ['a.b']));
    expect(s.c.read(Preferences.perAppProxyMode), PerAppProxyMode.exclude, reason: 'режим уже выбран в новом приложении');
    expect(s.dao.imported!.include.selected, ['a.b'], reason: 'список из моста всё равно добавляется как «выбрано вручную»');
  });

  test('неизвестный режим ничего не включает', () async {
    final s = await _setup();
    await s.c.read(_writerProvider).apply(const MigrationPerApp(mode: 'INCLUDE', include: ['a.b']));
    expect(s.c.read(Preferences.perAppProxyMode), PerAppProxyMode.off);
  });
}
