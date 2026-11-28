import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/prolong/prolong_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-028: заявка на продление (договор `kontrakty/prodlenie-api.md`, версия 1.1).
void main() {
  final t0 = DateTime(2026, 11, 28, 14, 5);

  Future<SharedPreferences> prefs() {
    SharedPreferences.setMockInitialValues({});
    return SharedPreferences.getInstance();
  }

  Future<ProlongOutcome> send(ProlongService s, SharedPreferences p, {String? subUrl}) => s.request(
    prefs: p,
    subUrl: subUrl,
    installId: 'inst-1',
    appVersion: '0.1.106',
    os: 'android',
    lang: 'ru',
    userAgent: 'Pixellnet/0.1.106 (android)',
  );

  group('subTokenFromUrl', () {
    test('token is the part after /sub/, suffix, query and fragment are dropped', () {
      expect(ProlongService.subTokenFromUrl('https://pixellnet.com/sub/AbC-_123'), 'AbC-_123');
      expect(ProlongService.subTokenFromUrl('https://download.pixellnet.com/sub/AbC/sing-box?x=1#Name'), 'AbC');
    });

    test('no token — null (the request then goes with install_id only)', () {
      expect(ProlongService.subTokenFromUrl(null), isNull);
      expect(ProlongService.subTokenFromUrl(''), isNull);
      expect(ProlongService.subTokenFromUrl('https://pixellnet.com/sub/'), isNull);
      expect(ProlongService.subTokenFromUrl('https://pixellnet.com/download'), isNull);
      expect(ProlongService.subTokenFromUrl('not a url at all'), isNull);
      expect(ProlongService.subTokenFromUrl('https://pixellnet.com/sub/${'a' * 600}'), isNull);
    });
  });

  group('request', () {
    test('200: sent; body has only v, sub, install_id, app, os, lang; headers as in the contract', () async {
      late http.Request seen;
      final s = ProlongService(
        clock: () => t0,
        client: MockClient((r) async {
          seen = r;
          return http.Response('{"ok": true}', 200);
        }),
      );
      final p = await prefs();
      final out = await send(s, p, subUrl: 'https://pixellnet.com/sub/TOKEN123');
      expect(out, ProlongOutcome.sent);
      expect(seen.method, 'POST');
      expect(seen.url.toString(), 'https://download.pixellnet.com/api/prolong');
      expect(seen.headers['Content-Type'], startsWith('application/json'));
      expect(seen.headers['User-Agent'], 'Pixellnet/0.1.106 (android)');
      expect(jsonDecode(seen.body), {
        'v': 1,
        'sub': 'TOKEN123',
        'install_id': 'inst-1',
        'app': '0.1.106',
        'os': 'android',
        'lang': 'ru',
      });
      expect(seen.bodyBytes.length, lessThan(2048));
      expect(p.getInt(ProlongService.kPrefLastSent), t0.millisecondsSinceEpoch);
    });

    test('no subscription in the app: sub is not sent at all', () async {
      late Map<String, dynamic> body;
      final s = ProlongService(
        clock: () => t0,
        client: MockClient((r) async {
          body = jsonDecode(r.body) as Map<String, dynamic>;
          return http.Response('{"ok": true}', 200);
        }),
      );
      expect(await send(s, await prefs()), ProlongOutcome.sent);
      expect(body.containsKey('sub'), isFalse);
      expect(body.keys.toSet(), {'v', 'install_id', 'app', 'os', 'lang'});
    });

    test('429 already_sent: alreadySent, remembered by retry_after, no second request', () async {
      var calls = 0;
      final s = ProlongService(
        clock: () => t0,
        client: MockClient((r) async {
          calls++;
          return http.Response('{"ok": false, "error": "already_sent", "retry_after": 3600}', 429);
        }),
      );
      final p = await prefs();
      expect(await send(s, p), ProlongOutcome.alreadySent);
      expect(p.getInt(ProlongService.kPrefRetryUntil), t0.add(const Duration(hours: 1)).millisecondsSinceEpoch);
      expect(await send(s, p), ProlongOutcome.alreadySent);
      expect(calls, 1);
    });

    test('429 already_sent: retry_after longer than a day is cut to a day', () async {
      final s = ProlongService(
        clock: () => t0,
        client: MockClient((r) async => http.Response('{"ok": false, "error": "already_sent", "retry_after": 999999}', 429)),
      );
      final p = await prefs();
      await send(s, p);
      expect(p.getInt(ProlongService.kPrefRetryUntil), t0.add(ProlongService.cooldown).millisecondsSinceEpoch);
    });

    test('429 rate_limited and 429 without a known error: error text, nothing remembered', () async {
      for (final body in ['{"ok": false, "error": "rate_limited", "retry_after": 60}', '{"ok": false}', 'oops']) {
        final s = ProlongService(clock: () => t0, client: MockClient((r) async => http.Response(body, 429)));
        final p = await prefs();
        expect(await send(s, p), ProlongOutcome.rateLimited, reason: body);
        expect(p.getInt(ProlongService.kPrefRetryUntil), isNull);
        expect(p.getInt(ProlongService.kPrefLastSent), isNull);
      }
    });

    test('400, 404, 5xx, other 4xx, no network and timeout map to their outcomes', () async {
      final p = await prefs();
      Future<ProlongOutcome> status(int code) => send(
        ProlongService(clock: () => t0, client: MockClient((r) async => http.Response('{"ok": false}', code))),
        p,
      );
      expect(await status(400), ProlongOutcome.badRequest);
      expect(await status(404), ProlongOutcome.notFound);
      expect(await status(403), ProlongOutcome.badRequest);
      expect(await status(500), ProlongOutcome.unavailable);
      expect(await status(503), ProlongOutcome.unavailable);

      final offline = ProlongService(
        clock: () => t0,
        client: MockClient((r) async => throw const SocketException('no route to host')),
      );
      expect(await send(offline, p), ProlongOutcome.unavailable);

      final hung = ProlongService(
        clock: () => t0,
        timeout: const Duration(milliseconds: 50),
        client: MockClient((r) => Completer<http.Response>().future),
      );
      expect(await send(hung, p), ProlongOutcome.unavailable);
      // ни один из этих исходов заявкой не считается
      expect(p.getInt(ProlongService.kPrefLastSent), isNull);
    });

    test('a day between requests: before — alreadySent without a request, after — a request again', () async {
      var now = t0;
      var calls = 0;
      final s = ProlongService(
        clock: () => now,
        client: MockClient((r) async {
          calls++;
          return http.Response('{"ok": true}', 200);
        }),
      );
      final p = await prefs();
      expect(await send(s, p), ProlongOutcome.sent);
      now = t0.add(const Duration(hours: 23, minutes: 59));
      expect(await send(s, p), ProlongOutcome.alreadySent);
      expect(calls, 1);
      now = t0.add(const Duration(hours: 24, minutes: 1));
      expect(await send(s, p), ProlongOutcome.sent);
      expect(calls, 2);
    });

    test('sending again clears the refresh progress of the previous request', () async {
      final s = ProlongService(clock: () => t0, client: MockClient((r) async => http.Response('{"ok": true}', 200)));
      final p = await prefs();
      await p.setInt(ProlongService.kPrefLastRefresh, 123);
      await send(s, p);
      expect(p.getInt(ProlongService.kPrefLastRefresh), isNull);
    });
  });

  group('remembered', () {
    test('request sent today / not remembered after a day', () async {
      final p = await prefs();
      await p.setInt(ProlongService.kPrefLastSent, t0.millisecondsSinceEpoch);
      final memo = ProlongService(clock: () => t0.add(const Duration(hours: 3))).remembered(p)!;
      expect(memo.kind, ProlongOutcome.sent);
      expect(memo.sentAt, t0);
      expect(ProlongService(clock: () => t0.add(const Duration(hours: 24, seconds: 1))).remembered(p), isNull);
    });

    test('time written "in the future" (clock moved back) does not block the button for long', () async {
      final p = await prefs();
      await p.setInt(ProlongService.kPrefLastSent, t0.add(const Duration(days: 30)).millisecondsSinceEpoch);
      await p.setInt(ProlongService.kPrefRetryUntil, t0.add(const Duration(days: 30)).millisecondsSinceEpoch);
      expect(ProlongService(clock: () => t0).remembered(p), isNull);
    });

    test('retry_until from the server is remembered as "already sent" without a time', () async {
      final p = await prefs();
      await p.setInt(ProlongService.kPrefRetryUntil, t0.add(const Duration(hours: 5)).millisecondsSinceEpoch);
      final memo = ProlongService(clock: () => t0).remembered(p)!;
      expect(memo.kind, ProlongOutcome.alreadySent);
      expect(memo.sentAt, isNull);
    });
  });

  group('ProlongRefreshPlan (45 minutes for 48 hours, survives a restart)', () {
    final sent = t0.millisecondsSinceEpoch;

    Duration? next({int? lastRefresh, required DateTime now, int? lastSent}) => ProlongRefreshPlan.nextDelay(
      lastSentMs: lastSent ?? sent,
      lastRefreshMs: lastRefresh,
      now: now,
    );

    test('no request — no schedule', () {
      expect(ProlongRefreshPlan.nextDelay(lastSentMs: null, lastRefreshMs: null, now: t0), isNull);
    });

    test('right after the request the first refresh is in 45 minutes', () {
      expect(next(now: t0), const Duration(minutes: 45));
      expect(next(now: t0.add(const Duration(minutes: 10))), const Duration(minutes: 35));
    });

    test('next one counts from the last attempt', () {
      final lastTry = t0.add(const Duration(minutes: 45));
      expect(
        next(lastRefresh: lastTry.millisecondsSinceEpoch, now: lastTry.add(const Duration(minutes: 5))),
        const Duration(minutes: 40),
      );
    });

    test('app was closed for hours: after a restart the refresh is due at once (after the startup pause)', () {
      expect(next(now: t0.add(const Duration(hours: 7))), ProlongRefreshPlan.startupDelay);
    });

    test('after 48 hours (and when the next one would fall outside) — nothing', () {
      expect(next(now: t0.add(const Duration(hours: 48))), isNull);
      expect(next(now: t0.add(const Duration(hours: 60))), isNull);
      final last = t0.add(const Duration(hours: 47, minutes: 30));
      expect(next(lastRefresh: last.millisecondsSinceEpoch, now: last), isNull);
    });

    test('request time in the future (clock moved back) — nothing', () {
      expect(next(now: t0, lastSent: t0.add(const Duration(days: 3)).millisecondsSinceEpoch), isNull);
    });

    test('the whole window gives about 64 refreshes', () {
      var now = t0;
      int? last;
      var n = 0;
      while (true) {
        final d = next(now: now, lastRefresh: last);
        if (d == null) break;
        now = now.add(d);
        last = now.millisecondsSinceEpoch;
        n++;
      }
      expect(n, inInclusiveRange(62, 64)); // 48 h / 45 min = 64
    });
  });
}
