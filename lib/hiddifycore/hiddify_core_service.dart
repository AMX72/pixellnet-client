import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:fpdart/fpdart.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface.dart';
import 'package:hiddify/hiddifycore/core_ports.dart';
import 'package:hiddify/hiddifycore/core_setup_problem.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/init_signal.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hiddify/features/log/model/log_level.dart' as config_log_level;
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hiddify/singbox/model/warp_account.dart';

import 'package:hiddify/hiddifycore/core_interface/core_interface_wrapper_stub.dart'
    if (dart.library.io) 'package:hiddify/hiddifycore/core_interface/core_interface_wrapper.dart';
import 'package:hiddify/hiddifycore/tun_cleanup_service.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:loggy/loggy.dart' as loggyl;
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:rxdart/rxdart.dart';

class HiddifyCoreService with InfraLogger {
  /// [coreInterface], [stoppedDelay] — только для тестов (test/hiddifycore/core_front_order_test.dart, core_background_gate_test.dart);
  /// приложение зовёт `HiddifyCoreService(ref)`.
  HiddifyCoreService(
    this.ref, {
    CoreInterface? coreInterface,
    Duration stoppedDelay = const Duration(seconds: 2),
    List<Duration> frontRetryDelays = defaultFrontRetryDelays,
    TunCleanupService? tunCleanup,
    bool? retryStaleTun,
  }) : core = coreInterface ?? getCoreInterface(),
       _stoppedDelay = stoppedDelay,
       _frontRetryDelays = frontRetryDelays,
       _tunCleanup = tunCleanup ?? TunCleanupService.instance,
       _retryStaleTun = retryStaleTun ?? PlatformUtils.isWindows {
    // T-027, Б-1 (остаток Н-1): состояние службы связи от Kotlin. Фоновые потоки открываем и закрываем по нему (см. `_onServiceStatus`).
    // Без защиты паролем (Windows, iOS) `serviceStatus == null` — подписки нет, всё как раньше.
    _serviceSub = core.serviceStatus?.listen(_onServiceStatus);
    ref.onDispose(() {
      _disposed = true;
      _frontRetry?.cancel();
      _serviceSub?.cancel();
      _cancelStatusResubscribe('');
    });
  }
  final Ref ref;
  final Duration _stoppedDelay;
  StreamSubscription<CoreStatus>? _serviceSub;
  bool _disposed = false;

  /// W-1 (15.12.2026), Windows: остаток адаптера убитого сеанса (см. `TunCleanupService`). Перед первым запуском ядра скрытые устройства
  /// `sing-tun Tunnel` снимаются; если ядро всё же ответило «configure tun interface … already exists», запуск повторяется один раз сразу
  /// (после очистки), а ошибка человеку не показывается. Вне Windows ничего из этого не работает.
  final TunCleanupService _tunCleanup;
  final bool _retryStaleTun;

  /// Запрос последнего `start()` (для повтора) и сколько повторов осталось в этом запуске.
  StartRequest? _lastStart;
  int _staleTunRetriesLeft = 0;

  /// Номер запуска/остановки: повтор, который ждал очистку, не должен запустить ядро после «Отключить» или нового запуска.
  int _startGeneration = 0;

  /// Отступы между повторами `setup()`, пока передний порт занят чужой программой (мелочи проверки #228): 2, 5 и 10 секунд — три попытки
  /// за каждый показ окна, не пачка. Новую серию начинает возврат окна (`init()`); сворачивание окна серию обрывает (`closeFront()`).
  static const defaultFrontRetryDelays = [Duration(seconds: 2), Duration(seconds: 5), Duration(seconds: 10)];
  final List<Duration> _frontRetryDelays;
  Timer? _frontRetry;
  int _frontRetryAttempt = 0;

  /// Окно на экране: `init()` (старт, возврат) — да, `closeFront()` (сворачивание) — нет. Повторы идут только пока оно на экране.
  bool _windowVisible = false;

  // CoreHiddifyCoreService() {}
  final CoreInterface core;

  CoreStatus currentState = const CoreStatus.stopped();
  final statusController = BehaviorSubject<CoreStatus>();
  Timer? _pendingStop;
  final logController = BehaviorSubject<List<LogMessage>>();
  final CallOptions? grpcOptions = null; //CallOptions(timeout: const Duration(milliseconds: 10000));
  final Map<String, StreamSubscription?> subscriptions = {};
  List<OutboundGroup> latest = [];

  Future<void> init() async {
    // окно на экране — новая серия повторов (мелочи #228): прежняя (если шла) не нужна, счёт попыток с нуля
    _windowVisible = true;
    _cancelFrontRetry();
    _frontRetryAttempt = 0;
    await setup()
        .mapLeft((e) {
          loggy.error(e);
          if (PlatformUtils.isIOS) return;
          statusController.add(const CoreStatus.stopped());
          ref.read(inAppNotificationControllerProvider).showErrorToast(_setupFailureText(e));
        })
        .map((_) {
          loggy.info("Hiddify-core setup done");
          ref.read(coreRestartSignalProvider.notifier).restart();
        })
        .run();
  }

  /// Текст тоста при отказе `setup()`: причину, которую умеем объяснить (передний порт занят чужой программой), — словами для человека,
  /// остальное — как было. Переводов ещё нет (старт приложения) — как было.
  String _setupFailureText(String failure) {
    final problem = ref.read(coreSetupProblemProvider);
    final t = ref.read(translationsProvider).valueOrNull;
    return problem != null && t != null ? problem.message(t) : failure;
  }

  /// Итог попытки поднять передний вход: [problem] — причина отказа, которую мы объясняем человеку (`null` — вход поднят или причина
  /// другая). Главный экран читает её из `coreSetupProblemProvider`. Занят порт — планируем повтор.
  void _noteSetupProblem(CoreSetupProblem? problem) {
    if (_disposed) return;
    final holder = ref.read(coreSetupProblemProvider.notifier);
    if (holder.state != problem) holder.state = problem;
    if (problem == CoreSetupProblem.portBusy) {
      _scheduleFrontRetry();
    } else {
      _frontRetryAttempt = 0;
      _cancelFrontRetry();
    }
  }

