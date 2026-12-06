// T-027, шаг 3 (А2.7) — баннер «Перейти на PXLLNET» на главной и автооткрытие экрана перехода по расписанию К-2.
// Только в мосте: в новом приложении и на других платформах виджет ничего не рисует. Само расписание — BridgeSchedule (тесты).
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:gap/gap.dart';
import 'package:go_router/go_router.dart';
import 'package:hiddify/core/brand/pixellnet_brand.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';
import 'package:hiddify/features/migration/bridge/bridge_schedule.dart';
import 'package:hiddify/features/migration/bridge/bridge_services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

class BridgeOfferBanner extends ConsumerStatefulWidget {
  const BridgeOfferBanner({super.key});

  @override
  ConsumerState<BridgeOfferBanner> createState() => _BridgeOfferBannerState();
}

class _BridgeOfferBannerState extends ConsumerState<BridgeOfferBanner> {
  bool _opening = false;

  Future<void> _autoOpen(BridgeOfferAction action) async {
    // дать главному экрану прорисоваться и не открывать поверх другого окна
    await Future<void>.delayed(const Duration(seconds: 2));
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) {
      _opening = false; // поверх открыто другое окно — попробуем при следующей перерисовке
      return;
    }
    bridgeScreenShownThisLaunch = true;
    // по расписанию первых двух недель считаем показ; «при каждом запуске» после срока не считаем (их число не ограничено)
    if (action == BridgeOfferAction.showScreen) await bridgeMarkAutoShown(ref);
    if (!mounted) return;
    context.push('/bridge-offer');
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isAndroid) return const SizedBox.shrink();
    final info = ref.watch(buildInfoProvider).valueOrNull;
    if (info == null || !info.isBridge) return const SizedBox.shrink();

    final action = ref.watch(bridgeOfferActionProvider);
    if (!_opening &&
        !bridgeScreenShownThisLaunch &&
        (action == BridgeOfferAction.showScreen || action == BridgeOfferAction.showDeadlineScreen)) {
      _opening = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _autoOpen(action));
    }

    final manifest = ref.watch(bridgeManifestProvider).valueOrNull;
    if (manifest == null ||
        !BridgeSchedule.bannerVisible(
          now: DateTime.now(),
          manifest: manifest,
          state: ref.watch(bridgeScheduleStateProvider),
          tombstone: ref.watch(bridgeTombstoneProvider),
        )) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Material(
        color: PixellnetBrand.accent.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => context.push('/bridge-offer'),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
            child: Row(
              children: [
                Icon(Icons.system_update_outlined, color: theme.colorScheme.onSurface, size: 20),
                const Gap(10),
                Expanded(
                  child: Text(t.ui.bridge.banner, style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600)),
                ),
                const Icon(Icons.chevron_right, size: 20),
                // Крестик обязателен: отказ уважаем (психолог текстов, П3)
                IconButton(
                  icon: const Icon(Icons.close_outlined, size: 18),
                  color: theme.colorScheme.onSurfaceVariant,
                  onPressed: () => bridgeSnoozeBanner(ref),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
