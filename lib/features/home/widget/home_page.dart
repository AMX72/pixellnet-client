import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:dartx/dartx.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter/services.dart';
import 'package:gap/gap.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/localization/locale_extensions.dart';
import 'package:hiddify/core/localization/locale_preferences.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/gen/translations.g.dart' show Translations;
import 'package:hiddify/features/connection/model/connection_presentation.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/utils/alerts.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/auto_start/notifier/auto_start_notifier.dart';
import 'package:hiddify/features/background_guard/background_guard.dart';
import 'package:hiddify/features/background_guard/channel_recheck.dart';
import 'package:hiddify/features/migration/bridge/bridge_offer_banner.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/profile/notifier/profile_notifier.dart';
import 'package:hiddify/features/profile/overview/profiles_notifier.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/features/proxy/channel_status.dart';
import 'package:hiddify/features/proxy/model/proxy_failure.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/core/brand/app_name.dart';
import 'package:hiddify/core/brand/pixellnet_brand.dart';
import 'package:hiddify/features/stats/notifier/stats_notifier.dart';
import 'package:hiddify/features/home/widget/ping_graph.dart';
import 'package:hiddify/features/profile/notifier/auto_profile_refresh_notifier.dart';
import 'package:hiddify/features/updater/auto_update_notifier.dart';
import 'package:hiddify/features/updater/changelog_sheet.dart';
import 'package:hiddify/features/updater/update_dialog.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/hiddifycore/core_setup_problem.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/features/connection/notifier/vpn_permission_recovery.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/migration/migration_ui_state.dart';
import 'package:hiddify/features/migration/startup_gate.dart';
import 'package:hiddify/features/migration/widget/migration_widgets.dart';
import 'package:hiddify/features/onboarding/welcome_page.dart';
import 'package:hiddify/features/prolong/prolong_controller.dart';
import 'package:hiddify/features/prolong/prolong_home_button.dart';
import 'package:hiddify/features/prolong/prolong_offer.dart';
import 'package:hiddify/features/prolong/prolong_page.dart';
import 'package:hiddify/features/trial/auto_trial_provider.dart';
import 'package:hiddify/features/trial/trial_service.dart';
import 'package:hiddify/features/trial/widget/trial_expired_page.dart';
import 'package:hiddify/gen/assets.gen.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Текст для людей по причине сбоя пробного периода (на языке приложения).
String _trialErrorText(Translations t, Object? error) {
  if (error is TrialException) {
    switch (error.kind) {
      case TrialFailure.server:
        return t.ui.trial.errServer(code: error.detail ?? '');
      case TrialFailure.emptyResponse:
        return t.ui.trial.errEmpty;
      case TrialFailure.importFailed:
        return t.ui.trial.errImport(failure: error.detail ?? '');
      case null:
        break;
    }
  }
  return t.ui.trial.checkInternet;
}

class HomePage extends HookConsumerWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    // T-027: перенос ключа от моста идёт раньше приветствия и автоматического пробного периода. Пока он идёт или пока
    // неизвестно, нужно ли приветствие, пробный не стартует (раньше `value ?? false` запускал его уже в первом кадре).
    final welcomeAsync = ref.watch(showWelcomeProvider);
    final startup = decideStartup(
      migrating: ref.watch(migrationGateProvider).isLoading,
      welcomeLoading: welcomeAsync.isLoading,
      welcomeNeeded: welcomeAsync.value ?? false,
    );
    final migrating = startup.showMigrationOverlay;
    final showWelcome = startup.showWelcome;
    final hasProfile = ref.watch(hasAnyProfileProvider).value ?? false;
    final autoTrial = startup.startAutoTrial ? ref.watch(autoTrialProvider) : const AsyncValue<TrialInfo?>.data(null);
    final migrationStage = ref.watch(migrationStageProvider);
    ref.watch(autoUpdateStateProvider);
    // ignore: unused_local_variable
    final profileRefreshState = ref.watch(autoProfileRefreshProvider);
    ref.listen<AutoProfileRefreshState>(autoProfileRefreshProvider, (prev, next) {
      if (next.pendingAsk && !(prev?.pendingAsk ?? false)) {
        _showProfileRefreshAskSheet(context, ref);
      }
    });
    final vpnPermState = ref.watch(vpnPermissionRecoveryProvider);
    // v0.1.101: пока главный экран жив — быстрая перепроверка каналов после сбоев сети.
    ref.watch(channelRecheckProvider);
    // T-028: после заявки на продление подписка обновляется каждые 45 минут в течение 48 часов;
    // расписание берётся из сохранённого времени заявки, поэтому переживает перезапуск.
    ref.watch(prolongRefreshProvider);

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Assets.images.logo.svg(height: 20),
            const Gap(10),
            Text(t.common.appTitle.branded),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.more_vert_outlined),
            tooltip: t.ui.home.menu,
            onPressed: () => _showOverflowSheet(context, ref),
          ),
          const Gap(4),
        ],
      ),
      body: Stack(
        children: [
          Center(
            child: ConstrainedBox(
              // Windows/desktop — compact Mullvad-style 480px; mobile — wider 640.
              constraints: BoxConstraints(maxWidth: Platform.isWindows || Platform.isLinux || Platform.isMacOS ? 480 : 640),
              child: CustomScrollView(
                slivers: [
                  const SliverToBoxAdapter(child: MigrationNoticeSliver()),
                  const SliverToBoxAdapter(child: BridgeOfferBanner()),
                  const SliverToBoxAdapter(child: _UpdateAvailableBanner()),
                  const SliverToBoxAdapter(child: _PostUpdateBanner()),
                  const SliverToBoxAdapter(child: BackgroundGuardBanner()),
                  const SliverToBoxAdapter(child: StatusHero()),
                  const SliverToBoxAdapter(child: _SubscriptionSection()),
                  const SliverToBoxAdapter(child: ExpirySection()),
                  const SliverToBoxAdapter(child: _TrafficSection()),
                  const SliverToBoxAdapter(child: _SettingsSection()),
                  const SliverToBoxAdapter(child: _FooterRow()),
                  const SliverToBoxAdapter(child: SizedBox(height: 24)),
                ],
              ),
            ),
          ),
          if (showWelcome && !hasProfile)
            const Positioned.fill(child: WelcomePage()),
          // T-027: после переноса — «Ключ доступа перенесён» → «Подключить» → только потом «Старое приложение больше не нужно».
          if (migrationStage != MigrationStage.none) const Positioned.fill(child: MigrationFlowHost()),
          if (autoTrial.isLoading)
            Container(
              color: theme.scaffoldBackgroundColor.withValues(alpha: 0.9),
              alignment: Alignment.center,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(width: 44, height: 44, child: CircularProgressIndicator(strokeWidth: 2.5)),
                  const Gap(20),
                  Text(t.ui.trial.preparing,
                      style: theme.textTheme.titleMedium, textAlign: TextAlign.center),
                  const Gap(6),
                  Text(t.ui.trial.oneSecond,
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                ],
              ),
            ),
          if (autoTrial.hasError)
            if (autoTrial.error is TrialException && (autoTrial.error as TrialException).isExpired)
              const TrialExpiredPage()
            else
              Container(
                color: theme.scaffoldBackgroundColor.withValues(alpha: 0.95),
                alignment: Alignment.center,
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.wifi_off_outlined, size: 44, color: theme.colorScheme.error),
                    const Gap(16),
                    Text(t.ui.trial.createFailed,
                        style: theme.textTheme.titleMedium, textAlign: TextAlign.center),
                    const Gap(6),
                    Text(
                      _trialErrorText(t, autoTrial.error),
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      textAlign: TextAlign.center,
                    ),
                    const Gap(20),
                    OutlinedButton(
                      onPressed: () => ref.invalidate(autoTrialProvider),
                      child: Text(t.ui.trial.retry),
                    ),
                  ],
                ),
              ),
          if (vpnPermState != VpnPermissionState.ok)
            Positioned(
              left: 16,
              right: 16,
              top: 8,
              child: _VpnPermissionBanner(state: vpnPermState),
            ),
          if (migrating) const Positioned.fill(child: MigrationProgressOverlay()),
        ],
      ),
    );
  }

  static void _showOverflowSheet(BuildContext context, WidgetRef ref) {
    final t = ref.read(translationsProvider).requireValue;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.show_chart_outlined, size: 20),
                title: Text(t.ui.dev.diagnostics),
                onTap: () {
                  Navigator.of(ctx).pop();
                  context.pushNamed('developer');
                },
              ),
              ListTile(
                leading: const Icon(Icons.description_outlined, size: 20),
                title: Text(t.ui.home.logs),
                onTap: () {
                  Navigator.of(ctx).pop();
                  context.pushNamed('logs');
                },
              ),
              if (Platform.isAndroid)
                ListTile(
                  leading: const Icon(Icons.battery_charging_full_outlined, size: 20),
                  title: Text(t.ui.guard.bgTitle),
                  subtitle: Text(t.ui.home.bgHint.branded,
                      style: const TextStyle(fontSize: 12)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    showBackgroundGuardSheet(context);
                  },
                ),
              ListTile(
                leading: const Icon(Icons.ios_share_outlined, size: 20),
                title: Text(t.ui.about.shareApp),
                subtitle: Text(t.ui.home.shareHint,
                    style: const TextStyle(fontSize: 12)),
                onTap: () async {
                  Navigator.of(ctx).pop();
                  await PixellnetBrand.shareApp(t);
                },
              ),
              ListTile(
                leading: const Icon(Icons.cloud_download_outlined, size: 20),
                title: Text(t.ui.home.otherVersions),
                subtitle: Text(t.ui.home.otherVersionsHint,
                    style: const TextStyle(fontSize: 12)),
                onTap: () async {
                  Navigator.of(ctx).pop();
                  await launchUrl(
                    Uri.parse('https://download.pixellnet.com'),
                    mode: LaunchMode.externalApplication,
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.info_outline, size: 20),
                title: Text(t.ui.dev.aboutProgram),
                onTap: () {
                  Navigator.of(ctx).pop();
                  context.pushNamed('about');
                },
              ),
              const Gap(8),
            ],
          ),
        );
      },
    );
  }

  /// v0.1.38: bottom sheet «Обновить прокси-каналы?» для mode=ask.
  static void _showProfileRefreshAskSheet(
      BuildContext context, WidgetRef ref) {
    final t = ref.read(translationsProvider).requireValue;
    showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(24, 20, 24, 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Icon(Icons.cloud_sync_outlined, size: 36),
            const SizedBox(height: 12),
            Text(
              t.ui.home.refreshAskTitle,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              t.ui.home.refreshAskText,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 14),
            ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                ref
                    .read(autoProfileRefreshProvider.notifier)
                    .confirmRefresh();
              },
              child: Text(t.ui.common.update),
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                ref.read(autoProfileRefreshProvider.notifier).dismissAsk();
              },
              child: Text(t.ui.common.notNow),
            ),
          ],
        ),
      ),
    );
  }
}