  void _cancelFrontRetry() {
    _frontRetry?.cancel();
    _frontRetry = null;
  }

  /// Повтор `setup()`, пока чужой держит передний порт (мелочи #228: чужой ушёл, а вход поднимался только при следующем возврате окна).
  /// По одному за раз, с отступами `_frontRetryDelays`, не больше их числа; только пока окно на экране. Каждая попытка идёт через `setup()`,
  /// а он говорит с портом лишь после того, как наш процесс его поднял (core_interface_mobile.dart) — пароль чужому не уходит.
  void _scheduleFrontRetry() {
    if (_disposed || !_windowVisible || _frontRetry != null) return;
    if (_frontRetryAttempt >= _frontRetryDelays.length) return;
    final delay = _frontRetryDelays[_frontRetryAttempt++];
    loggy.info("front port is busy, trying setup again in ${delay.inMilliseconds} ms ($_frontRetryAttempt/${_frontRetryDelays.length})");
    _frontRetry = Timer(delay, () async {
      _frontRetry = null;
      // окно свернули или вход уже поднят другим путём — повторять нечего
      if (_disposed || !_windowVisible || ref.read(coreSetupProblemProvider) != CoreSetupProblem.portBusy) return;
      if (await _restoreFront() && !_disposed) {
        loggy.info("front port is free again, the core front is up");
        // как после `init()`: окно заново подписывается на состояние
        ref.read(coreRestartSignalProvider.notifier).restart();
      }
    });
  }

  /// validates config by path and save it
  ///
  /// [path] is used to save validated config
  /// [tempPath] includes base config, possibly invalid
  /// [debug] indicates if debug mode (avoid in prod)

  TaskEither<String, Unit> validateConfigByPath(String path, String tempPath, bool debug) {
    return TaskEither(() async {
      try {
        final fg = await _front();
        if (fg == null) return left(_frontUnavailable);
        final response = await fg.parse(ParseRequest(tempPath: tempPath, configPath: path, debug: false));
        if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      } catch (e) {
        await setup().run();
        final fg = await _front();
        if (fg == null) return left(_frontUnavailable);
        final response = await fg.parse(ParseRequest(tempPath: tempPath, configPath: path, debug: false));
        if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      }
      return right(unit);
    });
  }

  TaskEither<String, String> generateFullConfigByPath(String path) {
    return TaskEither(() async {
      final fg = await _front();
      if (fg == null) return left(_frontUnavailable);
      final response = await fg.parse(ParseRequest(configPath: path, debug: false));
      if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      return right(response.content);
    });
  }

  // T-027, Б-1 (остаток Н-1): передний вход ядра между `closeFront` и следующим успешным `setup()`.
  // Пока окно свёрнуто, `closeFront` закрыл передний вход, и его порт свободен: любой вызов с паролем туда — подарок тому, кто порт занял.
  // Поэтому каждый вызов переднего клиента идёт через `_front()`: вход закрыт — сначала `setup()` (он говорит с портом только после того,
  // как наш процесс его поднял, см. core_interface_mobile.dart), и только при успехе вызов; не вышло — вызова нет.
  static const _frontUnavailable = 'the core front is not available';
  Future<bool>? _frontRestore;

  /// Передний вход подтверждён нашим `setup()`. Не на Android (без пароля) и пока вход открыт — сразу да.
  Future<bool> _ensureFront() async {
    if (!core.isPasswordGuarded) return true;
    final closing = _closing;
    if (closing != null) await closing; // `closeFront` ещё закрывает вход — дождаться, потом решать
    if (!_frontClosed) return true;
    return _restoreFront();
  }

  /// Поднять передний вход заново (`setup()`), один на всех, кто просит одновременно: вызовы из `_ensureFront` и повтор по таймеру.
  Future<bool> _restoreFront() =>
      _frontRestore ??= setup().run().then((r) => r.isRight()).whenComplete(() => _frontRestore = null);

  /// Передний клиент или `null`, если вход не удалось поднять (вызывать нечего).
  Future<CoreClient?> _front() async => await _ensureFront() ? core.fgClient : null;

  TaskEither<String, Unit> setup() {
    return TaskEither(() async {
      var frontConfirmed = false;
      try {
        final directories = ref.read(appDirectoriesProvider).requireValue;
        final debug = ref.read(debugModeNotifierProvider);
        final setupResponse = await core.setup(directories, debug, 3);

        if (setupResponse.isNotEmpty) {
          if (core.isPasswordGuarded) _frontClosed = true; // вход не подтверждён: см. `_ensureFront`
          _noteSetupProblem(classifyCoreSetupError(setupResponse));
          return left(setupResponse);
        }
        _frontClosed = false; // вход поднят и подтверждён (T-027, Б-1, Н-1): его снова можно закрыть при сворачивании
        frontConfirmed = true;
        _noteSetupProblem(null); // чужого на порту больше нет: главный экран убирает подсказку, повторы кончаются

        await startListeningLogs("fg", core.fgClient);
        // await startListeningStatus("fg", core.fgClient);
        // T-027, Б-1 (остаток Н-1): фоновый вход — только когда его держит наша служба (Kotlin `Started`); до этого к фону не подключаемся
        // вовсе. Событие `Started` придёт позже (холодный старт окна при работающей службе: сначала `Stopped`, потом `Started`) —
        // тогда потоки откроет `_onServiceStatus`. Проверка стоит перед каждым открытием заново: состояние службы может смениться по ходу.
        if (!core.isSingleChannel() && _mayUseBackground) {
          await startListeningLogs("bg", core.bgClient);
        }
        statusController.add(currentState);
        if (_mayUseBackground) await startListeningStatus("bg", core.bgClient);
        // ref.read(coreRestartSignalProvider.notifier).restart();
        return right(unit);
      } catch (e) {
        // `core.setup` бросил (PlatformException: порт занят чужим, нет пароля): вход не подтверждён — как и при отказе выше
        if (!frontConfirmed && core.isPasswordGuarded) _frontClosed = true;
        if (!frontConfirmed) _noteSetupProblem(classifyCoreSetupError(e));
        return left(e.toString());
      }
    });
  }

