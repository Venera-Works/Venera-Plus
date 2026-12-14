import 'dart:async' show Completer, Future, FutureOr, StreamController;
import 'dart:collection';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/network/images.dart';
import 'base_image_provider.dart';
import 'cover_image_cache.dart';
import 'thumbnail_cache_version.dart';
import 'cached_image.dart' as image_provider;

typedef _FallbackRegistration = ({
  String diskCacheKey,
  String fallbackKey,
  int versionNumber,
  List<WeakReference<CachedImageProvider>> refs,
});

class CachedImageProvider
    extends BaseImageProvider<image_provider.CachedImageProvider> {
  /// Image provider for normal image.
  ///
  /// [url] is the url of the image. Local file path is also supported.
  CachedImageProvider(
    this.url, {
    this.headers,
    this.sourceKey,
    this.cid,
    this.fallback,
    this.fallbackKey,
    ThumbnailCacheVersion? version,
  }) : _version = version ?? ThumbnailCacheVersion.of(url, sourceKey);

  final String url;

  final Map<String, String>? headers;

  final String? sourceKey;

  final String? cid;
  final ThumbnailCacheVersion _version;

  final FutureOr<Uint8List?> Function()? fallback;
  final String? fallbackKey;

  static final _fallbackProvidersByFallbackKey =
      <String, Map<String, _FallbackRegistration>>{};
  static final _fallbackProvidersByDiskKey =
      <String, Map<String, _FallbackRegistration>>{};
  static int _fallbackRegistrationsSinceSweep = 0;

  static void _registerFallbackProvider(CachedImageProvider provider) {
    final fbKey = provider.fallbackKey;
    if (fbKey == null) return;
    if (++_fallbackRegistrationsSinceSweep >= 64) {
      _fallbackRegistrationsSinceSweep = 0;
      _sweepDeadFallbackRegistrations();
    }
    final providerKey = provider.key;
    final diskKey = provider.diskCacheKey;
    _pruneDeadFrom(_fallbackProvidersByFallbackKey[fbKey]);
    _pruneDeadFrom(_fallbackProvidersByDiskKey[diskKey]);
    final fbBucket = _fallbackProvidersByFallbackKey.putIfAbsent(
      fbKey,
      () => {},
    );
    if (fbBucket[providerKey] case final existing?) {
      if (!existing.refs.any((ref) => identical(ref.target, provider))) {
        existing.refs.add(WeakReference(provider));
      }
      return;
    }
    final reg = (
      diskCacheKey: diskKey,
      fallbackKey: fbKey,
      versionNumber: provider._version.number,
      refs: [WeakReference(provider)],
    );
    fbBucket[providerKey] = reg;
    final diskBucket = _fallbackProvidersByDiskKey.putIfAbsent(
      diskKey,
      () => {},
    );
    diskBucket[providerKey] = reg;
  }

  static CachedImageProvider? _pruneDeadReferences(_FallbackRegistration reg) {
    CachedImageProvider? live;
    reg.refs.removeWhere((ref) {
      final target = ref.target;
      if (target == null) return true;
      live ??= target;
      return false;
    });
    return live;
  }

  static void _pruneDeadFrom(Map<String, _FallbackRegistration>? bucket) {
    if (bucket == null) return;
    final dead = bucket.entries
        .where((entry) => _pruneDeadReferences(entry.value) == null)
        .toList(growable: false);
    for (final entry in dead) {
      _removeRegistration(entry);
    }
  }

  static void _sweepDeadFallbackRegistrations() {
    final buckets = _fallbackProvidersByFallbackKey.values.toList(
      growable: false,
    );
    for (final bucket in buckets) {
      _pruneDeadFrom(bucket);
    }
  }

  static void _removeRegistration(
    MapEntry<String, _FallbackRegistration> entry,
  ) {
    _removeFromBucket(
      _fallbackProvidersByFallbackKey,
      entry.value.fallbackKey,
      entry.key,
    );
    _removeFromBucket(
      _fallbackProvidersByDiskKey,
      entry.value.diskCacheKey,
      entry.key,
    );
  }

  static void _removeFromBucket(
    Map<String, Map<String, _FallbackRegistration>> index,
    String bucketKey,
    String providerKey,
  ) {
    final bucket = index[bucketKey];
    if (bucket == null) return;
    bucket.remove(providerKey);
    if (bucket.isEmpty) index.remove(bucketKey);
  }

  static Future<void> evictFallbackKey(String fallbackKey) =>
      _evictFallbackRegistrations(_fallbackProvidersByFallbackKey[fallbackKey]);

  static Future<void> evictFallbackVariants({
    required String url,
    String? sourceKey,
    String? cid,
    ThumbnailCacheVersion? version,
  }) => _evictFallbackRegistrations(
    _fallbackProvidersByDiskKey[_diskCacheKeyOf(url, sourceKey, cid)],
    maxVersion: version?.number,
  );

  static Future<void> _evictFallbackRegistrations(
    Map<String, _FallbackRegistration>? bucket, {
    int? maxVersion,
  }) async {
    if (bucket == null) return;
    final matched = <MapEntry<String, _FallbackRegistration>>[];
    final live = <CachedImageProvider>[];
    for (final entry in bucket.entries) {
      final reg = entry.value;
      final provider = _pruneDeadReferences(reg);
      if (provider != null &&
          maxVersion != null &&
          reg.versionNumber > maxVersion) {
        continue;
      }
      matched.add(entry);
      if (provider != null) live.add(provider);
    }
    for (final entry in matched) {
      _removeRegistration(entry);
    }
    if (live.isEmpty) return;
    await Future.wait([for (final provider in live) evictComicCover(provider)]);
  }

  @visibleForTesting
  static int debugFallbackRegistrationCount({
    String? fallbackKey,
    String? diskCacheKey,
  }) {
    if (fallbackKey != null) {
      _pruneDeadFrom(_fallbackProvidersByFallbackKey[fallbackKey]);
      return _fallbackProvidersByFallbackKey[fallbackKey]?.length ?? 0;
    }
    if (diskCacheKey != null) {
      _pruneDeadFrom(_fallbackProvidersByDiskKey[diskCacheKey]);
      return _fallbackProvidersByDiskKey[diskCacheKey]?.length ?? 0;
    }
    _sweepDeadFallbackRegistrations();
    var count = 0;
    for (final bucket in _fallbackProvidersByFallbackKey.values) {
      count += bucket.length;
    }
    return count;
  }

  @visibleForTesting
  static bool debugDropFallbackReference(CachedImageProvider provider) {
    final registration =
        _fallbackProvidersByFallbackKey[provider.fallbackKey]?[provider.key];
    if (registration == null) return false;
    final refs = registration.refs;
    final index = refs.indexWhere((ref) => identical(ref.target, provider));
    if (index < 0) return false;
    // 模拟对象已回收后仍待清理的双索引登记。
    refs.removeAt(index);
    return true;
  }

  @visibleForTesting
  static void debugClearFallbackRegistrations() {
    _fallbackProvidersByFallbackKey.clear();
    _fallbackProvidersByDiskKey.clear();
    _fallbackRegistrationsSinceSweep = 0;
  }

  static int loadingCount = 0;

  static const _kMaxLoadingCount = 8;

  static final _thumbnailLoadSlots = _AsyncSemaphore(_kMaxLoadingCount + 1);
  static final _remoteThumbnailLoadSlots = <String, _AsyncSemaphore>{};

  @visibleForTesting
  static Future<T> debugRunWithThumbnailSlot<T>(
    Future<T> Function() task, {
    void Function()? checkStop,
  }) {
    return _runWithThumbnailSlot(task, checkStop: checkStop);
  }

  static Future<T> _runWithThumbnailSlot<T>(
    Future<T> Function() task, {
    Future<void>? cancelSignal,
    void Function()? checkStop,
  }) {
    return _thumbnailLoadSlots.run(
      () async {
        loadingCount++;
        try {
          return await task();
        } finally {
          loadingCount--;
        }
      },
      cancelSignal: cancelSignal,
      checkStop: checkStop,
    );
  }

  @override
  Future<Uint8List> load(chunkEvents, checkStop) {
    _registerFallbackProvider(this);
    return _loadBytes(
      version: _version,
      chunkEvents: chunkEvents,
      checkStop: checkStop,
      allowEmpty: true, // 本地文件的空字节由 BaseImageProvider 重试。
    );
  }

  /// 读取原始图片字节，不解码也不缩放。
  Future<Uint8List> loadOriginalBytes() async {
    while (true) {
      final version = ThumbnailCacheVersion.of(url, sourceKey);
      try {
        final data = await _loadBytes(version: version, allowEmpty: false);
        version.ensureCurrent(url, sourceKey);
        return data;
      } on StaleThumbnailRequest {
        // 等待替换完成，再读取当前版本的原图。
      }
    }
  }

  Future<Uint8List> _loadBytes({
    required ThumbnailCacheVersion version,
    StreamController<ImageChunkEvent>? chunkEvents,
    void Function()? checkStop,
    required bool allowEmpty,
  }) async {
    final cancelSignal = checkStop == null
        ? null
        : BaseImageProvider.cancelSignalOf(checkStop);
    void checkRequest() {
      checkStop?.call();
      version.ensureCurrent(url, sourceKey);
    }

    checkRequest();
    if (version.pendingUpdate case final pending?) {
      await Future.any([pending, ?cancelSignal]);
      checkRequest();
    }

    if (url.startsWith('file://')) {
      return _loadWithFallback(() async {
        final data = await File(url.substring(7)).readAsBytes();
        if (allowEmpty || data.isNotEmpty) return data;
        throw 'Error: Empty response body.';
      }, checkRequest);
    }

    Future<Uint8List> loadImage() => _loadImage(
      version: version,
      chunkEvents: chunkEvents,
      checkStop: checkRequest,
      cancelSignal: cancelSignal,
    );

    final source = sourceKey;
    if (source == null ||
        (source != 'webdav_library' && !source.startsWith('remote_library_'))) {
      return _runWithThumbnailSlot(
        () => _loadWithFallback(loadImage, checkRequest),
        cancelSignal: cancelSignal,
        checkStop: checkRequest,
      );
    }

    return _loadWithFallback(() async {
      final cache = await CacheManager().findCache(
        diskCacheKey,
        requireNonEmpty: true,
      );
      checkRequest();
      if (cache != null) {
        final cached = await cache.readAsBytes();
        checkRequest();
        if (cached.isNotEmpty) return cached;
      }

      // 同一云端库先排自己的队，避免批量慢封面占满全局槽位。
      final slots = _remoteThumbnailLoadSlots.putIfAbsent(
        source,
        () => _AsyncSemaphore(3),
      );
      return slots.run(
        () => _runWithThumbnailSlot(
          loadImage,
          cancelSignal: cancelSignal,
          checkStop: checkRequest,
        ),
        cancelSignal: cancelSignal,
        checkStop: checkRequest,
      );
    }, checkRequest);
  }

  Future<Uint8List> _loadWithFallback(
    Future<Uint8List> Function() load,
    VoidCallback checkRequest,
  ) async {
    checkRequest();
    try {
      final data = await load();
      checkRequest();
      return data;
    } catch (_) {
      checkRequest();
      if (fallback case final loadFallback?) {
        try {
          final fallbackImage = await loadFallback();
          checkRequest();
          if (fallbackImage != null && fallbackImage.isNotEmpty) {
            return fallbackImage;
          }
        } catch (_) {
          checkRequest();
          rethrow;
        }
      }
      rethrow;
    }
  }

  Future<Uint8List> _loadImage({
    required ThumbnailCacheVersion version,
    StreamController<ImageChunkEvent>? chunkEvents,
    void Function()? checkStop,
    Future<void>? cancelSignal,
  }) async {
    await for (final progress in ImageDownloader.loadThumbnail(
      url,
      sourceKey,
      cid,
      cancelSignal,
      version,
    )) {
      checkStop?.call();
      chunkEvents?.add(
        ImageChunkEvent(
          cumulativeBytesLoaded: progress.currentBytes,
          expectedTotalBytes: progress.totalBytes,
        ),
      );
      final data = progress.imageBytes;
      if (data != null) return data;
    }
    checkStop?.call();
    throw 'Error: Empty response body.';
  }

  @override
  Future<CachedImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  String get key => fallbackKey == null
      ? '$diskCacheKey\u0000${_version.number}'
      : '$diskCacheKey\u0000${_version.number}\u0000$fallbackKey';

  @override
  String get diskCacheKey => _diskCacheKeyOf(url, sourceKey, cid);

  static String _diskCacheKeyOf(String url, String? sourceKey, String? cid) =>
      url.startsWith('file://')
      ? url + (sourceKey ?? '') + (cid ?? '')
      : ThumbnailCacheVersion.diskKey(url, sourceKey, cid);

  @override
  Future<void> evictDiskCache() => _version.isCurrent(url, sourceKey)
      ? super.evictDiskCache()
      : Future.value();
}

class _AsyncSemaphore {
  final int maxConcurrent;

  int _active = 0;

  final _waiters = Queue<Completer<bool>>();

  _AsyncSemaphore(this.maxConcurrent);

  Future<T> run<T>(
    Future<T> Function() task, {
    Future<void>? cancelSignal,
    void Function()? checkStop,
  }) async {
    if (!await _acquire(cancelSignal)) {
      checkStop?.call();
      throw StateError('Thumbnail load was cancelled');
    }
    try {
      checkStop?.call();
      return await task();
    } finally {
      _release();
    }
  }

  Future<bool> _acquire(Future<void>? cancelSignal) {
    if (_active < maxConcurrent) {
      _active++;
      return Future.value(true);
    }
    final waiter = Completer<bool>();
    _waiters.add(waiter);
    cancelSignal?.then((_) {
      if (_waiters.remove(waiter)) waiter.complete(false);
    });
    return waiter.future;
  }

  void _release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete(true);
      return;
    }
    _active--;
  }
}