/// Info-strip с live-скоростью: `Gandalf · 45ms · vless · ↑12KB/s ↓340KB/s`.
///
/// Дизайн (app-designer bimodal spec): 11sp Mono muted alpha 55% — домохозяйка
/// не замечает (как EXIF), IT-юзер сразу видит нужное. Обновляется каждую
/// секунду через Timer.periodic, скорость вычисляется как delta upload/
/// download от предыдущего тика. Long-press копирует в буфер обмена.
class _InfoStrip extends ConsumerStatefulWidget {
  const _InfoStrip();

  @override
  ConsumerState<_InfoStrip> createState() => _InfoStripState();
}

class _InfoStripState extends ConsumerState<_InfoStrip> {
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final connection = ref.watch(connectionNotifierProvider).valueOrNull;
    if (connection is! Connected) return const SizedBox.shrink();

    final active = ref.watch(activeProxyNotifierProvider).valueOrNull;
    if (active == null) return const SizedBox.shrink();

    // v0.1.25: скорости из SystemInfo.uplink/downlink (bytes/sec от sing-box
    // core через gRPC). Раньше вычислял delta от active.upload вручную —
    // не работало потому что active.upload = cumulative от group-outbound,
    // не активной сессии. Восстановлено из baseline v0.1.0 stats-модуль.
    final stats = ref.watch(statsNotifierProvider).valueOrNull;
    final upSpeed = (stats?.uplink.toInt() ?? 0).toDouble();
    final downSpeed = (stats?.downlink.toInt() ?? 0).toDouble();

    final delay = active.urlTestDelay;
    final delayText = delay > 0 && delay < 65000 ? '${delay}ms' : '—';
    final name = active.tagDisplay.isNotEmpty
        ? active.tagDisplay
        : (active.tag.isNotEmpty ? active.tag : '—');
    // 0.1.105 (Р0.2): тип канала из ядра на экране не показываем.
    final speedPart = '↑${_formatSpeed(upSpeed)} ↓${_formatSpeed(downSpeed)}';
    final parts = [name, delayText, speedPart];
    final line = parts.join(' · ');

    return GestureDetector(
      // Тап → session sheet с деталями (v0.1.22)
      onTap: () => _showSessionSheet(context, active, upSpeed, downSpeed),
      onLongPress: () async {
        await Clipboard.setData(ClipboardData(text: line));
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Скопировано')),
        );
      },
      child: Text(
        line,
        textAlign: TextAlign.center,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontFamily: 'Consolas',
          fontSize: 11,
          color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
          letterSpacing: 0.3,
        ),
      ),
    );
  }

  static String _formatSpeed(double bytesPerSec) {
    if (bytesPerSec < 1024) return '${bytesPerSec.toInt()}B/s';
    if (bytesPerSec < 1024 * 1024) return '${(bytesPerSec / 1024).toStringAsFixed(0)}KB/s';
    return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)}MB/s';
  }

  void _showSessionSheet(BuildContext context, OutboundInfo active, double up, double down) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final rows = <(String, String)>[
          ('Канал', active.tagDisplay.isNotEmpty ? active.tagDisplay : active.tag),
          ('Страна', active.ipinfo.countryCode.isNotEmpty ? active.ipinfo.countryCode : '—'),
          ('IP выходной',
              active.ipinfo.ip.isNotEmpty ? active.ipinfo.ip : '—'),
          ('Провайдер (ASN)',
              active.ipinfo.org.isNotEmpty ? active.ipinfo.org : '—'),
          ('Задержка',
              active.urlTestDelay > 0 && active.urlTestDelay < 65000
                  ? '${active.urlTestDelay} мс'
                  : '—'),
          ('Скорость сейчас',
              '↑${_formatSpeed(up)}  ↓${_formatSpeed(down)}'),
          ('Всего за сессию',
              '↑${_bytes(active.upload.toInt())}  ↓${_bytes(active.download.toInt())}'),
        ];
        // 0.1.105 (Р0.2): тип канала из ядра на экране не показываем,
        // но в «Скопировать для поддержки» он остаётся.
        final supportOnlyRows = <(String, String)>[('Протокол', active.type.isNotEmpty ? active.type : '—')];
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Сессия',
                    style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
                const Gap(4),
                Text('Технические детали текущего соединения',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                const Gap(16),
                // v0.1.29: live-график скорости за 60 секунд
                Container(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.download_outlined,
                              size: 14, color: theme.colorScheme.onSurfaceVariant),
                          const Gap(4),
                          Text('Скачивание за минуту',
                              style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant)),
                        ],
                      ),
                      const PingGraph(metric: PingMetric.downSpeed, height: 60),
                      const Gap(8),
                      Row(
                        children: [
                          Icon(Icons.upload_outlined,
                              size: 14, color: theme.colorScheme.onSurfaceVariant),
                          const Gap(4),
                          Text('Загрузка за минуту',
                              style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant)),
                        ],
                      ),
                      const PingGraph(metric: PingMetric.upSpeed, height: 60),
                    ],
                  ),
                ),
                const Gap(16),
                for (final r in rows) ...[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        flex: 5,
                        child: Text(r.$1,
                            style: theme.textTheme.bodyMedium?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant)),
                      ),
                      Expanded(
                        flex: 7,
                        child: Text(r.$2,
                            style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                                fontFamily: 'Consolas')),
                      ),
                    ],
                  ),
                  const Gap(10),
                ],
                const Gap(8),
                FilledButton.icon(
                  icon: const Icon(Icons.copy_outlined, size: 18),
                  label: const Text('Скопировать для поддержки'),
                  onPressed: () async {
                    final text = [...rows, ...supportOnlyRows].map((r) => '${r.$1}: ${r.$2}').join('\n');
                    await Clipboard.setData(ClipboardData(text: text));
                    if (!ctx.mounted) return;
                    Navigator.of(ctx).pop();
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Скопировано')),
                    );
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  static String _bytes(int b) {
    if (b < 1024) return '${b}B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)}KB';
    if (b < 1024 * 1024 * 1024) return '${(b / (1024 * 1024)).toStringAsFixed(1)}MB';
    return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)}GB';
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// v5 Dashboard sections (Material 3 Dark / AI Studio aesthetic).
// Table-row layout, hairline dividers, Google Sans Text + mono values.
// ═══════════════════════════════════════════════════════════════════════════

