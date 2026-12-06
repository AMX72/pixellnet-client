// T-027, шаг 3 (А2.7) — сам путь человека на экране перехода: проверить место и разрешение, скачать, проверить файл, поставить,
// дождаться пакета. Проект переезда 3.3 п. 2–4; тексты экранов — психолог текстов, 06.12 (teksty-perehoda-2026-12-06.md).
//
// Чистая логика: система (канал Kotlin), сеть и диск приходят через интерфейсы — тесты с подставными, без Android.
//
// Главные правила (каждое держит тест):
//  - файл до установки проверяется (пакет и подпись); не прошёл — установщик НЕ открывается;
//  - «Отмена» в окне установки — не ошибка: возвращаем на экран с «Установить снова»;
//  - нет разрешения на установку — не скачиваем 55 МБ впустую; вернулись из настроек — продолжаем сами;
//  - мало места — говорим, сколько ещё нужно, и не качаем;
//  - после установки новое приложение должно быть НАШЕ (подпись), иначе «установлено» не показываем.
import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:flutter/foundation.dart';
import 'package:hiddify/features/migration/bridge/bridge_manifest.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

enum BridgeStep {
  /// Предложение (П1/П4): ничего не начато.
  offer,

  /// У моста включена «Постоянная сеть» с блокировкой: после перехода интернета не будет, пока её не выключить (П12, риск Р-6).
  alwaysOn,

  /// Нет разрешения «установка неизвестных приложений» (П6).
  needPermission,

  /// Не хватает места (П5).
  noSpace,

  /// Скачиваем (П7).
  downloading,

  /// Файл скачан и проверен: «Мы проверили файл: он от нас» и кнопка «Установить» (П8).
  ready,

  /// Окно установки открыто, ждём пакет.
  installing,

  /// Новое приложение стоит и подпись наша (П11).
  installed,

  /// Человек отменил установку или она не состоялась: не ошибка (П9).
  cancelled,

  /// Не получилось: скачивание, файл не тот, установщик не открылся (П10).
  failed,
}

enum BridgeFailure { download, badFile, installer }

@immutable
final class BridgeFlowState {
  const BridgeFlowState(this.step, {this.progress = 0, this.missingMb = 0, this.approx = false, this.permissionManual = false, this.failure});

  final BridgeStep step;

  /// 0…1, пока [BridgeStep.downloading].
  final double progress;

  /// Сколько МБ не хватает, пока [BridgeStep.noSpace].
  final int missingMb;

  /// Число в [missingMb] приблизительное (место посчитать не удалось, телефон сказал «нет места» при записи): текст «около».
  final bool approx;

  /// Человек уже возвращался из настроек, а разрешения всё нет: текст «вернитесь сюда и нажмите «Ещё раз»» (установка сама не продолжится).
  final bool permissionManual;
  final BridgeFailure? failure;

  @override
  bool operator ==(Object other) =>
      other is BridgeFlowState &&
      other.step == step &&
      other.progress == progress &&
      other.missingMb == missingMb &&
      other.approx == approx &&
      other.permissionManual == permissionManual &&
      other.failure == failure;

  @override
  int get hashCode => Object.hash(step, progress, missingMb, approx, permissionManual, failure);

  @override
  String toString() =>
      'BridgeFlowState($step, progress: $progress, missingMb: $missingMb, approx: $approx, permissionManual: $permissionManual, failure: $failure)';
}

/// Второе приложение пары по данным системы.
@immutable
final class BridgePeer {
  const BridgePeer({required this.installed, required this.trusted});
  final bool installed;

  /// Подпись — наша (v3).
  final bool trusted;
}

@immutable
final class ApkCheck {
  const ApkCheck({required this.ok, this.verdict = '', this.versionName});
  final bool ok;
  final String verdict;

  /// `versionName` из самого файла (по данным системы). Должна совпасть с версией в `latest.json`: иначе это не тот файл
  /// (например, настоящий, но старый — откат на прежний выпуск с нашей же подписью).
  final String? versionName;
}

/// Всё, что нужно потоку от телефона.
abstract interface class BridgeFlowPlatform {
  Future<bool> canInstallPackages();
  Future<void> openInstallSettings();

  /// «Постоянная сеть» у моста включена и блокирует интернет без неё (Kotlin `always_on_info`; не прочиталось — false).
  Future<bool> alwaysOnBlocking();
  Future<void> openVpnSettings();

  /// Каталог для файла (создан).
  Future<String> downloadDir();

  /// Свободно байт там, куда качаем; null — узнать не удалось (тогда не блокируем).
  Future<int?> freeBytes(String dir);

  /// getPackageArchiveInfo: пакет и подпись; не прошёл — файл уже удалён.
  Future<ApkCheck> verifyApk(String path);
  Future<bool> fileExists(String path);
  Future<void> deleteFile(String path);

  /// Открыть системное окно установки; false — не открылось.
  Future<bool> launchInstaller(String path);
  Future<BridgePeer> peer();
  Future<bool> openPeer();
}

/// Исключение «человек нажал Отменить во время скачивания».
class BridgeDownloadCancelled implements Exception {
  const BridgeDownloadCancelled();
}

