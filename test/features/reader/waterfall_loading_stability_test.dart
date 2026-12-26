import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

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

    Future<_ReaderState> openReader(WidgetTester tester) async {
      tester.view.physicalSize = _viewportSize;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final key = GlobalKey<_ReaderState>();
      await tester.pumpWidget(MaterialApp(home: _Reader(key: key)));
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        source.completeAll();
        await tester.pump(const Duration(seconds: 1));
      });
      final reader = key.currentState!;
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
  _Reader({super.key, this.loadSavedPosition = false})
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

  @override
  ReaderState createState() => _ReaderState();
}

class _ReaderState extends ReaderState {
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
