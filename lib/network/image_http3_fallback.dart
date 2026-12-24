import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_qjs/flutter_qjs.dart' show JSError;
import 'package:rhttp/rhttp.dart' as rhttp;

import 'cloudflare.dart';

/// Set only by the regular image loader. Remote archives also enable HTTP/3.
const imageHeaderTimeoutKey = 'imageHeaderTimeout';
const defaultImageHeaderTimeout = Duration(seconds: 15);

/// Shared across nested provider, download and source-config retries. Only
/// ordinary image requests consume attempts, not cache reads or other I/O.
class ImageRequestBudget {
  ImageRequestBudget(this._remaining);

  int _remaining;
  bool get exhausted => _remaining <= 0;
  static ImageRequestBudget? get current =>
      Zone.current[ImageRequestBudget] as ImageRequestBudget?;

  T run<T>(T Function() action) =>
      runZoned(action, zoneValues: {ImageRequestBudget: this});

  bool tryConsume() {
    if (exhausted) return false;
    _remaining--;
    return true;
  }
}

Duration imageHeaderTimeout(RequestOptions options) {
  var timeout = defaultImageHeaderTimeout;
  for (final value in [
    options.connectTimeout,
    options.receiveTimeout,
    options.extra[imageHeaderTimeoutKey],
  ]) {
    if (value is Duration && value > Duration.zero && value < timeout) {
      timeout = value;
    }
  }
  return timeout;
}

enum ImageRequestBlock { certificate, cloudflare, cancelled }

/// Terminal causes take precedence over a transport wrapper. Some source
/// bridges return only the original exception name and message.
ImageRequestBlock? imageRequestBlock(Object error, [int depth = 0]) {
  if (depth > 8) return null;
  // CloudflareException implements DioException and its error is itself.
  if (error is CloudflareException) return ImageRequestBlock.cloudflare;
  if (error is JSError) return _scriptBlock(error.message);
  if (error is rhttp.RhttpInvalidCertificateException) {
    return ImageRequestBlock.certificate;
  }
  if (error is rhttp.RhttpCancelException) return ImageRequestBlock.cancelled;
  if (error is ImageHttp3FallbackFailure) {
    return imageRequestBlock(error.fallbackError, depth + 1) ??
        imageRequestBlock(error.originalError, depth + 1);
  }
  if (error is rhttp.RhttpInterceptorException) {
    return imageRequestBlock(error.error, depth + 1);
  }
  if (error is DioException) {
    if (error.type == DioExceptionType.cancel) {
      return ImageRequestBlock.cancelled;
    }
    if (error.type == DioExceptionType.badCertificate) {
      return ImageRequestBlock.certificate;
    }
    final cause = error.error;
    if (cause != null && !identical(cause, error)) {
      final block = imageRequestBlock(cause, depth + 1);
      if (block != null) return block;
    }
    return _scriptBlock(error.message);
  }
  if (error is rhttp.RhttpConnectionException) {
    return _transportBlock(error.message);
  }
  if (error is rhttp.RhttpUnknownException) {
    return _transportBlock(error.message);
  }
  if (error is TlsException) {
    return _transportBlock(error.message) ??
        (_interrupted(error.message) ? null : ImageRequestBlock.certificate);
  }
  if (error is String || error is Exception) {
    return _scriptBlock(error.toString());
  }
  return null;
}

ImageRequestBlock? _scriptBlock(String? message) {
  if (message == null) return null;
  if (message.contains('CloudflareException') ||
      message.contains('Cloudflare verification required')) {
    return ImageRequestBlock.cloudflare;
  }
  if (message.contains('RhttpInvalidCertificateException') ||
      message.contains('CERTIFICATE_VERIFY_FAILED') ||
      message.contains('DioException [bad certificate]') ||
      message.contains('Certificate validation failed')) {
    return ImageRequestBlock.certificate;
  }
  final lower = message.toLowerCase();
  if (lower.contains('rhttpcancelexception') ||
      lower.contains('request cancelled') ||
      lower.contains('request canceled') ||
      lower.contains('request was cancelled') ||
      lower.contains('request was canceled') ||
      lower == 'cancelled' ||
      lower == 'canceled') {
    return ImageRequestBlock.cancelled;
  }
  return null;
}

ImageRequestBlock? _transportBlock(String message) {
  final lower = message.toLowerCase();
  return lower.contains('certificate') || lower.contains('unknownissuer')
      ? ImageRequestBlock.certificate
      : _scriptBlock(message);
}

