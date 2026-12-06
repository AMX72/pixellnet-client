// T-027, шаг 3 (А2.7) — экран перехода моста на новое приложение (П1–П12 психолога текстов, чистовик мастера слов от 06.12).
// Все слова — из переводов `ui.bridge.*` (и готовых общих ключей) ЦЕЛЫМИ строками, без склейки: тексты ждут «да» владельца и
// будут меняться — код не тронется. Логика — в BridgeFlow (проверяется тестами); здесь только показ по шагу.
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:gap/gap.dart';
import 'package:go_router/go_router.dart';
import 'package:hiddify/core/brand/pixellnet_brand.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/features/migration/bridge/bridge_build_info.dart';
import 'package:hiddify/features/migration/bridge/bridge_flow.dart';
import 'package:hiddify/features/migration/bridge/bridge_manifest.dart';
import 'package:hiddify/features/migration/bridge/bridge_services.dart';
import 'package:hiddify/features/updater/updater_service.dart' show OemFamily, detectOemFamily;
import 'package:hiddify/utils/uri_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Сайт: запасной путь установки (П10). Свой «российский» адрес страницы скачивания ещё не выбран — пока главная.
const String bridgeSiteUrl = 'https://pixellnet.com/';

/// `ui.bridge.hintGoogle` («телефон не знает разработчика…») выключена: слова Play Protect на Samsung и Pixel не проверены на устройстве
/// (чистовик мастера слов, строка П8). Включить, когда проверят.
const bool bridgeShowGoogleHint = false;

final _isXiaomiProvider = FutureProvider<bool>((ref) async => (await detectOemFamily()) == OemFamily.xiaomi);

class BridgeOfferPage extends ConsumerStatefulWidget {
  const BridgeOfferPage({super.key});

  @override
  ConsumerState<BridgeOfferPage> createState() => _BridgeOfferPageState();
}

