import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/stats/data/stats_data_providers.dart';
import 'package:hiddify/features/stats/data/stats_repository.dart';
import 'package:hiddify/features/stats/model/stats_failure.dart';
import 'package:hiddify/features/stats/notifier/stats_notifier.dart';
import 'package:hiddify/features/window/notifier/window_hidden_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-040: поток статистики (раз в секунду) живёт только пока окно на экране. Потеря фокуса - не скрытие.

class _FakeStats implements StatsRepository {
  int opened = 0;
  int live = 0;
  StreamController<Either<StatsFailure, SystemInfo>>? current;

  @override
  Stream<Either<StatsFailure, SystemInfo>> watchStats() {
    late final StreamController<Either<StatsFailure, SystemInfo>> c;
    c = StreamController(
      onListen: () {
        opened++;
        live++;
      },
      onCancel: () => live--,
    );
    current = c;
    return c.stream;
  }

  void send(int down) => current!.add(right(SystemInfo()..mergeFromProto3Json({'downlink': '$down'})));
}

Future<ProviderContainer> _container(_FakeStats stats, {Map<String, Object> prefs = const {}}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final c = ProviderContainer(
    overrides: [
      statsRepositoryProvider.overrideWithValue(stats),
      serviceRunningProvider.overrideWithValue(true),
    ],
  );
  await c.read(sharedPreferencesProvider.future);
  return c;
}

void main() {
  const channel = MethodChannel('window_manager');

  void lifecycle(WidgetTester tester, AppLifecycleState state) => tester.binding.handleAppLifecycleStateChanged(state);

  testWidgets('тихий запуск: окно не показывали - потока нет; показали из трея - открыт', (tester) async {
    // первым в файле: пока движок не сообщил о состоянии окна ни разу
    expect(tester.binding.lifecycleState, isNull);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async => false);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final stats = _FakeStats();
    final c = (await tester.runAsync(() => _container(stats, prefs: {'silent_start': true})))!;
    final sub = c.listen(statsNotifierProvider, (_, _) {});
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 5));
    }
    expect(c.read(windowHiddenProvider), isTrue);
    expect(stats.live, 0);

    c.read(windowHiddenProvider.notifier).shown();
    await tester.pump(const Duration(milliseconds: 5));
    expect(stats.live, 1);

    sub.close();
    c.dispose();
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('окно свернули - поток закрыт, последнее значение осталось; показали - открыт заново', (tester) async {
    lifecycle(tester, AppLifecycleState.resumed);
    final stats = _FakeStats();
    final c = (await tester.runAsync(() => _container(stats)))!;
    final sub = c.listen(statsNotifierProvider, (_, _) {});
    await tester.pump();
    stats.send(100);
    await tester.pump();
    expect(stats.live, 1);
    expect(sub.read().valueOrNull!.downlink.toInt(), 100);

    lifecycle(tester, AppLifecycleState.inactive);
    await tester.pump(const Duration(milliseconds: 5));
    expect(stats.live, 1, reason: 'нет фокуса - окно видно, цифры идут');
    expect(stats.opened, 1);

    lifecycle(tester, AppLifecycleState.hidden);
    await tester.pump(const Duration(milliseconds: 5));
    expect(stats.live, 0);
    expect(sub.read().valueOrNull!.downlink.toInt(), 100);

    lifecycle(tester, AppLifecycleState.inactive);
    await tester.pump(const Duration(milliseconds: 5));
    expect(stats.live, 1);
    expect(stats.opened, 2);
    expect(sub.read().valueOrNull!.downlink.toInt(), 100, reason: 'до первого нового ответа - прежнее, не нули');
    stats.send(200);
    await tester.pump();
    expect(sub.read().valueOrNull!.downlink.toInt(), 200);

    sub.close();
    c.dispose();
    lifecycle(tester, AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 11));
  });
}
