import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:venera_plus/components/image.dart';
import 'package:venera_plus/foundation/image_provider/base_image_provider.dart';

// Keep a pending stream alive independently of the widget, as an image
// cache or another consumer would, without adding an error listener.
class _PendingStream extends ImageStreamCompleter {
  bool get listening => hasListeners;
  void fail() => reportError(exception: StateError('403'));
  void succeed(ImageInfo info) => setImage(info);
}

class _PendingImage extends ImageProvider<_PendingImage> {
  final pending = _PendingStream();
  int resolutions = 0;

  @override
  Future<_PendingImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  void resolveStreamForKey(
    ImageConfiguration configuration,
    ImageStream stream,
    _PendingImage key,
    ImageErrorListener handleError,
  ) {
    resolutions++;
    stream.setCompleter(pending);
  }
}

class _DeferredImage extends _PendingImage {
  late ImageStream stream;

  @override
  void resolveStreamForKey(
    ImageConfiguration configuration,
    ImageStream stream,
    _PendingImage key,
    ImageErrorListener handleError,
  ) {
    this.stream = stream;
  }
}

class _DeferredLoadingPhysics extends ScrollPhysics {
  const _DeferredLoadingPhysics(this.defer, {super.parent});

  final bool Function() defer;

  @override
  _DeferredLoadingPhysics applyTo(ScrollPhysics? ancestor) =>
      _DeferredLoadingPhysics(defer, parent: buildParent(ancestor));

  @override
  bool recommendDeferredLoading(
    double velocity,
    ScrollMetrics metrics,
    BuildContext context,
  ) => defer();
}