  /// Фоновый порт держит наша служба (или защиты паролем нет, как на Windows и iOS): с ним можно говорить.
  bool get _mayUseBackground => core.isBackgroundServing;

  static const _backgroundUnavailable = 'the background service is not running';

  /// Событие состояния службы от Kotlin. `Started` — порт держит наша служба: открываем фоновые потоки (холодный старт окна при уже
  /// работающей службе: окно сначала видит `Stopped`, потом `Started`). `Stopped` — порт свободен: потоки закрываем и не открываем.
  /// `Starting`/`Stopping` — только гасят признак «можно говорить» (его читают `_mayUseBackground` и мобильный `bgClient`): уже открытые
  /// потоки сами закончатся вместе с сервером, новых вызовов не будет.
  void _onServiceStatus(CoreStatus status) {
    // события обрабатываем по очереди: быстрый Stopped → Started не должен обогнать сам себя (поздний Stopped «перебил» бы Started)
    _serviceEvents = _serviceEvents.then((_) => _handleServiceStatus(status));
  }

  Future<void> _serviceEvents = Future.value();

  Future<void> _handleServiceStatus(CoreStatus status) async {
    try {
      switch (status) {
        case CoreStarted():
          _pendingStop?.cancel();
          _pendingStop = null;
          // окно свёрнуто — потоки откроет setup() при возврате; ядро не поднято или вход не подтверждён — открывать нечем;
          // идёт запуск из окна — потоки откроет сам start() (поток состояния раньше времени показал бы «Не подключено» посреди «Подключения…»)
          // и событие могло устареть: пока оно ждало очереди, служба уже сменила состояние — тогда открывать нечего
          if (_frontClosed || !core.isInitialized() || statusController.valueOrNull is CoreStarting || !_mayUseBackground) return;
          await _openBackgroundStreams();
        case CoreStopped():
          await stopListenSingle("bg");
          // раньше «служба остановилась» окно узнавало по концу потока состояния фона — теперь потока нет, сообщаем сами, с той же задержкой
          if (statusController.valueOrNull is CoreStarted) _showStoppedAfterStarted(const CoreStatus.stopped());
        case CoreStarting():
        case CoreStopping():
          break;
      }
    } catch (e) {
      loggy.error("service status handler failed: ${e.runtimeType}");
    }
  }

  Future<void> _openBackgroundStreams() async {
    if (!core.isSingleChannel()) await startListeningLogs("bg", core.bgClient);
    await startListeningStatus("bg", core.bgClient);
  }

  /// v0.1.93: «мигание» «Не подключено» при сворачивании/возврате приложения — STOPPED сразу после «работает» (без «останавливается»)
  /// показываем с задержкой 2 с; если за это время пришло что-то другое, его не было. Один порядок для конца потока состояния и для
  /// события «служба остановилась».
  void _showStoppedAfterStarted(CoreStatus next) {
    _pendingStop?.cancel();
    _pendingStop = Timer(_stoppedDelay, () {
      if (statusController.valueOrNull is CoreStarted) {
        currentState = next;
        statusController.add(next);
      }
    });
  }

  /// v0.1.98: an empty app rule list is not sent. hiddify-core treats any "route-rule"
  /// (even `{}`) as "the app has its own rules" and then skips the region rules
  /// (.ru, geosite-ru/geoip-ru, Yandex/VK from our core patch). With region=ru every
  /// Russian site went through the VPN exit in Germany, and Ozon/Wildberries/RBC drop
  /// the TLS handshake for foreign datacenter IPs.
  @visibleForTesting
  static String settingsJson(SingboxConfigOption options, {CorePorts? ports}) {
    final json = options.toJson();
    // T-027 (шаг 4): порт «Делиться по сети» ядро держит само (по умолчанию 12338) и от нас его не получало. У нового приложения —
    // свой (12348), иначе два приложения на одном телефоне с включённым «Делиться по сети» дерутся за один порт. У моста и прежних
    // сборок значения нет: ядро берёт своё, как всегда.
    (ports ?? CorePorts.current).applyTo(json);
    final routeRule = json['route-rule'];
    if (routeRule is Map && ((routeRule['rules'] as List?)?.isEmpty ?? true)) {
      json.remove('route-rule');
    }
    // v0.1.103: начинать на «⚡ Автовыбор», а не на балансировщике round-robin: тот слал каждое
    // соединение на следующий канал, и VLESS-каналы открывали ко входу новое TCP на каждое —
    // пачки, на которые срабатывает анти-DDoS Aeza (CHANGELOG 2026-11-25 part 49). Ручной выбор
    // канала (он хранится в ядре) это не трогает.
    json.putIfAbsent('default-proxy', () => 'lowest');
    return jsonEncode(json);
  }

  TaskEither<String, Unit> changeOptions(SingboxConfigOption options) {
    return TaskEither(() async {
      loggy.debug("changing options");
      // latestOptions = options;
      try {
        final settingsJson = HiddifyCoreService.settingsJson(options);
        // T-027, Б-1: передний вход не поднят — не вызываем; ошибка (а не `left`), как и раньше при отказе ядра: вызывающий
        // (`applyConfigOption`) результат не читает, а исключение превращает в «связь не поднята».
        final fg = await _front();
        // вход занят чужой программой — человеку понятный отказ (окно «Подключить» его покажет), иначе — как раньше
        if (fg == null) {
          throw ref.read(coreSetupProblemProvider) == CoreSetupProblem.portBusy
              ? const ConnectionFailure.otherAppBusy()
              : StateError(_frontUnavailable);
        }
        final res = await fg.changeHiddifySettings(
          ChangeHiddifySettingsRequest(hiddifySettingsJson: settingsJson),
        );
        if (res.messageType != MessageType.EMPTY) return left("${res.messageType} ${res.message}");
        // фон — только пока его держит наша служба; иначе, как и раньше при «фон ещё не запущен», пропускаем
        if (_mayUseBackground) {
          await core.bgClient.changeHiddifySettings(
            ChangeHiddifySettingsRequest(hiddifySettingsJson: settingsJson),
          );
        } else {
          loggy.debug("background core is not started yet, settings go to the front only");
        }
      } on GrpcError catch (e) {
        if (e.code == StatusCode.unavailable) {
          loggy.debug("background core is not started yet! $e");
        } else {
          rethrow;
        }
      }

      return right(unit);
    });
  }

