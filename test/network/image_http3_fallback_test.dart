import 'dart:async';
import 'dart:typed_data';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/network/app_dio.dart';
import 'package:venera_plus/network/cloudflare.dart';
import 'package:venera_plus/network/image_http3_fallback.dart';

const _url = 'https://example.invalid/page.png';
final _reset = rhttp.RhttpConnectionException(
  rhttp.HttpRequest(url: _url),
  'tls handshake eof',
);

class _Token extends rhttp.CancelToken {
  int cancellations = 0;
  Completer<void>? gate;
  @override
  Future<void> cancel() async {
    cancellations++;
    await gate?.future;
  }
}

class _Adapter extends RHttpAdapter {
  _Adapter(this.respond, {this.proxy = const rhttp.ProxySettings.noProxy()});
  final Future<rhttp.HttpResponse> Function(rhttp.ClientSettings) respond;
  final rhttp.ProxySettings proxy;
  final tokens = <_Token>[];
  final protocols = <rhttp.HttpVersionPref>[];
  Completer<void>? cleanup;
  @override
  Future<rhttp.ClientSettings> get settings async =>
      rhttp.ClientSettings(proxySettings: proxy, throwOnStatusCode: false);
  @override
  rhttp.CancelToken createCancelToken() {
    final token = _Token()..gate = tokens.isEmpty ? cleanup : null;
    tokens.add(token);
    return token;
  }

  @override
  Future<rhttp.HttpResponse> performRequest(
    RequestOptions options,
    Stream<Uint8List>? body,
    rhttp.CancelToken token,
    rhttp.ClientSettings configured,
  ) {
    protocols.add(configured.httpVersionPref);
    return respond(configured);
  }
}

rhttp.HttpStreamResponse _response({
  Stream<Uint8List>? body,
  int status = 200,
}) => rhttp.HttpStreamResponse(
  remoteIp: null,
  request: rhttp.HttpRequest(url: _url),
  version: rhttp.HttpVersion.http3,
  statusCode: status,
  headers: const [],
  body: body ?? Stream.value(Uint8List.fromList([1, 2])),
);
RequestOptions _options({
  String method = 'GET',
  Object? data,
  Duration? timeout,
}) => RequestOptions(
  path: _url,
  method: method,
  data: data,
  receiveTimeout: timeout,
  extra: {'allowImageHttp3Fallback': true},
);

RequestOptions _ordinary({Duration? receive, Duration? headers}) =>
    _options(timeout: receive)
      ..extra[imageHeaderTimeoutKey] = headers ?? defaultImageHeaderTimeout;

void _clockTest(String name, void Function(FakeAsync) body) {
  test(
    name,
    () => fakeAsync((clock) {
      body(clock);
      clock.flushMicrotasks();
      expect(clock.nonPeriodicTimerCount, 0);
    }),
  );
}

class _Outcome {
  _Outcome(Future<Object?> pending) {
    pending.then<void>(
      (_) => completed = true,
      onError: (Object error) {
        failure = error;
        completed = true;
      },
    );
  }
  Object? failure;
  bool completed = false;
}

