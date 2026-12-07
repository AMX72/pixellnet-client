import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hiddify/core/http_client/guarded_http_client.dart';
import 'package:hiddify/features/diagnostics/diagnostics_service.dart';
import 'package:hiddify/features/migration/migration_flags.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Zero-config trial: при первом запуске автоматически создаёт trial-подписку
/// на 7 дней через `POST /api/trial` (pixellnet-api). Юзер не вводит ссылку.
///
/// Backend: `https://pixellnet.com/api/trial`. Сервер ищет пробный период по
/// `install_id` (случайный UUID, создаётся один раз при первом обращении и лежит
/// в SharedPreferences): повторный вызов с тем же `install_id` возвращает
/// существующую подписку. Защиту от повторных пробных периодов на одном
/// устройстве ведёт по `hw_id` (хеш Android ID / machine GUID Windows).
///
/// Поле `device_id` оставлено только для совместимости со старым сервером:
/// на Android это sha256 от `Build.ID`, одинаковый у всех телефонов одной
/// прошивки, поэтому опираться на него одного нельзя. Старый сервер лишние
/// поля игнорирует.
///
/// URL стабильный: при переходе trial → paid ссылка НЕ меняется.
class TrialService {
  TrialService._();
  static final instance = TrialService._();

  static const _apiBase = 'https://pixellnet.com/api';
  static const _kPrefTrialUrl = 'pixellnet.trial.subscription_url';
  static const _kPrefExpiresAt = 'pixellnet.trial.expires_at';
  static const _kPrefTrialId = 'pixellnet.trial.id';
  static const _kPrefDeviceId = 'pixellnet.device.id_hash';
  static const _kPrefInstallId = 'pixellnet.install_id';

  static const _platformChannel = MethodChannel('com.hiddify.app/platform');

  /// Только для тестов: подмена `hw_id` (на ПК нет `ANDROID_ID`).
  @visibleForTesting
  static Future<String?> Function()? debugHwIdHash;

  /// Случайный UUID v4 этой установки. Создаётся один раз и хранится в
  /// SharedPreferences. Без пакета uuid: 16 байт из Random.secure().
  Future<String> _installId() async {
    final prefs = await SharedPreferences.getInstance();
    final cached = prefs.getString(_kPrefInstallId);
    if (cached != null && cached.isNotEmpty) return cached;

    final rnd = Random.secure();
    final b = List<int>.generate(16, (_) => rnd.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40; // версия 4
    b[8] = (b[8] & 0x3f) | 0x80; // вариант RFC 4122
    String h(int from, int to) => b.sublist(from, to).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    final id = '${h(0, 4)}-${h(4, 6)}-${h(6, 8)}-${h(8, 10)}-${h(10, 16)}';
    await prefs.setString(_kPrefInstallId, id);
    return id;
  }

  /// Номер этой установки — тот же, что уходит в `POST /api/trial`. Нужен и экрану «Продлить доступ»
  /// (`POST /api/prolong`): по нему сервер находит пробный период, если подписки в приложении нет.
  Future<String> installId() => _installId();

  /// Версия приложения (`0.1.106`) — для заявки на продление.
  Future<String> appVersion() => _appVersion();

  /// sha256 от аппаратного идентификатора: Android — Settings.Secure.ANDROID_ID
  /// (через нативный метод `getAndroidId`), Windows — machine GUID (тот же
  /// исходник, что и у `device_id`). null, если получить не удалось: тогда
  /// поле `hw_id` в запрос не кладём.
  Future<String?> _hwIdHash() async {
    final override = debugHwIdHash;
    if (override != null) return override();
    try {
      String? raw;
      if (Platform.isAndroid) {
        raw = await _platformChannel.invokeMethod<String>('getAndroidId').timeout(const Duration(seconds: 3));
      } else if (Platform.isWindows) {
        raw = (await DeviceInfoPlugin().windowsInfo).deviceId;
      }
      if (raw == null || raw.trim().isEmpty) return null;
      return sha256.convert(utf8.encode(raw)).toString();
    } catch (e) {
      if (kDebugMode) debugPrint('[TrialService] hw_id unavailable: $e');
      return null;
    }
  }

  Future<String> _deviceModel() async {
    try {
      if (Platform.isAndroid) {
        final model = (await DeviceInfoPlugin().androidInfo).model;
        if (model.trim().isNotEmpty) return model;
      }
    } catch (_) {}
    return Platform.operatingSystem;
  }

  Future<String> _appVersion() async {
    try {
      return (await PackageInfo.fromPlatform()).version;
    } catch (_) {
      return '';
    }
  }

  /// Прежний `hw_id` (хеш `ANDROID_ID` старого пакета), перенесённый от моста (T-027, шаг 4). Служебное значение:
  /// нужно серверу, чтобы связать новый `hw_id` с прежней записью, и не стирается, пока сервер не подтвердит связь.
  /// Имя поля для сервера — `legacy_hw_id` (предварительное: серверная часть А2.6 уточнит).
  Future<String?> _legacyHwId() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getString(MigrationKeys.legacyHwId);
    return v == null || v.isEmpty ? null : v;
  }

