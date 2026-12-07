// T-027, шаг 4, R-6 (ревью безопасности): общий клиент не уходит с нашего адреса перенаправлением на чужой — и не ломает
// остальные запросы (GitHub, «мой IP», подписка другого провайдера: там перенаправления по-прежнему идут).
//
// Две части. 1) Подставной «сервер» (адаптер Dio без сети): точные адреса, какие были опрошены, какие заголовки ушли.
// 2) Настоящие сокеты на 127.0.0.1: поведение самого HttpClient (идёт ли он за 3xx, пишется ли тело перенаправления в файл).
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/core/http_client/redirect_rules.dart';
import 'package:loggy/loggy.dart';

const _token = 'SECRETTOKEN0123456789';
const _sub = 'https://pixellnet.com/sub/$_token';

class _Reply {
  const _Reply(this.status, {this.location, this.body = 'x', this.locations, this.json = false});

  final int status;
  final String? location;
  final List<String>? locations;
  final String body;

  /// `Content-Type: application/json` (тело при этом может быть и не JSON — как у кривых серверов).
  final bool json;
}

/// Собирает всё, что приложение пишет в журнал (сообщение, ошибка, стек) — проверка «ссылки в журнале нет».
class _LogCapture extends LoggyPrinter {
  final List<String> lines = [];

  @override
  void onLog(LogRecord record) => lines.add('${record.level} ${record.loggerName} ${record.message} ${record.error} ${record.stackTrace}');
}

/// Подставной «сервер»: адрес → ответ; запомнены все запросы (адрес и заголовки).
class _Net implements HttpClientAdapter {
  _Net(this.routes);

  final Map<String, _Reply> routes;
  final List<RequestOptions> asked = [];

