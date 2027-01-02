import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/image_favorites/image_favorites_page.dart';
import 'package:venera_plus/foundation/modern_theme.dart';
import 'package:venera_plus/foundation/translations.dart';

import '../../support/sqlite.dart';

class _History extends HistoryManager {
  _History(this.imageFavoritesDatabase) : super.create();

  @override
  final Database imageFavoritesDatabase;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final skip = !isSqliteAvailable();

  Future<void> open(WidgetTester tester, double width) async {
    final saved = HistoryManager.cache;
    final database = sqlite3.openInMemory();
    HistoryManager.cache = _History(database);
    ImageFavoriteManager().init();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 800);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      HistoryManager.cache = saved;
      database.close();
      tester.view.reset();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: const ModernTheme().apply(ThemeData()),
        home: const Scaffold(body: ImageFavoritesPage(isRoot: true)),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('现代单页收藏普通和多选工具栏各自成组，退出后仍可搜索', (tester) async {
    await open(tester, 1440);
    final toolbar = find.byWidgetPredicate(
      (w) => w is Material && w.shape is StadiumBorder,
    );
    final colors = Theme.of(
      tester.element(find.byType(ImageFavoritesPage)),
    ).colorScheme;
    void checkGroup(List<IconData> icons, Color color) {
      expect(tester.widget<Material>(toolbar).color, color);
      for (final icon in icons) {
        expect(
          find.descendant(of: toolbar, matching: find.byIcon(icon)),
          findsOneWidget,
        );
      }
    }

    checkGroup([
      Icons.search,
      Icons.sort_rounded,
      Icons.checklist,
    ], colors.surfaceContainer);
    await tester.tap(find.byIcon(Icons.checklist));
    await tester.pumpAndSettle();
    checkGroup([
      Icons.select_all,
      Icons.deselect,
      Icons.delete_outline,
    ], colors.primaryContainer);
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.delete_outline),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.search));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'test');
    await tester.pump();
    expect(find.text('test'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, skip: skip);

  testWidgets('单页收藏窄屏可从更多进入多选，未选择时删除菜单保持禁用', (tester) async {
    await open(tester, 200);
    final more = find.byIcon(Icons.more_horiz);
    expect(find.byIcon(Icons.search).hitTestable(), findsOneWidget);
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Multi-Select'.tl));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.close).hitTestable(), findsOneWidget);
    await tester.tap(more);
    await tester.pumpAndSettle();
    final delete = find.ancestor(
      of: find.text('Delete'.tl),
      matching: find.byType(PopupMenuItem<VoidCallback>),
    );
    expect(tester.widget<PopupMenuItem<VoidCallback>>(delete).enabled, isFalse);
    await tester.tapAt(const Offset(12, 700));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.search), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, skip: skip);
}
