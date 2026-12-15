/// T-027, шаг 4 — экраны переноса ключа в новом приложении (тексты — `ui.migration.*`, смысл и тон — teksty-perehoda-2026-12-06.md).
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hiddify/core/brand/pixellnet_brand.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/router/bottom_sheets/bottom_sheets_notifier.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/features/connection/model/connection_presentation.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/migration/migration_date.dart';
import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/migration/migration_ui_state.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/prolong/prolong_page.dart';
import 'package:hiddify/utils/own_key.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

/// Поддержка — бот (`@pixellnet_bot`), а не канал новостей `@pixellnet_support`.
Future<void> _openSupport() => launchUrl(Uri.parse(Constants.supportBotUrl), mode: LaunchMode.externalApplication);

// ------------------------------------------------------------------------------------------------ общие части

class _Frame extends StatelessWidget {
  const _Frame({required this.icon, required this.title, required this.children});

  final IconData icon;
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      color: PixellnetBrand.bgScaffold,
      alignment: Alignment.center,
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(color: PixellnetBrand.accentBg, borderRadius: BorderRadius.circular(20)),
                  alignment: Alignment.center,
                  child: Icon(icon, size: 40, color: PixellnetBrand.accent),
                ),
              ),
              const SizedBox(height: 20),
              Text(
                title,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                  height: 1.25,
                  color: PixellnetBrand.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              ...children,
            ],
          ),
        ),
      ),
    );
  }
}

class _Body extends StatelessWidget {
  const _Body(this.text, {this.muted = false});

  final String text;
  final bool muted;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Text(
      text,
      textAlign: TextAlign.center,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: muted ? PixellnetBrand.textMuted : PixellnetBrand.textSecondary,
        height: 1.4,
      ),
    ),
  );
}

class _Primary extends StatelessWidget {
  const _Primary({required this.label, required this.onPressed, required this.id, this.busy = false});

  final String label;
  final VoidCallback? onPressed;
  final String id;
  final bool busy;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 18),
    child: Semantics(
      identifier: id,
      child: FilledButton(
        style: FilledButton.styleFrom(
          backgroundColor: PixellnetBrand.accent,
          foregroundColor: const Color(0xFF131314),
          padding: const EdgeInsets.symmetric(vertical: 16),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        ),
        onPressed: onPressed,
        child: busy
            ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.2))
            : Text(label, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
      ),
    ),
  );
}

class _Secondary extends StatelessWidget {
  const _Secondary({required this.label, required this.onPressed, required this.id});

  final String label;
  final VoidCallback? onPressed;
  final String id;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Semantics(
      identifier: id,
      child: TextButton(
        style: TextButton.styleFrom(
          foregroundColor: PixellnetBrand.textPrimary,
          padding: const EdgeInsets.symmetric(vertical: 14),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        ),
        onPressed: onPressed,
        child: Text(label, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500)),
      ),
    ),
  );
}

// --------------------------------------------------------------------------------------- Н1: перенос идёт