const double _kRowPadH = 20;

class _Row extends StatelessWidget {
  const _Row({
    required this.label,
    this.value,
    this.valueWidget,
    this.mono = false,
    this.trailing,
    this.onTap,
  });

  final String label;
  final String? value;
  final Widget? valueWidget;
  final bool mono;
  final Widget? trailing;
  final VoidCallback? onTap;

  Widget _label(ThemeData theme) => Text(
        label,
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w400,
          color: theme.colorScheme.onSurface,
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 36),
        padding: const EdgeInsets.symmetric(horizontal: _kRowPadH, vertical: 7),
        child: Row(
          children: [
            // Rows with a text value use a fixed-width label so all values start
            // at the same x; switch/chevron-only rows give the label full width.
            if (value != null)
              SizedBox(width: 140, child: _label(theme))
            else
              Expanded(child: _label(theme)),
            const Gap(12),
            if (valueWidget != null)
              valueWidget!
            else if (value != null)
              Expanded(
                child: Text(
                  value!,
                  textAlign: TextAlign.left,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  softWrap: false,
                  style: TextStyle(
                    fontSize: mono ? 13 : 14,
                    fontWeight: FontWeight.w400,
                    color: theme.colorScheme.onSurfaceVariant,
                    fontFamily: mono ? 'JetBrainsMono' : null,
                    fontFamilyFallback: mono ? const ['Consolas', 'monospace'] : null,
                    fontFeatures: mono ? const [FontFeature.tabularFigures()] : null,
                  ),
                ),
              ),
            // Right gutter is always reserved so every row's value column
            // ends at the same x coordinate, regardless of whether a chevron
            // or custom trailing is shown. Width = 6 gap + 18 icon = 24.
            const Gap(6),
            if (trailing != null)
              trailing!
            else if (onTap != null)
              Icon(Icons.chevron_right_outlined,
                  size: 18, color: theme.colorScheme.onSurfaceVariant)
            else
              const SizedBox(width: 18),
          ],
        ),
      ),
    );
  }
}

/// Hero секция сверху: dot + статус + sublabel + pill-кнопка.
///
/// T-027 (находки 1–3 каталога состояний В5.9): слово «Подключено» — только когда выбранный канал ответил
/// (`presentedConnectionProvider`, то же правило, что у значка у часов и уведомления Android); до ответа —
/// «Подключение…» с кнопкой «Отмена», и «Отмена» действительно отменяет (`cancelConnecting`).
/// Класс открытый только ради теста.
class StatusHero extends ConsumerWidget {
  const StatusHero({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final conn = ref.watch(presentedConnectionProvider);
    final active = ref.watch(activeProxyNotifierProvider).valueOrNull;

    // 4 состояния.
    Color dotColor;
    String statusTitle;
    String subtitle;
    String buttonLabel;
    bool buttonFilled;
    bool animateDot = false;

    final t = ref.watch(translationsProvider).requireValue;
    // Мелочи проверки #228: передний вход ядра занят чужой программой — под «Не подключено» человеку сказано, что делать
    // (раньше было только «Не подключено» без причины). Пока связь «Подключено» или «Подключение…», подсказки нет.
    String? problemText;
    if (conn is Connected) {
      dotColor = PixellnetBrand.success;
      statusTitle = t.connection.connected;
      final name = active?.tagDisplay.isNotEmpty == true
          ? active!.tagDisplay
          : (active?.tag ?? '—');
      final delay = active?.urlTestDelay ?? 0;
      final delayPart = delay > 0 && delay < 65000 ? ' · ${t.ui.common.ms(ms: delay)}' : '';
      subtitle = '$name$delayPart';
      buttonLabel = t.connection.disconnect;
      buttonFilled = false;
    } else if (conn is Connecting) {
      dotColor = PixellnetBrand.warning;
      statusTitle = t.connection.connecting;
      subtitle = t.pages.home.establishing;
      buttonLabel = t.pages.home.cancel;
      buttonFilled = false;
      animateDot = true;
    } else {
      dotColor = theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5);
      statusTitle = t.pages.home.notConnected;
      subtitle = t.connection.tapToConnect;
      buttonLabel = t.connection.connect;
      buttonFilled = true;
      problemText = ref.watch(coreSetupProblemProvider)?.message(t);
    }

    // «Отмена» при «Подключение…» раньше звала toggleConnection, а он в этом состоянии молча выходил (находка 3).
    final notifier = ref.read(connectionNotifierProvider.notifier);
    final VoidCallback onPressed = conn is Connecting ? notifier.cancelConnecting : notifier.toggleConnection;

    // Данные для inline-ссылок Сервер/Ключ.
    final serverName = active?.tagDisplay.isNotEmpty == true
        ? active!.tagDisplay
        : (active?.tag.isNotEmpty == true ? active!.tag : t.ui.home.auto);
    final delay = active?.urlTestDelay ?? 0;
    final delayPart = delay > 0 && delay < 65000 ? ' · ${t.ui.common.ms(ms: delay)}' : '';
    final activeProfile = ref.watch(activeProfileProvider).valueOrNull;
    final all = ref.watch(profilesNotifierProvider).valueOrNull ?? const [];
    final extraCount = (all.length - 1).clamp(0, 99);
    final keyMasked = _maskProfile(activeProfile?.name ?? '');
    final keyText = extraCount > 0 ? '$keyMasked · +$extraCount' : keyMasked;

    return Padding(
      padding: const EdgeInsets.fromLTRB(_kRowPadH, 16, _kRowPadH, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              _StatusDot(color: dotColor, animate: animateDot),
              const Gap(10),
              Expanded(
                child: Text(
                  statusTitle,
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w400,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
              ),
            ],
          ),
          if (problemText != null)
            Padding(
              // под словом статуса: 10 (точка) + 10 (отступ)
              padding: const EdgeInsets.only(left: 20, top: 6),
              child: Text(problemText, style: TextStyle(fontSize: 13, height: 1.3, color: PixellnetBrand.warning)),
            ),
          const Gap(10),
          _HeroInlineRow(
            label: null,
            value: '$serverName$delayPart',
            mono: true,
            onTap: () => _showServerSheet(context, ref),
          ),
          const Gap(14),
          SizedBox(
            width: double.infinity,
            height: 42,
            child: buttonFilled
                ? FilledButton(
                    onPressed: onPressed,
                    child: Text(buttonLabel),
                  )
                : OutlinedButton(
                    onPressed: onPressed,
                    child: Text(buttonLabel),
                  ),
          ),
        ],
      ),
    );
  }
}

class _StatusDot extends StatefulWidget {
  const _StatusDot({required this.color, this.animate = false});
  final Color color;
  final bool animate;

  @override
  State<_StatusDot> createState() => _StatusDotState();
}

