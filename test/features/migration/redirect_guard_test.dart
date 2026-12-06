// T-027, шаг 4, R-6 (ревью безопасности): перенесённая подписка не должна уйти перенаправлением на чужой адрес.
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/migration/migration_policy.dart';
import 'package:hiddify/features/migration/redirect_guard.dart';

const _ours = 'https://pixellnet.com/sub/AbCdEf0123456789';

/// Подставной сервер: адрес → (код, Location). Запросы запоминаются.
class _Net {
  _Net(this.table);

  final Map<String, ({int status, String? location})> table;
  final List<String> asked = [];

  Future<({int status, String? location})> probe(Uri url) async {
    asked.add(url.toString());
    final r = table[url.toString()];
    if (r == null) throw StateError('нет ответа');
    return r;
  }
}

void main() {
  test('перенаправлений нет — адрес наш, пробуем один раз', () async {
    final net = _Net({_ours: (status: 200, location: null)});
    expect(await RedirectGuard(net.probe).staysOnOurHosts(_ours), isTrue);
    expect(net.asked, [_ours]);
  });

  test('перенаправление на чужой адрес — нельзя', () async {
    final net = _Net({_ours: (status: 302, location: 'https://evil.example.org/x')});
    expect(await RedirectGuard(net.probe).staysOnOurHosts(_ours), isFalse);
  });

  test('перенаправление на наш адрес (другое имя из списка, относительный путь) — можно', () async {
    final net = _Net({
      _ours: (status: 301, location: 'https://download.pixellnet.com/sub/AbCdEf0123456789'),
      'https://download.pixellnet.com/sub/AbCdEf0123456789': (status: 302, location: '/sub/final'),
      'https://download.pixellnet.com/sub/final': (status: 200, location: null),
    });
    expect(await RedirectGuard(net.probe).staysOnOurHosts(_ours), isTrue);
    expect(net.asked, hasLength(3));
  });

  test('цепочка «наш → наш → чужой» — нельзя (проверяется каждый шаг, а не только первый)', () async {
    final net = _Net({
      _ours: (status: 302, location: 'https://pixell.ru/a'),
      'https://pixell.ru/a': (status: 307, location: 'https://evil.example.org/b'),
    });
    expect(await RedirectGuard(net.probe).staysOnOurHosts(_ours), isFalse);
  });

  test('на http, на похожий хост, на порт не 443, на адрес с user:pass@ — нельзя', () async {
    for (final bad in [
      'http://pixellnet.com/x',
      'https://pixellnet.com.evil.io/x',
      'https://pixellnet.com:8443/x',
      'https://pixellnet.com@evil.io/x',
      'https://127.0.0.1/x',
      '//evil.example.org/x',
    ]) {
      final net = _Net({_ours: (status: 302, location: bad)});
      expect(await RedirectGuard(net.probe).staysOnOurHosts(_ours), isFalse, reason: bad);
    }
  });

  test('перенаправление без адреса назначения, слишком длинная цепочка, кольцо — нельзя', () async {
    expect(await RedirectGuard(_Net({_ours: (status: 302, location: null)}).probe).staysOnOurHosts(_ours), isFalse);
    expect(await RedirectGuard(_Net({_ours: (status: 302, location: '')}).probe).staysOnOurHosts(_ours), isFalse);
    // кольцо: всегда на самих себя — упираемся в предел переходов
    final loop = _Net({_ours: (status: 302, location: _ours)});
    expect(await RedirectGuard(loop.probe, maxHops: 3).staysOnOurHosts(_ours), isFalse);
    expect(loop.asked, hasLength(4), reason: 'первый запрос + 3 перехода');
  });

  test('не 3xx (200, 404, 500) — перенаправления нет: решает сама загрузка', () async {
    for (final status in [200, 204, 401, 404, 500]) {
      final net = _Net({_ours: (status: status, location: null)});
      expect(await RedirectGuard(net.probe).staysOnOurHosts(_ours), isTrue, reason: '$status');
    }
  });

  test('проверить не удалось (сеть) — «неизвестно», не «нельзя»: загрузка упадёт тем же сбоем и ссылка останется в очереди', () async {
    final net = _Net({});
    expect(await RedirectGuard(net.probe).staysOnOurHosts(_ours), isNull);
  });

  test('глубина JSON: настоящий пакет — 3 уровня; скобки в строках не считаются', () {
    expect(MigrationPolicy.jsonDepth('{"per_app":{"include":["a"]}}'), 3);
    expect(MigrationPolicy.jsonDepth('{"a":"[[[[{{{{"}'), 1);
    expect(MigrationPolicy.jsonDepth(r'{"a":"\"[[[["}'), 1);
    expect(MigrationPolicy.jsonDepth('[' * 9), 9);
    expect(MigrationPolicy.jsonDepth(''), 0);
    expect(MigrationPolicy.maxJsonDepth, 8);
  });

  test('значения настроек: таблица допустимого', () {
    bool ok(String k, Object v) => MigrationPolicy.acceptPrefValue(k, v);
    expect(ok('region', 'ru'), isTrue);
    expect(ok('region', 'xx'), isFalse);
    expect(ok('service-mode', 'vpn'), isTrue);
    expect(ok('service-mode', 'proxy'), isFalse);
    expect(ok('service-mode', 'system-proxy'), isFalse);
    expect(ok('update_mode', 0), isTrue);
    expect(ok('update_mode', 3), isFalse);
    expect(ok('update_mode', '1'), isFalse);
    expect(ok('update_check_hour', 24), isTrue);
    expect(ok('update_check_hour', 25), isFalse);
    expect(ok('profile_refresh_hour', -1), isFalse);
    expect(ok('pixellnet.trial.subscription_url', 'https://pixellnet.com/sub/a'), isTrue);
    expect(ok('pixellnet.trial.subscription_url', 'https://evil.io/sub/a'), isFalse);
    expect(ok('pixellnet.trial.expired', true), isTrue);
    expect(ok('pixellnet.referral.bonus_days', 100001), isFalse);
    expect(ok('debug_mode', true), isFalse, reason: 'незнакомый ключ — нет');
    expect(ok('pixellnet.install_id', 'x'), isFalse);
  });
}