class _BridgeOfferPageState extends ConsumerState<BridgeOfferPage> with WidgetsBindingObserver {
  bool _whyOpen = false;
  BridgeOffer? _offer;
  bool _peerChecked = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final offer = _offer;
    if (state == AppLifecycleState.resumed && offer != null) {
      ref.read(bridgeFlowProvider(offer).notifier).onResumed();
    }
  }

  /// Закрыть экран: на главный. Для П11 это единственный выход «в старое»: если перенос не прошёл, человеку нужен путь
  /// «Ключ → Копировать» на главной (чистовик, требование 1).
  void _close() {
    final offer = _offer;
    if (offer != null) ref.read(bridgeFlowProvider(offer).notifier).reset();
    if (context.canPop()) {
      context.pop();
    } else {
      context.go('/home');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = ref.watch(translationsProvider).requireValue;
    final manifestAsync = ref.watch(bridgeManifestProvider);
    final manifest = manifestAsync.valueOrNull;
    final offer = manifest?.offer;
    if (manifestAsync.isLoading || manifest == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (offer == null) {
      // предложения нет (выключили или нет файла под этот телефон) — экран не нужен
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) _close();
      });
      return const Scaffold(body: SizedBox.shrink());
    }
    _offer = offer;
    final flow = ref.watch(bridgeFlowProvider(offer));
    final notifier = ref.read(bridgeFlowProvider(offer).notifier);
    if (!_peerChecked) {
      _peerChecked = true;
      // новое приложение уже стоит? тогда сразу «PXLLNET установлен» (его можно закрыть на главный)
      SchedulerBinding.instance.addPostFrameCallback((_) => notifier.refreshPeer());
    }
    final deadline = manifest.notice.isPastDeadline(DateTime.now());
    final xiaomi = ref.watch(_isXiaomiProvider).valueOrNull ?? false;
    final oldName = _oldName(ref.watch(buildInfoProvider).valueOrNull);
    final theme = Theme.of(context);

    final b = t.ui.bridge;
    String title;
    final body = <Widget>[];
    final actions = <Widget>[];
    var progress = false;
    double? progressValue;

    Widget text(String s, {bool muted = false, bool bold = false}) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(
        s,
        style: theme.textTheme.bodyLarge?.copyWith(
          color: muted ? theme.colorScheme.onSurfaceVariant : null,
          fontWeight: bold ? FontWeight.w600 : null,
        ),
      ),
    );
    Widget primary(String label, VoidCallback? onTap) => SizedBox(
      width: double.infinity,
      child: FilledButton(onPressed: onTap, child: Text(label)),
    );
    Widget secondary(String label, VoidCallback? onTap) => SizedBox(
      width: double.infinity,
      child: TextButton(onPressed: onTap, child: Text(label)),
    );
    void openSite() => UriUtils.tryLaunch(Uri.parse(bridgeSiteUrl));
    void openSupport() => UriUtils.tryLaunch(Uri.parse(Constants.supportBotUrl));

    switch (flow.step) {
      case BridgeStep.offer:
        title = deadline ? b.lateTitle : b.title;
        body.add(text(deadline ? b.lateText : b.text));
        final mb = offer.sizeMb;
        if (mb != null) body.add(text(b.size(mb: mb), muted: true));
        if (!deadline) body.add(text(b.worksNow, muted: true));
        body.add(
          TextButton(
            onPressed: () => setState(() => _whyOpen = !_whyOpen),
            style: TextButton.styleFrom(padding: EdgeInsets.zero, alignment: Alignment.centerLeft),
            child: Text(b.whyLink),
          ),
        );
        if (_whyOpen) body.add(text(b.whyText, muted: true));
        actions
          ..add(primary(b.install, notifier.start))
          ..add(secondary(deadline ? t.ui.common.notNow : t.common.later, _close));
      case BridgeStep.alwaysOn:
        title = b.alwaysOnTitle;
        body.add(text(b.alwaysOnText(oldName: oldName)));
        actions
          ..add(primary(t.ui.update.openSettings, notifier.openVpnSettings))
          ..add(secondary(t.common.later, _close));
      case BridgeStep.needPermission:
        title = b.allowTitle;
        body.add(text(flow.permissionManual ? b.allowTextManual : b.allowText));
        actions
          ..add(primary(t.ui.update.openSettings, notifier.openInstallSettings))
          // вернулись, а установка сама не продолжилась — «Ещё раз» (текст allowTextManual говорит именно это)
          ..addAll(flow.permissionManual ? [secondary(t.ui.update.again, notifier.start)] : const <Widget>[])
          ..add(secondary(t.common.later, _close));
      case BridgeStep.noSpace:
        title = flow.approx ? b.spaceTitleApprox(n: flow.missingMb) : b.spaceTitle(n: flow.missingMb);
        body.add(text(b.spaceText));
        actions
          ..add(primary(t.ui.update.again, notifier.start))
          ..add(secondary(t.common.later, _close));
      case BridgeStep.downloading:
        title = b.downloading(percent: (flow.progress * 100).round());
        progress = true;
        progressValue = flow.progress > 0 ? flow.progress : null;
        body.add(text(b.downloadingHint, muted: true));
        actions.add(secondary(b.cancel, notifier.cancelDownload));
      case BridgeStep.ready:
        // «Мы проверили файл: он от нас» — только здесь, ПОСЛЕ успешной проверки пакета и подписи (в это состояние иначе не попасть)
        title = b.hintAll;
        body.add(text(b.hintChecked, bold: true));
        if (xiaomi) body.add(text(b.hintXiaomi, muted: true));
        if (bridgeShowGoogleHint) body.add(text(b.hintGoogle, muted: true));
        actions
          ..add(primary(b.install, notifier.install))
          ..add(secondary(t.common.later, _close));
      case BridgeStep.installing:
        title = b.title;
        progress = true;
      case BridgeStep.installed:
        title = b.installedTitle;
        body.add(text(b.installedText));
        actions
          ..add(primary(b.openNew, notifier.openNew))
          ..add(secondary(t.common.later, _close)); // закрывается на главный экран: оттуда «Ключ → Копировать»
      case BridgeStep.cancelled:
        // Отмена — не ошибка: без красного и без «не получилось»
        title = b.cancelledTitle;
        body.add(text(b.cancelledText));
        actions
          ..add(primary(b.installAgain, notifier.install))
          ..add(secondary(t.common.later, _close));
      case BridgeStep.failed:
        title = b.failedTitle;
        body.add(text(b.failedText));
        actions
          ..add(primary(t.ui.update.again, notifier.start))
          ..add(secondary(b.openSite, openSite))
          ..add(secondary(t.ui.prolong.support, openSupport))
          ..add(Center(child: Text(b.supportHuman, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant))))
          ..add(secondary(t.common.later, _close));
    }

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
                  const Gap(16),
                  if (progress) ...[LinearProgressIndicator(value: progressValue), const Gap(16)],
                  ...body,
                  const Gap(12),
                  ...actions,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// `$oldName` — подпись значка так, как её показывает телефон (по языку телефона); не прочиталась — имя приложения.
String _oldName(BuildInfo? info) => (info != null && info.appLabel.isNotEmpty) ? info.appLabel : PixellnetBrand.appName;
