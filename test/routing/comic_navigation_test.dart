import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_details/comic_details.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/foundation/app_page_route.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/routing/comic_navigation.dart';

const _comic = Comic(
  'Book',
  '',
  'book',
  null,
  null,
  '',
  'entry-test',
  null,
  null,
);

class _Source extends Fake implements ComicSource {
  @override
  String get key => _comic.sourceKey;
  @override
  String get filePath => '';
  @override
  LoadComicFunc? get loadComicInfo => (_) async {
    if (throwsInfo) throw StateError('offline');
    return const Res.error('offline');
  };
  bool throwsInfo = false;
  bool readable = true;
  @override
  LoadComicPagesFunc? get loadComicPages =>
      readable ? (_, _) async => const Res([]) : null;
}

class _Observer extends NavigatorObserver {
  AppPageRoute? pushed;
  @override
  void didPush(Route route, Route? previousRoute) {
    if (route is AppPageRoute) pushed = route;
  }
}

class _History extends HistoryManager {
  _History() : super.create();
  @override
  History? find(String id, ComicType type) => saved;
  History? saved;
}

void main() {
  late _Source source;
  late Object? previousDirect;
  late ComicSourceManager manager;
  late Directory root;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('entry-navigation-');
    App.dataPath = App.cachePath = root.path;
    File('${root.path}/local_path').writeAsStringSync(root.path);
    LocalManager.resetForTesting();
    LocalManager.debugSkipComicSourceInit = true;
    await LocalManager().init();
    manager = ComicSourceManager();
    previousDirect = appdata.settings['directOpenComic'];
    appdata.settings['directOpenComic'] = false;
    source = _Source();
    configureComicSourceRegistry(
      all: () => [source],
      find: (key) => key == source.key ? source : null,
      fromIntKey: (key) => key == source.key.hashCode ? source : null,
      isEmpty: () => false,
    );
  });
  tearDown(() async {
    appdata.settings['directOpenComic'] = previousDirect;
    configureComicSourceRegistry(
      all: manager.all,
      find: manager.find,
      fromIntKey: manager.fromIntKey,
      isEmpty: () => manager.isEmpty,
    );
    LocalManager.resetForTesting();
    await CacheManager.resetForTesting();
    root.deleteSync(recursive: true);
  });

  test('direct opening defaults off', () {
    appdata.settings.remove('directOpenComic');
    expect(appdata.settings['directOpenComic'], isFalse);
  });

  testWidgets(
    'ordinary entries follow preference; explicit details stay details',
    (tester) async {
      final observer = _Observer();
      final navigator = App.rootNavigatorKey;
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          navigatorObservers: [observer],
          home: Builder(
            builder: (value) {
              context = value;
              return const Scaffold();
            },
          ),
        ),
      );

      Future<Widget> route(Future<void> Function() open) async {
        final closing = open();
        final target = observer.pushed!.builder(context);
        navigator.currentState!.pop();
        await tester.pumpAndSettle();
        await closing;
        return target;
      }

      expect(
        await route(() => openComicFromEntry(context, _comic)),
        isA<ComicPage>(),
      );
      appdata.settings['directOpenComic'] = true;
      final target = await route(() => openComicFromEntry(context, _comic));
      expect(target, isA<ReaderWithLoading>());
      final reader = target as ReaderWithLoading;
      expect(reader.initialEp, isNull);
      expect(reader.initialPage, isNull);
      expect(reader.initialNavigationSource, ReadingNavigationSource.restore);
      expect(reader.detailsBuilder!(context), isA<ComicPage>());
      // 收藏明确选择详情时，普通入口不可再次套用全局直读开关。
      expect(
        await route(() => openComicFromEntry(context, _comic, read: false)),
        isA<ComicPage>(),
      );
      expect(
        await route(() => openComic(context, _comic, read: false)),
        isA<ComicPage>(),
      );
      appdata.settings['directOpenComic'] = false;
      final favorite = await route(
        () => openComicFromEntry(context, _comic, read: true),
      );
      expect(favorite, isA<ReaderWithLoading>());
      expect(
        (favorite as ReaderWithLoading).detailsBuilder!(context),
        isA<ComicPage>(),
      );
      source.readable = false;
      expect(
        await route(() => openComicFromEntry(context, _comic, read: true)),
        isA<ComicPage>(),
      );
      appdata.settings['directOpenComic'] = true;
      source.readable = false;
      expect(
        await route(() => openComicFromEntry(context, _comic)),
        isA<ComicPage>(),
      );
      final previousHistory = HistoryManager.cache;
      final history = _History();
      HistoryManager.cache = history;
      addTearDown(() {
        HistoryManager.cache = previousHistory;
        history.dispose();
      });
      source.readable = true;
      await LocalManager().add(
        LocalComic(
          id: _comic.id,
          title: _comic.title,
          subtitle: '',
          tags: const [],
          directory: 'local-book',
          chapters: const ComicChapters({'first': 'First', 'second': 'Second'}),
          cover: '',
          comicType: ComicType.fromKey(_comic.sourceKey),
          downloadedChapters: const ['first'],
          createdAt: DateTime(2026),
        ),
      );
      expect(
        await route(() => openComicFromEntry(context, _comic)),
        isA<ReaderWithLoading>(),
      );
      await LocalManager().add(
        LocalComic(
          id: _comic.id,
          title: _comic.title,
          subtitle: '',
          tags: const [],
          directory: 'local-book',
          chapters: const ComicChapters({'first': 'First', 'second': 'Second'}),
          cover: '',
          comicType: ComicType.fromKey(_comic.sourceKey),
          downloadedChapters: const ['first', 'second'],
          createdAt: DateTime(2026),
        ),
      );
      final local = LocalManager().find(
        _comic.id,
        ComicType.fromKey(_comic.sourceKey),
      )!;
      history.saved = History.fromModel(model: local, ep: 2, page: 9);
      final offline = await route(() => openComicFromEntry(context, _comic));
      expect(offline, isA<Reader>());
      final resumed = offline as Reader;
      expect(resumed.initialChapter, isNull);
      expect(resumed.initialPage, isNull);
      expect(resumed.history.resumePosition?.ep, 2);
      expect(resumed.history.resumePosition?.page, 9);
      final explicit =
          await route(() => openLocalComicReader(local, chapter: 1, page: 4))
              as Reader;
      expect(explicit.initialChapter, 1);
      expect(explicit.initialPage, 4);
      expect(
        explicit.initialNavigationSource,
        ReadingNavigationSource.userSeek,
      );
      expect(resumed.initialNavigationSource, ReadingNavigationSource.restore);
      expect(
        await route(() => openComic(context, _comic, read: false)),
        isA<ComicPage>(),
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final throwsInfo in [false, true]) {
    testWidgets(
      'direct reader load errors keep a working details escape (throws=$throwsInfo)',
      (tester) async {
        source.throwsInfo = throwsInfo;
        final previousHistory = HistoryManager.cache;
        final history = _History();
        HistoryManager.cache = history;
        addTearDown(() {
          HistoryManager.cache = previousHistory;
          history.dispose();
        });
        await tester.pumpWidget(
          MaterialApp(
            home: ReaderWithLoading(
              id: _comic.id,
              sourceKey: _comic.sourceKey,
              detailsBuilder: (_) =>
                  const Scaffold(body: Text('Details target')),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 201));
        }
        await tester.pumpAndSettle();
        expect(find.text('Retry'), findsOneWidget);
        expect(find.text('Details'), findsOneWidget);
        await tester.tap(find.text('Details'));
        await tester.pumpAndSettle();
        expect(find.text('Details target'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