/// Never include source messages, request paths, cookies or stack traces.
String imageFailureSummary(Object error) {
  final block = imageRequestBlock(error);
  final status = switch (error) {
    CloudflareException() => 403,
    DioException() => error.response?.statusCode,
    rhttp.RhttpStatusCodeException() => error.statusCode,
    _ => null,
  };
  final reason =
      block?.name ??
      switch (error) {
        DioException() => error.type.name,
        rhttp.RhttpTimeoutException() || TimeoutException() => 'timeout',
        rhttp.RhttpConnectionException() || SocketException() => 'connection',
        FileSystemException() => 'storage',
        _ => 'failed',
      };
  return status == null ? reason : '$reason (HTTP $status)';
}

bool _interrupted(String message) {
  final text = message.toLowerCase();
  return const [
    'connection reset',
    'connectionreset',
    'connection aborted',
    'connectionaborted',
    'unexpected eof',
    'unexpectedeof',
    'unexpected end of file',
    'early eof',
    'tls handshake eof',
    'connection terminated during handshake',
    'forcibly closed by the remote host',
    'connection closed before full header',
  ].any(text.contains);
}

/// Used before a response is returned. Never replay a partially consumed body.
bool isImageSendInterruption(Object error, [int depth = 0]) {
  if (depth > 8 || imageRequestBlock(error) != null) return false;
  if (error is JSError) {
    return isImageSendInterruption(error.message, depth + 1);
  }
  if (error is ImageHttp3FallbackFailure) {
    return isImageSendInterruption(error.originalError, depth + 1) &&
        isImageSendInterruption(error.fallbackError, depth + 1);
  }
  if (error is DioException) {
    if (error.type != DioExceptionType.connectionError &&
        error.type != DioExceptionType.unknown) {
      return false;
    }
    final cause = error.error;
    return cause != null && !identical(cause, error)
        ? isImageSendInterruption(cause, depth + 1)
        : _interrupted(error.message ?? '');
  }
  if (error is rhttp.RhttpInterceptorException) {
    return isImageSendInterruption(error.error, depth + 1);
  }
  if (error is rhttp.RhttpConnectionException) {
    return _interrupted(error.message);
  }
  if (error is rhttp.RhttpUnknownException) return _interrupted(error.message);
  if (error is SocketException) return _interrupted(error.message);
  if (error is HttpException) return _interrupted(error.message);
  if (error is TlsException) return _interrupted(error.message);
  if (error is String || error is Exception) {
    final message = error.toString();
    return (message.contains('RhttpConnectionException') ||
            message.contains('RhttpUnknownException') ||
            message.contains('error sending request')) &&
        _interrupted(message);
  }
  return false;
}

/// Only connection-stage TLS EOF/reset errors qualify, not status/body errors.
bool isImageTlsConnectionInterruption(Object error) {
  if (error is! rhttp.RhttpConnectionException) return false;
  final message = error.message.toLowerCase();
  if (message.contains('certificate') ||
      message.contains('unknownissuer') ||
      message.contains('dns error') ||
      message.contains('dns lookup') ||
      message.contains('failed to lookup address') ||
      message.contains('name resolution')) {
    return false;
  }
  return message.contains('tls handshake eof') ||
      message.contains('connection reset') ||
      message.contains('connectionreset') ||
      message.contains('forcibly closed by the remote host') ||
      (message.contains('handshake') &&
          (message.contains('unexpected eof') ||
              message.contains('unexpectedeof') ||
              message.contains('unexpected end of file') ||
              message.contains('terminated')));
}

Duration imageHttp3HeaderTimeout(
  RequestOptions options,
  rhttp.ClientSettings settings,
) {
  var timeout = const Duration(seconds: 5);
  for (final configured in [
    options.connectTimeout,
    imageHeaderTimeout(options),
    settings.timeoutSettings?.connectTimeout,
  ]) {
    if (configured != null &&
        configured > Duration.zero &&
        configured < timeout) {
      timeout = configured;
    }
  }
  return timeout;
}

/// Retain both failures without adding signed URLs or credentials to diagnostics.
class ImageHttp3FallbackFailure implements Exception {
  const ImageHttp3FallbackFailure({
    required this.originalError,
    required this.fallbackError,
  });

  final Object originalError;
  final Object fallbackError;

  static String _reason(Object error) => switch (imageRequestBlock(error)) {
    ImageRequestBlock.cloudflare => 'CloudflareException',
    ImageRequestBlock.certificate => 'Certificate validation failed',
    ImageRequestBlock.cancelled => 'RhttpCancelException',
    null => error.runtimeType.toString(),
  };

  @override
  String toString() =>
      'Image request failed over TCP/TLS and HTTP/3 '
      '(TCP/TLS: ${_reason(originalError)}, '
      'HTTP/3: ${_reason(fallbackError)})';
}
