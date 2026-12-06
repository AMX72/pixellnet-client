// T-027, шаг 4 — подставные мост, профили и раздельное подключение для тестов переноса ключа.
import 'dart:async';
import 'dart:convert';

import 'package:hiddify/features/migration/migration_bundle.dart';
import 'package:hiddify/features/migration/migration_importer.dart';

const bridgePkg = 'com.pixellnet.vpn';
const ownPkg = 'com.pxllnet.app';
const installIdValue = '3f2b8a52-6c1d-4e0f-9a77-5b1d2c3e4f60';
const legacyHwValue = '4d853cd5e7d688e75b3dca9abc2fa52ac8bafb750b6d4dc01b78e2e7bb335f8f';
const subA = 'https://pixellnet.com/sub/AbCdEf0123456789';
const subB = 'https://download.pixellnet.com/sub/Zz9988';
const trialOwn = 'https://pixellnet.com/sub/OWN-AUTO-TRIAL';
const userKey = 'https://pixellnet.com/sub/USER-TYPED-KEY';
const evil = 'https://evil.example.org/sub/steal';

/// Пакет передачи как JSON-строка (то, что отдаёт мост). Лишнее можно переопределить.
String bundleJson({
  List<Map<String, Object?>>? profiles,
  Object? identity = const {'install_id': installIdValue, 'hw_id': legacyHwValue},
  Map<String, Object?>? prefs,
  Object? perApp,
  Map<String, Object?>? skipped,
  String package = bridgePkg,
  Object? schema = 1,
}) => jsonEncode({
  'schema': schema,
  'bridge': {'package': package, 'version': '0.1.106'},
  'profiles': profiles ?? [
    {'name': 'PIXELLNET', 'url': subA, 'active': true},
  ],
  'identity': identity,
  'prefs': ?prefs,
  'per_app': ?perApp,
  'skipped': ?skipped,
});

Map<String, Object?> okStatus([String state = 'trusted']) => {'ok': true, 'state': state, 'bridge_version': '0.1.106'};
Map<String, Object?> helloOk({bool hasBundle = true, bool migrated = false, int proto = 1, int schema = 1}) => {
  'ok': true,
  'proto': proto,
  'schema': schema,
  'bridge_version': '0.1.106',
  'has_bundle': hasBundle,
  'migrated': migrated,
};
Map<String, Object?> err(String code) => {'ok': false, 'error': code};
Map<String, Object?> bundleOk(String json) => {'ok': true, 'json': json};
Map<String, Object?> ackOk() => {'ok': true, 'migrated': true, 'core_stopped': true};

/// Подставной мост: ответы по очереди для каждого метода; порядок вызовов запоминается. [onAck] — что проверить в момент `ack`.
class FakePeer implements MigrationPeer {
  FakePeer({
    this.statusReply,
    List<Object?>? helloReplies,
    List<Object?>? bundleReplies,
    List<Object?>? ackReplies,
    this.onAck,
    this.onHello,
    this.onStatus,
  }) : helloReplies = helloReplies ?? [helloOk()],
       bundleReplies = bundleReplies ?? [bundleOk(bundleJson())],
       ackReplies = ackReplies ?? [ackOk()];

  Object? statusReply;
  final List<Object?> helloReplies;
  final List<Object?> bundleReplies;
  final List<Object?> ackReplies;
  final void Function()? onAck;
  final Future<void> Function()? onHello;
  final Future<void> Function()? onStatus;
  final List<String> calls = [];
  int? lastAckProfiles;

  Object? _next(List<Object?> l) => l.length > 1 ? l.removeAt(0) : l.first;

  @override
  Future<Object?> status() async {
    calls.add('status');
    await onStatus?.call();
    return statusReply ?? okStatus();
  }

  @override
  Future<Object?> hello() async {
    calls.add('hello');
    await onHello?.call();
    return _next(helloReplies);
  }

  @override
  Future<Object?> getBundle() async {
    calls.add('get_bundle');
    return _next(bundleReplies);
  }

  @override
  Future<Object?> ack({required int importedProfiles, required String newVersion}) async {
    calls.add('ack');
    lastAckProfiles = importedProfiles;
    onAck?.call();
    return _next(ackReplies);
  }
}

/// Хранилище профилей в памяти. Как настоящее: добавленный профиль становится активным; ссылки из [failing] не скачиваются.
class FakeProfiles implements MigrationProfiles {
  FakeProfiles({List<String> existing = const [], String? active, Set<String>? failing, Set<String>? blocked, this.onAdd})
    : failing = failing ?? {},
      blocked = blocked ?? {} {
    for (final u in existing) {
      urls.add(u);
    }
    activeUrl = active;
  }

  final List<String> urls = [];
  String? activeUrl;
  final Set<String> failing;

  /// Ссылки, которые уводят перенаправлением на чужой адрес (R-6).
  final Set<String> blocked;
  final void Function(String url)? onAdd;
  final List<String> added = [];
  final List<String> activated = [];
  final StreamController<int> count = StreamController<int>.broadcast();

  @override
  Future<List<ExistingProfile>> list() async => [for (final u in urls) ExistingProfile(url: u, active: u == activeUrl)];

  @override
  Future<AddRemoteResult> addRemote(String url, {required Duration timeout}) async {
    onAdd?.call(url);
    if (blocked.contains(url)) return AddRemoteResult.blocked;
    if (failing.contains(url)) return AddRemoteResult.failed;
    if (!urls.contains(url)) urls.add(url);
    added.add(url);
    activeUrl = url; // новый профиль забирает «активный»
    count.add(urls.length);
    return AddRemoteResult.stored;
  }

  @override
  Future<void> activate(String url) async {
    if (urls.contains(url)) {
      activeUrl = url;
      activated.add(url);
    }
  }
}

class FakePerApp implements MigrationPerAppWriter {
  final List<MigrationPerApp> applied = [];

  @override
  Future<void> apply(MigrationPerApp perApp) async => applied.add(perApp);
}

/// Все события одной строкой — для проверки «секреты в журнал не попали».
String eventsAsText(List<(String, Map<String, Object?>?)> events) => jsonEncode([
  for (final e in events) {'n': e.$1, 'd': e.$2},
]);

/// Для тестов: как будто мост ответил не словарём.
const garbage = 'not a map';