  /// Сколько `start()` сейчас идёт (T-040, переподписка на состояние).
  int _startsInFlight = 0;

  TaskEither<ConnectionFailure, Unit> start(String path, String name, bool disableMemoryLimit) {
    final body = TaskEither<ConnectionFailure, Unit>(() async {
      // T-027: кэш групп каналов — прошлого подключения; `watchActiveGroups` отдаёт его первым (`startWith(latest)`), и «задержка
      // выбранного канала» из прошлого раза выглядела бы как ответ канала нового подключения.
      latest = [];
      statusController.add(currentState = const CoreStatus.starting());
      loggy.debug("starting");
      _startGeneration++;
      _lastStart = StartRequest(configPath: path, configName: name, disableMemoryLimit: disableMemoryLimit);
      _staleTunRetriesLeft = _retryStaleTun ? 1 : 0;
      final background = await core.setupBackground(path, name);
      if (background != const CoreStatus.started()) {
        statusController.add(currentState = const CoreStatus.stopped());
        return left(background.getCoreAlert() ?? const ConnectionFailure.unexpected("failed to start core"));
      }
      // T-027, Б-1 (остаток Н-1): запасной замок. `setupBackground` уже дождался от Kotlin `Started`; если признака всё же нет (служба
      // успела остановиться), пароль в фоновый порт не уходит ни в потоки, ни в `start`.
      if (!_mayUseBackground) {
        statusController.add(currentState = const CoreStatus.stopped());
        return left(const ConnectionFailure.unexpected("background service is not running"));
      }
      if (!core.isSingleChannel()) {
        await startListeningLogs("bg", core.bgClient);
        // `Start` ещё не вызван, и ядро первым делом сообщает «остановлено» — не показываем это как «Не подключено» посреди «Подключения…»
        await startListeningStatus("bg", core.bgClient, skipStoppedSnapshot: true);
      }
      // if (latestOptions != null) {
      //   await core.bgClient.changeHiddifySettings(
      //     ChangeHiddifySettingsRequest(
      //       hiddifySettingsJson: jsonEncode(latestOptions!.toJson()),
      //     ),
      //   );
      // }
      // final content = await File(path).readAsString();
      // loggy.debug("starting with content: $content");
      // W-1: скрытый адаптер убитого сеанса снимаем ДО первого запуска ядра (один раз за запуск приложения): иначе Wintun ждёт его 15 с.
      if (_retryStaleTun) await _tunCleanup.cleanupBeforeFirstStart();
      CoreInfoResponse? res;
      GrpcError? lastError;
      const maxAttempts = 3;
      for (var attempt = 0; attempt < maxAttempts; attempt++) {
        try {
          res = await core.bgClient.start(
            StartRequest(
              configPath: path,
              configName: name,
              disableMemoryLimit: disableMemoryLimit,
            ),
          );
          lastError = null;
          break;
        } on GrpcError catch (e) {
          lastError = e;
          final msg = e.message ?? '';
          final isTunStuck = msg.contains('cannot find the file specified') || msg.contains('configure tun interface');
          if (!isTunStuck || attempt == maxAttempts - 1) break;
          loggy.warning("TUN adapter stuck on attempt ${attempt + 1}/$maxAttempts, cleanup + retry");
          await TunCleanupService.cleanupStaleWindowsTunAdapters();
          await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
        }
      }

      // T-027 (сверка с ядром, п. 20): «Отключить → Подключить» быстро — ядро ещё останавливается и сразу отвечает
      // INSTANCE_NOT_STOPPED («запускать можно только остановленное»). Это не сбой запуска: ждём остановку и просим снова
      // (до 10 раз по полсекунды), окно с ошибкой не показываем.
      for (var wait = 0;
          wait < 10 && lastError == null && res?.messageType == MessageType.INSTANCE_NOT_STOPPED;
          wait++) {
        loggy.info("core is still stopping, starting again in 500 ms (${wait + 1}/10)");
        await Future.delayed(const Duration(milliseconds: 500));
        try {
          res = await core.bgClient.start(
            StartRequest(configPath: path, configName: name, disableMemoryLimit: disableMemoryLimit),
          );
        } on GrpcError catch (e) {
          lastError = e;
        }
      }

      if (lastError != null) {
        loggy.error("failed to start bg core: $lastError");
        ref.read(coreRestartSignalProvider.notifier).restart();
        if (lastError.code == StatusCode.unavailable) {
          return left(const ConnectionFailure.unexpected("background core is not started yet!"));
        }
        return left(const ConnectionFailure.unexpected("failed to start background core"));
      }

      ref.read(coreRestartSignalProvider.notifier).restart();
      if (res!.messageType != MessageType.ALREADY_STARTED && res.messageType != MessageType.EMPTY) {
        final alert = res.message.contains("denied") ? CoreAlert.requestVPNPermission : CoreAlert.startFailed;
        currentState = CoreStatus.stopped(
          alert: alert,
          message: "failed to start core ${res.messageType} ${res.message}",
        );

        statusController.add(currentState);

        return left(
          currentState.getCoreAlert() ??
              ConnectionFailure.unexpected("failed to start core ${res.messageType} ${res.message}"),
        );
      }

      // if (res.messageType != MessageType.EMPTY) return left(res);

      return right(unit);
    });
    return TaskEither(() {
      _startsInFlight++;
      return body.run().whenComplete(() => _startsInFlight--);
    });
  }