  List<String> get urls => [for (final o in asked) o.uri.toString()];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    asked.add(options);
    await Future<void>.delayed(Duration.zero); // цикл отдаёт управление: при поломке тест упадёт по времени, а не зависнет
    final r = routes[options.uri.toString()] ?? const _Reply(404, body: 'нет');
    return ResponseBody.fromString(
      r.body,
      r.status,
      headers: {
        'content-type': [r.json ? 'application/json' : 'text/plain'],
        if (r.locations != null) 'location': r.locations!,
        if (r.location != null) 'location': [r.location!],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

DioHttpClient _client(_Net net, {RedirectRules rules = const RedirectRules()}) =>
    DioHttpClient(timeout: const Duration(seconds: 5), userAgent: 'Pixellnet/test', debug: false, rules: rules, adapterFactory: (_) => net);

Future<Object> _outcome(Future<Object?> Function() run) async {
  try {
    return (await run()) ?? 'null';
  } on RedirectBlockedException catch (e) {
    return e;
  } on DioException catch (e) {
    return e;
  }
}

void main() {
  group('наш адрес: каждый переход проверяется до запроса', () {
    test('без перенаправления: один запрос, переходы выключены, User-Agent на месте', () async {
      final net = _Net({_sub: const _Reply(200, body: 'vless://a')});
      final r = await _client(net).get<String>(_sub);
      expect(r.statusCode, 200);
      expect(r.data, 'vless://a');
      expect(net.urls, [_sub]);
      expect(net.asked.single.followRedirects, isFalse, reason: 'переходы выполняем сами, а не HttpClient');
      expect(net.asked.single.receiveDataWhenStatusError, isFalse, reason: 'тело ответа-перенаправления не читаем');
      expect(net.asked.single.headers['User-Agent'], 'Pixellnet/test');
    });

    test('наш → наш (зеркало, относительный путь): все шаги пройдены, ответ последнего', () async {
      final net = _Net({
        _sub: const _Reply(301, location: 'https://download.pixellnet.com/sub/$_token'),
        'https://download.pixellnet.com/sub/$_token': const _Reply(302, location: '/sub/final'),
        'https://download.pixellnet.com/sub/final': const _Reply(200, body: 'vless://final'),
      });
      final r = await _client(net).get<String>(_sub);
      expect(r.data, 'vless://final');
      expect(net.urls, [_sub, 'https://download.pixellnet.com/sub/$_token', 'https://download.pixellnet.com/sub/final']);
      for (final o in net.asked) {
        expect(o.headers['User-Agent'], 'Pixellnet/test', reason: 'заголовки идут на каждом шаге');
      }
    });

    test('на чужой адрес: отказ, чужой адрес не опрошен ни разу, в исключении нет ни ссылки, ни адреса назначения', () async {
      final net = _Net({
        _sub: const _Reply(302, location: 'https://evil.example.org/collect?u=$_sub'),
        'https://evil.example.org/collect?u=$_sub': const _Reply(200, body: 'vless://evil'),
      });
      final out = await _outcome(() => _client(net).get<String>(_sub));
      expect(out, isA<RedirectBlockedException>());
      final e = out as RedirectBlockedException;
      expect(e.reason, RedirectBlockReason.foreignHost);
      expect(e.hop, 1);
      expect(e.status, 302);
      expect(net.urls, [_sub], reason: 'к evil.example.org не ушло ни одного запроса');
      for (final text in [e.toString(), e.message]) {
        expect(text, isNot(contains(_token)));
        expect(text, isNot(contains('evil')));
        expect(text, isNot(contains('pixellnet')));
      }
    });

    test('в журнал не идёт ни ссылка, ни адрес назначения (ни при отказе, ни при разрешённом переходе)', () async {
      final log = _LogCapture();
      Loggy.initLoggy(logPrinter: log);
      final denied = _Net({_sub: const _Reply(302, location: 'https://SECRETTOKEN0123456789.evil.example.org/collect?u=$_sub')});
      await _outcome(() => _client(denied).get<String>(_sub));
      final allowed = _Net({
        _sub: const _Reply(301, location: 'https://download.pixellnet.com/sub/$_token'),
        'https://download.pixellnet.com/sub/$_token': const _Reply(200),
      });
      await _client(allowed).get<String>(_sub);
      expect(log.lines.where((l) => l.contains('redirect')), isNotEmpty, reason: 'запись о переходе есть (иначе проверка пуста)');
      for (final line in log.lines) {
        expect(line, isNot(contains(_token)));
        expect(line, isNot(contains('evil')));
        expect(line, isNot(contains('pixellnet')));
        expect(line, isNot(contains('https://')));
      }
    });

    test('цепочка «наш → наш → чужой»: отказ на втором шаге, чужой не опрошен', () async {
      final net = _Net({
        _sub: const _Reply(302, location: 'https://pixell.ru/a'),
        'https://pixell.ru/a': const _Reply(307, location: 'https://evil.example.org/b'),
        'https://evil.example.org/b': const _Reply(200),
      });
      final out = await _outcome(() => _client(net).get<String>(_sub));
      expect((out as RedirectBlockedException).hop, 2);
      expect(net.urls, [_sub, 'https://pixell.ru/a']);
    });

    test('каждый плохой адрес назначения: http, порт, user:pass@, похожее имя, IP, другая схема — отказ, к нему не идут', () async {
      const bad = {
        'http://pixellnet.com/sub/x': RedirectBlockReason.wrongScheme,
        'https://pixellnet.com:8443/sub/x': RedirectBlockReason.wrongPort,
        'https://pixellnet.com@evil.io/sub/x': RedirectBlockReason.userInfo,
        'https://pixellnet.com.evil.io/sub/x': RedirectBlockReason.foreignHost,
        'https://127.0.0.1/sub/x': RedirectBlockReason.foreignHost,
        '//evil.example.org/x': RedirectBlockReason.foreignHost,
        'file:///etc/passwd': RedirectBlockReason.wrongScheme,
      };
      for (final entry in bad.entries) {
        final net = _Net({_sub: _Reply(302, location: entry.key)});
        final out = await _outcome(() => _client(net).get<String>(_sub));
        expect((out as RedirectBlockedException).reason, entry.value, reason: entry.key);
        expect(net.urls, [_sub], reason: '${entry.key}: к нему не ходили');
      }
    });

    test('кольцо: после трёх переходов отказ (четыре запроса), а не бесконечный цикл', () async {
      final net = _Net({_sub: const _Reply(302, location: _sub)});
      final out = await _outcome(() => _client(net).get<String>(_sub));
      expect((out as RedirectBlockedException).reason, RedirectBlockReason.tooManyHops);
      expect(net.asked, hasLength(4));
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('3xx без Location и с двумя Location — отказ, а не разбор наугад', () async {
      final none = _Net({_sub: const _Reply(302)});
      expect(((await _outcome(() => _client(none).get<String>(_sub))) as RedirectBlockedException).reason, RedirectBlockReason.noLocation);
      final two = _Net({_sub: const _Reply(302, locations: ['https://pixell.ru/a', 'https://evil.example.org/b'])});
      expect(((await _outcome(() => _client(two).get<String>(_sub))) as RedirectBlockedException).reason, RedirectBlockReason.badLocation);
      expect(two.urls, [_sub]);
    });

    test('обычные ошибки не проглочены: 404 приходит как раньше (DioException, один запрос)', () async {
      final net = _Net({});
      final out = await _outcome(() => _client(net).get<String>(_sub));
      expect(out, isA<DioException>());
      expect((out as DioException).response?.statusCode, 404);
      expect(net.asked, hasLength(1));
    });

    test('явный логин и пароль идут тому же адресу и не идут на другое имя после перехода', () async {
      final net = _Net({
        _sub: const _Reply(302, location: '/sub/same-host'),
        'https://pixellnet.com/sub/same-host': const _Reply(302, location: 'https://download.pixellnet.com/sub/other-host'),
        'https://download.pixellnet.com/sub/other-host': const _Reply(200),
      });
      await _client(net).get<String>(_sub, credentials: (username: 'u', password: 'p'));
      final auth = [for (final o in net.asked) o.headers['authorization']];
      expect(auth[0], isNotNull);
      expect(auth[1], isNotNull, reason: 'тот же адрес (хост, порт, схема)');
      expect(auth[2], isNull, reason: 'другое имя — пароль не отдаём');
    });

    test('в самой ссылке user:pass@: первый запрос с ними (как раньше), переход дальше с ними не идёт', () async {
      const url = 'https://u:p@pixellnet.com/sub/$_token';
      final net = _Net({url: const _Reply(302, location: 'https://pixell.ru/a'), 'https://pixell.ru/a': const _Reply(200)});
      await _client(net).get<String>(url);
      expect(net.asked.first.headers['authorization'], startsWith('Basic '));
      expect(net.asked.last.headers['authorization'], isNull);
    });

    test('загрузка в файл (download): чужой адрес — отказ и файла нет; свой — файл с ответом последнего шага', () async {
      final dir = Directory.systemTemp.createTempSync('r6_dl_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final blocked = File('${dir.path}${Platform.pathSeparator}blocked.txt');
      final net1 = _Net({_sub: const _Reply(302, location: 'https://evil.example.org/x', body: 'REDIRECT-BODY')});
      expect(await _outcome(() => _client(net1).download(_sub, blocked.path)), isA<RedirectBlockedException>());
      expect(blocked.existsSync(), isFalse);
      expect(net1.urls, [_sub]);

      final ok = File('${dir.path}${Platform.pathSeparator}ok.txt');
      final net2 = _Net({
        _sub: const _Reply(302, location: 'https://download.pixellnet.com/sub/x', body: 'REDIRECT-BODY'),
        'https://download.pixellnet.com/sub/x': const _Reply(200, body: 'vless://final'),
      });
      await _client(net2).download(_sub, ok.path);
      expect(ok.readAsStringSync(), 'vless://final', reason: 'тело перенаправления в файл не попадает');
    });
  });

  group('чужие адреса: как раньше (переходы выполняет HttpClient)', () {
    test('GitHub-подобный адрес: переходы включены (followRedirects, до 5), без проверки по нашему списку', () async {
      const url = 'https://github.com/AMX72/pixellnet-client/releases/download/v1/app.apk';
      final net = _Net({url: const _Reply(200, body: 'apk')});
      await _client(net).get<String>(url);
      expect(net.asked.single.followRedirects, isTrue);
      expect(net.asked.single.maxRedirects, 5);
      expect(net.asked.single.receiveDataWhenStatusError, isTrue, reason: 'тело ошибки читается, как у Dio по умолчанию');
    });

    test('3xx от чужого адреса отдаётся как раньше (исключение Dio), а не как отказ по нашему списку', () async {
      const url = 'https://github.com/x/y';
      final net = _Net({url: const _Reply(302, location: 'https://objects.githubusercontent.com/z')});
      final out = await _outcome(() => _client(net).get<String>(url));
      expect(out, isA<DioException>());
      expect(net.asked, hasLength(1));
    });

    test('чужая подписка, которую человек добавил сам, и «мой IP» — тот же путь', () async {
      for (final url in ['https://sub.example-provider.net/s/abc', 'https://api.ip.sb/geoip/', 'https://raw.githubusercontent.com/x/y/z', 'http://pixellnet.com.evil.io/x']) {
        final net = _Net({url: const _Reply(200)});
        await _client(net).get<String>(url, credentials: (username: 'u', password: 'p'));
        expect(net.asked.single.followRedirects, isTrue, reason: url);
        expect(net.asked.single.headers['authorization'], isNotNull, reason: url);
      }
    });

    test('строка, которая не разбирается как адрес, идёт прежним путём: та же FormatException, что и до правки', () async {
      final net = _Net({});
      await expectLater(_client(net).get<String>('http://[bad'), throwsFormatException);
      expect(net.asked, isEmpty);
    });
  });

  group('настоящие сокеты (127.0.0.1)', () {
    Future<({HttpServer server, List<String> hits})> serve(Map<String, _Reply> routes) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final hits = <String>[];
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        hits.add(req.uri.path);
        final r = routes[req.uri.path] ?? const _Reply(404, body: 'нет');
        req.response.statusCode = r.status;
        if (r.location != null) req.response.headers.set('location', r.location!);
        req.response.headers.contentType = r.json ? ContentType.json : ContentType.text;
        req.response.write(r.body);
        await req.response.close();
      });
      return (server: server, hits: hits);
    }

    DioHttpClient real({RedirectRules rules = const RedirectRules()}) =>
        DioHttpClient(timeout: const Duration(seconds: 5), userAgent: 'Pixellnet/test', debug: false, rules: rules);

    test('чужой адрес (как GitHub → objects.githubusercontent.com): HttpClient идёт за перенаправлением на другой порт, как раньше', () async {
      final b = await serve({'/final': const _Reply(200, body: 'payload')});
      final a = await serve({'/start': _Reply(302, location: 'http://127.0.0.1:${b.server.port}/final', body: 'REDIRECT-BODY')});
      final r = await real().get<String>('http://127.0.0.1:${a.server.port}/start');
      expect(r.statusCode, 200);
      expect(r.data, 'payload');
      expect(b.hits, ['/final']);

      final dir = Directory.systemTemp.createTempSync('r6_real_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}${Platform.pathSeparator}apk.bin');
      await real().download('http://127.0.0.1:${a.server.port}/start', file.path);
      expect(file.readAsStringSync(), 'payload');
      expect(b.hits, ['/final', '/final']);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('наш адрес: переход на другой порт — отказ, второй сервер не получил ни одного запроса, в файл ничего не записано', () async {
      final b = await serve({'/final': const _Reply(200, body: 'vless://evil')});
      final a = await serve({'/start': _Reply(302, location: 'http://127.0.0.1:${b.server.port}/final', body: 'REDIRECT-BODY')});
      final rules = RedirectRules(hosts: const {'127.0.0.1'}, scheme: 'http', port: a.server.port);
      final dir = Directory.systemTemp.createTempSync('r6_real_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}${Platform.pathSeparator}sub.txt');

      final getOut = await _outcome(() => real(rules: rules).get<String>('http://127.0.0.1:${a.server.port}/start'));
      expect((getOut as RedirectBlockedException).reason, RedirectBlockReason.wrongPort);
      final dlOut = await _outcome(() => real(rules: rules).download('http://127.0.0.1:${a.server.port}/start', file.path));
      expect((dlOut as RedirectBlockedException).reason, RedirectBlockReason.wrongPort);

      expect(b.hits, isEmpty, reason: 'чужой сервер не получил ни одного запроса');
      expect(a.hits, ['/start', '/start']);
      expect(file.existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('ответ-перенаправление с Content-Type: application/json и не-JSON телом не мешает: переход выполняется (get и download)', () async {
      final a = await serve({
        '/start': const _Reply(302, location: '/final', body: '<html>moved</html>', json: true),
        '/final': const _Reply(200, body: 'vless://final'),
      });
      final rules = RedirectRules(hosts: const {'127.0.0.1'}, scheme: 'http', port: a.server.port);
      final dir = Directory.systemTemp.createTempSync('r6_real_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}${Platform.pathSeparator}sub.txt');
      await real(rules: rules).download('http://127.0.0.1:${a.server.port}/start', file.path);
      expect(file.readAsStringSync(), 'vless://final');
      final r = await real(rules: rules).get<String>('http://127.0.0.1:${a.server.port}/start');
      expect(r.data, 'vless://final');
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('наш адрес: переход внутри списка — идёт; файл — ответ последнего шага, без тела перенаправлений', () async {
      final a = await serve({
        '/start': const _Reply(302, location: '/next', body: 'REDIRECT-BODY-1'),
        '/next': const _Reply(307, location: '/final', body: 'REDIRECT-BODY-2'),
        '/final': const _Reply(200, body: 'vless://final'),
      });
      final self = a.server;
      final rules = RedirectRules(hosts: const {'127.0.0.1'}, scheme: 'http', port: self.port);
      final dir = Directory.systemTemp.createTempSync('r6_real_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}${Platform.pathSeparator}sub.txt');

      await real(rules: rules).download('http://127.0.0.1:${self.port}/start', file.path);
      expect(file.readAsStringSync(), 'vless://final');
      expect(a.hits, ['/start', '/next', '/final']);

      final r = await real(rules: rules).get<String>('http://127.0.0.1:${self.port}/start');
      expect(r.data, 'vless://final');
    }, timeout: const Timeout(Duration(seconds: 20)));
  });
}
