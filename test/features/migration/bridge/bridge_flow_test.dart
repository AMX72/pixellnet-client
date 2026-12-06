import 'dart:io' show FileSystemException, OSError;

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/migration/bridge/bridge_flow.dart';
import 'package:hiddify/features/migration/bridge/bridge_manifest.dart';

/// T-027, шаг 3: путь человека на экране перехода моста. Телефон, сеть и диск — подставные; что система ответила, то и есть правда.
/// Проверяются правила, ради которых экран сделан: файл проверяется ДО установщика, отмена — не ошибка, место и разрешение
/// проверяются раньше скачивания, «PXLLNET установлен» только если подпись наша.
class _Phone implements BridgeFlowPlatform {
  bool canInstall = true;
  bool alwaysOn = false;
  int? free = 1000 * 1024 * 1024;
  bool verifyOk = true;
  bool verifyThrows = false;

  /// Версия из самого файла (по данным системы); по умолчанию — та, что в `latest.json`.
  String? verifyVersion = '0.1.107';
  bool launchOk = true;
  BridgePeer peerNow = const BridgePeer(installed: false, trusted: false);
  final files = <String>{};
  final calls = <String>[];
  int peerAsked = 0;

  /// Через сколько вопросов «стоит ли новое?» оно «появляется» (null — не появляется).
  int? peerAppearsAfter;

  @override
  Future<bool> canInstallPackages() async => canInstall;
  @override
  Future<void> openInstallSettings() async => calls.add('settings');
  @override
  Future<bool> alwaysOnBlocking() async => alwaysOn;
  @override
  Future<void> openVpnSettings() async => calls.add('vpn-settings');
  @override
  Future<String> downloadDir() async => '/updates';
  @override
  Future<int?> freeBytes(String dir) async => free;
  @override
  Future<ApkCheck> verifyApk(String path) async {
    calls.add('verify');
    if (verifyThrows) throw StateError('boom');
    if (!verifyOk) files.remove(path); // Kotlin удаляет плохой файл
    return ApkCheck(ok: verifyOk, verdict: verifyOk ? 'ok' : 'wrong_signature', versionName: verifyVersion);
  }

  @override
  Future<bool> fileExists(String path) async => files.contains(path);
  @override
  Future<void> deleteFile(String path) async {
    calls.add('delete');
    files.remove(path);
  }

  @override
  Future<bool> launchInstaller(String path) async {
    calls.add('installer');
    return launchOk;
  }

  @override
  Future<BridgePeer> peer() async {
    peerAsked++;
    final after = peerAppearsAfter;
    if (after != null && peerAsked > after) return const BridgePeer(installed: true, trusted: true);
    return peerNow;
  }

  @override
  Future<bool> openPeer() async {
    calls.add('open-peer');
    return true;
  }
}

class _Net implements BridgeDownloader {
  _Net(this.phone);
  final _Phone phone;
  int downloads = 0;
  Object? error;

  /// Что сделать посреди скачивания (после первого сообщения о ходе): например, нажать «Отменить».
  void Function()? midway;

  @override
  Future<String> download(BridgeOffer offer, {required String dir, void Function(double)? onProgress, bool Function()? isCancelled}) async {
    downloads++;
    if (error != null) throw error!;
    onProgress?.call(0.5);
    midway?.call();
    if (isCancelled?.call() ?? false) throw const BridgeDownloadCancelled();
    final path = '$dir/pxllnet-${offer.version}.apk';
    phone.files.add(path);
    return path;
  }
}

const _offer = BridgeOffer(
  version: '0.1.107',
  package: 'com.pxllnet.app',
  file: 'pxllnet-0.1.107-app-arm64-v8a-release.apk',
  sha256: '0000000000000000000000000000000000000000000000000000000000000000',
  size: 57000000,
);

