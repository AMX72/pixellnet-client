import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:dio_smart_retry/dio_smart_retry.dart';

import 'package:hiddify/core/http_client/redirect_rules.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:meta/meta.dart';

/// Запрос одного адреса цепочки: [follow] — пусть `HttpClient` идёт по перенаправлениям сам (прежнее поведение);
/// [credentials] — явные логин и пароль (после перехода на другой адрес не передаются).
typedef _Send<T> =
    Future<Response<T>> Function(String target, {required bool follow, required ({String username, String password})? credentials});

/// Общий HTTP-клиент приложения (подписки, проверка своего адреса, списки приложений).
///
/// R-6 (T-027): запрос на НАШ адрес ([OwnHosts.all]) не идёт по перенаправлениям на чужой — см. `redirect_rules.dart`.
/// Каждый переход проверяется до запроса; отказ — [RedirectBlockedException] без ссылки и адреса назначения. Запросы на
/// чужие адреса (GitHub, «мой IP», подписка другого провайдера) идут как раньше: перенаправления выполняет `HttpClient`.
class DioHttpClient with InfraLogger {
  final Map<String, Dio> _dio = {};
  final RedirectRules _rules;

  /// [rules] и [adapterFactory] — для тестов (другие хосты и порт; подставной «сервер» без сети).
  DioHttpClient({
    required Duration timeout,
    required this.userAgent,
    required bool debug,
    RedirectRules rules = const RedirectRules(),
    @visibleForTesting HttpClientAdapter Function(String mode)? adapterFactory,
  }) : _rules = rules {
    for (var mode in ["proxy", "direct", "both"]) {
      _dio[mode] = Dio(
        BaseOptions(
          connectTimeout: timeout,
          sendTimeout: timeout,
          receiveTimeout: timeout,
          headers: {"User-Agent": userAgent},
        ),
      );
      _dio[mode]!.interceptors.add(
        RetryInterceptor(
          dio: _dio[mode]!,
          retryDelays: [
            const Duration(seconds: 1),
            if (mode != "proxy") ...[const Duration(seconds: 2), const Duration(seconds: 3)],
          ],
        ),
      );

      _dio[mode]!.httpClientAdapter =
          adapterFactory?.call(mode) ??
          IOHttpClientAdapter(
            createHttpClient: () {
              final client = HttpClient();
              client.findProxy = (url) {
                if (mode == "proxy") {
                  return "PROXY localhost:$port";
                } else if (mode == "direct") {
                  return "DIRECT";
                } else {
                  return "PROXY localhost:$port; DIRECT";
                }
              };
              return client;
            },
          );
    }

    if (debug) {
      // _dio.interceptors.add(LoggyDioInterceptor(requestHeader: true));
    }
  }

  int port = 0;

  String userAgent;
  // bool isPortOpen(String host, int port, {Duration timeout = const Duration(milliseconds: 200)}) async{
  //   try {
  //     Socket.connect(host, port, timeout: timeout).then((socket) {
  //       socket.destroy();
  //     });
  //     return true;
  //   } on SocketException catch (_) {
  //     return false;
  //   } catch (_) {
  //     return false;
  //   }
  // }
  Future<bool> isPortOpen(String host, int port, {Duration timeout = const Duration(seconds: 5)}) async {
    try {
      final socket = await Socket.connect(host, port, timeout: timeout);
      await socket.close();
      return true;
    } on SocketException catch (_) {
      return false;
    } catch (_) {
      return false;
    }
  }

  void setProxyPort(int port) {
    this.port = port;
    loggy.debug("setting proxy port: [$port]");
  }

  Future<Response<T>> get<T>(
    String url, {
    CancelToken? cancelToken,
    String? userAgent,
    ({String username, String password})? credentials,
    bool proxyOnly = false,
  }) async {
    final dio = await _pickDio(proxyOnly);
    return _send<T>(
      url,
      credentials,
      (target, {required follow, required credentials}) => dio.get<T>(
        target,
        cancelToken: cancelToken,
        options: _options(target, userAgent: userAgent, credentials: credentials, follow: follow),
      ),
    );
  }

