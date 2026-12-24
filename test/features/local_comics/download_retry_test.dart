import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_qjs/flutter_qjs.dart' show JSError;
import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;
import 'package:venera_plus/network/cloudflare.dart';
import 'package:venera_plus/network/image_http3_fallback.dart';
import 'package:venera_plus/features/local_comics/download_retry.dart';

void main() {
  final request = rhttp.HttpRequest(
    url: 'https://example.invalid/?signature=secret',
  );
  final options = RequestOptions(path: request.url);
  final challenge = CloudflareException(request.url);
  final certificate = rhttp.RhttpInvalidCertificateException(
    request: request,
    message: 'invalid certificate',
  );
  final reset = rhttp.RhttpConnectionException(request, 'connection reset');
  for (final (cause, reason) in [
    (challenge, DownloadFailureReason.cloudflare),
    (certificate, DownloadFailureReason.certificate),
  ]) {
    test(
      'terminal ${reason.name} survives script, interceptor and HTTP/3 wrappers',
      () async {
        final wrapped = ImageHttp3FallbackFailure(
          originalError: reset,
          fallbackError: cause,
        );
        for (final error in [
          cause,
          wrapped,
          ImageHttp3FallbackFailure(originalError: cause, fallbackError: reset),
          rhttp.RhttpInterceptorException(request, cause),
          DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
            error: wrapped,
          ),
          DioException(
            requestOptions: options,
            type: DioExceptionType.receiveTimeout,
            error: cause,
          ),
          'JSException: $cause',
          JSError(cause),
          Exception('Source callback: $wrapped'),
          ImageHttp3FallbackFailure(
            originalError: reset,
            fallbackError: DioException(requestOptions: options, error: cause),
          ).toString(),
        ]) {
          expect(
            DownloadFailureReason.classify(
              error,
              fallback: DownloadFailureReason.image,
            ),
            reason,
          );
          expect(canSkipUnavailableDownloadImage(error), isFalse);
          var attempts = 0;
          final retry = DownloadRetry(
            isActive: () => true,
            onWaitingChanged: () => fail('terminal errors cannot back off'),
          );
          await expectLater(
            retry.run<void>(() async {
              attempts++;
              throw error;
            }, retryUnknown: true),
            throwsA(same(error)),
          );
          expect(attempts, 1);
        }
      },
    );
  }

  testWidgets(
    'send interruptions and wrapped reset use the connection budget',
    (tester) async {
      for (final cause in [
        reset,
        rhttp.RhttpUnknownException(
          request,
          'error sending request: UnexpectedEof',
        ),
        const HandshakeException('Connection terminated during handshake'),
        ImageHttp3FallbackFailure(originalError: reset, fallbackError: reset),
        DioException(
          requestOptions: options,
          error: rhttp.RhttpUnknownException(request, 'connection aborted'),
        ),
      ]) {
        expect(
          DownloadFailureReason.classify(
            cause,
            fallback: DownloadFailureReason.image,
          ),
          DownloadFailureReason.network,
        );
        expect(canSkipUnavailableDownloadImage(cause), isTrue);
        var attempts = 0;
        final retry = DownloadRetry(
          isActive: () => true,
          onWaitingChanged: () {},
        );
        final failure = expectLater(
          retry.run<void>(() async {
            attempts++;
            throw cause;
          }, retryUnknown: true),
          throwsA(same(cause)),
        );
        await tester.pump();
        for (final wait in DownloadRetry.delays) {
          expect(retry.isWaiting, isTrue);
          await tester.pump(wait);
        }
        await failure;
        expect(attempts, 7);
      }
    },
  );

  test('cancellation wrapped by a transport remains terminal', () async {
    final error = DioException(
      requestOptions: options,
      error: ImageHttp3FallbackFailure(
        originalError: reset,
        fallbackError: rhttp.RhttpCancelException(request),
      ),
    );
    final scriptError = JSError('DioException [request cancelled]: stopped');
    expect(isDownloadCancellation(scriptError), isTrue);
    expect(isDownloadCancellation(error), isTrue);
    expect(canSkipUnavailableDownloadImage(error), isFalse);
    final retry = DownloadRetry(
      isActive: () => true,
      onWaitingChanged: () => fail('cancelled'),
    );
    await expectLater(
      retry.run<void>(() async => throw scriptError, retryUnknown: true),
      throwsA(same(scriptError)),
    );
    await expectLater(
      retry.run<void>(() async => throw error, retryUnknown: true),
      throwsA(same(error)),
    );
  });

  test('only unavailable network images can be skipped', () {
    DioException response(int status) {
      final request = RequestOptions(path: 'https://example.invalid/image');
      return DioException(
        requestOptions: request,
        type: DioExceptionType.badResponse,
        response: Response(requestOptions: request, statusCode: status),
      );
    }

    expect(canSkipUnavailableDownloadImage(response(404)), isTrue);
    expect(canSkipUnavailableDownloadImage(response(410)), isTrue);
    expect(
      canSkipUnavailableDownloadImage(const SocketException('offline')),
      isTrue,
    );
    expect(canSkipUnavailableDownloadImage(response(401)), isFalse);
    expect(canSkipUnavailableDownloadImage(response(403)), isFalse);
    expect(
      canSkipUnavailableDownloadImage(const TlsException('certificate')),
      isFalse,
    );
    expect(
      canSkipUnavailableDownloadImage(const FileSystemException('write')),
      isFalse,
    );
    expect(canSkipUnavailableDownloadImage(const DownloadCancelled()), isFalse);
  });

  testWidgets(
    'connectivity hints shorten backoff without resetting its budget',
    (tester) async {
      var attempts = 0;
      Object? failure;
      final retry = DownloadRetry(
        isActive: () => true,
        onWaitingChanged: () {},
      );
      final done = retry
          .run<void>(() async {
            attempts++;
            throw const SocketException('offline');
          })
          .catchError((Object error) {
            failure = error;
          });
      await tester.pump();
      for (var i = 0; i < DownloadRetry.delays.length; i++) {
        expect(retry.isWaiting, isTrue);
        retry.wake();
        await tester.pump();
      }
      await done;
      expect(attempts, 7);
      expect(failure, isA<SocketException>());
      expect(retry.isWaiting, isFalse);
      retry.cancel();
    },
  );

  testWidgets(
    'pause cancels a pending retry without starting another request',
    (tester) async {
      var attempts = 0;
      var active = true;
      final retry = DownloadRetry(
        isActive: () => active,
        onWaitingChanged: () {},
      );
      final done = retry.run<void>(() async {
        attempts++;
        throw const SocketException('offline');
      });
      final expectation = expectLater(done, throwsA(isA<DownloadCancelled>()));
      await tester.pump();
      active = false;
      retry.cancel();
      await tester.pump(const Duration(minutes: 2));
      await expectation;
      expect(attempts, 1);
      expect(retry.isWaiting, isFalse);
    },
  );
}