void main() {
  for (final (receive, header, seconds) in [
    (null, null, 15),
    (const Duration(seconds: 2), null, 2),
    (const Duration(seconds: 10), const Duration(seconds: 1), 1),
    (const Duration(seconds: 30), const Duration(seconds: 25), 15),
  ]) {
    _clockTest(
      'image header deadline $seconds s (receive=$receive) disposes late body',
      (clock) {
        final pending = Completer<rhttp.HttpResponse>();
        final cleanup = Completer<void>();
        final adapter = _Adapter((_) => pending.future)..cleanup = cleanup;
        final options = _ordinary(receive: receive, headers: header);
        final user = CancelToken();

        final outcome = _Outcome(adapter.fetch(options, null, user.whenCancel));
        clock.elapse(Duration.zero);
        clock.elapse(Duration(milliseconds: seconds * 1000 - 1));
        expect(adapter.tokens.single.cancellations, 0);
        clock.elapse(const Duration(milliseconds: 1));
        expect(adapter.tokens.single.cancellations, 1);

        expect(
          outcome.failure,
          isA<DioException>().having(
            (e) => e.type,
            'timeout',
            DioExceptionType.receiveTimeout,
          ),
        );
        expect(user.isCancelled, isFalse);
        final closed = Completer<void>();
        final body = StreamController<Uint8List>(onCancel: closed.complete);
        pending.complete(_response(body: body.stream));
        clock.elapse(Duration.zero);
        expect(closed.isCompleted, isTrue);
        cleanup.complete();
        user.cancel();
        clock.elapse(Duration.zero);
        unawaited(body.close());
        clock.elapse(Duration.zero);
        expect(adapter.protocols, hasLength(1));
      },
    );
  }

  _clockTest(
    'connect-only timeout limits both native connect and header wait',
    (clock) {
      final pending = Completer<rhttp.HttpResponse>();
      Duration? nativeTimeout;
      final adapter = _Adapter((settings) {
        nativeTimeout = settings.timeoutSettings?.connectTimeout;
        return pending.future;
      });
      final options = _ordinary()..connectTimeout = const Duration(seconds: 2);
      final result = _Outcome(adapter.fetch(options, null, null));
      clock.elapse(const Duration(milliseconds: 1999));
      expect(nativeTimeout, const Duration(seconds: 2));
      expect(result.completed, isFalse);
      clock.elapse(const Duration(milliseconds: 1));
      expect(
        result.failure,
        isA<DioException>().having(
          (e) => e.type,
          'header timeout',
          DioExceptionType.receiveTimeout,
        ),
      );
      expect(adapter.tokens.single.cancellations, 1);
      pending.completeError(_reset);
    },
  );

  _clockTest(
    'only explicitly marked bodyless non-range GETs get a header deadline',
    (clock) {
      for (final options in [
        _options(),
        _ordinary()..headers['rAnGe'] = 'bytes=1-4',
        _ordinary()..method = 'POST',
        _ordinary()..data = [1],
      ]) {
        final pending = Completer<rhttp.HttpResponse>();
        final adapter = _Adapter((_) => pending.future);
        final result = _Outcome(
          adapter
              .fetch(options, null, null)
              .then((r) => r.stream.drain<void>()),
        );
        clock.elapse(Duration.zero);
        clock.elapse(const Duration(seconds: 16));
        expect(adapter.tokens.single.cancellations, 0);
        pending.complete(_response());
        clock.elapse(Duration.zero);
        expect(result.completed, isTrue);
        expect(result.failure, isNull);
      }
    },
  );

  _clockTest('Dio resets idle deadline on each chunk even past 15 seconds', (
    clock,
  ) {
    final body = StreamController<Uint8List>();
    final adapter = _Adapter((_) async => _response(body: body.stream));
    final dio = AppDio()..httpClientAdapter = adapter;
    final bytes = <int>[];
    final done = dio
        .get<ResponseBody>(
          _url,
          options: Options(
            responseType: ResponseType.stream,
            extra: _ordinary().extra,
          ),
        )
        .then((response) => response.data!.stream.forEach(bytes.addAll));
    final result = _Outcome(done);
    clock.elapse(Duration.zero);
    for (var i = 0; i < 4; i++) {
      clock.elapse(const Duration(seconds: 10));
      body.add(Uint8List.fromList([i]));
      clock.elapse(Duration.zero);
      expect(bytes, hasLength(i + 1));
    }
    unawaited(body.close());
    clock.flushMicrotasks();
    expect(result.completed, isTrue);
    expect(result.failure, isNull);
    expect(adapter.tokens.single.cancellations, 0);
  });

  _clockTest('a stalled body uses the shorter receive timeout after headers', (
    clock,
  ) {
    final body = StreamController<Uint8List>();
    final adapter = _Adapter((_) async => _response(body: body.stream));
    final dio = AppDio()..httpClientAdapter = adapter;
    dio.interceptors.add(MyLogInterceptor());
    final done = dio
        .get<ResponseBody>(
          _url,
          options: Options(
            responseType: ResponseType.stream,
            receiveTimeout: const Duration(seconds: 2),
            extra: _ordinary().extra,
          ),
        )
        .then((response) => response.data!.stream.drain<void>());
    final outcome = _Outcome(done);
    clock.elapse(Duration.zero);
    body.add(Uint8List(1));
    clock.elapse(Duration.zero);
    clock.elapse(const Duration(seconds: 2));
    expect(
      outcome.failure,
      isA<DioException>().having(
        (e) => e.type,
        'idle',
        DioExceptionType.receiveTimeout,
      ),
    );
    expect(adapter.tokens.single.cancellations, 1);
    unawaited(body.close());
  });

  _clockTest('fallback stops after five seconds without replaying a timeout', (
    clock,
  ) {
    final pending = Completer<rhttp.HttpResponse>();
    final adapter = _Adapter((settings) async {
      if (settings.httpVersionPref == rhttp.HttpVersionPref.all) throw _reset;
      return pending.future;
    });
    final outcome = _Outcome(adapter.fetch(_ordinary(), null, null));
    clock.elapse(Duration.zero);
    clock.elapse(const Duration(milliseconds: 4999));
    expect(adapter.tokens.last.cancellations, 0);
    clock.elapse(const Duration(milliseconds: 1));
    expect(outcome.failure, isA<ImageHttp3FallbackFailure>());
    expect(adapter.tokens.map((t) => t.cancellations), [1, 1]);
    pending.completeError(_reset);
    clock.elapse(Duration.zero);
  });

  for (final message in [
    'UnexpectedEof',
    'Connection reset',
    'Connection aborted',
  ]) {
    _clockTest('bounded backoff for send failure $message', (clock) {
      final error = rhttp.RhttpUnknownException(
        rhttp.HttpRequest(url: _url),
        'error sending request: $message',
      );
      final adapter = _Adapter((_) async => throw error);
      final outcome = _Outcome(adapter.fetch(_ordinary(), null, null));
      clock.elapse(Duration.zero);
      clock.elapse(const Duration(milliseconds: 249));
      expect(adapter.tokens, hasLength(1));
      clock.elapse(const Duration(milliseconds: 1));
      expect(adapter.tokens, hasLength(2));
      clock.elapse(const Duration(milliseconds: 500));
      expect(outcome.failure, same(error));
      expect(adapter.tokens.map((t) => t.cancellations), [1, 1, 1]);
    });
  }

  _clockTest('ordinary cancellation wins during TLS cleanup', (clock) {
    final cleanup = Completer<void>();
    final adapter = _Adapter((_) async => throw _reset)..cleanup = cleanup;
    final user = CancelToken();
    final outcome = _Outcome(adapter.fetch(_ordinary(), null, user.whenCancel));
    clock.flushMicrotasks();
    expect(adapter.tokens.single.cancellations, 1);
    user.cancel();
    clock.flushMicrotasks();
    expect(
      outcome.failure,
      isA<DioException>().having(
        (e) => e.type,
        'type',
        DioExceptionType.cancel,
      ),
    );
    cleanup.complete();
    clock.elapse(const Duration(seconds: 5));
    expect(adapter.protocols, hasLength(1));
  });

  for (final backoff in [true, false]) {
    _clockTest(
      'user cancellation stops header wait or pending backoff (backoff=$backoff)',
      (clock) {
        final pending = Completer<rhttp.HttpResponse>();
        final user = CancelToken();
        final adapter = _Adapter((_) async {
          if (backoff) {
            throw rhttp.RhttpConnectionException(
              rhttp.HttpRequest(url: _url),
              'Connection aborted',
            );
          }
          return pending.future;
        });
        final outcome = _Outcome(
          adapter.fetch(_ordinary(), null, user.whenCancel),
        );
        clock.elapse(Duration.zero);
        user.cancel();
        clock.elapse(Duration.zero);
        expect(
          outcome.failure,
          isA<DioException>().having(
            (e) => e.type,
            'user',
            DioExceptionType.cancel,
          ),
        );
        if (!backoff) pending.completeError(_reset);
        clock.elapse(const Duration(seconds: 20));
        expect(adapter.tokens.single.cancellations, 1);
      },
    );
  }

  test(
    'image logging omits signed paths, headers, raw failures and Cloudflare URLs',
    () async {
      const secret = 'sensitive-image-data';
      for (final error in [
        rhttp.RhttpInvalidCertificateException(
          request: rhttp.HttpRequest(url: _url),
          message: secret,
        ),
        CloudflareException('$_url?$secret'),
      ]) {
        final adapter = _Adapter((_) async => throw error);
        final dio = AppDio()..httpClientAdapter = adapter;
        dio.interceptors.add(MyLogInterceptor());
        final previous = Log.isMuted;
        Log.isMuted = false;
        final start = Log.logs.length;
        try {
          await expectLater(
            dio.get<ResponseBody>(
              '$_url/$secret?sig=$secret',
              options: Options(
                responseType: ResponseType.stream,
                headers: {'X-Image': secret},
                extra: _ordinary().extra,
              ),
            ),
            throwsA(isA<DioException>()),
          );
          expect(adapter.tokens, hasLength(1));
          final logs = Log.logs.skip(start).map((log) => log.content).join();
          expect(logs, isNotEmpty);
          expect(logs, isNot(contains(secret)));
          expect(logs, isNot(contains('X-Image')));
        } finally {
          Log.isMuted = previous;
        }
      }
    },
  );

  test(
    'TLS reset falls back once after the original request is released',
    () async {
      final gate = Completer<void>();
      final adapter = _Adapter((settings) async {
        if (settings.httpVersionPref != rhttp.HttpVersionPref.http3) {
          throw _reset;
        }
        return _response();
      })..cleanup = gate;
      final result = adapter.fetch(_options(), null, null);
      await pumpEventQueue();
      expect(adapter.protocols, [rhttp.HttpVersionPref.all]);
      expect(adapter.tokens.single.cancellations, 1);
      gate.complete();
      final response = await result;
      expect(adapter.protocols, [
        rhttp.HttpVersionPref.all,
        rhttp.HttpVersionPref.http3,
      ]);
      expect((await response.stream.toList()).single, [1, 2]);
    },
  );

  for (final scenario in ['proxy', 'post', 'body', 'certificate', 'dns']) {
    test('$scenario is not retried over HTTP/3', () async {
      final failure = scenario == 'certificate' || scenario == 'dns'
          ? rhttp.RhttpConnectionException(
              rhttp.HttpRequest(url: _url),
              '$scenario error',
            )
          : _reset;
      final adapter = _Adapter(
        (_) async => throw failure,
        proxy: scenario == 'proxy'
            ? const rhttp.ProxySettings.proxy('http://localhost:1234')
            : const rhttp.ProxySettings.noProxy(),
      );
      await expectLater(
        adapter.fetch(
          _options(
            method: scenario == 'post' ? 'POST' : 'GET',
            data: scenario == 'body' ? 'body' : null,
          ),
          null,
          null,
        ),
        throwsA(same(failure)),
      );
      expect(adapter.protocols, hasLength(1));
    });
  }

  test('HTTP errors and body failures do not start another request', () async {
    final adapter = _Adapter(
      (_) async => _response(status: 403, body: Stream.error(_reset)),
    );
    final response = await adapter.fetch(_options(), null, null);
    expect(response.statusCode, 403);
    await expectLater(response.stream.toList(), throwsA(same(_reset)));
    expect(adapter.protocols, hasLength(1));
  });

  test(
    'cancellation during cleanup prevents the fallback from starting',
    () async {
      final gate = Completer<void>(), cancel = Completer<void>();
      final adapter = _Adapter((_) async => throw _reset)..cleanup = gate;
      final result = adapter.fetch(_options(), null, cancel.future);
      final failed = expectLater(result, throwsA(same(_reset)));
      await pumpEventQueue();
      cancel.complete();
      await pumpEventQueue();
      gate.complete();
      await failed;
      expect(adapter.protocols, hasLength(1));
    },
  );

  test(
    'fallback respects the shorter header timeout and closes a late body',
    () async {
      final lateResponse = Completer<rhttp.HttpResponse>();
      final adapter = _Adapter((settings) async {
        if (settings.httpVersionPref == rhttp.HttpVersionPref.all) throw _reset;
        return lateResponse.future;
      });
      await expectLater(
        adapter.fetch(
          _options(timeout: const Duration(milliseconds: 10)),
          null,
          null,
        ),
        throwsA(isA<ImageHttp3FallbackFailure>()),
      );
      final closed = Completer<void>();
      final body = StreamController<Uint8List>(onCancel: closed.complete);
      lateResponse.complete(_response(body: body.stream));
      await closed.future.timeout(const Duration(seconds: 1));
      await body.close();
      expect(adapter.tokens.last.cancellations, 1);
    },
  );
}