class _StatusDotState extends State<_StatusDot> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );
    if (widget.animate) _ctrl.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(covariant _StatusDot old) {
    super.didUpdateWidget(old);
    if (widget.animate && !_ctrl.isAnimating) {
      _ctrl.repeat(reverse: true);
    } else if (!widget.animate && _ctrl.isAnimating) {
      _ctrl.stop();
      _ctrl.value = 1.0;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: widget.animate
          ? Tween<double>(begin: 0.4, end: 1.0).animate(_ctrl)
          : const AlwaysStoppedAnimation(1.0),
      child: Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
      ),
    );
  }
}

// Строки «Режим» на главной нет: владелец 28.11 — «строка режим на главной… мы это удалим… Нам достаточно вкладки «Отключить для приложений»». Переключатель режима работы остаётся в «Настройки → Входящие» и в меню у часов (Windows).

void _showServerSheet(BuildContext context, WidgetRef ref) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    constraints: BoxConstraints(
      maxHeight: MediaQuery.of(context).size.height * 0.75,
    ),
    builder: (ctx) {
      return const ServerPickerBody();
    },
  );
}

/// Что написать в окне «Выбор канала», когда список каналов не пришёл.
/// Связь выключена — готовая подсказка «Подключитесь, чтобы увидеть список каналов».
/// Любой другой сбой — ничего (`null`): сырой текст ошибки («ProxyFailure.…()», сообщение исключения) человеку не показываем
/// (каталог состояний, раздел 3.6), а своей строки для этого случая нет, новых строк в мост не добавляем.
/// Признак — тип ошибки, а не её текст: freezed пишет `serviceNotRunning` с маленькой буквы, и поиск по тексту не срабатывал никогда.
@visibleForTesting
String? serverPickerErrorText(Translations t, Object error) =>
    error is ServiceNotRunning ? t.ui.home.connectToSeeServers : null;

/// Окно «Выбор канала». Открытое имя — только ради теста.
@visibleForTesting
class ServerPickerBody extends ConsumerWidget {
  const ServerPickerBody({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    final proxies = ref.watch(proxiesOverviewNotifierProvider);

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    t.ui.home.serverTitle,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w500,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.refresh_outlined, size: 20),
                  tooltip: t.ui.home.refreshList,
                  color: theme.colorScheme.onSurfaceVariant,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(6),
                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                  onPressed: () async {
                    final active = ref.read(activeProfileProvider).valueOrNull;
                    if (active is RemoteProfileEntity) {
                      await ref
                          .read(updateProfileNotifierProvider(active.id).notifier)
                          .updateProfile(active);
                    }
                  },
                ),
                if (proxies.valueOrNull != null)
                  IconButton(
                    icon: const Icon(Icons.speed_outlined, size: 20),
                    tooltip: t.ui.home.checkPing,
                    color: theme.colorScheme.onSurfaceVariant,
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.all(6),
                    constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                    onPressed: () async {
                      final g = proxies.valueOrNull;
                      if (g == null) return;
                      await ref
                          .read(proxiesOverviewNotifierProvider.notifier)
                          .urlTest(g.tag);
                    },
                  ),
              ],
            ),
          ),
          Flexible(
            child: switch (proxies) {
              AsyncData(value: final group?) => _ServerList(group: group),
              AsyncData() => _ServerEmpty(msg: t.ui.home.noServers),
              AsyncError(:final error) => switch (serverPickerErrorText(t, error)) {
                  final text? => _ServerEmpty(msg: text),
                  // Любой другой сбой: текст ошибки не показываем вовсе, список просто пуст (обновить — кнопкой в шапке).
                  null => const SizedBox(height: 24),
                },
              _ => const Padding(
                  padding: EdgeInsets.all(32),
                  child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                ),
            },
          ),
          const Gap(8),
        ],
      ),
    );
  }
}

class _ServerEmpty extends StatelessWidget {
  const _ServerEmpty({required this.msg});
  final String msg;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 32),
      child: Text(
        msg,
        style: TextStyle(fontSize: 13, color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
    );
  }
}

class _ServerList extends ConsumerWidget {
  const _ServerList({required this.group});
  final OutboundGroup group;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final items = group.items;
    final t = ref.watch(translationsProvider).requireValue;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final item in items)
            InkWell(
              onTap: () async {
                Navigator.of(context).pop();
                if (item.tag != group.selected) {
                  await ref
                      .read(proxiesOverviewNotifierProvider.notifier)
                      .changeProxy(group.tag, item.tag);
                }
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.tagDisplay.isNotEmpty ? item.tagDisplay : item.tag,
                            style: TextStyle(fontSize: 14, color: theme.colorScheme.onSurface),
                          ),
                          // Подпись канала — «Работает / Не отвечает / Проверяем связь…» (вариант «В», владелец 28.11).
                          Text(
                            channelStatusLabel(t, item.urlTestDelay),
                            style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      item.urlTestDelay > 0 && item.urlTestDelay < 65000
                          ? t.ui.common.ms(ms: item.urlTestDelay)
                          : '—',
                      style: TextStyle(
                        fontSize: 13,
                        fontFamily: 'Consolas',
                        color: _pingColor(item.urlTestDelay, theme),
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const Gap(10),
                    if (item.tag == group.selected)
                      Icon(Icons.check_outlined, size: 18, color: theme.colorScheme.primary)
                    else
                      const SizedBox(width: 18),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Color _pingColor(int delayMs, ThemeData theme) {
    if (delayMs <= 0 || delayMs >= 65000) return theme.colorScheme.onSurfaceVariant;
    if (delayMs < 80) return PixellnetBrand.success;
    if (delayMs < 250) return theme.colorScheme.onSurface;
    return PixellnetBrand.warning;
  }
}

class _TrafficSection extends ConsumerWidget {
  const _TrafficSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final conn = ref.watch(connectionNotifierProvider).valueOrNull;
    if (conn is! Connected) return const SizedBox.shrink();

    final t = ref.watch(translationsProvider).requireValue;
    final stats = ref.watch(statsNotifierProvider).valueOrNull;
    final upSpeed = (stats?.uplink.toInt() ?? 0).toDouble();
    final downSpeed = (stats?.downlink.toInt() ?? 0).toDouble();
    final totalUp = stats?.uplinkTotal.toInt() ?? 0;
    final totalDown = stats?.downlinkTotal.toInt() ?? 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 10),
        _Row(
          label: t.ui.home.today,
          value: '↓ ${_bytesCompact(t, totalDown)}   ↑ ${_bytesCompact(t, totalUp)}',
          mono: true,
        ),
        _Row(
          label: t.ui.home.speed,
          value: '↓ ${_speedCompact(t, downSpeed)}   ↑ ${_speedCompact(t, upSpeed)}',
          mono: true,
        ),
      ],
    );
  }

  static String _bytesCompact(Translations t, int b) {
    if (b < 1024) return t.ui.units.b(n: b);
    if (b < 1024 * 1024) return t.ui.units.kb(n: (b / 1024).toStringAsFixed(1));
    if (b < 1024 * 1024 * 1024) return t.ui.units.mb(n: (b / (1024 * 1024)).toStringAsFixed(1));
    return t.ui.units.gb(n: (b / (1024 * 1024 * 1024)).toStringAsFixed(2));
  }

  static String _speedCompact(Translations t, double bps) {
    if (bps < 1024) return t.ui.units.bps(n: bps.toInt());
    if (bps < 1024 * 1024) return t.ui.units.kbps(n: (bps / 1024).toStringAsFixed(0));
    return t.ui.units.mbps(n: (bps / (1024 * 1024)).toStringAsFixed(1));
  }
}

/// Compact inline row inside the status hero (label · value › ).
/// Used for Сервер/Ключ shortcuts above the Connect button.
class _HeroInlineRow extends StatelessWidget {
  const _HeroInlineRow({
    this.label,
    required this.value,
    this.mono = false,
    required this.onTap,
  });

