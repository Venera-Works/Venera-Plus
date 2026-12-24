import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_qjs/flutter_qjs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;
import 'package:venera_plus/features/history/image_favorites_models.dart';
import 'package:venera_plus/features/history/image_favorites_provider.dart';
import 'package:venera_plus/features/local_comics/download_retry.dart';
import 'package:venera_plus/features/reader/image_preloader.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/image_provider/reader_image.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/network/app_dio.dart';
import 'package:venera_plus/network/cloudflare.dart';
import 'package:venera_plus/network/cookie_jar.dart';
import 'package:venera_plus/network/image_http3_fallback.dart';
import 'package:venera_plus/network/image_connection_pool.dart';
import 'package:venera_plus/network/images.dart';

import '../support/sqlite.dart';

const _url = 'https://example.invalid/private-signature?opaque=secret-value';
const _reader = ReaderImageProvider(_url, 'source', 'comic', 'chapter', 1);
final _request = rhttp.HttpRequest(url: _url);
final _abort = rhttp.RhttpUnknownException(
  _request,
  'error sending request: UnexpectedEof',
);

class _Token extends rhttp.CancelToken {
  final cancelled = Completer<void>();
  @override
  Future<void> cancel() async => cancelled.complete();
}

class _CreatingTransport extends RHttpAdapter {
  _CreatingTransport(ImageConnectionPool pool)
    : super(imageSource: 'source', imagePool: pool);

  final tokens = <_Token>[];
  @override
  Future<rhttp.ClientSettings> get settings async => const rhttp.ClientSettings(
    throwOnStatusCode: false,
    proxySettings: rhttp.ProxySettings.noProxy(),
    dnsSettings: rhttp.DnsSettings.static(),
    tlsSettings: rhttp.TlsSettings(),
    redirectSettings: rhttp.RedirectSettings.limited(5),
  );

  @override
  rhttp.CancelToken createCancelToken() {
    final token = _Token();
    tokens.add(token);
    return token;
  }

  @override
  Future<rhttp.HttpResponse> performRequest(
    RequestOptions options,
    Stream<Uint8List>? body,
    rhttp.CancelToken token,
    rhttp.ClientSettings configured,
  ) async => fail('a failed client creation must not send a request');
}

class _Transport extends RHttpAdapter {
  _Transport(this.respond);
  final Future<rhttp.HttpResponse> Function(RequestOptions) respond;
  final started = Completer<void>();
  final tokens = <_Token>[];
  int calls = 0;
  final protocols = <rhttp.HttpVersionPref>[];

  @override
  Future<rhttp.ClientSettings> get settings async => const rhttp.ClientSettings(
    throwOnStatusCode: false,
    proxySettings: rhttp.ProxySettings.noProxy(),
  );

  @override
  rhttp.CancelToken createCancelToken() {
    final token = _Token();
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
    calls++;
    protocols.add(configured.httpVersionPref);
    if (!started.isCompleted) started.complete();
    return respond(options);
  }
}

rhttp.HttpStreamResponse _response(int status, Stream<Uint8List> body) =>
    rhttp.HttpStreamResponse(
      remoteIp: null,
      request: _request,
      version: rhttp.HttpVersion.http1_1,
      statusCode: status,
      headers: const [('cf-mitigated', 'challenge')],
      body: body,
    );

class _Callback extends JSInvokable {
  _Callback(this.action);
  final dynamic Function() action;
  int calls = 0;
  int releases = 0;
  @override
  dynamic invoke(List args, [dynamic thisVal]) {
    calls++;
    return action();
  }

  @override
  void destroy() => releases++;
}

class _Favorite extends ImageFavoritesProvider {
  _Favorite()
    : super(ImageFavorite(1, _url, false, 'chapter', 'comic', 1, 'source', ''));
  int refreshed = 0;
  @override
  Future<Uint8List?> getImageFromLocal() async => null;
  @override
  Future<Uint8List?> readFromCache() async => null;
  @override
  Future<String> getImageKey() async {
    refreshed++;
    return _url;
  }
}

