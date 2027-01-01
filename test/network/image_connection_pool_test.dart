import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;
// ignore: implementation_imports
import 'package:rhttp/src/model/settings.dart' show TlsVersion;
// ignore: implementation_imports
import 'package:rhttp/src/rust/frb_generated.dart' show RustLib;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/network/app_dio.dart';
import 'package:venera_plus/network/image_connection_pool.dart';
import 'package:venera_plus/network/image_http3_fallback.dart';
import 'package:venera_plus/network/images.dart';

import '../support/sqlite.dart';

const _settings = rhttp.ClientSettings(
  throwOnStatusCode: false,
  tlsSettings: rhttp.TlsSettings(),
  dnsSettings: rhttp.DnsSettings.static(),
  proxySettings: rhttp.ProxySettings.noProxy(),
  redirectSettings: rhttp.RedirectSettings.limited(5),
  timeoutSettings: rhttp.TimeoutSettings(connectTimeout: Duration(seconds: 15)),
);

RequestOptions _request([String path = 'https://example.invalid/page']) =>
    RequestOptions(
      path: path,
      extra: {
        'allowImageHttp3Fallback': true,
        imageHeaderTimeoutKey: defaultImageHeaderTimeout,
      },
    );

Future<ImageConnectionLease?> _borrow(
  ImageConnectionPool pool, {
  String? source = 'source',
  RequestOptions? request,
  rhttp.ClientSettings settings = _settings,
  bool upload = false,
}) => pool.acquire(
  source: source,
  request: request ?? _request(),
  settings: settings,
  hasUpload: upload,
);

class _Token extends rhttp.CancelToken {
  int cancellations = 0;
  @override
  Future<void> cancel() async {
    cancellations++;
  }
}

class _Client extends Fake implements rhttp.RhttpClient {
  int disposals = 0;
  final tokens = <rhttp.CancelToken>[];
  Future<rhttp.HttpResponse> Function()? respond;

  @override
  void dispose({bool cancelRunningRequests = false}) {
    expect(cancelRunningRequests, isFalse);
    disposals++;
  }

  @override
  Future<rhttp.HttpResponse> request({
    required rhttp.HttpMethod method,
    required String url,
    Map<String, String>? query,
    List<(String, String)>? queryRaw,
    rhttp.HttpHeaders? headers,
    rhttp.HttpBody? body,
    required rhttp.HttpExpectBody expectBody,
    rhttp.CancelToken? cancelToken,
    rhttp.ProgressCallback? onSendProgress,
    rhttp.ProgressCallback? onReceiveProgress,
  }) {
    expect(disposals, 0);
    tokens.add(cancelToken!);
    return respond!();
  }
}

class _Adapter extends RHttpAdapter {
  _Adapter(ImageConnectionPool pool)
    : super(imageSource: 'source', imagePool: pool);

  final standalone = <rhttp.HttpVersionPref>[];
  @override
  Future<rhttp.ClientSettings> get settings async => _settings;
  @override
  rhttp.CancelToken createCancelToken() => _Token();

  @override
  Future<rhttp.HttpResponse> performRequest(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    rhttp.CancelToken cancelToken,
    rhttp.ClientSettings configured,
  ) async {
    standalone.add(configured.httpVersionPref);
    return _response(Stream.value(Uint8List(1)));
  }
}

rhttp.HttpStreamResponse _response(Stream<Uint8List> body) =>
    rhttp.HttpStreamResponse(
      remoteIp: null,
      request: rhttp.HttpRequest(url: 'https://example.invalid'),
      version: rhttp.HttpVersion.http1_1,
      statusCode: 200,
      headers: const [],
      body: body,
    );

