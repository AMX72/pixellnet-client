// T-027, остаток R-6 (просьба координатора 07.12): те же правила перенаправлений для запросов к нашему серверу через
// `package:http` — пробный период, продление, рефералы. Обновлятор и чужие адреса — как раньше.
//
// Части: 1) обёртка с подставным клиентом (какие запросы ушли, какие заголовки, что вернулось);
// 2) настоящие сокеты (что делает сам `dart:io`); 3) три службы целиком; 4) обновлятор не переведён.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/http_client/guarded_http_client.dart';
import 'package:hiddify/core/http_client/redirect_rules.dart';
import 'package:hiddify/features/prolong/prolong_service.dart';
import 'package:hiddify/features/share/data/referral_api_service.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _token = 'SECRETTOKEN0123456789';
const _sub = 'https://pixellnet.com/sub/$_token';
const _api = 'https://pixellnet.com/api/trial';

class _Seen {
  final List<http.Request> requests = [];
  List<String> get urls => [for (final r in requests) r.url.toString()];
}

/// Подставной сервер: адрес → (код, Location, тело). Всё, что не названо, — 404.
MockClient _server(_Seen seen, Map<String, ({int status, String? location, String body})> routes) => MockClient((req) async {
  seen.requests.add(req);
  await Future<void>.delayed(Duration.zero); // цикл отдаёт управление: при поломке тест упадёт по времени, а не зависнет
  final r = routes[req.url.toString()] ?? (status: 404, location: null, body: 'no');
  return http.Response(r.body, r.status, headers: {if (r.location != null) 'location': r.location!});
});

({int status, String? location, String body}) _to(String location, [int status = 302]) => (status: status, location: location, body: 'REDIRECT-BODY');
({int status, String? location, String body}) _ok([String body = 'ok']) => (status: 200, location: null, body: body);

Future<Object> _outcome(Future<Object?> Function() run) async {
  try {
    return (await run()) ?? 'null';
  } on RedirectBlockedException catch (e) {
    return e;
  }
}

