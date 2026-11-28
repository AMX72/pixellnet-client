import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/features/prolong/prolong_controller.dart';
import 'package:hiddify/features/prolong/prolong_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

/// Открывает экран «Продлить доступ» поверх текущего (из строки «Срок» на главной и с экрана «пробный закончился»).
Future<void> openProlongPage(BuildContext context) => Navigator.of(
  context,
  rootNavigator: true,
).push<void>(MaterialPageRoute<void>(builder: (_) => const ProlongPage()));

/// Через сколько после ошибки снова включается «Повторить» («попробуйте через минуту» должно быть правдой
/// и не должно давать пачку запросов к серверу).
const kProlongRetryDelay = Duration(seconds: 60);

enum _Phase { idle, sending, sent, alreadySent, notFound, error }

/// Экран «Продлить доступ» (T-028): одна кнопка «Попросить продление», без полей ввода.
/// Тексты — `ui.prolong.*`, ответы сервера — [ProlongOutcome].
class ProlongPage extends ConsumerStatefulWidget {
  const ProlongPage({super.key});

  @override
  ConsumerState<ProlongPage> createState() => _ProlongPageState();
}

class _ProlongPageState extends ConsumerState<ProlongPage> {
  _Phase _phase = _Phase.idle;

  /// Когда ушла заявка, если экран открыли снова в те же сутки («сегодня в 14:05»); у только что отправленной — `null`.
  DateTime? _sentAt;
  bool _retryReady = false;
  Timer? _retryTimer;

  @override
  void initState() {
    super.initState();
    unawaited(_restore());
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  Future<void> _restore() async {
    final memo = await ref.read(prolongControllerProvider).remembered();
    if (!mounted || memo == null || _phase != _Phase.idle) return;
    setState(() {
      _phase = memo.kind == ProlongOutcome.sent ? _Phase.sent : _Phase.alreadySent;
      _sentAt = memo.sentAt;
    });
  }

  Future<void> _send() async {
    if (_phase == _Phase.sending) return;
    _retryTimer?.cancel();
    setState(() {
      _phase = _Phase.sending;
      _retryReady = false;
    });
    final outcome = await ref.read(prolongControllerProvider).request();
    if (!mounted) return;
    setState(() {
      _sentAt = null;
      _phase = switch (outcome) {
        ProlongOutcome.sent => _Phase.sent,
        ProlongOutcome.alreadySent => _Phase.alreadySent,
        ProlongOutcome.notFound => _Phase.notFound,
        ProlongOutcome.badRequest || ProlongOutcome.rateLimited || ProlongOutcome.unavailable => _Phase.error,
      };
    });
    if (_phase == _Phase.error) {
      _retryTimer = Timer(kProlongRetryDelay, () {
        if (mounted) setState(() => _retryReady = true);
      });
    }
  }

  Future<void> _openSupport() async {
    final uri = Uri.parse(Constants.supportBotUrl);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  static String _hhmm(DateTime d) => '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final t = ref.watch(translationsProvider).requireValue;
    final p = t.ui.prolong;
    final theme = Theme.of(context);

    final String? title;
    final String body;
    final IconData icon;
    switch (_phase) {
      case _Phase.idle:
      case _Phase.sending:
        title = null;
        body = p.text;
        icon = Icons.autorenew_outlined;
      case _Phase.sent:
        final at = _sentAt;
        if (at == null) {
          title = p.sentTitle;
        } else {
          final now = DateTime.now();
          final today = at.year == now.year && at.month == now.month && at.day == now.day;
          title = today ? p.sentToday(time: _hhmm(at)) : p.sentYesterday(time: _hhmm(at));
        }
        body = p.sentText;
        icon = Icons.check_circle_outline;
      case _Phase.alreadySent:
        title = p.alreadyTitle;
        body = p.alreadyText;
        icon = Icons.check_circle_outline;
      case _Phase.notFound:
        title = p.notFoundTitle;
        body = p.notFoundText;
        icon = Icons.support_agent_outlined;
      case _Phase.error:
        title = p.errorTitle;
        body = p.errorText;
        icon = Icons.wifi_off_outlined;
    }
    final iconColor = _phase == _Phase.error ? theme.colorScheme.error : theme.colorScheme.primary;
    final buttonStyle = FilledButton.styleFrom(minimumSize: const Size.fromHeight(52));

    final Widget action;
    switch (_phase) {
      case _Phase.idle:
      case _Phase.sending:
        final sending = _phase == _Phase.sending;
        action = Semantics(
          identifier: 'prolong_send',
          container: true,
          child: FilledButton(
            style: buttonStyle,
            onPressed: sending ? null : _send,
            child: sending
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                      const SizedBox(width: 12),
                      Text(p.sending),
                    ],
                  )
                : Text(p.send),
          ),
        );
      case _Phase.sent:
      case _Phase.alreadySent:
        action = Semantics(
          identifier: 'prolong_close',
          container: true,
          child: FilledButton(style: buttonStyle, onPressed: () => Navigator.of(context).pop(), child: Text(p.close)),
        );
      case _Phase.notFound:
        action = Semantics(
          identifier: 'prolong_support',
          container: true,
          child: FilledButton(style: buttonStyle, onPressed: _openSupport, child: Text(p.support)),
        );
      case _Phase.error:
        action = Semantics(
          identifier: 'prolong_retry',
          container: true,
          child: FilledButton(style: buttonStyle, onPressed: _retryReady ? _send : null, child: Text(p.retry)),
        );
    }

    return Scaffold(
      appBar: AppBar(title: Text(p.title)),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 32, 20, 24),
              children: [
                Center(
                  child: Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(
                      color: iconColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    alignment: Alignment.center,
                    child: Icon(icon, size: 40, color: iconColor),
                  ),
                ),
                const SizedBox(height: 20),
                // Ответ сервера читает экранный диктор сам: меняется область с liveRegion.
                Semantics(
                  liveRegion: true,
                  child: Column(
                    children: [
                      if (title != null) ...[
                        Text(
                          title,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600, height: 1.25),
                        ),
                        const SizedBox(height: 10),
                      ],
                      Text(
                        body,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyLarge?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 32),
                action,
              ],
            ),
          ),
        ),
      ),
    );
  }
}
