import 'dart:async'
    show
        Completer,
        Future,
        StreamController,
        Timer,
        scheduleMicrotask,
        unawaited;
import 'dart:io' show FileSystemException;
import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui show Codec;
import 'dart:ui';
import 'package:dio/dio.dart' show CancelToken, DioException;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/reader_diagnostics.dart';
import 'package:venera_plus/foundation/missing_download_page.dart';
import 'package:venera_plus/network/image_http3_fallback.dart';
import 'package:venera_plus/network/images.dart' show EmptyImageResponse;
import 'package:venera_plus/network/remote_storage/remote_file_store.dart';

abstract class BaseImageProvider<T extends BaseImageProvider<T>>
    extends ImageProvider<T> {
  const BaseImageProvider();

  static final Expando<Future<void>> _cancelSignals = Expando<Future<void>>();

  static Future<void> cancelSignalOf(void Function() checkStop) {
    return _cancelSignals[checkStop] ?? Completer<void>().future;
  }

  @visibleForTesting
  static Future<void> debugWaitForRetryDelay(
    Duration duration,
    Future<void> cancelSignal,
  ) {
    return _waitForRetryDelay(duration, cancelSignal);
  }

  static Future<void> _waitForRetryDelay(
    Duration duration,
    Future<void> cancelSignal,
  ) {
    final delay = Completer<void>();
    final timer = Timer(duration, delay.complete);
    return Future.any([delay.future, cancelSignal]).whenComplete(timer.cancel);
  }

  static const int maxImagePixel = 2560 * 1440;

  @protected
  TargetImageSize getTargetSize(int width, int height) {
    // ignore invalid size
    if (width <= 0 || height <= 0) {
      return TargetImageSize(width: width, height: height);
    }
    // ignore too wide or too tall image
    final imageRatio = width / height;
    if (imageRatio > 2 || imageRatio < 0.5) {
      return TargetImageSize(width: width, height: height);
    }
    // resize if too large
    if (width * height > maxImagePixel) {
      final ratio = sqrt(maxImagePixel / (width * height));
      return TargetImageSize(
        width: (width * ratio).round(),
        height: (height * ratio).round(),
      );
    }
    return TargetImageSize(width: width, height: height);
  }

  @override
  ImageStreamCompleter loadImage(T key, ImageDecoderCallback decode) {
    final chunkEvents = StreamController<ImageChunkEvent>();
    final stopCompleter = Completer<void>();
    void stopLoading() {
      if (!stopCompleter.isCompleted) stopCompleter.complete();
    }

    chunkEvents.onCancel = stopLoading;
    late final _BaseImageStreamCompleter completer;
    var evicted = false;
    void evict() {
      if (evicted) return;
      evicted = true;
      if (identical(completer.cachedCompleter(), completer)) {
        PaintingBinding.instance.imageCache.evict(completer.cacheKey);
      }
    }

    completer = _BaseImageStreamCompleter(
      cacheKey: key,
      codec: _loadBufferAsync(
        chunkEvents,
        decode,
        stopCompleter,
        evict,
        (bytes) => onDecodedBytes(completer, bytes),
      ),
      chunkEvents: chunkEvents,
      onAbandoned: () {
        stopLoading();
        evict();
      },
      informationCollector: () sync* {
        yield DiagnosticsProperty<ImageProvider>(
          'Image provider: $this \n Image key: $key',
          this,
          style: DiagnosticsTreeStyle.errorProperty,
        );
      },
    );
    return completer;
  }

  Future<ui.Codec> _loadBufferAsync(
    StreamController<ImageChunkEvent> chunkEvents,
    ImageDecoderCallback decode,
    Completer<void> stopCompleter,
    VoidCallback evict,
    void Function(Uint8List) decoded,
  ) async {
    try {
      int retryTime = 1;
      final budget = ImageRequestBudget.current ?? ImageRequestBudget(4);

      void checkStop() {
        if (stopCompleter.isCompleted) {
          throw const _ImageLoadingStopException();
        }
      }

      BaseImageProvider._cancelSignals[checkStop] = stopCompleter.future;

      Uint8List? data;
      var emptyRetries = 0;

      while (data == null && !stopCompleter.isCompleted) {
        try {
          final loaded = await budget.run(() => load(chunkEvents, checkStop));
          checkStop();
          if (loaded.isEmpty) throw const EmptyImageResponse();
          data = loaded;
        } on _ImageLoadingStopException {
          rethrow;
        } on EmptyImageResponse {
          checkStop();
          if (emptyRetries++ >= 2) throw const _EmptyImageDataException();
          await _waitForRetryDelay(
            Duration(milliseconds: 150 * emptyRetries),
            stopCompleter.future,
          );
        } catch (e) {
          checkStop();
          if (budget.exhausted ||
              imageRequestBlock(e) != null ||
              e is MissingDownloadPage ||
              e is StateError ||
              (e is DioException && CancelToken.isCancel(e)) ||
              (e is RemoteStorageException &&
                  (e.isNotFound ||
                      e.isRateLimited ||
                      e.isAuthorizationFailure ||
                      e.code == 'timeout'))) {
            rethrow;
          }
          // Local IO already has bounded retries. Network cache failures keep
          // the existing retry policy.
          if (e is FileSystemException && !retryFileSystemErrors) rethrow;
          final message = e.toString();
          if (message.contains('Comic source not found') ||
              message.toLowerCase().contains('object not found') ||
              message.contains('Invalid Status Code: 404') ||
              message.contains('Invalid Status Code: 403')) {
            rethrow;
          }
          if (message.contains('handshake') && !isImageSendInterruption(e)) {
            if (retryTime < 5) {
              retryTime = 5;
            }
          }
          retryTime <<= 1;
          if (retryTime > (1 << 3)) {
            rethrow;
          }
          await _waitForRetryDelay(
            Duration(seconds: retryTime),
            stopCompleter.future,
          );
        }
      }

      checkStop();

      final bytes = data!;
      final diagnostics = ReaderDiagnostics.current;
      final codecSpan = diagnostics?.beginImageSpan(
        hashCode,
        ReaderDiagnosticStage.codecInitWait,
      );
      try {
        final buffer = await ImmutableBuffer.fromUint8List(bytes);
        if (stopCompleter.isCompleted) {
          buffer.dispose();
          checkStop();
        }
        final codec = await decode(
          buffer,
          getTargetSize: enableResize ? getTargetSize : null,
        );
        if (stopCompleter.isCompleted) {
          codec.dispose();
          checkStop();
        }
        decoded(bytes);
        codecSpan?.finish(bytes: bytes.length);
        unawaited(
          cacheImageAfterDecoding().catchError((Object error, StackTrace _) {
            Log.warning('Image cache', imageFailureSummary(error));
          }),
        );
        return diagnostics == null
            ? codec
            : ReaderDiagnosticCodec(codec, diagnostics, hashCode);
      } on _ImageLoadingStopException {
        codecSpan?.finish(success: false);
        rethrow;
      } catch (e) {
        codecSpan?.finish(success: false);
        await evictDiskCache();
        if (bytes.length < 2 * 1024) {
          // data is too short, it's likely that the data is text, not image
          try {
            var text = const Utf8Codec(
              allowMalformed: false,
            ).decoder.convert(bytes);
            throw Exception("Expected image data, but got text: $text");
          } catch (e) {
            // ignore
          }
        }
        rethrow;
      }
    } on _ImageLoadingStopException {
      scheduleMicrotask(evict);
      rethrow;
    } catch (e) {
      scheduleMicrotask(evict);
      Log.error("Image Loading", imageFailureSummary(e));
      rethrow;
    } finally {
      chunkEvents.close();
    }
  }

  Future<Uint8List> load(
    StreamController<ImageChunkEvent> chunkEvents,
    void Function() checkStop,
  );

  /// The exact input accepted by this stream's codec, including user scripts.
  @protected
  void onDecodedBytes(ImageStreamCompleter stream, Uint8List bytes) {}

  /// Persist completed image data only after the decoder accepts it.
  @protected
  Future<void> cacheImageAfterDecoding() async {}

  @protected
  Future<void> evictDiskCache() => CacheManager().delete(diskCacheKey);

  String get key;

  /// Key used for disk cache operations (e.g. deletion on decode failure).
  /// Defaults to [key]. Subclasses may override this to return their disk cache key.
  String get diskCacheKey => key;

  @override
  bool operator ==(Object other) {
    return other is BaseImageProvider<T> && key == other.key;
  }

  @override
  int get hashCode => key.hashCode;

  @override
  String toString() {
    return "$runtimeType($key)";
  }

  bool get enableResize => false;

  bool get retryFileSystemErrors => true;
}

