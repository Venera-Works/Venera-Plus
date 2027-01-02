import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart';

void main() {
  group('BangumiApi', () {
    test('镜像用 HTTP 200 返回 504 网页时报告可重试的网关超时', () async {
      final adapter = _RawAdapter();
      adapter.response.complete(
        ResponseBody.fromString(
          '<!doctype html>\n<html><head><title>504 Gateway Timeout · mirrox</title></head></html>',
          200,
          headers: {
            Headers.contentTypeHeader: ['text/html; charset=utf-8'],
          },
        ),
      );
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      await expectLater(
        api.searchSubjects('女儿的朋友'),
        throwsA(
          isA<BangumiApiException>()
              .having((error) => error.statusCode, 'statusCode', 504)
              .having((error) => error.isRetryable, 'isRetryable', isTrue)
              .having((error) => error.message, 'message', contains('504')),
        ),
      );
    });

    test(
      '条目请求迟迟没有响应头时超时并取消底层请求',
      () => fakeAsync((clock) {
        final adapter = _RawAdapter();
        final api = BangumiApi(token: 'token', dio: dioWith(adapter));
        Object? failure;
        api
            .getSubject(283966)
            .then<void>(
              (_) => fail('悬挂的请求不应成功'),
              onError: (Object error) => failure = error,
            );
        clock.elapse(const Duration(seconds: 14));
        expect(adapter.started, isTrue);
        expect(failure, isNull);
        clock.elapse(const Duration(seconds: 1));
        expect(adapter.cancelled, isTrue);
        expect(
          failure,
          isA<BangumiApiException>()
              .having((error) => error.isRetryable, 'isRetryable', isTrue)
              .having(
                (error) => error.message,
                'message',
                contains('timed out'),
              ),
        );
        adapter.response.complete(ResponseBody.fromString('{}', 200));
        clock.elapse(Duration.zero);
      }),
    );

    test(
      'uses independent mirror API addresses and proxy path prefixes',
      () async {
        final adapter = QueueAdapter.json([
          (200, {'id': 42, 'name': 'Manga'}),
          (204, null),
        ]);
        final api = BangumiApi(
          token: 'secret-token',
          server: const BangumiServer(
            name: 'Custom',
            apiUrl: 'https://bgmapi.example.com/proxy',
          ),
          dio: dioWith(adapter),
        );
        await api.getSubject(42);
        await api.patchCollection(42, {'ep_status': 2});
        expect(
          adapter.requests[0].uri.toString(),
          'https://bgmapi.example.com/proxy/v0/subjects/42',
        );
        expect(
          adapter.requests[1].uri.toString(),
          'https://bgmapi.example.com/proxy/v0/users/-/collections/42',
        );
        expect(adapter.requests[1].method, 'PATCH');
        expect(
          adapter.requests[1].headers['Authorization'],
          'Bearer secret-token',
        );
      },
    );

    test(
      'searches manga subjects with the required authenticated request',
      () async {
        final adapter = QueueAdapter.json([
          (
            200,
            {
              'data': [
                {'id': 1, 'name': 'Manga', 'name_cn': '漫画', 'platform': '漫画'},
                {'id': 2, 'name': 'Unknown platform'},
                {'id': 3, 'name': 'Anime', 'platform': '动画'},
              ],
            },
          ),
        ]);
        final api = BangumiApi(token: 'secret-token', dio: dioWith(adapter));

        final subjects = await api.searchSubjects('keyword');

        expect(subjects.map((subject) => subject.id), [1, 2]);
        expect(subjects.first.title, '漫画');
        final request = adapter.requests.single;
        expect(request.method, 'POST');
        expect(request.path, '/v0/search/subjects');
        expect(request.queryParameters, {'limit': 20});
        expect(request.data, {
          'keyword': 'keyword',
          'sort': 'match',
          'filter': {
            'type': [1],
          },
        });
        expect(request.headers['Authorization'], 'Bearer secret-token');
        expect(request.headers['Accept'], 'application/json');
        expect(request.extra['maskHeadersInLog'], ['Authorization']);
        expect(request.validateStatus(500), isTrue);
      },
    );

    test(
      'filters magazine platforms by default and permits them when opted in',
      () async {
        final adapter = QueueAdapter.json([
          (
            200,
            {
              'data': [
                {'id': 1, 'name': 'Manga', 'platform': '漫画'},
                {'id': 2, 'name': 'Magazine Simplified', 'platform': '杂志'},
                {'id': 3, 'name': 'Magazine Traditional', 'platform': '雜誌'},
                {'id': 4, 'name': 'Magazine Japanese', 'platform': '雑誌'},
                {'id': 5, 'name': 'Novel', 'platform': '小说'},
                {'id': 6, 'name': 'Artbook', 'platform': '画集'},
                {'id': 7, 'name': 'Anime', 'platform': '动画'},
                {'id': 8, 'name': 'Unknown Platform', 'platform': null},
              ],
            },
          ),
          (
            200,
            {
              'data': [
                {'id': 1, 'name': 'Manga', 'platform': '漫画'},
                {'id': 2, 'name': 'Magazine Simplified', 'platform': '杂志'},
                {'id': 3, 'name': 'Magazine Traditional', 'platform': '雜誌'},
                {'id': 4, 'name': 'Magazine Japanese', 'platform': '雑誌'},
                {'id': 5, 'name': 'Novel', 'platform': '小说'},
                {'id': 6, 'name': 'Artbook', 'platform': '画集'},
                {'id': 7, 'name': 'Anime', 'platform': '动画'},
                {'id': 8, 'name': 'Unknown Platform', 'platform': null},
              ],
            },
          ),
        ]);
        final api = BangumiApi(token: 'secret-token', dio: dioWith(adapter));

        // Default: includeMagazines = false preserves manga and null platforms only
        final defaultResults = await api.searchSubjects('comic');
        expect(defaultResults.map((s) => s.id), [1, 8]);

        // Opt-in: includeMagazines = true additionally permits magazine platforms,
        // but still excludes novels (5), artbooks (6), and anime (7).
        final magazineResults = await api.searchSubjects(
          'comic',
          includeMagazines: true,
        );
        expect(magazineResults.map((s) => s.id), [1, 2, 3, 4, 8]);

        // Verify both requests kept the canonical request body without guessed filters
        for (final req in adapter.requests) {
          expect(req.data, {
            'keyword': 'comic',
            'sort': 'match',
            'filter': {
              'type': [1],
            },
          });
        }
      },
    );

    test(
      'skips malformed subjects without dropping valid search results',
      () async {
        final adapter = QueueAdapter.json([
          (
            200,
            {
              'data': [
                {'id': 1, 'name': 'First', 'platform': '漫画'},
                {'id': 'bad', 'name': 1, 'platform': []},
                {'id': 2, 'name': 'Second', 'platform': '漫画'},
              ],
            },
          ),
        ]);
        final api = BangumiApi(token: 'token', dio: dioWith(adapter));

        final subjects = await api.searchSubjects('keyword');

        expect(subjects.map((subject) => subject.id), [1, 2]);
      },
    );

    test('maps the current user', () async {
      final adapter = QueueAdapter.json([
        (200, {'username': 'alice', 'nickname': 'Alice'}),
      ]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      final user = await api.currentUser();

      expect(user.username, 'alice');
      expect(user.nickname, 'Alice');
      expect(adapter.requests.single.path, '/v0/me');
      expect(adapter.requests.single.method, 'GET');
    });

    test('wraps an invalid current user schema in an API exception', () async {
      final adapter = QueueAdapter.json([(200, [])]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      await expectLater(api.currentUser(), throwsA(isA<BangumiApiException>()));
    });

    test('returns a default user for an empty 204 response', () async {
      final adapter = QueueAdapter.json([(204, null)]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      final user = await api.currentUser();

      expect(user, const BangumiUser('', ''));
    });

    test('returns no subjects for an empty 205 response', () async {
      final adapter = QueueAdapter.json([(205, null)]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      final subjects = await api.searchSubjects('keyword');

      expect(subjects, isEmpty);
    });

    test('gets a subject by its numeric id', () async {
      final adapter = QueueAdapter.json([
        (200, {'id': 123, 'name': 'Original', 'name_cn': '标题'}),
      ]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      final subject = await api.getSubject(123);

      expect(subject.id, 123);
      expect(subject.title, '标题');
      expect(adapter.requests.single.path, '/v0/subjects/123');
      expect(adapter.requests.single.method, 'GET');
    });

    test('gets credited persons and skips malformed entries', () async {
      final adapter = QueueAdapter.json([
        (
          200,
          [
            {'name': 'Tsukasa Hojo', 'relation': '原作'},
            {'name': 7, 'relation': '出版社'},
            {'name': 'Missing relation'},
          ],
        ),
      ]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      final persons = await api.getSubjectPersons(123);

      expect(persons, [
        const BangumiSubjectPerson(name: 'Tsukasa Hojo', relation: '原作'),
      ]);
      expect(adapter.requests.single.path, '/v0/subjects/123/persons');
      expect(adapter.requests.single.method, 'GET');
    });

    test('wraps an invalid subject schema in an API exception', () async {
      final adapter = QueueAdapter.json([
        (200, {'id': 'bad'}),
      ]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      await expectLater(
        api.getSubject(123),
        throwsA(isA<BangumiApiException>()),
      );
    });

    test('returns a default subject for an empty response', () async {
      final adapter = QueueAdapter.json([(200, '')]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      final subject = await api.getSubject(123);

      expect(subject.id, 0);
    });

    test(
      'returns null for a missing collection and encodes the username',
      () async {
        final adapter = QueueAdapter.json([
          (404, {'title': 'Not Found'}),
        ]);
        final api = BangumiApi(token: 'token', dio: dioWith(adapter));

        final collection = await api.getCollection('a/b c', 9);

        expect(collection, isNull);
        expect(
          adapter.requests.single.path,
          '/v0/users/a%2Fb%20c/collections/9',
        );
      },
    );

    test('returns a default collection for an empty 204 response', () async {
      final adapter = QueueAdapter.json([(204, null)]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      final collection = await api.getCollection('alice', 9);

      expect(collection, isNotNull);
      expect(collection!.type, 0);
      expect(collection.rate, 0);
      expect(collection.epStatus, 0);
      expect(collection.volStatus, 0);
    });

    test(
      'throws extracted error text for a non-404 collection failure',
      () async {
        final adapter = QueueAdapter.json([
          (403, {'details': 'Access denied'}),
        ]);
        final api = BangumiApi(token: 'token', dio: dioWith(adapter));

        expect(
          () => api.getCollection('alice', 9),
          throwsA(
            isA<BangumiApiException>()
                .having((error) => error.statusCode, 'statusCode', 403)
                .having((error) => error.message, 'message', 'Access denied'),
          ),
        );
      },
    );

    test('creates and patches collections using the supplied fields', () async {
      final adapter = QueueAdapter.json([(200, {}), (200, {})]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));
      final createFields = {'type': 3, 'rate': 8};
      final patchFields = {'ep_status': 12};

      await api.createCollection(42, createFields);
      await api.patchCollection(42, patchFields);

      expect(adapter.requests[0].method, 'POST');
      expect(adapter.requests[0].path, '/v0/users/-/collections/42');
      expect(adapter.requests[0].data, createFields);
      expect(adapter.requests[1].method, 'PATCH');
      expect(adapter.requests[1].path, '/v0/users/-/collections/42');
      expect(adapter.requests[1].data, patchFields);
    });

    test('accepts an empty 204 collection response', () async {
      final adapter = QueueAdapter.json([(204, null)]);
      final api = BangumiApi(token: 'token', dio: dioWith(adapter));

      await expectLater(api.createCollection(42, {'type': 3}), completes);
    });
  });

  test('classifies retryable API failures', () {
    expect(const BangumiApiException(null, 'network').isRetryable, isTrue);
    expect(const BangumiApiException(408, 'timeout').isRetryable, isTrue);
    expect(const BangumiApiException(429, 'limited').isRetryable, isTrue);
    expect(const BangumiApiException(500, 'server').isRetryable, isTrue);
    expect(const BangumiApiException(400, 'bad request').isRetryable, isFalse);
  });

  test('wraps Dio transport failures as retryable API exceptions', () async {
    final api = BangumiApi(token: 'token', dio: dioWith(_ThrowingAdapter()));

    await expectLater(
      api.currentUser(),
      throwsA(
        isA<BangumiApiException>().having(
          (error) => error.statusCode,
          'statusCode',
          isNull,
        ),
      ),
    );
  });
}

Dio dioWith(HttpClientAdapter adapter) {
  final dio = Dio(BaseOptions(baseUrl: 'https://api.bgm.tv'));
  dio.httpClientAdapter = adapter;
  return dio;
}

class QueueAdapter implements HttpClientAdapter {
  QueueAdapter.json(Iterable<(int, Object?)> responses)
    : _responses = Queue.of(responses);

  final Queue<(int, Object?)> _responses;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final (statusCode, body) = _responses.removeFirst();
    return ResponseBody.fromString(
      body == null ? '' : jsonEncode(body),
      statusCode,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _RawAdapter implements HttpClientAdapter {
  final response = Completer<ResponseBody>();
  bool started = false;
  bool cancelled = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    started = true;
    cancelFuture?.then((_) => cancelled = true);
    return response.future;
  }

  @override
  void close({bool force = false}) {}
}

class _ThrowingAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      throw DioException(requestOptions: options, message: 'Connection failed');

  @override
  void close({bool force = false}) {}
}
