/// T-027, шаг 8, находка 2 — какую версию читает Windows-обновлятор в `latest.json`.
///
/// Раньше версия бралась из ВЕРХНЕГО `version` манифеста, а файл — из `windows.zip`. Верхний `version` — максимум версий всех секций
/// (Android, новое приложение, Windows) и порога моста, поэтому он мог уйти выше версии файла Windows. Тогда клиент видел
/// «0.1.106 > 0.1.105», скачивал `pxl-win-v0.1.105.zip` (SHA-256 сходится — это тот же файл, что в манифесте), ставил ту же версию и
/// при следующей проверке всё повторял: в режиме «авто» — настоящий цикл, в режиме «спросить» — баннер, который не гаснет.
///
/// Теперь версия берётся из самой секции Windows: из имени файла `pxl-win-vX.Y.Z.zip` и, если есть, из поля `windows.version`
/// (они должны совпасть). Не разобралось или расходится — `null`: обновлятор идёт в запасной источник (GitHub), как и при отсутствии
/// секции; угадывать версию по верхнему `version` нельзя — именно это и зацикливало.
///
/// Файл не тянет Flutter: проверяется обычным тестом (`test/features/updater/windows_manifest_test.dart`).
library;

/// Что выбрано в манифесте для Windows.
final class WindowsManifestPick {
  const WindowsManifestPick({
    required this.version,
    required this.file,
    required this.sha256,
    required this.githubAsset,
  });

  /// Версия файла Windows (из его имени), без `v`.
  final String version;

  /// Имя файла на сервере: `pxl-win-vX.Y.Z.zip`.
  final String file;
  final String? sha256;

  /// Имя файла в релизе GitHub (запасной источник) — той же версии, что и файл.
  final String githubAsset;

  /// Имя zip на сервере: версия внутри имени, ничего лишнего (без пути и запросов).
  static final RegExp _zipName = RegExp(r'^pxl-win-v(\d+\.\d+\.\d+)\.zip$');

  /// [data] — разобранный `latest.json`. `null` — для Windows в манифесте нет понятного выпуска.
  static WindowsManifestPick? from(Map<String, dynamic> data) {
    final sec = data['windows'];
    if (sec is! Map) return null;
    final entry = sec['zip'];
    if (entry is! Map) return null;
    final file = entry['file'];
    if (file is! String) return null;
    final match = _zipName.firstMatch(file);
    if (match == null) return null; // имя не по образцу — версию по нему не узнать, верхнюю не подставляем
    final fileVersion = match.group(1)!;

    final declared = sec['version'];
    if (declared != null) {
      if (declared is! String) return null;
      if (declared.replaceFirst(RegExp(r'^v'), '') != fileVersion) return null; // секция противоречит своему файлу
    }

    final hash = entry['sha256'];
    return WindowsManifestPick(
      version: fileVersion,
      file: file,
      sha256: hash is String ? hash.toLowerCase() : null,
      githubAsset: 'pixellnet-windows-x64-$fileVersion.zip',
    );
  }
}
