import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/diagnostics/diagnostics_service.dart';

/// П-0 (разбор «связь отключается сама», 14.12.2026): записи «кто и когда запускал и останавливал службу связи» Android
/// попадают в диагностику, которую человек отправляет в поддержку. Метод `service_events` отвечает Kotlin
/// (`PlatformSettingsHandler`, ворота — `android/contract-tests`, `ServiceEventWiringTest`).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.hiddify.app/platform');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final service = DiagnosticsService.instance;

  const lines = <String>[
    '2026-12-14T12:19:50+0500 start dart_start pid=1234',
    '2026-12-14T13:49:46+0500 stop revoke pid=1234',
  ];

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  group('serviceEvents', () {
    test('returns the lines the platform answers, in the same order', () async {
      final asked = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        asked.add(call.method);
        return lines;
      });
      expect(await service.serviceEvents(isAndroid: true), lines);
      expect(asked, ['service_events']);
    });

    test('is empty and does not call the platform on any system but Android', () async {
      var called = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        called = true;
        return lines;
      });
      expect(await service.serviceEvents(isAndroid: false), isEmpty);
      expect(called, isFalse);
    });

    test('is empty when the platform answers null or has no such method', () async {
      messenger.setMockMethodCallHandler(channel, (call) async => null);
      expect(await service.serviceEvents(isAndroid: true), isEmpty);
      messenger.setMockMethodCallHandler(channel, null); // MissingPluginException
      expect(await service.serviceEvents(isAndroid: true), isEmpty);
    });

    test('is empty when the platform fails, the diagnostics must not fail with it', () async {
      messenger.setMockMethodCallHandler(channel, (call) async => throw PlatformException(code: 'boom'));
      expect(await service.serviceEvents(isAndroid: true), isEmpty);
    });

    test('turns every element into a string', () async {
      messenger.setMockMethodCallHandler(channel, (call) async => <Object?>['a', 1, null]);
      expect(await service.serviceEvents(isAndroid: true), ['a', '1', 'null']);
    });
  });

  // `collect()` сам тянет плагины устройства и приложения (`device_info_plus`, `package_info_plus`), в тесте его не вызвать, поэтому
  // то, что снимок несёт ключ `service_events`, держит ворота по исходнику (перенос в мост 0.1.106-2: мутация «записи службы
  // не попадают в снимок» пережила обычные тесты).
  group('collect (ворота: читаем исходник как текст)', () {
    final code = File('lib/features/diagnostics/diagnostics_service.dart')
        .readAsStringSync()
        .replaceAll('\r\n', '\n')
        .split('\n')
        .where((l) => !l.trimLeft().startsWith('//'))
        .join('\n');
    final collect = code.substring(code.indexOf('Future<Map<String, dynamic>> collect('), code.indexOf('String formatAsMarkdown('));

    test('снимок спрашивает записи службы и кладёт их под ключом service_events', () {
      expect(collect, contains('final service = await serviceEvents();'));
      expect(collect, contains("if (service.isNotEmpty) 'service_events': service,"));
    });

    test('ключ снимка и ключ, который читает markdown, один и тот же', () {
      expect(code, contains("snapshot['service_events'] as List<dynamic>?"));
    });
  });

  group('formatAsMarkdown', () {
    Map<String, dynamic> snapshot([List<String>? svc]) => {
          'collected_at_utc': '2026-12-14T07:50:00Z',
          'app': {'version': '0.1.107'},
          'device': {'os': 'android'},
          'network': {'skipped': true},
          'events': ['2026-12-14T07:49:00Z vpn.toggle {"from":"connected"}'],
          if (svc != null) 'service_events': svc,
        };

    test('adds a section with the service events, one line per record, after the app events', () {
      final md = service.formatAsMarkdown(snapshot(lines));
      expect(md, contains('## Service events (2)'));
      for (final l in lines) {
        expect(md, contains('$l\n'));
      }
      expect(md.indexOf('## Recent events'), lessThan(md.indexOf('## Service events')));
      expect(md.indexOf('## Service events'), lessThan(md.indexOf(lines.first)));
    });

    test('has no such section when there are no service events, as on other systems', () {
      expect(service.formatAsMarkdown(snapshot()), isNot(contains('Service events')));
      expect(service.formatAsMarkdown(snapshot(const [])), isNot(contains('Service events')));
    });
  });
}
