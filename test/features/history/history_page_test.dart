import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorites_manager.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/app_page_route.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/modern_theme.dart';

import '../../widget_test_io.dart';

void main() {
  group('HistoryPage', () {
    late HistoryManager? previousHistory;
    late _HistoryManager manager;

    setUp(() {
      previousHistory = HistoryManager.cache;
      manager = _HistoryManager();
      HistoryManager.cache = manager;
    });

    tearDown(() {
      HistoryManager.cache = previousHistory;
      manager.dispose();
    });

    testWidgets('历史画廊独立记忆列数，只收藏可见记录并保留同编号的原始来源', (tester) async {
      final original = Map<String, dynamic>.from(appdata.toJson()['settings']);
      final previous = LocalFavoritesManager.cache;
      final root = Directory.systemTemp.createTempSync('history-gallery-');
      String? previousPath;
      try {
        previousPath = App.dataPath;
      } on Error {
        // 本套件不启动应用，首次运行时还没有数据目录。
      }
      App.dataPath = root.path;
      LocalFavoritesManager.cache = null;
      final favorites = LocalFavoritesManager();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await runWidgetIo(tester, () => appdata.saveData(false));
        await favorites.waitForPendingReads();
        favorites.close();
        LocalFavoritesManager.cache = previous;
        appdata.settings.replaceAll(original);
        App.dataPath = previousPath ?? Directory.systemTemp.path;
        root.deleteSync(recursive: true);
      });
      await runWidgetIo(tester, favorites.init);
      favorites.createFolder('Saved');
      appdata.settings['favoritesGalleryColumns'] = 2;
      appdata.settings['blockedWords'] = ['hidden'];
      appdata.settings['showDetailedReadingProgress'] = false;
      for (final type in [0, 101, 202, 303]) {
        manager.records.add(
          History.fromMap({
            'id': '42',
            'title': type == 303 ? 'hidden' : 'Story $type',
            'type': type,
            'ep': 2,
            'page': 7,
            'time': 1234,
          }),
        );
      }
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          home: const HistoryPage(),
        ),
      );
      Future<void> tap(Finder finder) async {
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await tap(find.byTooltip('History display mode'));
      await tap(find.text('Gallery'));
      await tap(find.byTooltip('History display mode'));
      await tap(find.text('4 columns'));
      expect(appdata.settings['favoritesGalleryColumns'], 2);
      expect(appdata.settings['historyGalleryColumns'], 4);
      expect(find.text('Ch. 2 · P. 7'), findsNWidgets(3));
      expect(find.text('hidden'), findsNothing);
      int? columns() => tester
          .widget<SliverGridComics>(find.byType(SliverGridComics))
          .galleryColumns;
      expect(columns(), 4);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(280, 640));
      await tester.pumpAndSettle();
      expect(columns(), lessThan(4));
      await tester.binding.setSurfaceSize(const Size(800, 640));
      await tester.pumpAndSettle();
      expect(columns(), 4);
      await tap(find.byTooltip('Multi-Select'));
      await tap(find.byTooltip('Select All'));
      await tap(find.byTooltip('Add to local favorites'));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(favorites.getFolderComics('Saved'), isEmpty);
      await tap(find.byTooltip('Add to local favorites'));
      await tap(find.text('Saved'));
      var notifications = 0;
      favorites.addListener(() => notifications++);
      await tap(find.widgetWithText(FilledButton, 'Confirm'));
      expect(notifications, 1);
      expect(favorites.counts['Saved'], 3);
      expect(favorites.isExist('42', const ComicType(101)), isTrue);
      expect(
        favorites
            .getFolderComics('Saved')
            .map((comic) => (comic.type.value, comic.id)),
        unorderedEquals([(0, '42'), (101, '42'), (202, '42')]),
      );
      expect(find.byTooltip('Multi-Select'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    for (final modern in [true, false]) {
      testWidgets('${modern ? '现代' : '经典'}阅读记录在窄屏和大字号下保持标题操作同排，收起的操作仍可用', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        for (final (width, scale) in [(390.0, 1.0), (320.0, 1.6)]) {
          tester.view.physicalSize = Size(width, 760);
          await tester.pumpWidget(
            MaterialApp(
              theme: modern
                  ? const ModernTheme().apply(ThemeData())
                  : ThemeData(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: TextScaler.linear(scale)),
                child: child!,
              ),
              home: const HistoryPage(isRoot: true),
            ),
          );
          await tester.pumpAndSettle();
          final title = tester.getRect(find.text('Reading Records'));
          expect(find.byTooltip('History display mode'), findsOneWidget);
          expect(find.byIcon(Icons.checklist), findsOneWidget);
          for (final icon in find.byType(Icon).evaluate()) {
            final rect = tester.getRect(find.byWidget(icon.widget));
            expect(rect.center.dy, closeTo(title.center.dy, 1));
            expect(rect.left, greaterThanOrEqualTo(title.right));
            expect(rect.right, lessThanOrEqualTo(width));
          }
          await tester.tap(find.byIcon(Icons.checklist));
          await tester.pumpAndSettle();
          expect(find.byIcon(Icons.playlist_add), findsOneWidget);
          expect(find.byIcon(Icons.delete_outline), findsOneWidget);
          await tester.tap(find.byIcon(Icons.close));
          await tester.pumpAndSettle();
          expect(find.text('Reading Records'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
        await tester.tap(find.byIcon(Icons.more_horiz));
        await tester.pumpAndSettle();
        expect(find.text('Reading statistics'), findsOneWidget);
        expect(find.text('Refresh All Histories'), findsOneWidget);
        await tester.tap(find.text('Clear History'));
        await tester.pumpAndSettle();
        expect(
          find.text('Clear reading history? Reading statistics will be kept.'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets(
      'inactive history tab defers and coalesces progress refreshes',
      (tester) async {
        var active = false;
        late StateSetter update;
        await tester.pumpWidget(
          MaterialApp(
            home: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return HistoryPage(isActive: active);
              },
            ),
          ),
        );
        expect(manager.queries, 0);

        for (var page = 0; page < 20; page++) {
          manager.progressChanged();
          await tester.pump();
        }
        expect(manager.queries, 0);

        update(() => active = true);
        await tester.pump();
        expect(manager.queries, 1);

        manager.progressChanged();
        await tester.pump();
        expect(manager.queries, 2);

        update(() => active = false);
        await tester.pump();
        manager.progressChanged();
        manager.progressChanged();
        await tester.pump();
        expect(manager.queries, 2);

        update(() => active = true);
        await tester.pump();
        expect(manager.queries, 3);
        update(() {});
        await tester.pump();
        expect(manager.queries, 3);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final nested in [false, true]) {
      for (final deactivateWhileCovered in [false, true]) {
        testWidgets(
          'covered history route refreshes when visible (nested=$nested, inactive=$deactivateWhileCovered)',
          (tester) async {
            final navigatorKey = GlobalKey<NavigatorState>();
            var active = true;
            late StateSetter update;
            final history = StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return HistoryPage(isActive: active);
              },
            );
            await tester.pumpWidget(
              MaterialApp(
                navigatorKey: navigatorKey,
                home: nested
                    ? Navigator(
                        onGenerateRoute: (settings) =>
                            AppPageRoute<void>(builder: (context) => history),
                      )
                    : history,
              ),
            );
            expect(manager.queries, 1);

            navigatorKey.currentState!.push(
              AppPageRoute<void>(
                builder: (context) => const Scaffold(body: Text('Reader')),
              ),
            );
            if (!nested) {
              // A progress event can arrive before the covered route rebuilds.
              manager.progressChanged();
            }
            expect(manager.queries, 1);
            await tester.pumpAndSettle();
            expect(
              find.byType(HistoryPage, skipOffstage: false),
              findsOneWidget,
            );

            for (var page = 0; page < 20; page++) {
              manager.progressChanged();
              await tester.pump();
            }
            expect(manager.queries, 1);

            if (deactivateWhileCovered) {
              update(() => active = false);
              await tester.pump();
            }
            navigatorKey.currentState!.pop();
            await tester.pumpAndSettle();
            expect(manager.queries, deactivateWhileCovered ? 1 : 2);

            if (deactivateWhileCovered) {
              update(() => active = true);
              await tester.pump();
              expect(manager.queries, 2);
            }
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox.shrink());
          },
        );
      }
    }
  });

  group('ReadingStatsSummary', () {
    testWidgets('reading stats summary keeps the tracked label on one line', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: ReadingStatsSummary(
              totalDuration: Duration(hours: 12, minutes: 36),
              comicCount: 18,
              mostReadTitle: 'A very long comic title used for compact layout',
            ),
          ),
        ),
      );

      final labelSize = tester.getSize(find.text('Comics tracked'));
      expect(labelSize.height, lessThan(24));
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('阅读统计清空需要确认，取消保留统计，确认后显示空状态', (tester) async {
    final previousHistory = HistoryManager.cache;
    final manager = _HistoryManager()
      ..statistics.add(
        const ReadingStats(
          id: 'statistics',
          type: ComicType.local,
          title: '统计漫画',
          subtitle: '作者',
          readDurationMs: 1200000,
        ),
      );
    HistoryManager.cache = manager;
    addTearDown(() {
      HistoryManager.cache = previousHistory;
      manager.dispose();
    });
    await tester.pumpWidget(const MaterialApp(home: ReadingStatsPage()));
    expect(find.text('统计漫画'), findsWidgets);
    expect(find.text('20 min'), findsWidgets);

    await tester.tap(find.byTooltip('Clear reading statistics'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.text('统计漫画'), findsWidgets);
    expect(manager.statistics.single.readDurationMs, 1200000);

    await tester.tap(find.byTooltip('Clear reading statistics'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    expect(find.text('No reading time recorded'), findsNWidgets(2));
    expect(find.text('0 min'), findsOneWidget);
    expect(manager.statistics, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _HistoryManager extends HistoryManager {
  _HistoryManager() : super.create();

  int queries = 0;
  final records = <History>[];
  final statistics = <ReadingStats>[];

  @override
  List<ReadingStats> getAllByReadDuration() => statistics;

  @override
  int getTotalReadDurationMs() =>
      statistics.fold(0, (total, item) => total + item.readDurationMs);

  @override
  int countWithReadDuration() => statistics.length;

  @override
  Future<void> clearReadingStatistics() async {
    statistics.clear();
    notifyListeners();
  }

  @override
  List<History> getAll() {
    queries++;
    return List.of(records);
  }

  void progressChanged() => notifyListeners();
}