  Future<Response> download(
    String url,
    String path, {
    CancelToken? cancelToken,
    String? userAgent,
    ({String username, String password})? credentials,
    bool proxyOnly = false,
  }) async {
    final dio = await _pickDio(proxyOnly);
    return _send<dynamic>(
      url,
      credentials,
      (target, {required follow, required credentials}) => dio.download(
        target,
        path,
        cancelToken: cancelToken,
        options: _options(target, userAgent: userAgent, credentials: credentials, follow: follow),
      ),
    );
  }

  Future<Dio> _pickDio(bool proxyOnly) async {
    final mode = proxyOnly
        ? "proxy"
        : await isPortOpen("127.0.0.1", port)
        ? "both"
        : "direct";
    return _dio[mode]!;
  }

  /// Отправляет запрос; для нашего адреса — по одному шагу цепочки с проверкой каждого перенаправления (R-6).
  ///
  /// Первый запрос уходит строкой [url] как есть. Чужой адрес (или строка, которая не разбирается) — прежний путь: один вызов,
  /// переходы выполняет `HttpClient`. Наш адрес — `followRedirects: false`; ответ 3xx Dio отдаёт исключением `badResponse`
  /// с заголовками, из них берётся `Location`, проверяется [RedirectRules.next], и только потом идёт следующий запрос.
  Future<Response<T>> _send<T>(
    String url,
    ({String username, String password})? credentials,
    _Send<T> send,
  ) async {
    final first = Uri.tryParse(url);
    if (first == null || !_rules.guards(first)) {
      return send(url, follow: true, credentials: credentials);
    }
    var current = first;
    var target = url;
    for (var hop = 0; ; hop++) {
      try {
        // явные логин и пароль — только тому же адресу (схема, хост, порт), которому их дали
        return await send(target, follow: false, credentials: _sameOrigin(first, current) ? credentials : null);
      } on DioException catch (e) {
        final status = e.response?.statusCode;
        if (e.type != DioExceptionType.badResponse || status == null || !RedirectRules.isRedirect(status)) rethrow;
        final locations = e.response!.headers['location'];
        if (locations != null && locations.length > 1) {
          // два адреса назначения — неоднозначно; `Headers.value` в этом случае бросил бы исключение без разбора
          throw RedirectBlockedException(RedirectBlockReason.badLocation, hop: hop + 1, status: status);
        }
        current = _rules.next(current, locations?.first, hop: hop, status: status);
        target = current.toString();
        // ни ссылки, ни адреса назначения в журнал не идёт: ссылка подписки — это ключ
        loggy.debug('redirect $status inside own hosts, hop ${hop + 1}');
      }
    }
  }

  static bool _sameOrigin(Uri a, Uri b) =>
      a.scheme.toLowerCase() == b.scheme.toLowerCase() && a.host.toLowerCase() == b.host.toLowerCase() && a.port == b.port;

  Options _options(
    String url, {
    String? userAgent,
    ({String username, String password})? credentials,
    bool follow = true,
  }) {
    final uri = Uri.parse(url);

    String? userInfo;
    if (credentials != null) {
      userInfo = "${credentials.username}:${credentials.password}";
    } else if (uri.userInfo.isNotEmpty) {
      userInfo = uri.userInfo;
    }

    String? basicAuth;
    if (userInfo != null) {
      basicAuth = "Basic ${base64.encode(utf8.encode(userInfo))}";
    }

    return Options(
      headers: {
        if (userAgent != null) "User-Agent": userAgent,
        if (basicAuth != null) "authorization": basicAuth,
        // "Accept": "application/json",
        // "Content-Type": "application/json",
      },
      // null — как у Dio по умолчанию (переходы выполняет HttpClient). Для нашего адреса переходы проверяем сами, а тело
      // ответа-перенаправления не читаем: оно никому не нужно.
      followRedirects: follow ? null : false,
      receiveDataWhenStatusError: follow ? null : false,
    );
  }
}
