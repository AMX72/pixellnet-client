import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:hiddify/features/connection/model/connection_presentation.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:loggy/loggy.dart';

// T-027, находки 1–2 каталога состояний В5.9: строка в уведомлении Android («Запуск…» → «Работает») должна меняться
// ровно тогда же, когда окно пишет «Подключено», — когда выбранный канал ответил.
//
// Служба Android сама не знает, ответил ли канал (раньше она писала «Работает» сразу после `Mobile.setup`, ещё до
// запуска ядра). Знает Dart: правило одно — `presentedConnectionProvider` (то же, что у окна и значка у часов).
// Здесь оно уходит службе по каналу методов: `link_state` {answered: bool} → MethodHandler → BoxService.
//
// Граница: пока приложение (Dart) не запущено, сообщать некому — служба, поднятая плиткой без приложения,
// показывает «Работает» после запуска ядра, как раньше (см. LinkAnswer.reset).

/// Имя метода и ключ аргумента на стороне Kotlin — MethodHandler.Trigger.LinkState и Action.EXTRA_LINK_ANSWERED.
const linkStateMethod = 'link_state';
const linkStateArgAnswered = 'answered';

const _channel = MethodChannel('com.hiddify.app/method');

typedef LinkStateSender = Future<void> Function(bool answered);

/// Как сообщить службе. В тестах подменяется.
final linkStateSenderProvider = Provider<LinkStateSender>((ref) => _sendToAndroid);

/// Только Android. В тестах подменяется.
final linkNoticeEnabledProvider = Provider<bool>((ref) => Platform.isAndroid);

Future<void> _sendToAndroid(bool answered) async {
  try {
    await _channel.invokeMethod<void>(linkStateMethod, {linkStateArgAnswered: answered});
  } on PlatformException catch (e) {
    Loggy('LinkNoticeSync').warning('link_state failed: $e');
  } on MissingPluginException {
    // нет платформенной части (тесты, настольные системы) — сообщать некому
  }
}

/// Слушает «что видит человек» и при каждой смене «подключено / нет» один раз сообщает службе.
/// Включается один раз на приложение (ConnectionWrapper).
final linkNoticeSyncProvider = Provider<void>((ref) {
  if (!ref.watch(linkNoticeEnabledProvider)) return;
  final send = ref.watch(linkStateSenderProvider);
  bool? last;
  ref.listen<ConnectionStatus?>(presentedConnectionProvider, (_, next) {
    if (next == null) return;
    final answered = next is Connected;
    if (answered == last) return;
    last = answered;
    unawaited(send(answered));
  }, fireImmediately: true);
});
