// T-027, шаг 4, R-6: правки R-6 (общий клиент `DioHttpClient` и `GuardedHttpClient` для пробного периода, продления, рефералов) не задевают обновлятор.
//
// Обновлятор качает файл через `package:http` (`http.Client`, переходы по 3xx выполняет сам, до 5). GitHub отвечает на
// `releases/download/...` перенаправлением на `objects.githubusercontent.com` — чужой адрес, и он обязан остаться
// доступным. Правила R-6 («с нашего адреса — только на наши») действуют лишь в этих двух клиентах. Если обновлятор или запросы
// ниже переведут на клиент с правилами, тест упадёт: сначала нужно решить, что делать с цепочками GitHub, а не менять молча.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _src(String path) => File(path).readAsStringSync();

void main() {
  // Пробный период, продление и рефералы с 07.12 идут через `GuardedHttpClient` (те же правила для нашего адреса):
  // `test/core/http_client/guarded_http_client_test.dart`. Здесь — то, что остаётся на чистом `package:http`.
  const apart = [
    'lib/features/updater/updater_service.dart',
    'lib/features/diagnostics/diagnostics_service.dart',
  ];

  test('обновлятор и диагностика идут через package:http, не через общий клиент подписок и не через клиент с правилами', () {
    for (final path in apart) {
      final text = _src(path);
      expect(text, contains("import 'package:http/http.dart' as http;"), reason: path);
      for (final marker in ['DioHttpClient', 'dio_http_client.dart', 'httpClientProvider', 'redirect_rules.dart', 'GuardedHttpClient', 'guarded_http_client']) {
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
