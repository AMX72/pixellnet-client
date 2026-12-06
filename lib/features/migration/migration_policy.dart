/// T-027, шаг 4 — правила нового приложения при приёме ключа от моста (решения брифа, раздел 12; договор §2.4;
/// ревью безопасности `T-027_shag-6-bezopasnost.md`, раздел 5, требования R-2…R-8).
///
/// Ключ подписи моста (v2) опубликован, поэтому «мост» может оказаться чужим: всё, что от него пришло, — недоверенный ввод,
/// а слова «пришло от моста» доверия не добавляют. Файл не тянет Flutter и генерируемый код: правила проверяются обычным тестом.
library;

import 'package:hiddify/features/migration/migration_bundle.dart';

abstract final class MigrationPolicy {
  /// Пакет нового приложения. У пробной копии пары β — с суффиксом (`com.pxllnet.app.mig`).
  static const String newAppPackage = 'com.pxllnet.app';

  /// Пакет моста (старого приложения). У пары β — с тем же суффиксом, что у нового.
  static const String bridgePackage = 'com.pixellnet.vpn';

  /// Это новое приложение (а не мост, не старая бета, не Windows)? Решает имя своего пакета, которое называет система.
  static bool isNewAppPackage(String? ownPackage) =>
      ownPackage != null && (ownPackage == newAppPackage || ownPackage.startsWith('$newAppPackage.'));

  /// Пакет моста для данного нового пакета: суффикс (`.mig`) переносится. Не новое приложение — `null`.
  static String? bridgePackageFor(String? ownPackage) {
    if (!isNewAppPackage(ownPackage)) return null;
    return bridgePackage + ownPackage!.substring(newAppPackage.length);
  }

  // ------------------------------------------------------------------------------------------------ адреса (R-3, R-4)

  /// Наши адреса — ТОЧНЫЕ имена хоста (не «оканчивается на», не поддомен «на глаз»): ссылки подписки принимаются только
  /// оттуда. Новое зеркало — одна строка здесь и в тесте. Сравнение целиком, в нижнем регистре.
  static const Set<String> ownHosts = {'pixellnet.com', 'download.pixellnet.com', 'pixell.ru'};

  /// Ссылка годится по виду (правило договора §3.4), ведёт на наш хост, порт — только 443, без `user:pass@`.
  /// Правило договора само по себе пропускает любой хост (в том числе `127.0.0.1`), поэтому список обязателен.
  static bool isOwnSubscriptionUrl(String url) {
    if (!MigrationRules.isHttpsUrl(url)) return false;
    final Uri uri;
    try {
      uri = Uri.parse(url);
    } on FormatException {
      return false;
    }
    if (uri.scheme.toLowerCase() != 'https' || uri.userInfo.isNotEmpty) return false;
    if (uri.hasPort && uri.port != 443) return false;
    return ownHosts.contains(uri.host.toLowerCase());
  }

  // ----------------------------------------------------------------------------------------- вложенность JSON (R-2)

  /// Допустимая вложенность пакета: у настоящего пакета она 3 (корень → `per_app` → список).
  static const int maxJsonDepth = 8;

  /// Глубина вложенности `{}`/`[]` вне строк. Считается до разбора, за один проход, без рекурсии: чужой «мост» не должен
  /// заставить разбор уйти в стек.
  static int jsonDepth(String text) {
    var depth = 0;
    var max = 0;
    var inString = false;
    var escaped = false;
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (c == 0x5C) {
          escaped = true;
        } else if (c == 0x22) {
          inString = false;
        }
        continue;
      }
      if (c == 0x22) {
        inString = true;
      } else if (c == 0x7B || c == 0x5B) {
        depth++;
        if (depth > max) max = depth;
      } else if (c == 0x7D || c == 0x5D) {
        depth--;
      }
    }
    return max;
  }

  // ------------------------------------------------------------------------------- раздельное подключение (R-10)

  /// Решение владельца 06.12 («Раздельное подключение нужно переносить как есть. Сразу в установке приложения. По умолчанию»):
  /// режим из пакета включается сразу, без экрана подтверждения — и `exclude` («эти приложения — мимо»), и `include`
  /// («через защиту — только эти»). Условие — пакет пришёл от моста, прошедшего проверку подписи и владельца провайдера, и
  /// разобран строго (имена пакетов по формату, пределы длины; битый список отвергает весь пакет). `off` ничего не включает.
  static String? perAppModeToEnable(String mode) => (mode == 'exclude' || mode == 'include') ? mode : null;

  // ---------------------------------------------------------------------------------- значения настроек (R-7, R-8)

  static const Set<String> _regions = {'ir', 'cn', 'ru', 'af', 'id', 'tr', 'br', 'other'};
  static final RegExp _hex64 = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _shortId = RegExp(r'^[A-Za-z0-9._:-]{1,64}$');

  static bool _intIn(Object v, int lo, int hi) => v is int && v >= lo && v <= hi;

  /// Значение настройки из пакета допустимо? Тип проверил договор; здесь — множества и диапазоны. Незнакомый ключ — нет.
  /// Эти значения ничего не разрешают: пробный период и срок решает сервер, а не `pixellnet.trial.*` из пакета (R-8).
  static bool acceptPrefValue(String key, Object value) {
    switch (key) {
      case 'region':
        return value is String && _regions.contains(value);
      case 'service-mode':
        // В приложении один режим — `vpn` (TUN); `proxy` и `system-proxy` вывели бы людей из защиты.
        return value == 'vpn';
      case 'update_mode':
      case 'profile_refresh_mode':
        return _intIn(value, 0, 2);
      case 'update_check_hour':
      case 'profile_refresh_hour':
        return _intIn(value, 0, 24);
      case 'pixellnet.welcome.shown':
      case 'pixellnet.trial.expired':
        return value is bool;
      case 'pixellnet.device.id_hash':
        return value is String && _hex64.hasMatch(value);
      case 'pixellnet.trial.subscription_url':
        return value is String && isOwnSubscriptionUrl(value);
      case 'pixellnet.trial.expires_at':
        return value is String && value.length <= 40 && DateTime.tryParse(value) != null;
      case 'pixellnet.trial.id':
        return value is String && _shortId.hasMatch(value);
      case 'pixellnet.referral.ref_code':
        return value is String && _shortId.hasMatch(value);
      case 'pixellnet.referral.bonus_days':
      case 'pixellnet.referral.pending':
      case 'pixellnet.referral.confirmed':
        return _intIn(value, 0, 100000);
      case 'pixellnet.referral.cached_at':
        return _intIn(value, 0, 4102444800000); // до 2100 года, миллисекунды
      default:
        return false;
    }
  }
}
