import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/localization/plural_rules.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/connection/data/connection_repository.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/features/profile/data/profile_path_resolver.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// T-027, Б-1, мелочи проверки на POCO (#228): занятый чужой программой передний порт ядра.
/// Раньше «Подключить» показывало окно «Непредвиденный сбой» с текстом «PlatformException(setup_failed, port 17088 is already in use,
/// null, null)». Теперь `ConnectionRepositoryImpl.setup()` превращает этот отказ в `ConnectionFailure.otherAppBusy`, а окно ошибки
/// говорит словами для человека (тексты — `errors.connectivity.otherAppBusy*`, 12 языков).

const _raw = 'PlatformException(setup_failed, port 17088 is already in use, null, null)';

class _FakeCore extends Fake implements HiddifyCoreService {
  _FakeCore(this.answer);
  final Either<String, Unit> answer;
  int calls = 0;

  @override
  TaskEither<String, Unit> setup() {
    calls++;
    return TaskEither.fromEither(answer);
  }
}

class _FakeConfigOptions extends Fake implements ConfigOptionRepository {}

class _FakeResolver extends Fake implements ProfilePathResolver {}

ConnectionRepositoryImpl _repo(HiddifyCoreService core) {
  final container = ProviderContainer();
  addTearDown(container.dispose);
  return container.read(
    Provider(
      (ref) => ConnectionRepositoryImpl(
        ref: ref,
        directories: (baseDir: Directory('.'), workingDir: Directory('.'), tempDir: Directory('.')),
        singbox: core,
        configOptionRepository: _FakeConfigOptions(),
        profilePathResolver: _FakeResolver(),
      ),
    ),
  );
}

void main() {
  group('setup() ядра отказал: что увидит человек', () {
    test('порт занят чужим: otherAppBusy, а не «Непредвиденный сбой» с текстом исключения', () async {
      final repo = _repo(_FakeCore(left(_raw)));

      final result = await repo.setup().run();

      expect(result.isLeft(), isTrue);
      result.match((l) => expect(l, isA<OtherAppBusy>()), (_) => fail('ожидали отказ'));
    });

    test('окно ошибки: заголовок и текст на языке приложения, без «PlatformException», номера порта и «порт»', () async {
      final repo = _repo(_FakeCore(left(_raw)));
      final failure = (await repo.setup().run()).getLeft().toNullable()!;

      for (final locale in AppLocale.values) {
        final t = await locale.buildTranslations();
        final shown = failure.present(t);
        final text = '${shown.type} ${shown.message}';
        expect(shown.message, isNotEmpty, reason: locale.languageTag);
        expect(text.contains('PlatformException'), isFalse, reason: locale.languageTag);
        expect(text.contains('17088'), isFalse, reason: locale.languageTag);
        expect(text.contains('setup_failed'), isFalse, reason: locale.languageTag);
      }
      final ru = await AppLocale.ru.buildTranslations();
      expect(failure.present(ru).type, 'Связь не запускается');
      expect(failure.present(ru).message, contains('Закройте его или перезагрузите устройство'));
      final en = await AppLocale.en.buildTranslations();
      expect(failure.present(en).message, contains('Close it or restart the device'));
    });

    test('любой другой отказ — как раньше: «Непредвиденный сбой» с текстом отказа', () async {
      final repo = _repo(_FakeCore(left('PlatformException(setup_failed, grpc secret unavailable, null, null)')));

      final result = await repo.setup().run();

      result.match((l) {
        expect(l, isA<UnexpectedConnectionFailure>());
        expect((l as UnexpectedConnectionFailure).error, contains('grpc secret unavailable'));
      }, (_) => fail('ожидали отказ'));
    });

    test('setup() ядра прошёл — всё как раньше', () async {
      final core = _FakeCore(right(unit));
      final repo = _repo(core);

      expect((await repo.setup().run()).isRight(), isTrue);
      expect((await repo.setup().run()).isRight(), isTrue);
      expect(core.calls, 1, reason: 'после успеха второй раз ядро не просят');
    });

    test('отказ повторяется: репозиторий каждый раз просит ядро заново (успеха не было — запоминать нечего)', () async {
      final core = _FakeCore(left(_raw));
      final repo = _repo(core);

      await repo.setup().run();
      await repo.setup().run();

      expect(core.calls, 2);
    });
  });
}
