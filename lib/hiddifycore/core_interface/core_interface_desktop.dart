import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/gen/hiddify_core_generated_bindings.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface.dart';
import 'package:hiddify/hiddifycore/core_interface/mtls_channel_cred.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hello/hello_service.pbgrpc.dart';
import 'package:hiddify/utils/custom_loggers.dart';

import 'package:loggy/loggy.dart';

import 'package:path/path.dart' as p;

final _logger = Loggy('HiddifyCoreFFI');
typedef StopFunc = Pointer<Utf8> Function();
typedef StopFuncDart = Pointer<Utf8> Function();

class CoreInterfaceDesktop extends CoreInterface with InfraLogger {
  /// [port], [nativeSetup] — только для тестов (test/hiddifycore/core_desktop_channel_test.dart): свой порт и подмена вызова DLL.
  CoreInterfaceDesktop({
    this.port = 17078,
    @visibleForTesting String Function(Directories directories, bool debug)? nativeSetup,
    @visibleForTesting ChannelOptions options = channelOptions,
  }) : _nativeSetup = nativeSetup,
       _options = options;

  /// Настройки канала к ядру. `connectionTimeout` (по умолчанию 50 мин) отодвинут: grpc 4.3.1 по его истечении открывает новое
  /// соединение, а позднее закрытие старого сокета (на нём ещё идут потоки) «бросает» уже новое открытым — соединения снова копятся.
  /// Связь внутри одного процесса, обновлять её незачем.
  static const channelOptions = ChannelOptions(
    credentials: ChannelCredentials.insecure(),
    connectionTimeout: Duration(days: 365),
  );
  final ChannelOptions _options;

  final String Function(Directories directories, bool debug)? _nativeSetup;

  static final HiddifyCoreNativeLibrary _box = _gen();

  static HiddifyCoreNativeLibrary _gen() {
    String fullPath = "";
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      fullPath = "hiddify-core";
    }
    if (Platform.isWindows) {
      fullPath = p.join(fullPath, "hiddify-core.dll");
    } else if (Platform.isMacOS) {
      fullPath = p.join(fullPath, "hiddify-core.dylib");
    } else {
      fullPath = p.join(fullPath, "hiddify-core.so");
    }

    _logger.debug('hiddify-core native libs path: "$fullPath"');
    final lib = DynamicLibrary.open(fullPath);
    // final stopFunc = lib.lookup<NativeFunction<StopFunc>>('stop').asFunction<StopFunc>();
    // final errPtr2 = stopFunc();
    // final err = errPtr2.cast<Utf8>().toDartString();

    return HiddifyCoreNativeLibrary(lib);
  }

  Future<bool> isMusl() async {
    try {
      final result = await Process.run('ldd', ['--version']);
      return result.stdout.toString().toLowerCase().contains('musl');
    } catch (_) {
      return false;
    }
  }

  final int port;

  /// T-040: один канал на всё время работы приложения. `setup()` зовётся на каждый возврат фокуса окна, а раньше каждый раз создавал два
  /// новых `ClientChannel` и старые не закрывал — соединения к ядру копились (29 за 10 ч). Канал gRPC сам переподключается, если соединение
  /// оборвалось (сон, перезапуск сервера ядра), поэтому не пересоздаётся и не закрывается: на нём живут потоки статистики и каналов.
  late final ClientChannel _channel = ClientChannel('127.0.0.1', port: port, options: _options);
  late final CoreClient _client = CoreClient(_channel);
  static String generateRandomPassword(int length) {
    const characters = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final random = Random();
    return List.generate(length, (_) => characters[random.nextInt(characters.length)]).join();
  }

  static final String secret = generateRandomPassword(100);

  @override
  Future<String> setup(Directories directories, bool debug, int mode) async {
    // Generate a random password for the grpc service
    // final errPtr2 = _box.stop();
    // final err = errPtr2.cast<Utf8>().toDartString();
    // throw Exception('stop: $err');
    final helloClient = HelloClient(_channel);

    try {
      await helloClient.sayHello(HelloRequest(name: "test"));
      loggy.info("core is already started!");
    } catch (e) {
      //core is not started yet

      final err = (_nativeSetup ?? _setupNative)(directories, debug);

      if (err.isNotEmpty) {
        return err;
      }
      final res = await helloClient.sayHello(HelloRequest(name: "test"));
      loggy.info(res.toString());
    }
    bgClient = fgClient = _client;

    return "";
  }

  String _setupNative(Directories directories, bool debug) {
    final errPtr = _box.setup(
      directories.baseDir.path.toNativeUtf8().cast(),
      directories.workingDir.path.toNativeUtf8().cast(),
      directories.tempDir.path.toNativeUtf8().cast(),
      SetupMode.GRPC_NORMAL_INSECURE.value,
      "127.0.0.1:$port".toNativeUtf8().cast(),
      secret.toNativeUtf8().cast(),
      0,
      debug ? 1 : 0,
    );
    return errPtr.cast<Utf8>().toDartString();
  }

  @override
  Future<bool> restart(String path, String name) async {
    return false;
  }

  @override
  Future<bool> stop() async {
    return false;
  }
}
