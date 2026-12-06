// T-027, шаг 3 (А2.7) — режим «надгробие»: один экран «Ключ доступа теперь в PXLLNET» (П13, чистовик мастера слов от 06.12).
// Одна главная кнопка «Открыть PXLLNET»; «Удалить это приложение» — тише; мелко внизу «PXLLNET не работает?» и ссылка
// «Снова пользоваться этим приложением» снимает надгробие до удаления (данные и ключ у моста остались).
// Связь в этом режиме не запускается (BoxService, Kotlin).
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/migration/bridge/bridge_services.dart';
import 'package:hiddify/features/migration/migration_contract.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _channel = MethodChannel(MigrationContract.channel);

class BridgeTombstonePage extends ConsumerWidget {
  const BridgeTombstonePage({super.key});

  Future<void> _openNew(WidgetRef ref) async {
    var ok = false;
    try {
      final r = await _channel.invokeMethod<Object?>('open_peer');
      ok = r is Map && r['ok'] == true;
    } catch (_) {}
    // не открылось (например, новое приложение удалили): перечитаем состояние — мост сам перестанет быть надгробием
    if (!ok) await ref.read(bridgeStateProvider.notifier).load();
  }

  Future<void> _deleteThis() async {
    try {
      await _channel.invokeMethod<Object?>('uninstall_self');
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final b = t.ui.bridge;
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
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
                  Text(b.tombTitle, style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
                  const Gap(12),
                  Text(b.tombText, style: theme.textTheme.bodyLarge),
                  const Gap(24),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(onPressed: () => _openNew(ref), child: Text(b.openNew)),
                  ),
                  const Gap(8),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton(onPressed: _deleteThis, child: Text(b.tombDelete)),
                  ),
                  const Gap(32),
                  Center(child: Text(b.tombBackQuestion, style: muted)),
                  Center(
                    child: TextButton(
                      onPressed: () => ref.read(bridgeStateProvider.notifier).release(),
                      child: Text(b.tombBack, style: muted),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
