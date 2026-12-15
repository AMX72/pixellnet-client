import 'dart:async';

import 'package:hiddify/core/db/db.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/utils/preferences_utils.dart';
import 'package:hiddify/features/per_app_proxy/data/selected_data_provider.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_by_process.dart';
import 'package:hiddify/features/per_app_proxy/model/per_app_proxy_mode.dart';
import 'package:hiddify/features/per_app_proxy/model/pkg_flag.dart';
import 'package:hiddify/features/per_app_proxy/model/windows_process_name.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Выбор человека (база) → настройки приложения, из которых берутся и настройки ядра, и переподключение (T-035, Windows).
/// То же, что делает `PerAppProxyService` на Android, но без списка установленных пакетов: программ Windows «установленными»
/// не отфильтровать (программа, закрытая сейчас, остаётся в списке), поэтому берутся все отметки, у которых имя похоже на
/// имя процесса Windows (`chrome.exe`). Пакеты Android, которые мог принести «Автовыбор» или импорт, отсеиваются здесь же.
///
/// Включается в `app.dart` на Windows. Остальные системы — `null`, ничего не слушаем.
final windowsPerAppServiceProvider = Provider<WindowsPerAppService?>((ref) {
  if (!ref.watch(perAppByProcessProvider)) return null;
  final service = WindowsPerAppService(ref);
  ref.onDispose(service.dispose);
  return service;
});

class WindowsPerAppService with AppLogger {
  WindowsPerAppService(this._ref) {
    final data = _ref.read(appProxyDataSourceProvider);
    _subscriptions = [
      data.watchAll(mode: AppProxyMode.include).listen((entries) => _write(Preferences.includeApps, _active(entries))),
      data.watchAll(mode: AppProxyMode.exclude).listen((entries) => _write(Preferences.excludeApps, _active(entries))),
    ];
  }

  final Ref _ref;
  late final List<StreamSubscription<dynamic>> _subscriptions;

  /// Имена отмеченных программ: без тех, что человек снял («force deselection» у автовыбора), и без не-программ.
  static List<String> _active(Iterable<AppProxyEntry> entries) => windowsProcessNames([
    for (final entry in entries)
      if (!PkgFlag.forceDeselection.check(entry.flags)) entry.pkgName,
  ]);

  void _write(StateNotifierProvider<PreferencesNotifier<List<String>, List<String>>, List<String>> provider, List<String> names) {
    // тот же набор не пишем заново: ни записи в настройки, ни лишнего пробуждения слушателей
    if (_sameNames(_ref.read(provider), names)) return;
    unawaited(_ref.read(provider.notifier).update(names));
  }

  static bool _sameNames(List<String> saved, List<String> names) {
    final a = windowsProcessNames(saved);
    return a.length == names.length && a.asMap().entries.every((e) => e.value == names[e.key]);
  }

  void dispose() {
    for (final subscription in _subscriptions) {
      subscription.cancel();
    }
  }
}
