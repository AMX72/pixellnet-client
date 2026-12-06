/// T-027, шаг 4, п. 1 §3.4 — порядок запуска: перенос ключа раньше приветствия и автоматического пробного периода.
///
/// Чистая функция без Flutter и Riverpod: главный экран спрашивает её, что показывать и можно ли стартовать пробный период,
/// а тест проверяет таблицу решений. Раньше `showWelcomeProvider.value ?? false` в первом кадре давал «приветствие не нужно»
/// и запускал пробный период ещё до того, как стало известно, нужно ли приветствие (гонка).
library;

final class StartupDecision {
  const StartupDecision({required this.showMigrationOverlay, required this.showWelcome, required this.startAutoTrial});

  /// «Переносим ваш ключ доступа…» поверх главного экрана.
  final bool showMigrationOverlay;

  /// Показать приветствие (только когда перенос закончен, а приветствие ещё не пройдено).
  final bool showWelcome;

  /// Можно запускать автоматический пробный период.
  final bool startAutoTrial;
}

/// [migrating] — ворота переноса ещё не открылись; [welcomeLoading] — ещё неизвестно, пройдено ли приветствие;
/// [welcomeNeeded] — приветствие не пройдено (значение известно только когда [welcomeLoading] ложно).
StartupDecision decideStartup({required bool migrating, required bool welcomeLoading, required bool welcomeNeeded}) {
  if (migrating) {
    return const StartupDecision(showMigrationOverlay: true, showWelcome: false, startAutoTrial: false);
  }
  if (welcomeLoading) {
    return const StartupDecision(showMigrationOverlay: false, showWelcome: false, startAutoTrial: false);
  }
  if (welcomeNeeded) {
    return const StartupDecision(showMigrationOverlay: false, showWelcome: true, startAutoTrial: false);
  }
  return const StartupDecision(showMigrationOverlay: false, showWelcome: false, startAutoTrial: true);
}
