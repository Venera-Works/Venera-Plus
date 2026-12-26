import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/app_shell/app_shell.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/favorites/local_favorites_page.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/opencc.dart';

import '../../support/sqlite.dart';
import '../../widget_test_io.dart';

FavoriteItem _favorite(String id, {String? title}) => FavoriteItem(
  id: id,
  name: title ?? 'Comic $id',
  coverPath: '',
  author: 'Author',
  type: ComicType.local,
  tags: <String>[],
);

History _history(FavoriteItem comic, int page) => History.fromMap({
  'id': comic.id,
  'type': comic.type.value,
  'time': 0,
  'ep': 1,
  'page': page,
  'max_page': 10,
});

SliverGridComics _grid(WidgetTester tester) =>
    tester.widget<SliverGridComics>(find.byType(SliverGridComics));

void _selectionAction(WidgetTester tester, String text) {
  tester
      .widgetList<MenuButton>(find.byType(MenuButton))
      .expand((menu) => menu.entries)
      .firstWhere((entry) => entry.text == text)
      .onClick();
}

void _select(WidgetTester tester, FavoriteItem comic) {
  _grid(
    tester,
  ).menuBuilder!(comic).firstWhere((entry) => entry.text == 'Select').onClick();
}

class _FilterWrite {
  _FilterWrite() {
    // Start a single real-time deadline before the first UI pump. A timeout
    // ends the wait, but the queue may still be using this fixture's path.
    finished = _save();
    result = finished.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        timedOut = true;
        return AsyncError(
          TestFailure(
            'Filter write did not settle within 10 seconds in ${App.dataPath}',
          ),
          StackTrace.current,
        );
      },
    );
  }

  late final Future<AsyncError?> finished;
  late final Future<AsyncError?> result;
  bool completed = false;
  bool reported = false;
  bool timedOut = false;

  Future<AsyncError?> _save() async {
    try {
      await appdata.writeImplicitData();
      return null;
    } catch (error, stack) {
      if (timedOut) {
        debugPrint('Filter write failed after timeout: $error\n$stack');
      }
      return AsyncError(error, stack);
    } finally {
      completed = true;
    }
  }

  void report(AsyncError? failure) {
    reported = true;
    if (failure != null) {
      Error.throwWithStackTrace(failure.error, failure.stackTrace);
    }
  }
}

_FilterWrite? _pendingFilterWrite;

Future<void> _confirmReadFilter(
  WidgetTester tester, {
  bool settle = false,
}) async {
  await tester.runAsync(() async {
    try {
      await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
    } finally {
      // Confirm discards its implicit write. Queue a barrier in the same real
      // I/O zone, since waitForQueuedDataSaves only tracks saveData.
      _pendingFilterWrite = _FilterWrite();
    }
  });
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
  final write = _pendingFilterWrite!;
  write.report(await tester.runAsync<AsyncError?>(() => write.result));
}

