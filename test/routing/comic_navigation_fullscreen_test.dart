import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:venera_plus/components/navigation_bar.dart';
import 'package:venera_plus/components/window_frame.dart';
import 'package:venera_plus/features/comic_details/comic_details.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/features/reader/reader_page.dart';
import 'package:venera_plus/features/reader/scaffold.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/routing/comic_navigation.dart';

import '../widget_test_io.dart';

const _size = Size(674, 896);
const _comic = Comic(
  'Shelf book',
  '',
  'book',
  null,
  null,
  '',
  'fullscreen-entry',
  null,
  null,
);

class _Favorites extends ChangeNotifier implements LocalFavoritesManager {
  @override
  bool hasNewUpdate(String id, ComicType type, [String? folder]) => false;
  @override
  bool isExist(String id, ComicType type) => false;
  @override
  ComicUpdateState getUpdateState(String id, ComicType type) =>
      const ComicUpdateState.empty();
  @override
  void onRead(String id, ComicType type) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

ComicSource _source(LoadComicFunc details, LoadComicPagesFunc pages) =>
    ComicSource(
      'Fixture',
      _comic.sourceKey,
      null,
      null,
      null,
      null,
      const [],
      null,
      null,
      details,
      null,
      pages,
      null,
      null,
      '',
      '',
      '1',
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      false,
      false,
      null,
      null,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late Map<String, dynamic> previousSettings;
  late HistoryManager? previousHistory;
  late LocalFavoritesManager? previousFavorites;
  late GlobalKey<NavigatorState>? previousMainNavigator;
  late HistoryManager histories;
  late _Favorites favorites;
  late LoadComicFunc loadDetails;
  late ComicDetails details;
  late File image;
  late Rect rootRect;
  var infoCalls = 0;
  var pageCalls = 0;

  setUp(() async {
    directory = Directory.systemTemp.createTempSync('fullscreen-entry-');
    App.dataPath = App.cachePath = directory.path;
    previousSettings = jsonDecode(jsonEncode(appdata.toJson()['settings']));
    previousHistory = HistoryManager.cache;
    previousFavorites = LocalFavoritesManager.cache;
    previousMainNavigator = App.mainNavigatorKey;
    appdata.settings['directOpenComic'] = true;
    appdata.settings['language'] = 'en-US';
    appdata.settings['readerMode'] = 'galleryLeftToRight';
    appdata.settings['autoReaderMode'] = false;
    appdata.settings['readerScreenPicNumberForPortrait'] = 1;
    appdata.settings['comicSpecificSettings'] = <String, dynamic>{};
    appdata.settings['deviceSpecificSettings'] = <String, dynamic>{};
    appdata.settings['enableTurnPageByVolumeKey'] = false;
    appdata.settings['enableClockAndBatteryInfoInReader'] = false;
    appdata.settings['showPageNumberInReader'] = false;
    appdata.settings['showChapterComments'] = false;
    appdata.settings['showChapterCommentsAtEnd'] = false;
    appdata.settings['enableCustomImageProcessing'] = false;
    appdata.settings['historyRetentionDays'] = 0;
    HistoryManager.cache = null;
    histories = HistoryManager();
    await histories.init();
    favorites = _Favorites();
    LocalFavoritesManager.cache = favorites;
    LocalManager.resetForTesting();
    LocalManager.debugSkipComicSourceInit = true;
    File('${directory.path}/local_path').writeAsStringSync(directory.path);
    await LocalManager().init();
    image = File('${directory.path}/page.png')
      ..writeAsBytesSync(img.encodePng(img.Image(width: 100, height: 150)));
    details = ComicDetails.fromJson({
      'comicId': _comic.id,
      'sourceKey': _comic.sourceKey,
      'title': _comic.title,
      'cover': '',
      'tags': <String, dynamic>{},
      'maxPage': 1,
    });
    infoCalls = pageCalls = 0;
    loadDetails = (_) async => const Res.error('offline');
    ComicSourceManager().add(
      _source(
        (id) {
          infoCalls++;
          return loadDetails(id);
        },
        (_, _) async {
          pageCalls++;
          return Res(['file://${image.path}']);
        },
      ),
    );
    configureComicWidgets(
      openEntry: (context, comic, heroID) =>
          unawaited(openComicFromEntry(context, comic, heroID: heroID)),
      openDetails: (context, comic, heroID) =>
          unawaited(openComic(context, comic, read: false, heroID: heroID)),
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter_memory_info'),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (_) async => false,
    );
  });

  tearDown(() async {
    configureComicWidgets();
    ComicSourceManager().remove(_comic.sourceKey);
    await histories.flushReadingProgress();
    histories.close();
    HistoryManager.cache = previousHistory;
    LocalFavoritesManager.cache = previousFavorites;
    favorites.dispose();
    LocalManager.resetForTesting();
    await CacheManager.resetForTesting();
    App.mainNavigatorKey = previousMainNavigator;
    appdata.settings.replaceAll(previousSettings);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter_memory_info'),
      null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      null,
    );
    directory.deleteSync(recursive: true);
  });

