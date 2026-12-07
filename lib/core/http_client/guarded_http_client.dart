/// T-027, находки шага 7 / просьба координатора по остатку R-6: те же правила перенаправлений (`redirect_rules.dart`) для
/// запросов к нашему серверу через `package:http` — пробный период, продление, рефералы.
///
/// Запрос на НАШ адрес ([OwnHosts.all]) идёт без автоматических переходов, и каждый переход проверяется до запроса
/// ([RedirectRules.next]); отказ — [RedirectBlockedException] без ссылки и адреса назначения. Запрос на любой другой адрес
/// проходит как раньше. Обновлятор сюда НЕ переведён: ему нужны GitHub и `objects.githubusercontent.com`.
///
/// Какие коды идут дальше — как у `dart:io` до правки: GET и HEAD — 301, 302, 303, 307, 308 (метод остаётся); POST — только
/// 303 (и сразу как GET без тела). Остальные ответы-перенаправления POST возвращаются как есть: тело (в нём `sub_token`,
/// `install_id`) никуда не пересылается.
library;

import 'dart:async';
import 'dart:convert';

import 'package:hiddify/core/http_client/redirect_rules.dart';
import 'package:http/http.dart' as http;

class GuardedHttpClient extends http.BaseClient {
  /// [inner] — настоящий клиент (в тестах — подставной); без него — `http.Client()`, который понимает и `runWithClient`.
  GuardedHttpClient([http.Client? inner, RedirectRules rules = const RedirectRules()]) : _inner = inner ?? http.Client(), _rules = rules;

  final http.Client _inner;
  final RedirectRules _rules;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!_rules.guards(request.url)) return _inner.send(request); // чужой адрес — как раньше

    var current = request;
    for (var hop = 0; ; hop++) {
      current.followRedirects = false; // переходы выполняем сами
      final response = await _inner.send(current);
      final status = response.statusCode;
      if (!_follows(current.method, status)) return response;

      await response.stream.drain<void>().catchError((Object _) {}); // тело перенаправления не нужно; соединение освобождаем
      final location = response.headers['location'];
      final next = _rules.next(current.url, location, hop: hop, status: status);
      current = _nextRequest(current, next);
    }
  }

  /// Идёт ли `dart:io` за этим ответом на этот метод (так было до правки).
  static bool _follows(String method, int status) {
    if (!RedirectRules.isRedirect(status)) return false;
    final m = method.toUpperCase();
    if (m == 'GET' || m == 'HEAD') return true;
    return m == 'POST' && status == 303;
  }

  static const _dropAlways = {'content-type', 'content-length', 'host'};
  static const _dropOtherOrigin = {'authorization', 'cookie', 'proxy-authorization'};

  /// Следующий запрос цепочки: GET (после 303 у POST) или тот же метод без тела; заголовки — кроме тех, что относятся к
  /// телу, а на другое имя ещё и без `Authorization`/`Cookie`.
  static http.Request _nextRequest(http.BaseRequest from, Uri to) {
    final method = from.method.toUpperCase();
    final next = http.Request(method == 'POST' ? 'GET' : method, to)..followRedirects = false;
    final sameOrigin = from.url.scheme == to.scheme && from.url.host.toLowerCase() == to.host.toLowerCase() && from.url.port == to.port;
    from.headers.forEach((name, value) {
      final n = name.toLowerCase();
      if (_dropAlways.contains(n)) return;
      if (!sameOrigin && _dropOtherOrigin.contains(n)) return;
      next.headers[name] = value;
    });
    next.persistentConnection = from.persistentConnection;
    return next;
  }

  @override
  void close() => _inner.close();
}

/// Как `http.get`, но с правилами перенаправлений для нашего адреса (клиент одноразовый, закрывается сам).
Future<http.Response> guardedGet(Uri url, {Map<String, String>? headers}) => _once((c) => c.get(url, headers: headers));

/// Как `http.post`, но с правилами перенаправлений для нашего адреса (клиент одноразовый, закрывается сам).
Future<http.Response> guardedPost(Uri url, {Map<String, String>? headers, Object? body, Encoding? encoding}) =>
    _once((c) => c.post(url, headers: headers, body: body, encoding: encoding));

Future<T> _once<T>(Future<T> Function(GuardedHttpClient client) run) async {
  final client = GuardedHttpClient();
  try {
    return await run(client);
  } finally {
    client.close();
  }
}