Future<Object> _providerError(ImageProvider provider) async {
  final failure = Completer<Object>();
  final stream = provider.resolve(ImageConfiguration.empty);
  final listener = ImageStreamListener(
    (image, _) => image.dispose(),
    onError: (Object error, StackTrace? stack) => failure.complete(error),
  );
  stream.addListener(listener);
  try {
    return await failure.future.timeout(const Duration(seconds: 20));
  } finally {
    stream.removeListener(listener);
    await provider.evict();
  }
}

void _expectSafeLogs(String title) {
  expect(Log.logs.any((item) => item.title == title), isTrue);
  expect(Log.logs.join(), isNot(contains('private-signature')));
  expect(Log.logs.join(), isNot(contains('secret-value')));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    final directory = Directory.systemTemp.createTempSync('image-lifecycle-');
    App.dataPath = App.cachePath = directory.path;
    CacheManager.debugDisableInitialScan = true;
    final muted = Log.isMuted;
    Log.isMuted = false;
    Log.clear();
    addTearDown(() async {
      Log.isMuted = muted;
      ImageDownloader.cancelAllLoadingImages();
      ImageDownloader.debugResetSourceImageLoading();
      await CacheManager.resetForTesting();
      await directory.delete(recursive: true);
    });
  });

  final challenge = CloudflareException(_url);
  final certificate = rhttp.RhttpInvalidCertificateException(
    request: _request,
    message: 'Handshake: invalid certificate',
  );
  final wrapped = DioException(
    requestOptions: RequestOptions(path: _url),
    type: DioExceptionType.connectionError,
    error: ImageHttp3FallbackFailure(
      originalError: _abort,
      fallbackError: certificate,
    ),
  );
  final cancelled = JSError('DioException [request cancelled]: $_url');
  for (final error in [challenge, wrapped, cancelled]) {
    test(
      'terminal ${error.runtimeType} stops display, preload and favorite key refresh',
      () async {
        var attempts = 0;
        ImageDownloader.debugLoadComicImageUnwrapped = (_, _, _, _, {target}) {
          attempts++;
          return Stream.error(error);
        };
        final favorite = _Favorite();
        expect(await _providerError(favorite), same(error));
        expect(favorite.refreshed, 0);
        expect(attempts, 1);
        _expectSafeLogs('Image Loading');
        fakeAsync((clock) {
          final preloader = ReaderImagePreloader();
          var starts = 0;
          final task = ReaderImagePreload(
            key: _url,
            load: () async {
              starts++;
              throw error;
            },
          );
          preloader.update([task]);
          clock.elapse(const Duration(seconds: 5));
          preloader.update([task]);
          clock.elapse(const Duration(seconds: 5));
          expect(starts, 1);
          preloader.dispose();
        });
        _expectSafeLogs('Reader preload');
      },
    );
  }

  test(
    'invalid cookie values and storage failures never reach logs',
    () {
      final jar = CookieJarSql(':memory:');
      addTearDown(jar.dispose);
      jar.saveFromResponseCookieHeader(Uri.parse(_url), [
        'invalid name=secret-value; Path=/private-signature',
      ]);
      expect(Log.logs.single.content, 'Invalid Set-Cookie header');
      final cookieManager = CookieManagerSql.dynamic(
        () => throw FormatException(_url),
      );
      cookieManager.onResponse(
        Response(requestOptions: RequestOptions(path: _url)),
        ResponseInterceptorHandler(),
      );
      expect(Log.logs.last.content, 'Failed to save cookies');
      _expectSafeLogs('Network');
    },
    skip: !isSqliteAvailable(),
  );

  test(
    'global cancellation reaches both pending providers without retrying or refreshing keys',
    () {
      fakeAsync((clock) {
        var loads = 0;
        var cancels = 0;
        ImageDownloader.debugLoadComicImageUnwrapped = (_, _, _, _, {target}) {
          loads++;
          return StreamController<ImageDownloadProgress>(
            onCancel: () => cancels++,
          ).stream;
        };
        final favorite = _Favorite();
        final failures = <Object>[];
        unawaited(_providerError(_reader).then(failures.add));
        unawaited(_providerError(favorite).then(failures.add));
        clock.flushMicrotasks();
        expect(loads, 1);
        expect(failures, isEmpty);
        ImageDownloader.cancelAllLoadingImages();
        clock.flushMicrotasks();
        expect(failures, hasLength(2));
        expect(
          failures,
          everyElement(
            isA<DioException>().having(CancelToken.isCancel, 'cancel', true),
          ),
        );
        clock.elapse(const Duration(seconds: 16));
        expect(loads, 1);
        expect(cancels, 1);
        expect(favorite.refreshed, 0);
      });
    },
  );

  test(
    'global cancellation does not queue errors for unclaimed streams',
    () async {
      final source = StreamController<ImageDownloadProgress>();
      ImageDownloader.debugLoadComicImageUnwrapped = (_, _, _, _, {target}) =>
          source.stream;
      final unclaimed = ImageDownloader.loadComicImage(
        _url,
        null,
        'comic',
        'chapter',
      );
      ImageDownloader.cancelAllLoadingImages();
      expect(await unclaimed.toList(), isEmpty);
      await source.close();
    },
  );

  group('production image options and adapter', () {
    for (final reader in [false, true]) {
      for (final timeout in [false, true]) {
        test(
          '${reader ? 'reader' : 'download'} bounds pooled creation ${timeout ? 'timeouts' : 'failures'} across script replacements',
          () async {
            final pending = <Completer<rhttp.RhttpClient>>[];
            final creationError = rhttp.RhttpConnectionException(
              _request,
              'connection reset',
            );
            var creations = 0;
            final pool = ImageConnectionPool(
              createClient: (_) async {
                creations++;
                if (!timeout) throw creationError;
                final gate = Completer<rhttp.RhttpClient>();
                pending.add(gate);
                return gate.future;
              },
            );
            final adapter = _CreatingTransport(pool);
            ImageDownloader.debugImageAdapter = adapter;
            addTearDown(() async {
              pool.clear();
              for (final gate in pending) {
                gate.completeError(creationError);
              }
              await pumpEventQueue();
            });
            var configs = 0;
            Map<String, dynamic> config() {
              configs++;
              return {
                imageHeaderTimeoutKey: const Duration(milliseconds: 20),
                'onLoadFailed': _Callback(config),
              };
            }

            ImageDownloader.configureSourceImageLoading(
              comicImageLoadingConfig: (_, _, _, _, {target}) => config(),
            );
            final expected = timeout
                ? isA<DioException>().having(
                    (e) => e.type,
                    'timeout',
                    DioExceptionType.receiveTimeout,
                  )
                : isA<DioException>().having(
                    (e) => e.error,
                    'creation error',
                    same(creationError),
                  );
            if (reader) {
              expect(await _providerError(_reader), expected);
            } else {
              late DownloadRetry retry;
              retry = DownloadRetry(
                isActive: () => true,
                onWaitingChanged: () {
                  if (retry.isWaiting) retry.wake();
                },
              );
              await expectLater(
                retry.run(
                  () => ImageDownloader.loadComicImageUnwrapped(
                    _url,
                    'source',
                    'comic',
                    'chapter',
                  ).drain<void>(),
                  retryUnknown: true,
                ),
                throwsA(expected),
              );
            }
            expect(creations, reader ? 4 : 7);
            expect(configs, creations);
            expect(adapter.tokens, hasLength(creations));
            expect(
              adapter.tokens.every((t) => !t.cancelled.isCompleted),
              isTrue,
            );
          },
        );
      }
    }

    for (final reader in [false, true]) {
      test(
        'dual protocol resets share the ${reader ? 'reader' : 'download'} send budget',
        () async {
          final reset = rhttp.RhttpConnectionException(
            _request,
            'Connection reset',
          );
          final adapter = _Transport((_) async => throw reset);
          ImageDownloader.debugImageAdapter = adapter;
          if (reader) {
            final error = await _providerError(_reader);
            expect(error, isA<DioException>());
            final failure = (error as DioException).error;
            expect(failure, isA<ImageHttp3FallbackFailure>());
            expect(
              (failure as ImageHttp3FallbackFailure).originalError,
              same(reset),
            );
            expect(failure.fallbackError, same(reset));
          } else {
            late DownloadRetry retry;
            retry = DownloadRetry(
              isActive: () => true,
              onWaitingChanged: () {
                if (retry.isWaiting) retry.wake();
              },
            );
            await expectLater(
              retry.run(
                () => ImageDownloader.loadComicImageUnwrapped(
                  _url,
                  'source',
                  'comic',
                  'chapter',
                ).drain<void>(),
                retryUnknown: true,
              ),
              throwsA(
                isA<DioException>().having(
                  (error) => error.error,
                  'final TCP reset',
                  same(reset),
                ),
              ),
            );
          }
          expect(adapter.calls, reader ? 4 : 7);
          expect(adapter.protocols, [
            for (var i = 0; i < (reader ? 4 : 7); i++)
              i.isEven
                  ? rhttp.HttpVersionPref.all
                  : rhttp.HttpVersionPref.http3,
          ]);
        },
      );
    }

    for (final original in [challenge, certificate]) {
      test(
        'cache cleanup failure preserves ${original.runtimeType} and its original stack',
        () async {
          final trace = StackTrace.fromString('original transport frame');
          final retry = _Callback(() => fail('terminal errors must not retry'));
          var deletes = 0;
          var sends = 0;
          ImageDownloader.configureSourceImageLoading(
            comicImageLoadingConfig: (_, _, _, _, {target}) => {
              'onLoadFailed': retry,
            },
          );
          ImageDownloader.debugComicImageTransport = (_, _) {
            sends++;
            Error.throwWithStackTrace(original, trace);
          };
          ImageDownloader.debugDeleteImageCache = (_) async {
            deletes++;
            throw const FileSystemException('cleanup failed', _url);
          };
          try {
            await ImageDownloader.loadComicImageBytes(
              _url,
              'source',
              'comic',
              'chapter',
            );
            fail('expected original failure');
          } catch (error, stack) {
            expect(error, same(original));
            expect(stack.toString(), contains('original transport frame'));
            if (error is CloudflareException) expect(error.url, _url);
          }
          expect(deletes, 1);
          expect(sends, 1);
          expect(retry.calls, 0);
          expect(retry.releases, 1);
          _expectSafeLogs('Image cache cleanup');
        },
      );
    }

    test(
      'production Cloudflare interceptor closes a 403 stream and preserves only the verification URL',
      () async {
        final previous = App.isInitialized;
        App.isInitialized = true;
        addTearDown(() => App.isInitialized = previous);
        final closed = Completer<void>();
        final body = StreamController<Uint8List>(onCancel: closed.complete);
        final adapter = _Transport((options) async {
          expect(options.receiveDataWhenStatusError, isFalse);
          expect(options.headers['cookie'], contains('private-cookie'));
          return _response(403, body.stream);
        });
        ImageDownloader.debugImageAdapter = adapter;
        final retry = _Callback(() => fail('challenge must not retry'));
        ImageDownloader.configureSourceImageLoading(
          comicImageLoadingConfig: (_, _, _, _, {target}) => {
            'headers': {'cookie': 'session=private-cookie'},
            'onLoadFailed': retry,
          },
        );
        await expectLater(
          ImageDownloader.loadComicImageBytes(
            _url,
            'source',
            'comic',
            'chapter',
          ),
          throwsA(
            isA<CloudflareException>().having(
              (error) => error.url,
              'verification URL',
              _url,
            ),
          ),
        );
        expect(closed.isCompleted, isTrue);
        expect(adapter.tokens.single.cancelled.isCompleted, isTrue);
        await body.close();
        expect(adapter.calls, 1);
        expect(retry.calls, 0);
        expect(retry.releases, 1);
        _expectSafeLogs('Network');
        expect(Log.logs.join(), isNot(contains('private-cookie')));
        expect(Log.logs.join(), isNot(contains('example.invalid')));
        expect(Log.logs.join(), contains('cloudflare (HTTP 403)'));
      },
    );

    test('DownloadRetry and config replacements share seven sends', () async {
      final adapter = _Transport((_) async => throw _abort);
      ImageDownloader.debugImageAdapter = adapter;
      var configs = 0;
      Map<String, dynamic> config() {
        configs++;
        return {'onLoadFailed': _Callback(config)};
      }

      ImageDownloader.configureSourceImageLoading(
        comicImageLoadingConfig: (_, _, _, _, {target}) => config(),
      );
      late DownloadRetry retry;
      retry = DownloadRetry(
        isActive: () => true,
        onWaitingChanged: () {
          if (retry.isWaiting) retry.wake();
        },
      );
      await expectLater(
        retry.run(
          () => ImageDownloader.loadComicImageUnwrapped(
            _url,
            'source',
            'comic',
            'chapter',
          ).drain<void>(),
          retryUnknown: true,
        ),
        throwsA(isA<DioException>()),
      );
      expect(adapter.calls, 7);
      expect(configs, 7);
    });

    test('reader and source replacements share four sends', () async {
      final adapter = _Transport((_) async => throw _abort);
      ImageDownloader.debugImageAdapter = adapter;
      Map<String, dynamic> config() => {'onLoadFailed': _Callback(config)};
      ImageDownloader.configureSourceImageLoading(
        comicImageLoadingConfig: (_, _, _, _, {target}) => config(),
      );
      expect(await _providerError(_reader), isA<DioException>());
      expect(adapter.calls, 4);
    });

    test('HTTP/3 failure does not start a new quick retry loop', () async {
      final adapter = _Transport(
        (_) async =>
            throw rhttp.RhttpConnectionException(_request, 'Connection reset'),
      );
      ImageDownloader.debugImageAdapter = adapter;
      await expectLater(
        ImageDownloader.loadComicImageBytes(_url, null, 'comic', 'chapter'),
        throwsA(
          isA<DioException>().having(
            (e) => e.error,
            'aggregate',
            isA<ImageHttp3FallbackFailure>(),
          ),
        ),
      );
      expect(adapter.calls, 2);
    });

    test(
      'offscreen providers detach independently before headers arrive',
      () async {
        final pending = Completer<rhttp.HttpResponse>();
        final adapter = _Transport((_) => pending.future);
        ImageDownloader.debugImageAdapter = adapter;
        final favorite = _Favorite();
        final listener = ImageStreamListener((image, _) => image.dispose());
        final reader = _reader.resolve(ImageConfiguration.empty)
          ..addListener(listener);
        await adapter.started.future.timeout(const Duration(seconds: 3));
        final other = favorite.resolve(ImageConfiguration.empty)
          ..addListener(listener);
        await pumpEventQueue();
        reader.removeListener(listener);
        await pumpEventQueue();
        expect(adapter.tokens.single.cancelled.isCompleted, isFalse);
        other.removeListener(listener);
        await adapter.tokens.single.cancelled.future.timeout(
          const Duration(seconds: 1),
        );
        pending.completeError(_abort);
        await pumpEventQueue();
        expect(favorite.refreshed, 0);
        expect(adapter.calls, 1);
      },
    );

    test('detaching during send backoff prevents a second request', () async {
      final adapter = _Transport((_) async => throw _abort);
      ImageDownloader.debugImageAdapter = adapter;
      final stop = Completer<void>();
      final done = ImageDownloader.loadComicImage(
        _url,
        null,
        'comic',
        'chapter',
        cancelSignal: stop.future,
      ).drain<void>();
      await adapter.started.future;
      await adapter.tokens.single.cancelled.future;
      stop.complete();
      await done.timeout(const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(adapter.calls, 1);
    });

    for (final status in [403, 503]) {
      test(
        'status $status closes the error body and retains headers',
        () async {
          final closed = Completer<void>();
          final body = StreamController<Uint8List>(onCancel: closed.complete);
          final adapter = _Transport((options) async {
            expect(options.receiveDataWhenStatusError, isFalse);
            return _response(status, body.stream);
          });
          ImageDownloader.debugImageAdapter = adapter;
          final failed = ImageDownloader.loadComicImageBytes(
            _url,
            null,
            'comic',
            'chapter',
          );
          await expectLater(
            failed,
            throwsA(
              isA<DioException>()
                  .having((e) => e.response?.statusCode, 'status', status)
                  .having(
                    (e) => e.response?.headers.value('cf-mitigated'),
                    'challenge',
                    'challenge',
                  ),
            ),
          );
          await closed.future.timeout(const Duration(seconds: 1));
          await body.close();
          expect(adapter.calls, 1);
        },
      );
    }
  }, skip: !isSqliteAvailable());
}
