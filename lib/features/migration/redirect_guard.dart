/// T-027, шаг 4, R-6 (ревью безопасности): загрузка перенесённой подписки не должна уйти перенаправлением на чужой адрес.
///
/// Открытое перенаправление на нашем хосте обошло бы список адресов (R-3). Перед загрузкой перенесённой ссылки идёт
/// пробный запрос без перехода по перенаправлениям; каждый следующий адрес цепочки тоже обязан быть нашим. Файл не тянет
/// Flutter и сеть: сам запрос подставляется (`probe`), поэтому проверяется тестом.
///
/// Основная защита теперь в самом загрузчике: общий клиент (`DioHttpClient`, `core/http_client/redirect_rules.dart`) не
/// идёт с нашего адреса на чужой ни для какой подписки. Проба осталась: она раньше отвечает «заблокировано» и не пускает
/// на чужой адрес даже запрос; если ответ сервера между пробой и загрузкой изменился, загрузчик отказывает сам, и
/// `RepoMigrationProfiles.addRemote` считает это тем же исходом.
library;

import 'package:hiddify/features/migration/migration_policy.dart';

/// Один пробный запрос: код ответа и заголовок `Location` (если есть). Перенаправления не выполняет.
typedef RedirectProbe = Future<({int status, String? location})> Function(Uri url);

class RedirectGuard {
  const RedirectGuard(this.probe, {this.maxHops = 3});

  final RedirectProbe probe;

  /// Сколько перенаправлений подряд разрешено (все — только на наши адреса).
  final int maxHops;

  /// `true` — цепочка остаётся на наших адресах (или перенаправлений нет); `false` — уходит на чужой адрес, слишком длинная
  /// или без адреса назначения; `null` — проверить не удалось (сеть): решает загрузка, она упадёт тем же сбоем.
  Future<bool?> staysOnOurHosts(String url) async {
    var current = Uri.parse(url);
    for (var hop = 0; hop <= maxHops; hop++) {
      final ({int status, String? location}) r;
      try {
        r = await probe(current);
      } catch (_) {
        return null;
      }
      final isRedirect = r.status >= 300 && r.status < 400;
      if (!isRedirect) return true;
      final location = r.location;
      if (location == null || location.isEmpty) return false;
      final Uri next;
      try {
        next = current.resolve(location);
      } on FormatException {
        return false;
      }
      if (!MigrationPolicy.isOwnSubscriptionUrl(next.toString())) return false;
      current = next;
    }
    return false; // цепочка длиннее допустимой
  }
}
