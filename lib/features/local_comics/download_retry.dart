import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:rhttp/rhttp.dart';
import 'package:venera_plus/network/image_http3_fallback.dart';

class DownloadCancelled implements Exception {
  const DownloadCancelled();
  @override
  String toString() => 'Canceled';
}

class UnsupportedDownloadImage implements Exception {
  const UnsupportedDownloadImage(this.mime);
  final String mime;
  @override
  String toString() => 'Unsupported image data: $mime';
}

/// One run owns its retry timers. Connectivity events shorten a wait, but never
/// reset the attempt budget or restart a paused/cancelled run.
class DownloadRetry {
  DownloadRetry({required this.isActive, required this.onWaitingChanged});

  final bool Function() isActive;
  final void Function() onWaitingChanged;
  static const delays = [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 10),
    Duration(seconds: 20),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];

  final _waits = <Completer<void>, Timer>{};
  final _stop = Completer<void>();
  Future<void> get cancelSignal => _stop.future;

  bool get isWaiting => _waits.isNotEmpty;

  void wake() {
    for (final entry in _waits.entries.toList()) {
      entry.value.cancel();
      if (!entry.key.isCompleted) entry.key.complete();
    }
  }

  void cancel() {
    if (!_stop.isCompleted) _stop.complete();
    wake();
  }

  void _checkActive() {
    if (_stop.isCompleted || !isActive()) {
      throw const DownloadCancelled();
    }
  }

  Future<T> run<T>(
    Future<T> Function() action, {
    bool retryUnknown = false,
  }) async {
    final budget =
        ImageRequestBudget.current ?? ImageRequestBudget(delays.length + 1);
    for (var attempt = 0; ; attempt++) {
      _checkActive();
      try {
        return await budget.run(action);
      } catch (error) {
        _checkActive();
        final kind = _classify(error);
        final Duration? delay;
        if (kind == _Failure.connection) {
          delay = attempt < delays.length ? delays[attempt] : null;
        } else if (kind == _Failure.unknown && retryUnknown && attempt < 2) {
          // Legacy source scripts can return untyped messages. Keep their
          // short retries without treating arbitrary strings as a disconnect.
          delay = Duration(seconds: attempt + 1);
        } else {
          delay = null;
        }
        if (delay == null || budget.exhausted) rethrow;
        final done = Completer<void>();
        _waits[done] = Timer(delay, done.complete);
        onWaitingChanged();
        try {
          await done.future;
        } finally {
          _waits.remove(done)?.cancel();
          onWaitingChanged();
        }
      }
    }
  }
}

enum _Failure { connection, terminal, unknown }

bool isDownloadCancellation(Object error) =>
    error is DownloadCancelled ||
    imageRequestBlock(error) == ImageRequestBlock.cancelled;

/// 仅将稳定类别写入下载队列，不保存请求内容或异常文本。
enum DownloadFailureReason {
  network('Network error'),
  missing('Image unavailable (404 or 410)'),
  invalid('Unsupported image data'),
  access('Sign in or check access permissions'),
  certificate('Certificate validation failed'),
  cloudflare('Cloudflare verification required'),
  storage('Could not read or write local files'),
  chapter('Could not load the chapter image list'),
  image('Could not download this image'),
  task('Download failed');

  const DownloadFailureReason(this.label);
  final String label;

  static DownloadFailureReason classify(
    Object error, {
    required DownloadFailureReason fallback,
    int depth = 0,
  }) {
    if (depth > 8) return fallback;
    switch (imageRequestBlock(error)) {
      case ImageRequestBlock.certificate:
        return certificate;
      case ImageRequestBlock.cloudflare:
        return cloudflare;
      case ImageRequestBlock.cancelled:
        return fallback;
      case null:
        break;
    }
    if (error is ImageHttp3FallbackFailure) {
      return classify(
        error.fallbackError,
        fallback: fallback,
        depth: depth + 1,
      );
    }
    if (error is UnsupportedDownloadImage) return invalid;
    if (error is FileSystemException) return storage;
    if (error is RhttpStatusCodeException) {
      if (error.statusCode == 401 || error.statusCode == 403) return access;
      if (error.statusCode == 404 || error.statusCode == 410) return missing;
    }
    if (error is DioException) {
      final status = error.response?.statusCode;
      if (status == 401 || status == 403) return access;
      if (status == 404 || status == 410) return missing;
      if (error.error case final Object cause when !identical(error, cause)) {
        return classify(
          cause,
          fallback: _classify(error) == _Failure.connection
              ? network
              : fallback,
          depth: depth + 1,
        );
      }
    }
    if (error is RhttpInterceptorException) {
      return classify(error.error, fallback: fallback, depth: depth + 1);
    }
    return _classify(error) == _Failure.connection ? network : fallback;
  }
}

/// Skipping never hides cancellation, authentication, TLS or local write errors.
bool canSkipUnavailableDownloadImage(Object error, [int depth = 0]) {
  if (depth > 8 || imageRequestBlock(error) != null) return false;
  if (error is UnsupportedDownloadImage) return true;
  if (error is DioException && error.type == DioExceptionType.badResponse) {
    return const [404, 410].contains(error.response?.statusCode);
  }
  return _classify(error) == _Failure.connection;
}

_Failure _classify(Object error, [int depth = 0]) {
  if (depth > 8 || imageRequestBlock(error) != null) return _Failure.terminal;
  if (error is ImageHttp3FallbackFailure) {
    return _classify(error.originalError, depth + 1) == _Failure.connection &&
            _classify(error.fallbackError, depth + 1) == _Failure.connection
        ? _Failure.connection
        : _Failure.terminal;
  }
  if (isImageSendInterruption(error)) return _Failure.connection;
  if (error is DownloadCancelled || error is UnsupportedDownloadImage) {
    return _Failure.terminal;
  }
  if (error is DioException) {
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return _Failure.connection;
      case DioExceptionType.connectionError:
        final cause = error.error;
        return cause != null && _classify(cause, depth + 1) == _Failure.terminal
            ? _Failure.terminal
            : _Failure.connection;
      case DioExceptionType.unknown:
        final cause = error.error;
        if (cause == null) return _Failure.unknown;
        if (identical(cause, error)) return _Failure.terminal;
        return _classify(cause, depth + 1);
      case DioExceptionType.badCertificate:
      case DioExceptionType.badResponse:
      case DioExceptionType.cancel:
        return _Failure.terminal;
      default:
        return _Failure.terminal;
    }
  }
  if (error is SocketException ||
      error is TimeoutException ||
      error is RhttpConnectionException ||
      error is RhttpTimeoutException) {
    return _Failure.connection;
  }
  if (error is RhttpInterceptorException) {
    return _classify(error.error, depth + 1);
  }
  if (error is RhttpException ||
      error is FileSystemException ||
      error is TlsException ||
      error is Error) {
    return _Failure.terminal;
  }
  return _Failure.unknown;
}
