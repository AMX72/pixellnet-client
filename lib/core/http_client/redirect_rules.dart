/// T-027, шаг 4, R-6 (ревью безопасности `T-027_shag-6-bezopasnost.md`, раздел 5): запрос к нашему адресу не должен уйти
/// перенаправлением на чужой.
///
/// Зачем. Ссылка подписки несёт ключ доступа, а ответ по ней становится настройками связи. Открытое перенаправление на
/// нашем хосте (или взломанное зеркало) отдало бы человека чужому серверу: тот получил бы запрос и вернул бы свою
/// «подписку». Список адресов (R-3) проверяет только первую ссылку, а за перенаправлением по умолчанию идёт сам `HttpClient`.
///
/// Правило. Запрос на один из наших адресов ([OwnHosts.all]) идёт без автоматических переходов: каждое перенаправление
/// проверяется здесь ([RedirectRules.next]) до того, как к новому адресу пойдёт хоть один байт. Дальше можно только на
/// наши адреса, только `https`, только порт 443, без `user:pass@`, не больше трёх переходов подряд. Запросы на чужие
/// адреса (GitHub, сервисы «мой IP», подписка другого провайдера, которую человек добавил сам) идут как раньше.
///
/// Файл не тянет Flutter, Dio и сеть: правила проверяются обычным тестом.
library;

import 'dart:io';

/// Наши адреса: на них лежат подписки и зеркала. Сравнение — по ТОЧНОМУ имени хоста в нижнем регистре (не «оканчивается
/// на», не поддомен «на глаз»: `pixellnet.com.evil.io` и `evil-pixellnet.com` сюда не входят).
///
/// Откуда имена (новое зеркало — одна строка здесь и в `test/core/http_client/redirect_rules_test.dart`):
/// - `pixellnet.com`, `www.pixellnet.com` — сайт и подписки (`ProfileParser._kSubOriginHosts`);
/// - `download.pixellnet.com` — зеркало на входе (`ProfileParser._kSubMirrorHost`, v0.1.99);
/// - `pixell.ru` — запасной адрес (`MigrationPolicy.ownHosts`, `ProfileNotifier._mirrorHosts`);
/// - `ms12.ru` — прежний хостинг (Eurobyte), запасное зеркало подписок (`ProfileNotifier._mirrorHosts`).
abstract final class OwnHosts {
  static const Set<String> all = {'pixellnet.com', 'www.pixellnet.com', 'download.pixellnet.com', 'pixell.ru', 'ms12.ru'};
}

/// Почему перенаправление не пропущено.
enum RedirectBlockReason {
  /// Больше [RedirectRules.maxHops] переходов подряд (в том числе кольцо).
  tooManyHops,

  /// Ответ 3xx без заголовка `Location` или с пустым.
  noLocation,

  /// `Location` не разбирается или содержит пробелы, управляющие и не-ASCII знаки.
  badLocation,

  /// Не `https` (в том числе возврат с `https` на `http`).
  wrongScheme,

  /// Адрес с `user:pass@`.
  userInfo,

  /// Хост не из списка.
  foreignHost,

  /// Порт не 443.
  wrongPort,
}

/// Загрузка остановлена: перенаправление вело не туда, куда можно.
///
/// В исключение НЕ кладутся ни ссылка запроса, ни адрес назначения, ни его части: ссылка подписки — это ключ, а адрес
/// назначения задал сервер (в нём может быть что угодно). Только причина, номер перехода и код ответа — их можно в журнал.
/// Реализует [HttpException], чтобы фильтры отчётов о сбоях (`canSendEvent`) обращались с ним как с остальными сетевыми
/// ошибками; `uri` всегда `null` по той же причине.
class RedirectBlockedException implements HttpException {
  const RedirectBlockedException(this.reason, {required this.hop, required this.status});

  final RedirectBlockReason reason;

  /// Номер перехода, который не пропущен (с 1).
  final int hop;

  /// Код ответа с перенаправлением (301, 302…).
  final int status;

  @override
  String get message => 'redirect blocked: ${reason.name} (hop $hop, status $status)';

  @override
  Uri? get uri => null;

  @override
  String toString() => 'RedirectBlockedException: $message';
}

class RedirectRules {
  /// Умолчания — боевые. Другой [scheme] и [port] нужны только тестам с локальным сервером.
  const RedirectRules({this.hosts = OwnHosts.all, this.maxHops = 3, this.scheme = 'https', this.port = 443});

  /// Хосты, для которых включена проверка, и единственные, на которые можно перейти.
  final Set<String> hosts;

  /// Сколько перенаправлений подряд допустимо (первый запрос не считается).
  final int maxHops;

  final String scheme;
  final int port;

  /// Коды ответа, за которыми `HttpClient` идёт сам для GET: 301, 302, 303, 307, 308.
  static bool isRedirect(int status) => status == 301 || status == 302 || status == 303 || status == 307 || status == 308;

  /// Запрос на этот адрес проверяется по правилам?
  bool guards(Uri url) => hosts.contains(url.host.toLowerCase());

  /// Следующий адрес цепочки — или [RedirectBlockedException]. [hop] — сколько перенаправлений уже пройдено (с нуля).
  Uri next(Uri current, String? location, {required int hop, required int status}) {
    RedirectBlockedException block(RedirectBlockReason reason) => RedirectBlockedException(reason, hop: hop + 1, status: status);

    if (hop >= maxHops) throw block(RedirectBlockReason.tooManyHops);
    final raw = location?.trim();
    if (raw == null || raw.isEmpty) throw block(RedirectBlockReason.noLocation);
    if (raw.codeUnits.any((c) => c <= 0x20 || c >= 0x7F)) throw block(RedirectBlockReason.badLocation);

    final Uri target;
    try {
      target = current.resolve(raw);
    } on FormatException {
      throw block(RedirectBlockReason.badLocation);
    }
    if (target.scheme.toLowerCase() != scheme) throw block(RedirectBlockReason.wrongScheme);
    if (target.userInfo.isNotEmpty) throw block(RedirectBlockReason.userInfo);
    if (!contains(target.host)) throw block(RedirectBlockReason.foreignHost);
    if (target.port != port) throw block(RedirectBlockReason.wrongPort);
    return target;
  }

  bool contains(String host) => hosts.contains(host.toLowerCase());
}