void main() {
  test('only anonymous, stateless ordinary GETs qualify', () async {
    var creations = 0;
    final pool = ImageConnectionPool(
      createClient: (_) async {
        creations++;
        return _Client();
      },
    );
    addTearDown(pool.clear);
    for (final source in [
      null,
      '',
      '  ',
      'webdav_library',
      'remote_library_a',
      'local',
    ]) {
      expect(await _borrow(pool, source: source), isNull);
    }
    for (final request in [
      _request('ftp://example.invalid/path'),
      _request('/relative'),
      _request('https://user:pass@example.invalid'),
      _request()..method = 'POST',
      _request()..data = '',
      _request()..persistentConnection = false,
      for (final name in [
        'Authorization',
        'PROXY-AUTHORIZATION',
        'cookie',
        'HOST',
        'Connection',
        'rAnGe',
      ])
        _request()..headers[name] = '',
    ]) {
      expect(await _borrow(pool, request: request), isNull);
    }
    expect(await _borrow(pool, upload: true), isNull);
    for (final settings in [
      _settings.copyWith(baseUrl: 'https://example.invalid'),
      _settings.copyWith(userAgent: 'agent'),
      _settings.copyWith(throwOnStatusCode: true),
      _settings.copyWith(cookieSettings: const rhttp.CookieSettings()),
      _settings.copyWith(tlsSettings: null),
      _settings.copyWith(
        tlsSettings: const rhttp.TlsSettings(verifyCertificates: false),
      ),
      _settings.copyWith(
        tlsSettings: const rhttp.TlsSettings(trustRootCertificates: false),
      ),
      _settings.copyWith(
        tlsSettings: const rhttp.TlsSettings(
          trustedRootCertificates: ['custom'],
        ),
      ),
      _settings.copyWith(
        tlsSettings: const rhttp.TlsSettings(
          clientCertificate: rhttp.ClientCertificate(
            certificate: 'client',
            privateKey: 'key',
          ),
        ),
      ),
      _settings.copyWith(
        dnsSettings: rhttp.DnsSettings.dynamic(resolver: (_) async => []),
      ),
      _settings.copyWith(
        dnsSettings: const rhttp.DnsSettings.static(fallback: '127.0.0.1'),
      ),
      _settings.copyWith(
        proxySettings: const rhttp.ProxySettings.proxy(
          'http://user:pass@proxy',
        ),
      ),
      _settings.copyWith(
        proxySettings: const rhttp.ProxySettings.static(
          url: 'http://proxy',
          condition: rhttp.ProxyCondition.onlyHttps,
        ),
      ),
      _settings.copyWith(proxySettings: const rhttp.ProxySettings.list([])),
      _settings.copyWith(redirectSettings: null),
      _settings.copyWith(httpVersionPref: rhttp.HttpVersionPref.http3),
      _settings.copyWith(httpVersionPref: rhttp.HttpVersionPref.http2),
    ]) {
      expect(await _borrow(pool, settings: settings), isNull);
    }
    expect(creations, 0);
  });

  test(
    'key covers source, origin, effective redirects, DNS, proxy, TLS and timers',
    () async {
      final pool = ImageConnectionPool(
        capacity: 32,
        createClient: (_) async => _Client(),
      );
      addTearDown(pool.clear);
      Future<rhttp.RhttpClient> client({
        String? source = 'source',
        RequestOptions? request,
        rhttp.ClientSettings settings = _settings,
      }) async {
        final lease = (await _borrow(
          pool,
          source: source,
          request: request,
          settings: settings,
        ))!;
        lease.release();
        return lease.client;
      }

      final first = await client();
      expect(
        await client(
          request: _request('https://EXAMPLE.invalid:443/other?token=2')
            ..headers['x-page'] = '2',
        ),
        same(first),
      );
      final keys = <rhttp.RhttpClient>{first};
      for (final other in [
        await client(source: 'other'),
        await client(request: _request('http://example.invalid')),
        await client(request: _request('https://example.invalid:8443')),
        await client(request: _request('https://cdn.invalid')),
        await client(request: _request()..followRedirects = false),
        await client(request: _request()..maxRedirects = 3),
        for (final settings in [
          _settings.copyWith(
            redirectSettings: const rhttp.RedirectSettings.limited(2),
          ),
          _settings.copyWith(tlsSettings: const rhttp.TlsSettings(sni: false)),
          _settings.copyWith(
            tlsSettings: const rhttp.TlsSettings(
              minTlsVersion: TlsVersion.tls12,
            ),
          ),
          _settings.copyWith(
            tlsSettings: const rhttp.TlsSettings(
              maxTlsVersion: TlsVersion.tls13,
            ),
          ),
          for (final port in [8080, 8081])
            _settings.copyWith(
              proxySettings: rhttp.ProxySettings.proxy(
                'http://localhost:$port',
              ),
            ),
          for (final timeout in [
            const rhttp.TimeoutSettings(connectTimeout: Duration(seconds: 2)),
            _settings.timeoutSettings!.copyWith(
              timeout: const Duration(seconds: 2),
            ),
            _settings.timeoutSettings!.copyWith(
              keepAliveTimeout: const Duration(seconds: 2),
            ),
            _settings.timeoutSettings!.copyWith(
              keepAlivePing: const Duration(seconds: 2),
            ),
          ])
            _settings.copyWith(timeoutSettings: timeout),
        ])
          await client(settings: settings),
      ]) {
        expect(keys.add(other), isTrue);
      }
      final overrides = {
        'a': ['127.0.0.1'],
        'b': ['127.0.0.2'],
      };
      final dns = await client(
        settings: _settings.copyWith(
          dnsSettings: rhttp.DnsSettings.static(overrides: overrides),
        ),
      );
      expect(keys.add(dns), isTrue);
      expect(
        await client(
          settings: _settings.copyWith(
            dnsSettings: rhttp.DnsSettings.static(
              overrides: Map.fromEntries(overrides.entries.toList().reversed),
            ),
          ),
        ),
        same(dns),
      );
      overrides['a']![0] = '127.0.0.3';
      expect(
        await client(
          settings: _settings.copyWith(
            dnsSettings: rhttp.DnsSettings.static(overrides: overrides),
          ),
        ),
        isNot(same(dns)),
      );
    },
  );

  test(
    'concurrent borrowers share creation, failure recovery and retirement',
    () async {
      var gate = Completer<rhttp.RhttpClient>();
      var calls = 0;
      final pool = ImageConnectionPool(
        createClient: (_) {
          calls++;
          return gate.future;
        },
      );
      final failed = [
        for (var i = 0; i < 3; i++)
          expectLater(_borrow(pool), throwsStateError),
      ];
      expect(calls, 1);
      gate.completeError(StateError('creation failed'));
      await Future.wait(failed);
      gate = Completer<rhttp.RhttpClient>();
      final leases = [_borrow(pool), _borrow(pool)];
      expect(calls, 2);
      pool.clear();
      final client = _Client();
      gate.complete(client);
      final first = (await leases.first)!;
      final second = (await leases.last)!;
      expect(first.client, same(second.client));
      first.release();
      first.release();
      expect(client.disposals, 0);
      second.release();
      expect(client.disposals, 1);
    },
  );

  test('LRU retires the oldest borrower and idle timers restart on reuse', () {
    fakeAsync((clock) {
      final clients = <_Client>[];
      final pool = ImageConnectionPool(
        capacity: 2,
        createClient: (_) async {
          final client = _Client();
          clients.add(client);
          return client;
        },
      );
      ImageConnectionLease take(String source) {
        late ImageConnectionLease lease;
        _borrow(pool, source: source).then((result) => lease = result!);
        clock.flushMicrotasks();
        return lease;
      }

      take('a').release();
      final b = take('b');
      clock.elapse(const Duration(seconds: 29));
      take('a').release();
      take('c').release();
      expect(clients, hasLength(3));
      expect(clients[1].disposals, 0);
      b.release();
      expect(clients[1].disposals, 1);
      clock.elapse(const Duration(seconds: 29));
      expect(clients.first.disposals, 0);
      clock.elapse(const Duration(seconds: 1));
      expect(clients.map((c) => c.disposals), [1, 1, 1]);
      take('a').release();
      pool.clear();
      expect(clients.last.disposals, 1);
      expect(clock.pendingTimers, isEmpty);
    });
  });

  test(
    'cancellation while creating never sends and releases a retired lease',
    () async {
      final gate = Completer<rhttp.RhttpClient>();
      final client = _Client();
      final pool = ImageConnectionPool(createClient: (_) => gate.future);
      final token = CancelToken();
      final result = _Adapter(pool).fetch(_request(), null, token.whenCancel);
      final failure = expectLater(
        result,
        throwsA(
          isA<DioException>().having(CancelToken.isCancel, 'cancel', true),
        ),
      );
      await pumpEventQueue();
      pool.clear();
      token.cancel();
      await failure;
      gate.complete(client);
      await pumpEventQueue();
      expect(client.tokens, isEmpty);
      expect(client.disposals, 1);
    },
  );

  test(
    'a cancelled creation cannot pin the key or displace a replacement',
    () async {
      final gate = Completer<rhttp.RhttpClient>();
      final old = _Client(), current = _Client();
      var count = 0;
      final pool = ImageConnectionPool(
        createClient: (_) async {
          if (++count == 1) return gate.future;
          return current;
        },
      );
      final request = _request()
        ..receiveTimeout = const Duration(milliseconds: 20);
      await expectLater(
        _Adapter(pool).fetch(request, null, null),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'timeout',
            DioExceptionType.receiveTimeout,
          ),
        ),
      );
      await pumpEventQueue();
      final lease = (await _borrow(pool).timeout(const Duration(seconds: 1)))!;
      expect(lease.client, same(current));
      gate.complete(old);
      await pumpEventQueue();
      expect(old.disposals, 1);
      expect(old.tokens, isEmpty);
      lease.release();
      pool.clear();
      expect(current.disposals, 1);
    },
  );

  test(
    'cancelling one waiter leaves the shared creation available to the other',
    () async {
      final gate = Completer<rhttp.RhttpClient>();
      final client = _Client()
        ..respond = () async => _response(Stream.value(Uint8List(1)));
      var count = 0;
      final pool = ImageConnectionPool(
        createClient: (_) {
          count++;
          return gate.future;
        },
      );
      final adapter = _Adapter(pool);
      final stop = CancelToken();
      final cancelled = expectLater(
        adapter.fetch(_request(), null, stop.whenCancel),
        throwsA(
          isA<DioException>().having(CancelToken.isCancel, 'cancel', true),
        ),
      );
      final active = adapter.fetch(_request(), null, null);
      await pumpEventQueue();
      stop.cancel();
      await cancelled;
      gate.complete(client);
      await (await active).stream.drain<void>();
      pool.clear();
      expect(count, 1);
      expect(client.tokens, hasLength(1));
      expect(client.disposals, 1);
    },
  );

  for (final timeout in [false, true]) {
    test(
      'pre-header ${timeout ? 'timeout' : 'cancel'} holds retired lease through late body cleanup',
      () async {
        final pending = Completer<rhttp.HttpResponse>();
        final sent = Completer<void>();
        final client = _Client()
          ..respond = () {
            sent.complete();
            return pending.future;
          };
        final pool = ImageConnectionPool(createClient: (_) async => client);
        final options = _request();
        if (timeout) options.receiveTimeout = const Duration(milliseconds: 30);
        final stop = CancelToken();
        final result = _Adapter(pool).fetch(options, null, stop.whenCancel);
        final failure = expectLater(
          result,
          throwsA(
            isA<DioException>().having(
              (e) => e.type,
              'type',
              timeout
                  ? DioExceptionType.receiveTimeout
                  : DioExceptionType.cancel,
            ),
          ),
        );
        await sent.future.timeout(const Duration(seconds: 1));
        if (!timeout) stop.cancel();
        await failure.timeout(const Duration(seconds: 1));
        expect(pending.isCompleted, isFalse);
        pool.clear();
        await pumpEventQueue();
        expect(client.disposals, 0);
        expect((client.tokens.single as _Token).cancellations, 1);
        final closing = Completer<void>();
        final allowClose = Completer<void>();
        final lateBody = StreamController<Uint8List>(
          onCancel: () {
            closing.complete();
            return allowClose.future;
          },
        );
        pending.complete(_response(lateBody.stream));
        await closing.future.timeout(const Duration(seconds: 1));
        await pumpEventQueue();
        expect(client.disposals, 0);
        allowClose.complete();
        await pumpEventQueue();
        expect(client.disposals, 1);
        await lateBody.close();
        pool.clear();
        expect(client.disposals, 1);
      },
    );
  }

  test(
    'late header failure after cancellation releases the lease once',
    () async {
      final pending = Completer<rhttp.HttpResponse>();
      final client = _Client()..respond = () => pending.future;
      final pool = ImageConnectionPool(createClient: (_) async => client);
      final stop = CancelToken();
      final result = _Adapter(pool).fetch(_request(), null, stop.whenCancel);
      final failure = expectLater(
        result,
        throwsA(
          isA<DioException>().having(CancelToken.isCancel, 'cancelled', true),
        ),
      );
      await pumpEventQueue();
      expect(client.tokens, hasLength(1));
      pool.clear();
      stop.cancel();
      await failure.timeout(const Duration(seconds: 1));
      expect(client.disposals, 0);
      pending.completeError(StateError('late transport failure'));
      await pumpEventQueue();
      expect(client.disposals, 1);
    },
  );

  test(
    'successful pool creation and reuse each cost exactly one attempt',
    () async {
      final client = _Client()
        ..respond = () async => _response(Stream.value(Uint8List(1)));
      final pool = ImageConnectionPool(createClient: (_) async => client);
      addTearDown(pool.clear);
      final adapter = _Adapter(pool);
      final budget = ImageRequestBudget(2);
      await budget.run(() async {
        for (var i = 0; i < 2; i++) {
          final response = await adapter.fetch(_request(), null, null);
          await response.stream.drain<void>();
          expect(budget.exhausted, i == 1);
        }
      });
      expect(client.tokens, hasLength(2));
    },
  );

  test(
    'a body error releases a retired lease even without a native EOF',
    () async {
      final body = StreamController<Uint8List>();
      final client = _Client()..respond = () async => _response(body.stream);
      final pool = ImageConnectionPool(createClient: (_) async => client);
      final response = await _Adapter(pool).fetch(_request(), null, null);
      pool.clear();
      expect(client.disposals, 0);
      final failure = expectLater(
        response.stream.drain<void>(),
        throwsStateError,
      );
      body.addError(StateError('failed'));
      await failure;
      await pumpEventQueue();
      expect(client.disposals, 1);
      await body.close();
    },
  );

  test(
    'active streams keep leases until cancellation cleanup and EOF',
    () async {
      final client = _Client();
      final cleanup = Completer<void>();
      final a = StreamController<Uint8List>(onCancel: () => cleanup.future);
      final b = StreamController<Uint8List>();
      client.respond = () async =>
          _response(client.tokens.length == 1 ? a.stream : b.stream);
      final pool = ImageConnectionPool(createClient: (_) async => client);
      final adapter = _Adapter(pool);
      final cancel = CancelToken();
      final first = await adapter.fetch(_request(), null, cancel.whenCancel);
      final second = await adapter.fetch(_request(), null, null);
      final done = first.stream.drain<void>();
      final bytes = second.stream.expand((v) => v).toList();
      expect(client.tokens[0], isNot(same(client.tokens[1])));
      pool.clear();
      cancel.cancel();
      await pumpEventQueue();
      expect(client.disposals, 0);
      b.add(Uint8List.fromList([4, 5, 6]));
      await b.close();
      expect(await bytes, [4, 5, 6]);
      expect(client.disposals, 0);
      cleanup.complete();
      await done;
      await pumpEventQueue();
      expect(client.disposals, 1);
      await a.close();
    },
  );

  test(
    'fallback uses a fresh token and never acquires an HTTP/3 lease',
    () async {
      var creations = 0;
      final client = _Client()
        ..respond = () async => throw rhttp.RhttpConnectionException(
          rhttp.HttpRequest(url: 'https://example.invalid'),
          'connection reset',
        );
      final pool = ImageConnectionPool(
        createClient: (_) async {
          creations++;
          return client;
        },
      );
      final adapter = _Adapter(pool);
      final response = await adapter.fetch(_request(), null, null);
      await response.stream.drain<void>();
      expect(adapter.standalone, [rhttp.HttpVersionPref.http3]);
      expect(creations, 1);
      expect(client.tokens, hasLength(1));
      expect((client.tokens.single as _Token).cancellations, 1);
      pool.clear();
      expect(client.disposals, 1);
    },
  );

  _nativeTests();
}

