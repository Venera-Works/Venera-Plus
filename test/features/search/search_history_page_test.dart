import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorites_manager.dart';
import 'package:venera_plus/features/search/search.dart';
import 'package:venera_plus/features/settings/explore_settings.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/search_history.dart';
import 'package:venera_plus/routing/comic_source_switch.dart';

import '../../widget_test_io.dart';

void main() {
  late Directory directory;
  late Map<String, dynamic> previousSettings;
  late List<String> previousKeywords;
  late List<SearchHistoryEntry> previousEntries;
  late String? previousDataPath;
  late String? previousCachePath;
  final installed = <String>[];
  final messages = <String>[];

  setUp(() {
    previousDataPath = _path();
    previousCachePath = _path(cache: true);
    directory = Directory.systemTemp.createTempSync('search-history-widget-');
    App.dataPath = directory.path;
    App.cachePath = directory.path;
    previousSettings = Map<String, dynamic>.from(appdata.toJson()['settings']);
    previousKeywords = appdata.fullSearchHistory;
    previousEntries = List.of(appdata.searchHistoryEntries);
    appdata.setFullSearchHistory([]);
    appdata.searchHistoryEntries.clear();
    appdata.settings['language'] = 'en-US';
    appdata.settings['comicListDisplayMode'] = 'paging';
    appdata.settings['comicDisplayMode'] = 'detailed';
    appdata.settings['comicTileScale'] = 1.0;
    appdata.settings['blockedWords'] = <String>[];
    appdata.settings['blockedWordRules'] = <String, dynamic>{};
    appdata.settings['searchSources'] = <String>[];
    appdata.settings['aggregateSearchMode'] = 'all';
    appdata.settings['aggregateSources'] = null;
    appdata.settings['searchShortcuts'] = <Map<String, dynamic>>[];
    appdata.settings['defaultSearchTarget'] = '';
    appdata.settings['autoAddLanguageFilter'] = 'none';
    appdata.settings['searchHistoryDisplayMode'] = 'detailed';
    messages.clear();
    configureComicWidgets();
    registerShowMessageHandler((_, message) => messages.add(message));
  });

  tearDown(() {
    for (final key in installed) {
      ComicSourceManager().remove(key);
    }
    installed.clear();
    configureComicWidgets();
    registerShowMessageHandler((_, _) {});
    appdata.setFullSearchHistory(previousKeywords);
    appdata.searchHistoryEntries
      ..clear()
      ..addAll(previousEntries);
    previousSettings.forEach((key, value) => appdata.settings[key] = value);
    App.dataPath = previousDataPath ?? Directory.systemTemp.path;
    App.cachePath = previousCachePath ?? Directory.systemTemp.path;
    directory.deleteSync(recursive: true);
  });

  ComicSource install(String key, SearchPageData data) {
    final source = _source(key, data);
    ComicSourceManager().add(source);
    installed.add(key);
    appdata.settings['searchSources'] = List<String>.of(installed);
    return source;
  }

  Future<void> mount(WidgetTester tester, Widget page) async {
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: Scaffold(body: page),
      ),
    );
    await _frames(tester);
  }

  void testSearchPage(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      try {
        await body(tester);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await runWidgetIo(tester, () => appdata.saveData(false));
      }
    });
  }

  Future<Map<String, dynamic>> readAggregateSnapshot(
    WidgetTester tester,
    List<String> expected, {
    String filename = 'appdata.json',
  }) async {
    final file = File('${directory.path}/$filename');
    late Map<String, dynamic> snapshot;
    await runWidgetIo(tester, () async {
      // Wait for the shared write queue without saving either settings snapshot.
      await appdata.writeImplicitData();
      snapshot = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    });
    expect(snapshot['settings']['aggregateSources'], expected);
    return snapshot;
  }

  test('aggregate target defaults, initialization and availability', () async {
    final data = SearchPageData(const [], null, null);
    install('alpha', data);
    install('beta', data);
    appdata.settings.remove('aggregateSearchMode');
    appdata.settings.remove('aggregateSources');
    Iterable<String> keys() =>
        aggregateSearchTargets().map((target) => target.key);
    expect(appdata.settings['aggregateSearchMode'], 'all');
    expect(keys(), ['alpha', 'beta']);
    expect(appdata.settings['aggregateSources'], isNull);

    appdata.settings['aggregateSearchMode'] = 'subset';
    initializeAggregateSearchSources();
    expect(appdata.settings['aggregateSources'], ['alpha', 'beta']);
    expect(keys(), ['alpha', 'beta']);
    install('gamma', data);
    ComicSourceManager().remove('alpha');
    expect(keys(), ['beta']);
    expect(enabledSearchTargets().map((target) => target.key), [
      'beta',
      'gamma',
    ]);

    appdata.settings['aggregateSources'] = <String>[];
    initializeAggregateSearchSources();
    expect(keys(), isEmpty);
    expect(appdata.settings['aggregateSources'], isEmpty);
    appdata.settings['aggregateSearchMode'] = 'all';
    expect(keys(), ['beta', 'gamma']);
    await appdata.saveData(false);
  });

  testSearchPage('搜索设置显示临时回退来源，自选范围即时作用于聚合搜索', (tester) async {
    final data = SearchPageData(const [], null, null);
    install('alpha', data);
    install('beta', data);
    appdata.settings['defaultSearchTarget'] = 'beta';
    appdata.settings['searchSources'] = ['alpha'];
    appdata.settings['aggregateSearchMode'] = 'subset';
    appdata.settings['aggregateSources'] = ['beta', 'alpha'];
    await mount(tester, const ExploreSettings());
    final target = find.widgetWithText(Select, 'Default Search Target');
    expect(
      tester.widget<Select>(target).current,
      'Automatic (first available) · alpha',
    );
    expect(appdata.settings['defaultSearchTarget'], 'beta');
    appdata.settings['searchSources'] = ['alpha', 'beta'];
    await _frames(tester);
    expect(tester.widget<Select>(target).current, 'beta');
    await tester.tap(find.text('Default Search Target'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Automatic (first available)').hitTestable());
    await tester.pumpAndSettle();
    expect(appdata.settings['defaultSearchTarget'], isNull);

    final subset = find.text('Selected sources');
    await tester.ensureVisible(subset);
    await tester.tap(subset);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilterChip, 'beta'));
    await _frames(tester);
    expect(aggregateSearchTargets().map((source) => source.key), ['alpha']);
    await readAggregateSnapshot(tester, ['alpha']);
    await tester.tap(find.text('Deselect All'));
    await _frames(tester);
    expect(aggregateSearchTargets(), isEmpty);
    expect(
      find.text('Please select at least one search source').hitTestable(),
      findsOneWidget,
    );
    await readAggregateSnapshot(tester, []);
    await tester.tap(find.text('Select All'));
    await _frames(tester);
    expect(aggregateSearchTargets().map((source) => source.key), [
      'alpha',
      'beta',
    ]);
    expect(tester.takeException(), isNull);
  });

  testSearchPage(
    'custom aggregate choices persist and filter actual requests',
    (tester) async {
      final requested = <(String, String)>[];
      for (final key in ['alpha', 'beta']) {
        install(
          key,
          SearchPageData(const [], (word, page, options) async {
            requested.add((key, word));
            return Res(_comics(key, page, count: 1), subData: 1);
          }, null),
        );
      }
      await mount(tester, const ExploreSettings());
      final scope = find.widgetWithText(
        SelectSetting,
        'Aggregated search scope',
      );
      await tester.ensureVisible(scope);
      tester
          .widget<Select>(
            find.descendant(of: scope, matching: find.byType(Select)),
          )
          .onTap!(1);
      await _frames(tester);
      expect(appdata.settings['aggregateSources'], ['alpha', 'beta']);

      await mount(tester, const SearchPage());
      final aggregate = find.descendant(
        of: find.widgetWithText(ListTile, 'Aggregated Search'),
        matching: find.byType(Checkbox),
      );
      Finder chip(String name) => find.widgetWithText(FilterChip, name);
      Future<void> submit(String keyword) async {
        await tester.enterText(find.byType(TextField).first, keyword);
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await _frames(tester);
      }

      expect(chip('alpha'), findsNothing);
      expect(find.text('Deselect All'), findsNothing);
      await tester.tap(aggregate);
      await _frames(tester);
      expect(tester.widget<FilterChip>(chip('alpha')).selected, isTrue);
      await tester.tap(find.text('Deselect All'));
      await _frames(tester);
      expect(appdata.settings['aggregateSources'], isEmpty);
      await submit('empty subset');
      expect(messages, contains('Please select at least one search source'));
      expect(find.byType(AggregatedSearchPage), findsNothing);
      expect(requested, isEmpty);

      await tester.tap(aggregate);
      await _frames(tester);
      expect(chip('alpha'), findsNothing);
      await submit('ordinary search');
      expect(requested, [('alpha', 'ordinary search')]);
      App.rootNavigatorKey.currentState!.pop();
      await _frames(tester);

      await tester.tap(aggregate);
      await _frames(tester);
      expect(tester.widget<FilterChip>(chip('alpha')).selected, isFalse);
      await tester.tap(find.text('Select All'));
      await _frames(tester);
      await tester.tap(chip('alpha'));
      await _frames(tester);
      expect(appdata.settings['aggregateSources'], ['beta']);
      expect(enabledSearchTargets().map((target) => target.key), [
        'alpha',
        'beta',
      ]);

      // The write comes from changing the chip, before submitting any search.
      await readAggregateSnapshot(tester, ['beta']);

      await submit('only beta');
      expect(find.byType(AggregatedSearchPage), findsOneWidget);
      expect(requested, [('alpha', 'ordinary search'), ('beta', 'only beta')]);
      expect(find.text('alpha page 1 comic 0'), findsNothing);
      expect(find.text('beta page 1 comic 0'), findsOneWidget);
    },
  );

  testSearchPage(
    'editing and syncing an aggregate subset retains unavailable keys',
    (tester) async {
      final data = SearchPageData(const [], null, null);
      install('alpha', data);
      install('beta', data);
      appdata.settings['defaultSearchTarget'] = '_aggregated_';
      await runWidgetIo(
        tester,
        () => appdata.syncData({
          'settings': {
            'aggregateSearchMode': 'subset',
            'aggregateSources': ['alpha', 'remote'],
          },
        }),
      );
      await mount(tester, const SearchPage());
      Finder chip(String name) => find.widgetWithText(FilterChip, name);
      expect(chip('remote'), findsNothing);
      expect(tester.widget<FilterChip>(chip('beta')).selected, isFalse);

      await tester.tap(chip('beta'));
      await _frames(tester);
      expect(appdata.settings['aggregateSources'], ['alpha', 'remote', 'beta']);
      await readAggregateSnapshot(tester, ['alpha', 'remote', 'beta']);

      await tester.tap(chip('beta'));
      await _frames(tester);
      expect(appdata.settings['aggregateSources'], ['alpha', 'remote']);
      await readAggregateSnapshot(tester, ['alpha', 'remote']);

      await tester.tap(find.text('Select All'));
      await _frames(tester);
      final exported = await readAggregateSnapshot(tester, [
        'alpha',
        'remote',
        'beta',
      ], filename: 'syncdata.json');
      appdata.settings['aggregateSources'] = <String>[];
      await runWidgetIo(tester, () => appdata.syncData(exported));
      await _frames(tester);
      expect(appdata.settings['aggregateSources'], ['alpha', 'remote', 'beta']);
      expect(aggregateSearchTargets().map((target) => target.key), [
        'alpha',
        'beta',
      ]);

      await tester.tap(chip('alpha'));
      await _frames(tester);
      await tester.tap(chip('beta'));
      await _frames(tester);
      expect(appdata.settings['aggregateSources'], ['remote']);
      expect(aggregateSearchTargets(), isEmpty);
      await tester.tap(find.text('Deselect All'));
      await _frames(tester);
      await readAggregateSnapshot(tester, []);
      expect(appdata.settings['aggregateSources'], isEmpty);
    },
  );

  testSearchPage('分页多选保留跨页勾选，屏蔽项不入选，同一漫画只收藏一次', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final previousManager = LocalFavoritesManager.cache;
    LocalFavoritesManager.cache = null;
    final manager = LocalFavoritesManager();
    addTearDown(() async {
      await manager.waitForPendingReads();
      manager.close();
      LocalFavoritesManager.cache = previousManager;
    });
    await runWidgetIo(tester, manager.init);
    manager.createFolder('Parent folder');
    final parentId = manager.getFolderId('Parent folder')!;
    final subfolder = manager.createSubfolder('Search results', parentId);

    install(
      'alpha',
      SearchPageData(const [], (word, page, options) async {
        final comics = _comics('alpha', page, count: 3);
        if (page == 2) comics.add(_comics('alpha', 1, count: 1).single);
        return Res(comics, subData: 2);
      }, null),
    );
    manager.addComic(
      subfolder,
      FavoriteItem(
        id: '1-0',
        name: 'Already saved',
        coverPath: '',
        author: '',
        type: ComicType.fromKey('alpha'),
        tags: const [],
      ),
    );
    appdata.settings['blockedWords'] = ['comic 1'];
    await mount(
      tester,
      const SearchResultPage(text: 'original', sourceKey: 'alpha'),
    );
    final field = find.byType(TextField);
    await tester.enterText(field, 'original draft');
    await tester.tap(find.byTooltip('Multi-Select'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Selected 2 comics'), findsOneWidget);
    expect(find.text('alpha page 1 comic 1'), findsNothing);
    expect(
      find.ancestor(
        of: find.text('alpha page 1 comic 0'),
        matching: find.byWidgetPredicate(
          (widget) => widget is Semantics && widget.properties.selected == true,
        ),
      ),
      findsOneWidget,
    );

    for (var attempt = 0; attempt < 2; attempt++) {
      await tester.tap(find.byTooltip('Add to local favorites'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Parent folder / Search results'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
      await tester.pumpAndSettle();
    }
    expect(manager.getFolderComics('Parent folder'), isEmpty);
    final saved = manager.getFolderComics(subfolder);
    expect(saved.map((comic) => comic.id), unorderedEquals(['1-0', '1-2']));
    expect(
      saved.singleWhere((comic) => comic.id == '1-0').name,
      'Already saved',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, 'original draft');
    await tester.tap(find.byTooltip('Multi-Select'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Select All'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Next'));
    await _frames(tester);
    expect(find.byTooltip('Exit Multi-Select'), findsOneWidget);
    expect(find.text('Selected 2 comics'), findsOneWidget);
    expect(find.text('alpha page 2 comic 0'), findsOneWidget);
    await tester.tap(find.byTooltip('Select All'));
    await tester.pumpAndSettle();
    expect(find.text('Selected 4 comics'), findsOneWidget);
    expect(find.text('alpha page 2 comic 1'), findsNothing);
    await tester.tap(find.byTooltip('Add to local favorites'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Parent folder / Search results'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
    await tester.pumpAndSettle();
    expect(
      manager.getFolderComics(subfolder).map((comic) => comic.id),
      unorderedEquals(['1-0', '1-2', '2-0', '2-2']),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, 'original draft');
    expect(tester.takeException(), isNull);
  });

  testSearchPage('区间支持倒序选择，翻页重置起点，取消当页保留其余页面', (tester) async {
    install(
      'alpha',
      SearchPageData(const [], (word, page, options) async {
        return Res(_comics('alpha', page, count: 4), subData: 2);
      }, null),
    );
    await mount(
      tester,
      const SearchResultPage(text: 'story', sourceKey: 'alpha'),
    );
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    await tap(find.byTooltip('Multi-Select'));
    await tap(find.byTooltip('more'));
    await tap(find.text('Select range'));
    await tap(find.text('alpha page 1 comic 2'));
    expect(find.text('Choose range end'), findsOneWidget);
    await tap(find.text('alpha page 1 comic 0'));
    expect(find.text('Selected 3 comics'), findsOneWidget);
    await tap(find.byTooltip('more'));
    await tap(find.text('Select range'));
    await tap(find.text('alpha page 1 comic 3'));
    await tap(find.widgetWithText(FilledButton, 'Next'));
    expect(find.text('Choose range end'), findsNothing);
    await tap(find.text('alpha page 2 comic 1'));
    expect(find.text('Selected 4 comics'), findsOneWidget);
    expect(find.text('2 pages'), findsOneWidget);
    await tap(find.byTooltip('more'));
    await tap(find.text('Deselect'));
    expect(find.text('Selected 3 comics'), findsOneWidget);
    expect(find.text('1 page'), findsOneWidget);
    await tap(find.byTooltip('more'));
    await tap(find.text('Clear all selections'));
    expect(find.text('Selected 0 comics'), findsOneWidget);
  });

  testSearchPage(
    'favorite confirm rechecks synchronized blocks after the picker opens',
    (tester) async {
      final previousManager = LocalFavoritesManager.cache;
      LocalFavoritesManager.cache = null;
      final manager = LocalFavoritesManager();
      addTearDown(() async {
        await manager.waitForPendingReads();
        manager.close();
        LocalFavoritesManager.cache = previousManager;
      });
      await runWidgetIo(tester, manager.init);
      manager.createFolder('Search results');
      install(
        'alpha',
        SearchPageData(const [], (word, page, options) async {
          return Res(_comics('alpha', page, count: 2), subData: 1);
        }, null),
      );
      await mount(
        tester,
        const SearchResultPage(text: 'results', sourceKey: 'alpha'),
      );
      await tester.tap(find.byTooltip('Multi-Select'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Select All'));
      await tester.pumpAndSettle();

      Future<void> openPicker() async {
        await tester.tap(find.byTooltip('Add to local favorites'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Search results'));
        await tester.pumpAndSettle();
      }

      await openPicker();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(manager.getFolderComics('Search results'), isEmpty);
      expect(find.text('Selected 2 comics'), findsOneWidget);

      await openPicker();
      await runWidgetIo(
        tester,
        () => appdata.syncData({
          'settings': {
            'blockedWords': ['comic 1'],
          },
        }),
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
      await tester.pumpAndSettle();
      expect(
        manager.getFolderComics('Search results').map((comic) => comic.id),
        ['1-0'],
      );
      expect(find.text('Selected 1 comics'), findsOneWidget);
    },
  );

  testSearchPage(
    'system back exits multi-select before leaving the result route',
    (tester) async {
      install(
        'alpha',
        SearchPageData(const [], (word, page, options) async {
          return Res(_comics('alpha', page, count: 1), subData: 1);
        }, null),
      );
      await mount(
        tester,
        Builder(
          builder: (context) {
            return FilledButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (context) => const SearchResultPage(
                    text: 'original',
                    sourceKey: 'alpha',
                  ),
                ),
              ),
              child: const Text('Open results'),
            );
          },
        ),
      );
      await tester.tap(find.text('Open results'));
      await _frames(tester);
      await tester.enterText(find.byType(TextField), 'preserved draft');
      await tester.tap(find.byTooltip('Multi-Select'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Select All'));
      await tester.pumpAndSettle();

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(SearchResultPage), findsOneWidget);
      expect(find.byTooltip('Exit Multi-Select'), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'preserved draft',
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(SearchResultPage), findsNothing);
      expect(find.text('Open results'), findsOneWidget);
    },
  );

  testSearchPage(
    'switch-source route searches enabled non-local targets regardless of the subset',
    (tester) async {
      final requested = <String>[];
      SearchPageData data(String key) =>
          SearchPageData(const [], (word, page, options) async {
            requested.add(key);
            return Res(_comics(key, page, count: 1), subData: 1);
          }, null);
      for (final key in ['alpha', 'beta', 'disabled']) {
        install(key, data(key));
      }
      configureLocalLibrarySearch(data(localSearchTargetKey));
      addTearDown(() => configureLocalLibrarySearch(null));
      appdata.settings['searchSources'] = [
        'alpha',
        localSearchTargetKey,
        'beta',
      ];
      appdata.settings['aggregateSearchMode'] = 'subset';
      await mount(
        tester,
        Builder(
          builder: (context) {
            return FilledButton(
              onPressed: () => switchComicSource(
                context,
                id: 'current',
                sourceKey: 'alpha',
                title: 'Switch query',
              ),
              child: const Text('Switch source'),
            );
          },
        ),
      );

      for (final subset in <List<String>?>[
        [],
        [localSearchTargetKey],
        null,
      ]) {
        requested.clear();
        appdata.settings['aggregateSources'] = subset;
        await tester.tap(find.text('Switch source'));
        await _frames(tester);
        expect(find.byType(AggregatedSearchPage), findsOneWidget);
        expect(requested, unorderedEquals(['alpha', 'beta']));
        expect(find.text('alpha page 1 comic 0'), findsOneWidget);
        expect(find.text('beta page 1 comic 0'), findsOneWidget);
        expect(appdata.settings['aggregateSources'], subset);
        App.rootNavigatorKey.currentState!.pop();
        await tester.pumpAndSettle();
      }
    },
  );

  testSearchPage('continuous selection grows only as visible items load', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(400, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    appdata.settings['comicListDisplayMode'] = 'continuous';
    appdata.settings['blockedWords'] = ['comic 1'];
    final secondPage = Completer<Res<List<Comic>>>();
    install(
      'alpha',
      SearchPageData(const [], (word, page, options) async {
        if (page == 2) return secondPage.future;
        return Res(_comics('alpha', page, count: 8), subData: 2);
      }, null),
    );
    await mount(
      tester,
      const SearchResultPage(text: 'continuous', sourceKey: 'alpha'),
    );
    await tester.tap(find.byTooltip('Multi-Select'));
    await _frames(tester);
    await tester.tap(find.byTooltip('Select All'));
    await _frames(tester);
    expect(find.text('Selected 7 comics'), findsOneWidget);
    final controller = tester
        .widget<CustomScrollView>(find.byType(CustomScrollView))
        .controller!;
    controller.jumpTo(controller.position.maxScrollExtent);
    await _frames(tester);
    secondPage.complete(Res(_comics('alpha', 2, count: 4), subData: 2));
    await _frames(tester);
    expect(find.text('Selected 7 comics'), findsOneWidget);
    await tester.tap(find.byTooltip('Select All'));
    await _frames(tester);
    expect(find.text('Selected 10 comics'), findsOneWidget);
    await tester.tap(find.byTooltip('Deselect All'));
    await _frames(tester);
    expect(find.text('Selected 0 comics'), findsOneWidget);
  });

  testSearchPage('连续切源可逐级返回原结果、页码和筛选，不重复请求或写历史', (tester) async {
    final requested = <(String, String, int, String)>[];
    for (final key in ['alpha', 'beta', 'gamma']) {
      install(
        key,
        SearchPageData(_options(), (word, page, options) async {
          requested.add((key, word, page, options.single));
          return Res(_comics(key, page, count: 2), subData: 2);
        }, null),
      );
    }
    await mount(
      tester,
      const SearchResultPage(text: 'story', sourceKey: 'alpha', options: ['b']),
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Next'));
    await tester.pumpAndSettle();
    expect(find.text('alpha page 2 comic 0'), findsOneWidget);
    for (final key in ['beta', 'gamma']) {
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(OptionChip, key));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
      await tester.pumpAndSettle();
      expect(find.text('$key page 1 comic 0'), findsOneWidget);
    }
    for (final result in ['beta page 1 comic 0', 'alpha page 2 comic 0']) {
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text(result), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'story',
      );
    }
    expect(requested, [
      ('alpha', 'story', 1, 'b'),
      ('alpha', 'story', 2, 'b'),
      ('beta', 'story', 1, 'a'),
      ('gamma', 'story', 1, 'a'),
    ]);
    expect(appdata.searchHistory, ['story']);
    expect(appdata.searchHistoryEntries.map((entry) => entry.sourceKey), [
      'gamma',
      'beta',
      'alpha',
    ]);
    expect(appdata.searchHistoryEntries.last.page, 2);
    expect(appdata.searchHistoryEntries.last.options, ['b']);
  });

  testSearchPage(
    'external comic picker keeps its callback across a source change',
    (tester) async {
      final picked = <Comic>[];
      for (final key in ['alpha', 'beta']) {
        install(
          key,
          SearchPageData(const [], (word, page, options) async {
            return Res(_comics(key, page, count: 1), subData: 1);
          }, null),
        );
      }
      await mount(
        tester,
        SearchResultPage(
          text: 'pick',
          sourceKey: 'alpha',
          onComicTap: picked.add,
        ),
      );
      expect(find.byTooltip('Multi-Select'), findsNothing);
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(OptionChip, 'beta'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
      await _frames(tester);
      await tester.tap(find.text('beta page 1 comic 0'));
      expect(picked.single.sourceKey, 'beta');
      expect(find.byTooltip('Multi-Select'), findsNothing);
    },
  );

  testSearchPage('same keyword keeps independent source and option records', (
    tester,
  ) async {
    final seen = <(String, String, int, List<String>)>[];
    SearchPageData data(String key) =>
        SearchPageData(_options(), (word, page, options) async {
          seen.add((key, word, page, List.of(options)));
          return Res(_comics(key, page), subData: 1);
        }, null);
    install('alpha', data('alpha'));
    install('beta', data('beta'));
    for (final query in [('alpha', 'a'), ('alpha', 'b'), ('beta', 'a')]) {
      await mount(
        tester,
        SearchResultPage(
          key: UniqueKey(),
          text: 'same',
          sourceKey: query.$1,
          options: [query.$2],
        ),
      );
    }
    expect(seen.map((query) => (query.$1, query.$4.single)), [
      ('alpha', 'a'),
      ('alpha', 'b'),
      ('beta', 'a'),
    ]);
    expect(appdata.searchHistoryEntries, hasLength(3));
    expect(
      appdata.searchHistoryEntries.map((entry) => entry.identity).toSet(),
      hasLength(3),
    );
    expect(appdata.searchHistory, ['same']);
    await mount(tester, const SearchPage());
    await tester.scrollUntilVisible(
      find.text('Search History'),
      250,
      scrollable: find
          .byWidgetPredicate(
            (widget) =>
                widget is Scrollable &&
                widget.axisDirection == AxisDirection.down,
          )
          .first,
    );
    await _frames(tester);
    expect(find.text('same'), findsNWidgets(3));
    expect(find.text('Order: First'), findsWidgets);
    expect(find.text('Order: Second'), findsWidgets);
  });

  testSearchPage(
    'detailed history restores its actual page and preserves comic tap consumers',
    (tester) async {
      final requested = <int>[];
      final taps = <Comic>[];
      install(
        'alpha',
        SearchPageData(_options(), (word, page, options) async {
          requested.add(page);
          return Res(_comics('alpha', page), subData: 8);
        }, null),
      );
      final entry = SearchHistoryEntry(
        keyword: 'resume',
        sourceKey: 'alpha',
        options: ['b'],
        page: 4,
      );
      appdata.searchHistoryEntries.add(entry);
      appdata.setFullSearchHistory(['resume']);
      await mount(tester, const SearchPage());
      await tester.scrollUntilVisible(
        find.text('Page 4'),
        250,
        scrollable: find
            .byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            )
            .first,
      );
      await tester.tap(find.text('Page 4'));
      await _frames(tester);
      expect(requested, [4]);
      expect(find.text('Page 4 / 8'), findsWidgets);
      expect(find.text('alpha page 4 comic 0'), findsOneWidget);
      expect(appdata.searchHistoryEntries.first.page, 4);
      App.rootNavigatorKey.currentState!.pop();
      await _frames(tester);

      await mount(
        tester,
        SearchResultPage(
          key: UniqueKey(),
          text: 'resume',
          sourceKey: 'alpha',
          historyEntry: entry,
          onComicTap: taps.add,
        ),
      );
      await tester.tap(find.text('alpha page 4 comic 0'));
      expect(taps.single.id, '4-0');
    },
  );

  testSearchPage(
    'continuous preloading keeps the visible page and scrolling back rewrites it',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      appdata.settings['comicListDisplayMode'] = 'continuous';
      final second = Completer<Res<List<Comic>>>();
      final requested = <int>[];
      install(
        'alpha',
        SearchPageData(const [], (word, page, options) {
          requested.add(page);
          if (page == 2) return second.future;
          return Future.value(Res(_comics('alpha', 1, count: 12), subData: 2));
        }, null),
      );
      await mount(
        tester,
        const SearchResultPage(text: 'visible', sourceKey: 'alpha'),
      );
      final scroll = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await _frames(tester);
      expect(requested, contains(2));
      scroll.jumpTo(0);
      await _frames(tester);
      second.complete(Res(_comics('alpha', 2, count: 12), subData: 2));
      await _frames(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(appdata.searchHistoryEntries.first.page, 1);
      await tester.scrollUntilVisible(
        find.text('alpha page 2 comic 0'),
        350,
        scrollable: find
            .byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            )
            .first,
      );
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -300));
      await _frames(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(appdata.searchHistoryEntries.first.page, 2);
      scroll.jumpTo(0);
      await _frames(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(appdata.searchHistoryEntries.first.page, 1);
    },
  );

  testSearchPage(
    'cursor restoration shows progress and cancellation rejects stale results and requests',
    (tester) async {
      final pending = <Completer<Res<List<Comic>>>>[];
      final requested = <(String, String?)>[];
      install(
        'cursor',
        SearchPageData(const [], null, (word, next, options) {
          requested.add((word, next));
          final completer = Completer<Res<List<Comic>>>();
          pending.add(completer);
          return completer.future;
        }),
      );
      await mount(
        tester,
        SearchResultPage(
          text: 'old',
          sourceKey: 'cursor',
          historyEntry: SearchHistoryEntry(
            keyword: 'old',
            sourceKey: 'cursor',
            page: 4,
          ),
        ),
      );
      expect(find.text('Restoring search page 0 / 4'), findsOneWidget);
      pending[0].complete(Res(_comics('cursor', 1), subData: 'next-2'));
      await _frames(tester);
      expect(requested, [('old', null), ('old', 'next-2')]);
      expect(find.text('Restoring search page 1 / 4'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await _frames(tester);
      expect(find.text('Search restoration cancelled'), findsOneWidget);
      pending[1].complete(Res(_comics('cursor', 2), subData: 'next-3'));
      await _frames(tester);
      expect(requested, hasLength(2));
      expect(find.text('cursor page 2 comic 0'), findsNothing);

      await tester.enterText(find.byType(TextField).first, 'new');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await _frames(tester);
      expect(requested.last, ('new', null));
      pending[2].complete(Res(_comics('cursor', 1), subData: null));
      await _frames(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(appdata.searchHistoryEntries.first.keyword, 'new');
      expect(appdata.searchHistoryEntries.first.page, 1);
      expect(
        appdata.searchHistoryEntries
            .firstWhere((entry) => entry.keyword == 'old')
            .page,
        4,
      );
    },
  );

  testSearchPage(
    'replacing a query invalidates a cursor restoration before its response arrives',
    (tester) async {
      final old = Completer<Res<List<Comic>>>();
      final requested = <(String, String?)>[];
      install(
        'cursor',
        SearchPageData(const [], null, (word, next, options) {
          requested.add((word, next));
          return word == 'old'
              ? old.future
              : Future.value(Res(_comics('cursor', 1), subData: null));
        }),
      );
      await mount(
        tester,
        SearchResultPage(
          text: 'old',
          sourceKey: 'cursor',
          historyEntry: SearchHistoryEntry(
            keyword: 'old',
            sourceKey: 'cursor',
            page: 3,
          ),
        ),
      );
      await tester.enterText(find.byType(TextField).first, 'new');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await _frames(tester);
      old.complete(Res(_comics('cursor', 9), subData: 'stale-next'));
      await _frames(tester);
      expect(requested, [('old', null), ('new', null)]);
      expect(find.text('cursor page 9 comic 0'), findsNothing);
      expect(appdata.searchHistoryEntries.first.keyword, 'new');
    },
  );

  testSearchPage('leaving during cursor restoration prevents another request', (
    tester,
  ) async {
    final response = Completer<Res<List<Comic>>>();
    final requested = <String?>[];
    install(
      'cursor',
      SearchPageData(const [], null, (word, next, options) {
        requested.add(next);
        return response.future;
      }),
    );
    await mount(tester, const Scaffold(body: Text('home')));
    unawaited(
      App.rootNavigatorKey.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => SearchResultPage(
            text: 'leave',
            sourceKey: 'cursor',
            historyEntry: SearchHistoryEntry(
              keyword: 'leave',
              sourceKey: 'cursor',
              page: 4,
            ),
          ),
        ),
      ),
    );
    await _frames(tester);
    App.rootNavigatorKey.currentState!.pop();
    response.complete(Res(_comics('cursor', 1), subData: 'must-not-load'));
    await _frames(tester);
    expect(requested, [null]);
    expect(find.text('home'), findsOneWidget);
  });

  testSearchPage('cursor restoration reaches the requested page in order', (
    tester,
  ) async {
    appdata.settings['comicListDisplayMode'] = 'continuous';
    final requested = <String?>[];
    install(
      'cursor',
      SearchPageData(const [], null, (word, next, options) async {
        requested.add(next);
        final page = next == null ? 1 : int.parse(next);
        return Res(
          _comics('cursor', page, count: page == 3 ? 1 : 8),
          subData: page == 3 ? null : '${page + 1}',
        );
      }),
    );
    await mount(
      tester,
      SearchResultPage(
        text: 'restore',
        sourceKey: 'cursor',
        historyEntry: SearchHistoryEntry(
          keyword: 'restore',
          sourceKey: 'cursor',
          page: 3,
        ),
      ),
    );
    await _frames(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(requested, [null, '2', '3']);
    final tile = find.text('cursor page 3 comic 0');
    expect(tile.hitTestable(), findsOneWidget);
    expect(appdata.searchHistoryEntries.first.page, 3);
  });

  testSearchPage(
    'deleted source asks for a replacement and resets source options and page',
    (tester) async {
      final requested = <(int, List<String>)>[];
      install(
        'replacement',
        SearchPageData(_options(), (word, page, options) async {
          requested.add((page, List.of(options)));
          return Res(_comics('replacement', page), subData: 1);
        }, null),
      );
      appdata.searchHistoryEntries.add(
        SearchHistoryEntry(
          keyword: 'missing',
          sourceKey: 'deleted',
          sourceName: 'Old source',
          options: ['gone'],
          page: 9,
        ),
      );
      await mount(tester, const SearchPage());
      await tester.scrollUntilVisible(
        find.text('Page 9'),
        250,
        scrollable: find
            .byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            )
            .first,
      );
      await tester.tap(find.text('Page 9'));
      await _frames(tester);
      expect(
        find.text('This search source is unavailable. Choose another source.'),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(SimpleDialogOption, 'replacement'));
      await _frames(tester);
      expect(requested.map((query) => query.$1), [1]);
      expect(requested.single.$2, ['a']);
      expect(appdata.searchHistoryEntries.first.sourceKey, 'replacement');
      expect(appdata.searchHistoryEntries.first.page, 1);
    },
  );

  testSearchPage(
    'aggregated searches and entering one source keep separate records',
    (tester) async {
      install(
        'alpha',
        SearchPageData(
          const [],
          (word, page, options) async =>
              Res(_comics('alpha', page), subData: 1),
          null,
        ),
      );
      await mount(tester, const AggregatedSearchPage(keyword: 'shared'));
      expect(
        appdata.searchHistoryEntries.single.sourceKey,
        SearchHistoryEntry.aggregatedSourceKey,
      );
      await tester.tap(find.text('alpha'));
      await _frames(tester);
      expect(find.byType(SearchResultPage), findsOneWidget);
      expect(appdata.searchHistoryEntries.map((entry) => entry.sourceKey), [
        'alpha',
        SearchHistoryEntry.aggregatedSourceKey,
      ]);
      expect(appdata.searchHistory, ['shared']);
    },
  );

  testSearchPage(
    'multi-select history validates each saved key rather than the option count',
    (tester) async {
      final requested = <(int, List<String>)>[];
      final definitions = [
        SearchOptions(
          LinkedHashMap.of({'a': 'First', 'b': 'Second'}),
          'Tags',
          'multi-select',
          '["a"]',
        ),
      ];
      install(
        'alpha',
        SearchPageData(definitions, (word, page, options) async {
          requested.add((page, List.of(options)));
          return Res(_comics('alpha', page), subData: 1);
        }, null),
      );
      await mount(
        tester,
        SearchResultPage(
          text: 'changed',
          sourceKey: 'alpha',
          historyEntry: SearchHistoryEntry(
            keyword: 'changed',
            sourceKey: 'alpha',
            options: ['["removed"]'],
            page: 7,
          ),
        ),
      );
      expect(requested.map((query) => query.$1), [1]);
      expect(requested.single.$2, ['["a"]']);
      expect(
        messages,
        contains(
          'Search options have changed. Using current defaults from page 1.',
        ),
      );
    },
  );

  testSearchPage(
    'same-length changed filter values fall back and explain page one',
    (tester) async {
      final requested = <(int, List<String>)>[];
      install(
        'alpha',
        SearchPageData(_options(), (word, page, options) async {
          requested.add((page, List.of(options)));
          return Res(_comics('alpha', page), subData: 1);
        }, null),
      );
      await mount(
        tester,
        SearchResultPage(
          text: 'changed',
          sourceKey: 'alpha',
          historyEntry: SearchHistoryEntry(
            keyword: 'changed',
            sourceKey: 'alpha',
            options: ['deleted-value'],
            page: 7,
          ),
        ),
      );
      expect(requested.map((query) => query.$1), [1]);
      expect(requested.single.$2, ['a']);
      expect(
        messages,
        contains(
          'Search options have changed. Using current defaults from page 1.',
        ),
      );
      expect(appdata.searchHistoryEntries.first.page, 1);
    },
  );

  testSearchPage(
    'mode switches retain both histories on a narrow screen and keep legacy words usable',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final requested = <String>[];
      install(
        'alpha',
        SearchPageData(const [], (word, page, options) async {
          requested.add(word);
          return Res(_comics('alpha', page), subData: 1);
        }, null),
      );
      appdata.setFullSearchHistory(['legacy-only']);
      appdata.searchHistoryEntries.add(
        SearchHistoryEntry(keyword: 'detailed', sourceKey: 'alpha', page: 4),
      );
      await mount(tester, const SearchPage());
      await tester.scrollUntilVisible(
        find.text('Search History'),
        250,
        scrollable: find
            .byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            )
            .first,
      );
      await tester.tap(find.byTooltip('Switch to keyword search history'));
      await _frames(tester);
      expect(find.text('legacy-only'), findsOneWidget);
      expect(appdata.searchHistoryEntries.single.keyword, 'detailed');
      expect(appdata.settings['searchHistoryDisplayMode'], 'keywords');
      await tester.tap(find.byTooltip('Switch to detailed search history'));
      await _frames(tester);
      expect(find.text('detailed'), findsOneWidget);
      expect(appdata.searchHistory, ['legacy-only']);
      expect(appdata.searchHistoryEntries.single.page, 4);
      late Map<String, dynamic> saved;
      await runWidgetIo(tester, () async {
        await appdata.saveData(false);
        saved =
            jsonDecode(
                  await File('${directory.path}/appdata.json').readAsString(),
                )
                as Map<String, dynamic>;
      });
      expect(
        (saved['settings'] as Map)['searchHistoryDisplayMode'],
        'detailed',
      );
      expect(saved['searchHistory'], ['legacy-only']);
      expect((saved['searchHistoryEntries'] as List).single['page'], 4);
      expect(tester.takeException(), isNull);
      appdata.searchHistoryEntries.clear();
      await mount(tester, SearchPage(key: UniqueKey()));
      await tester.scrollUntilVisible(
        find.text('legacy-only'),
        250,
        scrollable: find
            .byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            )
            .first,
      );
      await tester.tap(find.text('legacy-only'));
      await _frames(tester);
      expect(requested, ['legacy-only']);
    },
  );

  testSearchPage(
    'copy, delete and clear operate on the selected history mode',
    (tester) async {
      install(
        'alpha',
        SearchPageData(
          const [],
          (word, page, options) async =>
              Res(_comics('alpha', page), subData: 1),
          null,
        ),
      );
      appdata.setFullSearchHistory(['legacy']);
      appdata.searchHistoryEntries.addAll([
        SearchHistoryEntry(keyword: 'one', sourceKey: 'alpha'),
        SearchHistoryEntry(keyword: 'two', sourceKey: 'alpha'),
      ]);
      String? clipboard;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboard = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await mount(tester, const SearchPage());
      await tester.scrollUntilVisible(
        find.text('one'),
        250,
        scrollable: find
            .byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            )
            .first,
      );
      final row = find.ancestor(
        of: find.text('one'),
        matching: find.byType(ClickInkWell),
      );
      await tester.tap(
        find.descendant(
          of: row,
          matching: find.byType(PopupMenuButton<String>),
        ),
      );
      await _frames(tester);
      await tester.tap(find.text('Copy'));
      await _frames(tester);
      expect(clipboard, 'one');
      await tester.tap(
        find.descendant(
          of: row,
          matching: find.byType(PopupMenuButton<String>),
        ),
      );
      await _frames(tester);
      await tester.tap(find.text('Delete'));
      await _frames(tester);
      expect(appdata.searchHistoryEntries.map((entry) => entry.keyword), [
        'two',
      ]);
      expect(appdata.searchHistory, ['legacy']);
      await runWidgetIo(tester, () => appdata.saveData(false));
      await _frames(tester);
      expect(find.text('one'), findsNothing);
      await tester.tap(find.byTooltip('Clear').last);
      await _frames(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
      await _frames(tester);
      expect(appdata.searchHistoryEntries, isEmpty);
      expect(appdata.searchHistory, ['legacy']);
    },
  );

  testSearchPage(
    'empty source queries remain usable without creating invalid history',
    (tester) async {
      final requested = <String>[];
      install(
        'alpha',
        SearchPageData(const [], (word, page, options) async {
          requested.add(word);
          return const Res(<Comic>[], subData: 1);
        }, null),
      );
      await mount(tester, const SearchResultPage(text: '', sourceKey: 'alpha'));
      expect(requested, ['']);
      expect(appdata.searchHistoryEntries, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testSearchPage('主搜索按启用设置查询本地漫画、云端库和网站源', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 900));
    const websiteKey = 'website';
    const cloudKey = 'cloud-library';
    const localRecordKey = 'local-download';
    const localName = 'Local Comics';
    final requests = <(String, String, List<String>)>[];
    SearchPageData data(String key, {bool isLibrary = false}) => SearchPageData(
      isLibrary ? const [] : _options(),
      (word, page, options) async {
        requests.add((key, word, List.of(options)));
        return Res(_comics(key, page, count: 1), subData: 1);
      },
      null,
      loadTags: isLibrary ? () async => const Res(['Campus']) : null,
    );

    final previousDisabled = appdata.settings['disabledLibrarySearchSources'];
    addTearDown(() async {
      configureLocalLibrarySearch(null);
      appdata.settings['disabledLibrarySearchSources'] = previousDisabled;
      await tester.binding.setSurfaceSize(null);
    });
    install(websiteKey, data(websiteKey));
    install(cloudKey, data(cloudKey, isLibrary: true));
    configureLocalLibrarySearch(data(localRecordKey, isLibrary: true));
    appdata.settings['searchSources'] = [websiteKey];
    appdata.settings['disabledLibrarySearchSources'] = <String>[];

    final searchSourcesPopup = find.ancestor(
      of: find.text('Manage search sources'),
      matching: find.byType(PopUpWidgetScaffold),
    );
    Finder sourceChip(String name) => find.widgetWithText(OptionChip, name);
    Finder sourceRow(String key) => find.descendant(
      of: searchSourcesPopup,
      matching: find.byKey(ValueKey(key)),
    );

    Future<void> settings() async {
      await tester.tap(
        find.descendant(
          of: find.widgetWithText(ListTile, 'Search in'),
          matching: find.byIcon(Icons.settings),
        ),
      );
      await _frames(tester);
    }

    Future<void> search(String keyword) async {
      requests.clear();
      await tester.enterText(find.byType(TextField).first, keyword);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await _frames(tester);
    }

    Future<void> back() async {
      App.rootNavigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      await tester.pump();
    }

    await mount(tester, const SearchPage());
    expect(enabledSearchTargets().map((target) => target.key), [
      websiteKey,
      cloudKey,
      localSearchTargetKey,
    ]);
    for (final (name, key) in [
      (localName, localRecordKey),
      (cloudKey, cloudKey),
    ]) {
      await tester.tap(sourceChip(name));
      await _frames(tester);
      await search('library query');
      expect(find.text('$key page 1 comic 0'), findsOneWidget);
      expect(requests.map((request) => request.$1), [key]);
      await back();
    }

    await settings();
    for (final key in [localSearchTargetKey, cloudKey]) {
      await tester.tap(
        find.descendant(
          of: sourceRow(key),
          matching: find.byIcon(Icons.delete_outline),
        ),
      );
      await _frames(tester);
    }
    await back();
    expect(sourceChip(localName), findsNothing);
    expect(sourceChip(cloudKey), findsNothing);
    expect(sourceChip(websiteKey), findsOneWidget);
    expect(enabledSearchTargets().map((target) => target.key), [websiteKey]);

    await tester.tap(sourceChip('Second'));
    await search('ordered website');
    expect(find.text('$websiteKey page 1 comic 0'), findsOneWidget);
    expect(requests.single.$3, ['b']);
    await back();
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Aggregated Search'),
        matching: find.byType(Checkbox),
      ),
    );
    await search('disabled libraries');
    expect(find.byType(AggregatedSearchPage), findsOneWidget);
    expect(requests.map((request) => request.$1), [websiteKey]);
    expect(find.text('$localRecordKey page 1 comic 0'), findsNothing);
    expect(find.text('$cloudKey page 1 comic 0'), findsNothing);
    await back();

    await settings();
    await tester.tap(
      find.descendant(of: searchSourcesPopup, matching: find.text('Add')),
    );
    await _frames(tester);
    for (final key in [cloudKey, localSearchTargetKey]) {
      await tester.tap(find.byKey(ValueKey(key)));
      await _frames(tester);
    }
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await _frames(tester);
    await back();
    expect(sourceChip(localName), findsOneWidget);
    expect(sourceChip(cloudKey), findsOneWidget);
    expect(enabledSearchTargets().map((target) => target.key), [
      websiteKey,
      cloudKey,
      localSearchTargetKey,
    ]);

    await search('restored libraries');
    expect(find.byType(AggregatedSearchPage), findsOneWidget);
    expect(
      requests.map((request) => request.$1),
      unorderedEquals([websiteKey, cloudKey, localRecordKey]),
    );
    expect(find.text('$localRecordKey page 1 comic 0'), findsOneWidget);
    expect(find.text('$cloudKey page 1 comic 0'), findsOneWidget);
  });
}

List<SearchOptions> _options() => [
  SearchOptions(
    LinkedHashMap.of({'a': 'First', 'b': 'Second'}),
    'Order',
    'select',
    'a',
  ),
];

List<Comic> _comics(String key, int page, {int count = 8}) => [
  for (var index = 0; index < count; index++)
    Comic(
      '$key page $page comic $index',
      '',
      '$page-$index',
      null,
      null,
      '',
      key,
      null,
      null,
    ),
];

// Uses the same concrete, network-free source fixture as runtime_sources_test.
ComicSource _source(String key, SearchPageData data) => ComicSource(
  key,
  key,
  null,
  null,
  null,
  null,
  const [],
  data,
  null,
  null,
  null,
  null,
  null,
  null,
  '',
  '',
  '',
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

Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

String? _path({bool cache = false}) {
  try {
    return cache ? App.cachePath : App.dataPath;
  } catch (_) {
    return null;
  }
}