abstract interface class BridgeDownloader {
  /// Скачивает [offer] в [dir], проверяя размер и SHA-256; возвращает путь. [isCancelled] опрашивается во время загрузки.
  Future<String> download(
    BridgeOffer offer, {
    required String dir,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  });
}

class BridgeFlow extends StateNotifier<BridgeFlowState> {
  BridgeFlow({
    required this.offer,
    required this.platform,
    required this.downloader,
    this.requiredBytes = defaultRequiredBytes,
    this.pollEvery = const Duration(seconds: 3),
    this.maxPolls = 100,
    this.resumeGrace = const Duration(seconds: 8),
    this.resumeStep = const Duration(seconds: 1),
    Future<void> Function(Duration)? delay,
  }) : _delay = delay ?? ((d) => Future<void>.delayed(d)),
       super(const BridgeFlowState(BridgeStep.offer));

  /// Около 250 МБ: файл 55 МБ плюс распаковка библиотек нового приложения около 135 МБ (проект переезда 3.3 п. 2; оценка по CHANGELOG 26.11).
  static const int defaultRequiredBytes = 250 * 1024 * 1024;
  static const int _mb = 1024 * 1024;

  final BridgeOffer offer;
  final BridgeFlowPlatform platform;
  final BridgeDownloader downloader;
  final int requiredBytes;
  final Duration pollEvery;
  final int maxPolls;
  final Duration resumeGrace;
  final Duration resumeStep;
  final Future<void> Function(Duration) _delay;

  bool _busy = false;
  bool _cancel = false;
  String? _verifiedPath;

  void _emit(BridgeFlowState s) {
    if (mounted && state != s) state = s;
  }

  /// «Установить PXLLNET» / «Повторить»: проверки, скачивание, проверка файла. Заканчивается на [BridgeStep.ready] (или раньше).
  Future<void> start() async {
    if (_busy) return;
    _busy = true;
    _cancel = false;
    try {
      await _prepareAndDownload();
    } finally {
      _busy = false;
    }
  }

  Future<void> _prepareAndDownload() async {
    // 0. Уже стоит (человек поставил сам или в прошлый раз)?
    final peer = await platform.peer();
    if (peer.installed) {
      if (peer.trusted) {
        await _finishInstalled();
      } else {
        // чужая подпись под нашим именем: не трогаем и не ставим поверх
        _emit(const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.installer));
      }
      return;
    }

    // 0а. Р-6: «Постоянная сеть» + блокировка у старого — после перехода интернета не будет. Сначала её выключают (П12).
    if (await platform.alwaysOnBlocking()) {
      _emit(const BridgeFlowState(BridgeStep.alwaysOn));
      return;
    }

    // 1. Разрешение на установку — раньше скачивания: 55 МБ впустую не качаем.
    if (!await platform.canInstallPackages()) {
      _emit(BridgeFlowState(BridgeStep.needPermission, permissionManual: state.permissionManual));
      return;
    }

    // 2. Уже скачанный и проверенный файл — не качаем второй раз (после «Отмены» докачка полного файла дала бы ошибку 416).
    final known = _verifiedPath;
    if (known != null && await platform.fileExists(known)) {
      _emit(const BridgeFlowState(BridgeStep.ready));
      return;
    }
    _verifiedPath = null;

    // 3. Место.
    final dir = await platform.downloadDir();
    final free = await platform.freeBytes(dir);
    if (free != null && free < requiredBytes) {
      _emit(BridgeFlowState(BridgeStep.noSpace, missingMb: ((requiredBytes - free) / _mb).ceil()));
      return;
    }

