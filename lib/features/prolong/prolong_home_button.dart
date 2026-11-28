import 'package:flutter/material.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/prolong/prolong_page.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Видимая кнопка «Продлить» под строкой «Срок» на главной: когда осталось 3 дня и меньше или срок истёк
/// (правило — `prolongOffered`). Ведёт на экран «Продлить доступ». Высота не меньше 48.
class ProlongHomeButton extends ConsumerWidget {
  const ProlongHomeButton({super.key, this.horizontalPadding = 20});

  final double horizontalPadding;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalPadding, 2, horizontalPadding, 10),
      child: Semantics(
        identifier: 'home_prolong',
        container: true,
        child: FilledButton.tonalIcon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          icon: const Icon(Icons.autorenew_outlined, size: 18),
          label: Text(t.ui.prolong.homeButton),
          onPressed: () => openProlongPage(context),
        ),
      ),
    );
  }
}