// Set RHTTP_TEST_LIBRARY to the matching signed rhttp prebuilt (as in the
// existing native callback smoke test). No app build or external server.
void _nativeTests() {
  final path = Platform.environment['RHTTP_TEST_LIBRARY']?.trim();
  final library = path == null || path.isEmpty ? null : path;
  final nativeSkip = library == null
      ? 'Set RHTTP_TEST_LIBRARY to run the native loopback tests'
      : null;
  group(
    'native loopback',
    () {
      late HttpServer server;
      late Uri origin;
      final requests = <(int, String?, String?)>[];
      final gates = <String, Completer<void>>{};
      var rustInitialized = false;
      setUpAll(() async {
        await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
        rustInitialized = true;
      });
      tearDownAll(() async {
        if (!rustInitialized) return;
        // Let native cancellation callbacks drain before the FRB port closes.
        await pumpEventQueue();
        RustLib.dispose();
      });
      setUp(() async {
        final previous = appdata.settings['proxy'];
        appdata.settings['proxy'] = 'direct';
        addTearDown(() => appdata.settings['proxy'] = previous);
        requests.clear();
        gates.clear();
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        origin = Uri.parse('http://127.0.0.1:${server.port}');
        server.listen((request) async {
          final path = request.uri.path;
          requests.add((
            request.connectionInfo!.remotePort,
            request.headers.value('x-page'),
            request.headers.value('x-first'),
          ));
          final response = request.response;
          response.bufferOutput = false;
          response.add([1, 2]);
          try {
            await response.flush();
            if (gates[path] case final gate?) await gate.future;
            response.add([3, 4]);
            await response.close();
          } on IOException {
            // A cancelled socket is an expected outcome for the first reader.
          }
        });
      });
      tearDown(() async {
        for (final gate in gates.values) {
          if (!gate.isCompleted) gate.complete();
        }
        ImageConnectionPool.shared.clear();
        await server.close(force: true);
      });

      Future<ResponseBody> get(
        String path, {
        String? source = 'source',
        Map<String, String>? headers,
        bool follow = true,
        CancelToken? cancel,
      }) async {
        final client = AppDio.forImages(
          BaseOptions(
            responseType: ResponseType.stream,
            receiveDataWhenStatusError: false,
            followRedirects: follow,
            headers: headers,
            extra: _request().extra,
          ),
          imageSource: source,
        );
        return (await client.get<ResponseBody>(
          origin.resolve(path).toString(),
          cancelToken: cancel,
        )).data!;
      }

      test(
        'thumbnail and chapter use the same native socket without sharing headers',
        () async {
          final root = Directory.systemTemp.createTempSync('image-pool-');
          App.dataPath = App.cachePath = root.path;
          CacheManager.debugDisableInitialScan = true;
          addTearDown(() async {
            ImageDownloader.debugResetSourceImageLoading();
            await CacheManager.resetForTesting();
            await root.delete(recursive: true);
          });
          ImageDownloader.configureSourceImageLoading(
            thumbnailLoadingConfig: (_, _) => {
              'headers': {'x-page': 'cover', 'x-first': 'first'},
            },
            comicImageLoadingConfig: (_, _, _, _, {target}) => {
              'headers': {'x-page': 'page'},
            },
          );
          await ImageDownloader.loadThumbnail(
            origin.resolve('/cover').toString(),
            'source',
          ).drain<void>();
          final bytes = await ImageDownloader.loadComicImageBytes(
            origin.resolve('/chapter').toString(),
            'source',
            'comic',
            '1',
          );
          expect(bytes, [1, 2, 3, 4]);
          expect(requests[0].$1, requests[1].$1);
          expect(requests[0].$2, 'cover');
          expect(requests[1].$2, 'page');
          expect(requests[1].$3, isNull);
          ImageDownloader.cancelAllLoadingImages();
          await (await get('/after')).stream.drain<void>();
          expect(requests.last.$1, isNot(requests.first.$1));
        },
        skip:
            nativeSkip ??
            (!isSqliteAvailable()
                ? 'SQLite native library is unavailable'
                : null),
      );

      test(
        'source, origin, redirect policy and private headers isolate sockets',
        () async {
          Future<int> port({
            String? source = 'source',
            bool follow = true,
            Map<String, String>? headers,
          }) async {
            await (await get(
              '/test',
              source: source,
              follow: follow,
              headers: headers,
            )).stream.drain<void>();
            return requests.last.$1;
          }

          final first = await port();
          expect(await port(), first);
          final secondOrigin = await HttpServer.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          addTearDown(() => secondOrigin.close(force: true));
          final otherPort = Completer<int>();
          secondOrigin.listen((request) {
            otherPort.complete(request.connectionInfo!.remotePort);
            request.response.close();
          });
          await (await get(
            'http://127.0.0.1:${secondOrigin.port}/other',
          )).stream.drain<void>();
          expect(await otherPort.future, isNot(first));
          final isolated = [
            await port(source: 'another'),
            await port(follow: false),
            await port(source: null),
            await port(source: null),
            await port(headers: {'Authorization': 'test'}),
            await port(headers: {'Cookie': 'session=test'}),
            await port(headers: {'Range': 'bytes=0-3'}),
          ];
          expect(isolated, isNot(contains(first)));
          expect(isolated.toSet(), hasLength(isolated.length));
          expect(await port(), first);
        },
      );

      test(
        'cancel one slow response and clear without interrupting its peer',
        () async {
          gates['/a'] = Completer<void>();
          gates['/b'] = Completer<void>();
          final token = CancelToken();
          final a = await get('/a', cancel: token);
          final b = await get('/b');
          final first = expectLater(
            a.stream.drain<void>(),
            throwsA(
              isA<DioException>().having(
                CancelToken.isCancel,
                'cancelled',
                true,
              ),
            ),
          );
          final second = b.stream.expand((chunk) => chunk).toList();
          token.cancel();
          ImageConnectionPool.shared.clear();
          await first;
          gates['/a']!.complete();
          gates['/b']!.complete();
          expect(await second, [1, 2, 3, 4]);
        },
      );
    },
    // 子测试显式指定 skip 时也要保留组的跳过原因，否则会绕过原生库初始化。
    skip: nativeSkip,
  );
}
