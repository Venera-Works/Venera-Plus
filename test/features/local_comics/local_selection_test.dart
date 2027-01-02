import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/features/comic_source/models.dart'
    show ComicChapters;
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/modern_theme.dart';

import '../../widget_test_io.dart';

// 只计数书库对真实收藏索引的查询，监听与写入仍走数据库管理器。
class _FavoriteIndexProbe implements LocalFavoritesManager {
  _FavoriteIndexProbe(this.delegate);
  final LocalFavoritesManager delegate;
  int lookups = 0;

  @override
  bool isExist(String id, ComicType type) {
    lookups++;
    return delegate.isExist(id, type);
  }

  @override
  void addListener(VoidCallback listener) => delegate.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      delegate.removeListener(listener);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late LocalManager manager;
  LocalComic comic(
    String id,
    String title, {
    String? directory,
    ComicChapters? chapters,
  }) => LocalComic(
    id: id,
    title: title,
    subtitle: '',
    tags: const [],
    directory: directory ?? id,
    chapters: chapters,
    cover: 'cover.png',
    comicType: ComicType.local,
    downloadedChapters: chapters?.ids.toList() ?? const [],
    createdAt: DateTime(2026),
  );
  setUp(() async {
    root = Directory.systemTemp.createTempSync('local-selection-');
    App.dataPath = App.cachePath = root.path;
    final library = Directory('${root.path}/library')..createSync();
    File('${root.path}/local_path').writeAsStringSync(library.path);
    LocalManager.debugSkipComicSourceInit = true;
    manager = LocalManager();
    await manager.init();
    for (final item in [comic('1', 'Visible'), comic('2', 'Blocked')]) {
      final dir = Directory('${library.path}/${item.id}')..createSync();
      File('${dir.path}/cover.png').writeAsBytesSync(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==',
        ),
      );
      await manager.add(item);
    }
    appdata.settings['blockedWords'] = ['Blocked'];
    appdata.settings['showFavoriteStatusOnTile'] = false;
    appdata.settings['showHistoryStatusOnTile'] = false;
    appdata.settings['comicDisplayMode'] = 'brief';
  });
  tearDown(() async {
    await manager.pendingDownloadTaskWrites;
    LocalManager.resetForTesting();
    LocalManager.debugSkipComicSourceInit = false;
    appdata.settings['blockedWords'] = <String>[];
    root.deleteSync(recursive: true);
  });

  Future<LocalFavoritesManager> mountLibrary(
    WidgetTester tester, {
    double scale = 1,
    bool modern = false,
    _FavoriteIndexProbe Function(LocalFavoritesManager)? probe,
  }) async {
    final previous = LocalFavoritesManager.cache;
    LocalFavoritesManager.cache = null;
    final favorites = LocalFavoritesManager();
    await runWidgetIo(
      tester,
      () => favorites.init(reconcileReadingBinding: false),
    );
    favorites.createFolder('Saved');
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await runWidgetIo(tester, favorites.waitForPendingReads);
      favorites.close();
      LocalFavoritesManager.cache = previous;
    });
    appdata.settings['blockedWords'] = <String>[];
    if (probe != null) LocalFavoritesManager.cache = probe(favorites);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        theme: modern ? const ModernTheme().apply(ThemeData()) : null,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const LocalComicsPage(),
      ),
    );
    LocalFavoritesManager.cache = favorites;
    await tester.pumpAndSettle();
    return favorites;
  }

  FavoriteItem favorite(String id, {ComicType type = ComicType.local}) =>
      FavoriteItem(
        id: id,
        name: 'Comic $id',
        author: '',
        coverPath: '',
        type: type,
        tags: const [],
      );

  Future<void> filter(WidgetTester tester, String label) async {
    await tester.tap(find.byKey(const Key('local-favorite-filter')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(MenuItemButton, label));
    await tester.pumpAndSettle();
  }

  List<String> shown(WidgetTester tester) => tester
      .widgetList<SliverGridComics>(find.byType(SliverGridComics))
      .expand((grid) => grid.comics.map((comic) => comic.id))
      .toList();

  testWidgets('现代本地漫画筛选在宽屏靠左排列，窄屏换行后仍可筛选', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1800, 900);
    addTearDown(tester.view.reset);
    await mountLibrary(tester, modern: true, scale: 1.5);
    Finder filterButton(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byWidgetPredicate((widget) => widget is TextButton),
    );
    final filters = [
      filterButton('All Comics'),
      find.byKey(const Key('local-favorite-filter')),
      filterButton('Tags'),
    ];
    final buttons = filters.map(tester.getRect).toList();
    expect(buttons.first.left, lessThanOrEqualTo(32));
    for (var i = 1; i < buttons.length; i++) {
      expect(buttons[i].left - buttons[i - 1].right, closeTo(8, .1));
      expect(buttons[i].center.dy, closeTo(buttons.first.center.dy, 1));
    }
    tester.view.physicalSize = const Size(320, 900);
    await tester.pumpAndSettle();
    for (final control in filters) {
      expect(control.hitTestable(), findsOneWidget);
      expect(tester.getTopRight(control).dx, lessThanOrEqualTo(320));
    }
    await filter(tester, 'Favorited');
    expect(shown(tester), isEmpty);
    await filter(tester, 'All');
    expect(shown(tester), unorderedEquals(['1', '2']));
    expect(tester.takeException(), isNull);
  });

  testWidgets('本地收藏按来源和 ID 筛选，切换或增删收藏时仅保留可见选择', (tester) async {
    final favorites = await mountLibrary(tester);
    favorites.addComic('Saved', favorite('1'));
    favorites.addComic('Saved', favorite('2', type: const ComicType(42)));
    await tester.pumpAndSettle();
    expect(shown(tester), unorderedEquals(['1', '2']));
    final dynamic state = tester.state(find.byType(LocalComicsPage));
    await tester.longPress(find.text('Visible'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Select All'));
    await tester.pumpAndSettle();
    expect(state.selectedComics, hasLength(2));
    await filter(tester, 'Favorited');
    expect(shown(tester), ['1']);
    expect((state.selectedComics as Map).keys.single.id, '1');
    expect(state.multiSelectMode, isTrue);
    favorites.addComic('Saved', favorite('2'));
    await tester.pumpAndSettle();
    expect(shown(tester), unorderedEquals(['1', '2']));
    favorites.deleteComicWithId('Saved', '1', ComicType.local);
    await tester.pumpAndSettle();
    expect(shown(tester), ['2']);
    expect(state.selectedComics, isEmpty);
    expect(state.multiSelectMode, isFalse);
    await filter(tester, 'Not favorited');
    expect(shown(tester), ['1']);
    await tester.longPress(find.text('Visible'));
    await tester.pumpAndSettle();
    await filter(tester, 'Favorited');
    expect(state.selectedComics, isEmpty);
    expect(state.multiSelectMode, isFalse);
    await filter(tester, 'All');
    expect(shown(tester), unorderedEquals(['1', '2']));
    expect(favorites.getFolderComics('Saved'), hasLength(2));
  });

  Future<void> openSelectionAction(
    WidgetTester tester,
    String action, {
    bool all = false,
  }) async {
    await tester.longPress(find.text('Visible'));
    await tester.pumpAndSettle();
    if (all) {
      await tester.tap(find.byTooltip('Select All'));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byType(MenuButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text(action));
    await tester.pumpAndSettle();
  }

  testWidgets('多选加夹弹窗打开后目标被收藏筛选剔除，确认不加回任何作品', (tester) async {
    final favorites = await mountLibrary(tester);
    favorites.createFolder('Other');
    favorites.addComic('Saved', favorite('1'));
    favorites.addComic('Saved', favorite('2'));
    await filter(tester, 'Favorited');
    await openSelectionAction(tester, 'Add to favorites', all: true);
    await tester.tap(find.text('Other'));
    await tester.pumpAndSettle();
    favorites.deleteComicWithId('Saved', '1', ComicType.local);
    await tester.pumpAndSettle();
    final dynamic state = tester.state(find.byType(LocalComicsPage));
    expect((state.selectedComics as Map).keys.single.id, '2');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(favorites.getFolderComics('Other'), isEmpty);
    expect(favorites.isExist('1', ComicType.local), isFalse);
    expect(shown(tester), ['2']);
  });

  testWidgets('二层删章弹窗确认前同步冲刷收藏变更，不删除已筛出的本地章节', (tester) async {
    final chapter = Directory('${manager.path}/1/ch1')..createSync();
    final page = File('${chapter.path}/1.png')..writeAsBytesSync([1, 2, 3]);
    await manager.add(
      comic(
        '1',
        'Visible',
        chapters: const ComicChapters({'ch1': 'Chapter 1'}),
      ),
    );
    final favorites = await mountLibrary(tester);
    favorites.addComic('Saved', favorite('1'));
    await filter(tester, 'Favorited');
    await openSelectionAction(tester, 'Delete');
    await tester.tap(find.text('Delete Chapters'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chapter 1'));
    await tester.pumpAndSettle();
    final submit = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, 'Submit'))
        .onPressed!;
    final dynamic state = tester.state(find.byType(LocalComicsPage));
    expect(state.selectedComics, hasLength(1));
    favorites.deleteComicWithId('Saved', '1', ComicType.local);
    // 同一轮事件内直接确认，不给计划中的微任务机会提前刷新。
    submit();
    expect(state.selectedComics, isEmpty);
    await tester.pumpAndSettle();
    expect(find.text('Submit'), findsNothing);
    expect(shown(tester), isEmpty);
    expect(manager.find('1', ComicType.local)!.downloadedChapters, ['ch1']);
    expect(page.readAsBytesSync(), [1, 2, 3]);
  });

  for (final chaptersOnly in [false, true]) {
    testWidgets('右键删除弹窗期间移除最后一个收藏，确认后保留书库和文件 (chaptersOnly=$chaptersOnly)', (
      tester,
    ) async {
      final chapter = Directory('${manager.path}/1/ch1')..createSync();
      final page = File('${chapter.path}/1.png')..writeAsBytesSync([1, 2, 3]);
      await manager.add(
        comic(
          '1',
          'Visible',
          chapters: const ComicChapters({'ch1': 'Chapter 1'}),
        ),
      );
      final favorites = await mountLibrary(tester);
      favorites.addComic('Saved', favorite('1'));
      await filter(tester, 'Favorited');
      final click = await tester.startGesture(
        tester.getCenter(find.text('Visible')),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryButton,
      );
      await tester.pump();
      await click.up();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(find.text('Delete Chapters'), findsOneWidget);
      if (chaptersOnly) {
        await tester.tap(find.text('Delete Chapters'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Chapter 1'));
        await tester.pumpAndSettle();
      }
      final confirm = find.widgetWithText(
        FilledButton,
        chaptersOnly ? 'Submit' : 'Confirm',
      );
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
      favorites.deleteComicWithId('Saved', '1', ComicType.local);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(confirm, findsNothing);
      expect(find.text('Delete Chapters'), findsNothing);
      expect(shown(tester), isEmpty);
      expect(manager.find('1', ComicType.local)!.downloadedChapters, ['ch1']);
      expect(page.readAsBytesSync(), [1, 2, 3]);
    });
  }

  testWidgets('多选删章部分成功重建作品实例，保留失败章勾选并可原地重试', (tester) async {
    final removable = Directory('${manager.path}/1/ok')..createSync();
    // 先用普通文件占据章节目录路径，使第一次提交只删除 ok。
    final blocked = File('${manager.path}/1/blocked')
      ..writeAsStringSync('keep');
    await manager.add(
      comic(
        '1',
        'Visible',
        chapters: const ComicChapters({
          'ok': 'Chapter 1',
          'blocked': 'Chapter 2',
        }),
      ),
    );
    final favorites = await mountLibrary(tester);
    favorites.addComic('Saved', favorite('1'));
    await filter(tester, 'Favorited');
    await openSelectionAction(tester, 'Delete');
    await tester.tap(find.text('Delete Chapters'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chapter 1'));
    await tester.tap(find.text('Chapter 2'));
    await tester.pump();
    final dynamic state = tester.state(find.byType(LocalComicsPage));
    LocalComic selected() =>
        (state.selectedComics as Map).keys.single as LocalComic;
    final original = selected();

    Future<void> submitAndWait() async {
      final committed = Completer<void>();
      void onChanged() {
        if (!committed.isCompleted) committed.complete();
      }

      manager.addListener(onChanged);
      try {
        await tester.tap(find.text('Submit'));
        await runWidgetIo(tester, () => committed.future);
        await tester.pumpAndSettle();
      } finally {
        manager.removeListener(onChanged);
      }
    }

    await submitAndWait();
    expect(removable.existsSync(), isFalse);
    expect(blocked.readAsStringSync(), 'keep');
    expect(find.text('Success: 1, Failed: 1'), findsOneWidget);
    expect(find.text('Chapter 1'), findsNothing);
    expect(
      tester
          .widget<CheckboxListTile>(
            find.widgetWithText(CheckboxListTile, 'Chapter 2'),
          )
          .value,
      isTrue,
    );
    expect(selected(), isNot(same(original)));
    expect(selected().downloadedChapters, ['blocked']);
    blocked.deleteSync();
    final restored = Directory(blocked.path)..createSync();
    await submitAndWait();
    expect(restored.existsSync(), isFalse);
    expect(manager.find('1', ComicType.local), isNull);
    expect(find.text('Submit'), findsNothing);
    expect(state.selectedComics, isEmpty);
  });

  testWidgets('未收藏筛选下批量加夹逐本通知，仅扫描一次并清空失效选择', (tester) async {
    late _FavoriteIndexProbe index;
    final favorites = await mountLibrary(
      tester,
      probe: (manager) => index = _FavoriteIndexProbe(manager),
    );
    await filter(tester, 'Not favorited');
    await openSelectionAction(tester, 'Add to favorites', all: true);
    await tester.tap(find.text('Saved'));
    await tester.pumpAndSettle();
    final dynamic state = tester.state(find.byType(LocalComicsPage));
    expect(state.selectedComics, hasLength(2));
    var notifications = 0;
    void count() => notifications++;
    favorites.addListener(count);
    index.lookups = 0;
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    favorites.removeListener(count);
    expect(notifications, 2);
    expect(index.lookups, 2, reason: '两次通知合并后仅对两本作品各查询一次');
    expect(
      favorites.getFolderComics('Saved').map((item) => item.id),
      unorderedEquals(['1', '2']),
    );
    expect(shown(tester), isEmpty);
    expect(state.selectedComics, isEmpty);
    expect(state.multiSelectMode, isFalse);
  });

  testWidgets('收藏状态与书库分类、标签、关键词组合，清空搜索保留筛选', (tester) async {
    final id = manager.createComicCategory('Shelf')!;
    manager.moveComicsToCategory([manager.find('1', ComicType.local)!], id);
    manager.updateImportedMetadata('1', tags: ['Mystery'], author: '');
    final favorites = await mountLibrary(tester);
    favorites.addComic('Saved', favorite('1'));
    favorites.addComic('Saved', favorite('2'));
    await filter(tester, 'Favorited');
    await tester.tap(find.text('All Comics'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Shelf'));
    await tester.pumpAndSettle();
    expect(shown(tester), ['1']);
    await tester.tap(find.text('Tags'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckboxListTile, 'Mystery'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Blocked');
    await tester.pumpAndSettle();
    expect(shown(tester), isEmpty);
    await tester.enterText(find.byType(TextField), 'Vis');
    await tester.pumpAndSettle();
    expect(shown(tester), ['1']);
    await filter(tester, 'Not favorited');
    expect(shown(tester), isEmpty);
    await tester.tap(find.byTooltip('Clear'));
    await tester.pumpAndSettle();
    expect(shown(tester), isEmpty);
    await filter(tester, 'All');
    expect(shown(tester), ['1']);
    expect(favorites.getFolderComics('Saved'), hasLength(2));
  });

  testWidgets('窄屏与宽屏大字号下三态筛选均可操作', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 900);
    addTearDown(tester.view.reset);
    await mountLibrary(tester, scale: 2);
    await filter(tester, 'Not favorited');
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(1100, 900);
    await tester.pumpAndSettle();
    await filter(tester, 'Favorited');
    expect(shown(tester), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'selection stays limited to visible identities across refresh and filtering',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          home: const LocalComicsPage(),
        ),
      );
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(LocalComicsPage));
      state.selectAll();
      await tester.pump();
      expect((state.selectedComics as Map).keys.map((item) => item.id), ['1']);
      state.invertSelection();
      expect(state.selectedComics, isEmpty);
      state.selectAll();
      await manager.add(comic('1', 'Updated'));
      await tester.pump();
      expect((state.selectedComics as Map).keys.single.title, 'Updated');
      appdata.settings['blockedWords'] = ['Blocked', 'Updated'];
      await tester.pump();
      expect(state.selectedComics, isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a refreshed selection invalidates an already-open delete confirmation',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          home: const LocalComicsPage(),
        ),
      );
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(LocalComicsPage));
      state.selectAll();
      final menu = state.buildMultiSelectMenu() as MenuButton;
      menu.entries.first.onClick();
      await tester.pumpAndSettle();
      await manager.add(comic('1', 'Updated'));
      await tester.pump();
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(manager.find('1', ComicType.local), isNotNull);
      expect(Directory('${manager.path}/1').existsSync(), isTrue);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('删除部分失败时显示原因并保留失败的选择供重试', (tester) async {
    final retry = comic('3', 'Retry me');
    final shared = comic('4', 'Blocked folder reference', directory: '3');
    Directory(retry.baseDir).createSync();
    File('${manager.path}/1/cover.png').copySync('${retry.baseDir}/cover.png');
    await manager.add(retry);
    await manager.add(shared);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: const LocalComicsPage(),
      ),
    );
    await tester.pumpAndSettle();
    final dynamic state = tester.state(find.byType(LocalComicsPage));
    state.selectAll();
    await tester.pump();

    Future<void> deleteSelection(String deletedId) async {
      final menu = state.buildMultiSelectMenu() as MenuButton;
      menu.entries.first.onClick();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove local favorite and history'));
      final removed = Completer<void>();
      void onChanged() {
        if (!removed.isCompleted &&
            manager.find(deletedId, ComicType.local) == null) {
          removed.complete();
        }
      }

      manager.addListener(onChanged);
      try {
        await tester.tap(find.text('Confirm'));
        await runWidgetIo(tester, () => removed.future);
        await tester.pumpAndSettle();
      } finally {
        manager.removeListener(onChanged);
      }
    }

    await deleteSelection('1');
    expect(find.text('Success: 1, Failed: 1'), findsOneWidget);
    expect(
      find.text('Retry me\nAnother comic uses this folder.'),
      findsOneWidget,
    );
    expect((state.selectedComics as Map).keys.map((item) => item.id), ['3']);
    expect(Directory('${manager.path}/1').existsSync(), isFalse);
    expect(Directory(retry.baseDir).existsSync(), isTrue);
    expect(manager.find(shared.id, shared.comicType), isNotNull);

    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    manager.removeComic(shared);
    await tester.pump();
    await deleteSelection(retry.id);
    expect((state.selectedComics as Map).keys, isEmpty);
    expect(Directory(retry.baseDir).existsSync(), isFalse);
    await tester.pumpWidget(const SizedBox());
  });
}
