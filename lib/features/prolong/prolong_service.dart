import 'dart:async';
import 'dart:convert';

import 'package:hiddify/core/http_client/guarded_http_client.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Итог заявки на продление: по нему экран «Продлить доступ» выбирает текст.
///
/// Тексты: `ui.prolong.*`. Для людей причин четыре: заявка ушла, заявка уже есть, ключ не найден
/// (нужна поддержка) и «не получилось отправить» (все остальные случаи).
enum ProlongOutcome {
  /// 200: заявка принята.
  sent,

  /// 429 `already_sent` или не прошло суток с прошлой заявки (тогда запроса не было вовсе).
  alreadySent,

  /// 404: сервер не нашёл пользователя ни по `sub`, ни по `install_id`.
  notFound,

  /// 400 и прочие 4xx. Людям — текст ошибки отправки.
  badRequest,

  /// 429 `rate_limited` (общий предел сервера) или 429 без понятного `error`. Заявки нет — «уже отправлена» не говорим.
  rateLimited,

  /// Нет сети, таймаут, 5xx, непонятный сбой. Людям — текст ошибки отправки.
  unavailable,
}

/// То, что приложение помнит о прошлой заявке (в пределах суток).
class ProlongMemo {
  const ProlongMemo(this.kind, this.sentAt);

  /// [ProlongOutcome.sent] — заявка ушла с этого устройства (время — [sentAt]);
  /// [ProlongOutcome.alreadySent] — сервер сказал, что заявка уже есть (время неизвестно).
  final ProlongOutcome kind;
  final DateTime? sentAt;
}

/// Расписание обновления подписки после заявки (договор T-028, версия 1.1).
///
/// Каждые 45 минут в течение 48 часов от времени заявки. Время заявки и последней попытки лежит в
/// SharedPreferences, поэтому расписание переживает перезапуск приложения.
class ProlongRefreshPlan {
  const ProlongRefreshPlan._();

  static const window = Duration(hours: 48);
  static const interval = Duration(minutes: 45);

  /// Не раньше чем через столько после запуска: даём приложению подняться (профили, ядро).
  static const startupDelay = Duration(seconds: 20);

  /// Идут ли ещё 48 часов от заявки. Время заявки «в будущем» (часы ушли назад) — нет: такому расписанию доверять нельзя.
  static bool inWindow({required int? lastSentMs, required DateTime now}) {
    if (lastSentMs == null) return false;
    final sent = DateTime.fromMillisecondsSinceEpoch(lastSentMs);
    if (sent.isAfter(now.add(const Duration(minutes: 1)))) return false;
    return now.isBefore(sent.add(window));
  }

  /// Через сколько запускать ближайшее обновление; `null` — заявки не было или 48 часов вышли.
  static Duration? nextDelay({required int? lastSentMs, required int? lastRefreshMs, required DateTime now}) {
    if (!inWindow(lastSentMs: lastSentMs, now: now)) return null;
    final sent = DateTime.fromMillisecondsSinceEpoch(lastSentMs!);
    final end = sent.add(window);

    var last = sent;
    if (lastRefreshMs != null) {
      final r = DateTime.fromMillisecondsSinceEpoch(lastRefreshMs);
      if (r.isAfter(last) && !r.isAfter(now)) last = r;
    }
    final due = last.add(interval);
    if (!due.isBefore(end)) return null;
    final wait = due.difference(now);
    return wait < startupDelay ? startupDelay : wait;
  }
}

/// «Попросить продление»: `POST https://download.pixellnet.com/api/prolong` (договор `kontrakty/prodlenie-api.md`).
///
/// В заявке: `v`, `sub` (токен из адреса подписки, если подписка есть), `install_id`, `app`, `os`, `lang`.
/// Ни имени, ни телефона, ни почты. Не чаще раза в сутки: время заявки хранится здесь же, и до истечения
/// суток [request] отвечает [ProlongOutcome.alreadySent] без обращения к серверу.
class ProlongService {
  ProlongService({http.Client? client, DateTime Function()? clock, Duration timeout = requestTimeout})
    : _client = client,
      _clock = clock ?? DateTime.now,
      _timeout = timeout;

  static const endpoint = 'https://download.pixellnet.com/api/prolong';
  static const cooldown = Duration(hours: 24);
  static const requestTimeout = Duration(seconds: 10);

  /// Время последней принятой заявки (мс, 200).
  static const kPrefLastSent = 'pixellnet.prolong.last_sent_ms';