void main() {
  group('наш адрес: каждый переход проверяется до запроса', () {
    test('без перенаправления: один запрос, автоматические переходы выключены', () async {
      final seen = _Seen();
      final c = GuardedHttpClient(_server(seen, {_sub: _ok('data')}));
      final r = await c.get(Uri.parse(_sub), headers: {'User-Agent': 'Pixellnet/test'});
      expect(r.body, 'data');
      expect(seen.requests.single.followRedirects, isFalse, reason: 'переходы выполняем сами');
      expect(seen.requests.single.headers['User-Agent'], 'Pixellnet/test');
    });

    test('GET: наш → наш → наш (зеркало, относительный путь); заголовки идут, Authorization — только тому же имени', () async {
      final seen = _Seen();
      final c = GuardedHttpClient(
        _server(seen, {
          _sub: _to('/sub/same-host', 301),
          'https://pixellnet.com/sub/same-host': _to('https://download.pixellnet.com/sub/other-host', 307),
          'https://download.pixellnet.com/sub/other-host': _ok('end'),
        }),
      );
      final r = await c.get(Uri.parse(_sub), headers: {'User-Agent': 'UA', 'Authorization': 'Bearer x', 'Cookie': 'a=b', 'X-Test': '1'});
      expect(r.body, 'end');
      expect(seen.urls, [_sub, 'https://pixellnet.com/sub/same-host', 'https://download.pixellnet.com/sub/other-host']);
      for (final q in seen.requests) {
        expect(q.method, 'GET');
        expect(q.headers['User-Agent'], 'UA');
        expect(q.headers['X-Test'], '1');
        expect(q.followRedirects, isFalse);
      }
      expect(seen.requests[1].headers['Authorization'], 'Bearer x', reason: 'то же имя');
      expect(seen.requests[2].headers['Authorization'], isNull, reason: 'другое имя — не отдаём');
      expect(seen.requests[2].headers['Cookie'], isNull);
    });

    test('GET → чужой адрес: отказ, чужой не опрошен, в исключении нет ни ссылки, ни адреса назначения', () async {
      final seen = _Seen();
      final c = GuardedHttpClient(_server(seen, {_sub: _to('https://evil.example.org/collect?u=$_sub'), 'https://evil.example.org/collect?u=$_sub': _ok()}));
      final out = await _outcome(() => c.get(Uri.parse(_sub)));
      final e = out as RedirectBlockedException;
      expect(e.reason, RedirectBlockReason.foreignHost);
      expect(seen.urls, [_sub], reason: 'к evil.example.org не ушло ни одного запроса');
      for (final text in [e.toString(), e.message]) {
        expect(text, isNot(contains(_token)));
        expect(text, isNot(contains('evil')));
        expect(text, isNot(contains('pixellnet')));
      }
    });

    test('каждый плохой адрес назначения — отказ с причиной (http, порт, user:pass@, похожее имя, IP, //чужой)', () async {
      const bad = {
        'http://pixellnet.com/x': RedirectBlockReason.wrongScheme,
        'https://pixellnet.com:8443/x': RedirectBlockReason.wrongPort,
        'https://pixellnet.com@evil.io/x': RedirectBlockReason.userInfo,
        'https://pixellnet.com.evil.io/x': RedirectBlockReason.foreignHost,
        'https://127.0.0.1/x': RedirectBlockReason.foreignHost,
        '//evil.example.org/x': RedirectBlockReason.foreignHost,
      };
      for (final entry in bad.entries) {
        final seen = _Seen();
        final c = GuardedHttpClient(_server(seen, {_sub: _to(entry.key)}));
        final out = await _outcome(() => c.get(Uri.parse(_sub)));
        expect((out as RedirectBlockedException).reason, entry.value, reason: entry.key);
        expect(seen.urls, [_sub], reason: '${entry.key}: к нему не ходили');
      }
    });

    test('кольцо: после трёх переходов отказ (четыре запроса)', () async {
      final seen = _Seen();
      final c = GuardedHttpClient(_server(seen, {_sub: _to(_sub)}));
      final out = await _outcome(() => c.get(Uri.parse(_sub)));
      expect((out as RedirectBlockedException).reason, RedirectBlockReason.tooManyHops);
      expect(seen.requests, hasLength(4));
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('3xx без Location — отказ', () async {
      final seen = _Seen();
      final c = GuardedHttpClient(_server(seen, {_sub: (status: 302, location: null, body: '')}));
      expect(((await _outcome(() => c.get(Uri.parse(_sub)))) as RedirectBlockedException).reason, RedirectBlockReason.noLocation);
    });

    test('не перенаправления (200, 204, 300, 304, 404, 500) возвращаются как есть', () async {
      for (final status in [200, 204, 300, 304, 404, 500]) {
        final seen = _Seen();
        final c = GuardedHttpClient(_server(seen, {_sub: (status: status, location: 'https://evil.example.org/x', body: 'b')}));
        final r = await c.get(Uri.parse(_sub));
        expect(r.statusCode, status);
        expect(seen.requests, hasLength(1), reason: '$status');
      }
    });

    test('POST: 303 идёт дальше как GET без тела (как у dart:io); тело и Content-Type дальше не уходят', () async {
      final seen = _Seen();
      final c = GuardedHttpClient(_server(seen, {_api: _to('https://download.pixellnet.com/api/trial/result', 303), 'https://download.pixellnet.com/api/trial/result': _ok('{"ok":1}')}));
      final r = await c.post(Uri.parse(_api), headers: {'Content-Type': 'application/json', 'X-Test': '1'}, body: jsonEncode({'sub_token': _sub}));
      expect(r.body, '{"ok":1}');
      expect(seen.requests[0].method, 'POST');
      expect(seen.requests[0].body, contains(_token));
      expect(seen.requests[1].method, 'GET');
      expect(seen.requests[1].body, isEmpty, reason: 'ключ в теле дальше не идёт');
      expect(seen.requests[1].headers['Content-Type'], isNull);
      expect(seen.requests[1].headers['X-Test'], '1');
    });

    test('POST: 303 на чужой адрес — отказ, чужой не опрошен', () async {
      final seen = _Seen();
      final c = GuardedHttpClient(_server(seen, {_api: _to('https://evil.example.org/x', 303)}));
      final out = await _outcome(() => c.post(Uri.parse(_api), body: jsonEncode({'sub_token': _sub})));
      expect(out, isA<RedirectBlockedException>());
      expect(seen.urls, [_api]);
    });

    test('POST: 301, 302, 307, 308 — ответ возвращается как есть, дальше не идём (как dart:io), тело никуда не пересылается', () async {
      for (final status in [301, 302, 307, 308]) {
        final seen = _Seen();
        final c = GuardedHttpClient(_server(seen, {_api: (status: status, location: 'https://download.pixellnet.com/api/trial', body: '')}));
        final r = await c.post(Uri.parse(_api), body: jsonEncode({'sub_token': _sub}));
        expect(r.statusCode, status);
        expect(seen.requests, hasLength(1), reason: '$status');
      }
    });

    test('HEAD идёт как HEAD', () async {
      final seen = _Seen();
      final c = GuardedHttpClient(_server(seen, {_sub: _to('/sub/x'), 'https://pixellnet.com/sub/x': _ok('')}));
      final r = await c.head(Uri.parse(_sub));
      expect(r.statusCode, 200);
      expect(seen.requests.map((q) => q.method), ['HEAD', 'HEAD']);
    });
  });

  group('чужие адреса и обновлятор: как раньше', () {
    test('чужой адрес: переходы включены у самого клиента, запрос не меняется, 3xx отдаётся как есть', () async {
      for (final url in ['https://github.com/AMX72/pixellnet-client/releases/download/v1/a.apk', 'https://ipapi.co/json/', 'https://sub.provider.example/s/abc', 'http://com.pixell.ru/pixellnet-1-arm64.apk']) {
        final seen = _Seen();
        final c = GuardedHttpClient(_server(seen, {url: _to('https://objects.githubusercontent.com/z')}));
        final r = await c.get(Uri.parse(url), headers: {'Authorization': 'Bearer x'});
        expect(r.statusCode, 302, reason: url);
        expect(seen.requests.single.followRedirects, isTrue, reason: url);
        expect(seen.requests.single.headers['Authorization'], 'Bearer x');
        expect(seen.requests, hasLength(1));
      }
    });

    test('top-level guardedGet / guardedPost работают через клиент потока (runWithClient) и закрывают его', () async {
      final seen = _Seen();
      final r = await http.runWithClient(
        () async => [await guardedGet(Uri.parse(_sub)), await guardedPost(Uri.parse(_api), body: 'x')],
        () => _server(seen, {_sub: _ok('g'), _api: _ok('p')}),
      );
      expect(r.map((x) => x.body), ['g', 'p']);
      expect(seen.urls, [_sub, _api]);
    });

    test('обновлятор не переведён: ему нужны GitHub и objects.githubusercontent.com', () {
      final text = File('lib/features/updater/updater_service.dart').readAsStringSync();
      expect(text, isNot(contains('guarded_http_client')));
      expect(text, isNot(contains('GuardedHttpClient')));
    });
  });

  group('настоящие сокеты (127.0.0.1)', () {
    Future<({HttpServer server, List<String> hits, List<String> bodies})> serve(Map<String, ({int status, String? location, String body})> routes) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final hits = <String>[];
      final bodies = <String>[];
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        hits.add('${req.method} ${req.uri.path}');
        bodies.add(await utf8.decoder.bind(req).join());
        final r = routes[req.uri.path] ?? (status: 404, location: null, body: 'no');
        req.response.statusCode = r.status;
        if (r.location != null) req.response.headers.set('location', r.location!);
        req.response.write(r.body);
        await req.response.close();
      });
      return (server: server, hits: hits, bodies: bodies);
    }

    RedirectRules loopback(int port) => RedirectRules(hosts: const {'127.0.0.1'}, scheme: 'http', port: port);

    test('наш адрес, GET: переход на другой порт — отказ, второй сервер не получил ни одного запроса', () async {
      final b = await serve({'/final': (status: 200, location: null, body: 'evil')});
      final a = await serve({'/start': _to('http://127.0.0.1:${b.server.port}/final')});
      final c = GuardedHttpClient(null, loopback(a.server.port));
      addTearDown(c.close);
      final out = await _outcome(() => c.get(Uri.parse('http://127.0.0.1:${a.server.port}/start')));
      expect((out as RedirectBlockedException).reason, RedirectBlockReason.wrongPort);
      expect(a.hits, ['GET /start']);
      expect(b.hits, isEmpty);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('наш адрес, GET: переходы внутри списка идут настоящим клиентом; ответ последнего шага', () async {
      final a = await serve({'/start': _to('/next'), '/next': _to('/final', 307), '/final': _ok('vless://final')});
      final c = GuardedHttpClient(null, loopback(a.server.port));
      addTearDown(c.close);
      final r = await c.get(Uri.parse('http://127.0.0.1:${a.server.port}/start'));
      expect(r.body, 'vless://final');
      expect(a.hits, ['GET /start', 'GET /next', 'GET /final']);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('наш адрес, POST с ключом в теле: 302 — ответ как есть, второй сервер ничего не получил', () async {
      final b = await serve({'/final': _ok('evil')});
      final a = await serve({'/start': _to('http://127.0.0.1:${b.server.port}/final')});
      final c = GuardedHttpClient(null, loopback(a.server.port));
      addTearDown(c.close);
      final r = await c.post(Uri.parse('http://127.0.0.1:${a.server.port}/start'), body: jsonEncode({'sub_token': _sub}));
      expect(r.statusCode, 302);
      expect(a.bodies.single, contains(_token));
      expect(b.hits, isEmpty);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('чужой адрес (как GitHub → objects.githubusercontent.com): настоящий клиент идёт за перенаправлением, как раньше', () async {
      final b = await serve({'/final': _ok('payload')});
      final a = await serve({'/start': _to('http://127.0.0.1:${b.server.port}/final')});
      final c = GuardedHttpClient(); // правила боевые: 127.0.0.1 — чужой
      addTearDown(c.close);
      final r = await c.get(Uri.parse('http://127.0.0.1:${a.server.port}/start'));
      expect(r.body, 'payload');
      expect(b.hits, ['GET /final']);
    }, timeout: const Timeout(Duration(seconds: 20)));
  });

  group('три службы на нашем сервере', () {
    test('пробный период: /api/trial/link на чужой адрес — false без исключения, прежний hw_id остаётся, чужой не опрошен', () async {
      SharedPreferences.setMockInitialValues({'pixellnet.install_id': '3f2b8a52-6c1d-4e0f-9a77-5b1d2c3e4f60'});
      TrialService.debugHwIdHash = () async => 'a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90';
      addTearDown(() => TrialService.debugHwIdHash = null);
      final seen = _Seen();
      final ok = await http.runWithClient(
        () => TrialService.instance.linkMigratedDevice(subUrl: _sub),
        () => _server(seen, {'$_api/link': _to('https://evil.example.org/x', 307), 'https://evil.example.org/x': _ok()}),
      );
      expect(ok, isFalse);
      expect(seen.urls, ['$_api/link'], reason: 'ключ в теле, на чужой адрес ничего не ушло');
    });

    test('пробный период: статус с перенаправлением на чужой адрес — null, чужой не опрошен', () async {
      SharedPreferences.setMockInitialValues({'pixellnet.install_id': '3f2b8a52-6c1d-4e0f-9a77-5b1d2c3e4f60'});
      TrialService.debugHwIdHash = () async => 'a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90';
      addTearDown(() => TrialService.debugHwIdHash = null);
      final seen = _Seen();
      final status = await http.runWithClient(
        () => TrialService.instance.checkStatus(),
        () => MockClient((req) async {
          seen.requests.add(req);
          return req.url.host == 'pixellnet.com' ? http.Response('', 302, headers: {'location': 'https://evil.example.org/x'}) : http.Response('{"active":true}', 200);
        }),
      );
      expect(status, isNull);
      expect(seen.requests.map((r) => r.url.host).toSet(), {'pixellnet.com'});
    });

    test('рефералы: ссылка подписки в адресе, перенаправление на чужой адрес — нет профиля, чужой не опрошен', () async {
      SharedPreferences.setMockInitialValues({'pixellnet.trial.subscription_url': _sub});
      final seen = _Seen();
      final profile = await http.runWithClient(
        () => ReferralApiService.instance.fetchMyProfile(useCache: false),
        () => MockClient((req) async {
          seen.requests.add(req);
          return req.url.host == 'pixellnet.com' ? http.Response('', 302, headers: {'location': 'https://evil.example.org/x?u=${req.url.query}'}) : http.Response('{}', 200);
        }),
      );
      expect(profile, isNull);
      expect(seen.requests.map((r) => r.url.host).toSet().difference({'pixellnet.com'}), isEmpty, reason: 'чужой адрес не опрошен');
    });

    test('продление: перенаправление на чужой адрес — «недоступно», тело с ключом чужому не уходит; свой клиент из теста тоже под правилом', () async {
      SharedPreferences.setMockInitialValues({});
      final p = await SharedPreferences.getInstance();
      final seen = _Seen();
      final s = ProlongService(
        client: MockClient((req) async {
          seen.requests.add(req);
          return http.Response('', 303, headers: {'location': 'https://evil.example.org/x'});
        }),
      );
      final out = await s.request(prefs: p, subUrl: _sub, installId: 'inst-1', appVersion: '0.1.107', os: 'android', lang: 'ru', userAgent: 'Pixellnet/test');
      expect(out, ProlongOutcome.unavailable);
      expect(seen.urls, ['https://download.pixellnet.com/api/prolong']);
    });

    test('источники: пробный период, продление, рефералы не зовут http.get / http.post напрямую', () {
      for (final path in ['lib/features/trial/trial_service.dart', 'lib/features/prolong/prolong_service.dart', 'lib/features/share/data/referral_api_service.dart']) {
        final code = File(path).readAsLinesSync().where((l) => !l.trimLeft().startsWith('//')).join('\n');
        expect(RegExp(r'\bhttp\s*\.(get|post|put|delete|head|patch)\(').hasMatch(code), isFalse, reason: path);
        expect(RegExp(r'\bhttp\s*\n\s*\.(get|post)\(').hasMatch(code), isFalse, reason: path);
        expect(RegExp(r'http\.Client\(\)').hasMatch(code), isFalse, reason: '$path: свой клиент без правил');
        expect(code, contains('guarded'), reason: path);
      }
    });
  });
}
