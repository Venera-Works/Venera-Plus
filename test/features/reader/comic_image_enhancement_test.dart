import 'dart:async';
import 'dart:io';
import 'package:venera_plus/foundation/image_enhancement/residency.dart';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:photo_view/photo_view.dart';
import 'package:venera_plus/features/reader/auto_reading.dart';
import 'package:venera_plus/features/reader/comic_image.dart';
import 'package:venera_plus/features/reader/gallery_page_plan.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/cache.dart';
import 'package:venera_plus/foundation/image_enhancement/scheduler.dart';
import 'package:venera_plus/foundation/image_provider/reader_image.dart';
import 'package:venera_plus/network/images.dart';

import '../../widget_test_io.dart';

class _SlowAi extends _TwoTone {
  final started = Completer<EnhancementCancellation>();
  final release = Completer<void>();
  @override
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  ) async {
    if (!started.isCompleted) {
      started.complete(token);
      await release.future;
    }
    return super.enhance(source, preset, token);
  }
}

class _BlueAi extends _TwoTone {
  @override
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  ) async {
    final output = img.Image(width: 160, height: 80, numChannels: 4);
    for (final pixel in output) {
      pixel.setRgba(0, 0, 255, pixel.y > 40 ? 0 : 255);
    }
    return img.encodePng(output);
  }
}

class _TwoTone implements ImageEnhancerBackend {
  @override
  String get engine => 'two-tone';
  @override
  String get modelId => 'test';
  int calls = 0;
  @override
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  ) async {
    calls++;
    final original = img.decodePng(source)!;
    final output = img.Image(
      width: original.width * 2,
      height: original.height * 2,
    );
    for (final pixel in output) {
      final left = pixel.x < original.width;
      pixel.setRgb(
        left ? 255 : 0,
        pixel.y < original.height ? 0 : 255,
        left ? 0 : 255,
      );
    }
    return img.encodePng(output);
  }
}

