// T-027, шаг 4, R-6 (ревью безопасности): правила перенаправлений общего клиента — наши адреса, каждый переход, причина отказа,
// отсутствие ссылки в исключении. Сети нет: проверяется чистая логика (`RedirectRules`, `OwnHosts`).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/analytics/analytics_filter.dart' as analytics;
import 'package:hiddify/core/http_client/redirect_rules.dart';
import 'package:hiddify/features/migration/migration_policy.dart';
import 'package:hiddify/features/profile/data/profile_parser.dart';
import 'package:hiddify/utils/sentry_utils.dart' as sentry;

const _rules = RedirectRules();
final _from = Uri.parse('https://pixellnet.com/sub/SECRETTOKEN0123456789');

/// Что вышло из [RedirectRules.next]: адрес или причина отказа.
Object _step(String? location, {Uri? from, int hop = 0, int status = 302}) {
  try {
    return _rules.next(from ?? _from, location, hop: hop, status: status);
  } on RedirectBlockedException catch (e) {
    return e.reason;
  }
}

void main() {
  group('наши адреса: проверяется только то, что наше', () {
    test('все пять имён и регистр', () {
      for (final h in ['pixellnet.com', 'www.pixellnet.com', 'download.pixellnet.com', 'pixell.ru', 'ms12.ru', 'PixellNet.COM']) {
        expect(_rules.guards(Uri.parse('https://$h/sub/x')), isTrue, reason: h);
      }
      expect(OwnHosts.all, hasLength(5), reason: 'новое имя — осознанная правка списка и теста');
    });

    test('чужие и похожие имена не наши (GitHub, «мой IP», поддомен «на глаз», пустой хост)', () {
      for (final u in [
        'https://github.com/x/releases/download/v1/a.apk',
        'https://objects.githubusercontent.com/x',
        'https://api.ip.sb/geoip/',
        'https://raw.githubusercontent.com/hiddify/Android-GFW-Apps/refs/heads/master/x',
        'https://pixellnet.com.evil.io/sub/x',
        'https://evil-pixellnet.com/sub/x',
        'https://evilpixellnet.com/',
        'https://sub.pixellnet.com/sub/x',
        'https://pixellnet.com@evil.io/sub/x',
        'https://127.0.0.1/sub/x',
        'https://pixellnet.com./sub/x',
        '/sub/x',
      ]) {
        expect(_rules.guards(Uri.parse(u)), isFalse, reason: u);
      }
    });

    test('список перенаправлений не уже списка ссылок переноса и зеркал подписки (иначе наша же ссылка заблокировала бы себя)', () {
      expect(OwnHosts.all.containsAll(MigrationPolicy.ownHosts), isTrue);
      final mirror = Uri.parse(ProfileParser.subscriptionMirrorUrl('https://pixellnet.com/sub/x')!);
      expect(OwnHosts.all, contains(mirror.host), reason: 'зеркало подписки (download.pixellnet.com)');
      expect(OwnHosts.all, contains('www.pixellnet.com'), reason: '_kSubOriginHosts');
    });

    test('запасные зеркала подписок из ProfileNotifier._mirrorHosts все в списке', () {
      final src = File('lib/features/profile/notifier/profile_notifier.dart').readAsStringSync();
      final m = RegExp(r'_mirrorHosts\s*=\s*\[([^\]]*)\]').firstMatch(src);
      expect(m, isNotNull, reason: 'список _mirrorHosts переименован — поправьте тест');
      final names = RegExp("'([^']+)'").allMatches(m!.group(1)!).map((x) => x.group(1)!).toList();
      expect(names, isNotEmpty);
      for (final n in names) {
        expect(OwnHosts.all, contains(n), reason: 'зеркало $n есть в _mirrorHosts, но нет в OwnHosts.all');
      }
    });
  });

  group('переход разрешён — только на наш адрес, https, 443', () {
    test('полный адрес другого нашего имени', () {
      expect(_step('https://download.pixellnet.com/sub/SECRETTOKEN0123456789'), Uri.parse('https://download.pixellnet.com/sub/SECRETTOKEN0123456789'));
      expect(_step('https://pixell.ru/a?x=1#f'), Uri.parse('https://pixell.ru/a?x=1#f'));
      expect(_step('https://ms12.ru/sub/x'), Uri.parse('https://ms12.ru/sub/x'));
    });

    test('относительные пути и «//наше-имя/…»', () {
      expect(_step('/sub/final'), Uri.parse('https://pixellnet.com/sub/final'));
      expect(_step('final?x=1'), Uri.parse('https://pixellnet.com/sub/final?x=1'));
      expect(_step('//pixell.ru/x'), Uri.parse('https://pixell.ru/x'));
    });

    test('порт 443 назван явно, имя в другом регистре', () {
      expect(_step('https://pixellnet.com:443/x'), isA<Uri>());
      expect(_step('HTTPS://PIXELLNET.COM/x'), isA<Uri>());
    });

    test('перенаправления — 301, 302, 303, 307, 308 (как у HttpClient); остальные коды — нет', () {
      for (final s in [301, 302, 303, 307, 308]) {
        expect(RedirectRules.isRedirect(s), isTrue, reason: '$s');
      }
      for (final s in [200, 204, 300, 304, 305, 306, 400, 404, 500]) {
        expect(RedirectRules.isRedirect(s), isFalse, reason: '$s');
      }
    });
  });

  group('переход запрещён — с причиной', () {
    test('чужой хост (в том числе похожий, IP, localhost, поддомен «на глаз»)', () {
      for (final l in [
        'https://evil.example.org/collect',
        'https://pixellnet.com.evil.io/x',
        'https://evil-pixellnet.com/x',
        'https://sub.pixellnet.com/x',
        'https://objects.githubusercontent.com/x',
        'https://127.0.0.1/x',
        'https://localhost/x',
        'https://192.168.0.1/x',
        'https://[::1]/x',
        '//evil.example.org/x',
        'https:///x',
      ]) {
        expect(_step(l), RedirectBlockReason.foreignHost, reason: l);
      }
    });

    test('не https: http, ftp, javascript, возврат с https на http', () {
      for (final l in ['http://pixellnet.com/x', 'ftp://pixellnet.com/x', 'javascript:alert(1)', 'file:///etc/passwd', 'data:text/plain,x']) {
        expect(_step(l), RedirectBlockReason.wrongScheme, reason: l);
      }
      // относительный путь от http-адреса остаётся http
      expect(_step('/x', from: Uri.parse('http://pixellnet.com/sub/x')), RedirectBlockReason.wrongScheme);
    });

    test('порт не 443', () {
      for (final l in ['https://pixellnet.com:8443/x', 'https://pixellnet.com:80/x', 'https://pixellnet.com:444/x', 'https://pixellnet.com:65535/x']) {
        expect(_step(l), RedirectBlockReason.wrongPort, reason: l);
      }
    });

    test('user:pass@ в адресе назначения (и «наше имя» в логине)', () {
      expect(_step('https://user:pass@pixellnet.com/x'), RedirectBlockReason.userInfo);
      expect(_step('https://pixellnet.com@evil.io/x'), RedirectBlockReason.userInfo);
      expect(_step('https://u@pixellnet.com/x'), RedirectBlockReason.userInfo);
    });

    test('нет адреса назначения, пустой, с пробелами и управляющими знаками, не ASCII, не разбирается', () {
      expect(_step(null), RedirectBlockReason.noLocation);
      expect(_step(''), RedirectBlockReason.noLocation);
      expect(_step('   '), RedirectBlockReason.noLocation);
      for (final l in ['https://pixellnet.com/a b', 'https://pixellnet.com/a\r\nX-Evil: 1', 'https://pixellnet.com/\u0000', 'https://pixellnet.com/ключ', 'https://[bad/x']) {
        expect(_step(l), RedirectBlockReason.badLocation, reason: l);
      }
    });

    test('цепочка длиннее трёх переходов — отказ; три перехода ещё можно', () {
      expect(_step('/a'), isA<Uri>());
      expect(_step('/a', hop: 2), isA<Uri>(), reason: 'третье перенаправление подряд пропускается');
      expect(_step('/a', hop: 3), RedirectBlockReason.tooManyHops, reason: 'четвёртое — нет');
      expect(_step('https://evil.example.org/', hop: 3), RedirectBlockReason.tooManyHops);
    });
  });

  group('настоящие перенаправления наших серверов (замер 07.12.2026, curl -I, токен-пустышка) правила пропускают', () {
    test('подписка без User-Agent приложения: исходный адрес → «/sing-box»; зеркало → исходный адрес', () {
      // pixellnet.com/sub/<токен> → 302 https://pixellnet.com/sub/<токен>/sing-box
      expect(
        _rules.next(Uri.parse('https://pixellnet.com/sub/TOKEN'), 'https://pixellnet.com/sub/TOKEN/sing-box', hop: 0, status: 302),
        Uri.parse('https://pixellnet.com/sub/TOKEN/sing-box'),
      );
      // download.pixellnet.com/sub/<токен> → 302 https://pixellnet.com/sub/<токен>/sing-box
      expect(
        _rules.next(Uri.parse('https://download.pixellnet.com/sub/TOKEN'), 'https://pixellnet.com/sub/TOKEN/sing-box', hop: 0, status: 302),
        Uri.parse('https://pixellnet.com/sub/TOKEN/sing-box'),
      );
    });

    test('latest.apk: сайт → сайт → зеркало (три шага, все наши)', () {
      final a = _rules.next(Uri.parse('https://pixellnet.com/latest.apk'), 'https://pixellnet.com/download/pixellnet-latest-arm64.apk', hop: 0, status: 302);
      final b = _rules.next(a, 'https://download.pixellnet.com/download/pixellnet-latest-arm64.apk', hop: 1, status: 302);
      expect(b.host, 'download.pixellnet.com');
    });
  });

  group('исключение не несёт ссылку', () {
    test('ни адреса запроса, ни адреса назначения, ни их частей — только причина, номер перехода, код', () {
      for (final l in [
        'https://evil.example.org/collect?u=https://pixellnet.com/sub/SECRETTOKEN0123456789',
        'https://SECRETTOKEN0123456789.evil.example.org/x',
        'https://pixellnet.com:8443/sub/SECRETTOKEN0123456789',
        'https://user:SECRETTOKEN0123456789@pixellnet.com/x',
      ]) {
        late RedirectBlockedException got;
        try {
          _rules.next(_from, l, hop: 1, status: 307);
          fail('должно быть запрещено: $l');
        } on RedirectBlockedException catch (e) {
          got = e;
        }
        for (final text in [got.toString(), got.message]) {
          expect(text, isNot(contains('SECRETTOKEN')), reason: l);
          expect(text, isNot(contains('evil')), reason: l);
          expect(text, isNot(contains('pixellnet')), reason: l);
          expect(text, isNot(contains('http')), reason: l);
        }
        expect(got.uri, isNull);
        expect(got.hop, 2);
        expect(got.status, 307);
      }
    });

    test('это сетевая ошибка: отчёты о сбоях её не отправляют (как остальные HttpException)', () {
      const e = RedirectBlockedException(RedirectBlockReason.foreignHost, hop: 1, status: 302);
      expect(e, isA<HttpException>());
      expect(analytics.canSendEvent(e), isFalse);
      expect(sentry.canSendEvent(e), isFalse);
    });
  });

  group('R-6, вторая половина: проверка сертификата не отключена', () {
    test('в lib нет badCertificateCallback, HttpOverrides и подобного (общий клиент проверяет сертификат как обычно)', () {
      final offenders = <String>[];
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
        if (!f.path.endsWith('.dart') || f.path.contains('${Platform.pathSeparator}gen${Platform.pathSeparator}')) continue;
        final text = f.readAsStringSync();
        if (RegExp('badCertificateCallback|validateCertificate|allowInvalidCertificates|HttpOverrides').hasMatch(text)) {
          offenders.add(f.path);
        }
      }
      expect(offenders, isEmpty);
    });
  });
}
