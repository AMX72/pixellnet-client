/// T-027, шаг 4, п. 8 §3.4 — проверка скачанного APK перед установкой: имя пакета и подпись — свои.
///
/// Проверяет Kotlin (`PackageManager.getPackageArchiveInfo`): пакет файла = пакет этого приложения, у файла ровно один
/// подписант и его SHA-256 = SHA-256 текущего подписанта установленного приложения. Закрывает подмену файла на зеркале
/// вместе с манифестом (проект переезда, §3.3 п. 3, риск Р-11). Не удалось проверить — файл не ставим.
library;

import 'package:flutter/services.dart';
import 'package:hiddify/features/migration/migration_channel_peer.dart';
import 'package:hiddify/features/migration/migration_contract.dart';

enum ApkVerdict {
  ok,

  /// Файл не открылся как APK.
  notReadable,
  wrongPackage,
  noSigners,
  multipleSigners,
  wrongSignature,

  /// Проверить не удалось (платформа не ответила). Для установки это отказ.
  unavailable;

  static ApkVerdict fromWire(Object? raw) {
    if (raw is! Map) return ApkVerdict.unavailable;
    if (raw[MigrationContract.keyOk] == true) return ApkVerdict.ok;
    return switch (raw[MigrationContract.keyError]) {
      'not_readable' => ApkVerdict.notReadable,
      'wrong_package' => ApkVerdict.wrongPackage,
      'no_signers' => ApkVerdict.noSigners,
      'multiple_signers' => ApkVerdict.multipleSigners,
      'wrong_signature' => ApkVerdict.wrongSignature,
      _ => ApkVerdict.unavailable,
    };
  }
}

class ApkVerifier {
  ApkVerifier({MethodChannel? channel}) : _channel = channel ?? const MethodChannel(ChannelMigrationPeer.channelName);

  final MethodChannel _channel;

  static const String method = 'verify_apk';

  Future<ApkVerdict> verify(String path) async {
    try {
      final r = await _channel.invokeMethod<Object?>(method, {'path': path}).timeout(const Duration(seconds: 30));
      return ApkVerdict.fromWire(r);
    } catch (_) {
      return ApkVerdict.unavailable;
    }
  }
}