/// 用缩放后的缓存键跟踪待加载项，离屏的缩略图仍可取消。
class CancellableResizeImage extends ResizeImage {
  const CancellableResizeImage(
    super.imageProvider, {
    super.width,
    super.height,
  });

  @override
  ImageStreamCompleter loadImage(
    ResizeImageKey key,
    ImageDecoderCallback decode,
  ) {
    // ResizeImage 默认注册的错误监听会按键无条件淘汰缓存，可能误杀同键新流；
    // 缓存淘汰统一由 _BaseImageStreamCompleter 按实例身份接管。
    final completer = _BaseImageStreamCompleter._suppressingEphemeralErrors(
      () => super.loadImage(key, decode),
    );
    if (completer is _BaseImageStreamCompleter) completer.cacheKey = key;
    return completer;
  }
}

class _BaseImageStreamCompleter extends MultiFrameImageStreamCompleter {
  _BaseImageStreamCompleter({
    required this.cacheKey,
    required this.chunkEvents,
    required this.onAbandoned,
    required super.codec,
    super.informationCollector,
  }) : super(scale: 1.0, chunkEvents: chunkEvents.stream);

  static bool _suppressingEphemeral = false;

  static T _suppressingEphemeralErrors<T>(T Function() body) {
    final previous = _suppressingEphemeral;
    _suppressingEphemeral = true;
    try {
      return body();
    } finally {
      _suppressingEphemeral = previous;
    }
  }

