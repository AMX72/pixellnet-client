/// A-4 (выпуск 0.1.107, решение владельца 15.12.2026: «Только наши ключи»): что считается НАШИМ ключом, когда текст берётся
/// из буфера обмена без вопроса человеку.
///
/// Зачем. Экран приветствия считал ключом любой текст, начинающийся с `http://` или `https://`, и «У меня уже есть ключ»
/// сразу грузил его: посторонняя ссылка в буфере давала «Не удалось добавить профиль: тайм-аут», а подпись «В буфере обмена
/// найдена ссылка» обещала то, чего нет. Теперь подсказка и подстановка — только для нашего ключа; всё прочее — пустое окно
/// ввода без ошибки (человек вставит нужное сам: кнопка «Буфер» в окне добавления берёт любой текст).
///
/// Что считается нашим ключом (всё прочее — нет):
/// - ссылка подписки: `https://` + точное имя хоста из [subscriptionHosts] + путь `/sub/<что-то>`; без `user:pass@`, порт только 443;
/// - код вида `PXN-XXXX-XXXX` ([_code]);
/// - ссылка со схемой приложения ([appSchemes]) или ссылка на узел ([proxySchemes]), после `://` что-то есть.
///
/// Файл не тянет Flutter, Dio и сгенерированный код: правило проверяется обычным тестом (`test/features/migration/own_key_test.dart`).
/// Почему не `MigrationPolicy.isOwnSubscriptionUrl`: у него другой список адресов (есть `pixell.ru`, нет `www.pixellnet.com`),
/// нет проверки пути `/sub/`, а в мосте такого файла нет вовсе.
library;

abstract final class OwnKey {
  /// Адреса подписок — ТОЧНЫЕ имена хоста (не «оканчивается на»): сайт и зеркало на входе. Откуда: `ProfileParser._kSubOriginHosts`
  /// (`pixellnet.com`, `www.pixellnet.com`) и `_kSubMirrorHost` (`download.pixellnet.com`). Новое имя — одна строка здесь и в тесте.
  static const Set<String> subscriptionHosts = {'pixellnet.com', 'www.pixellnet.com', 'download.pixellnet.com'};

  /// Путь подписки: `/sub/<токен>`.
  static const String subscriptionPathPrefix = '/sub/';

  /// Схемы приложения: `pixellnet://import?url=…`, короткая `pxllnet://…` (новое приложение), `hiddify://import/…`.
  static const List<String> appSchemes = ['pixellnet', 'pxllnet', 'hiddify'];

  /// Ссылки на узел: человек получает их от поддержки целиком.
  static const List<String> proxySchemes = ['vless', 'vmess', 'trojan', 'ss', 'hy2', 'hysteria2', 'tuic'];

  /// Код ключа (прежнее правило экрана приветствия, без изменений).
  static final RegExp _code = RegExp(r'^PXN[-_][A-Z0-9]{4,6}[-_][A-Z0-9]{4,6}$', caseSensitive: false);

  /// Пробелы и управляющие знаки: в ссылке подписки их быть не может (это один «слитный» адрес).
  static final RegExp _blank = RegExp(r'[\s\u0000-\u001F\u007F]');

  /// Текст из буфера обмена — наш ключ?
  static bool isOwn(String? text) => pick(text) != null;

  /// Наш ключ из буфера обмена (без пробелов по краям) или `null`, если там пусто или что-то постороннее.
  static String? pick(String? raw) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return null;
    if (_code.hasMatch(text) || _isSubscriptionLink(text) || _hasOwnScheme(text)) return text;
    return null;
  }

  static bool _isSubscriptionLink(String text) {
    if (_blank.hasMatch(text)) return false;
    final uri = Uri.tryParse(text);
    // `Uri` приводит схему и имя хоста к нижнему регистру сам.
    if (uri == null || uri.scheme != 'https' || uri.userInfo.isNotEmpty) return false;
    if (uri.hasPort && uri.port != 443) return false;
    if (!subscriptionHosts.contains(uri.host)) return false;
    return uri.path.startsWith(subscriptionPathPrefix) && uri.path.length > subscriptionPathPrefix.length;
  }

  static bool _hasOwnScheme(String text) {
    final i = text.indexOf('://');
    if (i <= 0) return false;
    final scheme = text.substring(0, i).toLowerCase();
    if (!appSchemes.contains(scheme) && !proxySchemes.contains(scheme)) return false;
    return text.substring(i + 3).trim().isNotEmpty;
  }
}
