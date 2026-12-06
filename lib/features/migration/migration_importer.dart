/// T-027, шаг 4 — приём ключа доступа от моста в новом приложении (`docs/kontrakt-perenosa.md`, раздел 6; проект переезда §3.4).
///
/// Порядок (договор §6.1): `peer_status` → `hello` → `get_bundle` → строгий разбор → запись у себя → `ack`.
/// `ack` уходит ТОЛЬКО после записи. Класс не знает ни Android, ни Riverpod: мост, профили и раздельное подключение приходят
/// через узкие интерфейсы, поэтому порядок и отказы проверяются обычными тестами.
///
/// Секреты (ссылки, `install_id`, `hw_id`) в события и журнал не попадают: только числа и коды.
library;

import 'dart:async';

import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/migration/migration_contract.dart';
import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hiddify/features/migration/migration_messages.dart';
import 'package:hiddify/features/migration/migration_policy.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Звонки мосту. Каждый метод возвращает «сырой» ответ платформы: словарь `ok`/`error` (договор §4, §5).
abstract interface class MigrationPeer {
  Future<Object?> status();
  Future<Object?> hello();
  Future<Object?> getBundle();
  Future<Object?> ack({required int importedProfiles, required String newVersion});
}

final class ExistingProfile {
  const ExistingProfile({required this.url, required this.active});

  final String url;
  final bool active;
}

/// Итог добавления профиля по ссылке.
enum AddRemoteResult {
  /// Скачан, проверен и сохранён.
  stored,

  /// Не вышло (сеть, сервер, проверка ядра): ссылка остаётся в очереди, повтор позже.
  failed,

  /// Ссылка уводит перенаправлением на чужой адрес (R-6): не качаем, из очереди убираем, считаем как «не перенеслось».
  blocked,
}

/// Профили приложения. Реализация не бросает исключений: сбой загрузки — [AddRemoteResult.failed].
abstract interface class MigrationProfiles {
  Future<List<ExistingProfile>> list();

  /// Скачать, проверить и сохранить профиль. Новый профиль в хранилище становится активным.
  /// Через [timeout] загрузка отменяется ([AddRemoteResult.failed]): поздно пришедший профиль не должен перехватить «активный».
  Future<AddRemoteResult> addRemote(String url, {required Duration timeout});

  /// Сделать активным профиль с этой ссылкой (если он есть).
  Future<void> activate(String url);
}

/// Раздельное подключение (решение 3 брифа): режим и списки пакетов переносятся как есть.
abstract interface class MigrationPerAppWriter {
  Future<void> apply(MigrationPerApp perApp);
}

typedef MigrationEvent = void Function(String name, [Map<String, Object?>? data]);
typedef MigrationDelay = Future<void> Function(Duration duration);

// ---------------------------------------------------------------------------------------------------------------- итог

sealed class MigrationOutcome {
  const MigrationOutcome();
}

/// Это не новое приложение или моста нет: обычный первый запуск.
final class MigrationNotApplicable extends MigrationOutcome {
  const MigrationNotApplicable(this.reason);

  final String reason;
}

/// Мост стоит, но он старой версии (0.1.105 и ниже, провайдера нет): в приветствии подсказка «Обновите PIXELLNET» (Н9).
final class MigrationBridgeTooOld extends MigrationOutcome {
  const MigrationBridgeTooOld();
}

/// Мост отвечает, но переносить нечего (пакета нет или он пуст): мост работает как раньше, `ack` не шлём.
final class MigrationNothingToMove extends MigrationOutcome {
  const MigrationNothingToMove();
}

/// Перенос уже сделан раньше.
final class MigrationAlreadyDone extends MigrationOutcome {
  const MigrationAlreadyDone();
}

final class MigrationImported extends MigrationOutcome {
  const MigrationImported({
    required this.imported,
    required this.skippedLocal,
    required this.skippedOther,
    required this.ackSent,
    required this.installIdMoved,
  });

  final int imported;
  final int skippedLocal;
  final int skippedOther;
  final bool ackSent;
  final bool installIdMoved;

  bool get hasSkipped => skippedLocal > 0 || skippedOther > 0;
}

