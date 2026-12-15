/// Порядок запуска главного экрана: стартует ли автоматический пробный период.
///
/// Вынесено из `HomePage.build`, чтобы тест проходил по тому же пути, что и приложение: нажатие на экране приветствия →
/// отметка «приветствие пройдено» → решение → запуск `autoTrialProvider`. Пробный период стартует ТОЛЬКО когда приветствие
/// пройдено, а пройденным его делает единственное действие — «Попробовать 7 дней» (`WelcomePage._startTrial`);
/// «У меня уже есть ключ» отметки не ставит.
library;

import 'package:hiddify/features/onboarding/welcome_page.dart';
import 'package:hiddify/features/trial/auto_trial_provider.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Состояние автоматического пробного периода для главного экрана: пока приветствие не пройдено или пока ещё неизвестно,
/// пройдено ли оно, — `data(null)`; `autoTrialProvider` при этом даже не создаётся (к серверу за пробным никто не ходит).
///
/// Вторая половина условия — гонка первого кадра: настройка «приветствие пройдено» читается асинхронно, а раньше
/// `showWelcomeProvider.value ?? false` в первом кадре давал «приветствие не нужно» и запускал пробный период ещё до того,
/// как человек что-то выбрал (на свежей установке пробный ключ уже лежал в приложении, а «У меня уже есть ключ» опаздывал).
/// Тот же порядок, что `decideStartup` в новом приложении (ветка «приветствие ещё читается — пробный не стартует»).
final startupAutoTrialProvider = Provider<AsyncValue<TrialInfo?>>((ref) {
  final welcome = ref.watch(showWelcomeProvider);
  if (welcome.isLoading || (welcome.value ?? false)) return const AsyncValue<TrialInfo?>.data(null);
  return ref.watch(autoTrialProvider);
});