  Object cacheKey;
  final StreamController<ImageChunkEvent> chunkEvents;
  final VoidCallback onAbandoned;
  final _loadingListeners = <ImageStreamListener>[];
  bool _abandoned = false;

  ImageStreamCompleter? cachedCompleter() {
    final cache = PaintingBinding.instance.imageCache;
    if (!cache.statusForKey(cacheKey).tracked) return null;
    return cache.putIfAbsent(cacheKey, () => this);
  }

  void _evictIfCurrent() {
    if (identical(cachedCompleter(), this)) {
      PaintingBinding.instance.imageCache.evict(cacheKey);
    }
  }

  @override
  void addEphemeralErrorListener(ImageErrorListener listener) {
    if (_suppressingEphemeral) return;
    super.addEphemeralErrorListener(listener);
  }

  @override
  void addListener(ImageStreamListener listener) {
    if (!chunkEvents.isClosed) _loadingListeners.add(listener);
    super.addListener(listener);
  }

  @override
  void removeListener(ImageStreamListener listener) {
    final hadExternalListener = _loadingListeners.length > 1;
    final removed = _loadingListeners.remove(listener);
    super.removeListener(listener);
    if (!removed ||
        !hadExternalListener ||
        _loadingListeners.length > 1 ||
        chunkEvents.isClosed) {
      return;
    }

    final cache = PaintingBinding.instance.imageCache;
    if (!cache.statusForKey(cacheKey).pending) return;
    // 等待同一轮界面更新中重新挂上的监听器，只取消仍由缓存单独持有的加载。
    scheduleMicrotask(() {
      if (!chunkEvents.isClosed &&
          _loadingListeners.length <= 1 &&
          cache.statusForKey(cacheKey).pending &&
          identical(cachedCompleter(), this)) {
        _abandoned = true;
        onAbandoned();
      }
    });
  }

  @override
  void reportError({
    DiagnosticsNode? context,
    required Object exception,
    StackTrace? stack,
    InformationCollector? informationCollector,
    bool silent = false,
  }) {
    if (_abandoned && exception is _ImageLoadingStopException) return;
    // 仅在仍是当前缓存持有者时淘汰缓存，同时始终通知本流自身的外部监听者。
    scheduleMicrotask(_evictIfCurrent);
    super.reportError(
      context: context,
      exception: exception,
      stack: stack,
      informationCollector: informationCollector,
      silent: silent,
    );
  }
}

typedef FileDecoderCallback = Future<ui.Codec> Function(Uint8List);

class _ImageLoadingStopException implements Exception {
  const _ImageLoadingStopException();
}

class _EmptyImageDataException implements Exception {
  const _EmptyImageDataException();

  @override
  String toString() => 'Empty image data after 3 attempts';
}