  /// Адрес подписки перенесённого профиля (`sub_token` для сервера); `null` — переноса не было или связь уже учтена.
  Future<String?> _linkSubUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getString(MigrationKeys.linkSubUrl);
    return v == null || v.isEmpty ? null : v;
  }

  /// Сервер ответил 200 — служебные значения переноса больше не нужны (договор переноса §3.2, сервер: T-027_shag-5-server
  /// §4 п. 3): прежний `hw_id` и адрес подписки для `sub_token` стираются, связь считается учтённой.
  Future<void> _dropLegacyHwId() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey(MigrationKeys.legacyHwId)) await prefs.remove(MigrationKeys.legacyHwId);
    if (prefs.containsKey(MigrationKeys.linkSubUrl)) {
      await prefs.remove(MigrationKeys.linkSubUrl);
      await prefs.setBool(MigrationKeys.linkDone, true);
    }
  }

  /// T-027, шаг 4: после переноса ключа от моста (в приложении есть профиль) — ровно один запрос `POST /api/trial/link`:
  /// сервер связывает новый `hw_id` с прежней записью по `install_id` из моста и/или `legacy_hw_id`. Ничего не создаёт,
  /// подписку не отдаёт. `POST /api/trial` в этом случае НЕ вызывается (его зовёт автоматический пробный, только когда
  /// профиля нет). `true` — получен ответ 200 (`found:false` тоже нормально: давняя запись без `hw_id`); тогда прежний
  /// `hw_id` стирается. Любой сбой — `false` без исключения: человеку на экране ничего не показываем, повтор — позже.
  /// В журнал — только числа и слова-коды, без идентификаторов.
  ///
  /// [subUrl] — адрес подписки перенесённого профиля; уходит как `sub_token` (сервер сам выделит токен): третий путь
  /// поиска давних записей без `hw_id`. Это секрет человека: ни в журнал, ни в события, ни в отчёты о сбоях он не пишется.
  Future<bool> linkMigratedDevice({String? subUrl}) async {
    try {
      final hwId = await _hwIdHash();
      if (hwId == null) {
        DiagnosticsService.instance.event('trial.link_skipped', {'reason': 'no_hw_id'});
        return false;
      }
      final legacyHwId = await _legacyHwId();
      final resp = await guardedPost(
            Uri.parse('$_apiBase/trial/link'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'install_id': await _installId(),
              'hw_id': hwId,
              if (legacyHwId != null) 'legacy_hw_id': legacyHwId,
              if (subUrl != null && subUrl.isNotEmpty) 'sub_token': subUrl,
            }),
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        DiagnosticsService.instance.event('trial.link_failed', {'status': resp.statusCode});
        return false;
      }
      var found = false;
      try {
        final data = jsonDecode(resp.body);
        found = data is Map && data['found'] == true;
      } catch (_) {}
      await _dropLegacyHwId();
      DiagnosticsService.instance.event('trial.link', {'found': found});
      return true;
    } catch (e) {
      DiagnosticsService.instance.event('trial.link_failed', {'error': e.runtimeType.toString()});
      return false;
    }
  }

  /// Поля, которые идут в тело `POST /api/trial` вместе с `device_id`.
  Future<Map<String, dynamic>> _identityFields() async {
    final hwId = await _hwIdHash();
    final legacyHwId = await _legacyHwId();
    final subToken = await _linkSubUrl();
    return {
      'install_id': await _installId(),
      if (hwId != null) 'hw_id': hwId,
      if (legacyHwId != null) 'legacy_hw_id': legacyHwId,
      if (subToken != null) 'sub_token': subToken,
      'os': Platform.operatingSystem, // android | windows | ios | ...
      'app_version': await _appVersion(),
      'device_model': await _deviceModel(),
    };
  }

  /// SHA-256 от стабильного device id (Android ID / Windows machine GUID).
  /// Хранится в SharedPreferences после первой генерации — чтобы фактори-ресет
  /// или переустановка НЕ приводили к сбросу trial (в пределах одного OS install).
  Future<String> _deviceIdHash() async {
    final prefs = await SharedPreferences.getInstance();
    final cached = prefs.getString(_kPrefDeviceId);
    if (cached != null && cached.isNotEmpty) return cached;

    String raw;
    try {
      final plugin = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        raw = (await plugin.androidInfo).id;
      } else if (Platform.isIOS) {
        raw = (await plugin.iosInfo).identifierForVendor ?? '';
      } else if (Platform.isWindows) {
        raw = (await plugin.windowsInfo).deviceId;
      } else if (Platform.isMacOS) {
        raw = (await plugin.macOsInfo).systemGUID ?? '';
      } else if (Platform.isLinux) {
        raw = (await plugin.linuxInfo).machineId ?? '';
      } else {
        raw = 'unknown_${DateTime.now().millisecondsSinceEpoch}';
      }
    } catch (e) {
      raw = 'fallback_${DateTime.now().millisecondsSinceEpoch}';
    }
    if (raw.isEmpty) {
      raw = 'empty_${DateTime.now().millisecondsSinceEpoch}';
    }
    final hash = sha256.convert(utf8.encode(raw)).toString();
    await prefs.setString(_kPrefDeviceId, hash);
    return hash;
  }

  /// Локальный кеш активного trial. null если ещё не был получен.
  Future<TrialInfo?> loadCached() async {
    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString(_kPrefTrialUrl);
    final exp = prefs.getString(_kPrefExpiresAt);
    final id = prefs.getString(_kPrefTrialId);
    if (url == null || exp == null) return null;
    return TrialInfo(
      subscriptionUrl: url,
      expiresAt: DateTime.tryParse(exp) ?? DateTime.now().add(const Duration(days: 7)),
      trialId: id ?? '',
    );
  }

  /// Основной вызов: получает (или создаёт) trial-подписку.
  /// Идемпотентен — можно вызывать многократно.
  Future<TrialInfo> obtainTrial() async {
    final deviceId = await _deviceIdHash();
    DiagnosticsService.instance.event('trial.request', {'device_id': deviceId.substring(0, 8)});

    final resp = await guardedPost(
          Uri.parse('$_apiBase/trial'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'device_id': deviceId, // старый сервер: только это поле
            ...await _identityFields(),
          }),
        )
        .timeout(const Duration(seconds: 15));

    if (resp.statusCode != 200) {
      DiagnosticsService.instance.event('trial.error', {'status': resp.statusCode});
      // 410 Gone = trial уже был использован на этом устройстве (antifraud).
      // Не показываем «Повторить» — переключаемся на TrialExpiredPage.
      if (resp.statusCode == 410) {
        // Persist флаг чтобы при следующем запуске сразу показать TrialExpiredPage
        // без лишнего запроса к серверу (экономит трафик + быстрый UX).
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool('pixellnet.trial.expired', true);
        throw const TrialException(
          'trial already used on this device',
          isExpired: true,
        );
      }
      throw TrialException('server returned ${resp.statusCode}', kind: TrialFailure.server, detail: '${resp.statusCode}');
    }

    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    await _dropLegacyHwId(); // сервер ответил 200 на запрос с legacy_hw_id — связь он учёл
    final url = data['sub_url'] as String?;
    final expires = data['expires_at'] as String?;
    final tid = data['trial_id']?.toString() ?? '';
    if (url == null || expires == null) {
      throw const TrialException('empty server response', kind: TrialFailure.emptyResponse);
    }

    final info = TrialInfo(
      subscriptionUrl: url,
      expiresAt: DateTime.parse(expires),
      trialId: tid,
    );

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPrefTrialUrl, info.subscriptionUrl);
    await prefs.setString(_kPrefExpiresAt, info.expiresAt.toIso8601String());
    await prefs.setString(_kPrefTrialId, info.trialId);

    DiagnosticsService.instance.event('trial.obtained', {
      'days_left': info.daysLeft,
      'trial_id': info.trialId,
    });
    return info;
  }

  /// Проверить статус существующего trial на сервере (для баннера).
  Future<TrialStatus?> checkStatus() async {
    try {
      final deviceId = await _deviceIdHash();
      final installId = await _installId();
      final resp = await guardedGet(Uri.parse('$_apiBase/trial/status?device_id=$deviceId&install_id=$installId'))
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) return null;
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      return TrialStatus(
        active: data['active'] as bool? ?? false,
        daysLeft: (data['days_left'] as num?)?.toInt() ?? 0,
        expiresAt: DateTime.tryParse(data['expires_at'] as String? ?? ''),
      );
    } catch (e) {
      if (kDebugMode) debugPrint('[TrialService] checkStatus error: $e');
      return null;
    }
  }
}

