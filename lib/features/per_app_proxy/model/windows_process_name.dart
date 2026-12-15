// T-035: имя процесса Windows — для списка «Отключить для приложений» на ПК.

/// Имя процесса Windows: имя файла программы, `xxx.exe` (без пути и запрещённых в имени файла знаков). Пакеты Android
/// (`com.example.app`) под это не подходят — их в список Windows не берём (их может принести «Автовыбор» или импорт
/// выбора, сделанного на телефоне).
final RegExp _windowsProcessName = RegExp(r'^[^<>:"\\/|?*\x00-\x1f]*[^<>:"\\/|?*\x00-\x1f\s.]\.exe$', caseSensitive: false);

bool isWindowsProcessName(String name) => name.length <= 255 && _windowsProcessName.hasMatch(name);

/// Имена процессов из списка: только настоящие имена программ Windows, без повторов, по алфавиту (порядок отметок в
/// список не входит — так же, как у `PerAppSetting`).
List<String> windowsProcessNames(Iterable<String> names) {
  final unique = {for (final name in names) if (isWindowsProcessName(name.trim())) name.trim()};
  return unique.toList()..sort();
}