    // 4. Скачивание.
    _emit(const BridgeFlowState(BridgeStep.downloading));
    final String path;
    try {
      path = await downloader.download(
        offer,
        dir: dir,
        onProgress: (p) => _emit(BridgeFlowState(BridgeStep.downloading, progress: p.clamp(0, 1).toDouble())),
        isCancelled: () => _cancel,
      );
    } on BridgeDownloadCancelled {
      _emit(const BridgeFlowState(BridgeStep.offer));
      return;
    } catch (e) {
      // Место кончилось уже при записи (точно посчитать не вышло): говорим «около», а не «не получилось»
      if (e is FileSystemException && e.osError?.errorCode == 28) {
        _emit(BridgeFlowState(BridgeStep.noSpace, missingMb: (requiredBytes / _mb).ceil(), approx: true));
        return;
      }
      _emit(const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.download));
      return;
    }
    if (_cancel) {
      _emit(const BridgeFlowState(BridgeStep.offer));
      return;
    }

    // 5. ПРОВЕРКА ФАЙЛА до установщика: пакет, подпись и версия. Не прошёл — установщик не открывается никогда.
    if (!await _fileIsOurs(path)) {
      _emit(const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.badFile));
      return;
    }
    _verifiedPath = path;
    _emit(const BridgeFlowState(BridgeStep.ready));
  }

  /// Пакет и подпись файла — наши (проверяет Kotlin по `getPackageArchiveInfo`), и версия внутри файла равна версии в `latest.json`
  /// (ревью безопасности Р-3: без этого настоящий, но старый файл с нашей подписью прошёл бы как «новое приложение»).
  /// Любая ошибка — «не наш»; плохой файл удаляется (Kotlin удаляет сам, здесь повторно на случай ошибки вызова).
  Future<bool> _fileIsOurs(String path) async {
    final ApkCheck check;
    try {
      check = await platform.verifyApk(path);
    } catch (_) {
      await _safeDelete(path);
      return false;
    }
    if (!check.ok || check.versionName != offer.version) {
      await _safeDelete(path);
      return false;
    }
    return true;
  }

  /// «Установить» на экране П8 (и «Установить снова» на П9): открываем системное окно и следим за пакетом.
  Future<void> install() async {
    final path = _verifiedPath;
    if (path == null || !await platform.fileExists(path)) {
      // файла нет (удалили, очистили память): начинаем с начала, это безопасно
      _verifiedPath = null;
      return start();
    }
    // Ревью безопасности Р-3: между «файл проверен» и нажатием «Установить» проходят минуты (человек читает предупреждение).
    // Проверяем ЕЩЁ РАЗ, прямо перед окном установки: подменённый за это время файл установщик не увидит.
    if (!await _fileIsOurs(path)) {
      _verifiedPath = null;
      _emit(const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.badFile));
      return;
    }
    final launched = await platform.launchInstaller(path);
    if (!launched) {
      _emit(const BridgeFlowState(BridgeStep.failed, failure: BridgeFailure.installer));
      return;
    }
    _emit(const BridgeFlowState(BridgeStep.installing));
    unawaited(_poll());
  }

  /// Пока окно установки открыто, раз в [pollEvery] смотрим, не появился ли пакет (слежение за появлением пакета).
  Future<void> _poll() async {
    for (var i = 0; i < maxPolls; i++) {
      await _delay(pollEvery);
      if (!mounted || state.step != BridgeStep.installing) return;
      if (await _installedAndTrusted()) {
        await _finishInstalled();
        return;
      }
    }
  }

  /// Приложение снова на экране: вернулись из настроек (разрешение) или из окна установки.
  Future<void> onResumed() async {
    switch (state.step) {
      case BridgeStep.needPermission:
        if (await platform.canInstallPackages()) {
          await start(); // «и продолжается сама»
        } else {
          // вернулись, а разрешения нет: показываем текст «нажмите «Ещё раз»» (allowTextManual)
          _emit(const BridgeFlowState(BridgeStep.needPermission, permissionManual: true));
        }
      case BridgeStep.alwaysOn:
        if (!await platform.alwaysOnBlocking()) await start();
      case BridgeStep.installing:
        // Android пишет новый пакет не мгновенно (MIUI — с задержкой): даём несколько секунд, потом считаем, что не поставили.
        final steps = resumeStep.inMilliseconds == 0 ? 1 : (resumeGrace.inMilliseconds / resumeStep.inMilliseconds).ceil();
        for (var i = 0; i < steps; i++) {
          if (!mounted || state.step != BridgeStep.installing) return;
          if (await _installedAndTrusted()) {
            await _finishInstalled();
            return;
          }
          await _delay(resumeStep);
        }
        if (mounted && state.step == BridgeStep.installing) _emit(const BridgeFlowState(BridgeStep.cancelled));
      default:
        break;
    }
  }

  Future<bool> _installedAndTrusted() async {
    final p = await platform.peer();
    return p.installed && p.trusted;
  }

  Future<void> _finishInstalled() async {
    final path = _verifiedPath;
    _verifiedPath = null;
    if (path != null) await _safeDelete(path); // проект 3.3 п. 4: «удаляет скачанный файл»
    _emit(const BridgeFlowState(BridgeStep.installed));
  }

  Future<void> _safeDelete(String path) async {
    try {
      await platform.deleteFile(path);
    } catch (_) {}
  }

  /// «Отменить» во время скачивания.
  void cancelDownload() {
    if (state.step == BridgeStep.downloading) _cancel = true;
  }

  /// Экран только что открыли: если новое приложение уже стоит (поставили сами или в прошлый раз), сразу П11 — с ним можно перейти на
  /// главный экран и взять ключ вручную, если перенос не прошёл (иначе петля). Скачанный файл не трогаем.
  Future<void> refreshPeer() async {
    if (state.step != BridgeStep.offer || _busy) return;
    final p = await platform.peer();
    if (p.installed && p.trusted && state.step == BridgeStep.offer) _emit(const BridgeFlowState(BridgeStep.installed));
  }

  /// «Открыть настройки» на П6.
  Future<void> openInstallSettings() => platform.openInstallSettings();

  /// «Открыть настройки» на П12.
  Future<void> openVpnSettings() => platform.openVpnSettings();

  /// «Открыть PXLLNET» (П11, П13).
  Future<bool> openNew() => platform.openPeer();

  /// «Позже» / закрытие экрана после отмены или ошибки: возвращаем в исходное, проверенный файл остаётся для повтора.
  void reset() {
    if (state.step != BridgeStep.downloading && state.step != BridgeStep.installing) {
      _emit(const BridgeFlowState(BridgeStep.offer));
    }
  }
}
