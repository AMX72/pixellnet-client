// T-027, шаг 8, находка 2 — обновлятор Windows читает версию из секции `windows`, а не верхний `version` манифеста.
// Без этого верхний `version` (максимум секций и порога моста) уходил выше файла Windows, и клиент ставил тот же zip по кругу.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/updater/windows_manifest_section.dart';
import 'package:pub_semver/pub_semver.dart';

/// Боевой `latest.json` на 08.12.2026 — байт в байт (снят с download.pixellnet.com): версия 0.1.105, секции только android и windows.
final Map<String, dynamic> _liveManifest = jsonDecode(r'''
{
  "version": "0.1.105",
  "published_at": "2026-11-27T12:00:29Z",
  "android": {
    "arm64": {
      "file": "pixellnet-0.1.105-arm64.apk",
      "size": 53742939,
      "sha256": "f87b6d98b7a17d4e72d452a3a4df19399fec3e3f8bdfcc810ebbb39fb94496a5"
    },
    "armv7": {
      "file": "pixellnet-0.1.105-armv7.apk",
      "size": 52499741,
      "sha256": "2e831089f89cecd13e19e2b31b16c1ef3a55cdabd06e95a7beab6d5e1862a459"
    },
    "x86_64": {
      "file": "pixellnet-0.1.105-x86_64.apk",
      "size": 56393326,
      "sha256": "3b1ad7426a4705e2567219e3fcc4e6fa1498ee5cee99f0e0b8fe790bb6433f58"
    }
  },
  "windows": {
    "zip": {
      "file": "pxl-win-v0.1.105.zip",
      "size": 66266975,
      "sha256": "f1b45c7c44e68dc0df52c034dc5e835794eef2c9a30eca1067a8829db3e338e4"
    },
    "setup": {
      "file": "pixellnet-setup-0.1.105.exe",
      "size": 48332477,
      "sha256": "190207a0e660222768c28350bfed5833fa05737d91c7686325511c404b4cc8cb"
    }
  }
}
''') as Map<String, dynamic>;

/// Манифест сервера: верхний `version` отдельно, файл Windows отдельно (остальные секции — как их пишет `release_manifest.py`).
Map<String, dynamic> _manifest({
  required String top,
  required String winZip,
  Object? winVersion,
  bool withBridge = true,
  bool withApp = false,
}) => {
  'version': top,
  'schema': 2,
  if (withBridge)
    'android': {
      'arm64': {'file': 'pixellnet-bridge-0.1.106-arm64.apk', 'size': 1, 'sha256': 'bridgehash'},
    },
  if (withApp)
    'android_app': {
      'package': 'com.pxllnet.app',
      'version': '0.1.107',
      'arm64': {'file': 'pxllnet-0.1.107-arm64.apk', 'size': 2, 'sha256': 'apphash'},
    },
  'windows': {
    if (winVersion != null) 'version': winVersion,
    'zip': {'file': winZip, 'size': 3, 'sha256': 'AABBCC'},
    'setup': {'file': 'pixellnet-setup-0.1.105.exe', 'size': 4, 'sha256': 'dd'},
  },
};

/// То же решение, что в `UpdaterService._checkLatestJsonAt` (`Version.parse(version) <= current` → «обновлений нет»).
bool _wouldUpdate(Map<String, dynamic> manifest, String current) {
  final pick = WindowsManifestPick.from(manifest);
  return pick != null && Version.parse(pick.version) > Version.parse(current);
}

