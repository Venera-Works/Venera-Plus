import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/foundation/image_provider/base_image_provider.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/network/remote_storage/remote_file_store.dart';

class _TestImage extends BaseImageProvider<_TestImage> {
  _TestImage({this.emptyCount = 1, this.cacheWrite, this.beforeLoad});
  final int emptyCount;
  final Future<void>? cacheWrite;
  final FutureOr<void> Function(int attempt, void Function() checkStop)?
  beforeLoad;
  int attempts = 0;
  @override
  String get key => 'test-${identityHashCode(hash)}';
  final Object hash = Object();
  @override
  Future<_TestImage> obtainKey(ImageConfiguration configuration) async => this;
  @override
  Future<void> cacheImageAfterDecoding() => cacheWrite ?? Future.value();
  @override
  Future<Uint8List> load(chunkEvents, checkStop) async {
    final attempt = ++attempts;
    if (beforeLoad case final prepare?) await prepare(attempt, checkStop);
    if (attempt <= emptyCount) return Uint8List(0);
    return base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<Object?> resolveImage(ImageProvider provider) async {
    final result = Completer<Object?>();
    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (image, synchronous) {
        image.dispose();
        if (!result.isCompleted) result.complete();
      },
      onError: (Object error, StackTrace? stack) {
        if (!result.isCompleted) result.complete(error);
      },
    );
    stream.addListener(listener);
    try {
      return await result.future.timeout(const Duration(seconds: 5));
    } finally {
      stream.removeListener(listener);
      await provider.evict();
    }
  }

  test('empty bytes retry automatically and eventually decode', () async {
    final provider = _TestImage();
    expect(await resolveImage(provider), isNull);
    expect(provider.attempts, 2);
  });

  test('first image frame does not wait for cache persistence', () async {
    final write = Completer<void>();
    final provider = _TestImage(emptyCount: 0, cacheWrite: write.future);
    try {
      expect(await resolveImage(provider), isNull);
      expect(write.isCompleted, isFalse);
    } finally {
      write.complete();
    }
  });

  test('permanently empty bytes stop after three attempts', () async {
    final provider = _TestImage(emptyCount: 99);
    final muted = Log.isMuted;
    Log.isMuted = true;
    addTearDown(() => Log.isMuted = muted);
    final error = await resolveImage(provider);
    expect(error.toString(), contains('Empty image data'));
    expect(provider.attempts, 3);
  });

  test('retry delay completes when cancel signal fires', () async {
    final cancel = Completer<void>();
    var completed = false;

    final wait =
        BaseImageProvider.debugWaitForRetryDelay(
          const Duration(seconds: 30),
          cancel.future,
        ).then((_) {
          completed = true;
        });

    await pumpEventQueue();
    expect(completed, isFalse);

    cancel.complete();
    await wait.timeout(const Duration(seconds: 1));

    expect(completed, isTrue);
  });

  test('retry delay still completes normally without cancel', () async {
    await BaseImageProvider.debugWaitForRetryDelay(
      Duration.zero,
      Completer<void>().future,
    ).timeout(const Duration(seconds: 1));
  });

  test('移除最后一个界面监听后取消挂起图片，重新解析可出图', () async {
    final started = Completer<void>();
    final cancelled = Completer<void>();
    final release = Completer<void>();
    final provider = _TestImage(
      emptyCount: 0,
      beforeLoad: (attempt, checkStop) async {
        if (attempt != 1) return;
        unawaited(
          BaseImageProvider.cancelSignalOf(checkStop).then((_) {
            cancelled.complete();
          }),
        );
        started.complete();
        await release.future;
        checkStop();
      },
    );
    final errors = <FlutterErrorDetails>[];
    final previousErrorHandler = FlutterError.onError;
    FlutterError.onError = errors.add;
    final cache = PaintingBinding.instance.imageCache;
    final resized = CancellableResizeImage(provider, width: 320);
    final key = await resized.obtainKey(ImageConfiguration.empty);
    final stream = resized.resolve(ImageConfiguration.empty);
    final listeners = List.generate(
      2,
      (_) => ImageStreamListener((info, _) => info.dispose()),
    );
    for (final listener in listeners) {
      stream.addListener(listener);
    }

    try {
      await started.future.timeout(const Duration(seconds: 5));
      expect(cache.statusForKey(key).pending, isTrue);

      stream.removeListener(listeners.removeLast());
      await pumpEventQueue();
      expect(cancelled.isCompleted, isFalse);
      expect(cache.statusForKey(key).pending, isTrue);

      final remaining = listeners.single;
      stream.removeListener(remaining);
      stream.addListener(remaining);
      await pumpEventQueue();
      expect(cancelled.isCompleted, isFalse);
      expect(cache.statusForKey(key).pending, isTrue);

      stream.removeListener(listeners.removeLast());
      expect(cache.statusForKey(key).pending, isTrue);
      await cancelled.future.timeout(const Duration(seconds: 5));
      expect(cache.statusForKey(key).pending, isFalse);
      release.complete();
      await pumpEventQueue();
      expect(errors, isEmpty);

      expect(await resolveImage(resized), isNull);
      expect(provider.attempts, 2);
      expect(errors, isEmpty);
    } finally {
      for (final listener in listeners) {
        stream.removeListener(listener);
      }
      if (!release.isCompleted) release.complete();
      await pumpEventQueue();
      await resized.evict();
      FlutterError.onError = previousErrorHandler;
    }
  });

