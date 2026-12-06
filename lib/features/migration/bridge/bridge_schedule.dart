// T-027, шаг 3 (А2.7) — расписание экрана перехода (К-2, проект переезда 3.3 п. 1). Чистая логика: время и счётчики приходят снаружи.
//
//   первые 2 недели после выхода нового приложения:
//     экран при первом запуске после обновления; повторно — не больше 3 раз, не чаще раза в 3 дня (как окно v0.1.101);
//     дальше — баннер на главной (крестик прячет его на 3 дня). Старое приложение работает как раньше.
//   со дня `remind_every_launch_from`: экран при КАЖДОМ запуске; «Не сейчас» остаётся, связь не отключается.
//   выключатель `migration.enabled=false`, нет предложения для этого телефона, мост уже «надгробие» — ничего.
import 'package:flutter/foundation.dart';
import 'package:hiddify/features/migration/bridge/bridge_manifest.dart';

enum BridgeOfferAction {
  /// Ничего не показывать.
  none,

  /// Открыть экран перехода сам (расписание первых двух недель).
  showScreen,

  /// Открыть экран перехода сам при каждом запуске (срок К-2 наступил, текст П4).
  showDeadlineScreen,

  /// Только баннер на главной.
  showBanner,
}

@immutable
final class BridgeScheduleState {
  const BridgeScheduleState({this.autoCount = 0, this.lastAutoAtMs = 0, this.bannerSnoozeUntilMs = 0});

  /// Сколько раз экран открывался сам (по расписанию первых двух недель).
  final int autoCount;
  final int lastAutoAtMs;
  final int bannerSnoozeUntilMs;
}

abstract final class BridgeSchedule {
  static const int maxAutoShows = 3;
  static const Duration minGap = Duration(days: 3);
  static const Duration bannerSnooze = Duration(days: 3);

  static BridgeOfferAction decide({
    required DateTime now,
    required BridgeManifest manifest,
    required BridgeScheduleState state,
    required bool tombstone,
  }) {
    if (tombstone || !manifest.active) return BridgeOfferAction.none;
    if (manifest.notice.isPastDeadline(now)) return BridgeOfferAction.showDeadlineScreen;
    final nowMs = now.millisecondsSinceEpoch;
    final due = state.autoCount == 0 || nowMs - state.lastAutoAtMs >= minGap.inMilliseconds;
    if (state.autoCount < maxAutoShows && due) return BridgeOfferAction.showScreen;
    return BridgeOfferAction.showBanner;
  }

  /// Баннер виден, если предложение есть, мост не «надгробие» и крестиком его не спрятали. Во время срока К-2 баннер не нужен
  /// (экран и так при каждом запуске), но и не мешает.
  static bool bannerVisible({
    required DateTime now,
    required BridgeManifest manifest,
    required BridgeScheduleState state,
    required bool tombstone,
  }) {
    if (tombstone || !manifest.active) return false;
    return now.millisecondsSinceEpoch >= state.bannerSnoozeUntilMs;
  }

  /// Состояние после того, как экран открылся сам. Считаем при ОТКРЫТИИ, а не при нажатии: «Позже» и закрытие системной кнопкой — тот же показ.
  static BridgeScheduleState afterAutoShow(BridgeScheduleState s, DateTime now) =>
      BridgeScheduleState(autoCount: s.autoCount + 1, lastAutoAtMs: now.millisecondsSinceEpoch, bannerSnoozeUntilMs: s.bannerSnoozeUntilMs);
}
