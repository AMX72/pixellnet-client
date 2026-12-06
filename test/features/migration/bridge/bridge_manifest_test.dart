import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/migration/bridge/bridge_manifest.dart';
import 'package:hiddify/features/migration/bridge/bridge_schedule.dart';

/// T-027, шаг 3: что мост берёт из `latest.json` (секции `android_app` и `migration`) и расписание экрана перехода (К-2).
const _sha = 'AbCdEf0123456789AbCdEf0123456789AbCdEf0123456789AbCdEf0123456789';

Map<String, Object?> _json({
  Object? app = const {
    'package': 'com.pxllnet.app',
    'version': '0.1.107',
    'arm64': {'file': 'pxllnet-0.1.107-app-arm64-v8a-release.apk', 'size': 57671680, 'sha256': _sha},
    'armv7': {'file': 'pxllnet-0.1.107-app-armeabi-v7a-release.apk', 'sha256': _sha},
  },
  Object? migration = const {'enabled': true, 'min_bridge_version': '0.1.106', 'remind_every_launch_from': '2026-12-28T00:00:00Z'},
}) => {'version': '0.1.107', 'android': {}, 'android_app': ?app, 'migration': ?migration};

BridgeManifest _parse(Object? json, {String abi = 'arm64', String peer = 'com.pxllnet.app'}) =>
    BridgeManifest.parse(json, abiKey: abi, peerPackage: peer);