  final String? label;
  final String value;
  final bool mono;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 36),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 7),
        child: Row(
          children: [
            if (label != null)
              Text(
                '${label!}: ',
                style: TextStyle(fontSize: 13, color: theme.colorScheme.onSurfaceVariant),
              ),
            Expanded(
              child: Text(
                value,
                style: TextStyle(
                  fontSize: 14,
                  color: theme.colorScheme.onSurface,
                  fontFamily: mono ? 'Consolas' : null,
                  fontFeatures: mono ? const [FontFeature.tabularFigures()] : null,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const Gap(6),
            Icon(Icons.chevron_right_outlined,
                size: 18, color: theme.colorScheme.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}

/// Row «Срок» на главной — сразу под Ключ. Показывает expiry с color-code
/// по оставшимся дням (>30 muted, 7-30 accent, <7 warning, ≤0 error).
/// Tap → renew bottom-sheet.
///
/// T-028 (ответ владельца 28.11): когда осталось 3 дня и меньше или срок истёк (`prolongOffered`), под
/// строкой — видимая кнопка «Продлить» (ведёт на экран «Продлить доступ»). Красное «срок истёк ›» остаётся.
/// Публичный класс — только ради виджет-теста.
@visibleForTesting
class ExpirySection extends ConsumerWidget {
  const ExpirySection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    final activeProfile = ref.watch(activeProfileProvider).valueOrNull;
    if (activeProfile is! RemoteProfileEntity) return const SizedBox.shrink();
    final sub = activeProfile.subInfo;
    if (sub == null) return const SizedBox.shrink();

    final now = DateTime.now();
    final daysLeft = sub.expire.difference(now).inDays;
    final (color, valueText) = _expiryStyle(t, sub.expire, daysLeft, theme);

    final row = InkWell(
      onTap: () => showRenewSheet(context, activeProfile, sub, t),
      child: Container(
        constraints: const BoxConstraints(minHeight: 36),
        padding: const EdgeInsets.symmetric(horizontal: _kRowPadH, vertical: 7),
        child: Row(
          children: [
            Expanded(
              child: Text(
                t.ui.home.expiry,
                style: TextStyle(fontSize: 14, color: theme.colorScheme.onSurface),
              ),
            ),
            Flexible(
              child: Text(
                valueText,
                textAlign: TextAlign.right,
                style: TextStyle(fontSize: 14, color: color),
              ),
            ),
            const Gap(6),
            Icon(Icons.chevron_right_outlined, size: 18, color: theme.colorScheme.onSurfaceVariant),
          ],
        ),
      ),
    );
    if (!prolongOffered(sub.expire, now)) return row;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      // Поля кнопки по умолчанию 20 — как у строк (`_kRowPadH`).
      children: [row, const ProlongHomeButton()],
    );
  }

  (Color, String) _expiryStyle(Translations t, DateTime expire, int daysLeft, ThemeData theme) {
    final dateText = _ProfileRow._fmtDate(t, expire);
    // 29.11 (владелец: «Хорошо.»): «срок истёк» — только когда срок прошёл; в последние сутки — «остался меньше дня».
    // `inDays` отбрасывает остаток, поэтому 0 дней раньше означало и «меньше суток», и «истёк».
    if (!expire.isAfter(DateTime.now())) {
      return (PixellnetBrand.error, t.ui.home.expired);
    }
    if (daysLeft <= 0) {
      return (PixellnetBrand.warning, t.ui.home.lessThanDay);
    }
    final text = t.ui.home.until(date: dateText, days: t.ui.home.days(n: daysLeft));
    // Highlight only when running out (<7 days). Otherwise neutral muted.
    if (daysLeft < 7) return (PixellnetBrand.warning, text);
    return (theme.colorScheme.onSurfaceVariant, text);
  }
}

/// Лист строки «Срок». «Продлить» и подпись «Бесплатно…» — только когда осталось 3 дня и меньше или срок истёк
/// (`prolongOffered`, ответ владельца 28.11): при большем остатке нет ни кнопки, ни обещания «продлим».
/// Публичная функция — только ради виджет-теста.
@visibleForTesting
void showRenewSheet(BuildContext context, RemoteProfileEntity profile, SubscriptionInfo sub, Translations t) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final daysLeft = sub.expire.difference(DateTime.now()).inDays;
      final offered = prolongOffered(sub.expire, DateTime.now());
      final masked = _maskProfile(profile.name);
      final dateStr = _ProfileRow._fmtDate(t, sub.expire);
      final subtitleText = !sub.expire.isAfter(DateTime.now())
          ? t.ui.home.keyExpired(masked: masked)
          : daysLeft <= 0
              ? t.ui.home.keyLessThanDay(masked: masked, date: dateStr)
              : t.ui.home.keyExpiresIn(masked: masked, days: t.ui.home.days(n: daysLeft), date: dateStr);

      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                // T-028, §12 (8А): «Продлить доступ» — только когда продление предлагается (≤ 3 дней или срок истёк);
                // при большем остатке в листе нет кнопки — заголовок прежний.
                offered ? t.ui.prolong.homeTitle : t.ui.home.renewTitle,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500, color: theme.colorScheme.onSurface),
              ),
              const Gap(8),
              Text(
                subtitleText,
                style: TextStyle(fontSize: 13, color: theme.colorScheme.onSurfaceVariant),
              ),
              const Gap(20),
              if (offered) ...[
                SizedBox(
                  height: 48,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.autorenew_outlined, size: 18),
                    label: Text(t.ui.home.renew),
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      // T-028: заявка на продление отправляется из самого приложения (раньше — переход в бот).
                      openProlongPage(context);
                    },
                  ),
                ),
                const Gap(10),
                Text(
                  t.ui.prolong.homeHint,
                  style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurfaceVariant),
                  textAlign: TextAlign.center,
                ),
                const Gap(8),
              ],
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(offered ? t.ui.common.cancel : t.ui.common.close),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// Row «Ключ» в основном списке (под кнопкой Подключить).
class _SubscriptionSection extends ConsumerWidget {
  const _SubscriptionSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final activeProfile = ref.watch(activeProfileProvider).valueOrNull;
    final all = ref.watch(profilesNotifierProvider).valueOrNull ?? const [];
    final extraCount = (all.length - 1).clamp(0, 99);
    final rawName = activeProfile?.name ?? '';
    final masked = _maskProfile(rawName);
    final valueText = extraCount > 0 ? '$masked · +$extraCount' : masked;
    return _Row(
      label: t.pages.home.key,
      value: valueText,
      mono: true,
      onTap: () => _showSubscriptionSheet(context, ref),
    );
  }
}

String _maskProfile(String name) {
  if (name.isEmpty) return '—';
  if (name.length <= 4) return name;
  return '•••• ${name.substring(name.length - 4)}';
}

String _profileDisplayName(Translations t, ProfileEntity p, int index) {
  if (p.name.trim().isNotEmpty && !p.name.startsWith('http')) return p.name;
  return t.ui.home.subscriptionN(n: index + 1);
}

void _showSubscriptionSheet(BuildContext context, WidgetRef ref) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    constraints: BoxConstraints(
      maxHeight: MediaQuery.of(context).size.height * 0.75,
    ),
    builder: (ctx) => const _SubscriptionSheetBody(),
  );
}

class _SubscriptionSheetBody extends ConsumerWidget {
  const _SubscriptionSheetBody();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    final profiles = ref.watch(profilesNotifierProvider).valueOrNull ?? const [];
    // Active first, rest by order (upstream sorts by lastUpdate).
    final sorted = [...profiles]..sort((a, b) {
      if (a.active && !b.active) return -1;
      if (!a.active && b.active) return 1;
      return 0;
    });
    final title = profiles.length > 1 ? t.ui.home.keys : t.pages.home.key;
    final activeList = sorted.where((p) => p.active).toList();
    final active = activeList.isEmpty ? null : activeList.first;
    final activeIndex = active == null ? 0 : sorted.indexOf(active);

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w500,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.content_paste_outlined, size: 20),
                  tooltip: t.ui.home.pasteFromClipboard,
                  color: theme.colorScheme.onSurfaceVariant,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(6),
                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                  onPressed: () async {
                    final data = await Clipboard.getData('text/plain');
                    final text = data?.text?.trim();
                    if (text == null || text.isEmpty) {
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(t.ui.home.clipboardNoKey)),
                      );
                      return;
                    }
                    await ref.read(addProfileNotifierProvider.notifier).addClipboard(text);
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(t.ui.home.added)),
                    );
                  },
                ),
              ],
            ),
          ),
          if (active != null)
            _ActiveKeyHero(profile: active, displayName: _profileDisplayName(t, active, activeIndex)),
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                children: [
                  for (int i = 0; i < sorted.length; i++)
                    _ProfileRow(profile: sorted[i], index: i),
                ],
              ),
            ),
          ),
          InkWell(
            onTap: () => _showAddSubscriptionSheet(context, ref),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
              child: Row(
                children: [
                  Icon(Icons.add_outlined, size: 20, color: theme.colorScheme.primary),
                  const Gap(12),
                  Text(
                    t.ui.home.addSubscription,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const Gap(4),
        ],
      ),
    );
  }
}

