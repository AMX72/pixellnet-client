/// T-027, шаг 4 — что человек видит после переноса ключа (проект переезда §3.4 п. 3–4; тексты — teksty-perehoda-2026-12-06.md).
///
/// Порядок после переноса:
///   1. «Ключ доступа перенесён» — первая кнопка «Подключить» (мост после `ack` уже выключил свою связь);
///   2. подключение удалось → «Старое приложение больше не нужно» (удалить / позже). До первого успешного подключения
///      удаление не предлагается;
///   3. «Позже» → баннер на главной (не больше трёх показов), потом пункт в «О приложении».
/// Отмена в системном окне (подключение, удаление) — не ошибка: спокойный возврат с «Попробовать снова».
library;

import 'dart:async';

import 'package:hiddify/features/connection/model/connection_presentation.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/migration/migration_channel_peer.dart';
import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hiddify/features/migration/migration_importer.dart';
import 'package:hiddify/features/migration/migration_messages.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

enum MigrationStage {
  /// Ничего не показываем.
  none,

  /// «Ключ доступа перенесён» + «Подключить».
  moved,

  /// «Старое приложение больше не нужно» + «Удалить старое» / «Позже».
  removeOld,

  /// Человек отменил удаление (или система не смогла): «Попробовать снова» / «Позже». Не ошибка.
  removeCancelled,

  /// Что-то не перенеслось: старое приложение пока не удалять (Н10).
  skippedInfo,
}

/// Установлено ли старое приложение. Сбой проверки = «не знаем» → не предлагаем удалять.
Future<bool> isOldAppInstalled(ChannelMigrationPeer peer) async {
  final state = await peer.peerState();
  return state != null && state != PeerState.notInstalled;
}

class MigrationStageNotifier extends Notifier<MigrationStage> {
  @override
  MigrationStage build() {
    final gate = ref.watch(migrationGateProvider);
    // Как только связь поднялась впервые после переноса — можно предлагать удалить старое.
    // «Связь поднялась» = то же, что видит человек в окне: ВЫБРАННЫЙ канал ответил (connection_presentation.dart), а не
    // «ядро работает» (оно в WAITING уже `Connected`). Иначе «Старое приложение больше не нужно» появилось бы над окном
    // с надписью «Подключение…» (каталог состояний В5.9, находки 1–2).
    ref.listen(presentedConnectionProvider, (_, next) {
      if (next is Connected) unawaited(onConnected());
    });

    final outcome = gate.valueOrNull;
    if (outcome is MigrationImported || outcome is MigrationAlreadyDone) {
      unawaited(_restore());
    }
    return MigrationStage.none;
  }

  Future<MigrationFlags> get _flags => ref.read(migrationFlagsProvider.future);

  /// Запуск после переноса: показать «Ключ перенесён», если человек его ещё не прошёл; если уже подключался, а выбор
  /// про удаление не сделал — предложить удалить снова.
  Future<void> _restore() async {
    final flags = await _flags;
    if (!flags.done) return;
    // Уже подключены к этому моменту (автоподключение, быстрый «Подключить»): событие «подключились» мы пропустили.
    if (ref.read(presentedConnectionProvider) is Connected && !flags.connectedOnce) {
      await onConnected();
      return;
    }
    if (state != MigrationStage.none) return; // более позднее состояние не затираем
    if (flags.screenPending) {
      state = MigrationStage.moved;
    } else if (flags.connectedOnce && !flags.removeDeferred && !flags.oldRemoved) {
      await _offerRemoval(flags);
    }
  }

  /// Подключение удалось. Срабатывает на каждом `Connected`, но действует один раз.
  Future<void> onConnected() async {
    final flags = await _flags;
    if (!flags.done || flags.connectedOnce) return;
    await flags.setBool(MigrationKeys.connectedOnce, true);
    await flags.setBool(MigrationKeys.screenPending, false);
    await _offerRemoval(flags);
  }

  Future<void> _offerRemoval(MigrationFlags flags) async {
    final peer = ref.read(migrationPeerProvider);
    if (flags.oldRemoved || !await isOldAppInstalled(peer)) {
      state = MigrationStage.none;
      return;
    }
    state = flags.hasSkipped ? MigrationStage.skippedInfo : MigrationStage.removeOld;
  }

  /// «Позже» на экране «Ключ доступа перенесён»: экран больше не показываем; удаление предложим после первого подключения.
  Future<void> dismissMoved() async {
    final flags = await _flags;
    await flags.setBool(MigrationKeys.screenPending, false);
    state = MigrationStage.none;
  }

  /// «Позже» на предложении удалить старое: дальше — баннер (не больше трёх показов).
  Future<void> deferRemoval() async {
    final flags = await _flags;
    await flags.setBool(MigrationKeys.removeDeferred, true);
    state = MigrationStage.none;
  }

