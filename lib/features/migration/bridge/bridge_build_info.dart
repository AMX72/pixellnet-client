// T-027, шаг 3 (А2.7) — какой это режим сборки: мост (старый пакет) или новое приложение.
// Источник один — Gradle (`pixellnetMode`) → BuildConfig; Dart спрашивает у Kotlin методом `build_info` канала
// `com.hiddify.app/platform`. Ни в какой другой источник («по имени пакета», по `--dart-define`) не верим.
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

@immutable
final class BuildInfo {
  const BuildInfo({
    required this.mode,
    required this.applicationId,
    required this.peerAppId,
    required this.versionName,
    this.appLabel = '',
  });

  static const String modeBridge = 'bridge';
  static const String modeApp = 'app';

  /// Не Android или система не ответила: ни мост, ни новое приложение. Всё, что завязано на мост, при этом выключено.
  static const String modeNone = 'none';

  static const BuildInfo none = BuildInfo(mode: modeNone, applicationId: '', peerAppId: '', versionName: '');

  final String mode;

  /// Пакет этой сборки (у пары β — с суффиксом `.mig`).
  final String applicationId;

  /// Второй пакет пары: у моста — новое приложение, у нового — мост (`BuildConfig.PEER_APP_ID`).
  final String peerAppId;
  final String versionName;

  /// Подпись значка так, как её показывает телефон (`getApplicationLabel`, по языку ТЕЛЕФОНА): в текстах `$oldName`. Пусто — не прочиталась.
  final String appLabel;

  bool get isBridge => mode == modeBridge;
  bool get isApp => mode == modeApp;

  /// Ответ канала: что-то странное — [none] («закрыто»: не мост — ничего моста не включаем).
  factory BuildInfo.fromMap(Object? raw) {
    if (raw is! Map) return none;
    final mode = raw['mode'];
    if (mode != modeBridge && mode != modeApp) return none;
    String s(String k) => raw[k] is String ? raw[k] as String : '';
    return BuildInfo(
      mode: mode as String,
      applicationId: s('application_id'),
      peerAppId: s('peer_app_id'),
      versionName: s('version_name'),
      appLabel: s('app_label'),
    );
  }

  static BuildInfo? _cached;

  /// Что Kotlin ответил при запуске (`null` — ещё не спрашивали или не ответил). Для мест, где нет `await`: имя приложения в
  /// текстах (`AppName`). Спрашивается самым первым делом в `bootstrap` (`CorePorts.resolve`), до первого кадра.
  static BuildInfo? get cached => _cached;

  /// Спрашивает Kotlin один раз за запуск. Любая ошибка — [none].
  ///
  /// [android] — подмена для тестов: на настольной машине тест иначе упёрся бы в «не Android».
  static Future<BuildInfo> read({
    MethodChannel channel = const MethodChannel('com.hiddify.app/platform'),
    bool force = false,
    bool? android,
  }) async {
    if (!force && _cached != null) return _cached!;
    if (!(android ?? (!kIsWeb && Platform.isAndroid))) return none;
    try {
      final info = BuildInfo.fromMap(await channel.invokeMethod<Object?>('build_info').timeout(const Duration(seconds: 3)));
      _cached = info;
      return info;
    } catch (_) {
      return none; // не запоминаем: следующая попытка может получиться
    }
  }

  @visibleForTesting
  static void resetCacheForTest() => _cached = null;
}

final buildInfoProvider = FutureProvider<BuildInfo>((ref) => BuildInfo.read());
