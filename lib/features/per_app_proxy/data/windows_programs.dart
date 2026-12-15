import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:hiddify/features/per_app_proxy/model/app_package_info.dart';
import 'package:hiddify/features/per_app_proxy/model/pkg_flag.dart';
import 'package:hiddify/features/per_app_proxy/model/windows_process_name.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:win32/win32.dart' as w32;

// T-035 (15.12): список программ для «Отключить для приложений» на Windows.
//
// Что показываем: программы, у которых сейчас открыто окно (то, что человек видит в панели задач и в Alt+Tab), по одной на
// файл программы, с понятным названием из свойств файла («Google Chrome», «Telegram Desktop»), а не `chrome.exe`. Человек
// отмечает программу галочкой; имя файла (`chrome.exe`) он нигде не вводит. Почему не `tasklist`: он показывает сотни служебных
// процессов без названий и на миг открывает окно консоли; здесь окна системы перебираются прямо из приложения (user32), без
// запуска чего-либо, а путь программы берётся тем же вызовом, каким его берёт ядро при сопоставлении («имя процесса» в ядре — имя
// файла этого пути), так что регистр и написание совпадают.
//
// Ничего в Windows не меняется: только чтение.

/// Программы, которых в списке нет никогда: само приложение, его ядро и оболочка Windows (окна-хозяева и т. п.).
const Set<String> kWindowsProgramsAlwaysHidden = {
  'pixellnet.exe',
  'pixellnetagent.exe',
  'hiddifycli.exe',
  'hiddifycoreengine.exe',
  'applicationframehost.exe',
  'textinputhost.exe',
  'shellexperiencehost.exe',
  'startmenuexperiencehost.exe',
  'searchhost.exe',
  'lockapp.exe',
};

/// Служебные программы Windows: скрываются кнопкой «Скрыть системные приложения».
const Set<String> kWindowsSystemPrograms = {
  'explorer.exe',
  'systemsettings.exe',
  'taskmgr.exe',
  'cmd.exe',
  'conhost.exe',
  'powershell.exe',
  'windowsterminal.exe',
  'mmc.exe',
  'regedit.exe',
  'control.exe',
  'dwm.exe',
  'sihost.exe',
  'ctfmon.exe',
  'smartscreen.exe',
  'securityhealthsystray.exe',
  'securityhealthservice.exe',
  'msmpeng.exe',
  'runtimebroker.exe',
  'svchost.exe',
};

/// Откуда экран берёт открытые программы. Подменяется в тестах.
final windowsProgramsScanProvider = Provider<Future<List<AppPackageInfo>> Function()>((ref) => WindowsPrograms.scan);

class WindowsPrograms {
  const WindowsPrograms._();

  /// Все программы с открытым окном, как их нашла система (до отбора [visible]). Не Windows — пусто. Перебор идёт в отдельном
  /// потоке: ожидание файлов на диске не должно подвешивать окно.
  static Future<List<AppPackageInfo>> scan() async {
    if (!Platform.isWindows) return const [];
    return Isolate.run(scanWindowedPrograms);
  }