class _ActiveKeyHero extends StatefulWidget {
  const _ActiveKeyHero({required this.profile, required this.displayName});
  final ProfileEntity profile;
  final String displayName;

  @override
  State<_ActiveKeyHero> createState() => _ActiveKeyHeroState();
}

class _ActiveKeyHeroState extends State<_ActiveKeyHero> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = context.t;
    final keyOrUrl = widget.profile is RemoteProfileEntity
        ? (widget.profile as RemoteProfileEntity).url
        : widget.profile.name;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            t.ui.home.activeKey(name: widget.displayName),
            style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurfaceVariant),
          ),
          const Gap(6),
          GestureDetector(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
              decoration: BoxDecoration(
                color: const Color(0xFF1F2022),
                border: Border.all(color: const Color(0xFF2E2F31), width: 1),
                borderRadius: BorderRadius.circular(10),
              ),
              child: SelectableText(
                keyOrUrl,
                maxLines: _expanded ? null : 3,
                style: TextStyle(
                  fontSize: 13,
                  fontFamily: 'Consolas',
                  color: theme.colorScheme.onSurface,
                  height: 1.3,
                ),
              ),
            ),
          ),
          const Gap(10),
          Row(
            children: [
              Expanded(
                child: _HeroAction(
                  icon: Icons.copy_outlined,
                  label: t.ui.home.copy,
                  onTap: () async {
                    await Clipboard.setData(ClipboardData(text: keyOrUrl));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(t.ui.common.copied), duration: const Duration(seconds: 2)),
                    );
                  },
                ),
              ),
              Expanded(
                child: _HeroAction(
                  icon: Icons.ios_share_outlined,
                  label: t.ui.home.share,
                  onTap: () async {
                    await Share.share(keyOrUrl, subject: PixellnetBrand.keyShareSubject(widget.displayName));
                  },
                ),
              ),
              Expanded(
                child: _HeroAction(
                  icon: Icons.qr_code_outlined,
                  label: t.ui.home.qrCode,
                  onTap: () => _showQrSheet(context, keyOrUrl, widget.displayName),
                ),
              ),
            ],
          ),
          const Gap(10),
        ],
      ),
    );
  }
}

class _HeroAction extends StatelessWidget {
  const _HeroAction({required this.icon, required this.label, required this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        height: 56,
        padding: const EdgeInsets.symmetric(vertical: 8),
        alignment: Alignment.center,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 20, color: theme.colorScheme.primary),
            const Gap(4),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

void _showQrSheet(BuildContext context, String data, String displayName) {
  showDialog<void>(
    context: context,
    barrierColor: Colors.black87,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final t = context.t;
      return Dialog(
        insetPadding: const EdgeInsets.all(24),
        backgroundColor: Colors.transparent,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
              ),
              child: QrImageView(
                data: data,
                size: 280,
                backgroundColor: Colors.white,
                errorCorrectionLevel: QrErrorCorrectLevel.M,
              ),
            ),
            const Gap(16),
            Text(
              displayName,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500, color: Colors.white),
            ),
            const Gap(6),
            Text(
              t.ui.home.scanWithOther,
              style: const TextStyle(fontSize: 13, color: Colors.white70),
            ),
            const Gap(16),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              style: TextButton.styleFrom(foregroundColor: theme.colorScheme.primary),
              child: Text(t.ui.common.close),
            ),
          ],
        ),
      );
    },
  );
}

class _ProfileRow extends ConsumerWidget {
  const _ProfileRow({required this.profile, required this.index});
  final ProfileEntity profile;
  final int index;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    final displayName = _profileDisplayName(t, profile, index);
    final masked = _maskProfile(profile.name);
    String? subLine;
    if (profile is RemoteProfileEntity) {
      final rp = profile as RemoteProfileEntity;
      final sub = rp.subInfo;
      if (sub != null) {
        // 29.11: по самому сроку, а не по целым дням — иначе в последние сутки и в первые сутки после конца строки не было.
        if (sub.expire.isAfter(DateTime.now())) {
          subLine = t.ui.home.validUntil(date: _fmtDate(t, sub.expire));
        } else {
          subLine = t.ui.home.expired;
        }
      }
      subLine ??= Uri.tryParse(rp.url)?.host;
    }

    return InkWell(
      onTap: profile.active
          ? null
          : () async {
              await ref.read(profilesNotifierProvider.notifier).selectActiveProfile(profile.id);
            },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Row(
          children: [
            Icon(
              profile.active ? Icons.radio_button_checked : Icons.radio_button_unchecked,
              size: 20,
              color: profile.active ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
            ),
            const Gap(14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          displayName,
                          style: TextStyle(fontSize: 14, color: theme.colorScheme.onSurface),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Text(
                        masked,
                        style: TextStyle(
                          fontSize: 13,
                          fontFamily: 'Consolas',
                          color: theme.colorScheme.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                  if (subLine != null) ...[
                    const Gap(2),
                    Text(
                      subLine,
                      style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ],
                ],
              ),
            ),
            PopupMenuButton<String>(
              icon: Icon(Icons.more_vert_outlined, size: 20, color: theme.colorScheme.onSurfaceVariant),
              padding: EdgeInsets.zero,
              tooltip: '',
              onSelected: (value) => _onAction(context, ref, value),
              itemBuilder: (ctx) => [
                if (profile is RemoteProfileEntity)
                  PopupMenuItem(value: 'refresh', child: Text(t.ui.common.update)),
                PopupMenuItem(
                  value: 'delete',
                  child: Text(t.ui.common.delete,
                      style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _onAction(BuildContext context, WidgetRef ref, String action) async {
    switch (action) {
      case 'refresh':
        if (profile is RemoteProfileEntity) {
          await ref
              .read(updateProfileNotifierProvider(profile.id).notifier)
              .updateProfile(profile as RemoteProfileEntity);
        }
        break;
      case 'delete':
        await _confirmAndDelete(context, ref, profile);
        break;
    }
  }

  static String _fmtDate(Translations t, DateTime d) {
    return '${d.day} ${t.ui.home.monthsShort[d.month - 1]}';
  }
}

Future<void> _confirmAndDelete(BuildContext context, WidgetRef ref, ProfileEntity profile) async {
  final t = ref.read(translationsProvider).requireValue;
  final all = ref.read(profilesNotifierProvider).valueOrNull ?? const [];
  final isLast = all.length <= 1;
  final isActive = profile.active;
  final others = all.where((p) => p.id != profile.id).toList();

  if (isLast || isActive) {
    final msg = isLast
        ? t.ui.home.deleteLast
        : t.ui.home.deleteActive(name: _profileDisplayName(t, others.first, 0));
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t.ui.home.deleteTitle(name: _profileDisplayName(t, profile, 0))),
        content: Text(msg),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: Text(t.ui.common.cancel)),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(t.ui.common.delete),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
  }

  await ref.read(profilesNotifierProvider.notifier).deleteProfile(profile);
  if (!context.mounted) return;
  if (!isLast && !isActive) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(t.ui.home.deleted),
        duration: const Duration(seconds: 4),
        // Flutter 3.38: SnackBar с action по умолчанию persist = true и не исчезает
        // по duration — плашка висела и закрывала «Добавить подписку». Явно гасим через 4 с.
        persist: false,
        action: SnackBarAction(
          label: t.ui.home.undo,
          onPressed: () async {
            if (profile is RemoteProfileEntity) {
              await ref.read(addProfileNotifierProvider.notifier).addClipboard(profile.url);
            }
          },
        ),
      ),
    );
  }
}

void _showAddSubscriptionSheet(BuildContext context, WidgetRef ref) {
  final t = ref.read(translationsProvider).requireValue;
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (ctx) {
      final theme = Theme.of(ctx);
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Text(
                t.ui.home.addSubscription,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.content_paste_outlined, size: 20),
              title: Text(t.ui.home.pasteFromClipboard, style: const TextStyle(fontSize: 14)),
              onTap: () async {
                final data = await Clipboard.getData('text/plain');
                final text = data?.text?.trim();
                if (text == null || text.isEmpty) {
                  if (!ctx.mounted) return;
                  Navigator.of(ctx).pop();
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(t.ui.home.clipboardEmpty)),
                  );
                  return;
                }
                if (!ctx.mounted) return;
                Navigator.of(ctx).pop();
                await ref.read(addProfileNotifierProvider.notifier).addClipboard(text);
              },
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined, size: 20),
              title: Text(t.ui.home.enterManually, style: const TextStyle(fontSize: 14)),
              onTap: () {
                Navigator.of(ctx).pop();
                _showManualEntryDialog(context, ref);
              },
            ),
            ListTile(
              leading: const Icon(Icons.data_object_outlined, size: 20),
              title: Text(
                t.ui.home.pasteSupportSettings,
                style: const TextStyle(fontSize: 14),
              ),
              subtitle: Text(
                t.ui.home.pasteSupportSettingsHint,
                style: const TextStyle(fontSize: 12),
              ),
              onTap: () {
                Navigator.of(ctx).pop();
                _showJsonEntryDialog(context, ref);
              },
            ),
            ListTile(
              leading: const Icon(Icons.qr_code_scanner_outlined, size: 20),
              title: Text(t.ui.home.scanQrCode, style: const TextStyle(fontSize: 14)),
              onTap: () {
                Navigator.of(ctx).pop();
                _openQrScanner(context, ref);
              },
            ),
            const Gap(8),
          ],
        ),
      );
    },
  );
}

