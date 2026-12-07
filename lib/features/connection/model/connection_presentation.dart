import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

// T-027, находки 1–2 каталога состояний В5.9 (docs/app2/dizajn/sostoyaniya.md, 5.2):
// «Подключено» человек видит только тогда, когда выбранный канал ответил, а не когда ядро запущено.
//
// Ядро поднято и пропускает трафик уже в состоянии WAITING / NO_AVAILABLE_PROXIES (core_status.dart: это `CoreStarted`,
// «Connected» для всего, что зависит от «ядро работает»: перепроверка каналов, статистика, список каналов).
// Поэтому САМО состояние ядра не меняем — меняем только то, что показываем: окно (StatusHero), значок у часов
// (system_tray_notifier) и строку уведомления Android (link_notice_sync → BoxService) берут ответ из ЭТОГО файла.

/// Канал ответил: задержка больше 0 и меньше метки «не ответил» (в ядре `maxPing` = 65000).
bool channelAnswered(int urlTestDelay) => urlTestDelay > 0 && urlTestDelay < 65000;

/// Что показывать человеку при состоянии [raw] и задержке выбранного канала [urlTestDelay].
/// «Подключено» — только если ядро работает И канал ответил; до ответа — «Подключение…».
/// [restarting] — приложение само переподключает связь (остановка → пауза → запуск): пока оно не закончилось,
/// «Отключаемся…» и «Не подключено» без ошибки не показываем — «Подключение…» (каталог В5.9, раздел 4: это С6, а не С5 → С2).
/// Остальное — как есть; отказ с причиной (`Disconnected(failure)`) показывается всегда.
ConnectionStatus presentedConnection(ConnectionStatus raw, int urlTestDelay, {bool restarting = false}) {
  if (raw is Connected && !channelAnswered(urlTestDelay)) return const ConnectionStatus.connecting();
  if (restarting && (raw is Disconnecting || (raw is Disconnected && raw.connectionFailure == null))) {
    return const ConnectionStatus.connecting();
  }
  return raw;
}

/// То же, что [presentedConnection], но из провайдеров приложения. `null` — состояние ещё не известно.
final presentedConnectionProvider = Provider<ConnectionStatus?>((ref) {
  final raw = ref.watch(connectionNotifierProvider).valueOrNull;
  if (raw == null) return null;
  // Задержка — только свежие данные этого подключения. При остановке и новом запуске ActiveProxyNotifier пересобирается, а
  // Riverpod хранит у `AsyncLoading` / `AsyncError` прежнее значение: прошлая задержка (скажем, 90) иначе дала бы «Подключено»
  // в первые мгновения второго и следующих подключений, до первого ответа ядра.
  final active = ref.watch(activeProxyNotifierProvider);
  final delay = (!active.isLoading && !active.hasError) ? (active.valueOrNull?.urlTestDelay ?? 0) : 0;
  return presentedConnection(raw, delay, restarting: ref.watch(connectionRestartingProvider));
});
