import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-027, правки «до первого RC» по ревью безопасности (docs/app2/dokazatelstva/T-027_shag-6-bezopasnost.md).
///  Р-4: Clash API выключен по умолчанию — ядру он не нужен, а с ним открываются /connections (все соединения всех приложений);
///  Р-3: каталог загрузки APK — внутренний (`getApplicationSupportDirectory`), а не внешний каталог приложения, который до Android 11
///       читают и подменяют другие приложения.
Future<ProviderContainer> _container(Map<String, Object> saved) async {
  SharedPreferences.setMockInitialValues(saved);
  final c = ProviderContainer();
  addTearDown(c.dispose);
  await c.read(sharedPreferencesProvider.future);
  return c;
}

String _updater() => File('lib/features/updater/updater_service.dart').readAsStringSync().replaceAll('\r\n', '\n');

void main() {
  group('Р-4: Clash API', () {
    test('по умолчанию выключен', () async {
      final c = await _container({});
      expect(c.read(ConfigOptions.enableClashApi), isFalse);
    });

    test('включить можно только явно (сохранённое значение читается как есть)', () async {
      final c = await _container({'enable-clash-api': true});
      expect(c.read(ConfigOptions.enableClashApi), isTrue);
    });

    test('порт остаётся в настройках (его читают другие части), но API без включения не открывается', () async {
      final c = await _container({});
      expect(c.read(ConfigOptions.clashApiPort), 16756);
      expect(c.read(ConfigOptions.enableClashApi), isFalse);
    });
  });

  group('Р-3: каталог загрузки APK — внутренний', () {
    test('updatesDir() берёт getApplicationSupportDirectory, а не внешний каталог', () {
      final src = _updater();
      final body = src.substring(src.indexOf('Future<Directory> updatesDir() async {'), src.indexOf('Future<void> _cleanLegacyExternalUpdates()'));
      expect(body, contains('getApplicationSupportDirectory()'));
      expect(body, isNot(contains('getExternalStorageDirectory')));
      expect(body, contains('/updates'));
    });

    test('обычное обновление качает в тот же внутренний каталог', () {
      final src = _updater();
      final body = src.substring(src.indexOf('Future<void> downloadAndInstall('), src.indexOf('Future<int> _downloadWithResume('));
      expect(body, contains('await updatesDir()'));
      expect(body, isNot(contains('getExternalStorageDirectory')));
      expect(body, isNot(contains('getApplicationDocumentsDirectory')));
    });

    test('внешний каталог упоминается только в одноразовой чистке остатков прежних выпусков', () {
      final src = _updater();
      final uses = RegExp(r'getExternalStorageDirectory\(\)').allMatches(src).length;
      expect(uses, 1);
      final cleanup = src.substring(src.indexOf('Future<void> _cleanLegacyExternalUpdates()'));
      expect(cleanup.substring(0, 600), contains('getExternalStorageDirectory()'));
      expect(cleanup.substring(0, 800), contains('delete()'));
    });

    test('Kotlin проверяет путь файла: только каталоги самого приложения (внутренний входит)', () {
      final k = File('android/app/src/main/kotlin/com/hiddify/hiddify/migration/platform/ApkInspector.kt').readAsStringSync();
      expect(k, contains('ctx.filesDir'));
      expect(k, contains('canonicalFile'));
    });
  });
}
