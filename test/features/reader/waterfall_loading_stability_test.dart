import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'dart:typed_data';
import 'package:image/image.dart' as img;
import 'package:venera_plus/features/reader/automatic_enhancement.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/reader/comic_image.dart';
import 'package:venera_plus/features/reader/images.dart';
import 'package:venera_plus/features/reader/enhancement_panel.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/features/reader/reader_page.dart';
import 'package:venera_plus/features/reader/scaffold.dart';
import 'package:venera_plus/features/settings/reader.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/cache.dart';
import 'package:venera_plus/foundation/image_enhancement/scheduler.dart';
import 'package:venera_plus/foundation/image_enhancement/residency.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/image_provider/reader_image.dart';
import 'package:venera_plus/foundation/res.dart';

import '../../support/sqlite.dart';
import '../../widget_test_io.dart';

const _sourceKey = 'waterfall_loading_fixture';
const _pageCount = 8;
const _viewportSize = Size(400, 600);
const _chapters = ComicChapters({'one': 'One', 'two': 'Two', 'three': 'Three'});
final _type = ComicType.fromKey(_sourceKey);

List<String> _images(int chapter) =>
    List.generate(_pageCount, (i) => 'file://waterfall-$chapter-${i + 1}');

Finder _image(int chapter, int page, {bool skipOffstage = true}) =>
    find.byWidgetPredicate(
      (widget) =>
          widget is ComicImage &&
          widget.image is ReaderImageProvider &&
          (widget.image as ReaderImageProvider).chapter == chapter &&
          (widget.image as ReaderImageProvider).page == page,
      skipOffstage: skipOffstage,
    );

Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

class _ImageStream extends ImageStreamCompleter {
  _ImageStream() {
    complete(40, 60);
  }

  _ImageStream.pending();

  void complete(int width, int height) {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(Colors.grey, ui.BlendMode.src);
    final picture = recorder.endRecording();
    setImage(ImageInfo(image: picture.toImageSync(width, height)));
    picture.dispose();
  }

