/// T-027, шаг 4, п. 8 §3.4 — какую секцию `latest.json` читает Android-обновлятор (проект переезда §3.2).
///
/// Новое приложение (`com.pxllnet.app`) читает ТОЛЬКО секцию `android_app` и только если `package` совпал с его собственным:
/// секция `android` заморожена на файлах моста (старый пакет), и взять оттуда «обновление» значило бы поставить другое
/// приложение. Остальные сборки (мост, прежние выпуски) читают `android`, как раньше.
///
/// Формат записи: `{"file": "...", "size": N, "sha256": "..."}` по ключам ABI (`arm64`, `armv7`, `x86_64`).
/// Файл не тянет Flutter: проверяется обычным тестом.
library;

import 'package:hiddify/features/migration/migration_policy.dart';

/// Что выбрано в манифесте для этого приложения.
final class AndroidManifestPick {
  const AndroidManifestPick({
    required this.section,
    required this.version,
    required this.file,
    required this.sha256,
    required this.githubAsset,
  });

  /// `android` или `android_app`.
  final String section;

  /// Версия выпуска из этой секции (у `android_app` — своя, у `android` — верхний `version`).
  final String version;
  final String file;
  final String? sha256;

  /// Имя файла в релизе GitHub (запасной источник).
  final String githubAsset;

  /// Имя файла на сервере: только буквы, цифры, точка, дефис, подчёркивание; без пути.
  static final RegExp _safeApkName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,120}\.apk$');

  /// [data] — разобранный `latest.json`. `null` — для этого приложения в манифесте ничего нет.
  static AndroidManifestPick? from(
    Map<String, dynamic> data, {
    required String ownPackage,
    required String abiKey,
    required String abiGithubName,
  }) {
    if (MigrationPolicy.isNewAppPackage(ownPackage)) {
      final sec = data['android_app'];
      if (sec is! Map) return null;
      if (sec['package'] != ownPackage) return null; // чужой или переименованный пакет — не наше обновление
      final version = sec['version'];
      if (version is! String || version.isEmpty) return null;
      final entry = sec[abiKey];
      if (entry is! Map) return null;
      final file = entry['file'];
      if (file is! String || !_safeApkName.hasMatch(file)) return null;
      final clean = version.replaceFirst('v', '');
      return AndroidManifestPick(
        section: 'android_app',
        version: clean,
        file: file,
        sha256: (entry['sha256'] as String?)?.toLowerCase(),
        githubAsset: 'pxllnet-$clean-app-$abiGithubName-release.apk',
      );
    }

    final sec = data['android'];
    final entry = sec is Map ? sec[abiKey] : null;
    final top = data['version'];
    if (entry is! Map || top is! String) return null;
    final file = entry['file'];
    if (file is! String) return null;
    final clean = top.replaceFirst('v', '');
    return AndroidManifestPick(
      section: 'android',
      version: clean,
      file: file,
      sha256: (entry['sha256'] as String?)?.toLowerCase(),
      githubAsset: 'pixellnet-$clean-app-$abiGithubName-release.apk',
    );
  }
}