void main() {
  _PendingImage pendingImage() {
    final provider = _PendingImage();
    final handle = provider.pending.keepAlive();
    addTearDown(handle.dispose);
    return provider;
  }

  Widget show(
    _PendingImage provider,
    List<Object> errors, {
    bool enabled = true,
  }) => Directionality(
    textDirection: TextDirection.ltr,
    child: TickerMode(
      enabled: enabled,
      child: AnimatedImage(
        image: provider,
        onError: (Object error, StackTrace? stack) => errors.add(error),
      ),
    ),
  );

  for (final hide in [true, false]) {
    testWidgets(
      'scroll-deferred cover never starts after ${hide ? 'hiding' : 'replacement'}',
      (tester) async {
        final old = _ControlledCover('deferred-old-$hide');
        final next = _ControlledCover('deferred-next-$hide');
        addTearDown(old.evict);
        addTearDown(next.evict);
        var defer = true;
        var checks = 0;
        final physics = _DeferredLoadingPhysics(() {
          checks++;
          return defer;
        });
        Widget scrolling(_ControlledCover image, {bool visible = true}) =>
            Directionality(
              textDirection: TextDirection.ltr,
              child: SingleChildScrollView(
                physics: physics,
                child: TickerMode(
                  enabled: visible,
                  child: AnimatedImage(image: image, width: 40, height: 40),
                ),
              ),
            );
        await tester.pumpWidget(scrolling(old));
        expect(checks, greaterThan(0));
        expect(old.requests, isEmpty);
        await tester.pumpWidget(
          hide ? scrolling(old, visible: false) : scrolling(next),
        );
        defer = false;
        await tester.pump();
        await tester.pump();
        expect(old.requests, isEmpty);
        if (hide) await tester.pumpWidget(scrolling(next));
        expect(next.requests, hasLength(1));
        await _completeAndShowCover(tester, next, width: 7);
        expect(old.requests, isEmpty);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final change in ['remove', 'replace', 'hide']) {
    testWidgets('late completer after $change has only an ephemeral guard', (
      tester,
    ) async {
      final provider = _DeferredImage();
      final errors = <Object>[];
      await tester.pumpWidget(show(provider, errors));
      expect(provider.stream.completer, isNull);
      await tester.pumpWidget(switch (change) {
        'replace' => show(pendingImage(), errors),
        'hide' => show(provider, errors, enabled: false),
        _ => const SizedBox.shrink(),
      });
      await tester.pump();
      provider.stream.setCompleter(provider.pending);
      expect(provider.pending.listening, isFalse);
      provider.pending.fail();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(errors, isEmpty);
    });

    testWidgets('late image errors after $change are detached', (tester) async {
      final old = pendingImage();
      final errors = <Object>[];
      await tester.pumpWidget(show(old, errors));
      expect(old.resolutions, 1);
      await tester.pumpWidget(switch (change) {
        'remove' => const SizedBox.shrink(),
        'replace' => show(pendingImage(), errors),
        _ => show(old, errors, enabled: false),
      });
      old.pending.fail();
      await tester.pump();
      expect(errors, isEmpty);
      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.error), findsNothing);
    });
  }

  testWidgets(
    'same key keeps the error, replacement clears it until a new failure',
    (tester) async {
      final old = pendingImage(), next = pendingImage();
      final errors = <Object>[];
      await tester.pumpWidget(show(old, errors));
      old.pending.fail();
      await tester.pumpWidget(show(old, errors));
      expect(find.byIcon(Icons.error), findsOneWidget);
      expect(errors, hasLength(1));
      await tester.pumpWidget(show(next, errors));
      expect(find.byIcon(Icons.error), findsNothing);
      next.pending.fail();
      await tester.pump();
      expect(errors, hasLength(2));
      expect(find.byIcon(Icons.error), findsOneWidget);
    },
  );

  testWidgets('hidden replacements defer requests and ignore old errors', (
    tester,
  ) async {
    final old = pendingImage(), next = pendingImage(), last = pendingImage();
    final errors = <Object>[];
    await tester.pumpWidget(show(old, errors));
    await tester.pumpWidget(show(old, errors, enabled: false));
    await tester.pumpWidget(show(next, errors, enabled: false));
    await tester.pumpWidget(show(last, errors, enabled: false));
    old.pending.fail();
    await tester.pump();
    expect(next.resolutions, 0);
    expect(last.resolutions, 0);
    expect(errors, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(show(last, errors));
    last.pending.fail();
    await tester.pump();
    expect(errors, hasLength(1));
    expect(find.byIcon(Icons.error), findsOneWidget);
  });

  testWidgets(
    'gapless hidden dependency changes guard newly resolved streams',
    (tester) async {
      final first = pendingImage(),
          next = pendingImage(),
          last = pendingImage();
      final errors = <Object>[];
      Widget gapless(
        _PendingImage provider,
        double ratio, {
        bool visible = false,
      }) => MediaQuery(
        data: MediaQueryData(devicePixelRatio: ratio),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: TickerMode(
            enabled: visible,
            child: AnimatedImage(
              image: provider,
              gaplessPlayback: true,
              onError: (Object error, StackTrace? stack) => errors.add(error),
            ),
          ),
        ),
      );
      await tester.pumpWidget(gapless(first, 1, visible: true));
      final pixels = await tester.runAsync(() => createTestImage(cache: false));
      first.pending.succeed(ImageInfo(image: pixels!));
      await tester.pumpAndSettle();
      await tester.pumpWidget(gapless(first, 1));
      await tester.pumpWidget(gapless(next, 2));
      await tester.pumpWidget(gapless(last, 3));
      expect(next.resolutions, greaterThan(0));
      expect(last.resolutions, greaterThan(0));
      next.pending.fail();
      last.pending.fail();
      await tester.pump();
      expect(errors, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'removing one subscriber leaves the other error listener intact',
    (tester) async {
      final shared = pendingImage();
      final errors = <int>[];
      Widget pair(bool both) => Directionality(
        textDirection: TextDirection.ltr,
        child: Row(
          children: [
            for (final id in [if (both) 1, 2])
              AnimatedImage(
                key: ValueKey(id),
                image: shared,
                onError: (Object error, StackTrace? stack) => errors.add(id),
              ),
          ],
        ),
      );
      await tester.pumpWidget(pair(true));
      await tester.pumpWidget(pair(false));
      shared.pending.fail();
      await tester.pump();
      expect(errors, [2]);
      expect(find.byIcon(Icons.error), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('隐藏尚未加载的封面会取消请求，重新可见后可出图', (tester) async {
    final cover = _ControlledCover('hidden-cover');
    final cache = PaintingBinding.instance.imageCache;
    addTearDown(cover.evict);

    await tester.pumpWidget(_host(cover, visible: true));
    expect(cover.requests, hasLength(1));
    expect(cache.statusForKey(cover).pending, isTrue);

    await tester.pumpWidget(_host(cover, visible: false));
    await tester.pump();
    expect(cover.cancelledRequests, 1);
    expect(cache.statusForKey(cover).pending, isFalse);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(_host(cover, visible: true));
    expect(cover.requests, hasLength(2));
    await _completeAndShowCover(tester, cover, width: 3);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('已有封面的隐藏组件更换图片时等待可见再加载', (tester) async {
    final first = _ControlledCover('cover-a');
    final next = _ControlledCover('cover-b');
    addTearDown(first.evict);
    addTearDown(next.evict);

    await tester.pumpWidget(_host(first, visible: true));
    expect(first.requests, hasLength(1));
    await _completeAndShowCover(tester, first, width: 3);

    await tester.pumpWidget(_host(first, visible: false));
    await tester.pumpWidget(_host(next, visible: false));
    await tester.pump();
    expect(next.requests, isEmpty);

    await tester.pumpWidget(_host(next, visible: true));
    expect(next.requests, hasLength(1));
    await _completeAndShowCover(tester, next, width: 5);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

Widget _host(_ControlledCover cover, {required bool visible}) => Directionality(
  textDirection: TextDirection.ltr,
  child: TickerMode(
    enabled: visible,
    child: Offstage(
      offstage: !visible,
      child: Center(child: AnimatedImage(image: cover, width: 40, height: 40)),
    ),
  ),
);

Future<void> _completeAndShowCover(
  WidgetTester tester,
  _ControlledCover cover, {
  required int width,
}) async {
  cover.requests.last.complete(
    img.encodePng(img.Image(width: width, height: 2)),
  );
  final pixels = find.byWidgetPredicate(
    (widget) => widget is RawImage && widget.image?.width == width,
  );
  final elapsed = Stopwatch()..start();
  while (pixels.evaluate().isEmpty &&
      elapsed.elapsed < const Duration(seconds: 5)) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  expect(pixels, findsOneWidget);
  await tester.pumpAndSettle();
}

class _ControlledCover extends BaseImageProvider<_ControlledCover> {
  _ControlledCover(this.key);

  @override
  final String key;
  final requests = <Completer<Uint8List>>[];
  int cancelledRequests = 0;

  @override
  Future<_ControlledCover> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  Future<Uint8List> load(
    StreamController<ImageChunkEvent> chunkEvents,
    void Function() checkStop,
  ) {
    final request = Completer<Uint8List>();
    requests.add(request);
    final cancelled = BaseImageProvider.cancelSignalOf(checkStop).then((_) {
      if (!request.isCompleted) cancelledRequests++;
      checkStop();
      return request.future;
    });
    return Future.any([request.future, cancelled]);
  }
}
