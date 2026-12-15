import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:loggy/loggy.dart';

final Loggy<InfraLogger> _loggy = Loggy<InfraLogger>('TunCleanupService');

/// Запуск `pnputil.exe`: код выхода и вывод (построчно, как есть). В тестах подменяется.
typedef PnpRunner = Future<({int exitCode, String output})> Function(List<String> args);

/// Windows: остатки TUN-адаптера прошлого сеанса («старый адаптер», W-1, 15.12.2026).
///
/// Что происходит. Wintun создаёт адаптер как программное устройство `SWD\WINTUN\{GUID}` (GUID считается от имени адаптера, `tun0` →
/// `{0DCCC63E-5622-3880-1E09-7CC9C46AD7B4}`), и убирает его, когда приложение закрывает адаптер само. Если процесс убит (`taskkill /F`
/// установщика, сбой, выключение питания), устройство остаётся в Windows НЕ ПРИСУТСТВУЮЩИМ («скрытым»): Диспетчер устройств показывает его
/// только с «Показать скрытые», `Get-NetAdapter` не видит вовсе. Следующий `WintunCreateAdapter` с тем же GUID получает это устройство
/// обратно, оно не запускается, и Wintun ждёт появления интерфейса ровно 15 с (`WaitForInterface`, `WaitForSingleObject(…, 15000)`,
/// wintun/api/adapter.c), после чего sing-tun отвечает `create adapter: Cannot create a file when that file already exists. | open
/// existing adapter: Element not found.` Wintun в этот момент сам удаляет неудачное устройство — вторая попытка проходит за доли секунды.
/// Прогон 2 тестировщика, 15.12.2026 16:05: попытка 1 — 15,5 с и ошибка, 16:05:38.672 в журнале Kernel-PnP «SWD\WINTUN\{0DCCC63E…}
/// удалено», 16:05:39 вторая попытка подключилась.
///
/// Что делаем: снимаем скрытые устройства `sing-tun Tunnel` через `pnputil` (Windows 10 2004+ / 11) ДО первого запуска ядра. Чужие
/// адаптеры не трогаем: только описание `sing-tun Tunnel` и только не присутствующие (`/disconnected`) или с ошибкой (`/problem`);
/// всё, что содержит `happ`, пропускается. Работающий адаптер (присутствует и без ошибки) не выбирается никогда.
class TunCleanupService {
  TunCleanupService({PnpRunner? runner, bool? isWindows}) : _run = runner ?? _runPnputil, _isWindows = isWindows ?? Platform.isWindows;

  /// Один на приложение: «до первого запуска ядра» считается на процесс.
  static final TunCleanupService instance = TunCleanupService();

  final PnpRunner _run;
  final bool _isWindows;
  Future<void>? _firstStart;

  /// Описание устройства, как его называет Wintun: `<тип туннеля> Tunnel`, тип у sing-tun — `sing-tun`.
  static const tunnelDescription = 'sing-tun Tunnel';

  /// Прежний вход, оставлен для вызова из `HiddifyCoreService` (число снятых устройств).
  static Future<int> cleanupStaleWindowsTunAdapters() => instance.cleanup();

  /// Снять скрытые устройства sing-tun. Возвращает число снятых; ничего не бросает.
  Future<int> cleanup() async {
    if (!_isWindows) return 0;
    try {
      final ids = <String>[];
      for (final filter in const ['/disconnected', '/problem']) {
        final r = await _run(['/enum-devices', filter, '/class', 'Net']);
        if (r.exitCode != 0) {
          _loggy.debug('pnputil /enum-devices $filter exit=${r.exitCode}');
          continue;
        }
        for (final id in parseStaleInstanceIds(r.output)) {
          if (!ids.any((x) => x.toLowerCase() == id.toLowerCase())) ids.add(id);
        }
      }
      var removed = 0;
      for (final id in ids) {
        final r = await _run(['/remove-device', id]);
        if (r.exitCode == 0) {
          removed++;
          _loggy.warning('removed a stale sing-tun device: $id');
        } else {
          // 3010 — «нужна перезагрузка»: устройство снято, Windows закончит после неё. Остальное — не получилось (pnputil старше 2004 и т. п.)
          _loggy.warning('could not remove a stale sing-tun device $id: pnputil exit=${r.exitCode}');
        }
      }
      return removed;
    } catch (e) {
      _loggy.warning('cleanup of stale sing-tun devices failed: $e');
      return 0;
    }
  }

