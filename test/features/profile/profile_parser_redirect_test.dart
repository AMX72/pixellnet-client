// T-027, шаг 4, R-6 (ревью безопасности): загрузчик подписок (`ProfileParser`, общий клиент) не следует перенаправлению
// с нашего адреса на чужой — для обычной загрузки и для обновления; зеркало при отказе уступает исходному адресу.
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/core/http_client/redirect_rules.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/profile/data/profile_parser.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:loggy/loggy.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _token = 'SECRETTOKEN0123456789';
const _origin = 'https://pixellnet.com/sub/$_token';
const _mirror = 'https://download.pixellnet.com/sub/$_token';
const _content = 'vless://11111111-1111-1111-1111-111111111111@example.org:443?security=tls#test';

class _Net implements HttpClientAdapter {
  _Net(this.routes);

  /// адрес → (код, Location, тело)
  final Map<String, ({int status, String? location, String body})> routes;
  final List<String> asked = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final url = options.uri.toString();
    asked.add(url);
    final r = routes[url] ?? (status: 404, location: null, body: 'нет');
    return ResponseBody.fromString(
      r.body,
      r.status,
      headers: {
        'content-type': ['text/plain'],
        if (r.location != null) 'location': [r.location!],
        'subscription-userinfo': ['upload=0; download=0; total=0; expire=0'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Future<({ProfileParser parser, _Net net, Directory dir})> _setup(Map<String, ({int status, String? location, String body})> routes) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final net = _Net(routes);
  final client = DioHttpClient(timeout: const Duration(seconds: 5), userAgent: 'Pixellnet/test', debug: false, adapterFactory: (_) => net);
  final parserProvider = Provider<ProfileParser>((ref) => ProfileParser(ref: ref, httpClient: client));
  final c = ProviderContainer(overrides: [sharedPreferencesProvider.overrideWith((ref) async => prefs)]);
  addTearDown(c.dispose);
  await c.read(sharedPreferencesProvider.future);
  final dir = Directory.systemTemp.createTempSync('r6_parser_');
  addTearDown(() => dir.deleteSync(recursive: true));
  return (parser: c.read(parserProvider), net: net, dir: dir);
}

RemoteProfileEntity _profile(String url) => ProfileEntity.remote(id: 'p1', active: true, name: 'p', url: url, lastUpdate: DateTime(2026, 12, 7)) as RemoteProfileEntity;

class _LogCapture extends LoggyPrinter {
  final List<String> lines = [];

  @override
  void onLog(LogRecord record) => lines.add('${record.level} ${record.loggerName} ${record.message} ${record.error} ${record.stackTrace}');
}

({int status, String? location, String body}) _ok() => (status: 200, location: null, body: _content);
({int status, String? location, String body}) _to(String location, [int status = 302]) => (status: status, location: location, body: 'REDIRECT-BODY');

void main() {
  group('подписка на нашем адресе: перенаправление на чужой не выполняется', () {
    test('обновление: «зеркало → чужой» и «исходный → чужой» — ошибка без ссылки, чужой не опрошен, файла нет', () async {
      final s = await _setup({
        _mirror: _to('https://evil.example.org/collect?u=$_origin'),
        _origin: _to('https://evil.example.org/collect?u=$_origin'),
        'https://evil.example.org/collect?u=$_origin': _ok(),
      });
      final tmp = '${s.dir.path}${Platform.pathSeparator}tmp';
      final result = await s.parser.updateRemote(rp: _profile(_origin), tempFilePath: tmp).run();
      expect(result.isLeft(), isTrue);
      final failure = result.fold((l) => l, (_) => null)!;
      expect(failure, isA<ProfileUnexpectedFailure>());
      expect((failure as ProfileUnexpectedFailure).error, isA<RedirectBlockedException>());
      expect(s.net.asked, [_mirror, _origin], reason: 'зеркало, затем исходный адрес; чужой адрес — ни разу');
      expect(File(tmp).existsSync(), isFalse, reason: 'тело ответа чужого или перенаправления на диск не попадает');
      expect(failure.toString(), isNot(contains(_token)), reason: 'ссылки (ключа) нет и в тексте ошибки');
      expect(failure.toString(), isNot(contains('evil')));
    });

    test('в журнал при отказе не попадает ни ссылка, ни адрес назначения', () async {
      final log = _LogCapture();
      Loggy.initLoggy(logPrinter: log);
      final s = await _setup({
        _mirror: _to('https://SECRETTOKEN0123456789.evil.example.org/x'),
        _origin: _to('https://SECRETTOKEN0123456789.evil.example.org/x'),
      });
      await s.parser.updateRemote(rp: _profile(_origin), tempFilePath: '${s.dir.path}${Platform.pathSeparator}tmp').run();
      expect(log.lines.where((l) => l.contains('falling back to the origin')), isNotEmpty, reason: 'запись про зеркало есть (иначе проверка пуста)');
      for (final line in log.lines) {
        expect(line, isNot(contains(_token)));
        expect(line, isNot(contains('evil')));
      }
    });

    test('добавление: то же самое', () async {
      final s = await _setup({_mirror: _to('https://evil.example.org/x'), _origin: _to('https://evil.example.org/x')});
      final tmp = '${s.dir.path}${Platform.pathSeparator}tmp';
      final result = await s.parser.addRemote(id: 'p1', url: _origin, tempFilePath: tmp, userOverride: null).run();
      final failure = result.fold((l) => l, (_) => null);
      expect(failure, isA<ProfileUnexpectedFailure>());
      expect((failure! as ProfileUnexpectedFailure).error, isA<RedirectBlockedException>());
      expect(s.net.asked, [_mirror, _origin]);
    });

    test('зеркало отправило на чужой, исходный адрес отвечает честно: подписка загружена с исходного адреса', () async {
      final s = await _setup({_mirror: _to('https://evil.example.org/x'), _origin: _ok()});
      final tmp = '${s.dir.path}${Platform.pathSeparator}tmp';
      final result = await s.parser.updateRemote(rp: _profile(_origin), tempFilePath: tmp).run();
      expect(result.isRight(), isTrue, reason: result.fold((l) => '$l', (_) => ''));
      expect(s.net.asked, [_mirror, _origin]);
      expect(File(tmp).readAsStringSync(), _content);
    });

    test('перенаправление зеркала на исходный адрес и обратно (оба наши) — работает', () async {
      final s = await _setup({_mirror: _to(_origin, 301), _origin: _ok()});
      final tmp = '${s.dir.path}${Platform.pathSeparator}tmp';
      final result = await s.parser.updateRemote(rp: _profile(_origin), tempFilePath: tmp).run();
      expect(result.isRight(), isTrue, reason: result.fold((l) => '$l', (_) => ''));
      expect(s.net.asked, [_mirror, _origin]);
      expect(File(tmp).readAsStringSync(), _content);
    });

    test('без перенаправлений: прежний путь — зеркало, файл, заголовки подписки', () async {
      final s = await _setup({_mirror: _ok()});
      final tmp = '${s.dir.path}${Platform.pathSeparator}tmp';
      final result = await s.parser.updateRemote(rp: _profile(_origin), tempFilePath: tmp).run();
      expect(result.isRight(), isTrue);
      expect(s.net.asked, [_mirror]);
    });
  });
}
