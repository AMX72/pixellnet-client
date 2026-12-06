/// T-027, шаг 4 — правила нового приложения при приёме ключа от моста (решения брифа, раздел 12, и договор §2.4).
///
/// Файл не тянет Flutter и генерируемый код: правила проверяются обычным `dart test`.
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

  /// Наши адреса (решение 2 брифа, §12): ссылки подписки принимаются только оттуда. Ключ моста v2 опубликован,
  /// поэтому поддельный «мост» не должен подсунуть чужую подписку. Поддомены допускаются.
  static const List<String> ownDomains = ['pixellnet.com', 'pixell.ru'];

  /// Ссылка годится по виду (правило договора §3.4) и ведёт на наш адрес. Порт не ограничиваем: хост наш, значит и порт наш.
  static bool isOwnSubscriptionUrl(String url) {
    if (!MigrationRules.isHttpsUrl(url)) return false;
    final Uri uri;
    try {
      uri = Uri.parse(url);
    } on FormatException {
      return false;
    }
    if (uri.scheme.toLowerCase() != 'https' || uri.userInfo.isNotEmpty) return false;
    final host = uri.host.toLowerCase();
    for (final d in ownDomains) {
      if (host == d || host.endsWith('.$d')) return true;
    }
    return false;
  }
}
