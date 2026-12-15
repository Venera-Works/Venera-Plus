import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/network/cache.dart';

void main() {
  group('GET response caching', () {
    late NetworkCacheManager manager;
    final uri = Uri.parse('https://example.invalid/book.json');
    late Dio dio;
    late _OfflineAdapter adapter;

    setUp(() {
      adapter = _OfflineAdapter();
      dio = Dio()..httpClientAdapter = adapter;
      manager = NetworkCacheManager.forTesting(dio);
      dio.interceptors.add(manager);
    });
    tearDown(() {
      dio.close();
      manager.clear();
    });

    test('non-200 JSON reaches the adapter on every request', () async {
      adapter.status = 210;
      for (var attempt = 1; attempt <= 2; attempt++) {
        final response = await dio.getUri(uri);
        expect(response.statusCode, 210);
        expect(response.data, {'status': 210});
        expect(response.headers.value('venera-cache'), isNull);
        expect(manager.getCache(uri), isNull);
        expect(adapter.calls, attempt);
      }
    });

    test('request generation does not mutate caller-owned extra', () async {
      const extra = {'source': 'fixture'};
      final response = await dio.fetch(
        RequestOptions(path: uri.toString(), extra: extra),
      );
      expect(response.statusCode, 200);
      expect(response.requestOptions.extra['source'], 'fixture');
      expect(response.requestOptions.extra, isNot(same(extra)));
    });

    test('a fresh 200 is served from memory with its status', () async {
      final first = await dio.getUri(uri);
      final stored = manager.getCache(uri)!;
      expect(stored.statusCode, 200);
      final second = await dio.getUri(uri);
      expect(second.statusCode, stored.statusCode);
      expect(second.data, first.data);
      expect(second.headers.value('venera-cache'), 'true');
      expect(adapter.calls, 1);
    });

    for (final mode in ['fresh', 'long', 'HEAD']) {
      test('$mode replay uses the status recorded on the entry', () async {
        final age = switch (mode) {
          'long' => const Duration(hours: 4),
          'HEAD' => const Duration(minutes: 5),
          _ => Duration.zero,
        };
        manager.setCache(
          NetworkCache(
            uri: uri,
            requestHeaders: const {},
            responseHeaders: const {
              Headers.contentTypeHeader: [Headers.jsonContentType],
            },
            data: 'fixture',
            time: DateTime.now().subtract(age),
            size: 7,
            statusCode: 203,
          ),
        );
        final response = await dio.getUri(
          uri,
          options: Options(headers: {if (mode == 'long') 'cache-time': 'long'}),
        );
        expect(response.statusCode, 203);
        expect(response.headers.value('venera-cache'), 'true');
        expect(response.data, 'fixture');
        expect(adapter.methods, [if (mode == 'HEAD') 'HEAD']);
      });
    }

    for (final status in [210, 503]) {
      test('POST $status leaves the GET cache intact', () async {
        await dio.getUri(uri);
        final stored = manager.getCache(uri)!;
        adapter.status = status;
        final request = dio.postUri(uri);
        if (status == 503) {
          await expectLater(request, throwsA(isA<DioException>()));
        } else {
          expect((await request).statusCode, status);
        }
        expect(manager.getCache(uri), same(stored));
        expect((await dio.getUri(uri)).statusCode, 200);
        expect(adapter.methods, ['GET', 'POST']);
      });

      test('a late GET $status cannot evict a newer 200', () async {
        final started = Completer<void>();
        final release = Completer<void>();
        adapter.status = status;
        adapter.beforeResponse = () {
          started.complete();
          return release.future;
        };
        final earlier = dio.getUri(uri);
        await started.future;
        adapter.beforeResponse = null;
        adapter.status = 200;
        expect((await dio.getUri(uri)).statusCode, 200);
        final fresh = manager.getCache(uri)!;
        release.complete();
        if (status == 503) {
          await expectLater(earlier, throwsA(isA<DioException>()));
        } else {
          expect((await earlier).statusCode, status);
        }
        expect(manager.getCache(uri), same(fresh));
        expect(manager.size, fresh.size);
        expect((await dio.getUri(uri)).headers.value('venera-cache'), 'true');
        expect(adapter.calls, 2);
      });

      test('a $status response invalidates a prior 200 for the URI', () async {
        await dio.getUri(uri);
        expect(manager.getCache(uri), isNotNull);
        adapter.status = status;
        // Miss by header so the original entry survives until the response.
        final request = dio.getUri(
          uri,
          options: Options(headers: {'x-version': 'new'}),
        );
        if (status == 503) {
          await expectLater(request, throwsA(isA<DioException>()));
        } else {
          expect((await request).statusCode, status);
        }
        expect(manager.getCache(uri), isNull);
        expect(manager.size, 0);
        adapter.status = 200;
        await dio.getUri(uri);
        expect(adapter.calls, 3);
      });
    }
  });

  NetworkCache cache(Uri uri, int size) {
    return NetworkCache(
      uri: uri,
      requestHeaders: const {},
      responseHeaders: const {},
      data: '',
      time: DateTime.now(),
      size: size,
    );
  }

  test('setCache evicts older entries before exceeding memory limit', () {
    final manager = NetworkCacheManager()..clear();
    final first = Uri.parse('https://example.com/first');
    final second = Uri.parse('https://example.com/second');

    manager.setCache(cache(first, 6 * 1024 * 1024));
    manager.setCache(cache(second, 6 * 1024 * 1024));

    expect(manager.getCache(first), isNull);
    expect(manager.getCache(second), isNotNull);
    expect(manager.size, lessThanOrEqualTo(10 * 1024 * 1024));
  });

  test('setCache replacement keeps size accounting correct', () {
    final manager = NetworkCacheManager()..clear();
    final uri = Uri.parse('https://example.com/image');

    manager.setCache(cache(uri, 1024));
    manager.setCache(cache(uri, 2048));

    expect(manager.getCache(uri), isNotNull);
    expect(manager.size, 2048);
  });

  test('setCache skips entries larger than memory limit', () {
    final manager = NetworkCacheManager()..clear();
    final uri = Uri.parse('https://example.com/large-image');

    manager.setCache(cache(uri, 11 * 1024 * 1024));

    expect(manager.getCache(uri), isNull);
    expect(manager.size, 0);
  });

  test('setCache removes old entry when replacement is too large', () {
    final manager = NetworkCacheManager()..clear();
    final uri = Uri.parse('https://example.com/image');

    manager.setCache(cache(uri, 1024));
    manager.setCache(cache(uri, 11 * 1024 * 1024));

    expect(manager.getCache(uri), isNull);
    expect(manager.size, 0);
  });
}

class _OfflineAdapter implements HttpClientAdapter {
  final methods = <String>[];
  int get calls => methods.length;
  int status = 200;
  Future<void> Function()? beforeResponse;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    methods.add(options.method);
    final responseStatus = status;
    await beforeResponse?.call();
    return ResponseBody.fromString(
      '{"status":$responseStatus}',
      responseStatus,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