  /// До какого времени сервер просит не повторять (мс, из 429 `already_sent`).
  static const kPrefRetryUntil = 'pixellnet.prolong.retry_until_ms';

  /// Время последней попытки обновить подписку после заявки (мс).
  static const kPrefLastRefresh = 'pixellnet.prolong.last_refresh_ms';

  final http.Client? _client;
  final DateTime Function() _clock;
  final Duration _timeout;

  /// Токен подписки — часть адреса после `/sub/`. Не нашли — `null` (тогда заявка идёт только с `install_id`).
  static String? subTokenFromUrl(String? url) {
    if (url == null) return null;
    final uri = Uri.tryParse(url.trim());
    if (uri == null) return null;
    final seg = uri.pathSegments;
    final i = seg.indexOf('sub');
    if (i < 0 || i + 1 >= seg.length) return null;
    final token = seg[i + 1];
    if (token.isEmpty || token.length > 512 || token.contains(RegExp(r'\s'))) return null;
    return token;
  }

  /// Что помним о прошлой заявке; `null` — можно отправлять.
  ///
  /// Значения «в будущем дальше суток» отбрасываем: так устроенные часы телефона не заблокируют кнопку надолго.
  ProlongMemo? remembered(SharedPreferences prefs) {
    final now = _clock();
    final last = prefs.getInt(kPrefLastSent);
    if (last != null) {
      final at = DateTime.fromMillisecondsSinceEpoch(last);
      final left = at.add(cooldown).difference(now);
      if (left > Duration.zero && left <= cooldown) return ProlongMemo(ProlongOutcome.sent, at);
    }
    final retry = prefs.getInt(kPrefRetryUntil);
    if (retry != null) {
      final left = DateTime.fromMillisecondsSinceEpoch(retry).difference(now);
      if (left > Duration.zero && left <= cooldown) return const ProlongMemo(ProlongOutcome.alreadySent, null);
    }
    return null;
  }

  Future<ProlongOutcome> request({
    required SharedPreferences prefs,
    required String installId,
    required String appVersion,
    required String os,
    required String lang,
    required String userAgent,
    String? subUrl,
  }) async {
    if (remembered(prefs) != null) return ProlongOutcome.alreadySent;

    final sub = subTokenFromUrl(subUrl);
    final body = jsonEncode({
      'v': 1,
      if (sub != null) 'sub': sub,
      'install_id': installId,
      'app': appVersion,
      'os': os,
      'lang': lang,
    });

    // R-6: переходы по перенаправлениям с нашего адреса — только на наши (`GuardedHttpClient`); чужой клиент из теста тоже под правилом
    final client = GuardedHttpClient(_client);
    try {
      final resp = await client
          .post(
            Uri.parse(endpoint),
            headers: {'Content-Type': 'application/json', 'User-Agent': userAgent},
            body: body,
          )
          .timeout(_timeout);
      return await _handle(prefs, resp);
    } on TimeoutException {
      return ProlongOutcome.unavailable;
    } on Object {
      // Нет сети, обрыв, ошибка TLS: людям один текст.
      return ProlongOutcome.unavailable;
    } finally {
      if (_client == null) client.close();
    }
  }

  Future<ProlongOutcome> _handle(SharedPreferences prefs, http.Response resp) async {
    final now = _clock();
    switch (resp.statusCode) {
      case 200:
        await prefs.setInt(kPrefLastSent, now.millisecondsSinceEpoch);
        await prefs.remove(kPrefRetryUntil);
        await prefs.remove(kPrefLastRefresh); // новое окно обновления подписки
        return ProlongOutcome.sent;
      case 429:
        final json = _json(resp.body);
        if (json['error'] == 'already_sent') {
          final ra = json['retry_after'];
          var wait = ra is num && ra > 0 ? Duration(seconds: ra.round()) : cooldown;
          if (wait > cooldown) wait = cooldown;
          await prefs.setInt(kPrefRetryUntil, now.add(wait).millisecondsSinceEpoch);
          return ProlongOutcome.alreadySent;
        }
        return ProlongOutcome.rateLimited;
      case 404:
        return ProlongOutcome.notFound;
      case 400:
        return ProlongOutcome.badRequest;
      default:
        return resp.statusCode >= 500 ? ProlongOutcome.unavailable : ProlongOutcome.badRequest;
    }
  }

  static Map<String, dynamic> _json(String body) {
    try {
      final v = jsonDecode(body);
      if (v is Map<String, dynamic>) return v;
    } on FormatException {
      // тело не JSON — считаем пустым
    }
    return const {};
  }
}
