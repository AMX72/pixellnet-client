import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/hiddifycore/tun_cleanup_service.dart';

/// W-1 (15.12.2026): скрытый адаптер sing-tun убитого сеанса. Здесь — то, что можно проверить без Windows: что считать «нашим остатком»
/// (разбор вывода `pnputil`), как узнать ошибку запуска ядра, порядок вызовов `pnputil`. Службу ядра с повтором запуска проверяет
/// `core_stale_tun_retry_test.dart`; скрипт установщика — `scripts/check_installer.py` и прогон тестовой копии установщика.

/// Блок устройства как печатает `pnputil /enum-devices` (Windows 10 ru-RU, 19044; подписи — на языке системы, значения — нет).
String _device(String instance, String description, {String manufacturer = 'WireGuard LLC', String state = 'Отключено'}) =>
    [
      'ИД экземпляра:                $instance',
      'Описание устройства:         $description',
      'Имя класса:                 Net',
      'GUID класса:                 {4d36e972-e325-11ce-bfc1-08002be10318}',
      'Название изготовителя:$manufacturer',
      'Состояние:                     $state',
      'Имя драйвера:                oem21.inf',
    ].join('\r\n');

const _header = 'Служебная программа PnP (Майкрософт)';
const _ours = r'SWD\Wintun\{0DCCC63E-5622-3880-1E09-7CC9C46AD7B4}'; // tun0: наше имя, GUID — с живого ПК 15.12.2026
const _ours1 = r'SWD\WINTUN\{90E0BCC4-7C20-1AA9-391E-63A9B65C39D3}'; // pixellnet-tun (шаблон июля 2026), в верхнем регистре
const _happ = r'SWD\Wintun\{96393862-E9FD-E153-2267-F16A3E0139B8}'; // реальный скрытый Happ Tunnel с ПК владельца
const _happSingTun = r'SWD\Wintun\{66128046-79E1-40B7-1944-E23E7840BD92}'; // tun2 с описанием sing-tun, в блоке Happ
const _otherTun1 = r'SWD\Wintun\{28E250A9-5B51-79A3-C81A-DDBD57E6205D}'; // tun1: имя другого клиента sing-box, у нас такого нет
const _otherSingTun = r'SWD\Wintun\{5D10D2FA-BB2E-CDFF-8D93-8DC9E61B7C96}'; // имя `sing-tun`: по умолчанию у клиентов на sing-box
const _otherHappTun = r'SWD\Wintun\{3B253A93-D5B0-AA01-E5EA-7BE7744FEEEF}'; // `happ-tun`: прежний Happ с описанием sing-tun

String _join(List<String> blocks) => '${blocks.join('\r\n\r\n')}\r\n';