/// Перенести не удалось. [retryable] — «попробуйте через минуту» (Н7); иначе сразу ручной путь (Н8).
final class MigrationFailed extends MigrationOutcome {
  const MigrationFailed(this.code, {required this.retryable});

  final String code;
  final bool retryable;
}

// -------------------------------------------------------------------------------------------------------------- класс

class MigrationImporter {
  MigrationImporter({
    required this.peer,
    required this.prefs,
    required this.flags,
    required this.profiles,
    required this.perApp,
    required this.ownPackage,
    required this.appVersion,
    MigrationEvent? onEvent,
    MigrationDelay? delay,
    this.inlineBudget = const Duration(seconds: 20),
    this.retryTimeout = const Duration(seconds: 30),
    this.afterPrefsWritten,
    DateTime Function()? now,
  }) : _event = onEvent ?? ((_, [_]) {}),
       _delay = delay ?? Future<void>.delayed,
       _now = now ?? DateTime.now;

  final MigrationPeer peer;
  final SharedPreferences prefs;
  final MigrationFlags flags;
  final MigrationProfiles profiles;
  final MigrationPerAppWriter perApp;

  /// Имя своего пакета, как его назвала система.
  final String ownPackage;
  final String appVersion;

  /// Сколько ждём загрузку подписок до `ack`: пока старая связь ещё может работать, скачать проще всего именно сейчас.
  final Duration inlineBudget;

  /// Ожидание одной ссылки при дозагрузке из очереди.
  final Duration retryTimeout;

  /// Вызывается после записи настроек в хранилище: приложение сбрасывает уже прочитанные значения (регион, режим службы).
  final Future<void> Function()? afterPrefsWritten;
  final MigrationEvent _event;
  final MigrationDelay _delay;
  final DateTime Function() _now;