class MigrationProgressOverlay extends ConsumerWidget {
  const MigrationProgressOverlay({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final theme = Theme.of(context);
    return Container(
      color: PixellnetBrand.bgScaffold,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(width: 44, height: 44, child: CircularProgressIndicator(strokeWidth: 2.5)),
          const SizedBox(height: 20),
          Text(
            t.ui.migration.movingTitle,
            textAlign: TextAlign.center,
            style: theme.textTheme.titleMedium?.copyWith(color: PixellnetBrand.textPrimary),
          ),
          const SizedBox(height: 6),
          Text(
            t.ui.migration.movingHint,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(color: PixellnetBrand.textSecondary),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------- хост: что показать по состоянию переноса

/// Полноэкранные шаги после переноса (Н2, Н3, Н5, Н10). Кладётся поверх главного экрана.
class MigrationFlowHost extends ConsumerWidget {
  const MigrationFlowHost({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final stage = ref.watch(migrationStageProvider);
    return switch (stage) {
      MigrationStage.none => const SizedBox.shrink(),
      MigrationStage.moved => const MigrationMovedPage(),
      MigrationStage.removeOld || MigrationStage.removeCancelled || MigrationStage.skippedInfo => const MigrationRemovePage(),
    };
  }
}

// ------------------------------------------------------------------- Н2/Н3: ключ перенесён → «Подключить»

class MigrationMovedPage extends ConsumerWidget {
  const MigrationMovedPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final m = t.ui.migration;
    final dateReady = ref.watch(migrationDateReadyProvider).valueOrNull ?? false;
    // То же состояние, что в окне («Подключено» — по ответу выбранного канала): пока канал не ответил, кнопка занята.
    final status = ref.watch(presentedConnectionProvider);
    final profile = ref.watch(activeProfileProvider).valueOrNull;
    final sub = profile is RemoteProfileEntity ? profile.subInfo : null;
    // Срок показываем, только когда он известен (пришёл с подпиской): в пакете переноса даты нет.
    final ended = sub != null && sub.isExpired;
    final until = sub != null && !sub.isExpired ? sub.expire : null;
    final hasProfile = profile != null;
    final connecting = status is Connecting;
    // Отмена запроса на подключение — не ошибка: тот же экран, без красного, кнопка «Ещё раз».
    final cancelled = status is Disconnected && status.connectionFailure is MissingVpnPermission;
    final notifier = ref.read(migrationStageProvider.notifier);

    return _Frame(
      icon: Icons.check_circle_outline,
      title: m.doneTitle,
      children: [
        _Body(m.newName),
        // Дата — только когда она пришла с подпиской (в пакете переноса срока нет).
        if (until != null)
          _Body(closeSentence(m.until(date: formatAccessDate(until, Localizations.localeOf(context).languageCode, ready: dateReady)))),
        if (ended) ...[
          _Body(m.trialEnded),
          // «Пробный закончился» ведёт на экран «Продлить доступ» (T-028), а не в Telegram.
          _Primary(label: t.ui.prolong.trialButton, id: 'migration_extend', onPressed: () => openProlongPage(context)),
          _Secondary(label: t.common.later, id: 'migration_later', onPressed: notifier.dismissMoved),
        ] else ...[
          _Body(m.connectHere, muted: true),
          _Primary(
            id: 'migration_connect',
            busy: connecting,
            label: !hasProfile ? t.ui.profile.searching : (cancelled ? t.ui.update.again : t.connection.connect),
            onPressed: connecting || !hasProfile
                ? null
                : () => ref.read(connectionNotifierProvider.notifier).toggleConnection(),
          ),
          _Secondary(label: t.common.later, id: 'migration_later', onPressed: notifier.dismissMoved),
        ],
      ],
    );
  }
}

// ------------------------------------------------------------ Н5 / Н10: удалить старое — только после подключения

class MigrationRemovePage extends ConsumerStatefulWidget {
  const MigrationRemovePage({super.key});

  @override
  ConsumerState<MigrationRemovePage> createState() => _MigrationRemovePageState();
}

class _MigrationRemovePageState extends ConsumerState<MigrationRemovePage> {
  bool _busy = false;

  Future<void> _remove() async {
    setState(() => _busy = true);
    try {
      await ref.read(migrationStageProvider.notifier).removeOld();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = ref.watch(translationsProvider).requireValue;
    final m = t.ui.migration;
    final stage = ref.watch(migrationStageProvider);
    final notifier = ref.read(migrationStageProvider.notifier);
    final oldName = ref.watch(migrationOldLabelProvider).valueOrNull ?? m.appLabelOld;

    if (stage == MigrationStage.skippedInfo) {
      // Н10: часть не перенеслась — старое приложение удалять не предлагаем.
      return _Frame(
        icon: Icons.info_outline,
        title: m.partialTitle,
        children: [
          _Body(m.partialText),
          _Primary(label: t.ui.prolong.close, id: 'migration_partial_ok', onPressed: notifier.acknowledgeSkipped),
          _Secondary(label: t.ui.prolong.support, id: 'migration_partial_support', onPressed: _openSupport),
        ],
      );
    }

    // «Отмена» в системном окне удаления — не ошибка: тот же экран, без красного, кнопка «Ещё раз».
    final cancelled = stage == MigrationStage.removeCancelled;
    return _Frame(
      icon: Icons.delete_outline,
      title: m.deleteOldTitle,
      children: [
        _Body(m.deleteOldText(oldName: oldName)),
        _Primary(
          label: cancelled ? t.ui.update.again : m.deleteOld,
          id: 'migration_remove',
          busy: _busy,
          onPressed: _busy ? null : _remove,
        ),
        _Secondary(label: t.common.later, id: 'migration_remove_later', onPressed: _busy ? null : notifier.deferRemoval),
      ],
    );
  }
}

// ------------------------------------------------------------------------------- карточки на главном экране

/// Над содержимым главного экрана: сбой переноса (Н7/Н8) и баннер «старое можно удалить» (Н6).
class MigrationNoticeSliver extends ConsumerWidget {
  const MigrationNoticeSliver({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notice = ref.watch(migrationNoticeProvider);
    final dismissed = ref.watch(migrationNoticeDismissedProvider);
    final banner = ref.watch(migrationBannerProvider).valueOrNull ?? false;
    return Column(
      children: [
        if (!dismissed && notice is MigrationNoticeFailed) MigrationFailedCard(retryable: notice.retryable),
        // «Обновите PIXELLNET» — пока моста нет, выключено одним флагом `kShowOldAppCard` (migration_ui_state.dart).
        if (ref.watch(oldAppCardVisibleProvider)) const MigrationOldAppCard(),
        if (banner) const _RemoveBanner(),
      ],
    );
  }
}

class _CardShell extends StatelessWidget {
  const _CardShell({required this.child, this.onClose});

  final Widget child;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
    padding: const EdgeInsets.fromLTRB(16, 14, 8, 12),
    decoration: BoxDecoration(color: PixellnetBrand.bgSurface, borderRadius: BorderRadius.circular(16)),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: child),
        if (onClose != null) IconButton(visualDensity: VisualDensity.compact, icon: const Icon(Icons.close, size: 18), onPressed: onClose),
      ],
    ),
  );
}

/// Н7 (можно повторить) и Н8 (ручной путь).
class MigrationFailedCard extends ConsumerStatefulWidget {
  const MigrationFailedCard({super.key, required this.retryable, this.waitSeconds = 60});

  final bool retryable;

  /// «Попробуйте через минуту»: кнопка «Ещё раз» включается через это время.
  final int waitSeconds;

  @override
  ConsumerState<MigrationFailedCard> createState() => _MigrationFailedCardState();
}

class _MigrationFailedCardState extends ConsumerState<MigrationFailedCard> {
  late int _left = widget.retryable ? widget.waitSeconds : 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    if (_left > 0) {
      _timer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted) return t.cancel();
        setState(() => _left--);
        if (_left <= 0) t.cancel();
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = ref.watch(translationsProvider).requireValue;
    final m = t.ui.migration;
    final theme = Theme.of(context);
    void close() => ref.read(migrationNoticeDismissedProvider.notifier).state = true;
    if (!widget.retryable) {
      return _CardShell(onClose: close, child: const MigrationManualSteps(compact: true));
    }
    return _CardShell(
      onClose: close,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(m.retryTitle, style: theme.textTheme.titleSmall?.copyWith(color: PixellnetBrand.textPrimary, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(m.retryText, style: theme.textTheme.bodySmall?.copyWith(color: PixellnetBrand.textSecondary, height: 1.35)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              Semantics(
                identifier: 'migration_retry',
                child: FilledButton.tonal(
                  onPressed: _left > 0 ? null : () => ref.invalidate(migrationGateProvider),
                  child: Text(t.ui.update.again),
                ),
              ),
              TextButton(
                onPressed: () => Navigator.of(context, rootNavigator: true).push(
                  MaterialPageRoute<void>(builder: (_) => const MigrationManualPage()),
                ),
                child: Text(m.manualLink),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Н8: перенести ключ вручную (шаги). Вставка берёт ссылку из буфера обмена.
class MigrationManualSteps extends ConsumerWidget {
  const MigrationManualSteps({super.key, this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final m = t.ui.migration;
    final oldName = ref.watch(migrationOldLabelProvider).valueOrNull ?? m.appLabelOld;
    final theme = Theme.of(context);
    final body = theme.textTheme.bodySmall?.copyWith(color: PixellnetBrand.textSecondary, height: 1.4);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(m.manualTitle, style: theme.textTheme.titleSmall?.copyWith(color: PixellnetBrand.textPrimary, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        Text(m.manualSafe, style: body),
        const SizedBox(height: 6),
        Text('1. ${m.manualStep1(oldName: oldName)}', style: body),
        Text('2. ${m.manualStep2}', style: body),
        Text('3. ${m.manualStep3}', style: body),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            OutlinedButton(
              onPressed: () => ref.read(migrationPeerProvider).openPeer(),
              child: Text(m.openOld),
            ),
            Semantics(
              identifier: 'migration_paste_key',
              child: FilledButton.tonal(onPressed: () => _paste(ref), child: Text(m.pasteKey)),
            ),
          ],
        ),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(m.supportQuestion, style: body),
            TextButton(onPressed: _openSupport, child: Text(t.ui.prolong.support)),
          ],
        ),
      ],
    );
  }

  Future<void> _paste(WidgetRef ref) async {
    String? text;
    try {
      text = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim();
    } catch (_) {}
    // A-4: в окно уходит только наш ключ (`OwnKey`); посторонний текст и пустой буфер — пустое окно добавления без ошибки.
    await ref.read(bottomSheetsNotifierProvider.notifier).showAddProfile(url: OwnKey.pick(text));
  }
}

class MigrationManualPage extends StatelessWidget {
  const MigrationManualPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: PixellnetBrand.bgScaffold,
    appBar: AppBar(),
    body: const SafeArea(
      child: SingleChildScrollView(padding: EdgeInsets.all(20), child: MigrationManualSteps()),
    ),
  );
}

/// Н9: старое приложение без моста (0.1.105 и ниже) — в приветствии и на главном экране.
class MigrationOldAppCard extends ConsumerWidget {
  const MigrationOldAppCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final m = t.ui.migration;
    final theme = Theme.of(context);
    return _CardShell(
      onClose: () => ref.read(migrationNoticeDismissedProvider.notifier).state = true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(m.oldFoundTitle, style: theme.textTheme.titleSmall?.copyWith(color: PixellnetBrand.textPrimary, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(m.oldFoundText, style: theme.textTheme.bodySmall?.copyWith(color: PixellnetBrand.textSecondary, height: 1.35)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              Semantics(
                identifier: 'migration_open_old',
                child: FilledButton.tonal(
                  onPressed: () => ref.read(migrationPeerProvider).openPeer(),
                  child: Text(m.openPixellnet),
                ),
              ),
              // Второй путь тише: свой ключ или ссылка (подставится из буфера обмена).
              TextButton(
                onPressed: () => ref.read(bottomSheetsNotifierProvider.notifier).showAddProfile(),
                child: Text(t.ui.welcome.haveKey),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Н6: «PIXELLNET (старое) можно удалить ›». Не больше трёх показов; крестик закрывает насовсем.
class _RemoveBanner extends ConsumerStatefulWidget {
  const _RemoveBanner();

  @override
  ConsumerState<_RemoveBanner> createState() => _RemoveBannerState();
}

/// Показ засчитывается один раз за запуск приложения.
final migrationBannerCountedProvider = StateProvider<bool>((ref) => false);

class _RemoveBannerState extends ConsumerState<_RemoveBanner> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || ref.read(migrationBannerCountedProvider)) return;
      ref.read(migrationBannerCountedProvider.notifier).state = true;
      final flags = await ref.read(migrationFlagsProvider.future);
      await flags.countBannerShown();
    });
  }

  @override
  Widget build(BuildContext context) {
    final m = ref.watch(translationsProvider).requireValue.ui.migration;
    final oldName = ref.watch(migrationOldLabelProvider).valueOrNull ?? m.appLabelOld;
    final theme = Theme.of(context);
    return Semantics(
      identifier: 'migration_banner',
      child: _CardShell(
        onClose: () async {
          final flags = await ref.read(migrationFlagsProvider.future);
          await flags.setBool(MigrationKeys.bannerClosed, true);
          ref.invalidate(migrationBannerProvider);
        },
        child: InkWell(
          onTap: () => ref.read(migrationStageProvider.notifier).reopenRemoval(),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Text('${m.oldBanner(oldName: oldName)} ›', style: theme.textTheme.bodyMedium?.copyWith(color: PixellnetBrand.accent)),
          ),
        ),
      ),
    );
  }
}

/// Строка «PXLLNET — раньше PIXELLNET.» и пункт «Удалить старое» для «О приложении».
class MigrationAboutSection extends ConsumerWidget {
  const MigrationAboutSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!(ref.watch(migrationIsNewAppProvider).valueOrNull ?? false)) return const SizedBox.shrink();
    final m = ref.watch(translationsProvider).requireValue.ui.migration;
    final showRemove = ref.watch(migrationAboutEntryProvider).valueOrNull ?? false;
    return Column(
      children: [
        ListTile(title: Text(m.formerly)),
        if (showRemove)
          ListTile(
            title: Text(m.deleteOld),
            trailing: const Icon(Icons.delete_outline),
            onTap: () => ref.read(migrationStageProvider.notifier).reopenRemoval(),
          ),
      ],
    );
  }
}
