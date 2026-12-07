import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';

import '../../widget_test_io.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late LocalManager manager;
  LocalComic comic(String id, String title, {String? directory}) => LocalComic(
    id: id,
    title: title,
    subtitle: '',
    tags: const [],
    directory: directory ?? id,
    chapters: null,
    cover: 'cover.png',
    comicType: ComicType.local,
    downloadedChapters: const [],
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