  /// Что из найденного показать: без самого приложения и его ядра, а с [hideSystem] — и без служебных программ Windows. По названию.
  static List<AppPackageInfo> visible(List<AppPackageInfo> all, {bool hideSystem = false, Set<String>? own}) {
    final self = own ?? {_basename(Platform.resolvedExecutable)};
    final hidden = {
      ...kWindowsProgramsAlwaysHidden,
      for (final name in self) name.toLowerCase(),
      if (hideSystem) ...kWindowsSystemPrograms,
    };
    final list = [
      for (final program in all)
        if (!hidden.contains(program.packageName.toLowerCase())) program,
    ];
    list.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  /// К открытым программам добавляются отмеченные, которые сейчас закрыты: иначе человек не мог бы снять галочку с программы, пока
  /// она не запущена, а список, который читает ядро, и список на экране расходились бы. [selected] — имя файла → флаги отметки.
  /// Пакеты Android (если их принёс «Автовыбор» или импорт) в список Windows не попадают. Название закрытой программы — имя файла
  /// без `.exe`.
  static List<AppPackageInfo> withSelected(List<AppPackageInfo> running, Map<String, int> selected) {
    final present = {for (final program in running) program.packageName.toLowerCase()};
    final extra = <AppPackageInfo>[];
    for (final entry in selected.entries) {
      final name = entry.key;
      if (!isWindowsProcessName(name) || PkgFlag.forceDeselection.check(entry.value)) continue;
      if (!present.add(name.toLowerCase())) continue;
      extra.add(AppPackageInfo(packageName: name, name: _stem(name), icon: null));
    }
    extra.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return [...running, ...extra];
  }
}

String _basename(String path) {
  final cut = path.lastIndexOf(RegExp(r'[\\/]'));
  return cut < 0 ? path : path.substring(cut + 1);
}

String _stem(String exe) => exe.replaceAll(RegExp(r'\.exe$', caseSensitive: false), '');

// --- перебор окон (user32) и свойства файла (version) -------------------------------------------------------------------

const int _gwHwndNext = 2;
const int _gwOwner = 4;
const int _gwlExStyle = -20;
const int _wsExToolWindow = 0x00000080;
const int _wsExAppWindow = 0x00040000;
const int _dwmwaCloaked = 13;
const int _processQueryLimitedInformation = 0x1000;

/// Программы с открытым окном: по одной на файл. Вызывается в отдельном потоке (`Isolate.run`); без побочных действий.
@pragma('vm:entry-point')
List<AppPackageInfo> scanWindowedPrograms() {
  final found = <String, AppPackageInfo>{};
  final seenPids = <int>{};
  final pid = calloc<Uint32>();
  final size = calloc<Uint32>();
  final path = calloc<Uint16>(32768);
  try {
    var window = w32.GetTopWindow(0);
    for (var guard = 0; window != 0 && guard < 20000; guard++) {
      final current = window;
      window = w32.GetWindow(current, _gwHwndNext);
      if (!_isAppWindow(current)) continue;
      w32.GetWindowThreadProcessId(current, pid);
      if (pid.value == 0 || !seenPids.add(pid.value)) continue;
      final image = _imagePath(pid.value, path.cast<Utf16>(), size);
      if (image == null) continue;
      final exe = _basename(image);
      if (exe.isEmpty || found.containsKey(exe.toLowerCase())) continue;
      found[exe.toLowerCase()] = AppPackageInfo(packageName: exe, name: _title(image) ?? _stem(exe), icon: null);
    }
  } finally {
    calloc.free(pid);
    calloc.free(size);
    calloc.free(path);
  }
  return found.values.toList();
}

/// Окно, которое человек видит как программу (по правилу Alt+Tab): показано, не вспомогательное и не окно-владелец другого, с заголовком,
/// не «спрятано» системой (программы из магазина на другом рабочем столе).
bool _isAppWindow(int window) {
  if (w32.IsWindowVisible(window) == 0) return false;
  final style = w32.GetWindowLongPtr(window, _gwlExStyle);
  final app = style & _wsExAppWindow != 0;
  if (style & _wsExToolWindow != 0 && !app) return false;
  if (w32.GetWindow(window, _gwOwner) != 0 && !app) return false;
  if (w32.GetWindowTextLength(window) == 0) return false;
  final cloaked = calloc<Uint32>();
  try {
    if (w32.DwmGetWindowAttribute(window, _dwmwaCloaked, cloaked, sizeOf<Uint32>()) == 0 && cloaked.value != 0) return false;
  } finally {
    calloc.free(cloaked);
  }
  return true;
}

/// Полный путь программы процесса — тем же вызовом (`QueryFullProcessImageName`), каким ядро находит владельца соединения.
String? _imagePath(int pid, Pointer<Utf16> buffer, Pointer<Uint32> size) {
  final process = w32.OpenProcess(_processQueryLimitedInformation, 0, pid);
  if (process == 0) return null;
  try {
    size.value = 32768;
    if (w32.QueryFullProcessImageName(process, 0, buffer, size) == 0) return null;
    return buffer.toDartString(length: size.value);
  } finally {
    w32.CloseHandle(process);
  }
}

/// Название из свойств файла: «Описание файла», иначе «Название продукта». `null` — свойств нет или они пусты.
String? _title(String image) {
  final file = image.toNativeUtf16();
  final handle = calloc<Uint32>();
  try {
    final length = w32.GetFileVersionInfoSize(file, handle);
    if (length == 0) return null;
    final block = calloc<Uint8>(length);
    try {
      if (w32.GetFileVersionInfo(file, 0, length, block) == 0) return null;
      for (final language in _languages(block)) {
        for (final field in const ['FileDescription', 'ProductName']) {
          final text = _query(block, '\\StringFileInfo\\$language\\$field');
          if (text != null && text.trim().isNotEmpty) return text.trim();
        }
      }
      return null;
    } finally {
      calloc.free(block);
    }
  } finally {
    calloc.free(handle);
    malloc.free(file);
  }
}

/// Языки свойств файла: те, что указаны в самом файле, затем самые частые.
List<String> _languages(Pointer<Uint8> block) {
  final result = <String>[];
  final value = calloc<Pointer<Void>>();
  final length = calloc<Uint32>();
  final query = '\\VarFileInfo\\Translation'.toNativeUtf16();
  try {
    if (w32.VerQueryValue(block, query, value, length) != 0 && length.value >= 4) {
      final pairs = value.value.cast<Uint16>();
      for (var i = 0; i + 1 < length.value ~/ 2; i += 2) {
        result.add('${_hex4(pairs[i])}${_hex4(pairs[i + 1])}');
      }
    }
  } finally {
    calloc.free(value);
    calloc.free(length);
    malloc.free(query);
  }
  for (final common in const ['040904b0', '040904e4', '041904b0', '04090000']) {
    if (!result.contains(common)) result.add(common);
  }
  return result;
}

String? _query(Pointer<Uint8> block, String sub) {
  final value = calloc<Pointer<Void>>();
  final length = calloc<Uint32>();
  final query = sub.toNativeUtf16();
  try {
    if (w32.VerQueryValue(block, query, value, length) == 0 || length.value == 0 || value.value == nullptr) return null;
    return value.value.cast<Utf16>().toDartString();
  } finally {
    calloc.free(value);
    calloc.free(length);
    malloc.free(query);
  }
}

String _hex4(int value) => value.toRadixString(16).padLeft(4, '0');