void main() {
  group('isStaleAdapterError: какую ошибку запуска ядра считаем остатком адаптера', () {
    test('строка из журнала 15.12.2026 (прогон 2, 0.1.108 поверх 0.1.105)', () {
      expect(
        TunCleanupService.isStaleAdapterError(
          'start inbound/tun[tun-in]: configure tun interface: (create adapter: Cannot create a file when that file already exists. '
          '| open existing adapter: Element not found.)',
        ),
        isTrue,
      );
    });

    test('прежняя форма (v0.1.37) и вариант с одним «open existing adapter»', () {
      expect(
        TunCleanupService.isStaleAdapterError('start inbound/tun[tun-in]: configure tun interface: The system cannot find the file specified.'),
        isTrue,
      );
      expect(TunCleanupService.isStaleAdapterError('configure tun interface: (open existing adapter: Element not found.)'), isTrue);
    });

    test('другие сбои TUN и чужие «already exists» — не остаток адаптера', () {
      expect(TunCleanupService.isStaleAdapterError('start inbound/tun[tun-in]: configure tun interface: permission denied'), isFalse);
      expect(TunCleanupService.isStaleAdapterError('start inbound/tun[tun-in]: configure tun interface: Access is denied.'), isFalse);
      expect(TunCleanupService.isStaleAdapterError('listen tcp 127.0.0.1:12334: bind: Only one usage of each socket address'), isFalse);
      expect(TunCleanupService.isStaleAdapterError('open /data/x.db: file already exists'), isFalse); // без «configure tun interface»
      expect(TunCleanupService.isStaleAdapterError(''), isFalse);
      expect(TunCleanupService.isStaleAdapterError(null), isFalse);
    });
  });

  group('parseStaleInstanceIds: что берём из вывода pnputil', () {
    test('наши скрытые sing-tun берём (любой регистр SWD\\WINTUN), Happ, чужое и не-туннели — нет', () {
      final output = _join([
        _header,
        _device(_ours, 'sing-tun Tunnel'),
        _device(_happ, 'Happ Tunnel'),
        _device(_ours1, 'sing-tun Tunnel'),
        _device(_happSingTun, 'sing-tun Tunnel', manufacturer: 'Happ Dev'),
        _device(_otherTun1, 'sing-tun Tunnel'),
        _device(_otherSingTun, 'sing-tun Tunnel'),
        _device(_otherHappTun, 'sing-tun Tunnel'),
        _device(r'SWD\MSRRAS\MS_PPPOEMINIPORT', 'WAN Miniport (PPPOE)', manufacturer: 'Microsoft'),
        _device(r'PCI\VEN_10EC&DEV_8168\4&33CF99DD&0&000A', 'Realtek PCIe GbE Family Controller', manufacturer: 'Realtek'),
      ]);
      expect(TunCleanupService.parseStaleInstanceIds(output), [_ours, _ours1]);
    });

    test('пустой вывод и «устройства не найдены» (на любом языке) — ничего', () {
      expect(TunCleanupService.parseStaleInstanceIds(''), isEmpty);
      expect(TunCleanupService.parseStaleInstanceIds('$_header\r\n\r\nВ системе не найдены устройства.\r\n'), isEmpty);
      expect(TunCleanupService.parseStaleInstanceIds('Microsoft PnP Utility\r\n\r\nNo devices were found on the system.\r\n'), isEmpty);
    });

    test('один и тот же идентификатор из двух списков — один раз', () {
      final output = _join([_header, _device(_ours, 'sing-tun Tunnel'), _device(_ours.toLowerCase(), 'sing-tun Tunnel')]);
      expect(TunCleanupService.parseStaleInstanceIds(output), [_ours]);
    });

    test('блоки без пустой строки между ними режутся по строке с новым идентификатором', () {
      final glued = '${_device(_ours, 'sing-tun Tunnel')}\r\n${_device(_happ, 'Happ Tunnel')}\r\n${_device(_ours1, 'sing-tun Tunnel')}\r\n';
      expect(TunCleanupService.parseStaleInstanceIds(glued), [_ours, _ours1]);
    });

    test('переводы строк LF и CRLF, строка вывода с пробелами по краям', () {
      final lf = _join([_header, _device(_ours, 'sing-tun Tunnel')]).replaceAll('\r\n', '\n');
      expect(TunCleanupService.parseStaleInstanceIds(lf), [_ours]);
      expect(TunCleanupService.parseStaleInstanceIds('  ИД экземпляра:  $_ours  \n  Описание:  sing-tun Tunnel  \n'), [_ours]);
    });

    test('описание без идентификатора и идентификатор без описания sing-tun — ничего', () {
      expect(TunCleanupService.parseStaleInstanceIds('Описание устройства:  sing-tun Tunnel\r\n'), isEmpty);
      expect(TunCleanupService.parseStaleInstanceIds(_device(_ours, 'Wintun Userspace Tunnel')), isEmpty);
      // не наш вид идентификатора: корневой Wintun старых версий и обрезанный GUID
      expect(TunCleanupService.parseStaleInstanceIds(_device(r'ROOT\WINTUN\0000', 'sing-tun Tunnel')), isEmpty);
      expect(TunCleanupService.parseStaleInstanceIds(_device(r'SWD\Wintun\{0DCCC63E-5622-3880}', 'sing-tun Tunnel')), isEmpty);
    });
  });

  group('GUID наших адаптеров (формула sing-tun generateGUIDByDeviceName)', () {
    test('tun0 даёт GUID устройства с ПК владельца, значения для остальных имён — по формуле MD5("wintun"+имя)', () {
      expect(TunCleanupService.wintunGuid('tun0'), '{0DCCC63E-5622-3880-1E09-7CC9C46AD7B4}', reason: r'SWD\WINTUN\{…} из журнала Kernel-PnP 15.12.2026');
      expect(TunCleanupService.wintunGuid('pixellnet-tun'), '{90E0BCC4-7C20-1AA9-391E-63A9B65C39D3}');
      expect(TunCleanupService.wintunGuid('tun1'), '{28E250A9-5B51-79A3-C81A-DDBD57E6205D}');
      expect(TunCleanupService.wintunGuid('sing-tun'), '{5D10D2FA-BB2E-CDFF-8D93-8DC9E61B7C96}');
    });

    test('наши имена: tun0 и pixellnet-tun; чужих имён по умолчанию (sing-tun, tun1, happ-tun) среди них нет', () {
      expect(TunCleanupService.ownAdapterNames, ['tun0', 'pixellnet-tun']);
      expect(TunCleanupService.ownInstanceGuids, {
        '{0DCCC63E-5622-3880-1E09-7CC9C46AD7B4}',
        '{90E0BCC4-7C20-1AA9-391E-63A9B65C39D3}',
      });
    });

    test('блок «sing-tun Tunnel» с чужим GUID не выбирается, с нашим — выбирается (тот же вид блока)', () {
      final foreign = _join([_header, _device(_otherTun1, 'sing-tun Tunnel'), _device(_otherSingTun, 'sing-tun Tunnel')]);
      expect(TunCleanupService.parseStaleInstanceIds(foreign), isEmpty);
      expect(TunCleanupService.parseStaleInstanceIds(_join([_header, _device(_ours, 'sing-tun Tunnel')])), [_ours]);
    });

    test('описание — второе условие: наш GUID с другим описанием не выбирается', () {
      expect(TunCleanupService.parseStaleInstanceIds(_join([_header, _device(_ours, 'Happ Tunnel')])), isEmpty);
      expect(TunCleanupService.parseStaleInstanceIds(_join([_header, _device(_ours, 'WireGuard Tunnel')])), isEmpty);
    });

    test('набор своих GUID можно сузить (проверка параметра): без tun0 остаётся один', () {
      final output = _join([_header, _device(_ours, 'sing-tun Tunnel'), _device(_ours1, 'sing-tun Tunnel')]);
      expect(TunCleanupService.parseStaleInstanceIds(output, ownGuids: {'{90e0bcc4-7c20-1aa9-391e-63a9b65c39d3}'}), [_ours1]);
    });
  });

  group('cleanup: порядок вызовов pnputil', () {
    late List<List<String>> calls;
    late Map<String, String> outputs; // фильтр → вывод
    late Map<String, int> removeCodes;

    Future<({int exitCode, String output})> run(List<String> args) async {
      calls.add(args);
      if (args.first == '/enum-devices') return (exitCode: 0, output: outputs[args[1]] ?? '');
      if (args.first == '/remove-device') return (exitCode: removeCodes[args[1]] ?? 0, output: '');
      return (exitCode: 87, output: '');
    }

    setUp(() {
      calls = [];
      outputs = {};
      removeCodes = {};
    });

    test('сначала /disconnected, потом /problem по классу Net; снимается каждое найденное один раз', () async {
      outputs['/disconnected'] = _join([_header, _device(_ours, 'sing-tun Tunnel'), _device(_happ, 'Happ Tunnel')]);
      outputs['/problem'] = _join([_header, _device(_ours, 'sing-tun Tunnel'), _device(_ours1, 'sing-tun Tunnel')]);
      final removed = await TunCleanupService(runner: run, isWindows: true).cleanup();

      expect(removed, 2);
      expect(calls, [
        ['/enum-devices', '/disconnected', '/class', 'Net'],
        ['/enum-devices', '/problem', '/class', 'Net'],
        ['/remove-device', _ours],
        ['/remove-device', _ours1],
      ]);
    });

    test('ничего не найдено — ни одного /remove-device', () async {
      final removed = await TunCleanupService(runner: run, isWindows: true).cleanup();
      expect(removed, 0);
      expect(calls.where((c) => c.first == '/remove-device'), isEmpty);
    });

    test('Happ, чужой sing-tun и работающий адаптер не трогаем: /remove-device только для того, что нашёл разбор', () async {
      outputs['/disconnected'] = _join([
        _header,
        _device(_happ, 'Happ Tunnel'),
        _device(_happSingTun, 'sing-tun Tunnel', manufacturer: 'Happ Dev'),
        _device(_otherTun1, 'sing-tun Tunnel'), // чужой GUID при нашем описании
      ]);
      expect(await TunCleanupService(runner: run, isWindows: true).cleanup(), 0);
      expect(calls.map((c) => c.first).toSet(), {'/enum-devices'});
    });

    test('pnputil старше Windows 10 2004 (список не выдаёт кода 0) — тихо ничего, без исключения', () async {
      Future<({int exitCode, String output})> old(List<String> args) async {
        calls.add(args);
        return (exitCode: 87, output: 'Usage: pnputil ...');
      }

      expect(await TunCleanupService(runner: old, isWindows: true).cleanup(), 0);
      expect(calls.map((c) => c.first).toSet(), {'/enum-devices'});
    });

    test('/remove-device не удался — не считается снятым, остальные снимаются', () async {
      outputs['/disconnected'] = _join([_header, _device(_ours, 'sing-tun Tunnel'), _device(_ours1, 'sing-tun Tunnel')]);
      removeCodes[_ours] = 5; // отказано в доступе
      expect(await TunCleanupService(runner: run, isWindows: true).cleanup(), 1);
      expect(calls.where((c) => c.first == '/remove-device').map((c) => c[1]), [_ours, _ours1]);
    });

    test('pnputil бросает исключение или не запускается — cleanup() не бросает', () async {
      Future<({int exitCode, String output})> boom(List<String> args) => throw StateError('нет pnputil');
      expect(await TunCleanupService(runner: boom, isWindows: true).cleanup(), 0);
    });

    test('не Windows — pnputil не вызывается вовсе', () async {
      final service = TunCleanupService(runner: run, isWindows: false);
      expect(await service.cleanup(), 0);
      await service.cleanupBeforeFirstStart();
      expect(calls, isEmpty);
    });
  });

  group('cleanupBeforeFirstStart: один раз за запуск приложения', () {
    test('повторные вызовы не запускают pnputil снова, параллельные ждут один и тот же запуск', () async {
      var enumerations = 0;
      Future<({int exitCode, String output})> run(List<String> args) async {
        if (args.first == '/enum-devices') enumerations++;
        return (exitCode: 0, output: '');
      }

      final service = TunCleanupService(runner: run, isWindows: true);
      await Future.wait([service.cleanupBeforeFirstStart(), service.cleanupBeforeFirstStart()]);
      await service.cleanupBeforeFirstStart();
      expect(enumerations, 2, reason: 'два списка (/disconnected и /problem) — ровно один проход');
    });

    test('pnputil завис — подключение ждёт не дольше срока', () async {
      final never = Completer<({int exitCode, String output})>();
      final service = TunCleanupService(runner: (_) => never.future, isWindows: true);
      final sw = Stopwatch()..start();
      await service.cleanupBeforeFirstStart(limit: const Duration(milliseconds: 80));
      expect(sw.elapsedMilliseconds, lessThan(2000));
    });
  });
}