  test('缩略图旧失败保留旧监听错误通知且不淘汰同键新流，新流可正常出图与失败重试', () async {
    final muted = Log.isMuted;
    Log.isMuted = true;
    addTearDown(() => Log.isMuted = muted);

    final first = Completer<void>();
    final second = Completer<void>();
    final third = Completer<void>();
    final provider = _TestImage(
      emptyCount: 0,
      beforeLoad: (attempt, _) => switch (attempt) {
        1 => first.future,
        2 => second.future,
        3 => third.future,
        _ => null,
      },
    );
    final resized = CancellableResizeImage(provider, width: 320);
    final oldErrors = <Object>[];
    var oldImages = 0;
    final oldListener = ImageStreamListener((info, _) {
      oldImages++;
      info.dispose();
    }, onError: (error, _) => oldErrors.add(error));
    final newErrors = <Object>[];
    var newImages = 0;
    final newDecoded = Completer<void>();
    final newListener = ImageStreamListener((info, _) {
      newImages++;
      info.dispose();
      if (!newDecoded.isCompleted) newDecoded.complete();
    }, onError: (error, _) => newErrors.add(error));
    final oldStream = resized.resolve(ImageConfiguration.empty);
    oldStream.addListener(oldListener);
    await pumpEventQueue();
    expect(provider.attempts, 1);

    await resized.evict();
    final newStream = resized.resolve(ImageConfiguration.empty);
    newStream.addListener(newListener);
    await pumpEventQueue();
    expect(provider.attempts, 2);
    expect(newStream.completer, isNot(same(oldStream.completer)));

    ImageStream? retryStream;
    ImageStreamListener? retryListener;
    try {
      first.completeError(StateError('old stream failed'));
      await pumpEventQueue();
      expect(oldErrors, hasLength(1));
      expect(oldErrors.single.toString(), contains('old stream failed'));
      expect(oldImages, 0);
      expect(newErrors, isEmpty);
      expect(newImages, 0);

      final cached = resized.resolve(ImageConfiguration.empty);
      await pumpEventQueue();
      expect(cached.completer, same(newStream.completer));

      second.complete();
      await newDecoded.future.timeout(const Duration(seconds: 5));
      expect(newImages, 1);
      expect(newErrors, isEmpty);
      expect(oldErrors, hasLength(1));

      // 验证当前缓存流自身失败时仍会淘汰并允许重试。
      await resized.evict();
      final retryErrors = <Object>[];
      retryListener = ImageStreamListener(
        (info, _) => info.dispose(),
        onError: (error, _) => retryErrors.add(error),
      );
      retryStream = resized.resolve(ImageConfiguration.empty);
      retryStream.addListener(retryListener);
      await pumpEventQueue();
      expect(provider.attempts, 3);
      third.completeError(StateError('current stream failed'));
      await pumpEventQueue();
      expect(retryErrors, hasLength(1));
      expect(retryErrors.single.toString(), contains('current stream failed'));
      expect(await resolveImage(resized), isNull);
      expect(provider.attempts, 4);
    } finally {
      oldStream.removeListener(oldListener);
      newStream.removeListener(newListener);
      if (retryStream != null && retryListener != null) {
        retryStream.removeListener(retryListener);
      }
      if (!first.isCompleted) first.complete();
      if (!second.isCompleted) second.complete();
      if (!third.isCompleted) third.complete();
      await pumpEventQueue();
      await resized.evict();
    }
  });
  test('远端缺失、限流、鉴权失败、取消和漫画源缺失均不重试', () async {
    final muted = Log.isMuted;
    Log.isMuted = true;
    addTearDown(() => Log.isMuted = muted);

    const notFound = RemoteStorageException('failed get dir: object not found');
    expect(notFound.isNotFound, isTrue);
    final token = CancelToken()..cancel('主动取消');
    final failures = <Object>[
      notFound,
      const RemoteStorageException('请求暂缓', code: '429'),
      const RemoteStorageException('凭据失效', code: '401'),
      token.cancelError!,
      'Comic source not found.',
    ];

    for (final failure in failures) {
      final provider = _TestImage(beforeLoad: (_, _) => throw failure);
      expect(await resolveImage(provider), same(failure));
      expect(provider.attempts, 1, reason: failure.toString());
    }
  });
}
