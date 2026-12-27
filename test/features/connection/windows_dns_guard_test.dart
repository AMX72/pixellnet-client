import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/connection/windows_dns_guard.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/singbox/model/singbox_config_enum.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-040: уборка старого правила DNS при старте отложена и не нужна, если подключение уже поставило новое.
/// PowerShell подменён: тест не трогает правила этой машины.

class _FakeConnection extends ConnectionNotifier {
  _FakeConnection(this.events);
  final StreamController<ConnectionStatus> events;

  @override
  Stream<ConnectionStatus> build() => events.stream;
}

class _Rig {
  final events = StreamController<ConnectionStatus>();
  final runs = <String>[]; // 'on' / 'off'

  /// Код выхода постановки правила: 10 — поставлено, 1 — ошибка. [onGate] — постановка «идёт», пока его не завершат.
  int onCode = 10;
  Completer<void>? onGate;
  late final ProviderContainer container;
  late final WindowsDnsGuard guard;

  Future<void> open(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({'service-mode': ServiceMode.tun.key});
    container = ProviderContainer(overrides: [connectionNotifierProvider.overrideWith(() => _FakeConnection(events))]);
    await tester.runAsync(() => container.read(sharedPreferencesProvider.future));
    expect(container.read(ConfigOptions.serviceMode), ServiceMode.tun);
    final provider = Provider(
      (ref) => WindowsDnsGuard.forTest(ref, (script) async {
        final on = script.contains('Add-DnsClientNrptRule');
        runs.add(on ? 'on' : 'off');
        if (!on) return 10;
        await onGate?.future;
        return onCode;
      }),
    );
    guard = container.read(provider);
  }

  Future<void> status(WidgetTester tester, ConnectionStatus s) async {
    events.add(s);
    await tester.pump(const Duration(milliseconds: 5));
    await tester.pump(const Duration(milliseconds: 5));
  }
}

void main() {
  Future<void> close(WidgetTester tester, _Rig rig) async {
    rig.container.dispose();
    await tester.pump(const Duration(seconds: 40));
  }

  testWidgets('без подключения: при старте ничего, уборка - через 25 с и один раз', (tester) async {
    final rig = _Rig();
    await rig.open(tester);
    await rig.status(tester, const Disconnected());

    await tester.pump(const Duration(seconds: 19));
    expect(rig.runs, isEmpty, reason: '«не подключено» на старте не запускает уборку раньше срока');
    await tester.pump(const Duration(seconds: 10));
    expect(rig.runs, ['off']);
    await close(tester, rig);
    expect(rig.runs, ['off']);
  });

  testWidgets('подключились раньше срока: ставится правило, отложенной уборки нет', (tester) async {
    final rig = _Rig();
    await rig.open(tester);
    await rig.status(tester, const Disconnected());
    await tester.pump(const Duration(seconds: 2));
    await rig.status(tester, const Connected());
    expect(rig.runs, ['on']);
    await tester.pump(const Duration(seconds: 40));
    expect(rig.runs, ['on']);
    await close(tester, rig);
  });

  testWidgets('правило поставить не удалось: уборка при старте не отменяется', (tester) async {
    final rig = _Rig()..onCode = 1;
    await rig.open(tester);
    await rig.status(tester, const Connected());
    expect(rig.runs, ['on']);
    await tester.pump(const Duration(seconds: 30));
    expect(rig.runs, ['on', 'off']);
    await close(tester, rig);
  });

  testWidgets('постановка ещё идёт, когда подошёл срок уборки: удалась - правило не снимается', (tester) async {
    final gate = Completer<void>();
    final rig = _Rig()..onGate = gate;
    await rig.open(tester);
    await rig.status(tester, const Connected());
    await tester.pump(const Duration(seconds: 30));
    expect(rig.runs, ['on']);
    gate.complete();
    await tester.pump(const Duration(milliseconds: 5));
    await tester.pump(const Duration(seconds: 30));
    expect(rig.runs, ['on']);
    await close(tester, rig);
  });

  testWidgets('отключение после подключения снимает правило через 3 с, как раньше', (tester) async {
    final rig = _Rig();
    await rig.open(tester);
    await rig.status(tester, const Connected());
    await rig.status(tester, const Disconnected());
    await tester.pump(const Duration(seconds: 2));
    expect(rig.runs, ['on']);
    await tester.pump(const Duration(seconds: 2));
    expect(rig.runs, ['on', 'off']);
    await close(tester, rig);
  });

  testWidgets('выход до срока: правило всё равно снимается, повторной уборки нет', (tester) async {
    final rig = _Rig();
    await rig.open(tester);
    await rig.status(tester, const Disconnected());
    unawaited(rig.guard.shutdown());
    await tester.pump(const Duration(milliseconds: 5));
    expect(rig.runs, ['off']);
    await tester.pump(const Duration(seconds: 40));
    expect(rig.runs, ['off']);
    await close(tester, rig);
  });
}
