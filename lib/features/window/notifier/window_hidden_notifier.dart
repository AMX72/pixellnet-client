// T-040: окно не на экране (свёрнуто или в трее) — только на ПК. Нужно, чтобы не держать потоки, которые рисуют одно окно
// (статистика трафика раз в секунду). Потеря фокуса (`inactive`) сюда не относится: окно видно, цифры должны идти.
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:window_manager/window_manager.dart';

final windowHiddenProvider = NotifierProvider<WindowHiddenNotifier, bool>(WindowHiddenNotifier.new);

class WindowHiddenNotifier extends Notifier<bool> with WidgetsBindingObserver {
  /// Пришло хоть одно известие о видимости окна — запоздавший ответ `isVisible()` его не перебивает.
  bool _known = false;

  @override
  bool build() {
    if (!PlatformUtils.isDesktop) return false;
    final binding = WidgetsBinding.instance..addObserver(this);
    ref.onDispose(() => binding.removeObserver(this));
    final lifecycle = binding.lifecycleState;
    _known = lifecycle != null;
    // «Тихий запуск»: окно ещё ни разу не показывали, и движок о нём может молчать.
    if (lifecycle == null && ref.read(Preferences.silentStart)) unawaited(_checkStartedHidden());
    return lifecycle != null && _isHidden(lifecycle);
  }

  static bool _isHidden(AppLifecycleState s) => s == AppLifecycleState.hidden || s == AppLifecycleState.paused;

  Future<void> _checkStartedHidden() async {
    try {
      final visible = await windowManager.isVisible();
      if (!_known && !visible) state = true;
    } catch (_) {
      // не узнали — считаем окно видимым: лучше лишний поток, чем окно без цифр
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _known = true;
    this.state = _isHidden(state);
  }

  /// Окно показали из приложения (значок у часов, запуск) — не ждём, что об этом сообщит движок.
  void shown() {
    _known = true;
    state = false;
  }
}
