import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';
import 'package:hiddify/features/migration/bridge/bridge_bundle_builder.dart';
import 'package:hiddify/features/migration/bridge/bridge_bundle_publisher.dart';
import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/migration/migration_contract.dart';

/// T-027, шаг 3: пакет передачи ключа, который собирает Dart моста (`bundle.json`), его запись через канал и режим сборки.
/// Что собрал мост, обязана принять та же строгая модель, что у нового приложения (и у Kotlin).
const _pkg = 'com.pixellnet.vpn';
const _installId = '3f2b8a52-6c1d-4e0f-9a77-5b1d2c3e4f60';
const _url = 'https://pixellnet.com/sub/AbCdEf0123456789';
// общий эталон hw_id: ANDROID_ID 9774d56d682e549c
const _androidId = '9774d56d682e549c';
const _hwId = '4d853cd5e7d688e75b3dca9abc2fa52ac8bafb750b6d4dc01b78e2e7bb335f8f';

BridgeBundleInputs _in({
  List<BridgeProfileInput> profiles = const [],
  Map<String, Object?> prefs = const {},
  String? installId,
  String? androidId,
  String? mode,
  String? include,
  String? exclude,
  String pkg = _pkg,
  String version = '0.1.106',
}) => BridgeBundleInputs(
  bridgePackage: pkg,
  bridgeVersion: version,
  profiles: profiles,
  prefs: prefs,
  installId: installId,
  androidId: androidId,
  perAppMode: mode,
  perAppIncludeList: include,
  perAppExcludeList: exclude,
);

MigrationBundle _build(BridgeBundleInputs i) => BridgeBundleBuilder.build(i)!;

