// T-027, шаг 4, R-6: правка общего клиента (`DioHttpClient`) не задевает обновлятор и запросы к серверу PIXELLNET.
//
// Обновлятор качает файл через `package:http` (`http.Client`, переходы по 3xx выполняет сам, до 5). GitHub отвечает на
// `releases/download/...` перенаправлением на `objects.githubusercontent.com` — чужой адрес, и он обязан остаться
// доступным. Правила R-6 («с нашего адреса — только на наши») действуют лишь в общем клиенте. Если обновлятор или запросы
// ниже переведут на общий клиент, тест упадёт: сначала нужно решить, что делать с цепочками GitHub, а не менять молча.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _src(String path) => File(path).readAsStringSync();

void main() {
  const apart = [
    'lib/features/updater/updater_service.dart',
    'lib/features/trial/trial_service.dart',
    'lib/features/prolong/prolong_service.dart',
    'lib/features/share/data/referral_api_service.dart',
    'lib/features/diagnostics/diagnostics_service.dart',
  ];

  test('обновлятор и запросы к серверу PIXELLNET идут через package:http, не через общий клиент подписок', () {
    for (final path in apart) {
      final text = _src(path);
      expect(text, contains("import 'package:http/http.dart' as http;"), reason: path);
      for (final marker in ['DioHttpClient', 'dio_http_client.dart', 'httpClientProvider', 'redirect_rules.dart']) {
        expect(text, isNot(contains(marker)), reason: '$path: «$marker» — этот файл раньше общего клиента не использовал; перечитайте R-6 перед переводом');
      }
    }
  });

  test('обновлятор по-прежнему идёт за перенаправлениями (в его запросах переходы не выключены)', () {
    final text = _src('lib/features/updater/updater_service.dart');
    expect(text, isNot(contains('followRedirects')), reason: 'GitHub Releases → objects.githubusercontent.com требует переходов');
    expect(text, isNot(contains('maxRedirects')));
  });
}