void main() {
  group('верхний version впереди файла Windows — цикл обновления', () {
    test('верх 0.1.106 (мост), zip 0.1.105, клиент 0.1.105 — обновлений нет (раньше: «0.1.106 > 0.1.105» и тот же zip снова)', () {
      final m = _manifest(top: '0.1.106', winZip: 'pxl-win-v0.1.105.zip');
      final p = WindowsManifestPick.from(m)!;
      expect(p.version, '0.1.105', reason: 'версия — из секции Windows, а не верхний version (0.1.106)');
      expect(p.file, 'pxl-win-v0.1.105.zip');
      expect(_wouldUpdate(m, '0.1.105'), isFalse);
    });

    test('верх 0.1.107 (новое приложение в android_app), zip 0.1.106, клиент 0.1.106 — обновлений нет', () {
      final m = _manifest(top: '0.1.107', winZip: 'pxl-win-v0.1.106.zip', withApp: true);
      expect(WindowsManifestPick.from(m)!.version, '0.1.106');
      expect(_wouldUpdate(m, '0.1.106'), isFalse);
    });

    test('при том же перекосе клиент старее файла Windows всё равно получает обновление — но на версию файла, не верхнюю', () {
      final m = _manifest(top: '0.1.107', winZip: 'pxl-win-v0.1.106.zip', withApp: true);
      expect(_wouldUpdate(m, '0.1.105'), isTrue);
      final p = WindowsManifestPick.from(m)!;
      expect(p.version, '0.1.106');
      expect(p.githubAsset, 'pixellnet-windows-x64-0.1.106.zip', reason: 'запасной файл на GitHub — той же версии, что файл на сервере');
    });
  });

  group('нормальный манифест — обновление по-прежнему работает', () {
    test('верх = zip = 0.1.106: клиент 0.1.105 обновляется на 0.1.106, хеш в нижнем регистре', () {
      final m = _manifest(top: '0.1.106', winZip: 'pxl-win-v0.1.106.zip');
      expect(_wouldUpdate(m, '0.1.105'), isTrue);
      final p = WindowsManifestPick.from(m)!;
      expect(p.version, '0.1.106');
      expect(p.file, 'pxl-win-v0.1.106.zip');
      expect(p.sha256, 'aabbcc');
      expect(p.githubAsset, 'pixellnet-windows-x64-0.1.106.zip');
    });

    test('клиент той же версии или новее файла Windows — обновления нет (понижения нет)', () {
      final m = _manifest(top: '0.1.107', winZip: 'pxl-win-v0.1.106.zip', withApp: true);
      expect(_wouldUpdate(m, '0.1.106'), isFalse);
      expect(_wouldUpdate(m, '0.1.107'), isFalse);
    });

    test('боевой манифест 08.12.2026: 0.1.105 — обновлений нет, 0.1.104 — обновление на 0.1.105', () {
      final p = WindowsManifestPick.from(_liveManifest)!;
      expect(p.version, '0.1.105');
      expect(p.file, 'pxl-win-v0.1.105.zip');
      expect(p.sha256, 'f1b45c7c44e68dc0df52c034dc5e835794eef2c9a30eca1067a8829db3e338e4');
      expect(p.githubAsset, 'pixellnet-windows-x64-0.1.105.zip');
      expect(_wouldUpdate(_liveManifest, '0.1.105'), isFalse);
      expect(_wouldUpdate(_liveManifest, '0.1.104'), isTrue);
    });
  });

  group('непонятное в секции Windows — null (запасной источник), а не угадывание по верхнему version', () {
    test('нет секции, секция не словарь, нет zip, имя файла не строка', () {
      expect(WindowsManifestPick.from({'version': '0.1.106'}), isNull);
      expect(WindowsManifestPick.from({'version': '0.1.106', 'windows': 'x'}), isNull);
      expect(WindowsManifestPick.from({'version': '0.1.106', 'windows': <String, dynamic>{}}), isNull);
      expect(WindowsManifestPick.from({'version': '0.1.106', 'windows': {'zip': 5}}), isNull);
      expect(WindowsManifestPick.from({'version': '0.1.106', 'windows': {'zip': {'file': 5}}}), isNull);
      expect(WindowsManifestPick.from({'version': '0.1.106', 'windows': {'setup': {'file': 'pixellnet-setup-0.1.106.exe'}}}), isNull);
    });

    test('имя zip не по образцу pxl-win-vX.Y.Z.zip', () {
      for (final bad in [
        'pxl-win-v0.1.zip',
        'pxl-win-v0.1.106.exe',
        'pxl-win-v0.1.106-rc1.zip',
        'pxl-win-0.1.106.zip',
        'pixellnet-windows-x64-0.1.106.zip',
        '../pxl-win-v0.1.106.zip',
        'a/pxl-win-v0.1.106.zip',
        'pxl-win-v0.1.106.zip?x=1',
        ' pxl-win-v0.1.106.zip',
        'pxl-win-v0.1.106.zip\n',
        '',
      ]) {
        expect(WindowsManifestPick.from(_manifest(top: '0.1.106', winZip: bad)), isNull, reason: bad);
      }
    });

    test('windows.version, если есть, обязан совпасть с версией в имени файла', () {
      expect(WindowsManifestPick.from(_manifest(top: '0.1.106', winZip: 'pxl-win-v0.1.106.zip', winVersion: '0.1.106'))!.version, '0.1.106');
      expect(WindowsManifestPick.from(_manifest(top: '0.1.106', winZip: 'pxl-win-v0.1.106.zip', winVersion: 'v0.1.106'))!.version, '0.1.106');
      expect(WindowsManifestPick.from(_manifest(top: '0.1.106', winZip: 'pxl-win-v0.1.105.zip', winVersion: '0.1.106')), isNull,
          reason: 'секция говорит 0.1.106, файл — 0.1.105: так не ставим');
      expect(WindowsManifestPick.from(_manifest(top: '0.1.106', winZip: 'pxl-win-v0.1.106.zip', winVersion: 106)), isNull);
      expect(WindowsManifestPick.from(_manifest(top: '0.1.106', winZip: 'pxl-win-v0.1.106.zip', winVersion: '')), isNull);
    });

    test('хеш не строка — версия и файл читаются, хеша нет (проверку хеша в конце загрузки это не отключает: null отвергает загрузчик)', () {
      final m = _manifest(top: '0.1.106', winZip: 'pxl-win-v0.1.106.zip');
      ((m['windows'] as Map)['zip'] as Map)['sha256'] = 5;
      final p = WindowsManifestPick.from(m)!;
      expect(p.version, '0.1.106');
      expect(p.sha256, isNull);
    });
  });

  group('обновлятор действительно читает Windows через WindowsManifestPick', () {
    // Тесты выше проверяют функцию, но не то, что `UpdaterService` её вызывает. Сам сервис (сеть, Platform.isWindows) в обычном
    // тесте не поднять, поэтому проверяется текст ветки Windows в `_checkLatestJsonAt`: вызов есть, верхний `version` не читается.
    test('ветка Windows в _checkLatestJsonAt', () {
      final source = File('lib/features/updater/updater_service.dart').readAsStringSync().replaceAll('\r\n', '\n');
      final start = source.indexOf('_checkLatestJsonAt(String base)');
      expect(start, greaterThan(0), reason: 'метод _checkLatestJsonAt не найден — поправьте тест вслед за переименованием');
      final winStart = source.indexOf('if (Platform.isWindows) {', start);
      final winEnd = source.indexOf('} else {', winStart);
      expect(winStart, greaterThan(start));
      expect(winEnd, greaterThan(winStart));
      final block = source.substring(winStart, winEnd);
      expect(block, contains('WindowsManifestPick.from(data)'));
      expect(block, isNot(contains("data['version']")), reason: 'верхний version манифеста в ветке Windows читать нельзя');
      expect(block, isNot(contains('"version"')));
    });
  });
}
