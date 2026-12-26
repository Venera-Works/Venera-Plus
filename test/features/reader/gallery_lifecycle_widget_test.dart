import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:photo_view/photo_view.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/reader/auto_reading.dart';
import 'package:venera_plus/features/reader/enhancement_panel.dart';
import 'package:venera_plus/features/reader/gallery_page_plan.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/cache.dart';
import 'package:venera_plus/foundation/image_enhancement/scheduler.dart';
import '../../widget_test_io.dart';
import 'package:venera_plus/features/reader/comic_image.dart';
import 'package:venera_plus/features/reader/images.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/features/reader/reader_page.dart';
import 'package:venera_plus/features/reader/scaffold.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/res.dart';

import '../../support/sqlite.dart';

Future<void> _waitFor(WidgetTester tester, bool Function() ready) async {
  final clock = Stopwatch()..start();
  while (!ready() && clock.elapsed < const Duration(seconds: 10)) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  expect(
    ready(),
    isTrue,
    reason: 'Gallery state did not settle within 10 seconds.',
  );
  await tester.pumpAndSettle();
}

Completer<void> _watchDisposal(PhotoViewControllerBase controller) {
  final disposed = Completer<void>();
  final subscription = controller.outputStateStream.listen(
    (_) {},
    onDone: disposed.complete,
  );
  addTearDown(subscription.cancel);
  return disposed;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('Production reader navigation and lifecycle', () {
    late Directory directory;
    late Database database;
    late Map<String, dynamic> previousSettings;
    late HistoryManager? previousHistory;
    late LocalFavoritesManager? previousFavorites;
    late DataSync? previousSync;
    late List<String> images;

    setUp(() {
      previousSettings = jsonDecode(jsonEncode(appdata.toJson()['settings']));
      previousHistory = HistoryManager.cache;
      previousFavorites = LocalFavoritesManager.cache;
      previousSync = DataSync.instance;
      directory = Directory.systemTemp.createTempSync('gallery-widget-');
      App.cachePath = directory.path;
      database = sqlite3.openInMemory();
      HistoryManager.cache = _History(database);
      ImageFavoriteManager().init();
      LocalFavoritesManager.cache = _Favorites();
      DataSync.instance = _Sync();
      ComicSourceManager().add(_Source());
      final settings = <String, dynamic>{
        'comicSpecificSettings': <String, dynamic>{},
        'deviceSpecificSettings': <String, dynamic>{},
        'autoReaderMode': false,
        'readerMode': 'galleryLeftToRight',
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
        'eInkMode': false,
        'preloadImageCount': 1,
        'language': 'en-US',
      };
      settings.forEach((key, value) => appdata.settings[key] = value);
      images = [];
      for (var i = 1; i <= 5; i++) {
        final file = File('${directory.path}/$i.png');
        file.writeAsBytesSync(
          image.encodePng(image.Image(width: i == 5 ? 200 : 100, height: 150)),
        );
        images.add('file://${file.path}');
      }
    });

    tearDown(() async {
      await ReadingSessionTracker.finishAll();
      ComicSourceManager().remove('local');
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
      final key = GlobalKey<_ReaderState>();
      await tester.pumpWidget(
        MaterialApp(
          home: _Reader(key: key, images: images),
        ),
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      });
      final reader = key.currentState!;
      reader.onReaderContentReady();
      await _waitFor(
        tester,
        () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
      );
      return reader;
    }

    Future<void> openPanel(WidgetTester tester) async {
      tester.state<_ScaffoldState>(find.byType(_Scaffold)).openOrClose();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Compare page enhancements'));
      await tester.pumpAndSettle();
      expect(find.byType(EnhancementPanel), findsOneWidget);
    }

    for (final direction in [
      ReaderMode.galleryLeftToRight,
      ReaderMode.galleryRightToLeft,
    ]) {
      testWidgets('half-page selection and viewport changes $direction', (
        tester,
      ) async {
        appdata.settings['srEnabled'] = true;
        appdata.settings['readerMode'] = direction.key;
        appdata.settings['splitDualPage'] = true;
        images[0] = images[4];
        final reader = await openReader(tester);
        await openPanel(tester);
        final gallery = reader.imageViewController as GalleryModeState;
        await _waitFor(
          tester,
          () => reader.visibleEnhancements.keys.any(
            (slot) => slot.part != GalleryImagePart.full,
          ),
        );
        final position = gallery.controller.position;
        gallery.controller.jumpTo(position.viewportDimension * 1.45);
        await tester.pump();
        await tester.pump();
        final halves = reader.visibleEnhancements.keys
            .where((s) => s.page == 1)
            .toList();
        expect(
          halves.map((s) => s.part),
          containsAll([GalleryImagePart.left, GalleryImagePart.right]),
        );
        for (final half in halves) {
          final label = find.text(enhancementPageLabel(half));
          expect(label, findsOneWidget);
          final panel = tester.getRect(find.byType(EnhancementPanel));
          final button = tester.getRect(find.byKey(ValueKey(half)));
          expect(button.left, greaterThanOrEqualTo(panel.left));
          expect(button.right, lessThanOrEqualTo(panel.right));
          expect(label.hitTestable(), findsOneWidget);
          await tester.tap(label);
          await tester.pump();
          expect(tester.widget<Text>(label).style?.fontWeight, FontWeight.bold);
          final other = halves.singleWhere((slot) => slot != half);
          expect(
            tester
                .widget<Text>(find.text(enhancementPageLabel(other)))
                .style
                ?.fontWeight,
            FontWeight.normal,
          );
        }
        final zoom =
            reader.visibleEnhancements.values.first.widget.zoomController!;
        zoom.scale = 2;
        zoom.position = const Offset(25, 0);
        await tester.pump();
        await tester.pump();
        // Zoom may leave both halves visible. Check the resulting viewport,
        // then request another refresh without changing any page.
        final visible = {
          for (final state in reader.enhancementPages)
            if (reader.eligibleForEnhancement(state) && state.visibleInReader)
              state.slot!,
        };
        expect(visible, isNotEmpty);
        expect(reader.visibleEnhancements.keys, unorderedEquals(visible));
        final revision = reader.enhancementPageChanges.value;
        reader.refreshEnhancementPages();
        await tester.pump();
        expect(reader.enhancementPageChanges.value, revision);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets(
      'open panel survives changed decode target and external settings invalidate late results',
      (tester) async {
        appdata.settings['srEnabled'] = true;
        final reader = await openReader(tester);
        await openPanel(tester);
        await _waitFor(tester, () => reader.visibleEnhancements.isNotEmpty);
        final scheduler = ImageEnhancementScheduler(
          cache: ImageEnhancementCache(
            directory.createTempSync('sr-'),
            limitBytes: () => 1 << 20,
          ),
        );
        for (final change in [
          'resize',
          'srPreset',
          'srEngine',
          'srRealcuganModels',
          'srEnabled',
        ]) {
          await _waitFor(tester, () => reader.visibleEnhancements.isNotEmpty);
          final state = reader.visibleEnhancements.values.first;
          final backend = _DelayedEnhancer();
          late Future<void> pending;
          await runWidgetIo(tester, () async {
            pending = state.enhance(
              EnhancementMode.crisp,
              ComicPreset.mangaLine,
              scheduler,
              backend: backend,
            );
            await backend.started.future;
          });
          try {
            if (change == 'resize') {
              tester.view.physicalSize = const Size(630, 550);
              addTearDown(tester.view.resetPhysicalSize);
            } else if (change == 'srEnabled') {
              appdata.applySyncSetting(change, false);
            } else if (change == 'srPreset') {
              appdata.applySyncSetting(change, 'legacyScan');
            } else {
              appdata.settings[change] = change == 'srEngine'
                  ? 'realcugan'
                  : 'changed';
            }
            await tester.pump();
            await tester.pump();
            expect(tester.takeException(), isNull);
          } finally {
            backend.release.complete();
          }
          await runWidgetIo(tester, () => pending);
          await tester.pump();
          if (state.mounted) {
            expect(state.enhancementStatus.value.mode, EnhancementMode.off);
          }
        }
        expect(find.byType(EnhancementPanel), findsNothing);
        expect(reader.enhancementTextures.bytes, 0);
        expect(reader.enhancementSources.bytes, 0);
      },
    );

    for (final mode in [
      ReaderMode.galleryLeftToRight,
      ReaderMode.galleryRightToLeft,
      ReaderMode.continuousTopToBottom,
      ReaderMode.waterfallTopToBottom,
      ReaderMode.continuousLeftToRight,
      ReaderMode.continuousRightToLeft,
    ]) {
      testWidgets('Space 和 Shift+Space 向前和向后翻页 $mode', (tester) async {
        appdata.settings['readerMode'] = mode.key;
        final reader = await openReader(tester);
        final view = reader.imageViewController;
        if (view is ContinuousModeState) {
          // 横向翻页按图片实际宽度定位，等首屏占位图完成解码。
          await _waitFor(
            tester,
            () => view.autoReadingImages.state == AutoReadingImageState.ready,
          );
        }
        final position = view is ContinuousModeState && mode.isTopToBottom
            ? view.scrollController.position
            : null;
        final start = position?.pixels;
        expect(reader.focusNode.hasPrimaryFocus, isTrue);
        expect(await tester.sendKeyDownEvent(LogicalKeyboardKey.space), isTrue);
        await tester.pumpAndSettle();
        if (position != null) {
          expect(
            position.pixels - start!,
            closeTo(position.viewportDimension * .9, .1),
          );
        } else {
          expect(reader.page, 2);
        }
        final page = reader.page;
        final pixels = position?.pixels;
        await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(reader.page, page);
        expect(position?.pixels, pixels);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(reader.page, 1);
        if (position != null) expect(position.pixels, closeTo(start!, .1));
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('横向空格翻页等待布局时退出，不再更新已销毁的阅读器', (tester) async {
      appdata.settings['readerMode'] = 'continuousLeftToRight';
      final reader = await openReader(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      expect(reader.isPageAnimating, isTrue);
      expect(reader.pendingNavigationPage, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(reader.mounted, isFalse);
      expect(reader.isPageAnimating, isFalse);
      expect(reader.pendingNavigationSource, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('横向翻页等待期间控制器失效只取消原命令，重连后可继续翻页', (tester) async {
      appdata.settings['readerMode'] = 'continuousRightToLeft';
      final reader = await openReader(tester);
      final view = reader.imageViewController as ContinuousModeState;
      await _waitFor(
        tester,
        () => view.autoReadingImages.state == AutoReadingImageState.ready,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      expect(reader.pendingNavigationPage, 2);
      reader.onReaderContentLoading();
      await tester.pumpAndSettle();
      expect(reader.mounted, isTrue);
      expect(reader.isPageAnimating, isFalse);
      expect(reader.pendingNavigationSource, isNull);
      expect(reader.page, 1);
      reader.imageViewController = view;
      reader.onReaderContentReady();

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      final newer = reader.beginNavigationCommand(
        ReadingNavigationSource.userSeek,
        chapter: 1,
        page: 3,
      );
      await tester.pumpAndSettle();
      expect(reader.page, 1);
      expect(reader.isPageAnimating, isFalse);
      expect(reader.pendingNavigationPage, 3);
      expect(reader.pendingNavigationCommandId, newer);
      reader.cancelNavigationCommand(newer);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(reader.page, 2);
      expect(reader.pendingNavigationSource, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('上下工具栏收起后交还焦点，隐藏按钮无法响应空格', (tester) async {
      final reader = await openReader(tester);
      final scaffold = tester.state<_ScaffoldState>(find.byType(_Scaffold));
      for (final icon in [Icons.play_circle_outline, Icons.favorite_border]) {
        scaffold.openOrClose();
        await tester.pumpAndSettle();
        final button = Focus.of(tester.element(find.byIcon(icon)));
        button.requestFocus();
        await tester.pumpAndSettle();
        expect(button.hasPrimaryFocus, isTrue);
        final before = reader.page;
        scaffold.openOrClose();
        await tester.pumpAndSettle();
        expect(reader.focusNode.hasPrimaryFocus, isTrue);
        expect(button.canRequestFocus, isFalse);
        button.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(reader.page, before + 1);
        expect(reader.autoReading.isActive, isFalse);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('修饰键、输入框、工具栏和覆盖阅读器的对话框保留空格', (tester) async {
      final reader = await openReader(tester);
      for (final modifier in [
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.altLeft,
        LogicalKeyboardKey.metaLeft,
      ]) {
        await tester.sendKeyDownEvent(modifier);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.sendKeyUpEvent(modifier);
        await tester.pumpAndSettle();
        expect(reader.page, 1);
      }
      const down = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.space,
        logicalKey: LogicalKeyboardKey.space,
        timeStamp: Duration.zero,
      );
      final scaffold = tester.state<_ScaffoldState>(find.byType(_Scaffold));
      scaffold.openOrClose();
      await tester.pumpAndSettle();
      expect(reader.onKeyEvent(reader.focusNode, down), KeyEventResult.ignored);
      scaffold.openOrClose();
      await tester.pumpAndSettle();

      final entry = OverlayEntry(
        builder: (_) => const Material(child: TextField(autofocus: true)),
      );
      final overlay = Overlay.of(tester.element(find.byType(_Scaffold)));
      overlay.insert(entry);
      await tester.pumpAndSettle();
      await tester.showKeyboard(find.byType(TextField));
      await tester.pumpAndSettle();
      final inputFocus = tester
          .widget<EditableText>(find.byType(EditableText))
          .focusNode;
      expect(inputFocus.hasPrimaryFocus, isTrue);
      scaffold.openOrClose();
      await tester.pumpAndSettle();
      scaffold.openOrClose();
      await tester.pumpAndSettle();
      expect(inputFocus.hasPrimaryFocus, isTrue);
      expect(reader.focusNode.hasFocus, isTrue);
      expect(reader.focusNode.hasPrimaryFocus, isFalse);
      expect(reader.onKeyEvent(reader.focusNode, down), KeyEventResult.ignored);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(reader.page, 1);
      entry.remove();
      entry.dispose();
      reader.focusNode.requestFocus();
      await tester.pumpAndSettle();

      unawaited(
        showDialog<void>(
          context: reader.context,
          requestFocus: false,
          builder: (_) => const AlertDialog(content: Text('Menu')),
        ),
      );
      await tester.pumpAndSettle();
      expect(reader.focusNode.hasPrimaryFocus, isTrue);
      expect(reader.onKeyEvent(reader.focusNode, down), KeyEventResult.ignored);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(reader.page, 1);
      Navigator.of(reader.context).pop();
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space), isTrue);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(reader.page, 3);
    });

    for (final keyboard in [false, true]) {
      testWidgets(
        'rapid ${keyboard ? 'keyboard' : 'volume'} input accumulates and reverses during animation',
        (tester) async {
          final reader = await openReader(tester);
          final gallery = reader.imageViewController as GalleryModeState;
          void next() {
            if (keyboard) {
              gallery.handleKeyEvent(
                const KeyDownEvent(
                  physicalKey: PhysicalKeyboardKey.arrowRight,
                  logicalKey: LogicalKeyboardKey.arrowRight,
                  timeStamp: Duration.zero,
                ),
              );
            } else {
              reader.onDown();
            }
          }

          void previous() {
            if (keyboard) {
              gallery.handleKeyEvent(
                const KeyDownEvent(
                  physicalKey: PhysicalKeyboardKey.arrowLeft,
                  logicalKey: LogicalKeyboardKey.arrowLeft,
                  timeStamp: Duration.zero,
                ),
              );
            } else {
              reader.onUp();
            }
          }

          reader.navigationEvents.clear();
          next();
          next();
          expect(reader.pendingNavigationPage, 3);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(gallery.controller.page, inExclusiveRange(2.5, 3));
          next();
          expect(reader.pendingNavigationPage, 4);
          previous();
          expect(reader.pendingNavigationPage, 3);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 20));
          expect(reader.isPageAnimating, isTrue);
          await tester.pumpAndSettle();
          await _waitFor(
            tester,
            () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
          );
          expect(gallery.controller.page, 3);
          expect(reader.page, 3);
          expect(reader.isPageAnimating, isFalse);
          expect(reader.pendingNavigationSource, isNull);
          final committed = reader.navigationEvents
              .where((event) => event.recordProgress && event.commandId != null)
              .toList();
          expect(committed, isNotEmpty);
          expect(committed.every((event) => event.page == 3), isTrue);
          expect(committed.last.source, ReadingNavigationSource.userBackward);
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets('reversing before the first frame completes the command', (
      tester,
    ) async {
      final reader = await openReader(tester);
      reader.onDown();
      reader.onUp();
      await tester.pumpAndSettle();
      expect(reader.page, 1);
      expect(reader.isPageAnimating, isFalse);
      expect(reader.pendingNavigationSource, isNull);
      expect(reader.navigationEvents.last.page, 1);
      expect(
        reader.navigationEvents.last.source,
        ReadingNavigationSource.userBackward,
      );
      expect(reader.navigationEvents.last.commandId, isNotNull);
    });

    testWidgets('seeks and volume input replace unfinished destinations', (
      tester,
    ) async {
      final reader = await openReader(tester);
      final gallery = reader.imageViewController as GalleryModeState;
      reader.toPage(5);
      reader.onUp();
      await tester.pumpAndSettle();
      expect(gallery.controller.page, 4);
      expect(reader.page, 4);
      expect(reader.isPageAnimating, isFalse);
      expect(reader.pendingNavigationSource, isNull);

      reader.onDown();
      reader.toPage(2, animated: false);
      await tester.pumpAndSettle();
      expect(gallery.controller.page, 2);
      expect(reader.page, 2);
      expect(reader.isPageAnimating, isFalse);
      reader.onDown();
      reader.onDown();
      await tester.pumpAndSettle();
      expect(gallery.controller.page, 4);
      expect(reader.page, 4);
      expect(reader.pendingNavigationSource, isNull);
      await _waitFor(
        tester,
        () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'rapid input preserves split halves and the comments boundary',
      (tester) async {
        appdata.settings['splitDualPage'] = true;
        appdata.settings['showChapterComments'] = true;
        appdata.settings['showChapterCommentsAtEnd'] = true;
        final reader = await openReader(tester);
        final gallery = reader.imageViewController as GalleryModeState;
        reader.toPage(5, animated: false);
        await _waitFor(tester, () => gallery.totalVisualImagePages == 6);
        expect(gallery.controller.page, 5);
        reader.onDown();
        reader.onDown();
        reader.onDown();
        await tester.pumpAndSettle();
        expect(gallery.controller.page, 7);
        expect(reader.isOnChapterCommentsPage, isTrue);
        expect(reader.chapter, 1);
        expect(reader.pendingNavigationSource, isNull);
        reader.onUp();
        reader.onUp();
        await tester.pumpAndSettle();
        expect(gallery.controller.page, 5);
        expect(reader.page, 5);
        expect(reader.isOnChapterCommentsPage, isFalse);
        reader.toPage(1, animated: false);
        expect(reader.toPrevPage(), isFalse);
        expect(reader.chapter, 1);
        await _waitFor(
          tester,
          () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('waterfall scrolling only notifies changed reader locations', (
      tester,
    ) async {
      appdata.settings['readerMode'] = 'waterfallTopToBottom';
      final reader = await openReader(tester);
      final flow = reader.imageViewController as ContinuousModeState;
      final scaffold = tester.state<_ScaffoldState>(find.byType(_Scaffold));
      expect(reader.page, 1);
      scaffold.fullUpdates = 0;
      scaffold.pageUpdates = 0;

      flow.scrollController.jumpTo(40);
      await tester.pumpAndSettle();
      expect(reader.page, 1);
      expect(scaffold.fullUpdates, 0);
      expect(scaffold.pageUpdates, 0);

      flow.itemScrollController.jumpTo(index: 2);
      await tester.pumpAndSettle();
      expect(reader.page, 2);
      expect(scaffold.fullUpdates, 0);
      expect(scaffold.pageUpdates, greaterThan(0));

      flow.scrollController.jumpTo(
        flow.scrollController.position.maxScrollExtent,
      );
      await tester.pumpAndSettle();
      expect(reader.page, 5);
      scaffold.fullUpdates = 0;
      scaffold.pageUpdates = 0;
      reader.beginNavigationCommand(
        ReadingNavigationSource.userSeek,
        chapter: reader.chapter,
        page: 5,
      );
      flow.onPositionChanged();
      await tester.pump();
      expect(reader.pendingNavigationSource, isNull);
      expect(scaffold.fullUpdates, 0);
      expect(scaffold.pageUpdates, 1);
      await _waitFor(
        tester,
        () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('瀑布流在惯性滚动中退出后解绑控制器', (tester) async {
      appdata.settings['readerMode'] = 'waterfallTopToBottom';
      final reader = await openReader(tester);
      final flow = reader.imageViewController as ContinuousModeState;
      final position = flow.scrollController.position;
      final center = tester.getCenter(find.byType(ContinuousMode));
      await tester.flingFrom(center, const Offset(0, -160), 1600);
      final releasedAt = position.pixels;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(position.isScrollingNotifier.value, isTrue);
      expect(position.pixels, greaterThan(releasedAt));

      await tester.pumpWidget(const SizedBox.shrink());
      expect(flow.mounted, isFalse);
      expect(reader.imageViewController, isNull);
      expect(flow.itemScrollController.isAttached, isFalse);
      expect(flow.scrollController.hasClients, isFalse);
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'turning pages prunes controllers and reader exit disposes the retained controller',
      (tester) async {
        final reader = await openReader(tester);
        final gallery = reader.imageViewController as GalleryModeState;
        final first = tester
            .widget<PhotoView>(find.byType(PhotoView))
            .controller!;
        final firstDisposed = _watchDisposal(first);
        gallery.controller.jumpToPage(2);
        await _waitFor(
          tester,
          () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
        );
        final second = tester
            .widget<PhotoView>(find.byType(PhotoView))
            .controller!;
        final secondDisposed = _watchDisposal(second);
        expect(firstDisposed.isCompleted, isFalse);

        gallery.controller.jumpToPage(3);
        await _waitFor(tester, () => firstDisposed.isCompleted);
        await _waitFor(
          tester,
          () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
        );
        expect(secondDisposed.isCompleted, isFalse);
        gallery.controller.jumpToPage(2);
        await _waitFor(
          tester,
          () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
        );
        expect(
          tester.widget<PhotoView>(find.byType(PhotoView)).controller,
          same(second),
        );
        expect(reader.page, 2);

        await tester.pumpWidget(const SizedBox.shrink());
        await _waitFor(tester, () => secondDisposed.isCompleted);
        expect(reader.imageViewController, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'the actual comments page follows both halves of the final wide image',
      (tester) async {
        appdata.settings['splitDualPage'] = true;
        appdata.settings['showChapterComments'] = true;
        appdata.settings['showChapterCommentsAtEnd'] = true;
        final reader = await openReader(tester);
        final gallery = reader.imageViewController as GalleryModeState;
        gallery.controller.jumpToPage(5);
        await _waitFor(tester, () => gallery.totalVisualImagePages == 6);
        expect(gallery.totalVisualPages, 7);
        expect(gallery.isChapterCommentsPage(6), isFalse);
        expect(gallery.isChapterCommentsPage(7), isTrue);
        expect(gallery.isChapterCommentsPage(8), isFalse);
        gallery.controller.jumpToPage(7);
        await tester.pumpAndSettle();
        expect(find.byType(EmbeddedChapterCommentsPage), findsOneWidget);
        expect(reader.isOnChapterCommentsPage, isTrue);
        final comment = find.descendant(
          of: find.byType(EmbeddedChapterCommentsPage),
          matching: find.byType(TextField),
        );
        await tester.showKeyboard(comment);
        await tester.pumpAndSettle();
        final input = tester.widget<TextField>(comment).focusNode!;
        expect(input.hasPrimaryFocus, isTrue);
        final scaffold = tester.state<_ScaffoldState>(find.byType(_Scaffold));
        scaffold.openOrClose();
        await tester.pumpAndSettle();
        scaffold.openOrClose();
        await tester.pumpAndSettle();
        expect(input.hasPrimaryFocus, isTrue);
        reader.focusNode.requestFocus();
        await tester.pumpAndSettle();
        expect(reader.focusNode.hasPrimaryFocus, isTrue);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(reader.isOnChapterCommentsPage, isTrue);
        expect(tester.takeException(), isNull);
      },
    );
  }, skip: !isSqliteAvailable());
}

class _Reader extends Reader {
  _Reader({super.key, required this.images})
    : super(
        type: ComicType.local,
        cid: 'gallery-book',
        name: 'Gallery book',
        chapters: const ComicChapters({'one': 'One'}),
        initialPage: 1,
        history: History.fromMap({
          'id': 'gallery-book',
          'type': 0,
          'time': 1000,
          'title': 'Gallery book',
          'ep': 1,
          'page': 1,
        }),
        author: '',
        tags: const [],
      );
  final List<String> images;
  @override
  ReaderState createState() => _ReaderState();
}

class _ReaderState extends ReaderState {
  final navigationEvents =
      <
        ({
          int page,
          ReadingNavigationSource source,
          String? commandId,
          bool recordProgress,
        })
      >[];

  @override
  void initState() {
    super.initState();
    images = (widget as _Reader).images;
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
    navigationEvents.add((
      page: page,
      source: source,
      commandId: commandId,
      recordProgress: recordProgress,
    ));
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: focusNode,
    autofocus: true,
    onKeyEvent: onKeyEvent,
    child: Overlay.wrap(
      child: _Scaffold(
        child: mode.isGallery
            ? const GalleryMode()
            : ContinuousMode(crossChapter: mode.isWaterfall),
      ),
    ),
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

class _DelayedEnhancer implements ImageEnhancerBackend {
  final started = Completer<void>();
  final release = Completer<void>();
  @override
  String get engine => 'delayed';
  @override
  String get modelId => identityHashCode(this).toString();
  @override
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  ) async {
    started.complete();
    await release.future;
    return source;
  }
}

class _Source extends Fake implements ComicSource {
  @override
  String get key => 'local';
  @override
  get updateReadProgressFunc => null;
  @override
  SendChapterCommentFunc get sendChapterCommentFunc =>
      (_, _, _, _) async => const Res(true);
  @override
  ChapterCommentsLoader get chapterCommentsLoader =>
      (_, _, _, _) async => const Res<List<Comment>>([], subData: 1);
}

class _History extends HistoryManager {
  _History(this.database) : super.create();
  final Database database;
  @override
  Database get imageFavoritesDatabase => database;
  @override
  Future<History> resolveReadingProgressCatalog(
    History fallback,
    ReadingCatalog catalog,
  ) async => fallback;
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
