import 'dart:async';

import 'package:flutter/services.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello_service.pbgrpc.dart';

// T-027, Б-1, шаг 2 — пароль внутреннего входа ядра (gRPC на 127.0.0.1) на Android, сторона окна.
//
// Ядро Android (hiddify-core-pixellnet.patch, v2/grpcguard) в режимах 3 и 4 отвечает на каждый вызов — и обычный, и потоковый,
// на обоих портах — только с паролем в заголовке `x-hiddify-secret`. Пароль создаёт и хранит Kotlin (bg/GrpcSecret.kt, он нужен
// и службе, которую система поднимает без окна); здесь окно его только получает и вешает на каждый вызов.
//
// Каналы к ядру на мобильных системах создаются ТОЛЬКО здесь (`CoreClients.create`): клиент без `options` получил бы
// Unauthenticated на каждый вызов, поэтому второго места создания нет (проверяет test/hiddifycore/core_auth_test.dart).
// Windows (core_interface_desktop.dart) этим не пользуется — решение владельца: настольная версия — 0.1.108.
//
// Значение пароля НИГДЕ не пишем в журнал и не кладём в тексты ошибок.

/// Заголовок, в котором ядро ждёт пароль. Совпадает с Kotlin `GrpcSecretNames.HEADER` и Go `grpcguard.SecretHeader`.
const coreSecretHeader = 'x-hiddify-secret';

/// Метод канала `com.hiddify.app/method`, которым окно получает пароль. Совпадает с Kotlin `GrpcSecretNames.METHOD`.
const coreSecretMethod = 'get_grpc_secret';

/// Пароль — 32 случайных байта шестнадцатеричной записью (64 знака, `0-9a-f`). Короче ядро не примет (ему достаточно 32 знаков).
const coreSecretLength = 64;

/// Параметры вызова, которые добавляют пароль. Подмешиваются к каждому вызову клиента (`Client.options`); вызовы со своими
/// `CallOptions(timeout: …)` заголовок сохраняют: grpc `CallOptions.mergedWith` склеивает заголовки, а не заменяет их.
/// `null` — без пароля (iOS: там другое ядро и другой вход).
CallOptions? coreAuthOptions(String? secret) =>
    secret == null ? null : CallOptions(metadata: {coreSecretHeader: secret});

/// Три клиента ядра, у каждого пароль.
class CoreClients {
  const CoreClients._({required this.hello, required this.fg, required this.bg, required List<ClientChannel> channels})
    : _channels = channels;

  /// «Ядро уже поднято?» (порт переднего плана).
  final HelloClient hello;

  /// Передний план: разбор профилей, настройки, журнал.
  final CoreClient fg;

  /// Фон: запуск, статус, каналы, остановка.
  final CoreClient bg;

  final List<ClientChannel> _channels;

  /// Закрывает все три канала. Приложение его не зовёт (каналы живут, пока жив процесс, как и раньше); нужен тестам.
  Future<void> shutdown() => Future.wait(_channels.map((c) => c.shutdown()));

  /// Единственное место, где мобильное приложение создаёт каналы к ядру.
  static CoreClients create({
    required String? secret,
    required int front,
    required int back,
    required ChannelCredentials credentials,
  }) {
    final options = coreAuthOptions(secret);
    final channels = <ClientChannel>[];
    ClientChannel channel(int port) {
      final c = ClientChannel('127.0.0.1', port: port, options: ChannelOptions(credentials: credentials));
      channels.add(c);
      return c;
    }

    return CoreClients._(
      hello: HelloClient(channel(front), options: options),
      fg: CoreClient(channel(front), options: options),
      bg: CoreClient(channel(back), options: options),
      channels: channels,
    );
  }
}

/// Пароль из Kotlin. Один раз за жизнь процесса; неудача не запоминается (повторная попытка спросит снова).
class CoreSecretSource {
  CoreSecretSource(this._channel);

  final MethodChannel _channel;
  String? _secret;
  Future<String>? _pending;

  /// Пароль. Нет пароля или он короче 64 знаков — `StateError` без значения. Ошибку канала (`PlatformException`) не прячем:
  /// выше (`HiddifyCoreService.setup`) она станет понятным отказом запуска, повторов в цикле нет.
  Future<String> get() {
    final known = _secret;
    if (known != null) return Future.value(known);
    return _pending ??= _fetch().whenComplete(() => _pending = null);
  }

  Future<String> _fetch() async {
    final value = await _channel.invokeMethod<String>(coreSecretMethod);
    if (value == null || value.length < coreSecretLength) {
      throw StateError('grpc secret unavailable');
    }
    return _secret = value;
  }
}
