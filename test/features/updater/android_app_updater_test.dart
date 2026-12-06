// T-027, шаг 4, п. 8 §3.4 — обновлятор нового приложения: секция `android_app` и свой пакет.
// Проверка скачанного файла (пакет и подпись) — общая, у моста: `verify_apk` (target=self); тесты — в ветке моста.
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/updater/android_manifest_section.dart';
import 'package:hiddify/features/updater/updater_service.dart';

const _sha = 'AABBCCDDEEFF00112233445566778899AABBCCDDEEFF00112233445566778899';

/// `latest.json` выпуска: мост заморожен в `android`, новое приложение — в `android_app`, версия сверху выросла из-за Windows.
Map<String, dynamic> _manifest({String appVersion = '0.1.107', String appPackage = 'com.pxllnet.app', bool withApp = true}) => {
  'version': '0.1.109',
  'android': {
    'arm64': {'file': 'pixellnet-bridge-0.1.106-arm64.apk', 'size': 1, 'sha256': 'bridgehash'},
    'armv7': {'file': 'pixellnet-bridge-0.1.106-armv7.apk', 'size': 1, 'sha256': 'bridgehash7'},
  },
  if (withApp)
    'android_app': {
      'package': appPackage,
      'version': appVersion,
      'arm64': {'file': 'pxllnet-$appVersion-arm64.apk', 'size': 2, 'sha256': _sha},
      'armv7': {'file': 'pxllnet-$appVersion-armv7.apk', 'size': 2, 'sha256': 'x7'},
    },
  'migration': {'enabled': true, 'min_bridge_version': '0.1.106', 'remind_every_launch_from': '2026-12-28'},
  'windows': {'zip': {'file': 'pxl-win-v0.1.109.zip', 'size': 3, 'sha256': 'w'}},
};

AndroidManifestPick? _pick(Map<String, dynamic> m, String pkg, {String abi = 'arm64', String gh = 'arm64-v8a'}) =>
    AndroidManifestPick.from(m, ownPackage: pkg, abiKey: abi, abiGithubName: gh);

void main() {
  group('какую секцию читает обновлятор', () {
    test('новое приложение читает android_app (не заморожённую android), версию берёт из секции, а не верхнюю', () {
      final p = _pick(_manifest(), 'com.pxllnet.app')!;
      expect(p.section, 'android_app');
      expect(p.version, '0.1.107', reason: 'верхний version (0.1.109) растёт из-за Windows');
      expect(p.file, 'pxllnet-0.1.107-arm64.apk');
      expect(p.file, isNot(contains('bridge')));
      expect(p.sha256, _sha.toLowerCase());
      expect(p.githubAsset, 'pxllnet-0.1.107-app-arm64-v8a-release.apk');
    });

    test('ABI выбирает свой ключ секции', () {
      final p = _pick(_manifest(), 'com.pxllnet.app', abi: 'armv7', gh: 'armeabi-v7a')!;
      expect(p.file, 'pxllnet-0.1.107-armv7.apk');
      expect(_pick(_manifest(), 'com.pxllnet.app', abi: 'x86_64', gh: 'x86_64'), isNull, reason: 'для этого ABI файла нет');
    });

    test('мост и прежние выпуски по-прежнему читают android и верхнюю версию', () {
      for (final pkg in ['com.pixellnet.vpn', 'com.pixellnet.vpn.mig']) {
        final p = _pick(_manifest(), pkg)!;
        expect(p.section, 'android');
        expect(p.version, '0.1.109');
        expect(p.file, 'pixellnet-bridge-0.1.106-arm64.apk');
        expect(p.githubAsset, 'pixellnet-0.1.109-app-arm64-v8a-release.apk');
      }
    });

    test('в манифесте нет android_app — у нового приложения «обновлений нет», а не файл моста', () {
      expect(_pick(_manifest(withApp: false), 'com.pxllnet.app'), isNull);
    });

    test('секция чужого пакета — не наше обновление (в том числе у пробной копии с суффиксом)', () {
      expect(_pick(_manifest(appPackage: 'com.evil.app'), 'com.pxllnet.app'), isNull);
      expect(_pick(_manifest(appPackage: 'com.pixellnet.vpn'), 'com.pxllnet.app'), isNull);
      expect(_pick(_manifest(), 'com.pxllnet.app.mig'), isNull, reason: 'пара β не должна «обновиться» боевым пакетом');
    });

    test('испорченная секция читается как «ничего нет», а не роняет проверку', () {
      expect(_pick({'android_app': 'x'}, 'com.pxllnet.app'), isNull);
      expect(_pick({'android_app': {'package': 'com.pxllnet.app'}}, 'com.pxllnet.app'), isNull);
      expect(_pick({'android_app': {'package': 'com.pxllnet.app', 'version': '0.1.107', 'arm64': 5}}, 'com.pxllnet.app'), isNull);
      expect(_pick({'android_app': {'package': 'com.pxllnet.app', 'version': '', 'arm64': {'file': 'a.apk'}}}, 'com.pxllnet.app'), isNull);
    });

    test('имя файла на сервере — без пути и лишних знаков', () {
      for (final bad in ['../x.apk', 'a/b.apk', r'a\b.apk', 'x.apk?y=1', 'x.exe', '.apk', ' a.apk', 'a b.apk']) {
        final m = _manifest();
        (m['android_app'] as Map)['arm64'] = {'file': bad, 'size': 1, 'sha256': 'x'};
        expect(_pick(m, 'com.pxllnet.app'), isNull, reason: bad);
      }
    });

    test('номер версии с «v» читается без него', () {
      final m = _manifest(appVersion: 'v0.1.108');
      expect(_pick(m, 'com.pxllnet.app')!.version, '0.1.108');
    });
  });

  group('версия из файла = версии из манифеста (R-15, Р-3 ревью)', () {
    test('совпадает — можно; «v» и номер сборки после «+» не мешают', () {
      expect(UpdaterService.versionsMatch('0.1.108', '0.1.108'), isTrue);
      expect(UpdaterService.versionsMatch('0.1.108', 'v0.1.108'), isTrue);
      expect(UpdaterService.versionsMatch('0.1.108+215', '0.1.108'), isTrue);
      expect(UpdaterService.versionsMatch(' 0.1.108 ', '0.1.108'), isTrue);
    });

    test('другая версия (откат на старый настоящий файл) или нет версии — нет', () {
      expect(UpdaterService.versionsMatch('0.1.107', '0.1.108'), isFalse);
      expect(UpdaterService.versionsMatch('0.1.1080', '0.1.108'), isFalse);
      expect(UpdaterService.versionsMatch('', '0.1.108'), isFalse);
      expect(UpdaterService.versionsMatch(null, '0.1.108'), isFalse);
    });
  });
}
