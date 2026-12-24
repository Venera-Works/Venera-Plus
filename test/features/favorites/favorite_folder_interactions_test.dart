import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/features/favorites/favorites_manager.dart';
import 'package:venera_plus/features/favorites/favorites_page.dart';
import 'package:venera_plus/features/favorites/local_favorites_page.dart';
import 'package:venera_plus/features/favorites/reading_favorites_view.dart';
import 'package:venera_plus/features/favorites/side_bar.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/sync_records.dart';

import '../../widget_test_io.dart';

const _parent = 'Reading';
const _longName = 'A remarkably long title for a favorites folder';
const _shortName = 'Short';

void main() {
  late LocalFavoritesManager manager;
  late LocalFavoritesManager? previousManager;
  late Directory data;
  late Map<String, dynamic> previousSettings;
  late String? previousDataPath;

  setUp(() async {
    try {
      previousDataPath = App.dataPath;
    } on Error {
      previousDataPath = null;
    }
    previousSettings = Map<String, dynamic>.from(appdata.toJson()['settings']);
    appdata.settings['language'] = 'en-US';
    data = Directory.systemTemp.createTempSync('favorite-folder-interactions-');
    App.dataPath = data.path;
    previousManager = LocalFavoritesManager.cache;
    LocalFavoritesManager.cache = null;
    manager = LocalFavoritesManager();
    await manager.init(reconcileReadingBinding: false);
    manager.createFolder(_parent);
    manager.createFolder(_shortName);
    manager.createSubfolder(_longName, manager.getFolderId(_parent)!);
  });

  tearDown(() async {
    await manager.waitForPendingReads();
    manager.close();
    LocalFavoritesManager.cache = previousManager;
    appdata.settings.replaceAll(previousSettings);
    App.dataPath = previousDataPath ?? Directory.systemTemp.path;
    data.deleteSync(recursive: true);
  });

  Future<void> mount(
    WidgetTester tester,
    Widget page, {
    double scale = 1,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 720);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(body: page),
      ),
    );
    await tester.pumpAndSettle();
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  }

  LocalFavoritesPage folderPage(
    String name, {
    ValueChanged<String>? onChange,
  }) => LocalFavoritesPage(
    folder: name,
    showFolders: () {},
    onFolderSelected: (_, folder) => onChange?.call(folder!),
    updateFolderList: () {},
  );

  testWidgets('隐藏收藏侧栏不可聚焦，弹出的抽屉与宽屏常驻侧栏可以聚焦', (tester) async {
    final previous = Map<String, dynamic>.of(appdata.implicitData);
    addTearDown(() => appdata.implicitData = previous);
    appdata.implicitData['favoriteFolder'] = {
      'name': _parent,
      'isNetwork': false,
    };
    await mount(tester, const FavoritesPage());
    Finder search(Finder sidebar) =>
        find.descendant(of: sidebar, matching: find.byIcon(Icons.search));
    final sidebars = find.byType(FavoritesFolderSidebar, skipOffstage: false);
    Future<void> check(Finder target, bool visible) async {
      final node = Focus.of(tester.element(search(target)));
      expect(node.canRequestFocus, visible);
      expect(node.enclosingScope!.traversalDescendants.contains(node), visible);
      node.requestFocus();
      await tester.pump();
      expect(node.hasFocus, visible);
    }

    await check(sidebars, false);
    await tester.tap(find.byTooltip('Folders'));
    await tester.pumpAndSettle();
    expect(sidebars, findsNWidgets(2));
    await check(sidebars.last, true);
    App.rootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    await check(sidebars, false);
    tester.view.physicalSize = const Size(1000, 720);
    await tester.pumpAndSettle();
    await check(sidebars, true);
    tester.view.physicalSize = const Size(320, 720);
    await tester.pumpAndSettle();
    await check(sidebars, false);
  });

  testWidgets(
    'rename prefills and selects the original name and preserves the folder ID',
    (tester) async {
      var name = _longName;
      var selections = 0;
      final originalId = manager.getFolderId(name);
      await mount(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            return folderPage(
              name,
              onChange: (value) => setState(() {
                selections++;
                name = value;
              }),
            );
          },
        ),
      );
      Future<void> openRename() async {
        await tester.tap(find.byTooltip('more'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Rename'));
        await tester.pumpAndSettle();
      }

      await openRename();
      final field = find.byType(TextField);
      final controller = tester.widget<TextField>(field).controller!;
      expect(controller.text, _longName);
      expect(
        controller.selection,
        TextSelection(baseOffset: 0, extentOffset: _longName.length),
      );

      final confirm = find.widgetWithText(FilledButton, 'Confirm');
      await tester.tap(confirm);
      await tester.pump();
      void listener() {}
      controller.addListener(listener);
      controller.removeListener(listener);
      await tester.pumpAndSettle();
      expect(field, findsNothing);
      expect(selections, 0);
      expect(manager.getFolderId(_longName), originalId);
      expect(() => controller.addListener(listener), throwsFlutterError);

      await openRename();
      await tester.enterText(field, '  \u3000 ');
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(find.text('Folder name cannot be empty'), findsOneWidget);

      await tester.enterText(field, '  ${_shortName.toUpperCase()}  ');
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(find.text('Folder already exists'), findsOneWidget);
      expect(manager.getFolderId(_longName), originalId);

      await tester.enterText(field, '  Renamed  ');
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(manager.getFolderId('Renamed'), originalId);
      expect(
        manager.folders.singleWhere((folder) => folder.id == originalId).path,
        'Reading / Renamed',
      );
      expect(find.text('Renamed'), findsOneWidget);
      expect(selections, 1);
    },
  );

  testWidgets(
    'rename rejects a folder replaced by sync with the same name and a new ID',
    (tester) async {
      final originalId = manager.getFolderId(_longName)!;
      var selections = 0;
      await mount(tester, folderPage(_longName, onChange: (_) => selections++));
      await tester.tap(find.byTooltip('more'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rename'));
      await tester.pumpAndSettle();

      const replacementId = 'replacement-from-sync';
      final records = manager.exportSyncRecords();
      final original = records.remove(syncRecordKey('folder', [originalId]))!;
      records[syncRecordKey('folder', [replacementId])] = original;
      await runWidgetIo(tester, () async {
        manager.applySyncRecords(records);
        await manager.waitForPendingReads();
      });
      await tester.pumpAndSettle();
      expect(manager.getFolderNameById(originalId), isNull);
      expect(manager.getFolderId(_longName), replacementId);

      await tester.enterText(find.byType(TextField), 'Wrong folder rename');
      await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
      await tester.pumpAndSettle();
      expect(
        find.text('This favorite folder has changed. Reopen it and try again.'),
        findsOneWidget,
      );
      expect(manager.getFolderId(_longName), replacementId);
      expect(manager.getFolderId('Wrong folder rename'), isNull);
      expect(selections, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'dismissing a busy input dialog disposes its controller with the route',
    (tester) async {
      final completion = Completer<Object?>();
      await mount(
        tester,
        Builder(
          builder: (context) {
            return FilledButton(
              onPressed: () => showInputDialog(
                context: context,
                title: 'Input',
                initialValue: 'value',
                onConfirm: (_) => completion.future,
              ),
              child: const Text('Open input'),
            );
          },
        ),
      );
      await tester.tap(find.text('Open input'));
      await tester.pumpAndSettle();
      final controller = tester
          .widget<TextField>(find.byType(TextField))
          .controller!;
      await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
      await tester.pump();
      App.rootNavigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(() => controller.addListener(() {}), throwsFlutterError);
      completion.complete(null);
      await tester.pumpAndSettle();
      expect(find.text('Open input'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final scale in [1.0, 2.0]) {
    testWidgets('folder titles fit two lines at 320px and ${scale}x scale', (
      tester,
    ) async {
      await mount(tester, folderPage(_longName), scale: scale);
      _checkTitle(tester, _longName, lines: 2, scale: scale);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: Stack(
              children: [
                FavoritesFolderSidebar(
                  selectedFolder: _longName,
                  isNetworkSelected: false,
                  onFolderSelected: (_, _) {},
                ),
                const Align(
                  alignment: Alignment.bottomRight,
                  child: ReadingFavoritesMenuButton(),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      _checkTitle(tester, _shortName, lines: 1, scale: scale);
      // The sidebar title is centered in the same-height row as the short name.
      final shortRow = tester.getRect(
        find
            .ancestor(of: find.text(_shortName), matching: find.byType(Row))
            .first,
      );
      expect(
        tester.getCenter(find.text(_shortName)).dy,
        closeTo(shortRow.center.dy, 1),
      );
      _checkTitle(tester, _longName, lines: 2, scale: scale);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('more').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Folders'));
      await tester.pumpAndSettle();
      _checkTitle(tester, '$_parent / $_longName', lines: 2, scale: scale);
      expect(tester.takeException(), isNull);
    });
  }
}

void _checkTitle(
  WidgetTester tester,
  String name, {
  required int lines,
  required double scale,
}) {
  final finder = find.text(name).hitTestable();
  final text = tester.widget<Text>(finder);
  expect(text.maxLines, 2);
  expect(text.overflow, TextOverflow.ellipsis);
  final paragraph = tester.renderObject<RenderParagraph>(finder);
  expect(paragraph.textScaler.scale(14), 14 * scale);
  final boxes = paragraph.getBoxesForSelection(
    TextSelection(baseOffset: 0, extentOffset: name.length),
  );
  expect(boxes.map((box) => box.top).toSet(), hasLength(lines));
  for (final box in boxes) {
    expect(box.top, greaterThanOrEqualTo(0));
    expect(box.bottom, lessThanOrEqualTo(paragraph.size.height + 1));
  }
}
