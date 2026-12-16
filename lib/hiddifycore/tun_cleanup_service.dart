import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show md5;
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
/// Что делаем: снимаем скрытые устройства через `pnputil` (Windows 10 2004+ / 11) ДО первого запуска ядра. Чужие адаптеры не трогаем.
/// Устройство берётся, только если выполнены ВСЕ условия: (1) его GUID — один из вычисленных от НАШИХ имён адаптера
/// ([ownAdapterNames], формула sing-tun — [wintunGuid]); (2) описание `sing-tun Tunnel`; (3) оно не присутствует (`/disconnected`)
/// или с ошибкой (`/problem`); (4) в его блоке вывода нет `happ`. Описание само по себе ничего не значит: `sing-tun Tunnel` — это
/// тип туннеля sing-tun у ВСЕХ клиентов на sing-box (и у прежних версий Happ), а `pnputil` имя адаптера не печатает. Работающий
/// адаптер (присутствует и без ошибки) не выбирается никогда.
class TunCleanupService {
  TunCleanupService({PnpRunner? runner, bool? isWindows}) : _run = runner ?? _runPnputil, _isWindows = isWindows ?? Platform.isWindows;

  /// Один на приложение: «до первого запуска ядра» считается на процесс.
  static final TunCleanupService instance = TunCleanupService();

  final PnpRunner _run;
  final bool _isWindows;
  Future<void>? _firstStart;

  /// Описание устройства, как его называет Wintun: `<тип туннеля> Tunnel`, тип у sing-tun — `sing-tun`.
  static const tunnelDescription = 'sing-tun Tunnel';

  /// Имена, под которыми НАШЕ приложение создавало TUN-адаптер на Windows (по коду и истории, 15.12.2026):
  /// - `tun0` — с ядром Hiddify 5.x (0.1.x): в конфиге `interface_name` не задан (`hiddify-core/v2/config/builder.go:528-543`), sing-tun
  ///   берёт `tun` + первый свободный номер (`CalculateInterfaceName`), на живом ПК это `tun0` (журнал прогона 2, 15.12.2026);
  /// - `pixellnet-tun` — шаблон конфига июля 2026 (v0.0.5+, CHANGELOG «12:15 template interface_name: sing-tun → pixellnet-tun»).
  /// Не включены: `sing-tun` (имя по умолчанию в старых шаблонах, его делят с нами другие клиенты и Happ), `tun1…` (появляется только
  /// когда `tun0` занят другим клиентом sing-box: устройство может быть чужим). Новое имя адаптера у приложения — сюда и в установщик
  /// (`installer/pixellnet.iss`, `OwnTunName*`), иначе скрытый остаток под новым именем не снимется (повтор запуска останется).
  static const ownAdapterNames = ['tun0', 'pixellnet-tun'];

  /// GUID наших устройств: `{0DCCC63E-5622-3880-1E09-7CC9C46AD7B4}` (`tun0`), `{90E0BCC4-7C20-1AA9-391E-63A9B65C39D3}` (`pixellnet-tun`).
  static final Set<String> ownInstanceGuids = {for (final name in ownAdapterNames) wintunGuid(name)};

  /// GUID устройства Wintun для имени адаптера — как в sing-tun (`tun_windows.go`, v0.9.7-0.20261023115453-611d83b7a57b, который
  /// берёт hiddify-core 5.9.1):
  /// ```go
  /// func generateGUIDByDeviceName(name string) *windows.GUID {
  ///     hash := md5.New()
  ///     hash.Write([]byte("wintun"))
  ///     hash.Write([]byte(name))
  ///     sum := hash.Sum(nil)
  ///     return (*windows.GUID)(unsafe.Pointer(&sum[0]))
  /// }
  /// ```
  /// 16 байт суммы лежат в структуре GUID как есть: `Data1` (4 байта) и `Data2`, `Data3` (по 2) — little-endian, `Data4` — подряд.
  /// Сверено: для `tun0` выходит `{0DCCC63E-5622-3880-1E09-7CC9C46AD7B4}` — устройство `SWD\WINTUN\{…}` на ПК владельца (15.12.2026).
  static String wintunGuid(String name) {
    final d = md5.convert(utf8.encode('wintun$name')).bytes;
    String hex(Iterable<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join().toUpperCase();
    return '{${hex(d.sublist(0, 4).reversed)}-${hex(d.sublist(4, 6).reversed)}-${hex(d.sublist(6, 8).reversed)}'
        '-${hex(d.sublist(8, 10))}-${hex(d.sublist(10, 16))}}';
  }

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
  /// новым идентификатором. Берётся только устройство с GUID из [ownGuids] (по умолчанию [ownInstanceGuids]) и описанием `sing-tun
  /// Tunnel`; блок, где встречается `happ`, пропускается.
  @visibleForTesting
  static List<String> parseStaleInstanceIds(String output, {Set<String>? ownGuids}) {
    final own = {for (final g in ownGuids ?? ownInstanceGuids) g.toUpperCase()};
    final result = <String>[];
    String? id;
    var isTun = false;
    var isHapp = false;

    void flush() {
      final found = id;
      if (found != null && isTun && !isHapp && own.contains(found.substring(found.lastIndexOf('{')).toUpperCase())) {
        if (!result.any((x) => x.toLowerCase() == found.toLowerCase())) result.add(found);
      }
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