  /// Баннер или «О приложении»: человек сам открыл предложение удалить старое.
  Future<void> reopenRemoval() async {
    final flags = await _flags;
    if (flags.hasSkipped || flags.oldRemoved) return;
    state = MigrationStage.removeOld;
  }

  /// «Понятно» на экране «Часть не перенеслась».
  void acknowledgeSkipped() => state = MigrationStage.none;

  /// «Удалить старое»: системное окно удаления. Отмена и сбой — спокойный возврат, не ошибка.
  Future<PeerRemoval> removeOld() async {
    final peer = ref.read(migrationPeerProvider);
    final result = await peer.uninstallPeer();
    final flags = await _flags;
    if (result == PeerRemoval.removed || !await isOldAppInstalled(peer)) {
      // Некоторые прошивки не отдают результат окна: пакета нет — значит, удалили.
      await flags.setBool(MigrationKeys.oldRemoved, true);
      state = MigrationStage.none;
      return PeerRemoval.removed;
    }
    state = MigrationStage.removeCancelled;
    return result;
  }
}

final migrationStageProvider = NotifierProvider<MigrationStageNotifier, MigrationStage>(MigrationStageNotifier.new);

/// Баннер «PIXELLNET (старое) можно удалить ›»: перенос завершён, первое подключение удалось, человек сказал «Позже»,
/// баннер показан меньше трёх раз, старое приложение ещё стоит.
final migrationBannerProvider = FutureProvider.autoDispose<bool>((ref) async {
  ref.watch(migrationStageProvider);
  final flags = await ref.watch(migrationFlagsProvider.future);
  if (!flags.bannerAllowed) return false;
  return isOldAppInstalled(ref.read(migrationPeerProvider));
});

/// Пункт «Удалить старое приложение» в «О приложении»: после трёх показов баннера (или если его закрыли) — пока старое стоит.
final migrationAboutEntryProvider = FutureProvider.autoDispose<bool>((ref) async {
  ref.watch(migrationStageProvider);
  final flags = await ref.watch(migrationFlagsProvider.future);
  if (!flags.done || !flags.connectedOnce || flags.oldRemoved || flags.hasSkipped) return false;
  if (!(flags.bannerClosed || flags.bannerShown >= MigrationFlags.maxBannerShows || flags.removeDeferred)) return false;
  return isOldAppInstalled(ref.read(migrationPeerProvider));
});

/// Уведомление о сбое переноса / подсказка про старое приложение без моста. Пустое — ничего не показываем.
sealed class MigrationNotice {
  const MigrationNotice();
}

final class MigrationNoticeFailed extends MigrationNotice {
  const MigrationNoticeFailed({required this.retryable});

  final bool retryable;
}

final class MigrationNoticeTooOld extends MigrationNotice {
  const MigrationNoticeTooOld();
}

/// Что показать по итогу ворот; `null` — ничего. Человек может закрыть карточку до конца сеанса.
final migrationNoticeProvider = Provider<MigrationNotice?>((ref) {
  final outcome = ref.watch(migrationGateProvider).valueOrNull;
  return switch (outcome) {
    MigrationFailed(:final retryable) => MigrationNoticeFailed(retryable: retryable),
    MigrationBridgeTooOld() => const MigrationNoticeTooOld(),
    _ => null,
  };
});

/// Карточку закрыли («×» или «Позже») — до конца сеанса.
final migrationNoticeDismissedProvider = StateProvider<bool>((ref) => false);

/// Показывать ли подсказку «Обновите PIXELLNET — ключ перенесётся сюда сам» (старое приложение без моста, 0.1.105 и ниже).
///
/// ВЫКЛЮЧЕНО по решению П-4 (14.12.2026): моста (0.1.106) людям нет, новое приложение раздаётся первым, и обещание
/// «ключ перенесётся сюда сам» было бы неправдой (находка 1 шага 4 выпуска 0.1.107). Когда мост выйдет — вернуть `true`
/// этой одной константой. Карточка ([MigrationOldAppCard]), её тексты и определение «мост слишком старый»
/// ([MigrationNoticeTooOld]) на месте и не менялись.
const bool kShowOldAppCard = false;

/// Значение флага для экранов; тест подставляет своё (`overrideWithValue`), чтобы проверить оба состояния.
final oldAppCardEnabledProvider = Provider<bool>((ref) => kShowOldAppCard);

/// Показать карточку «Обновите PIXELLNET»: флаг включён, мост слишком старый и человек её ещё не закрыл.
/// Единственное место решения — главный экран ([MigrationNoticeSliver]) и приветствие смотрят сюда.
final oldAppCardVisibleProvider = Provider<bool>((ref) {
  if (!ref.watch(oldAppCardEnabledProvider)) return false;
  return ref.watch(migrationNoticeProvider) is MigrationNoticeTooOld && !ref.watch(migrationNoticeDismissedProvider);
});