Future<void> _setReadFilter(WidgetTester tester, String filter) async {
  await tester.tap(find.byTooltip('Filter'));
  await tester.pumpAndSettle();
  final select = tester.widget<Select>(find.byType(Select));
  select.onTap!(readFilterList.indexOf(filter));
  await tester.pump();
  await _confirmReadFilter(tester, settle: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, dynamic> previousSettings;
  late Map<String, dynamic> previousImplicitData;
  late LocalFavoritesManager? previousFavorites;
  late HistoryManager? previousHistory;
  late _Favorites favorites;
  late _History history;
  late Directory directory;
  late String previousDataPath;
  var fixtureActive = false;

  setUpAll(OpenCC.init);

  setUp(() {
    if (_pendingFilterWrite != null) {
      throw TestFailure('Previous filter write is still using ${App.dataPath}');
    }
    fixtureActive = true;
    previousSettings = jsonDecode(jsonEncode(appdata.toJson()['settings']));
    previousImplicitData = Map.of(appdata.implicitData);
    previousFavorites = LocalFavoritesManager.cache;
    previousHistory = HistoryManager.cache;
    try {
      previousDataPath = App.dataPath;
    } on Error {
      previousDataPath = Directory.systemTemp.path;
    }
    directory = Directory.systemTemp.createTempSync('favorites-filter-');
    App.dataPath = directory.path;
    favorites = _Favorites();
    history = _History();
    LocalFavoritesManager.cache = favorites;
    HistoryManager.cache = history;
    appdata.implicitData['local_favorites_read_filter'] = 'All';
    appdata.settings['language'] = 'en-US';
    appdata.settings['blockedWords'] = <String>[];
    appdata.settings['blockedWordRules'] = <String, dynamic>{};
    appdata.settings['comicDisplayMode'] = 'brief';
    configureComicWidgets();
  });

  tearDown(() async {
    if (!fixtureActive) return;
    fixtureActive = false;
    final write = _pendingFilterWrite;
    void restorePathAndData() {
      appdata.implicitData = previousImplicitData;
      App.dataPath = previousDataPath;
      _pendingFilterWrite = null;
    }

    try {
      if (write != null && !write.reported) {
        write.report(await write.result);
      }
    } finally {
      LocalFavoritesManager.cache = previousFavorites;
      HistoryManager.cache = previousHistory;
      favorites.dispose();
      history.dispose();
      configureComicWidgets();
      appdata.settings.replaceAll(previousSettings);
      if (write == null || write.completed) {
        restorePathAndData();
        await directory.delete(recursive: true);
      } else {
        // Queued writes resolve App.dataPath when they start. Keep the directory
        // and prevent reuse of the globals until the actual write settles.
        unawaited(write.finished.then((_) => restorePathAndData()));
      }
    }
  });

  Future<void> showFolder(WidgetTester tester, String folder) async {
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: Scaffold(
          body: LocalFavoritesPage(
            folder: folder,
            showFolders: () {},
            onFolderSelected: (_, _) {},
            updateFolderList: () {},
          ),
        ),
      ),
    );
  }

  Future<void> mount(
    WidgetTester tester, [
    String folder = localAllFolderLabel,
  ]) async {
    await showFolder(tester, folder);
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  List<FavoriteItem> largeList(String prefix) => [
    for (var i = 0; i < 1200; i++) _favorite('$prefix$i'),
  ];

  Future<ScrollPosition> scrollDeep(WidgetTester tester) async {
    final position = tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(LocalFavoritesPage),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    position.jumpTo(3200);
    await tester.pumpAndSettle();
    expect(position.pixels, 3200);
    return position;
  }

  // #317：主导航保留书库，书库内使用真实 TabBarView 与收藏夹页面。
  for (final count in [499, 500, 4800]) {
    for (final destination in ['Home', 'Explore', 'Local Comics']) {
      testWidgets('#317 $count 条收藏切到 $destination 后返回', (tester) async {
        final progress = _FailingAsyncHistory()..shouldFail = false;
        HistoryManager.cache = progress;
        final items = List.generate(count, (i) => _favorite('book-$i'));
        favorites.folderItems['A'] = items;
        appdata.implicitData['favoriteFolder'] = {
          'name': 'A',
          'isNetwork': false,
        };
        appdata.implicitData['librarySection'] = 'favorites';
        appdata.implicitData['local_favorites_read_filter'] = 'UnCompleted';
        LocalManager.debugSkipComicSourceInit = true;
        File('${directory.path}/local_path').writeAsStringSync(directory.path);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await runWidgetIo(tester, appdata.writeImplicitData);
          LocalManager.resetForTesting();
          progress.dispose();
        });
        await runWidgetIo(tester, LocalManager().init);
        var selected = 1;
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.rootNavigatorKey,
            home: StatefulBuilder(
              builder: (context, setState) => Scaffold(
                body: Stack(
                  children: [
                    for (final (i, label) in [
                      'Home',
                      'Library',
                      'Explore',
                    ].indexed)
                      Positioned.fill(
                        key: ValueKey('main_dest_$i'),
                        child: KeepAliveView(
                          isActive: selected == i,
                          child: i == 1
                              ? LibraryPage(isActive: selected == 1)
                              : Center(child: Text('$label page')),
                        ),
                      ),
                  ],
                ),
                bottomNavigationBar: NavigationBar(
                  selectedIndex: selected,
                  onDestinationSelected: (index) =>
                      setState(() => selected = index),
                  destinations: const [
                    NavigationDestination(
                      icon: Icon(Icons.home),
                      label: 'Home',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.book),
                      label: 'Library',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.explore),
                      label: 'Explore',
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final page = find.byType(LocalFavoritesPage);
        final grid = find.descendant(
          of: page,
          matching: find.byType(SliverGridComics),
        );
        final pageState = tester.state(page);
        final gridState = tester.state(grid);
        final scrollable = Scrollable.of(tester.element(grid));
        expect(favorites.loads, 1);
        expect(favorites.asyncFolderLoads, count < 500 ? 0 : 1);
        expect(progress.batchCalls, 1);
        expect(_grid(tester).comics, hasLength(count));
        scrollable.position.jumpTo(scrollable.position.maxScrollExtent / 2);
        await tester.pumpAndSettle();
        if (destination == 'Local Comics') {
          // 深滚后书库顶栏会收起，先像用户一样反向滚动使标签栏重新露出。
          await tester.dragFrom(tester.getCenter(page), const Offset(0, 100));
          await tester.pumpAndSettle();
        }
        expect(scrollable.position.pixels, greaterThan(3200));

        // 按实际绘制区域找第一张可见卡，排除预加载行和被顶栏完全遮住的行。
        (String, double) anchor() {
          final cards = find.descendant(
            of: page,
            matching: find.byType(ComicTile),
          );
          for (final element in cards.evaluate()) {
            final card = find.byElementPredicate(
              (candidate) => identical(candidate, element),
            );
            if (card
                .hitTestable(at: const Alignment(0, 0.95))
                .evaluate()
                .isNotEmpty) {
              return (
                (element.widget as ComicTile).comic.id,
                tester.getTopLeft(card).dy,
              );
            }
          }
          throw TestFailure('滚动后没有可见的收藏卡片');
        }

        final before = anchor();
        final offset = scrollable.position.pixels;
        expect(
          items.indexWhere((comic) => comic.id == before.$1),
          inInclusiveRange(count ~/ 3, count * 2 ~/ 3),
        );
        void checkAnchor() {
          expect(tester.state(page), same(pageState));
          expect(tester.state(grid), same(gridState));
          expect(Scrollable.of(tester.element(grid)), same(scrollable));
          expect(scrollable.position.pixels, offset);
          expect(anchor(), before);
        }

        Future<void> switchTo(String label) async {
          await tester.tap(find.text(label));
          // 异步筛选期间有持续动画，单独推进切页动画。
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
        }

        Future<void> leave() async {
          await switchTo(destination);
          if (destination == 'Local Comics') {
            expect(find.byType(LocalComicsPage), findsOneWidget);
          } else {
            expect(find.text('$destination page'), findsOneWidget);
          }
          expect(
            tester
                .widget<LocalFavoritesPage>(
                  find.byType(LocalFavoritesPage, skipOffstage: false),
                )
                .isActive,
            isFalse,
          );
        }

        Future<void> back() => switchTo(
          destination == 'Local Comics' ? 'Comic Favorites' : 'Library',
        );

        final snapshot = _grid(tester).comics;
        await leave();
        await back();
        await tester.pumpAndSettle();
        checkAnchor();
        expect(_grid(tester).comics, same(snapshot));
        expect(favorites.loads, 1);
        expect(progress.batchCalls, 1);

        await leave();
        final updated = _favorite(items.last.id, title: 'Updated while hidden');
        favorites.folderItems['A'] = [...items.take(count - 1), updated];
        favorites.generation++;
        favorites.changed();
        await tester.pump();
        expect(favorites.loads, 1);
        await back();
        await tester.pumpAndSettle();
        checkAnchor();
        expect(_grid(tester).comics.last, same(updated));
        expect(favorites.loads, 2);
        expect(progress.batchCalls, 2);

        final gate = progress.gate = Completer<void>();
        progress.progress[HistoryManager.historyKey(updated.id, updated.type)] =
            (page: 10, maxPage: 10);
        progress.changed();
        await tester.pump();
        expect(progress.batchCalls, 3);
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        await leave();
        await back();
        checkAnchor();
        expect(_grid(tester).comics, hasLength(count));
        gate.complete();
        await tester.pumpAndSettle();
        checkAnchor();
        expect(_grid(tester).comics, hasLength(count - 1));
        expect(favorites.loads, 2);
        expect(progress.batchCalls, 3);
        expect(tester.takeException(), isNull);
      }, skip: !isSqliteAvailable());
    }
  }

  testWidgets(
    'All coalesces cover notifications without publishing a stale grid or losing pixels',
    (tester) async {
      favorites.items = largeList('a');
      await mount(tester);
      final position = await scrollDeep(tester);
      final offsets = <double>[];
      position.addListener(() => offsets.add(position.pixels));
      final original = _grid(tester).comics;
      favorites.deferLoads = true;
      for (var i = 0; i < 12; i++) {
        favorites.changed();
        await tester.pump();
        expect(favorites.loads, 2);
        expect(_grid(tester).comics, same(original));
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        expect(position.pixels, 3200);
      }
      favorites.pending.single.complete([_favorite('obsolete')]);
      await tester.pump();
      expect(favorites.loads, 3);
      expect(_grid(tester).comics, same(original));
      expect(position.pixels, 3200);
      final latest = largeList('latest');
      favorites.pending.last.complete(latest);
      await tester.pumpAndSettle();
      expect(favorites.loads, 3);
      expect(_grid(tester).comics.first, same(latest.first));
      expect(position.pixels, 3200);
      expect(offsets, everyElement(3200));
      expect(find.byType(LinearProgressIndicator), findsNothing);
    },
  );

  Finder tile(FavoriteItem comic) => find.byWidgetPredicate(
    (widget) => widget is ComicTile && widget.comic == comic,
  );

  Finder visibleCard(WidgetTester tester) {
    final card = tester
        .widgetList<ComicTile>(find.byType(ComicTile))
        .map((t) => tile(t.comic as FavoriteItem))
        .firstWhere(
          (item) =>
              tester.getTopLeft(item).dy >= 80 &&
              tester.getTopLeft(item).dy < 450,
        );
    expect(card.hitTestable(), findsOneWidget);
    return card;
  }

  testWidgets(
    'removing the zero-count reading notice preserves the same card dy',
    (tester) async {
      appdata.implicitData['local_favorites_read_filter'] = 'UnCompleted';
      favorites.items = largeList('a');
      await mount(tester);
      expect(
        find.text('Hidden by reading-status filter: 0 comics'),
        findsOneWidget,
      );
      await scrollDeep(tester);
      final card = visibleCard(tester);
      final before = tester.getTopLeft(card).dy;
      await _setReadFilter(tester, 'All');
      expect(
        find.text(
          'Hidden by reading-status filter: 0 comics',
          skipOffstage: false,
        ),
        findsNothing,
      );
      expect(tester.getTopLeft(card).dy, before);
      expect(
        Scrollable.of(tester.element(card)).position.pixels,
        lessThan(3200),
      );
      await _setReadFilter(tester, 'UnCompleted');
      expect(tester.getTopLeft(card).dy, before);
    },
  );

  testWidgets(
    'async reading updates remove and restore a keyword notice without moving visible cards',
    (tester) async {
      final asyncHistory = _FailingAsyncHistory()..shouldFail = false;
      HistoryManager.cache = asyncHistory;
      addTearDown(asyncHistory.dispose);
      appdata.implicitData['local_favorites_read_filter'] = 'UnCompleted';
      appdata.settings['blockedWords'] = ['blocked'];
      final hidden = _favorite('blocked');
      favorites.items = [hidden, ...largeList('a')];
      await mount(tester);
      expect(find.byType(KeywordHiddenNotice), findsOneWidget);
      final position = await scrollDeep(tester);
      final card = visibleCard(tester);
      final before = tester.getTopLeft(card).dy;
      for (final read in [true, false]) {
        asyncHistory.gate = Completer<void>();
        asyncHistory.progress[HistoryManager.historyKey(
          hidden.id,
          hidden.type,
        )] = (
          page: read ? 10 : 1,
          maxPage: 10,
        );
        asyncHistory.changed();
        await tester.pump();
        expect(tester.getTopLeft(card).dy, before);
        asyncHistory.gate!.complete();
        await tester.pumpAndSettle();
        expect(
          find.byType(KeywordHiddenNotice, skipOffstage: false),
          read ? findsNothing : findsOneWidget,
        );
        expect(_grid(tester).comics, hasLength(1200));
        expect(tester.getTopLeft(card).dy, before);
      }
      expect(position.pixels, 3200);
    },
  );

  for (final multiple in [false, true]) {
    testWidgets(
      'open menu uses refreshed objects after same-folder publication (multi=$multiple)',
      (tester) async {
        final original = largeList('a');
        favorites.folderItems['A'] = original;
        await mount(tester, 'A');
        if (multiple) {
          _select(tester, original.first);
          await tester.pump();
        }
        favorites.deferLoads = true;
        favorites.changed();
        await tester.pump();
        if (multiple) {
          await tester.tap(find.byTooltip('more'));
        } else {
          final card = tile(original.first);
          tester
              .widget<ComicTile>(card)
              .showMenu(tester.getCenter(card), tester.element(card));
        }
        await tester.pump();
        final revised = largeList('a');
        favorites.folderItems['A'] = revised;
        favorites.pending.single.complete(revised);
        await tester.pumpAndSettle();
        expect(_grid(tester).comics.first, same(revised.first));
        await tester.tap(find.text(multiple ? 'Delete Comic' : 'Delete'));
        await tester.pumpAndSettle();
        if (multiple) {
          expect(find.text('Delete 1 comics?'), findsOneWidget);
          await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
          await tester.pumpAndSettle();
        }
        expect(favorites.deleted.single.$1, 'A');
        expect(favorites.deleted.single.$2, same(revised.first));
      },
    );
  }

  for (final move in [true, false]) {
    testWidgets(
      'selection popup keeps original targets across a refresh (move=$move)',
      (tester) async {
        final original = largeList('a');
        favorites.folderItems = {'A': original, 'B': []};
        await mount(tester, 'A');
        _select(tester, original.first);
        await tester.pump();
        favorites.deferLoads = true;
        favorites.changed();
        await tester.pump();
        await tester.tap(find.byTooltip('more'));
        await tester.pump();
        final revised = largeList('a');
        favorites.folderItems['A'] = revised;
        favorites.pending.single.complete(revised);
        await tester.pumpAndSettle();
        await tester.tap(find.text(move ? 'Move to folder' : 'Copy to folder'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(CheckboxListTile, 'B'));
        await tester.pumpAndSettle();
        favorites.deferLoads = false;
        await tester.tap(
          find.widgetWithText(FilledButton, move ? 'Move' : 'Add'),
        );
        await tester.pumpAndSettle();
        expect(favorites.transferred.single, (move, 'A', 'B', revised.first));
        expect(favorites.transferred.single.$4, same(revised.first));
      },
    );
  }

  testWidgets(
    'a retained selection menu acts only on surviving original keys and rejects other folders',
    (tester) async {
      final a = _favorite('a');
      final b = _favorite('b');
      favorites.folderItems = {
        'A': [a, b],
        'B': [a, b],
      };
      await mount(tester, 'A');
      _select(tester, a);
      await tester.pump();
      final oldDelete = tester
          .widget<MenuButton>(find.byType(MenuButton))
          .entries
          .firstWhere((entry) => entry.text == 'Delete Comic')
          .onClick;
      _select(tester, b);
      await tester.pump();
      _select(tester, a);
      await tester.pump();
      oldDelete();
      await tester.pumpAndSettle();
      expect(find.text('Confirm'), findsNothing);
      await showFolder(tester, 'B');
      await tester.pumpAndSettle();
      _select(tester, a);
      await tester.pump();
      oldDelete();
      await tester.pumpAndSettle();
      expect(find.text('Confirm'), findsNothing);
      expect(favorites.deleted, isEmpty);
    },
  );

  testWidgets(
    'cloud format confirmation queues the refreshed item after publication',
    (tester) async {
      final local = LocalManager();
      LocalManager.debugSkipComicSourceInit = true;
      final source = RemoteLibrarySource.create();
      ComicSourceManager().add(source);
      File('${directory.path}/local_path').writeAsStringSync(directory.path);
      addTearDown(() async {
        await runWidgetIo(tester, () async {
          await local.pendingDownloadTaskWrites;
          LocalManager.resetForTesting();
          ComicSourceManager().remove(source.key);
          await RemoteLibrarySource.resetCacheForTesting();
        });
      });
      await runWidgetIo(tester, () async {
        await local.init();
        local.addTask(_QueueSentinel());
        await local.pendingDownloadTaskWrites;
      });
      FavoriteItem cloud(String name) => FavoriteItem(
        id: '/cloud/test.cbz',
        name: name,
        author: 'Author',
        type: ComicType.fromKey(source.key),
        coverPath: '',
        tags: [],
      );
      final original = cloud('Before');
      favorites.folderItems['A'] = [original, ...largeList('a')];
      await mount(tester, 'A');
      _select(tester, original);
      await tester.pump();
      favorites.deferLoads = true;
      favorites.changed();
      await tester.pump();
      _selectionAction(tester, 'Download');
      await tester.pump();
      expect(find.byType(DownloadAsImagesTile), findsOneWidget);
      final revised = [cloud('After'), ...largeList('a')];
      favorites.folderItems['A'] = revised;
      favorites.pending.single.complete(revised);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Download'));
      await tester.pumpAndSettle();
      expect(local.downloadingTasks, hasLength(2));
      expect(local.downloadingTasks.last, isA<CloudOriginalDownloadTask>());
      expect(local.downloadingTasks.last.title, 'After');
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'deep refresh anchors the top row through insertions and deletions',
    (tester) async {
      final original = largeList('a');
      favorites.folderItems['A'] = original;
      await mount(tester, 'A');
      final position = await scrollDeep(tester);
      final tiles = tester.widgetList<ComicTile>(find.byType(ComicTile));
      final anchor = tiles
          .map((t) => t.comic as FavoriteItem)
          .firstWhere((item) => tester.getTopLeft(tile(item)).dy >= 0);
      final before = tester.getTopLeft(tile(anchor));
      final rowHeight = tester.getSize(tile(anchor)).height;
      expect(before.dy, lessThan(rowHeight + 16));
      final columns = tiles
          .where(
            (t) =>
                tester.getTopLeft(tile(t.comic as FavoriteItem)).dy ==
                before.dy,
          )
          .length;
      expect(columns, greaterThan(0));

      favorites.deferLoads = true;
      favorites.changed();
      await tester.pump();
      expect(tester.getTopLeft(tile(anchor)), before);
      favorites.pending.single.complete([
        for (var i = 0; i < columns; i++) _favorite('insert$i'),
        ...original,
      ]);
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(3200));
      expect(tester.getTopLeft(tile(anchor)).dy, closeTo(before.dy, 0.01));

      favorites.changed();
      await tester.pump();
      favorites.pending.last.complete(original);
      await tester.pumpAndSettle();
      expect(position.pixels, closeTo(3200, 0.01));
      expect(tester.getTopLeft(tile(anchor)).dy, closeTo(before.dy, 0.01));
    },
  );

  testWidgets(
    'reading counts do not shift the first row and pending tiles accept gestures',
    (tester) async {
      final asyncHistory = _FailingAsyncHistory()..shouldFail = false;
      HistoryManager.cache = asyncHistory;
      addTearDown(asyncHistory.dispose);
      appdata.implicitData['local_favorites_read_filter'] = 'UnCompleted';
      final items = largeList('a');
      favorites.folderItems['A'] = items;
      await mount(tester, 'A');
      final first = tile(items.first);
      final before = tester.getTopLeft(first);
      final key = HistoryManager.historyKey(items.last.id, items.last.type);
      for (final hide in [true, false]) {
        asyncHistory.gate = Completer<void>();
        if (hide) {
          asyncHistory.progress[key] = (page: 10, maxPage: 10);
        } else {
          asyncHistory.progress.clear();
        }
        asyncHistory.changed();
        await tester.pump();
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        expect(tester.getTopLeft(first), before);
        asyncHistory.gate!.complete();
        await tester.pumpAndSettle();
        expect(_grid(tester).comics.length, hide ? 1199 : 1200);
        expect(tester.getTopLeft(first), before);
      }

      favorites.deferLoads = true;
      favorites.changed();
      await tester.pump();
      final navigator = App.rootNavigatorKey.currentState!;
      expect(navigator.canPop(), isFalse);
      await tester.tap(first);
      expect(navigator.canPop(), isTrue);
      navigator.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.longPress(first);
      await tester.pump();
      expect(_grid(tester).selections!.keys, [items.first]);
      await tester.tap(tile(items[1]));
      await tester.pump();
      expect(_grid(tester).selections!.keys, items.take(2));

      asyncHistory.gate = Completer<void>();
      final revised = largeList('a');
      favorites.pending.single.complete(revised);
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await tester.tap(first);
      await tester.pump();
      expect(_grid(tester).selections!.keys, [items[1]]);
      await tester.longPress(tile(items[2]));
      await tester.pump();
      expect(_grid(tester).selections!.keys, [items[2]]);
      asyncHistory.gate!.complete();
      await tester.pumpAndSettle();
      expect(_grid(tester).selections!.keys.single, same(revised[2]));
    },
  );

  testWidgets(
    'delete rechecks membership behind a dialog and rejects stale folder menus',
    (tester) async {
      final a = _favorite('a');
      final b = _favorite('b');
      favorites.folderItems = {
        'A': [a, b],
        'B': [a, b],
      };
      await mount(tester, 'A');
      final oldGrid = _grid(tester);
      final delete = oldGrid.menuBuilder!(a)
          .firstWhere((e) => e.text == 'Delete')
          .onClick;
      _select(tester, a);
      await tester.pump();
      _select(tester, b);
      await tester.pump();
      _selectionAction(tester, 'Delete Comic');
      await tester.pumpAndSettle();
      favorites.folderItems['A'] = [b];
      favorites.generation++;
      favorites.changed();
      await tester.pump();
      delete();
      expect(favorites.deleted, isEmpty);
      await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
      await tester.pumpAndSettle();
      expect(favorites.deleted, [('A', b)]);
      await showFolder(tester, 'B');
      await tester.pumpAndSettle();
      oldGrid.onLongPressed!(a, 0);
      oldGrid.onTap!(a, 0);
      delete();
      await tester.pump();
      expect(App.rootNavigatorKey.currentState!.canPop(), isFalse);
      expect(_grid(tester).selections, isEmpty);
      expect(favorites.deleted, [('A', b)]);
      final currentDelete = _grid(
        tester,
      ).menuBuilder!(a).firstWhere((e) => e.text == 'Delete').onClick;
      favorites.folderIds['B'] = 'replaced';
      currentDelete();
      expect(favorites.deleted, [('A', b)]);
    },
  );

  testWidgets(
    'a pending confirmation cannot delete from a later visit to the same folder',
    (tester) async {
      final comic = _favorite('shared');
      favorites.folderItems = {
        'A': [comic],
        'B': [comic],
      };
      await mount(tester, 'A');
      final initialKey = _grid(tester).key;
      _select(tester, comic);
      await tester.pump();
      _selectionAction(tester, 'Delete Comic');
      await tester.pumpAndSettle();
      await showFolder(tester, 'B');
      await showFolder(tester, 'A');
      await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
      await tester.pumpAndSettle();
      expect(favorites.deleted, isEmpty);
      expect(_grid(tester).key, isNot(initialKey));
      expect(_grid(tester).selections, isEmpty);
      final folderKey = _grid(tester).key;
      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      expect(_grid(tester).key, isNot(folderKey));
      await tester.tap(find.byTooltip('Cancel'));
      await tester.pumpAndSettle();
      expect(_grid(tester).key, folderKey);
    },
  );

  testWidgets(
    'folder refresh and deferred reading filter publish selections with the new grid',
    (tester) async {
      final asyncHistory = _FailingAsyncHistory()..shouldFail = false;
      HistoryManager.cache = asyncHistory;
      addTearDown(asyncHistory.dispose);
      final original = largeList('a');
      favorites.folderItems['A'] = original;
      await mount(tester, 'A');
      final position = await scrollDeep(tester);
      asyncHistory.gate = Completer<void>();
      await tester.tap(find.byTooltip('Filter'));
      await tester.pumpAndSettle();
      tester.widget<Select>(find.byType(Select)).onTap!(
        readFilterList.indexOf('UnCompleted'),
      );
      await tester.pump();
      await _confirmReadFilter(tester);
      expect(_grid(tester).comics.first, same(original.first));
      expect(position.pixels, 3200);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      asyncHistory.gate!.complete();
      await tester.pumpAndSettle();
      final anchoredPosition = Scrollable.of(
        tester.element(visibleCard(tester)),
      ).position;
      final anchoredPixels = anchoredPosition.pixels;
      expect(anchoredPixels, greaterThan(3200));

      _select(tester, original[0]);
      await tester.pump();
      _select(tester, original[1]);
      await tester.pump();
      final oldGrid = _grid(tester);
      favorites.deferLoads = true;
      favorites.changed();
      await tester.pump();
      expect(anchoredPosition.pixels, anchoredPixels);
      expect(_grid(tester).selections!.keys, [original[0], original[1]]);
      asyncHistory.gate = Completer<void>();
      final revised = largeList('a');
      asyncHistory.progress[HistoryManager.historyKey(
        original.first.id,
        original.first.type,
      )] = (
        page: 10,
        maxPage: 10,
      );
      favorites.pending.single.complete(revised);
      await tester.pump();
      expect(_grid(tester).comics, same(oldGrid.comics));
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(anchoredPosition.pixels, anchoredPixels);
      oldGrid.onTap!(original[1], 0);
      await tester.pump();
      expect(_grid(tester).selections!.keys, [original[0]]);
      oldGrid.onLongPressed!(original[3], 0);
      await tester.pump();
      expect(_grid(tester).selections!.keys, [
        original[0],
        original[2],
        original[3],
      ]);
      asyncHistory.gate!.complete();
      await tester.pumpAndSettle();
      expect(_grid(tester).selections!.keys, revised.sublist(2, 4));
      expect(_grid(tester).selections!.keys.first, same(revised[2]));
      expect(_grid(tester).comics.first, same(revised[1]));
      expect(anchoredPosition.pixels, greaterThan(2000));
      oldGrid.onTap!(original[4], 0);
      await tester.pump();
      expect(_grid(tester).selections!.keys.last, same(revised[4]));
      oldGrid.onTap!(original[4], 0);
      await tester.pump();
      oldGrid.menuBuilder!(original[0])
          .firstWhere((entry) => entry.text == 'Select')
          .onClick();
      await tester.pump();
      expect(_grid(tester).selections!.keys, revised.sublist(2, 4));
      _grid(tester).onLongPressed!(revised[6], 0);
      await tester.pump();
      expect(_grid(tester).selections!.keys, [
        revised[2],
        revised[3],
        revised[5],
        revised[6],
      ]);
    },
  );

  testWidgets(
    'background failure keeps pixels and retries, folder change clears the error and grid',
    (tester) async {
      final original = largeList('a');
      favorites.folderItems = {'A': original, 'B': largeList('b')};
      await mount(tester, 'A');
      final position = await scrollDeep(tester);
      _select(tester, original.first);
      await tester.pump();
      favorites.deferLoads = true;
      favorites.changed();
      favorites.pending.single.completeError(StateError('failed'));
      await tester.pumpAndSettle();
      expect(find.text('Failed to load comics'), findsOneWidget);
      expect(_grid(tester).selections!.keys.single, same(original.first));
      expect(position.pixels, 3200);
      await tester.tap(find.text('Retry'));
      await tester.pump();
      expect(favorites.loads, 3);
      expect(position.pixels, 3200);
      final revised = largeList('a');
      favorites.pending.last.complete(revised);
      await tester.pumpAndSettle();
      expect(_grid(tester).selections!.keys.single, same(revised.first));
      expect(position.pixels, 3200);
      expect(find.text('Retry'), findsNothing);
      favorites.changed();
      favorites.pending.last.completeError(StateError('failed again'));
      await tester.pumpAndSettle();
      expect(find.text('Retry'), findsOneWidget);
      await showFolder(tester, 'B');
      expect(find.byType(SliverGridComics), findsNothing);
      expect(find.text('Retry'), findsNothing);
      expect(find.text('Selected 1 comics'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      favorites.pending.last.completeError(StateError('initial load'));
      await tester.pumpAndSettle();
      expect(find.byType(SliverGridComics), findsNothing);
      await tester.tap(find.text('Retry'));
      await tester.pump();
      favorites.pending.last.complete(favorites.folderItems['B']!);
      await tester.pumpAndSettle();
      expect(_grid(tester).comics.first.id, 'b0');
    },
  );

  testWidgets(
    'replacement folder with the same name clears the previous snapshot immediately',
    (tester) async {
      final original = largeList('a');
      favorites.folderItems['A'] = original;
      await mount(tester, 'A');
      _select(tester, original.first);
      await tester.pump();
      favorites.deferLoads = true;
      favorites.changed();
      favorites.folderIds['A'] = 'replacement';
      favorites.generation++;
      favorites.changed();
      await tester.pump();
      expect(find.byType(SliverGridComics), findsNothing);
      expect(find.text('Selected 1 comics'), findsNothing);
      expect(favorites.pending, hasLength(2));
      favorites.pending.first.complete(original);
      favorites.pending.last.complete(largeList('replacement'));
      await tester.pumpAndSettle();
      expect(_grid(tester).comics.first.id, 'replacement0');
      expect(_grid(tester).selections, isEmpty);
    },
  );

  testWidgets(
    'a dirty load under another route waits for a single refresh on return',
    (tester) async {
      favorites.items = largeList('a');
      await mount(tester);
      final position = await scrollDeep(tester);
      favorites.deferLoads = true;
      favorites.changed();
      App.rootNavigatorKey.currentState!.push<void>(
        MaterialPageRoute(builder: (_) => const Scaffold(body: Text('Reader'))),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      favorites.generation++;
      for (var i = 0; i < 8; i++) {
        favorites.changed();
      }
      favorites.pending.single.completeError(StateError('stale'));
      await tester.pump();
      expect(favorites.loads, 2);
      App.rootNavigatorKey.currentState!.pop();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(favorites.loads, 3);
      expect(position.pixels, 3200);
      expect(find.text('Retry'), findsNothing);
      favorites.pending.last.complete(largeList('new'));
      await tester.pumpAndSettle();
      expect(favorites.loads, 3);
      expect(_grid(tester).comics.first.id, 'new0');
      expect(position.pixels, 3200);
    },
  );

  for (final fail in [false, true]) {
    testWidgets('A to B to A discards prior loads (late error: $fail)', (
      tester,
    ) async {
      final original = largeList('a');
      favorites.folderItems = {'A': original, 'B': largeList('b')};
      await mount(tester, 'A');
      favorites.deferLoads = true;
      favorites.changed();
      await tester.pump();
      await showFolder(tester, 'B');
      expect(find.byType(SliverGridComics), findsNothing);
      await showFolder(tester, 'A');
      expect(find.byType(SliverGridComics), findsNothing);
      expect(favorites.pending, hasLength(3));
      final current = largeList('new');
      favorites.pending[2].complete(current);
      await tester.pumpAndSettle();
      favorites.pending[1].complete(favorites.folderItems['B']!);
      if (fail) {
        favorites.pending[0].completeError(StateError('obsolete'));
      } else {
        favorites.pending[0].complete(original);
      }
      await tester.pumpAndSettle();
      expect(_grid(tester).comics.first, same(current.first));
      expect(find.text('Retry'), findsNothing);
      expect(favorites.loads, 4);
    });
  }

  testWidgets('large All lists reuse filtering during rebuild and selection', (
    tester,
  ) async {
    final probe = _ObservedFavorite('probe');
    favorites.items = [
      for (var index = 0; index < 600; index++) _favorite('$index'),
      probe,
    ];
    appdata.settings['blockedWords'] = ['unmatched keyword'];
    await mount(tester);

    final displayed = _grid(tester).comics;
    final reads = probe.descriptionReads;
    expect(displayed, orderedEquals(favorites.items));
    expect(reads, greaterThan(0));
    expect(history.lookups, 0);
    expect(favorites.loads, 1);

    _select(tester, favorites.items.first);
    await tester.pump();
    _selectionAction(tester, 'Select All');
    await tester.pump();
    expect(_grid(tester).selections!.keys, orderedEquals(favorites.items));
    _selectionAction(tester, 'Invert Selection');
    await tester.pump();
    expect(_grid(tester).selections, isEmpty);

    appdata.settings['showFavoriteStatusOnTile'] = true;
    history.changed();
    await tester.pump();
    expect(_grid(tester).comics, same(displayed));
    expect(probe.descriptionReads, reads);
    expect(history.lookups, 0);
    expect(favorites.loads, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('history and keyword changes retain only visible selections', (
    tester,
  ) async {
    final reading = _favorite('reading');
    final completed = _favorite('completed');
    final unread = _favorite('unread');
    final blocked = _favorite('blocked');
    favorites.items = [reading, completed, unread, blocked];
    history.records = {
      reading.id: _history(reading, 2),
      completed.id: _history(completed, 10),
    };
    appdata.implicitData['local_favorites_read_filter'] = 'UnCompleted';
    appdata.settings['blockedWords'] = ['blocked'];
    await mount(tester);

    expect(_grid(tester).comics, [reading, unread]);
    expect(history.lookups, 4);
    final notice = tester.widget<KeywordHiddenNotice>(
      find.byType(KeywordHiddenNotice),
    );
    expect(notice.count, 1);
    expect(notice.comics(), [reading, unread, blocked]);
    expect(history.lookups, 4);

    _grid(tester).onLongPressed!(reading, 0);
    await tester.pump();
    _grid(tester).onLongPressed!(unread, 0);
    await tester.pump();
    expect(_grid(tester).selections!.keys, [reading, unread]);
    expect(history.lookups, 4);

    history.records[reading.id] = _history(reading, 10);
    history.changed();
    await tester.pump();
    expect(_grid(tester).comics, [unread]);
    expect(_grid(tester).selections!.keys, [unread]);
    expect(history.lookups, 8);
    expect(favorites.loads, 1);

    appdata.settings['blockedWords'] = <String>[];
    await tester.pump();
    expect(_grid(tester).comics, [unread, blocked]);
    expect(_grid(tester).selections!.keys, [unread]);
    expect(find.byType(KeywordHiddenNotice), findsNothing);
    expect(history.lookups, 8);
    expect(tester.takeException(), isNull);
  });

  for (final coverRoute in [false, true]) {
    testWidgets(
      'hidden history updates refresh once on return (route=$coverRoute)',
      (tester) async {
        final comic = _favorite('reading');
        favorites.items = [comic];
        appdata.implicitData['local_favorites_read_filter'] = 'UnCompleted';
        var active = true;
        late StateSetter update;
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.rootNavigatorKey,
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  update = setState;
                  return LocalFavoritesPage(
                    folder: localAllFolderLabel,
                    isActive: active,
                    showFolders: () {},
                    onFolderSelected: (_, _) {},
                    updateFolderList: () {},
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
        _select(tester, comic);
        await tester.pump();
        expect(history.lookups, 1);

        if (coverRoute) {
          App.rootNavigatorKey.currentState!.push<void>(
            MaterialPageRoute(
              builder: (_) => const Scaffold(body: Text('Reader')),
            ),
          );
        } else {
          update(() => active = false);
        }
        await tester.pumpAndSettle();
        history.records[comic.id] = _history(comic, 10);
        for (var index = 0; index < 5; index++) {
          history.changed();
        }
        await tester.pump();
        expect(history.lookups, 1);

        if (coverRoute) {
          App.rootNavigatorKey.currentState!.pop();
        } else {
          update(() => active = true);
        }
        await tester.pumpAndSettle();
        expect(history.lookups, 2);
        expect(find.byType(ComicTile), findsNothing);
        expect(
          find.text('Hidden by reading-status filter: 1 comics'),
          findsOneWidget,
        );
        expect(find.text('Selected 1 comics'), findsNothing);
        expect(find.byTooltip('Filter'), findsOneWidget);
        expect(favorites.loads, 1);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('search, replacement data and rule options refresh the list', (
    tester,
  ) async {
    final cat = _favorite('cat', title: 'Cat story');
    final lowerCat = _favorite('lower-cat', title: 'cat story');
    final dog = _favorite('dog', title: 'Dog story');
    favorites.items = [cat, lowerCat, dog];
    appdata.settings['blockedWords'] = ['cat'];
    await mount(tester);
    expect(_grid(tester).comics, [cat, dog]);

    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Cat');
    await tester.pumpAndSettle();
    expect(_grid(tester).comics, [cat]);
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();
    expect(_grid(tester).comics, [cat, dog]);

    _select(tester, cat);
    await tester.pump();
    final replacement = _favorite('cat', title: 'Cat revised');
    favorites.items = [dog, replacement, lowerCat];
    favorites.changed();
    await tester.pumpAndSettle();
    expect(_grid(tester).comics, [dog, replacement]);
    expect(_grid(tester).selections!.keys.single, same(replacement));

    appdata.settings['blockedWordRules'] = {
      'cat': {'mode': 'contains', 'caseSensitive': false},
    };
    await tester.pump();
    expect(_grid(tester).comics, [dog]);
    expect(_grid(tester).selections, isEmpty);
    expect(
      tester
          .widget<KeywordHiddenNotice>(find.byType(KeywordHiddenNotice))
          .count,
      2,
    );
    expect(history.lookups, 0);
    expect(favorites.loads, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'reading filter changes reuse loaded data and All skips history',
    (tester) async {
      final completed = _favorite('completed');
      final unread = _favorite('unread');
      favorites.items = [completed, unread];
      history.records[completed.id] = _history(completed, 10);
      await mount(tester);
      expect(history.lookups, 0);

      await _setReadFilter(tester, 'Completed');
      expect(_grid(tester).comics, [completed]);
      expect(history.lookups, 2);
      await _setReadFilter(tester, 'UnCompleted');
      expect(_grid(tester).comics, [unread]);
      expect(history.lookups, 2);

      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'unread');
      await tester.pumpAndSettle();
      expect(_grid(tester).comics, [unread]);
      expect(history.lookups, 2);
      await tester.tap(find.byTooltip('Cancel'));
      await tester.pumpAndSettle();

      await _setReadFilter(tester, 'All');
      expect(_grid(tester).comics, [completed, unread]);
      expect(history.lookups, 2);
      expect(favorites.loads, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'search keeps query and results across multi-select exit and clears on close or folder change',
    (tester) async {
      final cat = _favorite('cat', title: 'Cat story');
      final dog = _favorite('dog', title: 'Dog story');
      final bird = _favorite('bird', title: 'Bird story');
      favorites.folderItems['Folder A'] = [cat, dog];
      favorites.folderItems['Folder B'] = [bird];

      var currentFolder = 'Folder A';
      late StateSetter updateFolder;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                updateFolder = setState;
                return LocalFavoritesPage(
                  folder: currentFolder,
                  showFolders: () {},
                  onFolderSelected: (_, _) {},
                  updateFolderList: () {},
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));

      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Cat');
      await tester.pumpAndSettle();
      expect(_grid(tester).comics, [cat]);

      _select(tester, cat);
      await tester.pump();
      expect(find.text('Selected 1 comics'), findsOneWidget);

      await tester.tap(find.byTooltip('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Selected 1 comics'), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller?.text,
        'Cat',
      );
      expect(_grid(tester).comics, [cat]);

      _select(tester, cat);
      await tester.pump();
      expect(find.text('Selected 1 comics'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Selected 1 comics'), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller?.text,
        'Cat',
      );
      expect(_grid(tester).comics, [cat]);

      await tester.enterText(find.byType(TextField), 'Dog');
      await tester.pumpAndSettle();
      expect(_grid(tester).comics, [dog]);

      await tester.tap(find.byTooltip('Cancel'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(_grid(tester).comics, [cat, dog]);

      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller?.text,
        isEmpty,
      );
      await tester.enterText(find.byType(TextField), 'Cat');
      await tester.pumpAndSettle();
      expect(_grid(tester).comics, [cat]);

      updateFolder(() => currentFolder = 'Folder B');
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(_grid(tester).comics, [bird]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'large collections filter reading status in background batches and discard stale folder results',
    (tester) async {
      final realHistory = _SpyRealHistory();
      HistoryManager.cache = realHistory;
      await runWidgetIo(tester, realHistory.init);
      addTearDown(() async {
        await runWidgetIo(tester, () async {
          await realHistory.flushReadingProgress();
          await realHistory.waitForAsyncWrites();
          realHistory.close();
        });
      });

      final sharedLocal = FavoriteItem(
        id: 'shared',
        name: 'Shared Local',
        coverPath: '',
        author: 'Author',
        type: ComicType.local,
        tags: <String>[],
      );
      final sharedOther = FavoriteItem(
        id: 'shared',
        name: 'Shared Other',
        coverPath: '',
        author: 'Author',
        type: ComicType(99),
        tags: <String>[],
      );
      final noHistory = _favorite('no_history', title: 'No History');
      final unknownTotal = _favorite('unknown_total', title: 'Unknown Total');
      final folderAItems = <FavoriteItem>[
        sharedLocal,
        sharedOther,
        noHistory,
        unknownTotal,
        for (var i = 4; i < 1005; i++) _favorite('item_$i', title: 'Item $i'),
      ];
      final bDone = _favorite('b_done', title: 'B Done');
      final bUnread = _favorite('b_unread', title: 'B Unread');

      realHistory.imageFavoritesDatabase.execute('BEGIN;');
      try {
        void insertRow(String id, ComicType type, int page, int? maxPage) {
          realHistory.imageFavoritesDatabase.execute(
            '''
            INSERT INTO history (id, title, type, ep, page, max_page, time)
            VALUES (?, ?, ?, 1, ?, ?, 1000);
            ''',
            [id, id, type.value, page, maxPage],
          );
        }

        insertRow(sharedLocal.id, sharedLocal.type, 10, 10);
        insertRow(sharedOther.id, sharedOther.type, 3, 10);
        insertRow(unknownTotal.id, unknownTotal.type, 5, null);
        for (var i = 4; i < 1005; i++) {
          insertRow('item_$i', ComicType.local, i.isEven ? 5 : 2, 5);
        }
        insertRow(bDone.id, bDone.type, 4, 4);
        insertRow(bUnread.id, bUnread.type, 1, 4);
        realHistory.imageFavoritesDatabase.execute('COMMIT;');
      } catch (_) {
        realHistory.imageFavoritesDatabase.execute('ROLLBACK;');
        rethrow;
      }
      realHistory.notifyChanges();

      favorites.folderItems['Folder A'] = folderAItems;
      favorites.folderItems['Folder B'] = [bDone, bUnread];
      var currentFolder = 'Folder A';
      late StateSetter updateFolder;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                updateFolder = setState;
                return LocalFavoritesPage(
                  folder: currentFolder,
                  showFolders: () {},
                  onFolderSelected: (_, _) {},
                  updateFolderList: () {},
                );
              },
            ),
          ),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));

      Future<void> waitForGrid() async {
        final stopwatch = Stopwatch()..start();
        while ((find.byType(SliverGridComics).evaluate().isEmpty ||
                find.byType(LinearProgressIndicator).evaluate().isNotEmpty) &&
            stopwatch.elapsed < const Duration(seconds: 10)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        expect(find.byType(SliverGridComics), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsNothing);
      }

      Future<void> setRealReadFilter(String filter) async {
        await tester.tap(find.byTooltip('Filter'));
        await tester.pumpAndSettle();
        final select = tester.widget<Select>(find.byType(Select));
        select.onTap!(readFilterList.indexOf(filter));
        await tester.pump();
        await _confirmReadFilter(tester);
        await waitForGrid();
      }

      await waitForGrid();
      expect(_grid(tester).comics, hasLength(1005));
      expect(realHistory.batchCalls, 0);
      expect(realHistory.syncFindCalls, 0);

      await setRealReadFilter('Completed');
      expect(_grid(tester).comics, hasLength(502));
      expect(_grid(tester).comics, contains(sharedLocal));
      expect(_grid(tester).comics, isNot(contains(sharedOther)));
      expect(_grid(tester).comics, isNot(contains(noHistory)));
      expect(_grid(tester).comics, isNot(contains(unknownTotal)));
      expect(realHistory.batchCalls, 1);
      expect(realHistory.syncFindCalls, 0);

      await setRealReadFilter('UnCompleted');
      expect(_grid(tester).comics, hasLength(503));
      expect(_grid(tester).comics, contains(sharedOther));
      expect(_grid(tester).comics, contains(noHistory));
      expect(_grid(tester).comics, contains(unknownTotal));
      expect(_grid(tester).comics, isNot(contains(sharedLocal)));
      expect(realHistory.batchCalls, 1);
      expect(realHistory.syncFindCalls, 0);

      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Shared');
      await tester.pumpAndSettle();
      expect(_grid(tester).comics, [sharedOther]);
      expect(realHistory.batchCalls, 1);
      await tester.tap(find.byTooltip('Cancel'));
      await tester.pumpAndSettle();

      realHistory.imageFavoritesDatabase.execute(
        '''
        INSERT INTO history (id, title, type, ep, page, max_page, time)
        VALUES (?, ?, ?, 1, 10, 10, 2000);
        ''',
        [noHistory.id, noHistory.id, noHistory.type.value],
      );
      realHistory.notifyChanges();
      await tester.pump();
      await waitForGrid();
      expect(_grid(tester).comics, hasLength(502));
      expect(_grid(tester).comics, isNot(contains(noHistory)));
      expect(realHistory.batchCalls, 2);
      expect(realHistory.syncFindCalls, 0);

      await setRealReadFilter('Completed');
      final gate = Completer<void>();
      realHistory.batchGate = gate;
      updateFolder(() => currentFolder = 'Folder B');
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      expect(realHistory.batchCalls, 3);

      updateFolder(() => currentFolder = 'Folder A');
      await tester.pump();
      await waitForGrid();
      expect(_grid(tester).comics, hasLength(503));

      gate.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      expect(_grid(tester).comics, hasLength(503));
      expect(_grid(tester).comics, isNot(contains(bDone)));
      expect(realHistory.syncFindCalls, 0);
      expect(tester.takeException(), isNull);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets('display metadata changes still apply keyword rules', (
    tester,
  ) async {
    final comic = _favorite('metadata');
    favorites.items = [comic];
    appdata.settings['blockedWords'] = ['local'];
    await mount(tester);
    expect(_grid(tester).comics, [comic]);
    _select(tester, comic);
    await tester.pump();

    appdata.settings['comicDisplayMode'] = 'detailed';
    await tester.pump();
    expect(find.byType(ComicTile), findsNothing);
    final notice = tester.widget<KeywordHiddenNotice>(
      find.byType(KeywordHiddenNotice),
    );
    expect(notice.count, 1);
    expect(notice.comics(), [comic]);
    expect(find.text('Selected 1 comics'), findsNothing);
    expect(find.byTooltip('Filter'), findsOneWidget);
    expect(history.lookups, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'failed reading status filter keeps the grid and selection until retry or All',
    (tester) async {
      final completed = _favorite('done', title: 'Done story');
      final unread = _favorite('unread', title: 'Unread story');
      final failingHistory = _FailingAsyncHistory()
        ..progress = {
          HistoryManager.historyKey(completed.id, completed.type): (
            page: 10,
            maxPage: 10,
          ),
          HistoryManager.historyKey(unread.id, unread.type): (
            page: 2,
            maxPage: 10,
          ),
        };
      HistoryManager.cache = failingHistory;
      addTearDown(failingHistory.dispose);

      favorites.items = [completed, unread];
      await mount(tester);
      expect(_grid(tester).comics, [completed, unread]);

      await _setReadFilter(tester, 'Completed');
      expect(_grid(tester).comics, [completed, unread]);
      expect(
        find.descendant(
          of: find.byType(LocalFavoritesPage),
          matching: find.text('Failed to load reading status'),
        ),
        findsOneWidget,
      );
      expect(find.text('Retry'), findsOneWidget);

      failingHistory.shouldFail = false;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(LocalFavoritesPage),
          matching: find.text('Failed to load reading status'),
        ),
        findsNothing,
      );
      expect(_grid(tester).comics, [completed]);

      _select(tester, completed);
      await tester.pump();
      expect(find.text('Selected 1 comics'), findsOneWidget);

      failingHistory.shouldFail = true;
      failingHistory.changed();
      await tester.pumpAndSettle();
      expect(find.text('Selected 1 comics'), findsOneWidget);
      expect(_grid(tester).comics, [completed]);
      expect(_grid(tester).selections!.keys, [completed]);
      expect(
        find.descendant(
          of: find.byType(LocalFavoritesPage),
          matching: find.text('Failed to load reading status'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byTooltip('Cancel'));
      await tester.pumpAndSettle();
      await _setReadFilter(tester, 'All');
      expect(
        find.descendant(
          of: find.byType(LocalFavoritesPage),
          matching: find.text('Failed to load reading status'),
        ),
        findsNothing,
      );
      expect(_grid(tester).comics, [completed, unread]);
      expect(tester.takeException(), isNull);
    },
  );
}

// Keep the queue occupied so the format test never starts a network transfer.
final class _QueueSentinel extends Fake implements DownloadTask {
  @override
  String get id => '/sentinel/';

  @override
  ComicType get comicType => ComicType.local;

  @override
  bool get isPaused => false;

  @override
  Map<String, dynamic> toJson() => {'id': id};
}

class _Favorites extends ChangeNotifier implements LocalFavoritesManager {
  List<FavoriteItem> items = [];
  Map<String, List<FavoriteItem>> folderItems = {};
  int loads = 0;
  int asyncFolderLoads = 0;

  @override
  int generation = 0;

  bool deferLoads = false;
  final pending = <Completer<List<FavoriteItem>>>[];

  Future<List<FavoriteItem>> _deferLoad() {
    loads++;
    final gate = Completer<List<FavoriteItem>>();
    pending.add(gate);
    return gate.future;
  }

  @override
  bool isCurrentGeneration(int generation) => generation == this.generation;

  @override
  int get totalComics => items.length;

  @override
  List<FavoriteItem> getAllComics() {
    loads++;
    return List.of(items);
  }

  @override
  Future<List<FavoriteItem>> getAllComicsAsync() async =>
      deferLoads ? _deferLoad() : getAllComics();

  final folderIds = <String, String>{};

  @override
  String? getFolderId(String name) =>
      existsFolder(name) ? folderIds[name] ?? name : null;

  @override
  String? getFolderNameById(String id) =>
      folderItems.keys.where((name) => getFolderId(name) == id).firstOrNull;

  @override
  bool existsFolder(String name) => folderItems.containsKey(name);

  @override
  int folderComics(String name) => folderItems[name]?.length ?? 0;

  @override
  bool comicExists(String folder, String id, ComicType type) =>
      folderItems[folder]?.any((item) => item.id == id && item.type == type) ??
      false;

  final transferred = <(bool, String, String, FavoriteItem)>[];

  @override
  void batchMoveFavorites(String from, String to, List<FavoriteItem> comics) {
    transferred.addAll(comics.map((item) => (true, from, to, item)));
  }

  @override
  void batchCopyFavorites(String from, String to, List<FavoriteItem> comics) {
    transferred.addAll(comics.map((item) => (false, from, to, item)));
  }

  final deleted = <(String, FavoriteItem)>[];

  @override
  void batchDeleteComics(String folder, List<FavoriteItem> comics) {
    deleted.addAll(comics.map((item) => (folder, item)));
  }

  @override
  List<FavoriteItem> getFolderComics(String name) {
    loads++;
    return List.of(folderItems[name] ?? const []);
  }

  @override
  Future<List<FavoriteItem>> getFolderComicsAsync(String name) async {
    asyncFolderLoads++;
    return deferLoads ? _deferLoad() : getFolderComics(name);
  }

  @override
  (String?, String?) findLinked(String folder) => (null, null);

  @override
  List<FavoriteFolder> get folders => [
    for (final name in folderItems.keys)
      FavoriteFolder(id: getFolderId(name)!, name: name),
  ];

  @override
  String? get readingFolder => null;

  @override
  bool hasNewUpdate(String id, ComicType type, [String? folder]) => false;

  void changed() => notifyListeners();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _History extends HistoryManager {
  _History() : super.create();

  Map<String, History> records = {};
  int lookups = 0;

  @override
  History? find(String id, ComicType type) {
    lookups++;
    return records[id];
  }

  void changed() => notifyListeners();
}

class _SpyRealHistory extends HistoryManager {
  _SpyRealHistory() : super.create();

  int syncFindCalls = 0;
  int batchCalls = 0;
  Completer<void>? batchGate;

  @override
  History? find(String id, ComicType type) {
    syncFindCalls++;
    return super.find(id, type);
  }

  @override
  Future<Map<String, HistoryPageProgress>> findReadingProgressBatchAsync(
    Iterable<({String id, ComicType type})> targets,
  ) async {
    batchCalls++;
    final gate = batchGate;
    if (gate != null) {
      batchGate = null;
      await gate.future;
    }
    return super.findReadingProgressBatchAsync(targets);
  }
}

class _ObservedFavorite extends FavoriteItem {
  _ObservedFavorite(String id)
    : super(
        id: id,
        name: 'Offscreen probe',
        coverPath: '',
        author: 'Author',
        type: ComicType.local,
        tags: <String>[],
      );

  int descriptionReads = 0;

  @override
  String get description {
    descriptionReads++;
    return super.description;
  }
}

class _FailingAsyncHistory extends HistoryManager {
  _FailingAsyncHistory() : super.create();

  bool shouldFail = true;
  Completer<void>? gate;
  int batchCalls = 0;
  Map<String, HistoryPageProgress> progress = {};

  @override
  Map<String, HistoryPageProgress>? tryFindReadingProgressBatchSync(
    Iterable<({String id, ComicType type})> targets,
  ) => null;

  @override
  Future<Map<String, HistoryPageProgress>> findReadingProgressBatchAsync(
    Iterable<({String id, ComicType type})> targets,
  ) async {
    batchCalls++;
    if (gate != null) await gate!.future;
    if (shouldFail) {
      throw StateError('history read failed');
    }
    return Map.of(progress);
  }

  void changed() => notifyListeners();
}