  /// Один раз за запуск приложения, перед первым запуском ядра: остатки убитого сеанса (установщик, сбой) снимаются до того, как
  /// Wintun потратит 15 с на ожидание. Повторные вызовы возвращаются сразу. Не дольше [limit]: подключение не ждёт pnputil дольше.
  Future<void> cleanupBeforeFirstStart({Duration limit = const Duration(seconds: 8)}) {
    if (!_isWindows) return Future<void>.value();
    return _firstStart ??= cleanup().timeout(limit, onTimeout: () => 0).then((_) {});
  }

  /// Ошибка запуска ядра, которую даёт остаток прошлого адаптера (см. описание класса). Пример из журнала 15.12.2026:
  /// `start inbound/tun[tun-in]: configure tun interface: (create adapter: Cannot create a file when that file already exists. |
  /// open existing adapter: Element not found.)`. Прежняя форма (v0.1.37): `configure tun interface: The system cannot find the file
  /// specified`. «permission denied» (Android) и прочие сбои TUN сюда не относятся.
  static bool isStaleAdapterError(String? message) {
    if (message == null) return false;
    final m = message.toLowerCase();
    if (!m.contains('configure tun interface')) return false;
    return m.contains('already exists') || m.contains('open existing adapter') || m.contains('cannot find the file specified');
  }

  static final RegExp _instanceId = RegExp(
    r'SWD\\WINTUN\\\{[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\}',
    caseSensitive: false,
  );

  /// Идентификаторы устройств `sing-tun Tunnel` из вывода `pnputil /enum-devices …`. Вывод локализован (подписи на языке системы), поэтому
  /// разбор опирается только на то, что не переводится: вид `SWD\WINTUN\{GUID}` (регистр в выводе бывает `Wintun`) и описание
  /// `sing-tun Tunnel`. Устройство описывается блоком строк; блоки разделены пустой строкой, а блок без разделителя разрезается по строке с
  /// новым идентификатором. Блок, где встречается `happ`, пропускается (чужой клиент).
  @visibleForTesting
  static List<String> parseStaleInstanceIds(String output) {
    final result = <String>[];
    String? id;
    var isTun = false;
    var isHapp = false;

    void flush() {
      if (id != null && isTun && !isHapp && !result.any((x) => x.toLowerCase() == id!.toLowerCase())) result.add(id!);
      id = null;
      isTun = false;
      isHapp = false;
    }

    for (final raw in const LineSplitter().convert(output)) {
      final line = raw.trim();
      if (line.isEmpty) {
        flush();
        continue;
      }
      final m = _instanceId.firstMatch(line);
      if (m != null) {
        if (id != null) flush();
        id = m.group(0);
      }
      final lower = line.toLowerCase();
      if (lower.contains(tunnelDescription.toLowerCase())) isTun = true;
      if (lower.contains('happ')) isHapp = true;
    }
    flush();
    return result;
  }

  /// `%SystemRoot%\System32\pnputil.exe` по полному пути (приложение работает от администратора: имя из PATH не берём).
  static Future<({int exitCode, String output})> _runPnputil(List<String> args) async {
    final root = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final result = await Process.run(
      '$root\\System32\\pnputil.exe',
      args,
      stdoutEncoding: latin1, // вывод в кодовой странице системы: нужны только ASCII-части, latin1 не бросает на любых байтах
      stderrEncoding: latin1,
    ).timeout(const Duration(seconds: 6));
    return (exitCode: result.exitCode, output: '${result.stdout}\n${result.stderr}');
  }
}
