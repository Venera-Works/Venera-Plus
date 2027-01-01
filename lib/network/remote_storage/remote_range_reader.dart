import 'dart:async';
import 'dart:io' show HttpDate;
import 'dart:typed_data';

import 'package:venera_plus/network/app_dio.dart';

import 'remote_file_store.dart';
import 'remote_range_cache.dart';
import 'remote_read_scheduler.dart';

/// Reads exact, bounded byte ranges from a remote file.
class RemoteRangeReader {
  RemoteRangeReader({
    required int? size,
    required Future<RemoteLink> Function() link,
    Future<RemoteLink> Function()? refreshLink,
    Dio? dio,
    RemoteReadScheduler? scheduler,
    RemoteRangeCache? cache,
    String? cacheKey,
    String? expectedETag,
    int? expectedModifiedAt,
  }) : _size = size,
       _link = link,
       _refreshLink = refreshLink,
       _dio = dio ?? AppDio(),
       _scheduler = scheduler ?? RemoteReadScheduler(),
       _cache = cache,
       _cacheKey = cacheKey,
       _expectedETag = expectedETag,
       _expectedModifiedAt = expectedModifiedAt,
       _eTag = expectedETag,
       _modifiedAt = expectedModifiedAt {
    if (size != null && size < 0) throw RangeError.value(size, 'size');
    if (expectedETag != null && _strongETag(expectedETag) != expectedETag) {
      throw const FormatException('Invalid strong ETag');
    }
    assert(cache == null || cacheKey != null);
  }

  int? _size;
  int get size => _size ?? (throw StateError('Remote file size is unknown'));
  final Future<RemoteLink> Function() _link;
  final Future<RemoteLink> Function()? _refreshLink;
  final Dio _dio;
  final RemoteReadScheduler _scheduler;
  final RemoteRangeCache? _cache;
  final String? _cacheKey;
  final String? _expectedETag;
  final int? _expectedModifiedAt;
  Future<RemoteLink>? _linkFuture;
  bool _forceLinkRefresh = false;
  // Download validators can differ from directory metadata.
  String? _eTag;
  int? _modifiedAt;
  bool _changed = false;
  bool _supportsRanges = true;

  String? get strongETag => _eTag;
  int? get modifiedAt => _modifiedAt;
  bool get hasChanged => _changed;

  /// 以实际 Range 响应确认长度及可用于 If-Match 的下载 ETag。
  Future<({int size, String? eTag, int? modifiedAt, bool supportsRanges})>
  probe({bool allowWholeFile = false, CancelToken? cancelToken}) async {
    try {
      await _readNetwork(
        0,
        1,
        cancelToken,
        RemoteReadContext.current,
        (chunks) => chunks.drain<void>(),
        probe: true,
        allowWholeFile: allowWholeFile,
      );
    } on RemoteStorageException catch (error) {
      _invalidateOnChange(error);
      rethrow;
    }
    return (
      size: size,
      eTag: _eTag,
      modifiedAt: _modifiedAt,
      supportsRanges: _supportsRanges,
    );
  }

  /// 在同一个响应中读取原件，等待消费者处理完一段再继续读取。
  Future<void> readWholeFile(
    Future<void> Function(Uint8List) consume, {
    bool allowWholeFile = false,
    CancelToken? cancelToken,
  }) async {
    _checkCancelled(cancelToken);
    if (_changed) _fileChanged();
    if (size == 0) return;
    if (!allowWholeFile) {
      // 归档仍由单次响应提供全部字节，等待写入退出后再释放传输队列。
      return streamRange(0, size, consume, cancelToken: cancelToken);
    }
    await _readNetwork(0, size, cancelToken, RemoteReadContext.current, (
      chunks,
    ) async {
      await for (final chunk in chunks) {
        await consume(chunk);
      }
    }, allowWholeFile: allowWholeFile);
  }

  void _checkRange(int offset, int length, CancelToken? cancelToken) {
    if (offset < 0 || offset > size) {
      throw RangeError.range(offset, 0, size, 'offset');
    }
    if (length < 0 || length > size - offset) {
      throw RangeError.range(length, 0, size - offset, 'length');
    }
    _checkCancelled(cancelToken);
    if (_changed) _fileChanged();
  }

