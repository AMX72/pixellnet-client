import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:rxdart/rxdart.dart';

class CoreInterface {
  late CoreClient fgClient;
  late CoreClient bgClient;

  /// T-027, Б-1 (остаток Н-1): состояние службы связи по событиям Kotlin (`Status`: Stopped, Starting, Started, Stopping) — НЕ по gRPC
  /// фонового порта. Не `null` только там, где ядро отвечает по паролю (Android): окно не должно ничего слать с паролем на фоновый
  /// порт, пока его не держит наша служба (то есть пока она не `Started`), — порт свободен, его мог занять чужой процесс.
  /// `null` — вход ядра без пароля (Windows, iOS): фоновый вход можно трогать всегда, как раньше.
  ValueStream<CoreStatus>? get serviceStatus => null;

  /// Окно защищает пароль ядра (есть событие состояния службы).
  bool get isPasswordGuarded => serviceStatus != null;

  /// Фоновый порт держит наша служба. Без защиты паролем — всегда да.
  bool get isBackgroundServing {
    final service = serviceStatus;
    return service == null || service.value is CoreStarted;
  }

  Future<String> setup(Directories directories, bool debug, int mode) async {
    return "";
  }

  Future<CoreStatus> setupBackground(String path, String name) async {
    return const CoreStarted();
  }

  Future<bool> restart(String path, String name) async {
    return false;
  }

  Future<bool> stop() async {
    return false;
  }

  Future<bool> isBgClientAvailable() async {
    return true;
  }

  bool isSingleChannel() {
    // return true;
    return fgClient == bgClient;
  }

  Future<bool> resetTunnel() async {
    return false;
  }

  Future<bool> isActiveFg() async {
    return true;
  }

  Future<bool> isActiveBg() async {
    return true;
  }

  bool isInitialized() {
    try {
      bgClient; // touch it
      return true;
    } catch (_) {
      return false;
    }
  }
}
