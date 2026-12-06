import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/preferences/preferences_migration.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-027, шаг 3 (находка 1а): настройки при переходе на рабочую сборку.
///  (а) сохранённый `debug_mode` (его при каждом запуске ядра писал Kotlin: `true` у всех, кто ставил прежние выпуски) удаляется;
///  (б) уровень журнала ядра `debug`/`trace` (на нём ядро пишет в журнал весь конфиг каналов) возвращается к `warn` — умолчанию
///      проекта (ревью безопасности Р-6: `info` пишет строку на каждое соединение с адресом назначения);
///  (в) сбой миграции не стирает `install_id`, пробную ссылку и идентификатор устройства.
Future<SharedPreferences> _prefs(Map<String, Object> initial) async {
  SharedPreferences.setMockInitialValues(initial);
  return SharedPreferences.getInstance();
}

void main() {
  group('(а) debug_mode', () {
    test('сохранённая отладка удаляется одним шагом миграции, выпуск начинает с «выключено»', () async {
      final p = await _prefs({'debug_mode': true, 'preferences_version': 1, 'region': 'ru'});
      await PreferencesMigration(sharedPreferences: p).migrate();
      expect(p.containsKey('debug_mode'), isFalse);
      expect(p.getInt('preferences_version'), 2);
      expect(p.getString('region'), 'ru', reason: 'остальное не трогаем');
    });

    test('значение другого типа (строка, число) не роняет шаг: remove не смотрит на тип', () async {
      for (final weird in <Object>['yes', 1, 2.5]) {
        final p = await _prefs({'debug_mode': weird, 'preferences_version': 1});
        await PreferencesMigration(sharedPreferences: p).migrate();
        expect(p.containsKey('debug_mode'), isFalse, reason: '$weird');
      }
    });

    test('у новой установки (версия 0) обе миграции проходят и остаётся версия 2', () async {
      final p = await _prefs({'debug_mode': true});
      await PreferencesMigration(sharedPreferences: p).migrate();
      expect(p.getInt('preferences_version'), 2);
      expect(p.containsKey('debug_mode'), isFalse);
    });

    test('повторный запуск ничего не меняет (версия уже 2: шаг не выполняется и не удаляет новое значение)', () async {
      final p = await _prefs({'preferences_version': 2, 'debug_mode': true});
      await PreferencesMigration(sharedPreferences: p).migrate();
      expect(p.getBool('debug_mode'), isTrue, reason: 'после миграции значение пишет только человек (в разработке)');
    });
  });

  group('(б) уровень журнала ядра', () {
    test('Р-6: debug и trace возвращаются к warn (умолчание проекта), а НЕ к info', () async {
      for (final level in ['debug', 'trace']) {
        final p = await _prefs({'log-level': level, 'preferences_version': 1});
        await PreferencesMigration(sharedPreferences: p).migrate();
        expect(p.getString('log-level'), 'warn', reason: level);
        expect(p.getString('log-level'), isNot('info'), reason: level);
      }
    });

    test('info, warn, error и отсутствие значения остаются как есть; значение не строкой не трогаем', () async {
      for (final level in ['info', 'warn', 'error', 'fatal']) {
        final p = await _prefs({'log-level': level, 'preferences_version': 1});
        await PreferencesMigration(sharedPreferences: p).migrate();
        expect(p.getString('log-level'), level);
      }
      final none = await _prefs({'preferences_version': 1});
      await PreferencesMigration(sharedPreferences: none).migrate();
      expect(none.containsKey('log-level'), isFalse);
      final odd = await _prefs({'log-level': 5, 'preferences_version': 1});
      await PreferencesMigration(sharedPreferences: odd).migrate();
      expect(odd.getInt('log-level'), 5);
    });
  });

  group('(в) сбой миграции не стирает ключ доступа и идентификатор установки', () {
    const installId = '3f2b8a52-6c1d-4e0f-9a77-5b1d2c3e4f60';

    test('остаются install_id, пробная ссылка и срок, device id, рефералы, метка приветствия; всё остальное стирается', () async {
      final p = await _prefs({
        'pixellnet.install_id': installId,
        'pixellnet.device.id_hash': 'abc',
        'pixellnet.welcome.shown': true,
        'pixellnet.trial.subscription_url': 'https://pixellnet.com/sub/x',
        'pixellnet.trial.expires_at': '2026-12-20T00:00:00Z',
        'pixellnet.trial.id': 't1',
        'pixellnet.trial.expired': false,
        'pixellnet.referral.ref_code': 'PXN-1',
        'pixellnet.referral.bonus_days': 3,
        'region': 'ru',
        'service-mode': 'vpn',
        'mixed-port': 12334,
        'service-mode-weird': 'x',
        'preferences_version': 1,
        'debug_mode': true,
      });
      await PreferencesMigration.clearKeepingIdentity(p);
      expect(p.getString('pixellnet.install_id'), installId);
      expect(p.getString('pixellnet.device.id_hash'), 'abc');
      expect(p.getBool('pixellnet.welcome.shown'), isTrue);
      expect(p.getString('pixellnet.trial.subscription_url'), 'https://pixellnet.com/sub/x');
      expect(p.getString('pixellnet.trial.expires_at'), '2026-12-20T00:00:00Z');
      expect(p.getString('pixellnet.trial.id'), 't1');
      expect(p.getBool('pixellnet.trial.expired'), isFalse);
      expect(p.getString('pixellnet.referral.ref_code'), 'PXN-1');
      expect(p.getInt('pixellnet.referral.bonus_days'), 3);
      for (final gone in ['region', 'service-mode', 'mixed-port', 'service-mode-weird', 'preferences_version', 'debug_mode']) {
        expect(p.containsKey(gone), isFalse, reason: gone);
      }
    });

    test('в пустых настройках ничего не падает и ничего не появляется', () async {
      final p = await _prefs({});
      await PreferencesMigration.clearKeepingIdentity(p);
      expect(p.getKeys(), isEmpty);
    });

    test('какие ключи защищены: идентификатор установки, устройства, пробный период, рефералы, приветствие — и ничего из служебного', () {
      for (final k in [
        'pixellnet.install_id',
        'pixellnet.device.id_hash',
        'pixellnet.welcome.shown',
        'pixellnet.trial.subscription_url',
        'pixellnet.trial.anything',
        'pixellnet.referral.cached_at',
      ]) {
        expect(PreferencesMigration.isProtected(k), isTrue, reason: k);
      }
      for (final k in ['region', 'debug_mode', 'pixellnet.updater.last_check', 'working_dir', 'bg_guard_snooze_until', 'pixellnet.install_id2']) {
        expect(PreferencesMigration.isProtected(k), isFalse, reason: k);
      }
    });

    test('миграция, которая падает на ключе неверного типа, поймана тем, что вызывает чистку (как в bootstrap)', () async {
      final p = await _prefs({'service-mode': 5, 'pixellnet.install_id': installId});
      Object? failed;
      try {
        await PreferencesMigration(sharedPreferences: p).migrate();
      } catch (e) {
        failed = e;
      }
      expect(failed, isNotNull, reason: 'шаг 1 падает на неверном типе — это и есть тот редкий случай');
      await PreferencesMigration.clearKeepingIdentity(p);
      expect(p.getString('pixellnet.install_id'), installId);
      expect(p.containsKey('service-mode'), isFalse);
      // после чистки миграция проходит (иначе человек застрял бы при каждом запуске)
      await PreferencesMigration(sharedPreferences: p).migrate();
      expect(p.getInt('preferences_version'), 2);
      expect(p.getString('pixellnet.install_id'), installId);
    });
  });
}