/// Сервис пробного периода. Подменяется в тестах (порядок запуска проверяется без сети).
final trialServiceProvider = Provider<TrialService>((ref) => TrialService.instance);

class TrialInfo {
  const TrialInfo({
    required this.subscriptionUrl,
    required this.expiresAt,
    required this.trialId,
  });

  final String subscriptionUrl;
  final DateTime expiresAt;
  final String trialId;

  int get daysLeft {
    final diff = expiresAt.difference(DateTime.now()).inHours;
    return (diff / 24).ceil().clamp(0, 999);
  }

  bool get isExpired => DateTime.now().isAfter(expiresAt);
}

class TrialStatus {
  const TrialStatus({required this.active, required this.daysLeft, this.expiresAt});
  final bool active;
  final int daysLeft;
  final DateTime? expiresAt;
}

/// Причина сбоя пробного периода: по ней экран выбирает текст на языке приложения.
enum TrialFailure { server, emptyResponse, importFailed }

class TrialException implements Exception {
  const TrialException(this.message, {this.isExpired = false, this.kind, this.detail});

  /// Служебное сообщение для журнала; людям не показывается (для них — текст по `kind`).
  final String message;
  final TrialFailure? kind;

  /// Код ответа сервера или текст ошибки — подставляется в текст для людей.
  final String? detail;
  /// true когда сервер вернул 410 Gone — trial уже использован на этом устройстве.
  /// UI должен показать TrialExpiredPage вместо generic error.
  final bool isExpired;
  @override
  String toString() => message;
}