void _openQrScanner(BuildContext context, WidgetRef ref) {
  Navigator.of(context, rootNavigator: true).push(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => _QrScanPage(ref: ref),
    ),
  );
}

class _QrScanPage extends StatefulWidget {
  const _QrScanPage({required this.ref});
  final WidgetRef ref;

  @override
  State<_QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<_QrScanPage> {
  final MobileScannerController _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.normal,
  );
  bool _handled = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_handled) return;
    for (final b in capture.barcodes) {
      final text = b.rawValue?.trim();
      if (text == null || text.isEmpty) continue;
      _handled = true;
      await _controller.stop();
      if (!mounted) return;
      Navigator.of(context).pop();
      await widget.ref.read(addProfileNotifierProvider.notifier).addClipboard(text);
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.black38,
        foregroundColor: Colors.white,
        title: Text(t.ui.home.scanQr),
        actions: [
          IconButton(
            tooltip: t.ui.home.flash,
            icon: const Icon(Icons.flash_on_outlined),
            onPressed: () => _controller.toggleTorch(),
          ),
          IconButton(
            tooltip: t.ui.home.switchCamera,
            icon: const Icon(Icons.flip_camera_android_outlined),
            onPressed: () => _controller.switchCamera(),
          ),
        ],
      ),
      body: Stack(
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (ctx, err) {
              final msg = switch (err.errorCode) {
                MobileScannerErrorCode.permissionDenied => t.ui.home.cameraDenied,
                MobileScannerErrorCode.unsupported => t.ui.home.cameraUnsupported,
                _ => t.ui.home.cameraError(code: err.errorCode),
              };
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(msg,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      textAlign: TextAlign.center),
                ),
              );
            },
          ),
          IgnorePointer(
            child: Center(
              child: Container(
                width: 260,
                height: 260,
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.white70, width: 2),
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
          Positioned(
            bottom: 40,
            left: 24,
            right: 24,
            child: Text(
              t.ui.home.pointCamera,
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white.withValues(alpha: 0.9), fontSize: 14),
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> _showManualEntryDialog(BuildContext context, WidgetRef ref) async {
  final t = ref.read(translationsProvider).requireValue;
  final controller = TextEditingController();
  final result = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(t.ui.home.newSubscription),
      content: TextField(
        controller: controller,
        autofocus: true,
        decoration: InputDecoration(
          hintText: t.ui.home.keyOrUrl,
          border: const OutlineInputBorder(),
        ),
        maxLines: 2,
        minLines: 1,
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text(t.ui.common.cancel)),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
          child: Text(t.ui.home.activate),
        ),
      ],
    ),
  );
  if (result != null && result.isNotEmpty) {
    await ref.read(addProfileNotifierProvider.notifier).addClipboard(result);
  }
}

Future<void> _showJsonEntryDialog(BuildContext context, WidgetRef ref) async {
  final t = ref.read(translationsProvider).requireValue;
  final controller = TextEditingController();
  final result = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(t.ui.home.supportSettingsTitle),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              t.ui.home.supportSettingsText,
              style: const TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: '{\n  "outbounds": [...]\n}',
                hintStyle: TextStyle(fontFamily: 'monospace', fontSize: 12),
                border: OutlineInputBorder(),
                isDense: true,
              ),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              maxLines: 12,
              minLines: 8,
              keyboardType: TextInputType.multiline,
            ),
            const SizedBox(height: 8),
            TextButton.icon(
              icon: const Icon(Icons.content_paste_outlined, size: 16),
              label: Text(t.ui.home.pasteFromClipboard, style: const TextStyle(fontSize: 12)),
              onPressed: () async {
                final data = await Clipboard.getData('text/plain');
                final text = data?.text?.trim();
                if (text != null && text.isNotEmpty) {
                  controller.text = text;
                }
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text(t.ui.common.cancel)),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
          child: Text(t.ui.common.add),
        ),
      ],
    ),
  );
  if (result != null && result.isNotEmpty) {
    await ref.read(addProfileNotifierProvider.notifier).addClipboard(result);
  }
}

class _SettingsSection extends ConsumerWidget {
  const _SettingsSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final locale = ref.watch(localePreferencesProvider);
    final langLabel = locale.localeName;
    final autoStart = ref.watch(autoStartNotifierProvider).valueOrNull ?? false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 10),
        _Row(
          label: t.pages.home.autoConnect,
          valueWidget: Switch(
            value: autoStart,
            onChanged: (v) async {
              try {
                if (v) {
                  await ref.read(autoStartNotifierProvider.notifier).enable();
                } else {
                  await ref.read(autoStartNotifierProvider.notifier).disable();
                }
              } catch (_) {
                if (context.mounted) {
                  CustomToast.error(v ? t.ui.general.autoStartOnFailed : t.ui.general.autoStartOffFailed).show(context);
                }
              }
            },
          ),
        ),
        _Row(
          label: t.pages.home.language,
          value: langLabel,
          onTap: () => _showLanguageSheet(context, ref),
        ),
        _Row(
          label: t.pages.settings.routing.generalOptions.perAppProxy.title,
          onTap: () => context.pushNamed('perAppProxy'),
        ),
        _Row(
          label: t.pages.home.developer,
          onTap: () => context.pushNamed('developer'),
        ),
      ],
    );
  }
}

void _showLanguageSheet(BuildContext context, WidgetRef ref) {
  final t = ref.read(translationsProvider).requireValue;
  final current = ref.read(localePreferencesProvider);
  // Порядок (решение владельца, 28.11): русский, английский, затем языки СНГ по алфавиту — `kAppLocalesInListOrder`.
  final options = kAppLocalesInListOrder.map((l) => (l, l.localeName)).toList();
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    constraints: BoxConstraints(
      maxHeight: MediaQuery.of(context).size.height * 0.75,
    ),
    builder: (ctx) {
      final theme = Theme.of(ctx);
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Text(
                t.pages.home.languageTitle,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final opt in options)
                      InkWell(
                        onTap: () async {
                          Navigator.of(ctx).pop();
                          if (opt.$1 != current) {
                            await ref
                                .read(localePreferencesProvider.notifier)
                                .changeLocale(opt.$1);
                          }
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  opt.$2,
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: theme.colorScheme.onSurface,
                                  ),
                                ),
                              ),
                              if (opt.$1 == current)
                                Icon(Icons.check_outlined,
                                    size: 18, color: theme.colorScheme.primary),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const Gap(8),
          ],
        ),
      );
    },
  );
}