  TaskEither<String, Unit> stop() {
    return TaskEither(() async {
      loggy.debug("stopping");
      // W-1: «Отключить» отменяет и повтор запуска после очистки адаптера (он мог ещё ждать pnputil)
      _startGeneration++;
      _staleTunRetriesLeft = 0;
      var errMsg = "";
      try {
        // T-027, Б-1: ядру говорим «остановись», только пока его держит наша служба. Служба не запущена (человек нажал «Отключить» на
        // «Подключении…» или после сбоя) — порт свободен, туда ничего не шлём; службу остановит `core.stop()` ниже (Kotlin).
        if (_mayUseBackground) {
          final res = await core.bgClient.stop(Empty());
        }
      } on GrpcError catch (e) {
        if (e.code == StatusCode.unknown && !(e.message?.contains("HTTP/2") ?? false)) {
          errMsg = e.message ?? "failed to stop core: $e";

          loggy.error("failed to stop bg core: $e");
        }
      } catch (e) {
        loggy.error("failed to stop bg core: $e");
        // left("failed to stop core: $e");
      }
      if (!await core.stop()) {}
      latest = []; // T-027: см. start()
      statusController.add(currentState = const CoreStatus.stopped());
      if (errMsg.isNotEmpty) return left(errMsg);
      return right(unit);
    });
  }

  TaskEither<String, Unit> restart(String path, String name, bool disableMemoryLimit) {
    return TaskEither(() async {
      loggy.debug("restarting");
      _staleTunRetriesLeft = 0; // W-1: повтор после остатка адаптера — только для `start()`, не для перезапуска ядра с другим запросом
      // T-027, Б-1: службы нет — перезапускать нечего, порт свободен и туда ничего не шлём (как и раньше «ядро фона не запущено» не было сбоем)
      if (!_mayUseBackground) {
        loggy.debug("background core is not started, nothing to restart");
        return right(unit);
      }
      // if (!await core.restart(path, name)) {
      try {
        final res = await core.bgClient.restart(
          StartRequest(configPath: path, configName: name, disableMemoryLimit: disableMemoryLimit, delayStart: true),
        );
        if (res.messageType != MessageType.EMPTY) return left("${res.messageType} ${res.message}");
      } on GrpcError catch (e) {
        loggy.error("failed to restart bg core: $e");
        if (e.code == StatusCode.unknown && !(e.message?.contains("HTTP/2 error") ?? false)) {
          return left("${e.message}");
        }
      }

      return right(unit);
      // await stop().run();
      // return await start(path, name, disableMemoryLimit).run();
      // }
      // if (!core.isSingleChannel()) {
      //   await startListeningStatus("bg", core.bgClient);
      //   await startListeningLogs("bg", core.bgClient);
      // }
      // return right(unit);
    });
  }

  TaskEither<String, Unit> resetTunnel() {
    return TaskEither(() async {
      // only available on iOS (and macOS later)
      if (!PlatformUtils.isIOS) {
        throw UnimplementedError("reset connection function unavailable on platform");
      }

      // loggy.debug("resetting tunnel");
      final res = await core.resetTunnel();
      if (res) {
        return right(unit);
      }
      return left("failed to reset connection");
    });
  }

  // Stream<List<OutboundGroup>> watchGroups() async* {
  //   loggy.debug("watching groups");
  //   yield* core.bgClient.outboundsInfo(Empty()).map((event) => event.items);
  //   // res?.cancel();
  // }