({BridgeFlow flow, _Phone phone, _Net net}) _make({int maxPolls = 3}) {
  final phone = _Phone();
  final net = _Net(phone);
  final flow = BridgeFlow(
    offer: _offer,
    platform: phone,
    downloader: net,
    maxPolls: maxPolls,
    delay: (_) async {}, // без настоящих пауз
  );
  return (flow: flow, phone: phone, net: net);
}

void main() {
  group('путь до окна установки', () {
    test('всё хорошо: скачали, проверили файл, и только потом даём нажать «Установить»', () async {
      final r = _make();
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.ready);
      expect(r.phone.calls, ['verify']);
      expect(r.net.downloads, 1);
    });

    test('файл не прошёл проверку (чужой пакет или подпись): установщик не открывается никогда', () async {
      final r = _make()..phone.verifyOk = false;
      await r.flow.start();
      expect(r.flow.state, const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.badFile));
      await r.flow.install(); // даже если нажать «установить» дальше
      expect(r.phone.calls.where((c) => c == 'installer'), isEmpty);
    });

    test('проверка файла упала с ошибкой — это тоже «не прошёл», а не «ладно, ставим»', () async {
      final r = _make()..phone.verifyThrows = true;
      await r.flow.start();
      expect(r.flow.state.failure, BridgeFailure.badFile);
      expect(r.phone.calls.where((c) => c == 'installer'), isEmpty);
      expect(r.phone.files, isEmpty);
    });

    test('нет разрешения на установку: 55 МБ не качаем, показываем П6', () async {
      final r = _make()..phone.canInstall = false;
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.needPermission);
      expect(r.flow.state.permissionManual, isFalse);
      expect(r.net.downloads, 0);
    });

    test('вернулись из настроек с разрешением — дальше всё продолжается само', () async {
      final r = _make()..phone.canInstall = false;
      await r.flow.start();
      r.phone.canInstall = true;
      await r.flow.onResumed();
      expect(r.flow.state.step, BridgeStep.ready);
      expect(r.net.downloads, 1);
    });

    test('вернулись, а разрешения нет — текст «нажмите «Ещё раз»» (allowTextManual), и «Ещё раз» работает', () async {
      final r = _make()..phone.canInstall = false;
      await r.flow.start();
      await r.flow.onResumed();
      expect(r.flow.state, const BridgeFlowState(BridgeStep.needPermission, permissionManual: true));
      expect(r.net.downloads, 0);
      r.phone.canInstall = true;
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.ready);
    });

    test('мало места: говорим, сколько ещё нужно, и не качаем', () async {
      final r = _make()..phone.free = 100 * 1024 * 1024;
      await r.flow.start();
      expect(r.flow.state, const BridgeFlowState(BridgeStep.noSpace, missingMb: 150));
      expect(r.net.downloads, 0);
    });

    test('места ровно столько, сколько нужно — качаем', () async {
      final r = _make()..phone.free = BridgeFlow.defaultRequiredBytes;
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.ready);
    });

    test('свободное место не узнали — не блокируем, качаем', () async {
      final r = _make()..phone.free = null;
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.ready);
    });

    test('место кончилось уже при записи: «освободите около N МБ», а не «не получилось»', () async {
      final r = _make();
      r.net.error = const FileSystemException('write', '/updates/x.apk', OSError('No space left on device', 28));
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.noSpace);
      expect(r.flow.state.approx, isTrue);
      expect(r.flow.state.missingMb, 250);
    });

    test('обрыв и прочие ошибки скачивания — «не получилось» (П10)', () async {
      final r = _make();
      r.net.error = Exception('HTTP 500');
      await r.flow.start();
      expect(r.flow.state, const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.download));
    });

    test('Р-3: версия внутри файла не та, что в latest.json (настоящий, но старый файл) — не принимаем, установщик не открывается', () async {
      for (final v in <String?>['0.1.100', '0.1.107-rc1', '', null]) {
        final r = _make()..phone.verifyVersion = v;
        await r.flow.start();
        expect(r.flow.state, const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.badFile), reason: '$v');
        await r.flow.install();
        expect(r.phone.calls.where((c) => c == 'installer'), isEmpty, reason: '$v');
        expect(r.phone.files, isEmpty, reason: 'плохой файл удалён: $v');
      }
    });

    test('«Отменить» во время скачивания возвращает на экран предложения; проверка файла и установщик не запускаются', () async {
      final r = _make();
      r.net.midway = r.flow.cancelDownload; // человек нажал «Отменить», когда качалось
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.offer);
      expect(r.phone.calls, isEmpty);
    });

    test('«Отменить» до начала скачивания ничего не отменяет (кнопка есть только во время загрузки)', () async {
      final r = _make();
      r.flow.cancelDownload();
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.ready);
    });

    test('новое приложение уже стоит и подпись наша — сразу П11, ничего не качаем', () async {
      final r = _make()..phone.peerNow = const BridgePeer(installed: true, trusted: true);
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.installed);
      expect(r.net.downloads, 0);
    });

    test('под нашим именем стоит чужое приложение — не ставим поверх и не говорим «установлено»', () async {
      final r = _make()..phone.peerNow = const BridgePeer(installed: true, trusted: false);
      await r.flow.start();
      expect(r.flow.state, const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.installer));
      expect(r.net.downloads, 0);
      expect(r.phone.calls.where((c) => c == 'installer'), isEmpty);
    });

    test('«Постоянная сеть» с блокировкой у старого: сначала П12, не качаем; выключили — продолжается', () async {
      final r = _make()..phone.alwaysOn = true;
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.alwaysOn);
      expect(r.net.downloads, 0);
      await r.flow.onResumed(); // всё ещё включена
      expect(r.flow.state.step, BridgeStep.alwaysOn);
      r.phone.alwaysOn = false;
      await r.flow.onResumed();
      expect(r.flow.state.step, BridgeStep.ready);
    });
  });

  group('установка и ожидание пакета', () {
    Future<({BridgeFlow flow, _Phone phone, _Net net})> ready() async {
      final r = _make();
      await r.flow.start();
      expect(r.flow.state.step, BridgeStep.ready);
      return r;
    }

    test('Р-3: перед окном установки файл проверяется ЕЩЁ РАЗ; подмена за время чтения предупреждения не доходит до установщика', () async {
      final r = await ready();
      expect(r.phone.calls, ['verify']);
      r.phone.verifyOk = false; // между «файл проверен» и «Установить» файл подменили
      await r.flow.install();
      expect(r.flow.state, const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.badFile));
      expect(r.phone.calls.where((c) => c == 'installer'), isEmpty);
      expect(r.phone.files, isEmpty);
    });

    test('Р-3: вторая проверка идёт каждый раз — и при «Установить снова» после отмены', () async {
      final r = await ready();
      await r.flow.install();
      await r.flow.onResumed();
      expect(r.flow.state.step, BridgeStep.cancelled);
      r.phone.verifyVersion = '0.1.100'; // пока человек думал, подсунули старый настоящий файл
      await r.flow.install();
      expect(r.flow.state.failure, BridgeFailure.badFile);
      expect(r.phone.calls.where((c) => c == 'installer').length, 1, reason: 'второй раз установщик не открыт');
    });

    test('Р-3: проверка перед окном установки, а не вместо проверки после скачивания: порядок verify, verify, installer', () async {
      final r = await ready();
      await r.flow.install();
      expect(r.phone.calls, ['verify', 'verify', 'installer']);
    });

    test('окно установки открыто → пакет появился → «установлен», скачанный файл удалён', () async {
      final r = await ready();
      await r.flow.install();
      expect(r.flow.state.step, BridgeStep.installing);
      r.phone.peerNow = const BridgePeer(installed: true, trusted: true);
      await r.flow.onResumed();
      expect(r.flow.state.step, BridgeStep.installed);
      expect(r.phone.calls, containsAllInOrder(['verify', 'installer', 'delete']));
      expect(r.phone.files, isEmpty);
    });

    test('пакет появился, пока человек ещё в окне установки: слежение само переводит в «установлен»', () async {
      final r = await ready();
      r.phone.peerAppearsAfter = 1;
      await r.flow.install();
      for (var i = 0; i < 20 && r.flow.state.step != BridgeStep.installed; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(r.flow.state.step, BridgeStep.installed);
    });

    test('«Отмена» в системном окне — не ошибка: экран «Установка отменена», без failed', () async {
      final r = await ready();
      await r.flow.install();
      await r.flow.onResumed(); // вернулись, пакета нет
      expect(r.flow.state.step, BridgeStep.cancelled);
      expect(r.flow.state.failure, isNull);
    });

    test('после отмены «Установить снова» открывает окно ещё раз БЕЗ повторного скачивания', () async {
      final r = await ready();
      await r.flow.install();
      await r.flow.onResumed();
      expect(r.flow.state.step, BridgeStep.cancelled);
      await r.flow.install();
      expect(r.flow.state.step, BridgeStep.installing);
      expect(r.net.downloads, 1);
      expect(r.phone.calls.where((c) => c == 'installer').length, 2);
    });

    test('пакет появился с чужой подписью — это не «установлено»', () async {
      final r = await ready();
      await r.flow.install();
      r.phone.peerNow = const BridgePeer(installed: true, trusted: false);
      await r.flow.onResumed();
      expect(r.flow.state.step, BridgeStep.cancelled);
    });

    test('установщик не открылся — «не получилось» (П10)', () async {
      final r = await ready();
      r.phone.launchOk = false;
      await r.flow.install();
      expect(r.flow.state, const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.installer));
    });

    test('файл пропал (очистили память) — «Установить» начинает сначала, а не падает', () async {
      final r = await ready();
      r.phone.files.clear();
      await r.flow.install();
      expect(r.net.downloads, 2);
      expect(r.flow.state.step, BridgeStep.ready);
    });

    test('«Позже» после отмены возвращает в исходное; во время скачивания и установки — нет', () async {
      final r = await ready();
      await r.flow.install();
      r.flow.reset();
      expect(r.flow.state.step, BridgeStep.installing);
      await r.flow.onResumed();
      r.flow.reset();
      expect(r.flow.state.step, BridgeStep.offer);
    });
  });

  group('экран только что открыли', () {
    test('новое приложение уже стоит — сразу «установлен» (с него можно закрыть экран на главный)', () async {
      final r = _make()..phone.peerNow = const BridgePeer(installed: true, trusted: true);
      await r.flow.refreshPeer();
      expect(r.flow.state.step, BridgeStep.installed);
      expect(r.phone.calls, isEmpty, reason: 'файл не трогаем, ничего не удаляем');
    });

    test('не стоит или чужое — остаёмся на предложении', () async {
      final a = _make();
      await a.flow.refreshPeer();
      expect(a.flow.state.step, BridgeStep.offer);
      final b = _make()..phone.peerNow = const BridgePeer(installed: true, trusted: false);
      await b.flow.refreshPeer();
      expect(b.flow.state.step, BridgeStep.offer);
    });
  });

  group('состояние', () {
    test('равенство и текст не теряют полей', () {
      const a = BridgeFlowState(BridgeStep.noSpace, missingMb: 3, approx: true);
      expect(a, const BridgeFlowState(BridgeStep.noSpace, missingMb: 3, approx: true));
      expect(a == const BridgeFlowState(BridgeStep.noSpace, missingMb: 3), isFalse);
      expect(a == const BridgeFlowState(BridgeStep.noSpace, missingMb: 4, approx: true), isFalse);
      expect(const BridgeFlowState(BridgeStep.needPermission, permissionManual: true) == const BridgeFlowState(BridgeStep.needPermission), isFalse);
      expect(a.toString(), contains('approx: true'));
    });

    test('по умолчанию — предложение, 250 МБ нужно', () {
      expect(_make().flow.state.step, BridgeStep.offer);
      expect(BridgeFlow.defaultRequiredBytes, 250 * 1024 * 1024);
    });
  });
}
