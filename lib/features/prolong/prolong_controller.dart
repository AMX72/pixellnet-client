import 'dart:async';
import 'dart:io' show Platform;

import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/localization/locale_preferences.dart';
import 'package:hiddify/features/diagnostics/diagnostics_service.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/prolong/prolong_service.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Связка экрана «Продлить доступ» с приложением: откуда берутся `sub`, `install_id`, версия, язык.
///
/// - `sub` — токен из адреса подписки **активного** профиля. Профиля нет (экран «пробный закончился» после
///   переустановки) — поле не отправляется, сервер ищет по `install_id` (договор 1.1).
/// - `install_id` — тот же, что у пробного периода (`TrialService`).
final prolongControllerProvider = Provider<ProlongController>((ref) => ProlongController(ref));

class ProlongController {
  ProlongController(this._ref, {ProlongService? service}) : _service = service ?? ProlongService();

  final Ref _ref;
  final ProlongService _service;

  /// Заявка уже была (в пределах суток) — экран показывает это сразу, не дожидаясь нажатия.
  Future<ProlongMemo?> remembered() async => _service.remembered(await SharedPreferences.getInstance());

  Future<ProlongOutcome> request() async {
    final prefs = await SharedPreferences.getInstance();
    final profile = _ref.read(activeProfileProvider).valueOrNull;
    final trial = TrialService.instance;
    final outcome = await _service.request(
      prefs: prefs,
      subUrl: profile is RemoteProfileEntity ? profile.url : null,
      installId: await trial.installId(),
      appVersion: await trial.appVersion(),
      os: Platform.operatingSystem,
      lang: _ref.read(localePreferencesProvider).languageCode,
      userAgent: _ref.read(appInfoProvider).valueOrNull?.userAgent ?? 'Pixellnet',
    );
    // В журнал — только итог: ни токена, ни адреса.
    DiagnosticsService.instance.event('prolong.${outcome.name}');
    if (outcome == ProlongOutcome.sent) {
      unawaited(_ref.read(prolongRefreshProvider).restart());
    }
    return outcome;
  }
}

/// Обновление подписки после заявки: каждые 45 минут в течение 48 часов (договор T-028, версия 1.1).
///
/// Расписание считается по времени заявки из SharedPreferences ([ProlongRefreshPlan]), поэтому переживает
/// перезапуск: провайдер читают при открытии главного экрана, он сам находит нужный момент.
/// Пока процесс приложения не живёт, обновления нет — первое наступит после запуска (через 20 секунд, если пора).
///
/// - Профиль есть — `upsertRemote` его адреса: новый срок подтянется.
/// - Профиля нет — просим подписку заново по `install_id` тем же путём, что первый запуск (`POST /api/trial`
///   и добавление профиля), чтобы продлённая запись подтянулась сама.
final prolongRefreshProvider = Provider<ProlongRefresh>((ref) {
  final refresh = ProlongRefresh(ref);
  ref.onDispose(refresh.dispose);
  unawaited(refresh.restart());
  return refresh;
});

class ProlongRefresh {
  ProlongRefresh(this._ref);

  final Ref _ref;
  Timer? _timer;
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    _timer?.cancel();
  }

  /// Пересчитать расписание по сохранённому времени заявки и поставить ближайший таймер.
  Future<void> restart() async {
    _timer?.cancel();
    final prefs = await SharedPreferences.getInstance();
    if (_disposed) return;
    final delay = ProlongRefreshPlan.nextDelay(
      lastSentMs: prefs.getInt(ProlongService.kPrefLastSent),
      lastRefreshMs: prefs.getInt(ProlongService.kPrefLastRefresh),
      now: DateTime.now(),
    );
    if (delay == null) return;
    _timer = Timer(delay, _tick);
  }

  Future<void> _tick() async {
    final prefs = await SharedPreferences.getInstance();
    if (_disposed) return;
    final now = DateTime.now();
    if (!ProlongRefreshPlan.inWindow(lastSentMs: prefs.getInt(ProlongService.kPrefLastSent), now: now)) return;
    await _refreshOnce();
    if (_disposed) return;
    await prefs.setInt(ProlongService.kPrefLastRefresh, now.millisecondsSinceEpoch);
    await restart();
  }

  Future<void> _refreshOnce() async {
    final events = DiagnosticsService.instance;
    try {
      final repo = await _ref.read(profileRepositoryProvider.future);
      final profile = _ref.read(activeProfileProvider).valueOrNull;
      if (profile is RemoteProfileEntity) {
        await repo.upsertRemote(profile.url).run();
        events.event('prolong.refresh', {'mode': 'profile'});
      } else if (!await _ref.read(hasAnyProfileProvider.future)) {
        final info = await TrialService.instance.obtainTrial();
        await repo.upsertRemote(info.subscriptionUrl).run();
        events.event('prolong.refresh', {'mode': 'trial'});
      }
    } on TrialException catch (e) {
      // 410: запись ещё не продлена — попробуем в следующий раз.
      events.event('prolong.refresh_failed', {'trial_expired': e.isExpired});
    } on Object catch (e) {
      events.event('prolong.refresh_failed', {'error': e.runtimeType.toString()});
    }
  }
}
