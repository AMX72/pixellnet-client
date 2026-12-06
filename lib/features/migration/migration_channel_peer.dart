/// T-027, шаг 4 — звонки мосту через платформенный канал нового приложения (договор §5, имена методов те же).
///
/// Имя канала — `com.hiddify.app/migration_peer`, а не `com.hiddify.app/migration` из договора: на втором лежат методы
/// моста (`publish_bundle`, `migration_state`, `tombstone_release`), а два плагина на одном имени канала перезаписывают
/// друг друга.
///
/// Kotlin проверяет мост (пакет, подпись, владельца провайдера) и звонит ему сам; сюда возвращается готовый словарь
/// `ok`/`error`. Любой сбой самого канала превращается в код договора: `timeout`, `unavailable`.
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:hiddify/features/migration/migration_contract.dart';
import 'package:hiddify/features/migration/migration_importer.dart';
import 'package:hiddify/features/migration/migration_messages.dart';

/// Итог просьбы удалить старое приложение (системное окно). Отмена — не ошибка.
enum PeerRemoval {
  /// Пакета моста больше нет.
  removed,

  /// Человек нажал «Отмена» в системном окне (или закрыл его).
  cancelled,

  /// Система не смогла удалить. Для человека — то же, что отмена: спокойно предложить снова.
  failed;

  static PeerRemoval fromWire(Object? raw) {
    if (raw is Map && raw[MigrationContract.keyOk] == true) {
      switch (raw['result']) {
        case 'removed':
          return PeerRemoval.removed;
        case 'cancelled':
          return PeerRemoval.cancelled;
      }
    }
    return PeerRemoval.failed;
  }
}

class ChannelMigrationPeer implements MigrationPeer {
  ChannelMigrationPeer({MethodChannel? channel}) : _channel = channel ?? const MethodChannel(channelName);

  /// Канал нового приложения (Kotlin: `MigrationPeerHandler.CHANNEL`).
  static const String channelName = 'com.hiddify.app/migration_peer';

  final MethodChannel _channel;

  /// Запас на Dart-стороне поверх таймаутов Kotlin (10 и 15 с): канал не должен виснуть вечно.
  static const Duration _statusTimeout = Duration(seconds: 8);
  static const Duration _callTimeout = Duration(seconds: 30);

  Future<Object?> _call(String method, Duration timeout, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, args).timeout(timeout);
    } on TimeoutException {
      return {MigrationContract.keyOk: false, MigrationContract.keyError: MigrationErrors.timeout};
    } on MissingPluginException {
      return {MigrationContract.keyOk: false, MigrationContract.keyError: MigrationErrors.unavailable};
    } on PlatformException {
      // Текст исключения не берём: в нём могут быть данные.
      return {MigrationContract.keyOk: false, MigrationContract.keyError: MigrationErrors.unavailable};
    }
  }

  @override
  Future<Object?> status() => _call(MigrationContract.chPeerStatus, _statusTimeout);

  @override
  Future<Object?> hello() => _call(MigrationContract.chPeerHello, _callTimeout, MigrationHello.request());

  @override
  Future<Object?> getBundle() => _call(MigrationContract.chPeerGetBundle, _callTimeout);

  @override
  Future<Object?> ack({required int importedProfiles, required String newVersion}) => _call(
    MigrationContract.chPeerAck,
    _callTimeout,
    MigrationAck.request(importedProfiles: importedProfiles, newVersion: newVersion),
  );

  // ----------------------------------------------------------------------------- не часть договора: действия с мостом

  /// Пакет моста стоит? Берётся из `peer_status` (локальная проверка системы).
  Future<PeerState?> peerState() async {
    try {
      return PeerStatus.fromReply(await status()).state;
    } on MigrationException {
      return null;
    }
  }

  /// Подпись значка моста в том виде, в каком её показывает телефон (`getApplicationLabel`, язык телефона). Нужна текстам
  /// `$oldName`; `null` — прочитать нельзя (тогда берётся `ui.migration.appLabelOld`).
  Future<String?> oldAppLabel() async {
    final r = await status();
    if (r is! Map || r[MigrationContract.keyOk] != true) return null;
    final v = r['peer_label'];
    if (v is! String) return null;
    final t = v.trim();
    return t.isEmpty || t.length > 64 ? null : t;
  }

  /// Открыть старое приложение (ручной путь). `false` — не открылось.
  Future<bool> openPeer() async {
    final r = await _call('open_peer', _statusTimeout);
    return r is Map && r[MigrationContract.keyOk] == true;
  }

  /// Системное окно удаления моста (`ACTION_UNINSTALL_PACKAGE`). Пакет Kotlin берёт из своей сборки, Dart его не называет.
  Future<PeerRemoval> uninstallPeer() async {
    try {
      final r = await _channel.invokeMethod<Object?>('uninstall_peer').timeout(const Duration(minutes: 10));
      return PeerRemoval.fromWire(r);
    } on TimeoutException {
      return PeerRemoval.cancelled;
    } on PlatformException {
      return PeerRemoval.failed;
    } on MissingPluginException {
      return PeerRemoval.failed;
    }
  }
}
