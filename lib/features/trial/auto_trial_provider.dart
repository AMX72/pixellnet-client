import 'package:hiddify/features/diagnostics/diagnostics_service.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Zero-config auto-trial.
///
/// При первом обращении:
/// 0. (T-027) Ждёт ворота переноса ключа от моста: пока `migrationGateProvider` не открылся, пробный не создаётся —
///    иначе он успел бы создать подписку и свой `install_id`, пока ключ ещё переносится (проект переезда §3.4).
///    Если перенесённые ссылки ещё докачиваются, пробный тоже не создаётся: профиль из моста уже есть, и `POST /api/trial`
///    не вызывается вообще (иначе платному или «ручному» человеку сервер создал бы лишний пробный).
/// 1. Проверяет — есть ли активный профиль (юзер сам импортировал раньше).
/// 2. Если нет — вызывает `TrialService.obtainTrial()` через pixellnet-api.
/// 3. Импортирует полученный `sub_url` через `ProfileRepository.upsertRemote()`.
/// 4. Возвращает [TrialInfo] в качестве data.
///
/// UI (HomePage) слушает этот провайдер и показывает splash пока идёт запрос,
/// либо кнопку Retry при ошибке.
final autoTrialProvider = FutureProvider<TrialInfo?>((ref) async {
  await ref.watch(migrationGateProvider.future);

  final flags = await ref.read(migrationFlagsProvider.future);
  if (flags.hasPending) {
    DiagnosticsService.instance.event('auto_trial.skip', {'reason': 'migration_pending'});
    return null;
  }

  final hasProfile = await ref.watch(hasAnyProfileProvider.future);
  if (hasProfile) {
    return null;
  }

  DiagnosticsService.instance.event('auto_trial.start');

  final trial = ref.read(trialServiceProvider);
  final cached = await trial.loadCached();
  final TrialInfo info;
  if (cached != null && !cached.isExpired) {
    info = cached;
    DiagnosticsService.instance.event('auto_trial.cached', {'days_left': info.daysLeft});
  } else {
    info = await trial.obtainTrial();
  }

  final repo = await ref.read(profileRepositoryProvider.future);
  final result = await repo.upsertRemote(info.subscriptionUrl).run();
  result.fold(
    (failure) {
      DiagnosticsService.instance.event('auto_trial.import_failed', {'error': failure.toString()});
      throw TrialException('profile import failed', kind: TrialFailure.importFailed, detail: failure.toString());
    },
    (_) {
      DiagnosticsService.instance.event('auto_trial.imported');
    },
  );

  return info;
});
