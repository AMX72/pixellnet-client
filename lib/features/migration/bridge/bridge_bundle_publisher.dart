// T-027, шаг 3 (А2.7) — Dart моста пишет пакет передачи ключа (`bundle.json`) при запуске и при каждом изменении профилей:
// провайдер Kotlin может ответить, когда Flutter не запущен, а базу профилей читает только Dart (проект переезда 3.5).
//
// Что куда: профили из базы + настройки из белого списка + `install_id` (если он у моста есть; мост его НЕ создаёт — §12 брифа, п. 1)
// + `hw_id` (SHA-256 от ANDROID_ID, как в TrialService) + раздельное подключение → BridgeBundleBuilder → канал `publish_bundle`
// (Kotlin разбирает пакет ещё раз и пишет файл атомарно). Ссылки подписки и `install_id` — секреты: в журнал ничего из них не идёт.
import 'package:flutter/services.dart';
import 'package:hiddify/features/migration/bridge/bridge_bundle_builder.dart';
import 'package:hiddify/features/migration/migration_contract.dart';

/// Куда уходит готовый пакет: канал Kotlin. Ответ — `ok:true` или `ok:false` + `error` (код без значений).
abstract interface class BridgeBundleSink {
  Future<Map<String, Object?>> publish(String json);
}

class ChannelBundleSink implements BridgeBundleSink {
  const ChannelBundleSink({MethodChannel channel = const MethodChannel(MigrationContract.channel)}) : _channel = channel;
  final MethodChannel _channel;

  @override
  Future<Map<String, Object?>> publish(String json) async {
    try {
      final raw = await _channel.invokeMethod<Object?>(MigrationContract.chPublishBundle, {'json': json});
      if (raw is Map) return {for (final e in raw.entries) '${e.key}': e.value};
    } catch (_) {}
    return const {'ok': false, 'error': 'internal'};
  }
}

/// Собирает пакет и отдаёт Kotlin, если он изменился с прошлого раза.
class BridgeBundlePublisher {
  BridgeBundlePublisher({required this.sink});

  final BridgeBundleSink sink;
  String? _lastJson;

  /// Код последней ошибки (для журнала: только код, без значений).
  String? lastError;

  /// true — пакет записан у Kotlin (или там уже лежит то же самое).
  Future<bool> publish(BridgeBundleInputs inputs) async {
    final bundle = BridgeBundleBuilder.build(inputs);
    if (bundle == null) {
      lastError = 'cannot_build';
      return false;
    }
    final json = bundle.toJsonString();
    if (json == _lastJson) return true;
    final reply = await sink.publish(json);
    if (reply['ok'] == true) {
      _lastJson = json;
      lastError = null;
      return true;
    }
    lastError = '${reply['error'] ?? 'internal'}';
    return false;
  }
}