  void _invalidateOnChange(RemoteStorageException error) {
    if (error.code != 'remote_file_changed') return;
    _changed = true;
    if (_cacheKey != null) _cache?.invalidate(_cacheKey);
  }

  /// 逐段交付一个严格的 206 响应，由调用方管理缓存和已写入的部分。
  Future<void> streamRange(
    int offset,
    int length,
    Future<void> Function(Uint8List) consume, {
    CancelToken? cancelToken,
  }) async {
    _checkRange(offset, length, cancelToken);
    if (length == 0) return;
    try {
      await _readNetwork(
        offset,
        length,
        cancelToken,
        RemoteReadContext.current,
        (chunks) async {
          await for (final chunk in chunks) {
            _checkCancelled(cancelToken);
            if (_changed) _fileChanged();
            await consume(chunk);
          }
          if (_changed) _fileChanged();
        },
        streaming: true,
      );
    } on RemoteStorageException catch (error) {
      _invalidateOnChange(error);
      rethrow;
    }
  }

  Future<Uint8List> read(
    int offset,
    int length, {
    CancelToken? cancelToken,
  }) async {
    _checkRange(offset, length, cancelToken);
    if (length == 0) return Uint8List(0);
    final context = RemoteReadContext.current;
    Future<Uint8List> load(CancelToken? token, RemoteReadContext priority) =>
        _readNetwork(offset, length, token, priority, (chunks) async {
          final bytes = Uint8List(length);
          var received = 0;
          await for (final chunk in chunks) {
            bytes.setRange(received, received + chunk.length, chunk);
            received += chunk.length;
          }
          return bytes;
        });

    try {
      if (_cache != null) {
        return await _cache.read(
          _cacheKey!,
          offset,
          length,
          cancelToken: cancelToken,
          context: context,
          load: load,
        );
      }
      return await load(cancelToken, context);
    } on RemoteStorageException catch (error) {
      _invalidateOnChange(error);
      rethrow;
    }
  }

  Future<T> _readNetwork<T>(
    int offset,
    int length,
    CancelToken? cancelToken,
    RemoteReadContext context,
    Future<T> Function(Stream<Uint8List>) consume, {
    bool probe = false,
    bool allowWholeFile = false,
    bool streaming = false,
  }) async {
    var refreshed = false;
    var rateLimitRetries = 0;
    var consuming = false;
    while (true) {
      _checkCancelled(cancelToken);
      try {
        return await _scheduler.run(
          () => _readAttempt(
            offset,
            length,
            cancelToken,
            rateLimitRetries,
            (chunks) {
              consuming = true;
              return consume(chunks);
            },
            probe: probe,
            allowWholeFile: allowWholeFile,
            streaming: streaming,
          ),
          cancelToken: cancelToken,
          context: context,
          waitForActiveOnCancel: streaming,
        );
      } on DioException catch (error) {
        _checkCancelled(cancelToken);
        // 只重试响应头阶段的失败，不能重放已交付给调用方的数据。
        if (consuming || CancelToken.isCancel(error)) rethrow;
        final status = error.response?.statusCode;
        if (status == 429 && rateLimitRetries < 2) {
          rateLimitRetries++;
          continue;
        }
        if ((status == 401 || status == 403) && !refreshed) {
          refreshed = true;
          _linkFuture = null;
          _forceLinkRefresh = true;
          continue;
        }
        if (status == 200) {
          throw RemoteStorageException(
            'The server does not support bounded range reads',
            code: 'range_not_supported',
            cause: error,
          );
        }
        if (status == 412 || status == 416) {
          throw RemoteStorageException(
            'The remote file changed; reopen the archive',
            code: 'remote_file_changed',
            cause: error,
          );
        }
        if (status != null) {
          throw RemoteStorageException(
            'The range request failed (HTTP $status)',
            code: '$status',
            cause: error,
          );
        }
        rethrow;
      }
    }
  }