  Stream<OutboundGroup?> watchGroup() async* {
    loggy.debug("watching group");
    // interrupt managed by core

    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning empty group stream");
      return;
    }
    try {
      yield* _whileServing<OutboundGroup?>(
        () => core.bgClient.outboundsInfo(Empty()).map((event) => event.items.isEmpty ? null : event.items.first),
      );
    } catch (e) {
      loggy.error("error watching group: $e");
      rethrow;
    }
    // //emitting first event immediately
    // yield* core.bgClient.outboundsInfo(Empty()).take(1).map((event) => event.items.isEmpty ? null : event.items.first);
    // //emitting other event after every 4 seconds(latest event)
    // yield* core.bgClient.outboundsInfo(Empty()).throttleTime(const Duration(seconds: 4), leading: false, trailing: true).map((event) => event.items.isEmpty ? null : event.items.first);
  }

  Stream<List<OutboundGroup>> watchActiveGroups() async* {
    loggy.info("watching active groups");

    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning empty group stream");
      return;
    }

    try {
      yield* _whileServing<List<OutboundGroup>>(
        () => core.bgClient
            .mainOutboundsInfo(Empty())
            .map((event) {
              return latest = event.items.toList();
            })
            .startWith(latest),
      );
    } catch (e) {
      loggy.error("error watching active groups: $e");
      rethrow;
    }
  }

  /// T-027, Б-1 (остаток Н-1): поток фонового ядра существует только пока его держит наша служба. Служба не запущена — к фону не
  /// подключаемся вовсе; `Started` — поток открывается сам, `Stopped` (и любое другое состояние) — закрывается, без ошибки. Без защиты
  /// паролем (Windows, iOS) — просто [open], как раньше.
  Stream<T> _whileServing<T>(Stream<T> Function() open) {
    final service = core.serviceStatus;
    if (service == null) return open();
    return service.map((s) => s is CoreStarted).distinct().switchMap((serving) => serving ? open() : Stream<T>.empty());
  }

  //
  // Stream<SingboxStatus> watchStatus() => _status;

  Stream<SystemInfo> watchStats() {
    loggy.debug("watching stats");
    try {
      return _whileServing<SystemInfo>(() => core.bgClient.getSystemInfoStream(Empty()));
    } catch (e) {
      loggy.error("error watching stats: $e");
      rethrow;
    }
  }

  TaskEither<String, Unit> selectOutbound(String groupTag, String outboundTag) {
    return TaskEither(() async {
      loggy.debug("selecting outbound");
      try {
        // T-027, Б-1: службы нет — порт свободен, команда не уходит (раньше она вернулась бы ошибкой «ядро недоступно»)
        if (!_mayUseBackground) return left(_backgroundUnavailable);
        final res = await core.bgClient.selectOutbound(
          SelectOutboundRequest(groupTag: groupTag, outboundTag: outboundTag),
          options: CallOptions(timeout: const Duration(seconds: 1)),
        );
        if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");

        return right(unit);
      } catch (e) {
        loggy.error("error selecting outbound: $e");
        rethrow;
      }
    });
  }

  TaskEither<String, Unit> urlTest(String tag) {
    return TaskEither(() async {
      loggy.debug("url test");
      try {
        if (!_mayUseBackground) return left(_backgroundUnavailable);
        final res = await core.bgClient.urlTest(UrlTestRequest(tag: tag));
        if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");

        return right(unit);
      } catch (e) {
        loggy.error("error in url test: $e");
        rethrow;
      }
    });
  }

  List<LogMessage> logBuffer = [];

  // SingboxConfigOption? latestOptions;

  Stream<List<LogMessage>> watchLogs(String path) async* {
    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning empty log stream");
      // v0.1.10 fix: yield пустой список ДО return — иначе подписчик не
      // получает ни одного события, notifier state.logs остаётся AsyncLoading
      // → вечный спиннер на LogsPage когда core ещё не поднят.
      yield [];
      return;
    }
    // T-027, Б-1 (остаток Н-1): фон — только пока его держит наша служба (иначе его откроет `_onServiceStatus` по `Started`);
    // передний вход — только подтверждённый нашим `setup()` (`_front`), не вышло — журнал фона и прошлых записей без переднего потока.
    if (_mayUseBackground) await startListeningLogs("bg", core.bgClient);
    final fg = await _front();
    if (fg != null) await startListeningLogs("fg", fg);
    try {
      yield* logController.stream;
    } catch (e) {
      loggy.error("error watching logs: $e");
      rethrow;
    }
    // Stream<List<String>> logStream(CoreClient coreClient) {
    //   return coreClient.logListener(Empty()).asBroadcastStream().map((event) => [event.message]).onErrorResume((error, stackTrace) {
    //     loggy.debug('Error in $coreClient: $error, retrying...');
    //     final delay = (currentState == const SingboxStatus.stopped()) ? 5 : 1;
    //     return const Stream<List<String>>.empty().delay(Duration(seconds: delay)).concatWith([logStream(coreClient)]);
    //   });
    // }

    // // Create streams for both fg and bg clients with retry logic
    // final fgLogStream = logStream(core.fgClient);

    // if (core.bgClient == core.fgClient) {
    //   yield* fgLogStream;
    //   return;
    // }
    // final bgLogStream = logStream(core.bgClient);
    // yield* MergeStream([bgLogStream, fgLogStream]);
  }

  TaskEither<String, Unit> clearLogs() {
    return TaskEither(() async {
      loggy.debug("clearing logs");
      logBuffer.clear();
      // final res = await core.bgClient(Empty());
      // if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");
      return right(unit);
    });
  }

  // TaskEither<String, WarpResponse> generateWarpConfig({
  //   required String licenseKey,
  //   required String previousAccountId,
  //   required String previousAccessToken,
  // }) {
  //   return TaskEither(() async {
  //     loggy.debug("generating warp config");
  //     final warpConfig = await core.fgClient.generateWarpConfig(
  //       GenerateWarpConfigRequest(
  //         licenseKey: licenseKey,
  //         accountId: previousAccountId,
  //         accessToken: previousAccessToken,
  //       ),
  //     );
  //     // if (warpConfig.code != ResponseCode.OK) return left("${warpConfig.code} ${warpConfig.message}");
  //     final WarpResponse warp = (
  //       log: warpConfig.log,
  //       accountId: warpConfig.account.accountId,
  //       accessToken: warpConfig.account.accessToken,
  //       wireguardConfig: jsonEncode(warpConfig.config.toProto3Json()),
  //     );
  //     return right(warp);
  //   });
  // }

  Stream<CoreStatus> watchStatus() async* {
    // T-027, Б-1 (остаток Н-1): поток состояния фона — только когда его держит наша служба; иначе его откроет `_onServiceStatus`
    // по событию `Started`. Состояние окну отдаёт `statusController` в любом случае.
    if (_mayUseBackground) await startListeningStatus("bg", core.bgClient);
    yield* statusController.stream;
    // .endWith(const CoreStatus.stopped());
  }

  /// W-1: ядро сообщило, что TUN-адаптер не создать из-за остатка прошлого сеанса («configure tun interface … already exists | open existing
  /// adapter …»), пока на экране «Подключение…» от нашего `start()`. Раньше человек видел ошибку (она приходила через 15 с: столько
  /// Wintun ждёт устройство внутри ядра; это не таймаут автоподключения) и жал «Подключить» ещё раз. Теперь один раз: ошибка не
  /// показывается, запуск повторяется сразу после очистки (`_retryStartAfterStaleTun`). Вторая такая же ошибка показывается как обычно.
  /// Возвращает true — событие поглощено.
  bool _interceptStaleTunFailure(CoreStatus next) {
    if (!_retryStaleTun || _staleTunRetriesLeft <= 0 || next is! CoreStopped) return false;
    if (!TunCleanupService.isStaleAdapterError(next.message)) return false;
    final request = _lastStart;
    // повтор только посреди нашего же запуска: «Отключить» (Stopped) и чужие остановки сюда не относятся
    if (request == null || statusController.valueOrNull is! CoreStarting) return false;
    _staleTunRetriesLeft--;
    loggy.warning("TUN adapter of an earlier session is still registered (${next.message}); cleaning up and retrying the start at once");
    unawaited(_retryStartAfterStaleTun(request, _startGeneration));
    return true;
  }

  Future<void> _retryStartAfterStaleTun(StartRequest request, int generation) async {
    try {
      final removed = await _tunCleanup.cleanup();
      loggy.info("stale TUN devices removed before the retry: $removed");
      // ядро сразу после ошибки ещё закрывает прежний запуск и отвечает INSTANCE_NOT_STOPPED — ждём остановку (до 3 с), как в `start()`
      for (var wait = 0; wait < 10; wait++) {
        if (_disposed || generation != _startGeneration) {
          loggy.info("retry of the start after a stale TUN adapter is cancelled (stopped or started again)");
          return;
        }
        if (!_mayUseBackground) {
          _publishRetryFailure("background core is not running");
          return;
        }
        final res = await core.bgClient.start(request);
        if (res.messageType == MessageType.INSTANCE_NOT_STOPPED) {
          await Future.delayed(const Duration(milliseconds: 300));
          continue;
        }
        if (res.messageType == MessageType.EMPTY || res.messageType == MessageType.ALREADY_STARTED) {
          loggy.info("retry of the start after a stale TUN adapter accepted by the core");
          return; // итог (подключено или ошибка) придёт по потоку состояния, как у первого запуска
        }
        _publishRetryFailure("${res.messageType} ${res.message}");
        return;
      }
      _publishRetryFailure("the core is still stopping");
    } catch (e) {
      loggy.warning("retry of the start after a stale TUN adapter failed: $e");
      _publishRetryFailure("$e");
    }
  }

  /// Повтор не удался так, что итога по потоку состояния не будет: показываем отказ (иначе на экране осталось бы «Подключение…» навсегда).
  void _publishRetryFailure(String message) {
    if (_disposed || statusController.valueOrNull is! CoreStarting) return;
    currentState = CoreStatus.stopped(alert: CoreAlert.startFailed, message: "failed to start core: $message");
    statusController.add(currentState);
  }

  /// [skipStoppedSnapshot] — поток открывает `start()` до вызова `Start`: ядро на подключении слушателя первым делом присылает своё
  /// текущее состояние (hcore/coreinfo.go: `stream.Send(currentCoreInfo())`), а оно ещё «остановлено». Раньше это превращалось в
  /// «Не подключено» на ≈ 11 мс между «Подключение…» и «Подключение…» (журнал Dart: `connection status: DISCONNECTED`; проверка #228).
  /// Пропускается только ПЕРВОЕ событие потока, и только если оно — «остановлено» без причины, пока на экране «Подключение…»;
  /// отказ с причиной, любое следующее событие и конец потока работают как раньше.
  Future<void> startListeningStatus(String key, CoreClient cc, {bool skipStoppedSnapshot = false}) async {
    await listenSingle<CoreStatus>(
      "${key}StatusListener",
      () {
        var snapshotPending = skipStoppedSnapshot;
        return cc
          .coreInfoListener(Empty(), options: grpcOptions)
          // T-040: состояние туннеля меняют только события ядра. Отмена подписки (возврат фокуса, остановка потоков) и обрыв
          // потока `currentState` не трогают: раньше они делали из «работает» «остановлено», и следующий `setup()` показывал
          // это окну — «Не подключено» и снятое правило DNS при живом туннеле.
          .doOnCancel(() {
            loggy.debug("status", "subscription cancelled");
          })
          .doOnData((event) {
            loggy.debug("status", event);
            _statusRetries.remove(key);
          })
          .doOnDone(() {
            loggy.error("status", "done");
          })
          .where((event) {
            if (!snapshotPending) return true;
            snapshotPending = false;
            final first = CoreStatus.fromCoreInfo(event);
            final plainStop = first is CoreStopped && first.alert == null;
            if (plainStop && statusController.valueOrNull is CoreStarting) {
              loggy.debug("status", "stopped snapshot before Start is not shown");
              return false;
            }
            return true;
          })
          .endWith(CoreInfoResponse(coreState: CoreStates.STOPPED))
          .map((event) {
            final next = CoreStatus.fromCoreInfo(event);
            // W-1: остаток адаптера прошлого сеанса — один повтор сразу, без показа ошибки; на экране остаётся «Подключение…»
            if (_interceptStaleTunFailure(next)) return currentState;
            // повтор — только на исход ПЕРВОГО запуска: подключено или показанная ошибка гасят его (иначе позднее событие, например от
            // перезапуска ядра, повторило бы запуск со старым запросом)
            if (next is CoreStarted || (next is CoreStopped && next.alert != null)) _staleTunRetriesLeft = 0;
            // v0.1.93: «мигание» «Не подключено» при сворачивании/возврате приложения:
            // поток статуса переоткрывается и на мгновение отдаёт STOPPED, хотя VPN работает.
            // STOPPED прямо после «работает» (без «останавливается») показываем с задержкой 2 с —
            // если за это время пришло что-то другое, его не было. Ручное отключение идёт через
            // Stopping / прямой stop() и отображается сразу; реальный обрыв — через 2 с.
            final shown = statusController.valueOrNull;
            if (next is CoreStopped && next.alert == null && shown is CoreStarted) {
              _showStoppedAfterStarted(next);
              return next;
            }
            _pendingStop?.cancel();
            _pendingStop = null;
            currentState = next;
            statusController.add(currentState);
            return currentState;
          });
      },
      // .endWith(const CoreStatus.stopped())
      onError: (error) {
        loggy.error("Stream error in ${key}StatusListener: $error");
        _scheduleStatusResubscribe(key, cc);
      },
    );
  }

  /// T-040: поток состояния оборвался ошибкой — это про связь окна с ядром, а не про туннель. Статус не меняем, а подписываемся
  /// заново: ядро первым событием присылает своё текущее состояние. Отступы растут до последнего и дальше не меняются.
  static const _statusResubscribeDelays = [
    Duration(milliseconds: 200),
    Duration(seconds: 1),
    Duration(seconds: 3),
    Duration(seconds: 10),
  ];
  final _statusTimers = <String, Timer>{};
  final _statusRetries = <String, int>{};

  void _scheduleStatusResubscribe(String key, CoreClient cc) {
    if (_disposed || _statusTimers.containsKey(key)) return;
    final attempt = _statusRetries[key] ?? 0;
    _statusRetries[key] = attempt + 1;
    _statusTimers[key] = Timer(_statusResubscribeDelays[min(attempt, _statusResubscribeDelays.length - 1)], () {
      _statusTimers.remove(key);
      // кто-то уже подписался сам, или говорить с этим входом нельзя (служба остановлена, передний вход закрыт нами)
      if (_disposed || subscriptions.containsKey("${key}StatusListener")) return;
      if (key == "bg" && !_mayUseBackground) return;
      if (_frontClosed) return;
      // посреди `start()` первый ответ ядра может быть «остановлено», потому что `Start` ещё не отработал: не показываем его,
      // как и при первой подписке. Исход запуска в этом случае сообщит сам `start()` или следующее событие.
      unawaited(startListeningStatus(key, cc, skipStoppedSnapshot: _startsInFlight > 0));
    });
  }

  /// [prefix] — как в `stopListenSingle`: кто просит остановить потоки, тот отменяет и отложенную переподписку.
  void _cancelStatusResubscribe(String prefix) {
    _statusTimers.removeWhere((key, timer) {
      if (!"${key}StatusListener".startsWith(prefix)) return false;
      timer.cancel();
      return true;
    });
  }

  Future<void> startListeningLogs(String key, CoreClient cc) async {
    final logLevel = ref.read(ConfigOptions.logLevel);
    final coreLogLevel = getCoreLogLevel(logLevel);
    final listenKey = "${key}LogListener";
    // await stopListenSingle(listenKey);
    await listenSingle<LogMessage>(listenKey, () {
      return cc.logListener(LogRequest(level: coreLogLevel), options: grpcOptions).map((event) {
        // Handle incoming event
        logBuffer.add(event);
        if (logBuffer.length > 300) {
          logBuffer.removeAt(0);
        }
        logController.add(logBuffer);
        // loggy.log(getLogLevel(event.level), event.message);
        event.message.split('\n').forEach((line) {
          loggy.log(getLogLevel(event.level), line);
        });
        return event;
      });
    });
  }

  Future<void> stopListenSingle(String key) async {
    // Collect keys to remove first
    _cancelStatusResubscribe(key);
    final keysToRemove = subscriptions.entries
        .where((entry) => entry.key.startsWith(key))
        .map((entry) => entry.key)
        .toList();

    // Cancel and remove
    for (final k in keysToRemove) {
      final sub = subscriptions[k];
      await sub?.cancel(); // cancel the subscription

      subscriptions.remove(k);
    }
  }

  Future<StreamSubscription<T>?> listenSingle<T>(
    String key,
    Stream<T> Function() stream, {
    Function(dynamic error)? onError,
  }) async {
    if (subscriptions.containsKey(key)) {
      // return subscriptions[key] as StreamSubscription<T>?;
      await stopListenSingle(key);
    }
    subscriptions[key] = null;
    subscriptions[key] = stream().listen(
      (event) {
        // loggy.debug(event);
      },
      cancelOnError: true,
      onError: (error) {
        loggy.log(loggyl.LogLevel.error, 'Stream error: $error');
        onError?.call(error);
        subscriptions[key]?.cancel();
        subscriptions.remove(key);
      },
    );
    return subscriptions[key] as StreamSubscription<T>?;
  }

  loggyl.LogLevel getLogLevel(LogLevel level) {
    return switch (level) {
      LogLevel.DEBUG => loggyl.LogLevel.debug,
      LogLevel.INFO => loggyl.LogLevel.info,
      LogLevel.WARNING => loggyl.LogLevel.warning,
      LogLevel.ERROR => loggyl.LogLevel.error,
      LogLevel.FATAL => loggyl.LogLevel.error,
      _ => loggyl.LogLevel.info, // Default case
    };
  }

  LogLevel getCoreLogLevel(config_log_level.LogLevel level) {
    return switch (level) {
      config_log_level.LogLevel.trace => LogLevel.TRACE,
      config_log_level.LogLevel.debug => LogLevel.DEBUG,
      config_log_level.LogLevel.info => LogLevel.INFO,
      config_log_level.LogLevel.warn => LogLevel.WARNING,
      config_log_level.LogLevel.error => LogLevel.ERROR,
      config_log_level.LogLevel.fatal => LogLevel.FATAL,
      config_log_level.LogLevel.panic => LogLevel.FATAL,
      _ => LogLevel.INFO, // Default case
    };
  }

  /// T-027, Б-1, Н-1: передний вход ядра закрыт нами при сворачивании окна, его порт свободен. Любой вызов с паролем в него — подарок тому,
  /// кто порт занял. `closeFront` зовут и на `inactive`, и на `paused` (два раза подряд), а `setup()` сбрасывает признак, когда вход снова
  /// поднят и подтверждён.
  bool _frontClosed = false;

  Future<void> closeFront() async {
    // окно ушло с экрана — повторы поднятия входа (если шли) не нужны: их начнёт возврат окна
    _windowVisible = false;
    _cancelFrontRetry();
    if (!core.isInitialized()) {
      return;
    }
    if (!core.isSingleChannel()) {
      if (_frontClosed) return;
      _frontClosed = true;
      // пока закрытие идёт, `_ensureFront` ждёт его конца: иначе её `setup()` застал бы вход ещё поднятым, а следующий вызов — уже закрытым
      final closing = Completer<void>();
      _closing = closing.future;
      try {
        await stopListenSingle("fg");
        await stopListenSingle("bg");
        try {
          await core.fgClient.close(CloseRequest(mode: SetupMode.GRPC_NORMAL_INSECURE));
        } catch (e) {}
        // На Android режима GRPC_NORMAL (mTLS) нет: после первого закрытия этот вызов только ушёл бы с паролем в уже свободный порт.
        if (!PlatformUtils.isAndroid) {
          try {
            await core.fgClient.close(CloseRequest(mode: SetupMode.GRPC_NORMAL));
          } catch (e) {}
        }
      } finally {
        _closing = null;
        closing.complete();
      }
    }
  }

  Future<void>? _closing;

  TaskEither<String, LANIPResponse> getLANIP() {
    return TaskEither(() async {
      try {
        final fg = await _front();
        if (fg == null) return left(_frontUnavailable);
        final response = await fg.getLANIP(Empty());
        return right(response);
      } catch (e) {
        loggy.error("failed to get LAN IP: $e");
        return left(e.toString());
      }
    });
  }
}