  void fail() {
    reportError(exception: StateError('Decode failed'), silent: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('瀑布流异步前章插入', () {
    late Directory directory;
    late Database database;
    late Map<String, dynamic> previousSettings;
    late HistoryManager? previousHistory;
    late LocalFavoritesManager? previousFavorites;
    late DataSync? previousSync;
    late _Source source;

    setUp(() async {
      previousSettings = jsonDecode(jsonEncode(appdata.toJson()['settings']));
      previousHistory = HistoryManager.cache;
      previousFavorites = LocalFavoritesManager.cache;
      previousSync = DataSync.instance;
      directory = Directory.systemTemp.createTempSync('waterfall-loading-');
      App.dataPath = directory.path;
      App.cachePath = directory.path;
      database = sqlite3.openInMemory();
      HistoryManager.cache = _History(database);
      ImageFavoriteManager().init();
      LocalFavoritesManager.cache = _Favorites();
      DataSync.instance = _Sync();
      source = _Source();
      ComicSourceManager().add(source);
      LocalManager.resetForTesting();
      LocalManager.debugSkipComicSourceInit = true;
      await LocalManager().init();
      final settings = <String, dynamic>{
        'comicSpecificSettings': <String, dynamic>{},
        'deviceSpecificSettings': <String, dynamic>{},
        'autoReaderMode': false,
        'readerMode': 'waterfallTopToBottom',
        'readerScreenPicNumberForLandscape': 1,
        'readerScreenPicNumberForPortrait': 1,
        'showSingleImageOnFirstPage': false,
        'splitDualPage': false,
        'splitDualPageInvert': false,
        'showChapterComments': false,
        'showChapterCommentsAtEnd': false,
        'enablePageAnimation': true,
        'enableTurnPageByVolumeKey': false,
        'enableClockAndBatteryInfoInReader': false,
        'showPageNumberInReader': false,
        'showSystemStatusBar': true,
        'enableCustomImageProcessing': false,
        'limitImageWidth': false,
        'readerSideMargin': 0,
        'eInkMode': false,
        'preloadImageCount': 1,
        'language': 'en-US',
      };
      settings.forEach((key, value) => appdata.settings[key] = value);
      // 只控制图片与章节返回时机，布局、滚动和进度均执行生产路径。
      for (var chapter = 1; chapter <= 3; chapter++) {
        for (var page = 1; page <= _pageCount; page++) {
          final provider = ReaderImageProvider(
            _images(chapter)[page - 1],
            _sourceKey,
            'waterfall-book',
            _chapters.ids.elementAt(chapter - 1),
            page,
            chapter: chapter,
            enableResize: true,
            target: calculateReaderImageTarget(
              mode: ReaderMode.waterfallTopToBottom,
              viewportSize: _viewportSize,
              devicePixelRatio: 1,
              page: page,
              totalImages: _pageCount,
            ),
          );
          PaintingBinding.instance.imageCache.putIfAbsent(
            provider,
            _ImageStream.new,
          );
        }
      }
    });

    tearDown(() async {
      await ReadingSessionTracker.finishAll();
      ComicSourceManager().remove(_sourceKey);
      LocalManager.resetForTesting();
      HistoryManager.cache = previousHistory;
      LocalFavoritesManager.cache = previousFavorites;
      DataSync.instance = previousSync;
      appdata.settings.replaceAll(previousSettings);
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      ComicImage.clear();
      database.close();
      await directory.delete(recursive: true);
    });

    Future<_ReaderState> openReader(WidgetTester tester, {_FlowAi? ai}) async {
      tester.view.physicalSize = _viewportSize;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final key = GlobalKey<_ReaderState>();
      await tester.pumpWidget(
        MaterialApp(
          home: _Reader(key: key, ai: ai),
        ),
      );
      final reader = key.currentState!;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        source.completeAll();
        ai?.release();
        await tester.pump(const Duration(seconds: 1));
        await reader.drainEnhancements(tester);
      });
      reader.onReaderContentReady();
      await _frames(tester);
      expect(source.requests['one'], hasLength(1));
      expect(tester.takeException(), isNull);
      return reader;
    }

    int itemCount(WidgetTester tester) => tester
        .widget<ScrollablePositionedList>(find.byType(ScrollablePositionedList))
        .itemCount;

    for (final (mode, failLastImage) in [
      (ReaderMode.waterfallTopToBottom, false),
      (ReaderMode.continuousTopToBottom, false),
      (ReaderMode.continuousLeftToRight, false),
      (ReaderMode.continuousRightToLeft, false),
      (ReaderMode.waterfallTopToBottom, true),
    ]) {
      testWidgets('冷启动续读保持第 3 页，$mode，末页失败=$failLastImage', (tester) async {
        const viewport = Size.square(800);
        final images = _images(3).take(4).toList();
        appdata.settings['readerMode'] = mode.key;
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final resumeImage = _ImageStream.pending();
        final lastImage = _ImageStream.pending();
        for (var page = 1; page <= images.length; page++) {
          final provider = ReaderImageProvider(
            images[page - 1],
            _sourceKey,
            'waterfall-book',
            'three',
            page,
            chapter: 3,
            enableResize: true,
            target: calculateReaderImageTarget(
              mode: mode,
              viewportSize: viewport,
              devicePixelRatio: 1,
              page: page,
              totalImages: images.length,
            ),
          );
          PaintingBinding.instance.imageCache.putIfAbsent(
            provider,
            () => switch (page) {
              3 => resumeImage,
              4 => lastImage,
              _ => _ImageStream(),
            },
          );
        }

        final key = GlobalKey<_ReaderState>();
        await tester.pumpWidget(
          MaterialApp(home: _Reader(key: key, loadSavedPosition: true)),
        );
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          source.completeAll();
          await tester.pump(const Duration(seconds: 1));
        });
        await _frames(tester);
        source.complete('three', result: Res(images));
        await _frames(tester);
        final reader = key.currentState!;
        final flow = reader.imageViewController as ContinuousModeState;
        final position = flow.scrollController.position;
        final history = HistoryManager.cache! as _History;

        double leadingEdge() {
          final rect = tester.getRect(_image(3, 3));
          if (mode.isTopToBottom) return rect.top;
          return mode == ReaderMode.continuousRightToLeft
              ? viewport.width - rect.right
              : rect.left;
        }

        void expectSavedPage({double leading = 0}) {
          expect(leadingEdge(), closeTo(leading, 0.5));
          expect(reader.chapter, 3);
          expect(reader.page, 3);
          expect(reader.history?.page, 3);
          expect(history.recordedPositions.map((entry) => entry.page), [3]);
        }

        expectSavedPage();
        final resumeExtent = failLastImage ? 30 : 55;
        resumeImage.complete(
          mode.isTopToBottom ? 80 : resumeExtent,
          mode.isTopToBottom ? resumeExtent : 80,
        );
        await _frames(tester);
        expectSavedPage();
        if (failLastImage) {
          lastImage.fail();
        } else {
          // 末页解码后的主轴尺寸与 300 像素占位图相同。
          lastImage.complete(
            mode.isTopToBottom ? 80 : 30,
            mode.isTopToBottom ? 30 : 80,
          );
        }
        await _frames(tester);

        final remaining = position.maxScrollExtent - position.pixels;
        if (failLastImage) {
          // 真实章末短于视口。列表靠齐底边时，历史仍保留续读第 3 页。
          expectSavedPage(leading: 800 - 300 - 300 - 96);
          expect(remaining, closeTo(0, 0.5));
        } else {
          expectSavedPage();
          // 正文还剩 50 像素，瀑布流另有原有的章末提示。
          expect(remaining, closeTo(mode.isWaterfall ? 146 : 50, 0.5));
        }
        expect(reader.toPage(2, animated: false), isTrue);
        await _frames(tester);
        expect(reader.page, 2);
        expect(history.recordedPositions.last.page, 2);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('章节交界开关实时生效并保留预载、原图索引和跨章进度', (tester) async {
      const key = 'showChapterDividers';
      appdata.settings.remove(key);
      final reader = await openReader(tester);
      final flow = reader.imageViewController as ContinuousModeState;
      final label = find.text('Continue to Two');
      expect(label, findsNothing);
      source.complete('one');
      await _frames(tester);
      expect(label, findsOneWidget);
      expect(itemCount(tester), 2 * _pageCount + 2);
      expect((reader.chapter, reader.page), (2, 1));
      reader.navigationEvents.clear();

      tester.state<_ScaffoldState>(find.byType(_Scaffold)).openSetting();
      tester.binding.scheduleFrame();
      await tester.pumpAndSettle();
      final setting = find.byWidgetPredicate(
        (widget) => widget is SwitchSetting && widget.settingKey == key,
      );
      await tester.scrollUntilVisible(
        setting,
        300,
        maxScrolls: 40,
        scrollable: find
            .descendant(
              of: find.byType(ReaderSettings),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      final toggle = find.descendant(
        of: setting,
        matching: find.byType(Switch),
      );
      expect(tester.widget<Switch>(toggle).value, isTrue);
      await tester.runAsync(() => tester.tap(toggle));
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(toggle).value, isFalse);
      Navigator.of(tester.element(setting)).pop();
      await tester.pumpAndSettle();
      await runWidgetIo(tester, () async {
        await appdata.waitForQueuedDataSaves();
      });
      final saved = jsonDecode(
        File('${directory.path}/appdata.json').readAsStringSync(),
      );
      expect(saved['settings'][key], isFalse);
      expect(label, findsNothing);
      final column = find
          .ancestor(of: _image(2, 1), matching: find.byType(Column))
          .first;
      expect(
        tester.getTopLeft(_image(2, 1)).dy - tester.getTopLeft(column).dy,
        8,
      );
      expect(reader.navigationEvents, isEmpty);
      expect(flow.getImageReferenceByIndex(0)?.imageKey, _images(2).first);
      expect(
        flow.getImageReferenceByOffset(tester.getCenter(_image(2, 1)))?.eid,
        'two',
      );

      flow.itemScrollController.jumpTo(index: _pageCount);
      await _frames(tester);
      expect((reader.chapter, reader.page), (1, _pageCount));
      expect(
        flow.getImageReferenceByIndex(_pageCount - 1)?.imageKey,
        _images(1).last,
      );
      flow.itemScrollController.jumpTo(index: _pageCount + 1);
      await _frames(tester);
      expect((reader.chapter, reader.page), (2, 1));
      expect(reader.navigationEvents.last.chapter, 2);
      expect(reader.navigationEvents.last.page, 1);
      appdata.settings[key] = true;
      await _frames(tester);
      expect(label, findsOneWidget);
      expect(source.requests['one'], hasLength(1));
      expect(itemCount(tester), 2 * _pageCount + 2);
      expect(tester.takeException(), isNull);
    });

    testWidgets('保留请求期间滚到的最新图片及部分偏移', (tester) async {
      final reader = await openReader(tester);
      final flow = reader.imageViewController as ContinuousModeState;
      flow.itemScrollController.jumpTo(index: 3, alignment: -0.35);
      await _frames(tester);
      final before = tester.getRect(_image(2, 3));
      expect(before.top, lessThan(0));
      final page = reader.page;
      final scaffold = tester.state<_ScaffoldState>(find.byType(_Scaffold));
      scaffold.fullUpdates = 0;
      scaffold.pageUpdates = 0;
      reader.navigationEvents.clear();

      source.complete('one');
      await _frames(tester);

      expect(itemCount(tester), _pageCount * 2 + 2);
      expect(tester.getRect(_image(2, 3)).top, closeTo(before.top, 0.01));
      expect(reader.chapter, 2);
      expect(reader.page, page);
      expect(reader.navigationEvents, isEmpty);
      expect(scaffold.fullUpdates, 0);
      expect(scaffold.pageUpdates, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('前章返回时保持拖动响应，空闲后恢复最终锚点', (tester) async {
      final reader = await openReader(tester);
      final flow = reader.imageViewController as ContinuousModeState;
      flow.itemScrollController.jumpTo(index: 3, alignment: -0.2);
      await _frames(tester);
      final gesture = await tester.startGesture(const Offset(200, 350));
      var gestureActive = true;
      addTearDown(() async {
        if (gestureActive) await gesture.cancel();
      });
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump();
      final before = tester.getRect(_image(2, 3));

      source.complete('one');
      await _frames(tester);
      expect(itemCount(tester), _pageCount + 2);
      expect(flow.scrollController.position.isScrollingNotifier.value, isTrue);
      expect(tester.getRect(_image(2, 3)).top, closeTo(before.top, 0.01));
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
      final finalTop = tester.getRect(_image(2, 3)).top;
      expect(finalTop, closeTo(before.top - 40, 0.01));
      await tester.pump(const Duration(milliseconds: 300));
      await gesture.up();
      gestureActive = false;
      await tester.pumpAndSettle();

      expect(itemCount(tester), _pageCount * 2 + 2);
      expect(tester.getRect(_image(2, 3)).top, closeTo(finalTop, 0.01));
      expect(reader.chapter, 2);
      expect(tester.takeException(), isNull);
    });

    for (final animated in [false, true]) {
      testWidgets('主动翻页后丢弃迟到前章，animated=$animated', (tester) async {
        final reader = await openReader(tester);
        expect(reader.toPage(5, animated: animated), isTrue);
        await tester.pumpAndSettle();
        final before = tester.getRect(_image(2, 5));
        source.complete('one');
        await _frames(tester);

        expect(itemCount(tester), _pageCount + 2);
        expect(tester.getRect(_image(2, 5)).top, closeTo(before.top, 0.01));
        expect(reader.chapter, 2);
        expect(reader.page, 5);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('旧请求完成不清除新的前章加载状态', (tester) async {
      final reader = await openReader(tester);
      final flow = reader.imageViewController as ContinuousModeState;
      expect(reader.toPage(3, animated: false), isTrue);
      await _frames(tester);
      flow.itemScrollController.jumpTo(index: 1);
      await _frames(tester);
      expect(source.requests['one'], hasLength(2));

      source.complete('one');
      await _frames(tester);
      flow.onPositionChanged();
      await _frames(tester);
      expect(source.requests['one'], hasLength(2));
      expect(itemCount(tester), _pageCount + 2);
      source.complete('one', request: 1);
      await _frames(tester);
      expect(itemCount(tester), _pageCount * 2 + 2);
      expect(reader.chapter, 2);
      expect(tester.takeException(), isNull);
    });

    for (final empty in [false, true]) {
      testWidgets('导航${empty ? '空章节' : '失败'}后仍可继续滚动阅读', (tester) async {
        final reader = await openReader(tester);
        final flow = reader.imageViewController as ContinuousModeState;
        expect(reader.toChapter(3), isTrue);
        await tester.pump();
        source.complete(
          'three',
          result: empty ? const Res([]) : const Res.error('offline'),
        );
        await _frames(tester);

        expect(reader.imageViewController, same(flow));
        expect(reader.isLoading, isFalse);
        expect(reader.chapter, 2);
        expect(itemCount(tester), _pageCount + 2);
        flow.itemScrollController.jumpTo(index: 3);
        await _frames(tester);
        expect(reader.page, 3);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets(
      'enhancement panel ignores detached lists across jumps, reload and bookmark',
      (tester) async {
        appdata.settings['srEnabled'] = true;
        final reader = await openReader(tester);
        final scaffold = tester.state<_ScaffoldState>(find.byType(_Scaffold));
        scaffold.openOrClose();
        await _frames(tester);
        await tester.pump(const Duration(milliseconds: 220));
        await tester.tap(find.byTooltip('Compare page enhancements'));
        Future<void> frames() async {
          for (var i = 0; i < 12; i++) {
            await tester.pump(const Duration(milliseconds: 20));
            expect(tester.takeException(), isNull);
            expect(find.byType(EnhancementPanel), findsOneWidget);
            if (reader.isLoading) expect(reader.visibleEnhancements, isEmpty);
            for (final page in reader.visibleEnhancements.values) {
              expect(page.activeForEnhancement, isTrue);
              expect(page.mounted, isTrue);
            }
          }
        }

        await frames();
        expect(
          reader.visibleEnhancements.keys.any((s) => s.chapter == 2),
          isTrue,
        );
        expect(reader.toChapter(3), isTrue);
        await tester.pump();
        expect(reader.visibleEnhancements, isEmpty);
        source.complete('three', request: source.requests['three']!.length - 1);
        await frames();
        expect(reader.chapter, 3);
        expect(
          reader.visibleEnhancements.keys.any((s) => s.chapter == 2),
          isFalse,
        );
        expect(reader.toChapter(2), isTrue);
        await tester.pump();
        source.complete('two', request: source.requests['two']!.length - 1);
        await frames();
        expect(reader.chapter, 2);
        reader.reloadAt(chapter: 3, page: 1);
        await frames();
        expect(
          reader.visibleEnhancements.keys.any((s) => s.chapter == 2),
          isFalse,
        );
        expect(
          reader.goToBookmark(
            ImageFavorite(
              1,
              _images(1).first,
              false,
              'one',
              reader.cid,
              1,
              reader.sourceKey,
              'One',
            ),
          ),
          isTrue,
        );
        await frames();
        expect(reader.visibleEnhancements, isEmpty);
        reader.reloadAt(chapter: 1, page: 1);
        await frames();
        expect(
          reader.visibleEnhancements.keys.any((s) => s.chapter == 3),
          isFalse,
        );
      },
    );

    testWidgets(
      'mounted candidates cannot evict visible flow inputs or oscillate under pressure',
      (tester) async {
        final pool = ReaderSources(maxCount: 2, maxBytes: 12);
        addTearDown(pool.dispose);
        final current = Uint8List(6);
        final old = Uint8List(6);
        final incoming = Uint8List(6);
        final first = Object(), second = Object();
        pool.visible = {first};
        expect(pool.put(first, current), isTrue);
        final warm = pool.pin(old)!;
        expect(pool.put(second, incoming, speculative: true), isFalse);
        expect(pool.read(first), same(current));
        var capacity = 0;
        pool.onCapacity = () => capacity++;
        warm.release();
        expect(capacity, 1);
        expect(pool.put(second, incoming, speculative: true), isTrue);
        pool.visible = {first, second};
        expect(pool.put('outside', Uint8List(6), speculative: true), isFalse);
        expect(pool.read(first), same(current));
        expect(pool.read(second), same(incoming));
        var limit = 16;
        var decodes = 0;
        final textures = ReaderTextures(
          budget: () => limit,
          decoder: (_) async {
            decodes++;
            final recorder = ui.PictureRecorder();
            ui.Canvas(recorder).drawColor(Colors.blue, ui.BlendMode.src);
            final picture = recorder.endRecording();
            final image = picture.toImageSync(2, 2);
            picture.dispose();
            return image;
          },
        );
        addTearDown(textures.dispose);
        textures.visible = {first, second};
        const size = (width: 2, height: 2);
        var evictions = 0;
        final a = await textures.acquire(
          'a',
          current,
          size,
          first,
          () => evictions++,
          protectVisible: true,
        );
        a.dispose();
        await expectLater(
          textures.acquire(
            'b',
            incoming,
            size,
            second,
            () => evictions++,
            protectVisible: true,
          ),
          throwsA(EnhancementIssue.texture),
        );
        expect((evictions, decodes), (0, 1));
        expect(textures.fits('b', size), isFalse);
        textures.visible = {second};
        textures.trim(pressure: true);
        expect((evictions, textures.bytes), (1, 0));
        expect(textures.fits('b', size), isTrue);
        final b = await textures.acquire(
          'b',
          incoming,
          size,
          second,
          () => evictions++,
          protectVisible: true,
        );
        b.dispose();
        limit = 8;
        textures.trim();
        expect(textures.fits('b', size), isFalse);
        limit = 16;
        expect(textures.fits('b', size), isTrue);
        expect((evictions, decodes), (2, 2));
      },
    );

    testWidgets(
      'visible input survives blocked resolution and a texture miss recovers without disk',
      (tester) async {
        appdata.settings['srEnabled'] = true;
        final ai = _FlowAi(pressure: true);
        for (final id in [21, 22]) {
          final png = img.encodePng(
            img.Image(width: 40, height: 60)..setPixelRgb(0, 0, id, 0, 0),
          );
          // Two valid small images, each backed by a distinct 13 MiB view.
          final buffer = Uint8List(13 << 20)..setAll(0, png);
          final bytes = Uint8List.sublistView(buffer, 0, png.length);
          ai.frames[id] = bytes;
          _FlowSource(2, id % 10).attach(bytes);
        }
        final reader = await openReader(tester, ai: ai);
        final flow = reader.imageViewController as ContinuousModeState;
        final pool = reader.enhancementSources;
        ComicImageState? page(int number) => reader.visibleEnhancements.entries
            .where((e) => e.key.chapter == 2 && e.key.page == number)
            .firstOrNull
            ?.value;
        Future<void> until(bool Function() settled) async {
          final clock = Stopwatch()..start();
          while (!settled() && clock.elapsed < const Duration(seconds: 10)) {
            await tester.pump(const Duration(milliseconds: 16));
            await tester.runAsync(() => Future<void>.delayed(Duration.zero));
            expect(pool.bytes, lessThanOrEqualTo(pool.maxBytes));
            expect(tester.takeException(), isNull);
          }
          expect(
            settled(),
            isTrue,
            reason:
                'inputs=${ai.calls}, slots=${reader.visibleEnhancements.keys}, '
                'first=${page(1)?.enhancementStatus.value}, second=${page(2)?.enhancementStatus.value}',
          );
        }

        await until(() => ai.resolving && page(1) != null);
        final first = page(1)!;
        expect(pool.pinnedCount, 1);
        expect(pool.read(first.sourceIdentity), same(ai.frames[21]));
        final viewport = tester.getRect(find.byType(ScrollablePositionedList));
        final firstRect = tester.getRect(_image(2, 1));
        flow.scrollController.jumpTo(
          flow.scrollController.offset +
              firstRect.bottom -
              viewport.bottom +
              120,
        );
        await until(
          () =>
              page(2)?.enhancementStatus.value.issue ==
              EnhancementIssue.sourceBudget,
        );
        expect(page(1), same(first));
        expect(pool.read(first.sourceIdentity), same(ai.frames[21]));
        expect(ai.calls, isEmpty);
        ai.resolveGate.complete();
        await until(() => ai.blocked != null);
        expect(ai.calls, [21]);
        expect(pool.pinnedCount, 1);
        ai.release();
        // No refresh or interaction here: returning quota must wake page two.
        await until(
          () =>
              page(1)?.showingAi == true &&
              page(2)?.enhancementStatus.value.issue ==
                  EnhancementIssue.texture,
        );
        expect(ai.calls, [21, 22]);
        expect(pool.pinnedCount, 0);
        expect(reader.enhancementTextures.bytes, 80 * 120 * 4);
        expect(reader.enhancements.cache.directory.existsSync(), isFalse);
        final second = page(2)!;
        expect(pool.read(second.sourceIdentity), same(ai.frames[22]));
        final secondRect = tester.getRect(_image(2, 2));
        flow.scrollController.jumpTo(
          flow.scrollController.offset + secondRect.top - viewport.top,
        );
        await until(() => page(1) == null && page(2)?.showingAi == true);
        expect(page(2), same(second));
        expect(page(2)!.enhancementStatus.value.cached, isFalse);
        expect(page(2)!.enhancementStatus.value.issue, isNull);
        expect(ai.calls, [21, 22, 22]);
        expect(reader.enhancementTextures.bytes, 80 * 120 * 4);
        expect(pool.pinnedCount, 0);
      },
      skip: !ExternalCliImageEnhancer.supported,
    );

    testWidgets(
      'automatic AI abandons offscreen work and keeps the prepend and cross-chapter anchors',
      (tester) async {
        appdata.settings['srEnabled'] = true;
        final ai = _FlowAi();
        for (final id in [21, 23, 24, 18]) {
          final provider = _FlowSource(id ~/ 10, id % 10);
          provider.attach(ai.frames[id]!);
        }
        final reader = await openReader(tester, ai: ai);
        expect(reader.automaticEnhancement.enabled, isTrue);
        final flow = reader.imageViewController as ContinuousModeState;
        ComicImageState? visible(int chapter, int page) => reader
            .visibleEnhancements
            .entries
            .where((e) => e.key.chapter == chapter && e.key.page == page)
            .firstOrNull
            ?.value;
        Future<void> until(bool Function() ready) async {
          final watch = Stopwatch()..start();
          while (!ready() && watch.elapsed < const Duration(seconds: 10)) {
            await tester.pump(const Duration(milliseconds: 16));
            await tester.runAsync(() => Future<void>.delayed(Duration.zero));
            expect(tester.takeException(), isNull);
          }
          expect(
            ready(),
            isTrue,
            reason:
                'Inputs: ${ai.calls}, enabled: ${reader.automaticEnhancement.enabled}, '
                'pages: ${reader.visibleEnhancements.entries.map((e) => (e.key, e.value.enhancementStatus.value, reader.enhancementSources.read(e.value.sourceIdentity)?.length))}',
          );
          await tester.pump();
        }

        await until(() => visible(2, 1) != null);
        expect(visible(2, 1)!.sourceFrame?.input?.target, same(ai.frames[21]));
        await until(() => ai.blocked != null);
        final abandoned = visible(2, 1)!;
        expect(abandoned.enhancementStatus.value.busy, isTrue);
        final resident = reader.enhancementSources;
        expect(resident.read(abandoned.sourceIdentity), same(ai.frames[21]));
        reader.didHaveMemoryPressure();
        expect(resident.read(abandoned.sourceIdentity), same(ai.frames[21]));
        expect(resident.pinnedCount, 1);
        expect(ai.blocked!.canceled, isFalse);
        flow.itemScrollController.jumpTo(index: 3, alignment: -0.2);
        await until(
          () =>
              ai.blocked!.canceled &&
              visible(2, 3) != null &&
              !flow.scrollController.position.isScrollingNotifier.value,
        );
        final anchor = tester.getRect(_image(2, 3));
        ai.release();
        await until(
          () =>
              visible(2, 3)?.showingAi == true &&
              visible(2, 4)?.showingAi == true,
        );
        expect(abandoned.showingAi, isFalse);
        expect(tester.getRect(_image(2, 3)), anchor);
        expect(source.requests['one']!.single.isCompleted, isFalse);
        source.complete('one');
        await until(
          () =>
              itemCount(tester) == _pageCount * 2 + 2 &&
              visible(2, 3)?.showingAi == true &&
              flow.isActiveEnhancementPage(visible(2, 3)!),
        );
        expect(tester.getRect(_image(2, 3)).top, closeTo(anchor.top, 0.01));
        expect((reader.chapter, reader.page), (2, 3));

        flow.itemScrollController.jumpTo(index: _pageCount);
        await _frames(tester);
        final viewport = tester.getRect(find.byType(ScrollablePositionedList));
        final neighbor = _image(2, 1, skipOffstage: false);
        final delta = tester.getRect(neighbor).top - viewport.bottom + 32;
        flow.scrollController.jumpTo(flow.scrollController.offset + delta);
        await until(
          () => visible(1, _pageCount) != null && visible(2, 1) != null,
        );
        final top = tester.getRect(_image(1, _pageCount)).top;
        await until(
          () =>
              visible(1, _pageCount)?.showingAi == true &&
              visible(2, 1)?.showingAi == true,
        );
        expect(
          tester.getRect(neighbor).intersect(viewport).height,
          closeTo(32, 1),
        );
        expect(tester.getRect(_image(1, _pageCount)).top, closeTo(top, 0.01));
        expect((reader.chapter, reader.page), (1, _pageCount));
        expect(ai.calls.where((id) => id == 21), hasLength(2));
        expect(ai.calls, containsAll([18, 23, 24]));
        expect(
          reader.visibleEnhancements.values.every(flow.isActiveEnhancementPage),
          isTrue,
        );
        expect(tester.takeException(), isNull);
      },
      skip: !ExternalCliImageEnhancer.supported,
    );

    testWidgets(
      'newly visible neighboring chapter refreshes slots without a page turn',
      (tester) async {
        appdata.settings['srEnabled'] = true;
        final reader = await openReader(tester);
        final flow = reader.imageViewController as ContinuousModeState;
        final scaffold = tester.state<_ScaffoldState>(find.byType(_Scaffold));
        scaffold.openOrClose();
        // Chapter one deliberately stays pending until after the panel opens.
        // Its indeterminate loading indicator never settles in the meantime.
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(source.requests['one']!.single.isCompleted, isFalse);
        final compare = find.byTooltip('Compare page enhancements');
        expect(compare.hitTestable(), findsOneWidget);
        await tester.tap(compare);
        await _frames(tester);
        expect(reader.visibleEnhancements, isNotEmpty);
        final revision = reader.enhancementPageChanges.value;
        for (var i = 0; i < 4; i++) {
          reader.refreshEnhancementPages();
          await tester.pump(const Duration(milliseconds: 16));
          expect(reader.enhancementPageChanges.value, revision);
        }
        final first = reader.visibleEnhancements.values.first;
        await first.enhance(
          EnhancementMode.crisp,
          ComicPreset.mangaLine,
          reader.enhancements,
        );
        expect(
          first.enhancementStatus.value.issue,
          EnhancementIssue.unavailable,
        );
        expect(find.byType(EnhancementPanel), findsOneWidget);
        source.complete('one');
        await _frames(tester);
        expect(tester.takeException(), isNull);
        expect(source.requests['one']!.single.isCompleted, isTrue);
        flow.itemScrollController.jumpTo(index: _pageCount);
        await _frames(tester);
        final anchor = (reader.chapter, reader.page);
        expect(anchor, (1, _pageCount));
        // The next list item starts with a wrapping chapter divider. Measure
        // the image itself, including it in the finder while still offscreen.
        final neighbor = _image(2, 1, skipOffstage: false);
        final state = tester.state<ComicImageState>(neighbor);
        expect(state.hasSettledBase, isTrue);
        expect(flow.isActiveEnhancementPage(state), isTrue);
        final slot = state.slot!;
        final viewport = tester.getRect(find.byType(ScrollablePositionedList));
        final before = tester.getRect(neighbor);
        expect(before.top, greaterThanOrEqualTo(viewport.bottom));
        expect(reader.visibleEnhancements.containsKey(slot), isFalse);
        const reveal = 32.0;
        final delta = before.top - viewport.bottom + reveal;
        expect(delta, lessThan(tester.getRect(_image(1, _pageCount)).height));
        final old = reader.enhancementPageChanges.value;
        flow.scrollController.jumpTo(flow.scrollController.offset + delta);
        await _frames(tester);
        final intersection = tester.getRect(neighbor).intersect(viewport);
        expect(intersection.width, greaterThan(1));
        expect(intersection.height, closeTo(reveal, 1));
        expect((reader.chapter, reader.page), anchor);
        expect(reader.visibleEnhancements[slot], same(state));
        expect(reader.enhancementPageChanges.value, old + 1);
        await _frames(tester);
        expect(reader.enhancementPageChanges.value, old + 1);
        expect(
          reader.visibleEnhancements.values.every(flow.isActiveEnhancementPage),
          isTrue,
        );
        final scrolling = flow.itemScrollController.scrollTo(
          index: 2,
          duration: const Duration(milliseconds: 200),
        );
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          expect(
            reader.visibleEnhancements.values
                .where((s) => s.activeForEnhancement)
                .every(flow.isActiveEnhancementPage),
            isTrue,
          );
        }
        await scrolling;
        await _frames(tester);
        expect(
          reader.visibleEnhancements.values.every(flow.isActiveEnhancementPage),
          isTrue,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('主动跳章重置后丢弃旧前章及后章结果', (tester) async {
      final reader = await openReader(tester);
      final flow = reader.imageViewController as ContinuousModeState;
      flow.itemScrollController.jumpTo(index: _pageCount);
      await _frames(tester);
      expect(source.requests['three'], hasLength(1));

      expect(reader.toChapter(1), isTrue);
      await tester.pump();
      expect(source.requests['one'], hasLength(2));
      source.complete('one', request: 1);
      await _frames(tester);
      expect(reader.chapter, 1);
      expect(reader.page, 1);
      final before = tester.getRect(_image(1, 1));
      reader.navigationEvents.clear();

      source.complete('one');
      source.complete('three');
      await _frames(tester);

      expect(itemCount(tester), _pageCount + 2);
      expect(tester.getRect(_image(1, 1)).top, closeTo(before.top, 0.01));
      expect(reader.chapter, 1);
      expect(reader.page, 1);
      expect(reader.navigationEvents, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('重载时丢弃已返回且正在等待空闲的前章', (tester) async {
      final reader = await openReader(tester);
      final oldFlow = reader.imageViewController as ContinuousModeState;
      final gesture = await tester.startGesture(const Offset(200, 350));
      var gestureActive = true;
      addTearDown(() async {
        if (gestureActive) await gesture.cancel();
      });
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
      source.complete('one');
      await _frames(tester);
      expect(
        oldFlow.scrollController.position.isScrollingNotifier.value,
        isTrue,
      );

      reader.reloadAt(chapter: 3, page: 3);
      await tester.pump();
      await gesture.cancel();
      gestureActive = false;
      await _frames(tester);

      expect(oldFlow.mounted, isFalse);
      expect(reader.imageViewController, isNot(same(oldFlow)));
      expect(itemCount(tester), _pageCount + 2);
      expect(reader.chapter, 3);
      expect(reader.page, 3);
      expect(tester.takeException(), isNull);
    });

    for (final waitingForIdle in [false, true]) {
      testWidgets('退出取消迟到加载或空闲等待，waitingForIdle=$waitingForIdle', (
        tester,
      ) async {
        final reader = await openReader(tester);
        final flow = reader.imageViewController as ContinuousModeState;
        TestGesture? gesture;
        if (waitingForIdle) {
          gesture = await tester.startGesture(const Offset(200, 350));
          await gesture.moveBy(const Offset(0, -40));
          await tester.pump();
          source.complete('one');
          await _frames(tester);
          expect(
            flow.scrollController.position.isScrollingNotifier.value,
            isTrue,
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await gesture?.cancel();
        if (!waitingForIdle) source.complete('one');
        await tester.pump(const Duration(seconds: 1));

        expect(flow.mounted, isFalse);
        expect(reader.imageViewController, isNull);
        expect(tester.takeException(), isNull);
      });
    }
  }, skip: !isSqliteAvailable());
}

class _Reader extends Reader {
  _Reader({super.key, this.loadSavedPosition = false, this.ai})
    : super(
        type: _type,
        cid: 'waterfall-book',
        name: 'Waterfall book',
        chapters: _chapters,
        initialChapter: loadSavedPosition ? null : 2,
        initialPage: loadSavedPosition ? null : 1,
        history: History.fromMap({
          'id': 'waterfall-book',
          'type': _type.value,
          'time': 1000,
          'title': 'Waterfall book',
          'ep': loadSavedPosition ? 3 : 2,
          'page': loadSavedPosition ? 3 : 1,
        }),
        author: '',
        tags: const [],
      );

  final bool loadSavedPosition;
  final _FlowAi? ai;

  @override
  ReaderState createState() => _ReaderState();
}

class _ReaderState extends ReaderState {
  // ReaderState's default scheduler owns the process-wide cache. Its serial
  // Future chain must never outlive the FakeAsync zone of a widget test.
  late final bool _pressure = (widget as _Reader).ai?.pressure == true;
  late final _fixtureTextures = _pressure
      ? ReaderTextures(budget: () => 80 * 120 * 4)
      : super.enhancementTextures;
  @override
  ReaderTextures get enhancementTextures => _fixtureTextures;
  ImageEnhancementScheduler? _fixtureScheduler;
  @override
  ImageEnhancementScheduler get enhancements =>
      _fixtureScheduler ??= ImageEnhancementScheduler(
        sources: enhancementSources,
        cache: ImageEnhancementCache(
          Directory('${App.cachePath}/sr_cache'),
          limitBytes: () =>
              _pressure ? 1 : (appdata.settings['srCacheMiB'] as int) << 20,
        ),
      );

  // The superclass invalidates its private scheduler, so forward the same
  // lifecycle events to the fixture instance as well as running its real logic.
  @override
  void invalidateEnhancements({bool configurationChanged = false}) {
    super.invalidateEnhancements(configurationChanged: configurationChanged);
    _fixtureScheduler?.invalidate(resetFailures: configurationChanged);
  }

  @override
  void dispose() {
    _fixtureScheduler?.invalidate();
    super.dispose();
  }

  Future<void> drainEnhancements(WidgetTester tester) async {
    final scheduler = _fixtureScheduler;
    if (scheduler == null) return;
    await runWidgetIo(tester, () async {
      // Cancellation settles subscribers before the global worker exits.
      // This zero-budget restore queues behind it and stops before disk I/O.
      await scheduler.restore('fixture-drain', (width: 1, height: 1), 0).result;
      await scheduler.cache.size();
    });
  }

  late final _fixturePolicy = _createPolicy();
  AutomaticEnhancement _createPolicy() {
    final ai = (widget as _Reader).ai;
    return ai == null ? super.automaticEnhancement : _FlowAutomatic(this, ai);
  }

  @override
  AutomaticEnhancement get automaticEnhancement => _fixturePolicy;
  final navigationEvents =
      <({int chapter, int page, ReadingNavigationSource source})>[];
  int _reload = 0;
  bool get _loadSavedPosition => (widget as _Reader).loadSavedPosition;

  @override
  void initState() {
    super.initState();
    if (!_loadSavedPosition) images = _images(2);
  }

  void reloadAt({required int chapter, required int page}) {
    onReaderContentLoading();
    setState(() {
      this.chapter = chapter;
      pageValue = page;
      images = _images(chapter);
      _reload++;
    });
    onReaderContentReady();
  }

  @override
  void setImageCacheSize() {}
  @override
  void initReaderWindow() {}
  @override
  void disposeReaderWindow() {}
  @override
  void updateHistory({
    ReadingNavigationSource source = ReadingNavigationSource.passive,
    String? commandId,
    bool recordProgress = true,
  }) {
    navigationEvents.add((chapter: chapter, page: page, source: source));
    if (_loadSavedPosition) {
      super.updateHistory(
        source: source,
        commandId: commandId,
        recordProgress: recordProgress,
      );
    }
  }

  @override
  Widget build(BuildContext context) => _Scaffold(
    child: _loadSavedPosition
        ? const ReaderImages()
        : ContinuousMode(key: ValueKey(_reload), crossChapter: true),
  );
}

class _FlowSource extends ReaderImageProvider {
  _FlowSource(int chapter, int page)
    : super(
        _images(chapter)[page - 1],
        _sourceKey,
        'waterfall-book',
        _chapters.ids.elementAt(chapter - 1),
        page,
        chapter: chapter,
        enableResize: true,
        target: calculateReaderImageTarget(
          mode: ReaderMode.waterfallTopToBottom,
          viewportSize: _viewportSize,
          devicePixelRatio: 1,
          page: page,
          totalImages: _pageCount,
        ),
      );

  void attach(Uint8List bytes) {
    final stream = PaintingBinding.instance.imageCache.putIfAbsent(
      this,
      () => throw StateError('Missing waterfall fixture stream'),
    )!;
    onDecodedBytes(stream, bytes);
  }
}

class _FlowAutomatic extends AutomaticEnhancement {
  _FlowAutomatic(super.reader, this.ai);
  final _FlowAi ai;
  @override
  Future<ExternalCliImageEnhancer> resolve() async {
    if (ai.pressure && !ai.resolving) {
      ai.resolving = true;
      await ai.resolveGate.future;
    }
    return ai;
  }
}

class _FlowAi extends ExternalCliImageEnhancer {
  _FlowAi({this.pressure = false})
    : super(engine: 'fixture', executable: '', models: '', modelId: 'flow');
  final bool pressure;
  bool resolving = false;
  final resolveGate = Completer<void>();
  final calls = <int>[];
  final frames = {
    for (final id in [21, 23, 24, 18])
      id: img.encodePng(
        img.Image(width: 40, height: 60)..setPixelRgb(0, 0, id, 0, 0),
      ),
  };
  final _gate = Completer<void>();
  EnhancementCancellation? blocked;
  void release() {
    if (!resolveGate.isCompleted) resolveGate.complete();
    if (!_gate.isCompleted) _gate.complete();
  }

  @override
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  ) async {
    final id = img.decodePng(source)!.getPixel(0, 0).r.toInt();
    calls.add(id);
    if (id == 21 && blocked == null) {
      blocked = token;
      await _gate.future;
    }
    return img.encodePng(
      img.Image(width: 80, height: 120)..setPixelRgb(0, 0, id, 0, 0),
    );
  }
}

class _Scaffold extends ReaderScaffold {
  const _Scaffold({required super.child});

  @override
  State<ReaderScaffold> createState() => _ScaffoldState();
}

class _ScaffoldState extends ReaderScaffoldState {
  int fullUpdates = 0;
  int pageUpdates = 0;

  @override
  void update() {
    fullUpdates++;
    super.update();
  }

  @override
  void updatePage() {
    pageUpdates++;
    super.updatePage();
  }
}

class _Source extends Fake implements ComicSource {
  final requests = <String, List<Completer<Res<List<String>>>>>{};

  @override
  String get key => _sourceKey;
  @override
  String get filePath => '';
  @override
  String get name => 'Waterfall';
  @override
  get updateReadProgressFunc => null;
  @override
  get sendChapterCommentFunc => null;
  @override
  get chapterCommentsLoader => null;
  @override
  LoadComicPagesFunc get loadComicPages => (_, chapter) {
    final pending = Completer<Res<List<String>>>();
    requests.putIfAbsent(chapter!, () => []).add(pending);
    return pending.future;
  };

  void complete(String chapter, {int request = 0, Res<List<String>>? result}) {
    final index = _chapters.ids.toList().indexOf(chapter) + 1;
    requests[chapter]![request].complete(result ?? Res(_images(index)));
  }

  void completeAll() {
    for (final chapter in requests.keys) {
      for (final pending in requests[chapter]!) {
        if (!pending.isCompleted) {
          final index = _chapters.ids.toList().indexOf(chapter) + 1;
          pending.complete(Res(_images(index)));
        }
      }
    }
  }
}

class _History extends HistoryManager {
  _History(this.database) : super.create();
  final Database database;
  final recordedPositions = <ReadingPosition>[];
  @override
  Database get imageFavoritesDatabase => database;
  @override
  Future<History> resolveReadingProgressCatalog(
    History fallback,
    ReadingCatalog catalog,
  ) async => fallback;
  @override
  ReadingProgress recordReadingProgress(
    History item, {
    required ReadingPosition position,
    required ReadingNavigationSource source,
    String? sessionRoundId,
    String? commandId,
    ReadingCatalog? catalog,
    ReadingProgress? observedProgress,
    void Function(String commandId, ReadingProgress progress)?
    onLocalProgressRecorded,
  }) {
    recordedPositions.add(position);
    return ReadingProgress.seed(position, catalog: catalog);
  }

  @override
  Future<void> addReadDuration(History history, Duration duration) async {}
  @override
  Future<void> flushReadingProgress({String? id, ComicType? type}) async {}
}

class _Favorites extends ChangeNotifier implements LocalFavoritesManager {
  @override
  void onRead(String id, ComicType type) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Sync extends Fake implements DataSync {
  @override
  void onDataChanged() {}
}