Future<void> _wait(
  WidgetTester tester,
  ComicImageState state,
  bool Function() ready,
) async {
  final clock = Stopwatch()..start();
  while (clock.elapsed < const Duration(seconds: 8)) {
    await tester.pump(const Duration(milliseconds: 20));
    final error = tester.takeException();
    if (error != null) throw error;
    if (state.autoReadingImageState == AutoReadingImageState.failed) {
      await tester.pump();
      final message = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byType(ComicImage),
              matching: find.byType(Text),
            ),
          )
          .map((widget) => widget.data)
          .join(' ');
      fail('Original image failed to load: $message');
    }
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  fail('Image did not settle');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late ImageEnhancementScheduler scheduler;
  late _TwoTone backend;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('comic-sr-');
    scheduler = ImageEnhancementScheduler(
      cache: ImageEnhancementCache(temp, limitBytes: () => 1 << 20),
    );
    backend = _TwoTone();
  });
  tearDown(() async {
    scheduler.invalidate();
    ImageDownloader.debugLoadComicImageUnwrapped = null;
    ImageDownloader.cancelAllLoadingImages();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    ComicImage.clear();
    await temp.delete(recursive: true);
  });

  testWidgets('内置超分先显示原图，切换模型取消旧结果，释放源图后按模型恢复缓存', (tester) async {
    final previous = appdata.settings['srEngine'];
    final enabled = appdata.settings['srEnabled'];
    addTearDown(() {
      appdata.settings['srEngine'] = previous;
      appdata.settings['srEnabled'] = enabled;
    });
    appdata.settings['srEnabled'] = true;
    appdata.settings['srEngine'] = 'anime4k';
    final pool = scheduler.sources;
    final provider = ReaderImageProvider(
      'built-in',
      'source',
      'book',
      'chapter',
      1,
      sourceTicket: pool.ticket,
    );
    final bytes = img.encodePng(img.Image(width: 48, height: 80));
    var reads = 0;
    ImageDownloader.debugLoadComicImageUnwrapped =
        (key, source, cid, eid, {target}) async* {
          reads++;
          yield ImageDownloadProgress(
            currentBytes: bytes.length,
            totalBytes: bytes.length,
            imageBytes: bytes,
            diskCacheKey: ImageDownloader.getComicImageCacheKey(
              key,
              source,
              cid,
              eid,
              target: target,
            ),
          );
        };
    await tester.pumpWidget(
      MaterialApp(
        home: Center(child: ComicImage(image: provider)),
      ),
    );
    final page = tester.state<ComicImageState>(find.byType(ComicImage));
    await _wait(tester, page, () => page.readyForAutoReading);
    int? width() => tester.widget<RawImage>(find.byType(RawImage)).image?.width;
    expect(width(), 48);
    final slow = _SlowAi();
    late Future<void> first;
    late EnhancementCancellation token;
    await runWidgetIo(tester, () async {
      first = page.enhance(
        EnhancementMode.ai2x,
        ComicPreset.mangaLine,
        scheduler,
        backend: slow,
      );
      token = await slow.started.future;
    });
    await tester.pump();
    expect(page.enhancementStatus.value.busy, isTrue);
    expect(width(), 48);
    Future<void> enhance() =>
        page.enhance(EnhancementMode.ai2x, ComicPreset.mangaLine, scheduler);
    appdata.settings['srEngine'] = 'acnet4';
    await runWidgetIo(tester, () async {
      final next = enhance();
      slow.release.complete();
      await Future.wait([first, next]);
    });
    await tester.pump();
    expect(token.canceled, isTrue);
    expect(page.enhancementEngine, 'acnet4');
    expect(page.enhancementStatus.value.cached, isFalse);
    expect(width(), 96);
    final key = page.sourceFrame!.cached!.key;
    page.resetEnhancement(restoreZoom: false);
    pool.trim();
    page.sourceFrame!.input = null;
    await tester.pump();
    expect(width(), 48);
    expect(pool.bytes, 0);
    await runWidgetIo(tester, enhance);
    await tester.pump();
    expect(page.enhancementStatus.value.cached, isTrue);
    expect(page.sourceFrame!.cached!.key, key);
    expect(page.enhancementEngine, 'acnet4');
    expect(width(), 96);
    page.resetEnhancement(restoreZoom: false);
    appdata.settings['srEngine'] = 'anime4k';
    await runWidgetIo(tester, enhance);
    await tester.pump();
    expect(page.enhancementStatus.value.issue, EnhancementIssue.unavailable);
    expect(page.showingAi, isFalse);
    expect(width(), 48);
    expect(reads, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'full-resolution enhancement preserves settled layout, scroll and zoom across A/B',
    (tester) async {
      // Exercise the reader's enabled source-byte bridge.
      final previous = appdata.settings['srEnabled'];
      appdata.settings['srEnabled'] = true;
      addTearDown(() {
        appdata.settings['srEnabled'] = previous;
      });
      final bytes = img.encodePng(img.Image(width: 120, height: 240));
      var reads = 0;
      var modified = 0, processed = 0;
      final previousProcessing =
          appdata.settings['enableCustomImageProcessing'];
      final previousScript = appdata.settings['customImageProcessing'];
      appdata.settings['enableCustomImageProcessing'] = true;
      appdata.settings['customImageProcessing'] =
          'function processImage(bytes){ return bytes; }';
      ReaderImageProvider.debugProcessImage = (bytes) {
        processed++;
        return Uint8List.fromList(bytes);
      };
      addTearDown(() {
        ReaderImageProvider.debugProcessImage = null;
        appdata.settings['enableCustomImageProcessing'] = previousProcessing;
        appdata.settings['customImageProcessing'] = previousScript;
      });
      Uint8List modifyImage(Uint8List bytes) {
        modified++;
        return Uint8List.fromList(bytes);
      }

      ImageDownloader.debugLoadComicImageUnwrapped =
          (key, source, cid, eid, {target}) async* {
            reads++;
            yield ImageDownloadProgress(
              currentBytes: bytes.length,
              totalBytes: bytes.length,
              imageBytes: modifyImage(bytes),
              diskCacheKey: ImageDownloader.getComicImageCacheKey(
                key,
                source,
                cid,
                eid,
                target: target,
              ),
            );
          };
      final sources = ReaderSources();
      addTearDown(sources.dispose);
      final provider = ReaderImageProvider(
        'test-page',
        'source',
        'comic',
        'book',
        1,
        sourceTicket: sources.ticket,
        enableResize: true,
        target: ComicImageLoadTarget(
          logicalWidth: 60,
          fit: ComicImageTargetFit.fitWidth,
        ),
      );
      final zoom = PhotoViewController(
        initialScale: 1,
        initialPosition: const Offset(7, 9),
      )..getInitialScale = () => 1;
      final scroll = ScrollController();
      var settled = 0;
      final sizes = <Size>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 120,
              height: 160,
              child: ListView(
                controller: scroll,
                children: [
                  ComicImage(
                    image: provider,
                    width: double.infinity,
                    fit: BoxFit.fitWidth,
                    zoomController: zoom,
                    onImageSize: sizes.add,
                    onLoadSettled: () => settled++,
                  ),
                  const SizedBox(height: 120),
                ],
              ),
            ),
          ),
        ),
      );
      final finder = find.byType(ComicImage);
      final state = tester.state<ComicImageState>(finder);
      int? width() =>
          tester.widget<RawImage>(find.byType(RawImage)).image?.width;
      await _wait(
        tester,
        state,
        () =>
            state.readyForAutoReading &&
            find.byType(RawImage).evaluate().isNotEmpty,
      );
      expect(width(), 60);
      scroll.jumpTo(40);
      await tester.pump();
      final before = tester.getRect(finder);
      Future<void> enhance() => state.enhance(
        EnhancementMode.ai2x,
        ComicPreset.mangaLine,
        scheduler,
        backend: backend,
      );
      await runWidgetIo(tester, enhance);
      await tester.pump();
      expect(state.enhancementStatus.value.issue, isNull);
      expect(width(), 240);
      expect(zoom.scale, 1);
      zoom.scale = 2;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(width(), 240);
      expect(reads, 1);
      state.compareOriginal();
      await tester.pump();
      expect(width(), 60);
      await _wait(tester, state, () => width() == 120);
      await runWidgetIo(tester, enhance);
      await tester.pump();
      expect(width(), 240);
      expect(reads, 1);
      expect(backend.calls, 1);
      await provider.evict();
      zoom.scale = 1;
      await tester.pump();
      state.compareOriginal();
      await _wait(tester, state, () => width() == 60);
      expect(reads, 1);
      expect(settled, 1);
      await runWidgetIo(tester, enhance);
      zoom.scale = 2;
      await tester.pump();
      expect(zoom.scale, 2);
      expect(zoom.position, const Offset(7, 9));
      expect(tester.getRect(finder), before);
      expect(scroll.offset, 40);
      expect((reads, modified, processed), (1, 1, 1));
      expect(settled, 1);
      expect(sizes, [const Size(60, 120)]);
      expect(
        ComicImage.getCachedSourceImageSize(provider),
        const Size(120, 240),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      scroll.dispose();
      zoom.dispose();
    },
  );

  testWidgets('按住查看原图后恢复当前 AI 图，旧页的释放事件不改变新页', (tester) async {
    Future<ComicImageState> showPage(int width) async {
      final bytes = img.encodePng(img.Image(width: width, height: 48));
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: ComicImage(
              key: ValueKey(width),
              image: MemoryImage(bytes),
              width: 96,
              height: 144,
              fit: BoxFit.contain,
            ),
          ),
        ),
      );
      final page = tester.state<ComicImageState>(find.byType(ComicImage));
      await _wait(tester, page, () => page.readyForAutoReading);
      await runWidgetIo(
        tester,
        () => page.enhance(
          EnhancementMode.ai2x,
          ComicPreset.mangaLine,
          scheduler,
          backend: backend,
        ),
      );
      await tester.pump();
      expect(page.showingAi, isTrue);
      return page;
    }

    int? width() => tester.widget<RawImage>(find.byType(RawImage)).image?.width;
    final first = await showPage(24);
    expect(width(), 48);
    first.holdOriginal(true);
    await tester.pump();
    expect(width(), 24);
    first.holdOriginal(false);
    await tester.pump();
    expect(width(), 48);
    first.compareAt(0.35);
    first.holdOriginal(true);
    await tester.pump();
    expect(width(), 24);
    first.holdOriginal(false);
    await tester.pump();
    expect(first.comparison.value, 0.35);
    expect(find.byType(RawImage), findsNWidgets(2));
    expect(backend.calls, 1);
    first.holdOriginal(true);
    await tester.pump();
    final second = await showPage(32);
    expect(first.mounted, isFalse);
    expect(second.holdingOriginal, isFalse);
    expect(width(), 64);
    second.holdOriginal(true);
    first.holdOriginal(false);
    await tester.pump();
    expect(width(), 32);
    second.holdOriginal(false);
    await tester.pump();
    expect(width(), 64);
    expect(backend.calls, 2);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'clones share one texture and pressure releases hidden or detached pages',
    (tester) async {
      var decodes = 0;
      final ready = Completer<ui.Image>();
      final pool = ReaderTextures(
        budget: () => 64,
        decoder: (_) {
          decodes++;
          return ready.future;
        },
      );
      final a = Object(), b = Object();
      const size = (width: 4, height: 4);
      var evictions = 0;
      final first = pool.acquire(
        'shared',
        Uint8List(0),
        size,
        a,
        () => evictions++,
      );
      final second = pool.acquire(
        'shared',
        Uint8List(0),
        size,
        b,
        () => evictions++,
      );
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(Colors.blue, ui.BlendMode.src);
      final picture = recorder.endRecording();
      ready.complete(picture.toImageSync(4, 4));
      picture.dispose();
      final left = await first;
      final right = await second;
      expect(left.isCloneOf(right), isTrue);
      expect(decodes, 1);
      expect(pool.bytes, 64);
      pool.visible = {a};
      pool.trim(pressure: true);
      expect(pool.bytes, 64);
      pool.hidden.add(a);
      pool.trim(pressure: true);
      expect(evictions, 2);
      expect(pool.bytes, 0);
      left.dispose();
      right.dispose();
      pool.dispose();
    },
  );

  testWidgets(
    'late texture decode after release cannot revive a disposed page',
    (tester) async {
      final ready = Completer<ui.Image>();
      final pool = ReaderTextures(decoder: (_) => ready.future);
      final owner = Object();
      final pending = pool.acquire(
        'late',
        Uint8List(1),
        (width: 2, height: 2),
        owner,
        () {},
      );
      pool.release(owner);
      pool.dispose();
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(Colors.blue, ui.BlendMode.src);
      final picture = recorder.endRecording();
      final lateImage = picture.toImageSync(2, 2);
      picture.dispose();
      ready.complete(lateImage);
      await expectLater(pending, throwsA(EnhancementIssue.output));
      expect(lateImage.debugDisposed, isTrue);
      expect(pool.bytes, 0);
    },
  );

  testWidgets(
    'a cached frame with no bytes requires explicit reload just once',
    (tester) async {
      const provider = ReaderImageProvider(
        'expired',
        'source',
        'comic',
        'eid',
        1,
      );
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(Colors.blue, ui.BlendMode.src);
      final picture = recorder.endRecording();
      final info = ImageInfo(image: picture.toImageSync(10, 20));
      picture.dispose();
      PaintingBinding.instance.imageCache.putIfAbsent(
        provider,
        () => OneFrameImageStreamCompleter(Future.value(info)),
      );
      var reads = 0, settled = 0;
      final bytes = img.encodePng(img.Image(width: 10, height: 20));
      ImageDownloader.debugLoadComicImageUnwrapped =
          (key, source, cid, eid, {target}) async* {
            reads++;
            yield ImageDownloadProgress(
              currentBytes: bytes.length,
              totalBytes: bytes.length,
              imageBytes: bytes,
              diskCacheKey: ImageDownloader.getComicImageCacheKey(
                key,
                source,
                cid,
                eid,
                target: target,
              ),
            );
          };
      await tester.pumpWidget(
        MaterialApp(
          home: ComicImage(image: provider, onLoadSettled: () => settled++),
        ),
      );
      final state = tester.state<ComicImageState>(find.byType(ComicImage));
      await _wait(tester, state, () => state.readyForAutoReading);
      await state.enhance(
        EnhancementMode.ai2x,
        ComicPreset.mangaLine,
        scheduler,
        backend: backend,
      );
      expect(state.enhancementStatus.value.issue, EnhancementIssue.unavailable);
      expect(reads, 0);
      await state.reloadAndEnhance(
        ComicPreset.mangaLine,
        scheduler,
        backend: backend,
      );
      await _wait(tester, state, () => !state.enhancementStatus.value.busy);
      expect(state.enhancementStatus.value.size, (width: 20, height: 40));
      expect((reads, settled, backend.calls), (1, 1, 1));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final variant in [
    'same size',
    'resized',
    'expired',
    'evicted',
    'cancel',
    'disabled',
    'failed',
    'oversized',
    're-enable during inference',
    'disabled zoom',
  ]) {
    testWidgets('source lifetime, reload and original zoom: $variant', (
      tester,
    ) async {
      final previousProcessing =
          appdata.settings['enableCustomImageProcessing'];
      final previousScript = appdata.settings['customImageProcessing'];
      final previousEnabled = appdata.settings['srEnabled'];
      appdata.settings['srEnabled'] = true;
      appdata.settings['enableCustomImageProcessing'] = true;
      appdata.settings['customImageProcessing'] =
          'function processImage(bytes){ return bytes; }';
      var reads = 0, processed = 0, settled = 0;
      late Uint8List oversizedView;
      ReaderImageProvider.debugProcessImage = (bytes) {
        processed++;
        if (variant == 'oversized') {
          // A small PNG view still retains the complete backing allocation.
          final large = Uint8List(4097)..setAll(0, bytes);
          oversizedView = Uint8List.sublistView(large, 0, bytes.length);
          return oversizedView;
        }
        return Uint8List.fromList(bytes);
      };
      addTearDown(() {
        ReaderImageProvider.debugProcessImage = null;
        appdata.settings['enableCustomImageProcessing'] = previousProcessing;
        appdata.settings['customImageProcessing'] = previousScript;
        appdata.settings['srEnabled'] = previousEnabled;
      });
      Uint8List page(int width, bool red) {
        final frame = img.Image(width: width, height: width * 2);
        img.fill(frame, color: img.ColorRgb8(red ? 255 : 0, 0, red ? 0 : 255));
        return Uint8List.fromList(img.encodePng(frame));
      }

      final original = page(80, true);
      final newWidth = variant == 'resized' ? 120 : 80;
      final replacement = page(newWidth, false);
      final reload = Completer<Uint8List>();
      final pool = ReaderSources(maxBytes: 4096);
      addTearDown(pool.dispose);
      final zoom = PhotoViewController(initialScale: 1)
        ..getInitialScale = () => 1;
      final scroll = ScrollController();
      final provider = ReaderImageProvider(
        'version-$variant',
        'test',
        'comic',
        'chapter',
        1,
        sourceTicket: pool.ticket,
        enableResize: true,
        target: ComicImageLoadTarget(
          logicalWidth: 40,
          fit: ComicImageTargetFit.fitWidth,
        ),
      );
      if (variant == 'oversized') {
        expect(pool.put(provider.sourceIdentity, original), isTrue);
      }
      ImageDownloader.debugLoadComicImageUnwrapped =
          (key, source, cid, eid, {target}) async* {
            reads++;
            final bytes = variant == 'oversized'
                ? replacement
                : reads == 1
                ? original
                : await reload.future;
            yield ImageDownloadProgress(
              currentBytes: bytes.length,
              totalBytes: bytes.length,
              imageBytes: bytes,
              diskCacheKey: ImageDownloader.getComicImageCacheKey(
                key,
                source,
                cid,
                eid,
                target: target,
              ),
            );
          };
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 120,
              height: 150,
              child: ListView(
                controller: scroll,
                children: [
                  ComicImage(
                    image: provider,
                    width: double.infinity,
                    onLoadSettled: () => settled++,
                    zoomController: zoom,
                  ),
                  const SizedBox(height: 120),
                ],
              ),
            ),
          ),
        ),
      );
      final finder = find.byType(ComicImage);
      final state = tester.state<ComicImageState>(finder);
      ui.Image frame() => tester.widget<RawImage>(find.byType(RawImage)).image!;
      Future<void> color(bool red) async {
        final image = frame();
        await runWidgetIo(tester, () async {
          final pixels = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          expect(pixels.getUint8(0), red ? 255 : 0);
          expect(pixels.getUint8(2), red ? 0 : 255);
        });
      }

      await _wait(
        tester,
        state,
        () =>
            state.readyForAutoReading &&
            find.byType(RawImage).evaluate().isNotEmpty,
      );
      scroll.jumpTo(33);
      await tester.pump();
      final bounds = tester.getRect(finder);
      final base = frame();
      expect(base.width, 40);
      if (variant == 're-enable during inference' ||
          variant == 'disabled zoom') {
        final slow = _SlowAi();
        late Future<void> first;
        late EnhancementCancellation token;
        await runWidgetIo(tester, () async {
          first = state.enhance(
            EnhancementMode.ai2x,
            ComicPreset.mangaLine,
            scheduler,
            backend: slow,
          );
          token = await slow.started.future;
        });
        // This case tests reuse of *available* processed bytes. Clearing the
        // pool and releasing the backend otherwise leaves only a weak reference.
        final zoomInput = variant == 'disabled zoom'
            ? pool.read(provider.sourceIdentity)
            : null;
        appdata.settings['srEnabled'] = false;
        state.resetEnhancement();
        state.disableEnhancement();
        pool.clear();
        expect(token.canceled, isTrue);
        await runWidgetIo(tester, () => first);
        expect(state.showingAi, isFalse);
        if (variant == 're-enable during inference') {
          appdata.settings['srEnabled'] = true;
          final second = state.enhance(
            EnhancementMode.ai2x,
            ComicPreset.mangaLine,
            scheduler,
            backend: slow,
          );
          slow.release.complete();
          await runWidgetIo(tester, () => second);
          await tester.pump();
          expect(state.showingAi, isTrue);
          expect(frame().width, 160);
        } else {
          expect(zoomInput, isNotNull);
          final target = provider.withDecodeScale(2, const Size(80, 160));
          expect(
            PaintingBinding.instance.imageCache.statusForKey(target).tracked,
            isFalse,
          );
          slow.release.complete();
          zoom.scale = 2;
          await _wait(tester, state, () {
            expect(reads, 1, reason: 'Zoom must not enter the reload stream');
            return frame().width == 80;
          });
          expect(state.showingAi, isFalse);
          await color(true);
          expect(state.sourceFrame?.input?.target, same(zoomInput));
        }
        expect((reads, processed), (1, 1));
      } else if (variant == 'same size' || variant == 'resized') {
        zoom.scale = 2;
        await _wait(tester, state, () => frame().width == 80);
        await color(true);
        zoom.scale = 1;
        await _wait(tester, state, () => frame().width == 40);
        expect(
          PaintingBinding.instance.imageCache
              .statusForKey(provider.withDecodeScale(2, const Size(80, 160)))
              .tracked,
          isTrue,
        );
        pool.trim();
        await state.enhance(
          EnhancementMode.ai2x,
          ComicPreset.mangaLine,
          scheduler,
          backend: backend,
        );
        expect(
          state.enhancementStatus.value.issue,
          EnhancementIssue.unavailable,
        );
        await state.reloadAndEnhance(
          ComicPreset.mangaLine,
          scheduler,
          backend: backend,
        );
        reload.complete(replacement);
        await _wait(tester, state, () => !state.enhancementStatus.value.busy);
        await tester.pump();
        expect(state.enhancementStatus.value.issue, isNull);
        expect(frame().width, newWidth * 2);
        expect(
          ComicImage.getCachedSourceImageSize(provider),
          Size(newWidth.toDouble(), newWidth * 2.0),
        );
        zoom.scale = 2;
        await tester.pump();
        state.compareOriginal();
        await _wait(tester, state, () => frame().width == 80);
        await color(false);
        expect((reads, processed), (2, 2));
      } else if (variant == 'expired' || variant == 'evicted') {
        await runWidgetIo(
          tester,
          () => state.enhance(
            EnhancementMode.ai2x,
            ComicPreset.mangaLine,
            scheduler,
            backend: backend,
          ),
        );
        await tester.pump();
        expect(frame().width, 160);
        zoom.scale = 2;
        await tester.pump();
        if (variant == 'evicted') {
          state.resetEnhancement();
          // Disabling the feature clears the pool before the post-frame upgrade.
          pool.clear();
          await _wait(tester, state, () => frame().width == 80);
          expect(pool.pinnedCount, 0);
        } else {
          pool.trim();
          await state.enhance(
            EnhancementMode.crisp,
            ComicPreset.mangaLine,
            scheduler,
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));
          zoom.scale = 3;
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));
          expect(
            state.enhancementStatus.value.issue,
            EnhancementIssue.unavailable,
          );
          expect(frame().width, 160);
          state.compareOriginal();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));
          expect(frame().width, 40);
        }
        expect((reads, processed), (1, 1));
        await color(true);
      } else if (variant == 'oversized') {
        await color(false);
        expect(pool.read(provider.sourceIdentity), isNull);
        await state.enhance(
          EnhancementMode.ai2x,
          ComicPreset.mangaLine,
          scheduler,
          backend: backend,
        );
        expect(
          state.enhancementStatus.value.issue,
          EnhancementIssue.sourceBudget,
        );
        // Rejection leaves only a weak reference in the frame. Keep the
        // exact processed view alive through the budget check.
        expect(state.sourceFrame?.input?.target, same(oversizedView));
        zoom.scale = 2;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));
        expect(frame(), same(base));
        await color(false);
        expect((reads, processed), (1, 1));
      } else {
        await state.reloadAndEnhance(
          ComicPreset.mangaLine,
          scheduler,
          backend: backend,
        );
        await _wait(tester, state, () => reads == 2);
        if (variant == 'cancel') state.compareOriginal();
        if (variant == 'disabled') state.resetEnhancement();
        if (variant == 'disabled') {
          reload.complete(replacement);
        } else {
          reload.completeError(StateError('reload failed'));
        }
        await _wait(tester, state, () => !state.enhancementStatus.value.busy);
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          state.enhancementStatus.value.issue,
          variant == 'failed' ? EnhancementIssue.reloadFailed : null,
        );
        expect(frame(), same(base));
        expect(state.readyForAutoReading, isTrue);
        await color(true);
      }
      expect(tester.getRect(finder), bounds);
      expect(scroll.offset, 33);
      expect(settled, 1);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      zoom.dispose();
      scroll.dispose();
    });
  }

  for (final sameKey in [true, false]) {
    testWidgets(
      'evicted pending texture cannot release its replacement, same key $sameKey',
      (tester) async {
        final a = Completer<ui.Image>(), b = Completer<ui.Image>();
        var requests = 0;
        final pool = ReaderTextures(
          budget: () => 16,
          decoder: (_) => requests++ == 0 ? a.future : b.future,
        );
        final owner = Object();
        var evictions = 0;
        void evict() {
          evictions++;
        }

        ui.Image frame() {
          final recorder = ui.PictureRecorder();
          ui.Canvas(recorder).drawColor(Colors.blue, ui.BlendMode.src);
          final picture = recorder.endRecording();
          final image = picture.toImageSync(2, 2);
          picture.dispose();
          return image;
        }

        const size = (width: 2, height: 2);
        final stale = pool.acquire('a', Uint8List(1), size, owner, evict);
        pool.trim(pressure: true);
        expect(evictions, 1);
        final active = pool.acquire(
          sameKey ? 'a' : 'b',
          Uint8List(1),
          size,
          owner,
          evict,
        );
        if (sameKey) b.complete(frame());
        final old = frame();
        a.complete(old);
        await expectLater(stale, throwsA(EnhancementIssue.output));
        expect(old.debugDisposed, isTrue);
        expect(pool.bytes, 16);
        if (!sameKey) b.complete(frame());
        final image = await active;
        expect(image.debugDisposed, isFalse);
        expect(evictions, 1);
        image.dispose();
        pool.release(owner);
        expect(pool.bytes, 0);
        pool.dispose();
      },
    );
  }

  testWidgets(
    'contain comparison clips transparent layers at the content edge, not the letterbox',
    (tester) async {
      final original = img.Image(width: 80, height: 40, numChannels: 4);
      for (final pixel in original) {
        pixel.setRgba(255, 0, 0, pixel.x < 40 ? 0 : 255);
      }
      final boundary = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: RepaintBoundary(
              key: boundary,
              child: ColoredBox(
                color: const Color(0xff00ff00),
                child: ComicImage(
                  image: MemoryImage(img.encodePng(original)),
                  width: 240,
                  height: 40,
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.none,
                ),
              ),
            ),
          ),
        ),
      );
      final state = tester.state<ComicImageState>(find.byType(ComicImage));
      await _wait(tester, state, () => state.hasSettledBase);
      await runWidgetIo(
        tester,
        () => state.enhance(
          EnhancementMode.ai2x,
          ComicPreset.mangaLine,
          scheduler,
          backend: _BlueAi(),
        ),
      );
      await tester.pump();
      expect(state.showingAi, isTrue);
      for (final fraction in [0.0, 0.25, 0.75, 1.0]) {
        state.compareAt(fraction);
        await tester.pump();
        await runWidgetIo(tester, () async {
          final paint =
              boundary.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final raster = await paint.toImage();
          try {
            final data = (await raster.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!;
            expect((raster.width, raster.height), (240, 40));
            for (final x in [60, 80, 90, 110, 130, 150, 159, 180]) {
              for (final y in [10, 30]) {
                final inside = x >= 80 && x < 160;
                final left = x < 80 + fraction * 80;
                final expected = !inside
                    ? 0x00ff00ff
                    : left
                    ? (x < 120 ? 0x00ff00ff : 0xff0000ff)
                    : (y > 20 ? 0x00ff00ff : 0x0000ffff);
                expect(
                  data.getUint32(4 * (y * raster.width + x)),
                  expected,
                  reason: 'fraction=$fraction, pixel ($x,$y)',
                );
              }
            }
          } finally {
            raster.dispose();
          }
        });
      }
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final part in <GalleryImagePart?>[
    GalleryImagePart.full,
    null,
    GalleryImagePart.left,
    GalleryImagePart.right,
  ]) {
    testWidgets(
      'comparison wipe samples both textures without refetch: ${part ?? 'stacked'}',
      (tester) async {
        final oldProcessing = appdata.settings['enableCustomImageProcessing'];
        final oldScript = appdata.settings['customImageProcessing'];
        final oldEnabled = appdata.settings['srEnabled'];
        addTearDown(() {
          ReaderImageProvider.debugProcessImage = null;
          appdata.settings['enableCustomImageProcessing'] = oldProcessing;
          appdata.settings['customImageProcessing'] = oldScript;
          appdata.settings['srEnabled'] = oldEnabled;
        });
        appdata.settings['srEnabled'] = true;
        appdata.settings['enableCustomImageProcessing'] = true;
        appdata.settings['customImageProcessing'] =
            'function processImage(bytes){ return bytes; }';
        final original = img.Image(width: 80, height: 40);
        for (final pixel in original) {
          pixel.setRgb(pixel.x < 40 ? 32 : 192, pixel.y < 20 ? 64 : 160, 96);
        }
        final bytes = img.encodePng(original);
        var reads = 0, modified = 0, processed = 0, settled = 0;
        Uint8List modify(Uint8List data) {
          modified++;
          return Uint8List.fromList(data);
        }

        ReaderImageProvider.debugProcessImage = (data) {
          processed++;
          return Uint8List.fromList(data);
        };
        ImageDownloader.debugLoadComicImageUnwrapped =
            (key, source, cid, eid, {target}) async* {
              reads++;
              yield ImageDownloadProgress(
                currentBytes: bytes.length,
                totalBytes: bytes.length,
                imageBytes: modify(bytes),
                diskCacheKey: ImageDownloader.getComicImageCacheKey(
                  key,
                  source,
                  cid,
                  eid,
                  target: target,
                ),
              );
            };
        final pool = ReaderSources();
        final zoom = PhotoViewController(initialScale: 1)
          ..getInitialScale = () => 1;
        final boundary = GlobalKey();
        final provider = ReaderImageProvider(
          'wipe-$part',
          'source',
          'book',
          'ep',
          1,
          sourceTicket: pool.ticket,
          enableResize: true,
          target: ComicImageLoadTarget(
            logicalWidth: 80,
            fit: ComicImageTargetFit.fitWidth,
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Center(
              child: RepaintBoundary(
                key: boundary,
                child: ComicImage(
                  image: provider,
                  width: 80,
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.none,
                  splitWideImage: part == null,
                  wideImagePart: part,
                  zoomController: zoom,
                  onLoadSettled: () => settled++,
                ),
              ),
            ),
          ),
        );
        final finder = find.byType(ComicImage);
        final state = tester.state<ComicImageState>(finder);
        await _wait(tester, state, () => state.hasSettledBase);
        await tester.pump();
        final bounds = tester.getRect(finder);
        await runWidgetIo(
          tester,
          () => state.enhance(
            EnhancementMode.ai2x,
            ComicPreset.mangaLine,
            scheduler,
            backend: backend,
          ),
        );
        await tester.pump();
        expect(state.showingAi, isTrue);
        zoom.scale = 2;
        zoom.position = const Offset(11, -7);
        await tester.pump();
        final paint =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        for (final fraction in [0.0, 0.5, 1.0, 0.0]) {
          state.compareAt(fraction);
          await tester.pump();
          expect(tester.getRect(finder), bounds);
          expect(zoom.scale, 2);
          expect(zoom.position, const Offset(11, -7));
          await runWidgetIo(tester, () async {
            final raster = await paint.toImage();
            try {
              final pixels = (await raster.toByteData(
                format: ui.ImageByteFormat.rawRgba,
              ))!;
              final band = part == GalleryImagePart.full ? 40 : 80;
              expect(raster.width, 80);
              expect(raster.height, part == null ? 160 : band);
              for (final x in [20, 60]) {
                for (var y = band ~/ 4; y < raster.height; y += band ~/ 2) {
                  final left = switch (part) {
                    GalleryImagePart.full => x < 40,
                    GalleryImagePart.left => true,
                    GalleryImagePart.right => false,
                    null => y >= band,
                  };
                  final bottom = y % band >= band ~/ 2;
                  final offset = (y * raster.width + x) * 4;
                  final expected = x < fraction * raster.width
                      ? [left ? 32 : 192, bottom ? 160 : 64, 96, 255]
                      : [left ? 255 : 0, bottom ? 255 : 0, left ? 0 : 255, 255];
                  expect(
                    List.generate(4, (i) => pixels.getUint8(offset + i)),
                    expected,
                    reason: 'wipe=$fraction x=$x y=$y',
                  );
                }
              }
            } finally {
              raster.dispose();
            }
          });
        }
        state.compareAt(null);
        await tester.pump();
        expect(state.comparing, isFalse);
        expect(state.showingAi, isTrue);
        expect(
          (reads, modified, processed, settled, backend.calls),
          (1, 1, 1, 1, 1),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        zoom.dispose();
        pool.dispose();
      },
    );
  }

  for (final rtl in [false, true]) {
    for (final part in [null, GalleryImagePart.left, GalleryImagePart.right]) {
      testWidgets(
        '2x rtl=$rtl actual source rectangles include both axes for ${part ?? 'split'}',
        (tester) async {
          final boundary = GlobalKey();
          final provider = MemoryImage(
            img.encodePng(img.Image(width: rtl ? 81 : 80, height: 40)),
          );
          await tester.pumpWidget(
            MaterialApp(
              home: Center(
                child: Directionality(
                  textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
                  child: RepaintBoundary(
                    key: boundary,
                    child: ComicImage(
                      image: provider,
                      width: 80,
                      fit: BoxFit.contain,
                      splitWideImage: part == null,
                      wideImagePart: part,
                      matchTextDirection: true,
                    ),
                  ),
                ),
              ),
            ),
          );
          final finder = find.byType(ComicImage);
          final state = tester.state<ComicImageState>(finder);
          await _wait(tester, state, () => state.readyForAutoReading);
          // A frame callback can complete after layout in the last pump.
          await tester.pump();
          final rect = tester.getRect(finder);
          await runWidgetIo(
            tester,
            () => state.enhance(
              EnhancementMode.ai2x,
              ComicPreset.mangaLine,
              scheduler,
              backend: backend,
            ),
          );
          await tester.pump();
          expect(tester.getRect(finder), rect);
          expect(state.enhancementStatus.value.issue, isNull);
          expect(state.enhancementStatus.value.size, (
            width: rtl ? 162 : 160,
            height: 80,
          ));
          final paint =
              boundary.currentContext!.findRenderObject()
                  as RenderRepaintBoundary;
          await runWidgetIo(tester, () async {
            final image = await paint.toImage();
            try {
              final data = (await image.toByteData(
                format: ui.ImageByteFormat.rawRgba,
              ))!;
              void sample(int y, bool left, bool bottom) {
                final i = (y * image.width + 40) * 4;
                expect(data.getUint8(i), left ? 255 : 0);
                expect(data.getUint8(i + 1), bottom ? 255 : 0);
                expect(data.getUint8(i + 2), left ? 0 : 255);
              }

              final left = part == null ? rtl : part == GalleryImagePart.left;
              sample(20, left, false);
              sample(60, left, true);
              if (part == null) {
                sample(100, !rtl, false);
                sample(140, !rtl, true);
              }
            } finally {
              image.dispose();
            }
          });
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