  /// Паузы между попытками (договор §6.3). Повторяем только `timeout` и `unavailable`.
  static const List<Duration> helloPauses = [Duration(seconds: 1), Duration(seconds: 3)];
  static const List<Duration> bundlePauses = [Duration(seconds: 2)];
  static const List<Duration> ackPauses = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
  ];

  static bool isTransient(String code) => code == MigrationErrors.timeout || code == MigrationErrors.unavailable;

  Future<MigrationOutcome> run() async {
    final bridgePackage = MigrationPolicy.bridgePackageFor(ownPackage);
    if (bridgePackage == null) return const MigrationNotApplicable('not_new_app');
    try {
      return await _run(bridgePackage);
    } on MigrationException catch (e) {
      _event('migration.failed', {'code': e.code});
      return MigrationFailed(e.code, retryable: isTransient(e.code));
    } on MigrationBundleException catch (e) {
      // Только код: путь поля без значения. Пакет отвергнут целиком.
      _event('migration.bundle_rejected', {'code': e.code});
      return MigrationFailed(e.code, retryable: false);
    } catch (_) {
      _event('migration.failed', {'code': MigrationErrors.internal});
      return const MigrationFailed(MigrationErrors.internal, retryable: false);
    }
  }

  Future<MigrationOutcome> _run(String bridgePackage) async {
    if (flags.done) {
      if (flags.ackPending) unawaited(retryAck());
      return const MigrationAlreadyDone();
    }

    final PeerStatus status;
    try {
      status = PeerStatus.fromReply(await peer.status());
    } on MigrationException catch (e) {
      // Проверка пакетов — локальная; если она не отвечает, ложную тревогу «ключ не перенёсся» не поднимаем.
      _event('migration.status_failed', {'code': e.code});
      return const MigrationNotApplicable('status_unavailable');
    }
    _event('migration.status', {'state': status.state.wire});
    switch (status.state) {
      case PeerState.notInstalled:
        return const MigrationNotApplicable('bridge_not_installed');
      case PeerState.noProvider:
        return const MigrationBridgeTooOld();
      case PeerState.untrusted:
        return const MigrationFailed(MigrationErrors.peerUntrusted, retryable: false);
      case PeerState.trusted:
        break;
    }

    final hello = await _retrying(helloPauses, 'hello', () async => MigrationHello.fromReply(await peer.hello()));
    if (!hello.hasBundle) {
      _event('migration.nothing');
      return const MigrationNothingToMove();
    }

    final json = await _retrying(
      bundlePauses,
      'get_bundle',
      () async => MigrationGetBundle.jsonFromReply(await peer.getBundle()),
    );
    // R-2: вложенность проверяется до разбора (настоящий пакет — 3 уровня): чужой «мост» не должен гнать разбор в глубину.
    if (MigrationPolicy.jsonDepth(json) > MigrationPolicy.maxJsonDepth) {
      throw const MigrationBundleException(MigrationErrors.badJson, 'depth');
    }
    final bundle = MigrationBundle.parse(json, expectedBridgePackage: bridgePackage);
    if (!bundle.hasContent) return const MigrationNothingToMove();

    final result = await _apply(bundle);
    final ackSent = await _tryAckOnce(result.accepted);
    if (!ackSent) await flags.setBool(MigrationKeys.ackPending, true);
    _event('migration.applied', {
      'profiles': result.accepted,
      'skipped_local': bundle.skippedLocalProfiles,
      'skipped_other': result.skippedOther,
      'install_id': result.installIdMoved,
      'ack': ackSent,
    });
    return MigrationImported(
      imported: result.accepted,
      skippedLocal: bundle.skippedLocalProfiles,
      skippedOther: result.skippedOther,
      ackSent: ackSent,
      installIdMoved: result.installIdMoved,
    );
  }

  // ----------------------------------------------------------------------------------------------- запись у себя

  Future<({int accepted, int skippedOther, bool installIdMoved})> _apply(MigrationBundle bundle) async {
    // 1. Личность — первой и до любого обращения к серверу: `TrialService` читает именно эти значения.
    final installId = bundle.identity.installId;
    if (installId != null) await prefs.setString(MigrationKeys.installId, installId);
    final legacyHw = bundle.identity.hwId;
    if (legacyHw != null) await flags.setLegacyHwId(legacyHw);

    // Ссылка автоматического пробного профиля нового приложения — до того, как настройки из пакета её перезапишут.
    final ownTrialBefore = prefs.getString(MigrationKeys.trialUrl);

    // 2. Ссылки: только наши адреса (решение 2 брифа). Чужие не принимаем и считаем.
    final accepted = <MigrationProfile>[];
    var skippedOther = 0;
    final seen = <String>{};
    for (final p in bundle.profiles) {
      if (!MigrationPolicy.isOwnSubscriptionUrl(p.url)) {
        skippedOther++;
        continue;
      }
      if (seen.add(p.url)) accepted.add(p);
    }
    if (skippedOther > 0) _event('migration.foreign_host', {'count': skippedOther});

    // 3. Настройки из белого списка нужного типа И допустимого значения (R-7); ссылка пробного — по тому же правилу об адресах
    // (R-4). Что не прошло — пропускается; пропущенная ссылка считается, остальное — только в журнал числом.
    var rejectedPrefs = 0;
    for (final e in bundle.allowedPrefs().entries) {
      if (!MigrationPolicy.acceptPrefValue(e.key, e.value)) {
        if (e.key == MigrationKeys.trialUrl) {
          skippedOther++;
        } else {
          rejectedPrefs++;
        }
        continue;
      }
      await _writePref(e.key, e.value);
    }
    if (rejectedPrefs > 0) _event('migration.pref_rejected', {'count': rejectedPrefs});
    if (accepted.isNotEmpty || installId != null) {
      // Приветствие и автоматический пробный не должны вмешаться, пока профили ещё грузятся.
      await prefs.setBool(MigrationKeys.welcomeShown, true);
    }
    await afterPrefsWritten?.call();

    // 4. Раздельное подключение.
    final pa = bundle.perApp;
    if (pa != null) await perApp.apply(pa);

    // 5. Профили: сначала очередь (на диск), потом сеть. Дубли пропускаем.
    // R-5: был активный профиль, но он отброшен (чужой адрес) — активным автоматически не становится никакой другой;
    // активного в пакете не было вовсе — берётся первый принятый.
    final activeInBundle = bundle.profiles.where((p) => p.active).firstOrNull;
    final preferred = activeInBundle != null
        ? accepted.where((p) => p.url == activeInBundle.url).firstOrNull
        : accepted.firstOrNull;
    final existing = await profiles.list();
    final existingUrls = {for (final p in existing) p.url};
    final ownTrialProfile = ownTrialBefore != null && existingUrls.contains(ownTrialBefore) ? ownTrialBefore : null;
    await flags.setOwnTrialUrl(ownTrialProfile);

    final toAdd = [for (final p in accepted) if (!existingUrls.contains(p.url)) p];
    final queue = [for (final p in toAdd) PendingProfile(url: p.url, name: p.name, active: p.active)];
    await flags.setPending(queue);

    final deadline = _now().add(inlineBudget);
    final ordered = [...toAdd.where((p) => !p.active), ...toAdd.where((p) => p.active)];
    final blocked = <String>{};
    for (final p in ordered) {
      if (!_now().isBefore(deadline)) break;
      final left = deadline.difference(_now());
      final result = await profiles
          .addRemote(p.url, timeout: left)
          .timeout(left + const Duration(seconds: 2), onTimeout: () => AddRemoteResult.failed);
      if (result == AddRemoteResult.stored) {
        queue.removeWhere((q) => q.url == p.url);
        await flags.setPending(queue);
      } else if (result == AddRemoteResult.blocked) {
        blocked.add(p.url);
        queue.removeWhere((q) => q.url == p.url);
        await flags.setPending(queue);
      }
    }
    if (blocked.isNotEmpty) {
      skippedOther += blocked.length;
      _event('migration.redirect_blocked', {'count': blocked.length});
    }
    final acceptedCount = accepted.length - blocked.length;

    // Адрес подписки перенесённого профиля нужен серверу (`sub_token`), чтобы найти давнюю запись; стирается после
    // ответа. Заблокированный адрес не отправляем.
    final linkProfile = [?preferred, ...accepted].where((p) => !blocked.contains(p.url)).firstOrNull;
    await flags.setLinkSubUrl(linkProfile?.url);

    // 6. Какой профиль активен: выбор человека не трогаем; автоматический пробный заменяем профилем из моста.
    await _chooseActive(
      before: existing,
      ownTrialUrl: ownTrialProfile,
      preferredUrl: preferred != null && !blocked.contains(preferred.url) ? preferred.url : null,
    );

    await flags.markDone(
      bridgeVersion: bundle.bridge.version,
      imported: acceptedCount,
      skippedLocal: bundle.skippedLocalProfiles,
      skippedOther: skippedOther,
      ackPending: false,
      screen: acceptedCount > 0 || installId != null,
    );
    return (accepted: acceptedCount, skippedOther: skippedOther, installIdMoved: installId != null);
  }

  Future<void> _writePref(String key, Object value) async {
    switch (value) {
      case final String s:
        await prefs.setString(key, s);
      case final int i:
        await prefs.setInt(key, i);
      case final bool b:
        await prefs.setBool(key, b);
    }
  }

  /// Новые профили забирают «активный» себе, поэтому выбор приходится восстанавливать.
  /// [before] — профили до добавления; [preferredUrl] — профиль, который был активен в мосте.
  Future<void> _chooseActive({
    required List<ExistingProfile> before,
    required String? ownTrialUrl,
    required String? preferredUrl,
  }) async {
    final nowStored = await profiles.list();
    final storedUrls = {for (final p in nowStored) p.url};
    final previousActive = before.where((p) => p.active).firstOrNull?.url;
    final replaceable = previousActive == null || previousActive == ownTrialUrl;
    final String? desired;
    if (!replaceable) {
      desired = previousActive; // человек сам выбрал ключ в новом приложении
    } else if (preferredUrl != null && storedUrls.contains(preferredUrl)) {
      desired = preferredUrl;
    } else {
      desired = previousActive;
    }
    if (desired != null && storedUrls.contains(desired)) await profiles.activate(desired);
  }

  // ------------------------------------------------------------------------------------------------ дозагрузка

  /// Дозагрузить ссылки из очереди (профили с адресом, которые не скачались сразу). Возвращает, сколько осталось.
  Future<int> retryPending() async {
    final queue = flags.pending;
    if (queue.isEmpty) return 0;
    final before = await profiles.list();
    final urls = {for (final p in before) p.url};
    final remaining = <PendingProfile>[];
    String? preferred;
    for (final item in queue) {
      if (urls.contains(item.url)) {
        if (item.active) preferred = item.url;
        continue;
      }
      final result = await profiles.addRemote(item.url, timeout: retryTimeout);
      switch (result) {
        case AddRemoteResult.stored:
          if (item.active) preferred = item.url;
        case AddRemoteResult.blocked:
          await flags.bumpSkippedOther(); // уводит на чужой адрес: из очереди убрана, считается «не перенеслось»
          if (flags.linkSubUrl == item.url) await flags.setLinkSubUrl(null);
        case AddRemoteResult.failed:
          remaining.add(item);
      }
    }
    await flags.setPending(remaining);
    if (remaining.length != queue.length) {
      await _chooseActive(before: before, ownTrialUrl: flags.ownTrialUrl, preferredUrl: preferred);
    }
    _event('migration.pending', {'left': remaining.length});
    return remaining.length;
  }

  // -------------------------------------------------------------------------------------------------------- ack

  Future<bool> _tryAckOnce(int importedProfiles) async {
    try {
      final reply = await peer.ack(importedProfiles: importedProfiles, newVersion: _safeVersion());
      MigrationAck.fromReply(reply);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Повтор `ack` с паузами 1, 2, 4, 8 с. Данные у нас уже записаны; мост до подтверждения работает как раньше.
  /// Успех сбрасывает признак «ack не дошёл» (на следующем запуске повтор не нужен).
  Future<bool> retryAck() async {
    for (var i = 0; i <= ackPauses.length; i++) {
      try {
        final reply = await peer.ack(importedProfiles: flags.imported.clamp(0, MigrationLimits.maxProfiles), newVersion: _safeVersion());
        MigrationAck.fromReply(reply);
        await flags.setBool(MigrationKeys.ackPending, false);
        _event('migration.ack', {'ok': true});
        return true;
      } on MigrationException catch (e) {
        if (!isTransient(e.code) || i == ackPauses.length) break;
        await _delay(ackPauses[i]);
      } catch (_) {
        break;
      }
    }
    _event('migration.ack', {'ok': false});
    return false;
  }

  String _safeVersion() => MigrationRules.isVersion(appVersion) ? appVersion : '0.0.0';

  // ---------------------------------------------------------------------------------------------- повторы

  Future<T> _retrying<T>(List<Duration> pauses, String what, Future<T> Function() op) async {
    for (var i = 0;; i++) {
      try {
        return await op();
      } on MigrationException catch (e) {
        if (!isTransient(e.code) || i >= pauses.length) {
          _event('migration.${what}_failed', {'code': e.code});
          rethrow;
        }
        await _delay(pauses[i]);
      }
    }
  }
}

/// Дозагрузка ссылок из очереди в фоне: 15 с, 30 с, 1 мин, потом реже. Живёт, пока жив процесс; на следующем запуске
/// очередь берётся снова (она лежит в хранилище).
class MigrationPendingRunner {
  MigrationPendingRunner({required this.importer, MigrationDelay? delay, List<Duration>? schedule})
    : _delay = delay ?? Future<void>.delayed,
      schedule = schedule ?? defaultSchedule;

  final MigrationImporter importer;
  final MigrationDelay _delay;
  final List<Duration> schedule;

  static const List<Duration> defaultSchedule = [
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(minutes: 1),
    Duration(minutes: 2),
    Duration(minutes: 2),
    Duration(minutes: 5),
    Duration(minutes: 5),
    Duration(minutes: 5),
    Duration(minutes: 10),
    Duration(minutes: 10),
  ];

  /// Сколько ссылок осталось, когда расписание кончилось (0 — всё скачано).
  Future<int> run() async {
    for (final pause in schedule) {
      if (importer.flags.pending.isEmpty) return 0;
      await _delay(pause);
      final left = await importer.retryPending();
      if (left == 0) return 0;
    }
    return importer.flags.pending.length;
  }
}