class _FooterRow extends ConsumerWidget {
  const _FooterRow();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    final version = ref.watch(appInfoProvider).valueOrNull?.presentVersion ?? '';
    final mutedColor = theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.7);
    return Padding(
      padding: const EdgeInsets.fromLTRB(_kRowPadH, 20, _kRowPadH, 10),
      child: Text.rich(
        TextSpan(
          style: TextStyle(fontSize: 12, color: mutedColor),
          children: [
            TextSpan(text: 'v$version · ${t.pages.home.support} '),
            TextSpan(
              text: '@pixellnet_bot',
              style: TextStyle(color: theme.colorScheme.primary),
              recognizer: TapGestureRecognizer()
                ..onTap = () => _openTelegramSupport(),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openTelegramSupport() async {
    final uri = Uri.parse(Constants.supportBotUrl);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }
}

class AppVersionLabel extends HookConsumerWidget {
  const AppVersionLabel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final theme = Theme.of(context);

    final version = ref.watch(appInfoProvider).requireValue.presentVersion;
    if (version.isBlank) return const SizedBox();

    return Semantics(
      label: t.common.version,
      button: false,
      child: Container(
        decoration: BoxDecoration(color: theme.colorScheme.secondaryContainer, borderRadius: BorderRadius.circular(4)),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        child: Text(
          version,
          textDirection: TextDirection.ltr,
          style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSecondaryContainer),
        ),
      ),
    );
  }
}

/// v0.1.26: Banner «Есть свежая версия» на Home.
/// Синтез app-designer + linguist: короткий title + одна CTA + крестик.
/// Тап на текст = скачать сразу, крестик = скрыть на 3 дня.
class _UpdateAvailableBanner extends ConsumerWidget {
  const _UpdateAvailableBanner();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(autoUpdateStateProvider);
    if (!state.shouldShowBanner) return const SizedBox.shrink();
    final info = state.available!;
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Material(
        color: PixellnetBrand.mocha.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () async {
            await showDialog<void>(
              context: context,
              barrierDismissible: false,
              builder: (_) => UpdateDialog(info: info),
            );
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
            child: Row(
              children: [
                Icon(Icons.system_update_outlined,
                    color: PixellnetBrand.mochaOnDark, size: 20),
                const Gap(10),
                Expanded(
                  child: Text(
                    t.ui.general.newVersion(version: info.version),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: PixellnetBrand.mochaOnDark,
                    ),
                  ),
                ),
                Text(t.ui.common.update,
                    style: theme.textTheme.bodyMedium?.copyWith(
                        color: PixellnetBrand.mochaOnDark,
                        fontWeight: FontWeight.w700)),
                IconButton(
                  icon: const Icon(Icons.close_outlined, size: 18),
                  color: PixellnetBrand.textSecondary,
                  tooltip: t.ui.home.hideFor3Days,
                  onPressed: () =>
                      ref.read(autoUpdateStateProvider.notifier).dismissBanner(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// v0.1.26: Post-update banner «Обновлено до X · Что нового →».
/// Показывается 3 дня после установки. Читает Preferences.lastInstalledAt.
class _PostUpdateBanner extends ConsumerWidget {
  const _PostUpdateBanner();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ts = ref.watch(Preferences.lastInstalledAt);
    final version = ref.watch(Preferences.lastInstalledVersion);
    if (ts == 0 || version.isEmpty) return const SizedBox.shrink();

    // Показываем не дольше 3 дней после установки.
    final now = DateTime.now().millisecondsSinceEpoch;
    final ageMs = now - ts;
    if (ageMs > const Duration(days: 3).inMilliseconds) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Material(
        color: PixellnetBrand.olive.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () async {
            // v0.1.28: showModalBottomSheet с ChangelogSheet — категории
            // «Новое / Починили / Стало лучше». Данные тянем с GH release body.
            final changelog = await _fetchChangelog(version);
            if (!context.mounted) return;
            await showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              showDragHandle: false,
              builder: (_) => ChangelogSheet(version: version, rawChangelog: changelog),
            );
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
            child: Row(
              children: [
                Icon(Icons.check_circle_outlined, color: PixellnetBrand.olive, size: 20),
                const Gap(10),
                Expanded(
                  child: Text(
                    t.ui.home.updatedTo(version: version),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: PixellnetBrand.olive,
                    ),
                  ),
                ),
                Text(t.ui.home.whatsNew,
                    style: theme.textTheme.bodySmall?.copyWith(
                        color: PixellnetBrand.olive, fontWeight: FontWeight.w700)),
                const Gap(4),
                IconButton(
                  icon: const Icon(Icons.close_outlined, size: 18),
                  color: PixellnetBrand.textSecondary,
                  tooltip: t.ui.common.hide,
                  onPressed: () async {
                    await ref.read(Preferences.lastInstalledAt.notifier).update(0);
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// v0.1.34: Banner для VPN permission recovery.
///
/// Показывается в двух состояниях:
///   [VpnPermissionState.requesting] — системный диалог уже открыт автоматически,
///     показываем мягкую подсказку с spinner.
///   [VpnPermissionState.needsPermission] — юзер закрыл диалог или авто-открытие
///     не удалось, показываем кнопку "Разрешить VPN".
///
/// Design: такой же стиль как _UpdateAvailableBanner (Material с цветом error).
/// Не блокирует UI — это overlay Positioned, не диалог.
class _VpnPermissionBanner extends ConsumerWidget {
  const _VpnPermissionBanner({required this.state});

  final VpnPermissionState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;

    if (state == VpnPermissionState.requesting) {
      return Material(
        color: theme.colorScheme.errorContainer.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
          child: Row(
            children: [
              SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: theme.colorScheme.onErrorContainer,
                ),
              ),
              const Gap(12),
              Expanded(
                child: Text(
                  t.ui.home.permRequesting,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onErrorContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    // needsPermission — ручная кнопка
    return Material(
      color: theme.colorScheme.errorContainer.withValues(alpha: 0.92),
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => ref.read(vpnPermissionRecoveryProvider.notifier).retryPermission(),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
          child: Row(
            children: [
              Icon(
                Icons.vpn_key_outlined,
                color: theme.colorScheme.onErrorContainer,
                size: 20,
              ),
              const Gap(10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      t.ui.home.permNeeded,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onErrorContainer,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      t.ui.home.permTap,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onErrorContainer.withValues(alpha: 0.8),
                      ),
                    ),
                  ],
                ),
              ),
              const Gap(4),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: theme.colorScheme.error,
                  foregroundColor: theme.colorScheme.onError,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () =>
                    ref.read(vpnPermissionRecoveryProvider.notifier).retryPermission(),
                child: Text(t.ui.common.allow),
              ),
              const Gap(4),
              IconButton(
                icon: const Icon(Icons.close_outlined, size: 18),
                color: theme.colorScheme.onErrorContainer.withValues(alpha: 0.7),
                tooltip: t.ui.common.hide,
                onPressed: () =>
                    ref.read(vpnPermissionRecoveryProvider.notifier).dismiss(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// v0.1.28: тянет release body с GH API (первый источник для changelog).
/// Fallback — пустая строка (ChangelogSheet покажет generic-текст).
Future<String> _fetchChangelog(String version) async {
  try {
    final resp = await http
        .get(Uri.parse(
            'https://api.github.com/repos/AMX72/pixellnet-client/releases/tags/v$version'))
        .timeout(const Duration(seconds: 6));
    if (resp.statusCode != 200) return '';
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    return (data['body'] as String?) ?? '';
  } catch (_) {
    return '';
  }
}
