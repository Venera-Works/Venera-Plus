import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'package:venera_plus/foundation/image_provider/cover_image_cache.dart';
import 'package:venera_plus/foundation/image_provider/thumbnail_cache_version.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/network/app_dio.dart' show CancelToken;
import 'package:venera_plus/network/images.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('cached image provider limits concurrent thumbnail loads', () async {
    var active = 0;
    var maxActive = 0;
    final started = <Completer<void>>[];
    final release = <Completer<void>>[];

    final tasks = List.generate(11, (index) {
      final startedCompleter = Completer<void>();
      final releaseCompleter = Completer<void>();
      started.add(startedCompleter);
      release.add(releaseCompleter);

      return CachedImageProvider.debugRunWithThumbnailSlot(() async {
        active++;
        if (active > maxActive) {
          maxActive = active;
        }
        startedCompleter.complete();
        await releaseCompleter.future;
        active--;
        return index;
      });
    });

    await Future.wait(
      started
          .take(9)
          .map(
            (completer) => completer.future.timeout(const Duration(seconds: 1)),
          ),
    );
    await pumpEventQueue();

    expect(started[9].isCompleted, isFalse);
    expect(maxActive, 9);
    expect(CachedImageProvider.loadingCount, 9);

    release[0].complete();
    await started[9].future.timeout(const Duration(seconds: 1));

    expect(maxActive, 9);

    for (final completer in release.skip(1)) {
      completer.complete();
    }

    expect(await Future.wait(tasks), List.generate(11, (index) => index));
    expect(active, 0);
    expect(CachedImageProvider.loadingCount, 0);
  });

  test('queued thumbnail load checks stop before running task', () async {
    final release = List.generate(9, (_) => Completer<void>());
    final holders = release.map((completer) {
      return CachedImageProvider.debugRunWithThumbnailSlot(() async {
        await completer.future;
      });
    }).toList();
    await pumpEventQueue();

    var ran = false;
    final queued = CachedImageProvider.debugRunWithThumbnailSlot(
      () async {
        ran = true;
      },
      checkStop: () {
        throw StateError('stopped');
      },
    );
    await pumpEventQueue();

    expect(ran, isFalse);

    release.first.complete();
    await expectLater(queued, throwsA(isA<StateError>()));
    expect(ran, isFalse);

    for (final completer in release.skip(1)) {
      completer.complete();
    }
    await Future.wait(holders);

    expect(CachedImageProvider.loadingCount, 0);
  });

  test(
    'cancelling active thumbnail providers unblocks a disk-cached cover',
    () async {
      final directory = await Directory.systemTemp.createTemp('cover-queue-');
      App.dataPath = directory.path;
      App.cachePath = directory.path;
      CacheManager.debugDisableInitialScan = true;
      final previousErrorHandler = FlutterError.onError;
      final errors = <FlutterErrorDetails>[];
      FlutterError.onError = errors.add;
      final started = List.generate(9, (_) => Completer<CancelToken>());
      final release = List.generate(9, (_) => Completer<Uint8List>());
      final holders = <(ImageStreamCompleter, ImageStreamListener)>[];
      final chunkEvents = StreamController<ImageChunkEvent>.broadcast();
      var fallbackCalls = 0;
      const cachedUrl = 'https://example.invalid/cached-cover.png';

      ImageDownloader.configureSourceImageLoading(
        thumbnailLoadingConfig: (source, url) {
          final index = int.parse(Uri.parse(url).pathSegments.last);
          Future<Uint8List> loadBytes(CancelToken token) {
            started[index].complete(token);
            return release[index].future;
          }

          return {'loadBytes': loadBytes};
        },
      );

      try {
        await CacheManager().writeCache('$cachedUrl@probe', [8, 9]);
        for (var index = 0; index < 9; index++) {
          final provider = CachedImageProvider(
            'https://example.invalid/$index',
            sourceKey: 'probe',
            fallback: () {
              fallbackCalls++;
              return Uint8List.fromList([1]);
            },
          );
          final completer = provider.loadImage(
            provider,
            (buffer, {getTargetSize}) =>
                throw StateError('Cancelled covers must not be decoded'),
          );
          final listener = ImageStreamListener((image, synchronous) {
            image.dispose();
            fail('Cancelled covers must not produce an image');
          });
          completer.addListener(listener);
          holders.add((completer, listener));
        }
        final tokens = await Future.wait(
          started.map((item) => item.future),
        ).timeout(const Duration(seconds: 5));
        var cachedFinished = false;
        final cached = CachedImageProvider(cachedUrl, sourceKey: 'probe')
            .load(chunkEvents, () {})
            .then((bytes) {
              cachedFinished = true;
              return bytes;
            });
        await pumpEventQueue();
        expect(cachedFinished, isFalse);
        expect(CachedImageProvider.loadingCount, 9);

        for (final (completer, listener) in holders) {
          completer.removeListener(listener);
        }
        holders.clear();

        expect(await cached.timeout(const Duration(seconds: 5)), [8, 9]);
        await pumpEventQueue();
        expect(tokens.every((token) => token.isCancelled), isTrue);
        expect(release.every((item) => !item.isCompleted), isTrue);
        expect(CachedImageProvider.loadingCount, 0);
        expect(fallbackCalls, 0);
        expect(errors, hasLength(9));
        expect(
          errors.every(
            (error) => error.exception.toString().contains(
              '_ImageLoadingStopException',
            ),
          ),
          isTrue,
        );
      } finally {
        for (final (completer, listener) in holders) {
          completer.removeListener(listener);
        }
        for (final item in release) {
          if (!item.isCompleted) item.complete(Uint8List.fromList([1]));
        }
        await pumpEventQueue();
        await chunkEvents.close();
        ImageDownloader.debugResetSourceImageLoading();
        await ImageDownloader.debugFlushImageCacheWrites();
        await CacheManager.resetForTesting();
        FlutterError.onError = previousErrorHandler;
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'cached image provider uses fallback after primary load fails',
    () async {
      final chunkEvents = StreamController<ImageChunkEvent>.broadcast();
      addTearDown(chunkEvents.close);

      final provider = CachedImageProvider(
        'file://missing-cover.jpg',
        fallback: () => Uint8List.fromList([1, 2, 3]),
      );

      final data = await provider.load(chunkEvents, () {});

      expect(data, [1, 2, 3]);
    },
  );

  group('封面加载调度', () {
    const remoteSource = 'remote_library_1';
    const timeout = Duration(seconds: 5);
    late Directory directory;
    late StreamController<ImageChunkEvent> chunkEvents;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('thumbnail-slots-');
      App.dataPath = App.cachePath = directory.path;
      CacheManager.debugDisableInitialScan = true;
      chunkEvents = StreamController<ImageChunkEvent>.broadcast();
    });

    tearDown(() async {
      await chunkEvents.close();
      ImageDownloader.debugResetSourceImageLoading();
      await CacheManager.resetForTesting();
      await directory.delete(recursive: true);
    });

    Future<Object?> resolveCover(CachedImageProvider provider) async {
      final result = Completer<Object?>();
      final stream = provider.resolve(ImageConfiguration.empty);
      final listener = ImageStreamListener(
        (image, _) {
          image.dispose();
          if (!result.isCompleted) result.complete();
        },
        onError: (error, _) {
          if (!result.isCompleted) result.complete(error);
        },
      );
      stream.addListener(listener);
      try {
        return await result.future.timeout(timeout);
      } finally {
        stream.removeListener(listener);
      }
    }

    for (final source in ['probe', remoteSource]) {
      test('$source 的旧空封面会清理并在短重试后出图', () async {
        final provider = CachedImageProvider(
          'https://example.invalid/empty-cover.png',
          sourceKey: source,
          cid: 'comic',
        );
        addTearDown(() async {
          await provider.evict();
        });
        final cache = CacheManager();
        await cache.writeCache(provider.diskCacheKey, []);
        final emptyFile = (await cache.findCache(provider.diskCacheKey))!;
        final png = img.encodePng(img.Image(width: 2, height: 2));
        final cacheHitsBeforeLoading = <bool>[];
        var requests = 0;
        ImageDownloader.configureSourceImageLoading(
          thumbnailLoadingConfig: (_, _) => {
            'loadBytes': (CancelToken _) async {
              requests++;
              final cached = await cache.findCache(provider.diskCacheKey);
              cacheHitsBeforeLoading.add(cached != null);
              return requests < 3 ? Uint8List(0) : png;
            },
          },
        );

        expect(await resolveCover(provider), isNull);
        expect(requests, 3);
        expect(cacheHitsBeforeLoading, [false, false, false]);
        expect(await emptyFile.exists(), isFalse);
        expect(await provider.loadOriginalBytes(), png);
        expect(requests, 3);
      });
    }

    test('封面短重试耗尽后原图和显示可在同址恢复', () async {
      final wasMuted = Log.isMuted;
      Log.isMuted = true;
      addTearDown(() => Log.isMuted = wasMuted);
      final provider = CachedImageProvider(
        'https://example.invalid/recoverable-cover.png',
        sourceKey: remoteSource,
        cid: 'comic',
      );
      addTearDown(() async {
        await provider.evict();
      });
      final png = img.encodePng(img.Image(width: 2, height: 2));
      var available = false;
      var requests = 0;
      ImageDownloader.configureSourceImageLoading(
        thumbnailLoadingConfig: (_, _) => {
          'loadBytes': (CancelToken _) async {
            requests++;
            return available ? png : Uint8List(0);
          },
        },
      );

      final error = await resolveCover(provider);
      expect(error.toString(), 'Empty image data after 3 attempts');
      expect(requests, 3);
      expect(await CacheManager().findCache(provider.diskCacheKey), isNull);
      await expectLater(
        provider.loadOriginalBytes(),
        throwsA(isA<EmptyImageResponse>()),
      );
      expect(requests, 4);

      available = true;
      expect(await provider.loadOriginalBytes(), png);
      expect(await resolveCover(provider), isNull);
      expect(requests, 5);
    });

    test('单个云端库只占用三个槽位，普通来源和本地封面可以返回', () async {
      final release = Completer<Uint8List>();
      final threeStarted = Completer<void>();
      var slowStarts = 0;
      final ordinaryBytes = Uint8List.fromList([4, 5, 6]);
      final localBytes = img.encodePng(img.Image(width: 2, height: 2));
      final file = await File(
        '${directory.path}/local.png',
      ).writeAsBytes(localBytes);
      ImageDownloader.configureSourceImageLoading(
        thumbnailLoadingConfig: (source, _) => {
          'loadBytes': (CancelToken _) async {
            if (source != remoteSource) return ordinaryBytes;
            if (++slowStarts == 3) threeStarted.complete();
            return release.future;
          },
        },
      );

      final pending = List.generate(6, (index) {
        return CachedImageProvider(
          'https://example.invalid/slow-$index.png',
          sourceKey: remoteSource,
        ).load(chunkEvents, () {});
      });
      try {
        await threeStarted.future.timeout(timeout);
        expect(CachedImageProvider.loadingCount, 3);

        final otherCovers = await Future.wait([
          CachedImageProvider(
            'https://example.invalid/ordinary.png',
            sourceKey: 'probe',
          ).load(chunkEvents, () {}),
          CachedImageProvider('file://${file.path}').load(chunkEvents, () {}),
        ]).timeout(timeout);

        expect(otherCovers, [ordinaryBytes, localBytes]);
        expect(release.isCompleted, isFalse);
        expect(slowStarts, 3);
        expect(CachedImageProvider.loadingCount, 3);
      } finally {
        release.complete(Uint8List.fromList([1, 2, 3]));
        await Future.wait(pending);
      }
    });

    test('同库三个槽位都忙时命中磁盘缓存仍直接返回', () async {
      final release = Completer<Uint8List>();
      final threeStarted = Completer<void>();
      final resolvedUrls = <String>[];
      final cached = CachedImageProvider(
        'https://example.invalid/cached.png',
        sourceKey: remoteSource,
        cid: 'comic',
      );
      await CacheManager().writeCache('${cached.url}@$remoteSource@comic', [
        8,
        9,
      ]);
      ImageDownloader.configureSourceImageLoading(
        thumbnailLoadingConfig: (_, url) {
          resolvedUrls.add(url);
          if (resolvedUrls.length == 3) threeStarted.complete();
          return {'loadBytes': (CancelToken _) => release.future};
        },
      );

      final pending = List.generate(3, (index) {
        return CachedImageProvider(
          'https://example.invalid/stalled-$index.png',
          sourceKey: remoteSource,
        ).load(chunkEvents, () {});
      });
      try {
        await threeStarted.future.timeout(timeout);
        expect(CachedImageProvider.loadingCount, 3);
        expect(await cached.load(chunkEvents, () {}).timeout(timeout), [8, 9]);
        expect(resolvedUrls, hasLength(3));
        expect(resolvedUrls, isNot(contains(cached.url)));
        expect(release.isCompleted, isFalse);
        expect(CachedImageProvider.loadingCount, 3);
      } finally {
        release.complete(Uint8List.fromList([1, 2, 3]));
        await Future.wait(pending);
      }
    });

    test('取消全局队列中的第十张封面时无需等待槽位释放', () async {
      final release = Completer<void>();
      final holders = List.generate(9, (_) {
        return CachedImageProvider.debugRunWithThumbnailSlot(
          () => release.future,
        );
      });
      final stopped = Completer<FlutterErrorDetails>();
      final previousErrorHandler = FlutterError.onError;
      FlutterError.onError = (details) {
        if (!stopped.isCompleted) stopped.complete(details);
      };
      final provider = CachedImageProvider(
        'https://example.invalid/queued.png',
        sourceKey: 'probe',
      );
      final listener = ImageStreamListener((image, _) {
        image.dispose();
        fail('排队后取消的封面不应出图');
      });
      ImageStreamCompleter? listening;
      try {
        await pumpEventQueue();
        expect(CachedImageProvider.loadingCount, 9);
        final stream = provider.loadImage(
          provider,
          (_, {getTargetSize}) => throw StateError('取消的封面不应解码'),
        );
        stream.addListener(listener);
        listening = stream;
        await pumpEventQueue();
        expect(stopped.isCompleted, isFalse);
        expect(CacheManager.instance, isNull);

        // 移除直接加载流的最后一个监听器，触发生产代码的取消信号。
        stream.removeListener(listener);
        listening = null;
        final error = await stopped.future.timeout(timeout);
        expect(
          error.exceptionAsString(),
          contains('_ImageLoadingStopException'),
        );
        expect(release.isCompleted, isFalse);
        expect(CachedImageProvider.loadingCount, 9);
        expect(CacheManager.instance, isNull);
      } finally {
        listening?.removeListener(listener);
        release.complete();
        await Future.wait(holders);
        await pumpEventQueue();
        FlutterError.onError = previousErrorHandler;
      }
      expect(CacheManager.instance, isNull);
    });

    test('本地兜底版本不变时多次远端换图驱逐带 fallbackKey 的原图与缩放分桶且不累积登记项', () async {
      const fallbackKey = 'local-cover:comic-1:v1';
      const urlA = 'https://example.invalid/fav-cover-a.png';
      const urlB = 'https://example.invalid/fav-cover-b.png';
      const cid = 'comic-1';
      final imageCache = PaintingBinding.instance.imageCache;
      CachedImageProvider.debugClearFallbackRegistrations();
      imageCache.clear();
      imageCache.clearLiveImages();
      addTearDown(() {
        CachedImageProvider.debugClearFallbackRegistrations();
        imageCache.clear();
        imageCache.clearLiveImages();
      });

      final pngV0 = img.encodePng(img.Image(width: 8, height: 10));
      final pngV1 = img.encodePng(img.Image(width: 12, height: 14));
      final pngB = img.encodePng(img.Image(width: 16, height: 20));
      var currentA = pngV0;
      var requests = 0;

      ImageDownloader.configureSourceImageLoading(
        thumbnailLoadingConfig: (_, url) => {
          'loadBytes': (CancelToken _) async {
            requests++;
            return url == urlA ? currentA : pngB;
          },
        },
      );

      Future<void> resolveProvider(ImageProvider provider) async {
        final done = Completer<void>();
        final stream = provider.resolve(ImageConfiguration.empty);
        final listener = ImageStreamListener(
          (info, _) {
            info.dispose();
            if (!done.isCompleted) done.complete();
          },
          onError: (error, stack) {
            if (!done.isCompleted) done.completeError(error, stack);
          },
        );
        stream.addListener(listener);
        try {
          await done.future.timeout(timeout);
        } finally {
          stream.removeListener(listener);
        }
      }

      // 第一轮：同 URL（v0）的原图与缩放分桶进入 ImageCache 并登记。
      final version0 = ThumbnailCacheVersion.of(urlA, remoteSource);
      final providerV0 = CachedImageProvider(
        urlA,
        sourceKey: remoteSource,
        cid: cid,
        fallbackKey: fallbackKey,
        fallback: () => pngV0,
      );
      final resized320V0 = ResizeImage(providerV0, width: 320);
      final resized480V0 = ResizeImage(providerV0, width: 480);
      await resolveProvider(providerV0);
      await resolveProvider(resized320V0);
      await resolveProvider(resized480V0);
      expect(imageCache.containsKey(providerV0), isTrue);
      expect(
        imageCache.containsKey(
          await resized320V0.obtainKey(ImageConfiguration.empty),
        ),
        isTrue,
      );
      expect(
        imageCache.containsKey(
          await resized480V0.obtainKey(ImageConfiguration.empty),
        ),
        isTrue,
      );
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          fallbackKey: fallbackKey,
        ),
        1,
      );
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          diskCacheKey: providerV0.diskCacheKey,
        ),
        1,
      );

      // 第一次远端换图（同 URL，推进版本 v0 -> v1）：旧原图与所有缩放分桶被驱逐，登记表归零。
      currentA = pngV1;
      final update1 = ThumbnailCacheUpdate(remoteSource)..include([urlA]);
      await evictComicCover(
        CachedImageProvider(
          urlA,
          sourceKey: remoteSource,
          cid: cid,
          version: version0,
        ),
      );
      await CachedImageProvider.evictFallbackVariants(
        url: urlA,
        sourceKey: remoteSource,
        cid: cid,
        version: version0,
      );
      await CacheManager().delete(providerV0.diskCacheKey);
      update1.finish();

      expect(imageCache.containsKey(providerV0), isFalse);
      expect(
        imageCache.containsKey(
          await resized320V0.obtainKey(ImageConfiguration.empty),
        ),
        isFalse,
      );
      expect(
        imageCache.containsKey(
          await resized480V0.obtainKey(ImageConfiguration.empty),
        ),
        isFalse,
      );
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          fallbackKey: fallbackKey,
        ),
        0,
      );
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          diskCacheKey: providerV0.diskCacheKey,
        ),
        0,
      );

      // 第二轮：同 URL 新版本（v1）加载，仅保留当前有效版本。
      final version1 = ThumbnailCacheVersion.of(urlA, remoteSource);
      final providerV1 = CachedImageProvider(
        urlA,
        sourceKey: remoteSource,
        cid: cid,
        fallbackKey: fallbackKey,
        fallback: () => pngV0,
      );
      final resized320V1 = ResizeImage(providerV1, width: 320);
      await resolveProvider(providerV1);
      await resolveProvider(resized320V1);
      expect(requests, greaterThan(1));
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          fallbackKey: fallbackKey,
        ),
        1,
      );

      // 第二次远端换图（跨 URL：urlA -> urlB）：urlA 旧版本与缩放分桶被驱逐且登记项清理。
      final update2 = ThumbnailCacheUpdate(remoteSource)..include([urlA, urlB]);
      await CachedImageProvider.evictFallbackVariants(
        url: urlA,
        sourceKey: remoteSource,
        cid: cid,
        version: version1,
      );
      await CacheManager().delete(providerV1.diskCacheKey);
      update2.finish();

      expect(imageCache.containsKey(providerV1), isFalse);
      expect(
        imageCache.containsKey(
          await resized320V1.obtainKey(ImageConfiguration.empty),
        ),
        isFalse,
      );
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          fallbackKey: fallbackKey,
        ),
        0,
      );
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          diskCacheKey: providerV1.diskCacheKey,
        ),
        0,
      );

      // 第三轮：新 URL（urlB）加载，登记表仅保留当前 1 条有效记录，按 fallbackKey 驱逐后归零。
      final providerB = CachedImageProvider(
        urlB,
        sourceKey: remoteSource,
        cid: cid,
        fallbackKey: fallbackKey,
        fallback: () => pngV0,
      );
      final resized320B = ResizeImage(providerB, width: 320);
      await resolveProvider(providerB);
      await resolveProvider(resized320B);
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          fallbackKey: fallbackKey,
        ),
        1,
      );
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          diskCacheKey: providerB.diskCacheKey,
        ),
        1,
      );

      await CachedImageProvider.evictFallbackKey(fallbackKey);
      expect(imageCache.containsKey(providerB), isFalse);
      expect(
        imageCache.containsKey(
          await resized320B.obtainKey(ImageConfiguration.empty),
        ),
        isFalse,
      );
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          fallbackKey: fallbackKey,
        ),
        0,
      );
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          diskCacheKey: providerB.diskCacheKey,
        ),
        0,
      );
    });
  });

  group('收藏兜底双索引', () {
    const sourceKey = 'remote_library_fallback_index_tests';
    const fallbackKey = 'local-cover:shared:v1';
    const cid = 'shared';
    final png = img.encodePng(img.Image(width: 640, height: 400));
    final cache = PaintingBinding.instance.imageCache;
    late Directory directory;
    late String url;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('fallback-index-');
      url = 'file://${directory.path}/unavailable.png';
      CachedImageProvider.debugClearFallbackRegistrations();
    });

    tearDown(() async {
      cache.clear();
      cache.clearLiveImages();
      CachedImageProvider.debugClearFallbackRegistrations();
      await directory.delete();
    });

    CachedImageProvider provider() => CachedImageProvider(
      url,
      sourceKey: sourceKey,
      cid: cid,
      fallbackKey: fallbackKey,
      fallback: () => png,
    );

    Future<ResizeImageKey> loadBucket(
      CachedImageProvider provider,
      int width,
    ) async {
      final image = ResizeImage(provider, width: width);
      final stream = image.resolve(ImageConfiguration.empty);
      final frame = Completer<int>();
      final listener = ImageStreamListener(
        (info, _) {
          final decodedWidth = info.image.width;
          info.dispose();
          if (!frame.isCompleted) frame.complete(decodedWidth);
        },
        onError: (error, stack) {
          if (!frame.isCompleted) frame.completeError(error, stack);
        },
      );
      stream.addListener(listener);
      try {
        expect(await frame.future.timeout(const Duration(seconds: 5)), width);
        final key = await image.obtainKey(ImageConfiguration.empty);
        expect(cache.containsKey(key), isTrue);
        return key;
      } finally {
        stream.removeListener(listener);
      }
    }

    void expectRegistrationCount(CachedImageProvider provider, int count) {
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          fallbackKey: fallbackKey,
        ),
        count,
      );
      expect(
        CachedImageProvider.debugFallbackRegistrationCount(
          diskCacheKey: provider.diskCacheKey,
        ),
        count,
      );
      expect(CachedImageProvider.debugFallbackRegistrationCount(), count);
    }

    for (final byDiskKey in [false, true]) {
      final index = byDiskKey ? '磁盘键' : '兜底键';
      Future<void> evict({ThumbnailCacheVersion? version}) => byDiskKey
          ? CachedImageProvider.evictFallbackVariants(
              url: url,
              sourceKey: sourceKey,
              cid: cid,
              version: version,
            )
          : CachedImageProvider.evictFallbackKey(fallbackKey);

      test('按$index清理同桶的存活版本与失效兄弟项', () async {
        final initialVersion = ThumbnailCacheVersion.of(url, sourceKey);
        final live = provider();
        final liveKey = await loadBucket(live, 320);
        (ThumbnailCacheUpdate(sourceKey)..include([url])).finish();
        final expired = provider();
        final expiredKey = await loadBucket(expired, 480);
        expect(expired.diskCacheKey, live.diskCacheKey);
        expect(expired.fallbackKey, live.fallbackKey);
        expect(expired, isNot(live));
        expectRegistrationCount(live, 2);
        expect(cache.evict(expiredKey), isTrue);
        expect(CachedImageProvider.debugDropFallbackReference(expired), isTrue);

        await evict(version: initialVersion);

        expect(cache.containsKey(liveKey), isFalse);
        expectRegistrationCount(live, 0);
      });

      test('按$index驱逐同键后登实例失效后仍存活的320分桶', () async {
        final p320 = provider();
        final p480 = provider();
        expect(identical(p320, p480), isFalse);
        expect(p320, p480);
        final key320 = await loadBucket(p320, 320);
        final key480 = await loadBucket(p480, 480);
        expectRegistrationCount(p320, 1);
        expect(cache.evict(key480), isTrue);
        expect(CachedImageProvider.debugDropFallbackReference(p480), isTrue);
        expect(cache.containsKey(key320), isTrue);

        await evict();

        expect(cache.containsKey(key320), isFalse);
        expectRegistrationCount(p320, 0);
      });
    }

    test('兜底登记数会修剪已无存活实例的逻辑键', () async {
      final image = provider();
      final key = await loadBucket(image, 320);
      expectRegistrationCount(image, 1);
      expect(cache.evict(key), isTrue);
      expect(CachedImageProvider.debugDropFallbackReference(image), isTrue);
      expectRegistrationCount(image, 0);
    });
  });
}
