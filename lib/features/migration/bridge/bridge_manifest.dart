// T-027, шаг 3 (А2.7) — что мост берёт из `latest.json`: секции `android_app` (новое приложение) и `migration` (выключатель и срок К-2).
// Проект переезда, 3.2. Чистая логика без сети: тесты на готовых словарях.
//
// Правило «закрыто»: всё, что выглядит не так, как ждём (чужой пакет, имя файла со слешем, нет SHA-256), — предложения нет.
// Файл потом всё равно проверяется по SHA-256 и по пакету/подписи (BridgeFlow), но лишнего скачивать незачем.
import 'package:flutter/foundation.dart';
import 'package:hiddify/features/migration/migration_bundle.dart';

/// Новое приложение для этого телефона (его ABI).
@immutable
final class BridgeOffer {
  const BridgeOffer({required this.version, required this.package, required this.file, required this.sha256, this.size});

  final String version;
  final String package;

  /// Имя файла на сервере (без пути).
  final String file;

  /// Строчные hex, 64 знака.
  final String sha256;
  final int? size;

  /// Размер для строки «Скачать нужно около $mb МБ»: округляем до целого, не меньше 1. null — размер в `latest.json` не указан (строку не показываем).
  int? get sizeMb => size == null ? null : (size! / (1024 * 1024)).round().clamp(1, 100000);

  /// Все источники файла по порядку: [bases] — каталоги `…/download` (зеркало, потом сайт).
  List<String> sources(List<String> bases) => [for (final b in bases) '$b/$file'];

  /// Ключ для провайдера потока: то же предложение — тот же поток (скачивание не теряется при перерисовке).
  @override
  bool operator ==(Object other) =>
      other is BridgeOffer && other.version == version && other.package == package && other.file == file && other.sha256 == sha256;

  @override
  int get hashCode => Object.hash(version, package, file, sha256);
}

/// Секция `migration`: выключатель и дата, с которой мост напоминает при каждом запуске (К-2).
@immutable
final class MigrationNotice {
  const MigrationNotice({required this.enabled, this.minBridgeVersion, this.remindFrom});

  /// Нет секции или `enabled` не `true` — мост ничего не предлагает.
  static const MigrationNotice off = MigrationNotice(enabled: false);

  final bool enabled;
  final String? minBridgeVersion;

  /// «Выход нового приложения + 14 дней» (UTC). null — срок ещё не назначен.
  final DateTime? remindFrom;

  /// Срок наступил: теперь экран при каждом запуске (П4).
  bool isPastDeadline(DateTime now) => remindFrom != null && !now.toUtc().isBefore(remindFrom!);
}

@immutable
final class BridgeManifest {
  const BridgeManifest({required this.offer, required this.notice});

  final BridgeOffer? offer;
  final MigrationNotice notice;

  /// Предложение есть и выключатель включён.
  bool get active => offer != null && notice.enabled;

  static final RegExp _fileName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,120}\.apk$');
  static final RegExp _sha256 = RegExp(r'^[0-9a-fA-F]{64}$');

  /// [json] — разобранный `latest.json`; [abiKey] — `arm64` / `armv7` / `x86_64`; [peerPackage] — пакет нового приложения из сборки.
  static BridgeManifest parse(Object? json, {required String abiKey, required String peerPackage}) {
    if (json is! Map) return const BridgeManifest(offer: null, notice: MigrationNotice.off);
    return BridgeManifest(offer: _offer(json['android_app'], abiKey, peerPackage), notice: _notice(json['migration']));
  }

  static BridgeOffer? _offer(Object? raw, String abiKey, String peerPackage) {
    if (raw is! Map) return null;
    final package = raw['package'];
    final version = raw['version'];
    if (package is! String || package != peerPackage) return null; // чужой пакет в нашей секции — не предлагаем
    if (version is! String || !MigrationRules.isVersion(version)) return null;
    final entry = raw[abiKey];
    if (entry is! Map) return null;
    final file = entry['file'];
    final sha = entry['sha256'];
    if (file is! String || !_fileName.hasMatch(file) || file.contains('..')) return null;
    if (sha is! String || !_sha256.hasMatch(sha)) return null; // без суммы файл не принимаем
    final size = entry['size'];
    return BridgeOffer(
      version: version,
      package: package,
      file: file,
      sha256: sha.toLowerCase(),
      size: size is int && size > 0 ? size : null,
    );
  }

  static MigrationNotice _notice(Object? raw) {
    if (raw is! Map || raw['enabled'] != true) return MigrationNotice.off;
    final min = raw['min_bridge_version'];
    final from = raw['remind_every_launch_from'];
    return MigrationNotice(
      enabled: true,
      minBridgeVersion: min is String && MigrationRules.isVersion(min) ? min : null,
      remindFrom: from is String ? DateTime.tryParse(from)?.toUtc() : null,
    );
  }
}