void main() {
  group('секция android_app', () {
    test('есть пакет, версия, файл и сумма под этот телефон — предложение готово', () {
      final m = _parse(_json());
      expect(m.active, isTrue);
      final o = m.offer!;
      expect(o.version, '0.1.107');
      expect(o.package, 'com.pxllnet.app');
      expect(o.file, 'pxllnet-0.1.107-app-arm64-v8a-release.apk');
      expect(o.sha256, _sha.toLowerCase(), reason: 'сумма приводится к строчным');
      expect(o.size, 57671680);
      expect(o.sizeMb, 55);
    });

    test('размер для текста «около N МБ»: округление, не меньше 1; нет размера — строку не показываем', () {
      BridgeOffer withSize(int? s) => BridgeOffer(version: '1', package: 'a.b', file: 'x.apk', sha256: _sha.toLowerCase(), size: s);
      expect(withSize(null).sizeMb, isNull);
      expect(withSize(1).sizeMb, 1);
      expect(withSize(1024 * 1024 * 3 ~/ 2).sizeMb, 2);
      expect(withSize(57000000).sizeMb, 54);
    });

    test('другой ABI берёт свой файл; ABI, которого нет, — предложения нет', () {
      expect(_parse(_json(), abi: 'armv7').offer!.file, contains('armeabi-v7a'));
      expect(_parse(_json(), abi: 'x86_64').offer, isNull);
    });

    test('чужой пакет в нашей секции — предложения нет (у пары β ждём пакет с суффиксом)', () {
      expect(_parse(_json(), peer: 'com.pxllnet.app.mig').offer, isNull);
      expect(_parse(_json(app: {'package': 'com.evil', 'version': '1', 'arm64': {'file': 'a.apk', 'sha256': _sha}})).offer, isNull);
    });

    test('имя файла: без путей, без «..», только .apk', () {
      for (final bad in ['../a.apk', 'a/b.apk', r'a\b.apk', 'https://evil/a.apk', 'a.apk.exe', '.apk', 'a..b.apk', '']) {
        final j = _json(app: {'package': 'com.pxllnet.app', 'version': '0.1.107', 'arm64': {'file': bad, 'sha256': _sha}});
        expect(_parse(j).offer, isNull, reason: bad);
      }
    });

    test('без суммы или с битой суммой файл не принимаем', () {
      for (final sha in [null, '', 'abc', 'z' * 64, '${'a' * 63} ']) {
        final j = _json(app: {'package': 'com.pxllnet.app', 'version': '0.1.107', 'arm64': {'file': 'a.apk', 'sha256': sha}});
        expect(_parse(j).offer, isNull, reason: '$sha');
      }
    });

    test('версия не по правилам или секции нет — предложения нет; не словарь — тоже', () {
      expect(_parse(_json(app: {'package': 'com.pxllnet.app', 'version': 'a b', 'arm64': {'file': 'a.apk', 'sha256': _sha}})).offer, isNull);
      expect(_parse(_json(app: null)).offer, isNull);
      expect(_parse('not a map').offer, isNull);
      expect(_parse(null).active, isFalse);
      expect(_parse(<Object?>[]).active, isFalse);
    });
  });

  group('секция migration', () {
    test('выключатель: нет секции, enabled не true — мост ничего не предлагает', () {
      expect(_parse(_json(migration: null)).active, isFalse);
      expect(_parse(_json(migration: {'enabled': false})).active, isFalse);
      expect(_parse(_json(migration: {'enabled': 'true'})).active, isFalse);
      expect(_parse(_json(migration: {'enabled': 1})).active, isFalse);
      expect(_parse(_json(migration: {'enabled': true})).active, isTrue);
    });

    test('срок К-2: дата разбирается в UTC; плохая дата или null — срока нет', () {
      expect(_parse(_json()).notice.remindFrom, DateTime.utc(2026, 12, 28));
      expect(_parse(_json(migration: {'enabled': true, 'remind_every_launch_from': null})).notice.remindFrom, isNull);
      expect(_parse(_json(migration: {'enabled': true, 'remind_every_launch_from': 'завтра'})).notice.remindFrom, isNull);
      expect(_parse(_json(migration: {'enabled': true, 'remind_every_launch_from': 5})).notice.remindFrom, isNull);
    });

    test('срок наступил ровно в указанный момент, не раньше', () {
      final n = MigrationNotice(enabled: true, remindFrom: DateTime.utc(2026, 12, 28));
      expect(n.isPastDeadline(DateTime.utc(2026, 12, 27, 23, 59, 59)), isFalse);
      expect(n.isPastDeadline(DateTime.utc(2026, 12, 28)), isTrue);
      expect(n.isPastDeadline(DateTime.utc(2027, 1, 1)), isTrue);
      expect(const MigrationNotice(enabled: true).isPastDeadline(DateTime.utc(2099)), isFalse);
    });

    test('минимальная версия моста — только по правилам версии', () {
      expect(_parse(_json()).notice.minBridgeVersion, '0.1.106');
      expect(_parse(_json(migration: {'enabled': true, 'min_bridge_version': 'a b'})).notice.minBridgeVersion, isNull);
    });
  });

  group('источники файла', () {
    test('зеркало первым, сайт вторым; имя файла из манифеста подставляется как есть', () {
      final o = _parse(_json()).offer!;
      expect(o.sources(['https://download.pixellnet.com/download', 'https://pixellnet.com/download']), [
        'https://download.pixellnet.com/download/pxllnet-0.1.107-app-arm64-v8a-release.apk',
        'https://pixellnet.com/download/pxllnet-0.1.107-app-arm64-v8a-release.apk',
      ]);
    });

    test('предложение равно другому с теми же версией, файлом и суммой (ключ потока не теряется при перечитывании)', () {
      expect(_parse(_json()).offer, _parse(_json()).offer);
      expect(_parse(_json()).offer.hashCode, _parse(_json()).offer.hashCode);
      expect(_parse(_json(), abi: 'armv7').offer == _parse(_json()).offer, isFalse);
    });
  });

  group('расписание экрана перехода (К-2)', () {
    final manifest = _parse(_json(migration: {'enabled': true, 'remind_every_launch_from': '2026-12-28T00:00:00Z'}));
    final noDeadline = _parse(_json(migration: {'enabled': true}));
    final off = _parse(_json(migration: {'enabled': false}));
    final day0 = DateTime.utc(2026, 12, 14, 10);

    BridgeOfferAction decide(DateTime now, BridgeScheduleState s, {BridgeManifest? m, bool tombstone = false}) =>
        BridgeSchedule.decide(now: now, manifest: m ?? manifest, state: s, tombstone: tombstone);

    test('первый запуск после обновления — экран сам', () {
      expect(decide(day0, const BridgeScheduleState()), BridgeOfferAction.showScreen);
    });

    test('показали — в этот же день только баннер; через 3 дня — снова экран; не больше 3 раз, потом только баннер', () {
      var s = BridgeSchedule.afterAutoShow(const BridgeScheduleState(), day0);
      expect(s.autoCount, 1);
      expect(decide(day0.add(const Duration(hours: 5)), s), BridgeOfferAction.showBanner);
      expect(decide(day0.add(const Duration(days: 2, hours: 23)), s), BridgeOfferAction.showBanner);
      expect(decide(day0.add(const Duration(days: 3)), s), BridgeOfferAction.showScreen);
      s = BridgeSchedule.afterAutoShow(s, day0.add(const Duration(days: 3)));
      s = BridgeSchedule.afterAutoShow(s, day0.add(const Duration(days: 6)));
      expect(s.autoCount, 3);
      expect(decide(day0.add(const Duration(days: 10)), s), BridgeOfferAction.showBanner, reason: 'после третьего показа — только баннер');
    });

    test('срок К-2 наступил: экран при КАЖДОМ запуске, как бы ни шли счётчики', () {
      final after = DateTime.utc(2026, 12, 28, 0, 0, 1);
      expect(decide(after, const BridgeScheduleState()), BridgeOfferAction.showDeadlineScreen);
      expect(decide(after, const BridgeScheduleState(autoCount: 3, lastAutoAtMs: 1)), BridgeOfferAction.showDeadlineScreen);
      expect(decide(DateTime.utc(2026, 12, 27, 23), const BridgeScheduleState(autoCount: 3, lastAutoAtMs: 1)), BridgeOfferAction.showBanner);
    });

    test('срок не назначен — первые две недели без конца: экран ×3, потом баннер', () {
      expect(decide(DateTime.utc(2027, 3, 1), const BridgeScheduleState(), m: noDeadline), BridgeOfferAction.showScreen);
      expect(decide(DateTime.utc(2027, 3, 1), const BridgeScheduleState(autoCount: 3, lastAutoAtMs: 1), m: noDeadline), BridgeOfferAction.showBanner);
    });

    test('выключатель, нет предложения и «надгробие» — ничего, даже после срока', () {
      final after = DateTime.utc(2027, 1, 1);
      expect(decide(after, const BridgeScheduleState(), m: off), BridgeOfferAction.none);
      expect(decide(after, const BridgeScheduleState(), m: _parse(_json(app: null))), BridgeOfferAction.none);
      expect(decide(after, const BridgeScheduleState(), tombstone: true), BridgeOfferAction.none);
    });

    test('баннер: виден, пока его не спрятали крестиком; прячется на 3 дня; не виден в «надгробии» и при выключателе', () {
      bool visible(DateTime now, BridgeScheduleState s, {BridgeManifest? m, bool tombstone = false}) =>
          BridgeSchedule.bannerVisible(now: now, manifest: m ?? manifest, state: s, tombstone: tombstone);
      expect(visible(day0, const BridgeScheduleState()), isTrue);
      final until = day0.add(BridgeSchedule.bannerSnooze).millisecondsSinceEpoch;
      expect(visible(day0.add(const Duration(days: 1)), BridgeScheduleState(bannerSnoozeUntilMs: until)), isFalse);
      expect(visible(day0.add(const Duration(days: 3)), BridgeScheduleState(bannerSnoozeUntilMs: until)), isTrue);
      expect(visible(day0, const BridgeScheduleState(), m: off), isFalse);
      expect(visible(day0, const BridgeScheduleState(), tombstone: true), isFalse);
      expect(BridgeSchedule.bannerSnooze, const Duration(days: 3));
    });

    test('показ считается при открытии, прежний срок спрятанного баннера сохраняется', () {
      final s = BridgeSchedule.afterAutoShow(const BridgeScheduleState(autoCount: 1, lastAutoAtMs: 5, bannerSnoozeUntilMs: 77), day0);
      expect(s.autoCount, 2);
      expect(s.lastAutoAtMs, day0.millisecondsSinceEpoch);
      expect(s.bannerSnoozeUntilMs, 77);
      expect(BridgeSchedule.maxAutoShows, 3);
      expect(BridgeSchedule.minGap, const Duration(days: 3));
    });
  });
}
