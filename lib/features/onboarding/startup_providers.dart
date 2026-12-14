/// Порядок запуска главного экрана: что показать и стартует ли автоматический пробный период.
///
/// Вынесено из `HomePage.build`, чтобы тест проходил по тому же пути, что и приложение: нажатие на экране приветствия →
/// отметка «приветствие пройдено» → решение → запуск `autoTrialProvider`. Сама таблица решений — `decideStartup`
/// (startup_gate.dart, чистая функция). Пробный период стартует ТОЛЬКО когда приветствие пройдено, а пройденным его
/// делает единственное действие — «Попробовать 7 дней» (`WelcomePage._startTrial`); «У меня уже есть ключ» отметки не ставит.
library;

import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/migration/startup_gate.dart';
import 'package:hiddify/features/onboarding/welcome_page.dart';
import 'package:hiddify/features/trial/auto_trial_provider.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-027: перенос ключа от моста идёт раньше приветствия и автоматического пробного периода. Пока он идёт или пока
/// неизвестно, нужно ли приветствие, пробный не стартует (раньше `value ?? false` запускал его уже в первом кадре).
final startupDecisionProvider = Provider<StartupDecision>((ref) {
  final welcomeAsync = ref.watch(showWelcomeProvider);
  return decideStartup(
    migrating: ref.watch(migrationGateProvider).isLoading,
    welcomeLoading: welcomeAsync.isLoading,
    welcomeNeeded: welcomeAsync.value ?? false,
  );
});

/// Состояние автоматического пробного периода для главного экрана: пока решение «не стартовать» — `data(null)`,
/// `autoTrialProvider` при этом даже не создаётся (к серверу за пробным никто не ходит).
final startupAutoTrialProvider = Provider<AsyncValue<TrialInfo?>>((ref) {
  final startup = ref.watch(startupDecisionProvider);
  return startup.startAutoTrial ? ref.watch(autoTrialProvider) : const AsyncValue<TrialInfo?>.data(null);
});