  Future<T> _readAttempt<T>(
    int offset,
    int length,
    CancelToken? cancelToken,
    int rateLimitAttempt,
    Future<T> Function(Stream<Uint8List>) consume, {
    required bool probe,
    required bool allowWholeFile,
    required bool streaming,
  }) async {
    final currentLink = await _resolveLink(cancelToken);
    _checkCancelled(cancelToken);
    if (_changed) _fileChanged();
    final requestToken = CancelToken();
    var active = true;
    final tokenReference = WeakReference(requestToken);
    cancelToken?.whenCancel.then((error) {
      final token = tokenReference.target;
      if (active && token != null && !token.isCancelled) {
        token.cancel(error.error);
      }
    });
    final headers = <String, dynamic>{...currentLink.headers};
    headers.removeWhere(
      (name, _) => const {
        'range',
        'accept-encoding',
        'if-range',
        'if-match',
        'if-unmodified-since',
      }.contains(name.toLowerCase()),
    );
    headers['Range'] = 'bytes=$offset-${offset + length - 1}';
    headers['Accept-Encoding'] = 'identity';
    if (_eTag != null) {
      headers['If-Match'] = _eTag;
    } else if (_modifiedAt != null) {
      headers['If-Unmodified-Since'] = HttpDate.format(
        DateTime.fromMillisecondsSinceEpoch(_modifiedAt! * 1000, isUtc: true),
      );
    }

    StreamIterator<Uint8List>? body;
    try {
      final response = await _dio.get<ResponseBody>(
        currentLink.url,
        cancelToken: requestToken,
        options: Options(
          headers: headers,
          responseType: ResponseType.stream,
          // Reject full responses before consuming their body.
          validateStatus: (status) =>
              status == 206 ||
              probe && status == 416 ||
              allowWholeFile && status == 200,
          receiveDataWhenStatusError: false,
        ),
      );
      if (response.data == null) {
        throw const RemoteStorageException(
          'The range response has no body',
          code: 'invalid_range_response',
        );
      }
      body = StreamIterator(response.data!.stream);
      if (response.statusCode == 416) {
        final range = _header(response.headers, 'content-range');
        if (range?.toLowerCase() != 'bytes */0' ||
            (_size != null && _size != 0)) {
          _fileChanged();
        }
        _checkCancelled(cancelToken);
        _size = 0;
        return await consume(const Stream.empty());
      }
      if (response.statusCode == 200) {
        final contentLength = _validateContentHeaders(
          response.headers,
          expectedLength: probe ? _size : length,
          requirePinnedVersion: probe,
        );
        if (probe) {
          final knownSize = contentLength ?? _size;
          _size = knownSize ?? await _countBody(body, cancelToken);
          _supportsRanges = false;
          _checkCancelled(cancelToken);
          return await consume(const Stream.empty());
        }
        final result = await consume(_checkedBody(body, length, cancelToken));
        active = false;
        _checkCancelled(cancelToken);
        return result;
      }
      final total = _validateRange(response.headers, offset, length);
      _validateContentHeaders(
        response.headers,
        expectedLength: length,
        requirePinnedVersion: probe || streaming,
      );
      final result = await consume(_checkedBody(body, length, cancelToken));
      active = false;
      _checkCancelled(cancelToken);
      if (probe) _size = total;
      return result;
    } on DioException catch (error) {
      if (body == null && error.response?.statusCode == 429) {
        // Set the shared deadline before releasing this request's slot.
        final values = error.response?.headers['retry-after'];
        await _scheduler.defer(
          retryAfter: values?.length == 1 ? values!.single : null,
          attempt: rateLimitAttempt,
        );
      }
      rethrow;
    } finally {
      if (active) {
        active = false;
        if (!requestToken.isCancelled) {
          requestToken.cancel('Range read aborted');
        }
      }
      await body?.cancel();
    }
  }

  Future<int> _countBody(
    StreamIterator<Uint8List> body,
    CancelToken? cancelToken,
  ) async {
    var size = 0;
    while (await body.moveNext()) {
      _checkCancelled(cancelToken);
      size += body.current.length;
    }
    return size;
  }

  Stream<Uint8List> _checkedBody(
    StreamIterator<Uint8List> body,
    int length,
    CancelToken? cancelToken,
  ) async* {
    var received = 0;
    while (await body.moveNext()) {
      _checkCancelled(cancelToken);
      final chunk = body.current;
      if (chunk.length > length - received) {
        throw const RemoteStorageException(
          'The range response exceeds the requested length',
          code: 'invalid_range_response',
        );
      }
      received += chunk.length;
      yield chunk;
    }
    if (received != length) {
      throw const RemoteStorageException(
        'The range response is truncated',
        code: 'invalid_range_response',
      );
    }
  }