void main() {
  group('сборка пакета', () {
    test('профиль, настройки, identity и раздельное подключение — всё попадает, и собственная модель принимает результат', () {
      final b = _build(
        _in(
          profiles: const [BridgeProfileInput(name: 'PIXELLNET', url: _url, active: true)],
          prefs: const {'region': 'ru', 'update_mode': 1, 'pixellnet.welcome.shown': true, 'pixellnet.trial.subscription_url': _url},
          installId: _installId,
          androidId: _androidId,
          mode: 'exclude',
          exclude: 'ru.ozon.app.android;com.idamob.tinkoff.android',
        ),
      );
      expect(b.profiles.single.url, _url);
      expect(b.profiles.single.active, isTrue);
      expect(b.identity.installId, _installId);
      expect(b.identity.hwId, _hwId);
      expect(b.perApp!.mode, 'exclude');
      expect(b.perApp!.exclude, ['ru.ozon.app.android', 'com.idamob.tinkoff.android']);
      expect(b.prefs.keys, ['pixellnet.trial.subscription_url', 'pixellnet.welcome.shown', 'region', 'update_mode'], reason: 'по возрастанию ключей');
      final text = b.toJsonString();
      expect(MigrationBundle.parse(text, expectedBridgePackage: _pkg).toJsonString(), text);
    });

    test('install_id у моста нет — null, и мост его НЕ создаёт (решение брифа, п. 1); пакет остаётся годным', () {
      final b = _build(_in(profiles: const [BridgeProfileInput(name: 'a', url: _url, active: false)], androidId: _androidId));
      expect(b.identity.installId, isNull);
      expect(b.identity.hwId, _hwId);
      expect(b.hasContent, isTrue);
      expect(MigrationBundle.parse(b.toJsonString()).identity.installId, isNull);
    });

    test('ANDROID_ID не получили — hw_id null; пустой или из пробелов — тоже', () {
      expect(_build(_in()).identity.hwId, isNull);
      expect(_build(_in(androidId: '')).identity.hwId, isNull);
      expect(_build(_in(androidId: '  ')).identity.hwId, isNull);
    });

    test('испорченный install_id не уходит в пакет', () {
      expect(_build(_in(installId: 'not-a-uuid')).identity.installId, isNull);
      expect(_build(_in(installId: _installId.toUpperCase())).identity.installId, isNull);
    });

    test('ничего нет — пакет без содержимого (мост ответит no_bundle), но он собирается', () {
      final b = _build(_in());
      expect(b.hasContent, isFalse);
      expect(b.perApp!.mode, 'off');
      expect(b.skippedLocalProfiles, 0);
    });

    test('не из белого списка и не того типа — не попадает: отладка, порты, пути, install_id как «настройка»', () {
      final b = _build(
        _in(
          prefs: const {
            'debug_mode': true,
            'mixed-port': 12334,
            'working_dir': '/data/x',
            'pixellnet.install_id': _installId,
            'bg_guard_snooze_until': 5,
            'region': 5, // не строка
            'update_mode': '1', // не целое
            'pixellnet.welcome.shown': 'true', // не булево
            'pixellnet.trial.subscription_url': 'http://pixellnet.com/x', // не https
            'pixellnet.referral.bonus_days': 7,
          },
        ),
      );
      expect(b.prefs, {'pixellnet.referral.bonus_days': 7});
    });

    test('profile_refresh_mode и profile_refresh_hour переносятся (решение брифа, п. 4)', () {
      final b = _build(_in(prefs: const {'profile_refresh_mode': 0, 'profile_refresh_hour': 3}));
      expect(b.prefs, {'profile_refresh_hour': 3, 'profile_refresh_mode': 0});
    });
  });

  group('профили', () {
    test('локальные (без адреса), не https, с недопустимой ссылкой и повторы не переносятся и считаются в skipped', () {
      final b = _build(
        _in(
          profiles: const [
            BridgeProfileInput(name: 'файл', url: null, active: false),
            BridgeProfileInput(name: 'http', url: 'http://x.example/sub', active: false),
            BridgeProfileInput(name: 'user', url: 'https://user:pw@x.example/sub', active: false),
            BridgeProfileInput(name: 'хороший', url: _url, active: true),
            BridgeProfileInput(name: 'повтор', url: _url, active: false),
          ],
        ),
      );
      expect(b.profiles.map((p) => p.name), ['хороший']);
      expect(b.skippedLocalProfiles, 4);
    });

    test('активный — не больше одного, а если активный не перенесён, активных нет (иначе пакет отвергнут как multiple_active)', () {
      final two = _build(
        _in(
          profiles: const [
            BridgeProfileInput(name: 'a', url: 'https://a.example/1', active: true),
            BridgeProfileInput(name: 'b', url: 'https://b.example/2', active: true),
          ],
        ),
      );
      expect(two.profiles.where((p) => p.active).length, 1);
      expect(MigrationBundle.parse(two.toJsonString()).profiles.length, 2);
      final none = _build(
        _in(
          profiles: const [
            BridgeProfileInput(name: 'файл', url: null, active: true),
            BridgeProfileInput(name: 'b', url: 'https://b.example/2', active: false),
          ],
        ),
      );
      expect(none.profiles.where((p) => p.active), isEmpty);
    });

    test('больше 20 профилей — первые 20, остальные в skipped', () {
      final many = [for (var i = 0; i < 25; i++) BridgeProfileInput(name: 'p$i', url: 'https://x.example/$i', active: i == 0)];
      final b = _build(_in(profiles: many));
      expect(b.profiles.length, MigrationLimits.maxProfiles);
      expect(b.skippedLocalProfiles, 5);
      MigrationBundle.parse(b.toJsonString());
    });

    test('имя длиннее 200 единиц обрезается и не рвёт пару-суррогат', () {
      final long = '${'я' * 199}😀😀';
      final b = _build(_in(profiles: [BridgeProfileInput(name: long, url: _url, active: false)]));
      final name = b.profiles.single.name;
      expect(name.length, lessThanOrEqualTo(200));
      expect(name.codeUnitAt(name.length - 1), isNot(inInclusiveRange(0xD800, 0xDBFF)), reason: 'половина пары в конце');
      MigrationBundle.parse(b.toJsonString());
      final exactly = _build(_in(profiles: [BridgeProfileInput(name: 'я' * 200, url: _url, active: false)])).profiles.single.name;
      expect(exactly.length, 200);
    });

    test('ссылка длиннее 2048 знаков не переносится', () {
      final b = _build(_in(profiles: [BridgeProfileInput(name: 'a', url: 'https://x.example/${'a' * 2100}', active: false)]));
      expect(b.profiles, isEmpty);
      expect(b.skippedLocalProfiles, 1);
    });
  });

  group('раздельное подключение', () {
    test('списки читаются как Dart их пишет — через точку с запятой; мусор и повторы отсеиваются', () {
      final b = _build(
        _in(mode: 'include', include: 'org.telegram.messenger;;bad name;org.telegram.messenger;a.b', exclude: ''),
      );
      expect(b.perApp!.include, ['org.telegram.messenger', 'a.b']);
      expect(b.perApp!.exclude, isEmpty);
    });

    test('неизвестный режим — «выключено»', () {
      expect(_build(_in(mode: 'everything')).perApp!.mode, 'off');
      expect(_build(_in(mode: null)).perApp!.mode, 'off');
    });
  });

  group('когда пакет собрать нельзя', () {
    test('свой пакет или версия не по правилам — null (файл не пишем, мост работает как раньше)', () {
      expect(BridgeBundleBuilder.build(_in(pkg: 'bad package')), isNull);
      expect(BridgeBundleBuilder.build(_in(pkg: '')), isNull);
      expect(BridgeBundleBuilder.build(_in(version: '')), isNull);
      expect(BridgeBundleBuilder.build(_in(version: 'a b')), isNull);
    });

    test('у пары β пакет со своим суффиксом — собирается', () {
      expect(_build(_in(pkg: 'com.pixellnet.vpn.mig')).bridge.package, 'com.pixellnet.vpn.mig');
    });
  });

  group('запись через канал', () {
    test('отдаётся каноническая запись; такой же пакет второй раз не шлём', () async {
      final sink = _Sink();
      final p = BridgeBundlePublisher(sink: sink);
      final i = _in(profiles: const [BridgeProfileInput(name: 'a', url: _url, active: true)], installId: _installId);
      expect(await p.publish(i), isTrue);
      expect(await p.publish(i), isTrue);
      expect(sink.sent.length, 1);
      expect(sink.sent.single, _build(i).toJsonString());
      // изменился профиль — отправили снова
      expect(await p.publish(_in(profiles: const [BridgeProfileInput(name: 'b', url: _url, active: true)], installId: _installId)), isTrue);
      expect(sink.sent.length, 2);
    });

    test('Kotlin отказал — false и код ошибки без значений; в следующий раз пробуем снова', () async {
      final sink = _Sink()..reply = {'ok': false, 'error': 'bad_profile_url'};
      final p = BridgeBundlePublisher(sink: sink);
      final i = _in(profiles: const [BridgeProfileInput(name: 'a', url: _url, active: true)]);
      expect(await p.publish(i), isFalse);
      expect(p.lastError, 'bad_profile_url');
      sink.reply = {'ok': true};
      expect(await p.publish(i), isTrue);
      expect(p.lastError, isNull);
      expect(sink.sent.length, 2);
    });

    test('собрать нельзя — ничего не шлём', () async {
      final sink = _Sink();
      final p = BridgeBundlePublisher(sink: sink);
      expect(await p.publish(_in(pkg: 'bad')), isFalse);
      expect(p.lastError, 'cannot_build');
      expect(sink.sent, isEmpty);
    });

    test('канал: методу publish_bundle уходит строка json; обрыв канала — не исключение', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const ch = MethodChannel(MigrationContract.channel);
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
        calls.add(call);
        return {'ok': true};
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null));
      final r = await const ChannelBundleSink().publish('{"x":1}');
      expect(r['ok'], isTrue);
      expect(calls.single.method, 'publish_bundle');
      expect((calls.single.arguments as Map)['json'], '{"x":1}');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async => throw PlatformException(code: 'x'));
      expect((await const ChannelBundleSink().publish('{}'))['ok'], isFalse);
    });
  });

  group('режим сборки', () {
    test('ответ канала: мост и новое приложение читаются, всё странное — «ни то ни другое»', () {
      final bridge = BuildInfo.fromMap({
        'mode': 'bridge',
        'application_id': _pkg,
        'peer_app_id': 'com.pxllnet.app',
        'version_name': '0.1.106',
        'app_label': 'PIXELLNET (старое)',
      });
      expect(bridge.isBridge, isTrue);
      expect(bridge.isApp, isFalse);
      expect(bridge.peerAppId, 'com.pxllnet.app');
      expect(bridge.appLabel, 'PIXELLNET (старое)');
      expect(BuildInfo.fromMap({'mode': 'app'}).isApp, isTrue);
      for (final bad in <Object?>[null, 'bridge', 5, <String, Object?>{}, {'mode': 'Bridge'}, {'mode': 'oops'}, {'mode': null}]) {
        final i = BuildInfo.fromMap(bad);
        expect(i.isBridge, isFalse, reason: '$bad');
        expect(i.isApp, isFalse, reason: '$bad');
      }
      expect(BuildInfo.fromMap({'mode': 'bridge', 'application_id': 5}).applicationId, '');
    });

    test('читается у Kotlin один раз; ошибка канала — none и в память не попадает; не Android — none без вызова', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      BuildInfo.resetCacheForTest();
      const ch = MethodChannel('test/build_info');
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
        calls++;
        throw PlatformException(code: 'x');
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null));
      expect((await BuildInfo.read(channel: ch, android: true)).isBridge, isFalse);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
        calls++;
        expect(call.method, 'build_info');
        return {'mode': 'bridge', 'application_id': _pkg, 'peer_app_id': 'com.pxllnet.app', 'version_name': '0.1.106'};
      });
      expect((await BuildInfo.read(channel: ch, android: true)).isBridge, isTrue);
      expect((await BuildInfo.read(channel: ch, android: true)).isBridge, isTrue);
      expect(calls, 2, reason: 'ошибка не запоминается, удачный ответ — запоминается');
      expect((await BuildInfo.read(channel: ch, android: false, force: true)).isBridge, isFalse);
      BuildInfo.resetCacheForTest();
    });
  });
}

class _Sink implements BridgeBundleSink {
  final sent = <String>[];
  Map<String, Object?> reply = {'ok': true};

  @override
  Future<Map<String, Object?>> publish(String json) async {
    sent.add(json);
    return reply;
  }
}
