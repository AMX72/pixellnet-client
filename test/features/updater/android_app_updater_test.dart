// T-027, шаг 4, п. 8 §3.4 — обновлятор нового приложения: секция `android_app`, свой пакет, проверка скачанного файла.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/updater/android_manifest_section.dart';
import 'package:hiddify/features/updater/apk_verifier.dart';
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

  group('ApkVerifier: вердикты платформы', () {
    const channel = MethodChannel('test/apk_verify');
    ApkVerifier verifier() => ApkVerifier(channel: channel);

    setUpAll(TestWidgetsFlutterBinding.ensureInitialized);
    tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    void handle(Future<Object?> Function(MethodCall) h) =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, h);

    test('ok и каждый отказ читаются своим вердиктом; путь к файлу идёт в аргументе', () async {
      MethodCall? seen;
      handle((c) async {
        seen = c;
        return {'ok': true};
      });
      expect(await verifier().verify('/data/updates/pixellnet-0.1.108.apk'), ApkVerdict.ok);
      expect(seen!.method, 'verify_apk');
      expect(seen!.arguments, {'path': '/data/updates/pixellnet-0.1.108.apk'});

      final table = {
        'not_readable': ApkVerdict.notReadable,
        'wrong_package': ApkVerdict.wrongPackage,
        'no_signers': ApkVerdict.noSigners,
        'multiple_signers': ApkVerdict.multipleSigners,
        'wrong_signature': ApkVerdict.wrongSignature,
        'something_new': ApkVerdict.unavailable,
      };
      for (final e in table.entries) {
        handle((c) async => {'ok': false, 'error': e.key});
        expect(await verifier().verify('/x.apk'), e.value, reason: e.key);
      }
    });

    test('платформа не ответила или ответила не тем — это отказ (вердикт «не удалось проверить»), не пропуск', () async {
      handle((c) async => throw PlatformException(code: 'x'));
      expect(await verifier().verify('/x.apk'), ApkVerdict.unavailable);
      handle((c) async => 'ok');
      expect(await verifier().verify('/x.apk'), ApkVerdict.unavailable);
      handle((c) async => {'ok': 'true'});
      expect(await verifier().verify('/x.apk'), ApkVerdict.unavailable);
      handle((c) async => null);
      expect(await verifier().verify('/x.apk'), ApkVerdict.unavailable);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      expect(await verifier().verify('/x.apk'), ApkVerdict.unavailable, reason: 'обработчика нет совсем');
    });
  });

  group('ensureApkIsOurs: что делает обновлятор с файлом', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('apk_test'));
    tearDown(() => dir.deleteSync(recursive: true));

    File apk() => File('${dir.path}/pixellnet-0.1.108.apk')..writeAsBytesSync([1, 2, 3]);

    test('наш файл остаётся и идёт на установку', () async {
      final f = apk();
      await UpdaterService.ensureApkIsOurs(f, newApp: true, verifier: _Fixed(ApkVerdict.ok));
      expect(f.existsSync(), isTrue);
    });

    test('чужой пакет, чужая подпись, не открылся, платформа молчит — файл удалён, ошибка «не от нас»', () async {
      for (final v in [ApkVerdict.wrongPackage, ApkVerdict.wrongSignature, ApkVerdict.notReadable, ApkVerdict.noSigners, ApkVerdict.multipleSigners, ApkVerdict.unavailable]) {
        final f = apk();
        await expectLater(
          UpdaterService.ensureApkIsOurs(f, newApp: true, verifier: _Fixed(v)),
          throwsA(isA<UpdateException>().having((e) => e.kind, 'kind', UpdateFailure.notOurs).having((e) => e.detail, 'detail', v.name)),
          reason: v.name,
        );
        expect(f.existsSync(), isFalse, reason: '${v.name}: файл удалён');
      }
    });

    test('прежние сборки (мост, Windows) проверку не вызывают — их обновление не меняется', () async {
      final f = apk();
      final v = _Fixed(ApkVerdict.wrongPackage);
      await UpdaterService.ensureApkIsOurs(f, newApp: false, verifier: v);
      expect(v.calls, 0);
      expect(f.existsSync(), isTrue);
    });
  });
}

class _Fixed extends ApkVerifier {
  _Fixed(this.verdict);

  final ApkVerdict verdict;
  int calls = 0;

  @override
  Future<ApkVerdict> verify(String path) async {
    calls++;
    return verdict;
  }
}