  Future<RemoteLink> _resolveLink(CancelToken? cancelToken) async {
    final pending = _linkFuture ??= (_forceLinkRefresh
        ? _refreshLink ?? _link
        : _link)();
    try {
      if (cancelToken == null) return await pending;
      return await Future.any([
        pending,
        cancelToken.whenCancel.then<RemoteLink>((error) => throw error),
      ]);
    } catch (_) {
      if (identical(_linkFuture, pending) && cancelToken?.isCancelled != true) {
        _linkFuture = null;
      }
      rethrow;
    }
  }

  int _validateRange(Headers headers, int offset, int length) {
    final range = _header(headers, 'content-range');
    final match = range == null
        ? null
        : RegExp(
            r'^bytes ([0-9]+)-([0-9]+)/([0-9]+)$',
            caseSensitive: false,
          ).firstMatch(range);
    if (match == null ||
        int.tryParse(match[1]!) != offset ||
        int.tryParse(match[2]!) != offset + length - 1) {
      throw const RemoteStorageException(
        'The server returned an invalid Content-Range',
        code: 'invalid_range_response',
      );
    }
    final total = int.tryParse(match[3]!);
    if (_size != null && total != _size) {
      _fileChanged();
    }
    if (total == null || total < offset + length) {
      throw const RemoteStorageException(
        'The server returned an invalid Content-Range',
        code: 'invalid_range_response',
      );
    }
    return total;
  }

  int? _validateContentHeaders(
    Headers headers, {
    required int? expectedLength,
    required bool requirePinnedVersion,
  }) {
    final length = _header(headers, 'content-length');
    final contentLength = length == null ? null : int.tryParse(length);
    if (length != null &&
        (contentLength == null ||
            contentLength < 0 ||
            (expectedLength != null && contentLength != expectedLength))) {
      throw const RemoteStorageException(
        'The range Content-Length does not match the request',
        code: 'invalid_range_response',
      );
    }
    final encoding = _header(headers, 'content-encoding');
    if (encoding != null && encoding.toLowerCase() != 'identity') {
      throw const RemoteStorageException(
        'The server encoded the byte range',
        code: 'invalid_range_response',
      );
    }
    final responseETag = _strongETag(_header(headers, 'etag'));
    final requiredETag = requirePinnedVersion ? _eTag : _expectedETag;
    if (requiredETag != null && responseETag != requiredETag) _fileChanged();
    if (_eTag != null && responseETag != null) {
      if (responseETag != _eTag) _fileChanged();
      return contentLength;
    }
    final modified = _header(headers, 'last-modified');
    int? responseModifiedAt;
    if (modified != null) {
      try {
        responseModifiedAt =
            HttpDate.parse(modified).millisecondsSinceEpoch ~/ 1000;
      } on Exception {
        throw const RemoteStorageException(
          'The server returned an invalid Last-Modified',
          code: 'invalid_range_response',
        );
      }
    }
    final requiredModifiedAt = requirePinnedVersion
        ? _modifiedAt
        : _expectedModifiedAt;
    if (requiredModifiedAt != null &&
        responseModifiedAt != requiredModifiedAt) {
      _fileChanged();
    }
    if (_modifiedAt != null &&
        responseModifiedAt != null &&
        _modifiedAt != responseModifiedAt) {
      _fileChanged();
    }
    if (_expectedModifiedAt == null) _eTag ??= responseETag;
    _modifiedAt ??= responseModifiedAt;
    return contentLength;
  }

  static String? _header(Headers headers, String name) {
    final values = headers[name];
    if (values == null) return null;
    if (values.length != 1 || values.single.trim().isEmpty) {
      throw RemoteStorageException(
        'The server returned an invalid $name header',
        code: 'invalid_range_response',
      );
    }
    return values.single.trim();
  }

  static String? _strongETag(String? value) {
    final tag = value?.trim();
    return tag != null && RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$').hasMatch(tag)
        ? tag
        : null;
  }

  static Never _fileChanged() => throw const RemoteStorageException(
    'The remote file changed; reopen the archive',
    code: 'remote_file_changed',
  );

  static void _checkCancelled(CancelToken? token) {
    if (token?.isCancelled == true) throw token!.cancelError!;
  }
}