  Future<(GlobalKey<NavigatorState>, NaviObserver)> mount(
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = _size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final nested = GlobalKey<NavigatorState>();
    final observer = NaviObserver();
    App.mainNavigatorKey = nested;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        builder: (_, child) => WindowFrame(child!),
        home: NaviPane(
          paneItems: [
            PaneItemEntry(
              label: 'Shelf',
              icon: Icons.home,
              activeIcon: Icons.home,
            ),
          ],
          paneActions: const [],
          observer: observer,
          navigatorKey: nested,
          pageBuilder: (_) => const Scaffold(
            body: Center(
              child: SizedBox(
                width: 260,
                height: 300,
                child: ComicTile(comic: _comic),
              ),
            ),
          ),
        ),
      ),
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      await runWidgetIo(tester, histories.flushReadingProgress);
    });
    await tester.pumpAndSettle();
    // Linux 窗框会占用边缘空间，以根导航区为准，书架还需扣除折叠侧栏。
    rootRect = tester.getRect(find.byKey(App.rootNavigatorKey));
    const foldedRailWidth = 72.0;
    expect(
      tester.getSize(find.byKey(nested)).width,
      rootRect.width - foldedRailWidth,
    );
    expect(find.byIcon(Icons.home).hitTestable(), findsOneWidget);
    return (nested, observer);
  }

  void expectFullscreen(WidgetTester tester, Finder page) {
    expect(tester.getRect(page), rootRect);
    expect(find.byIcon(Icons.home).hitTestable(), findsNothing);
  }

  Future<void> returnToShelf(
    WidgetTester tester,
    GlobalKey<NavigatorState> nested,
    NaviObserver observer,
  ) async {
    // 退出阅读器会取消图片监听，先等原生读图完成，避免 Windows 仍占用临时文件。
    if (find.byType(Reader).evaluate().isNotEmpty) {
      await _waitFor(
        tester,
        () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
      );
    }
    await App.rootNavigatorKey.currentState!.maybePop();
    await tester.pumpAndSettle();
    await runWidgetIo(tester, histories.flushReadingProgress);
    expect(App.rootNavigatorKey.currentState!.canPop(), isFalse);
    expect(nested.currentState!.canPop(), isFalse);
    expect(observer.routes, hasLength(1));
    expect(find.byIcon(Icons.home).hitTestable(), findsOneWidget);
    expect(find.text(_comic.title).hitTestable(), findsOneWidget);
  }

  testWidgets(
    'remote direct entry covers the navigation rail while loading and reading',
    (tester) async {
      final metadata = Completer<Res<ComicDetails>>();
      loadDetails = (_) => metadata.future;
      final (nested, observer) = await mount(tester);
      await tester.tap(find.text(_comic.title));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expectFullscreen(tester, find.byType(ReaderWithLoading));
      expect(observer.routes, hasLength(1));
      expect(App.rootNavigatorKey.currentState!.canPop(), isTrue);
      metadata.complete(Res(details));
      await _waitFor(
        tester,
        () =>
            find.byType(Reader).evaluate().isNotEmpty &&
            tester.state<ReaderState>(find.byType(Reader)).images?.isNotEmpty ==
                true,
      );
      expectFullscreen(tester, find.byType(Reader));
      expect(tester.getSize(find.byType(ReaderScaffold)).width, rootRect.width);
      expect(pageCalls, 1);
      await returnToShelf(tester, nested, observer);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'complete local direct entry reads full width without source requests',
    (tester) async {
      final output = Directory('${directory.path}/local-book')..createSync();
      image.copySync('${output.path}/0.png');
      await LocalManager().add(
        LocalComic(
          id: _comic.id,
          title: _comic.title,
          subtitle: '',
          tags: const [],
          directory: 'local-book',
          chapters: null,
          cover: '',
          comicType: ComicType.fromKey(_comic.sourceKey),
          downloadedChapters: const [],
          createdAt: DateTime(2026),
        ),
      );
      final (nested, observer) = await mount(tester);
      await tester.tap(find.text(_comic.title));
      await _waitFor(
        tester,
        () =>
            find.byType(Reader).evaluate().isNotEmpty &&
            tester.state<ReaderState>(find.byType(Reader)).images?.isNotEmpty ==
                true,
      );
      await tester.pump(const Duration(milliseconds: 350));
      expectFullscreen(tester, find.byType(Reader));
      expect(infoCalls, 0);
      expect(pageCalls, 0);
      expect(observer.routes, hasLength(1));
      await returnToShelf(tester, nested, observer);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'failed root reader replaces itself with details and returns to its shelf',
    (tester) async {
      final (nested, observer) = await mount(tester);
      await tester.tap(find.text(_comic.title));
      await _waitFor(tester, () => find.text('Details').evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 350));
      expectFullscreen(tester, find.byType(ReaderWithLoading));
      await tester.tap(find.text('Details'));
      await _waitFor(
        tester,
        () =>
            find.byType(ComicPage).evaluate().isNotEmpty &&
            find.text('Retry').evaluate().isNotEmpty,
      );
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(ReaderWithLoading), findsNothing);
      expectFullscreen(tester, find.byType(ComicPage));
      expect(observer.routes, hasLength(1));
      await returnToShelf(tester, nested, observer);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'explicit details stay in the nested navigator and back restores the shelf',
    (tester) async {
      final (nested, observer) = await mount(tester);
      final context = tester.element(find.byType(ComicTile));
      unawaited(openComic(context, _comic, read: false));
      await _waitFor(
        tester,
        () =>
            find.byType(ComicPage).evaluate().isNotEmpty &&
            find.text('Retry').evaluate().isNotEmpty,
      );
      await tester.pump(const Duration(milliseconds: 350));
      expect(
        tester.getSize(find.byType(ComicPage)).width,
        tester.getSize(find.byKey(nested)).width,
      );
      expect(find.byIcon(Icons.home).hitTestable(), findsOneWidget);
      expect(App.rootNavigatorKey.currentState!.canPop(), isFalse);
      expect(observer.routes, hasLength(2));
      await returnToShelf(tester, nested, observer);
      expect(tester.takeException(), isNull);
    },
  );
}

Future<void> _waitFor(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 200; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    if (ready()) return;
  }
  fail('Reader navigation did not become ready');
}
