// T-027, шаг 3 (А2.7) — из чего мост собирает пакет передачи ключа (`bundle.json`). Чистая логика без файлов и каналов.
// Договор: docs/kontrakt-perenosa.md, разделы 3 и 3.2. Что туда НЕ попадает, решено там же (белый список, `install_id` — только в `identity`).
import 'package:flutter/foundation.dart';
import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/migration/migration_contract.dart';

/// Профиль из базы: [url] есть только у `remote`. Локальные (из файла) адреса не имеют и не переносятся.
@immutable
final class BridgeProfileInput {
  const BridgeProfileInput({required this.name, required this.url, required this.active});

  final String name;
  final String? url;
  final bool active;
}

/// Всё, что нужно для пакета. Настройки — как лежат в SharedPreferences (ключи БЕЗ `flutter.`).
@immutable
final class BridgeBundleInputs {
  const BridgeBundleInputs({
    required this.bridgePackage,
    required this.bridgeVersion,
    this.profiles = const [],
    this.prefs = const {},
    this.installId,
    this.androidId,
    this.perAppMode,
    this.perAppIncludeList,
    this.perAppExcludeList,
  });

  /// Свой applicationId (у пары β — с суффиксом): `bridge.package` обязан совпасть, иначе Kotlin файл не примет.
  final String bridgePackage;
  final String bridgeVersion;
  final List<BridgeProfileInput> profiles;
  final Map<String, Object?> prefs;

  /// `pixellnet.install_id` из настроек. У моста его может не быть (пробный период не просили) — тогда null, и мост его НЕ создаёт (§12 брифа, п. 1).
  final String? installId;

  /// `ANDROID_ID`; из него считается `hw_id` ровно как в `TrialService`.
  final String? androidId;

  /// `per_app_proxy_mode` и два списка `a;b;c` (как их пишет `PreferencesEntry`).
  final String? perAppMode;
  final String? perAppIncludeList;
  final String? perAppExcludeList;
}

abstract final class BridgeBundleBuilder {
  /// null — собрать нельзя (собственный пакет или версия не по правилам): тогда файл не пишем, а мост работает как раньше.
  static MigrationBundle? build(BridgeBundleInputs i) {
    if (!MigrationRules.isPackageName(i.bridgePackage) || !MigrationRules.isVersion(i.bridgeVersion)) return null;

    final profiles = <MigrationProfile>[];
    final seen = <String>{};
    var skipped = 0;
    var activeTaken = false;
    for (final p in i.profiles) {
      final url = p.url;
      if (url == null || !MigrationRules.isHttpsUrl(url) || profiles.length >= MigrationLimits.maxProfiles || !seen.add(url)) {
        skipped++;
        continue;
      }
      // «Активный» — не больше одного (иначе `multiple_active`): первый активный из принятых
      final active = p.active && !activeTaken;
      if (active) activeTaken = true;
      profiles.add(MigrationProfile(name: _name(p.name), url: url, active: active));
    }

    final prefs = <String, Object>{};
    for (final spec in MigrationPrefs.whitelist) {
      final v = i.prefs[spec.key];
      if (v != null && MigrationPrefs.accepts(spec.key, v)) prefs[spec.key] = v;
    }
    final sorted = <String, Object>{for (final k in (prefs.keys.toList()..sort())) k: prefs[k]!};

    final installId = i.installId != null && MigrationRules.installId.hasMatch(i.installId!) ? i.installId : null;

    final mode = i.perAppMode != null && MigrationRules.perAppModes.contains(i.perAppMode) ? i.perAppMode! : 'off';
    return MigrationBundle(
      bridge: MigrationBridgeInfo(package: i.bridgePackage, version: i.bridgeVersion),
      profiles: profiles,
      identity: MigrationIdentity(installId: installId, hwId: MigrationHwId.fromAndroidId(i.androidId)),
      prefs: sorted,
      perApp: MigrationPerApp(mode: mode, include: _packages(i.perAppIncludeList), exclude: _packages(i.perAppExcludeList)),
      skippedLocalProfiles: skipped,
    );
  }

  /// До 200 единиц UTF-16; не режем пару-суррогат пополам (иначе в имени останется половина символа).
  static String _name(String s) {
    const max = MigrationLimits.maxProfileName;
    if (s.length <= max) return s;
    var end = max;
    final last = s.codeUnitAt(end - 1);
    if (last >= 0xD800 && last <= 0xDBFF) end--; // верхняя половина пары в конце — отбрасываем
    return s.substring(0, end);
  }

  static List<String> _packages(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    final out = <String>[];
    final seen = <String>{};
    for (final p in raw.split(';')) {
      if (MigrationRules.isPackageName(p) && seen.add(p)) out.add(p);
      if (out.length >= MigrationLimits.maxPackageList) break;
    }
    return out;
  }
}
