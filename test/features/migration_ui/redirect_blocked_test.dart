// T-027, шаг 4, R-6 (ревью безопасности): между пробным запросом и загрузкой ответ сервера мог измениться. Если сам загрузчик
// отказался идти за перенаправлением на чужой адрес, `RepoMigrationProfiles.addRemote` отвечает «заблокировано» (ссылка
// из очереди уходит и считается), а не «не вышло» (ссылка сидела бы в очереди и пробовалась снова и снова).
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/http_client/redirect_rules.dart';
import 'package:hiddify/features/migration/migration_importer.dart';
import 'package:hiddify/features/migration/migration_providers.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/data/profile_repository.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _url = 'https://pixellnet.com/sub/SECRETTOKEN0123456789';

class _Repo implements ProfileRepository {
  _Repo(this.reply);

  final Either<ProfileFailure, Unit> reply;
  final List<String> urls = [];

  @override
  TaskEither<ProfileFailure, Unit> upsertRemote(String url, {UserOverride? userOverride, CancelToken? cancelToken}) {
    urls.add(url);
    return TaskEither.fromEither(reply);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

Future<AddRemoteResult> _add(
  _Repo repo, {
  Future<({int status, String? location})> Function(Uri)? probe,
}) {
  final adapter = Provider<RepoMigrationProfiles>(
    (ref) => RepoMigrationProfiles(ref, probe: probe ?? (_) async => (status: 200, location: null)),
  );
  final c = ProviderContainer(overrides: [profileRepositoryProvider.overrideWith((ref) async => repo)]);
  addTearDown(c.dispose);
  return c.read(adapter).addRemote(_url, timeout: const Duration(seconds: 5));
}

void main() {
  const blocked = RedirectBlockedException(RedirectBlockReason.foreignHost, hop: 1, status: 302);

  test('загрузчик отказал на чужой адрес — «заблокировано» (ссылка из очереди убирается и считается)', () async {
    final repo = _Repo(left(const ProfileFailure.unexpected(blocked)));
    expect(await _add(repo), AddRemoteResult.blocked);
    expect(repo.urls, [_url], reason: 'загрузка была начата — проба пропустила');
  });

  test('любая другая ошибка загрузки — «не вышло» (ссылка остаётся в очереди, повтор позже)', () async {
    for (final failure in <ProfileFailure>[
      const ProfileFailure.unexpected(),
      ProfileFailure.unexpected(Exception('сеть')),
      ProfileFailure.unexpected(DioException(requestOptions: RequestOptions(path: _url), type: DioExceptionType.connectionTimeout)),
      const ProfileFailure.invalidUrl('x'),
      const ProfileFailure.invalidConfig('x'),
      const ProfileFailure.cancelByUser('x'),
      const ProfileFailure.notFound(),
    ]) {
      expect(await _add(_Repo(left(failure))), AddRemoteResult.failed, reason: '$failure');
    }
  });

  test('успех — «сохранено»', () async {
    expect(await _add(_Repo(right(unit))), AddRemoteResult.stored);
  });

  test('проба видит перенаправление на чужой адрес — «заблокировано» без загрузки (как раньше)', () async {
    final repo = _Repo(right(unit));
    final result = await _add(repo, probe: (_) async => (status: 302, location: 'https://evil.example.org/x'));
    expect(result, AddRemoteResult.blocked);
    expect(repo.urls, isEmpty, reason: 'на загрузку ссылка не пошла');
  });

  test('isRedirectBlocked: только «неожиданная ошибка с RedirectBlockedException внутри»', () {
    expect(RepoMigrationProfiles.isRedirectBlocked(const ProfileFailure.unexpected(blocked)), isTrue);
    expect(RepoMigrationProfiles.isRedirectBlocked(const ProfileFailure.unexpected()), isFalse);
    expect(RepoMigrationProfiles.isRedirectBlocked(ProfileFailure.unexpected(Exception('x'))), isFalse);
    expect(RepoMigrationProfiles.isRedirectBlocked(const ProfileFailure.invalidUrl()), isFalse);
    expect(RepoMigrationProfiles.isRedirectBlocked(blocked), isFalse, reason: 'не обёрнуто в ошибку профиля — не наш случай');
    expect(RepoMigrationProfiles.isRedirectBlocked(null), isFalse);
  });
}
