import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/reader/chapter_loader.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/network/request_scope.dart';

const _key = 'reader_metadata_test';
const _chapters = ComicChapters({'first': 'First', 'second': 'Second'});

void main() {
  late Directory directory;
  late ComicSource source;
  var infoCalls = 0;
  var pageCalls = 0;
  var offline = false;
  var failPages = false;
  var emptyPages = false;
  var revision = 1;
  Future<Res<ComicDetails>> Function(String id)? fetchDetails;

  setUp(() async {
    directory = Directory.systemTemp.createTempSync('reader-metadata-');
    App.dataPath = directory.path;
    App.cachePath = directory.path;
    CacheManager.debugDisableInitialScan = true;
    LocalManager.resetForTesting();
    LocalManager.debugSkipComicSourceInit = true;
    await LocalManager().init();
    infoCalls = pageCalls = 0;
    offline = failPages = emptyPages = false;
    revision = 1;
    fetchDetails = null;
    source = ComicSource(
      'Test',
      _key,
      null,
      null,
      null,
      null,
      const [],
      null,
      null,
      (id) async {
        infoCalls++;
        if (fetchDetails != null) return fetchDetails!(id);
        if (offline) return const Res.error('offline');
        return Res(
          ComicDetails.fromJson({
            'title': 'Book $revision',
            'subtitle': 'Subtitle',
            'cover': 'https://example.invalid/cover.jpg',
            'tags': {
              'author': ['Author'],
            },
            'chapters': _chapters.toJson(),
            'sourceKey': _key,
            'comicId': id,
            'maxPage': 20,
            'updateTime': 'revision-$revision',
          }),
        );
      },
      null,
      (id, chapter) async {
        pageCalls++;
        if (offline || failPages) return const Res.error('offline');
        return Res(
          emptyPages
              ? <String>[]
              : ['https://example.invalid/$id/$chapter/$revision.jpg'],
        );
      },
      null,
      null,
      'test.js',
      'https://example.invalid/source.js',
      '1.0.0',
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
    ComicSourceManager().add(source);
  });

  tearDown(() async {
    ComicSourceManager().remove(_key);
    LocalManager.resetForTesting();
    await CacheManager.resetForTesting();
    directory.deleteSync(recursive: true);
  });

  Future<List<String>> load({
    int chapter = 1,
    ComicChapters chapters = _chapters,
    bool refresh = false,
  }) => loadReaderChapterImages(
    comicId: 'book',
    type: ComicType.fromKey(_key),
    chapter: chapter,
    chapters: chapters,
    forceRefresh: refresh,
  );

  Future<void> reopenCache() async {
    await CacheManager.resetForTesting();
    CacheManager.debugDisableInitialScan = true;
  }

  test(
    'reopening uses persisted details and pages before source requests',
    () async {
      final initial = await source.loadComicInfoForReading('book');
      final pages = await load(chapters: initial.data.chapters!);
      await reopenCache();
      offline = true;

      final reopened = await source.loadComicInfoForReading('book');
      expect(reopened.data.title, 'Book 1');
      expect(reopened.data.subTitle, 'Subtitle');
      expect(reopened.data.maxPage, 20);
      expect(reopened.data.findAuthor(), 'Author');
      expect(await load(chapters: reopened.data.chapters!), pages);
      expect(infoCalls, 1);
      expect(pageCalls, 1);
    },
  );

  test('unchanged fresh details keep page lists across reopenings', () async {
    await source.loadComicInfoForReading('book');
    final pages = await load();
    for (var opening = 0; opening < 2; opening++) {
      await reopenCache();
      expect(
        (await source.loadComicInfoForReading('book', refresh: true)).success,
        isTrue,
      );
      expect(await load(), pages);
    }
    expect(infoCalls, 3);
    expect(pageCalls, 1);
  });

  test('刷新和缓存读取同时开始，同一会话的两个页面共享联网结果', () async {
    final first = (await source.loadComicInfoForReading('book')).data;
    final network = Completer<Res<ComicDetails>>();
    fetchDetails = (_) => network.future;
    final cached = <String>[];
    final previews = Completer<void>();
    void onCached(ComicDetails comic) {
      cached.add(comic.title);
      if (cached.length == 2) previews.complete();
    }

    final results = [
      for (var i = 0; i < 2; i++)
        source.loadComicInfoForReading(
          'book',
          refresh: true,
          onCached: onCached,
        ),
    ];
    expect(infoCalls, 2, reason: '命中缓存前已经启动刷新');
    await previews.future.timeout(const Duration(seconds: 5));
    expect(cached, ['Book 1', 'Book 1']);
    expect(network.isCompleted, isFalse);
    network.complete(Res(first.copyWith(cover: 'fresh.jpg')));
    for (final result in await Future.wait(results)) {
      expect(result.data.cover, 'fresh.jpg');
    }
    expect(infoCalls, 2);
  });

  test('两个网页账号都使用 ok 标记也不会复用缓存或在途响应', () async {
    source.setAccount('ok');
    final first = (await source.loadComicInfoForReading('book')).data;
    await load();
    final old = Completer<Res<ComicDetails>>();
    fetchDetails = (_) => old.future;
    final pending = source.loadComicInfoForReading('book', refresh: true);
    source.setAccount(null);
    source.setAccount('ok');
    expect(await source.readCachedComicInfo('book'), isNull);
    revision = 2;
    fetchDetails = null;
    expect((await source.loadComicInfoForReading('book')).data.title, 'Book 2');
    expect(await load(), ['https://example.invalid/book/first/2.jpg']);
    old.complete(Res(first));
    expect((await pending).error, isTrue);
    await reopenCache();
    expect((await source.readCachedComicInfo('book'))?.title, 'Book 2');
  });

  for (final newerFails in [false, true]) {
    test('不同取消作用域的刷新仅按成功顺序更新缓存，后发失败=$newerFails', () async {
      final initial = (await source.loadComicInfoForReading('book')).data;
      await load();
      await load(chapter: 2);
      final other = await source.loadComicPagesForReading('other', 'first');
      final earlier = Completer<Res<ComicDetails>>();
      final later = Completer<Res<ComicDetails>>();
      final scope = RequestScope();
      addTearDown(scope.dispose);
      fetchDetails = (_) => earlier.future;
      final a = scope.run(
        () => source.loadComicInfoForReading('book', refresh: true),
      );
      fetchDetails = (_) => later.future;
      final b = source.loadComicInfoForReading('book', refresh: true);
      ComicDetails updated(String title) => ComicDetails.fromJson({
        ...initial.toJson(),
        'title': title,
        'updateTime': title,
        'maxPage': 20,
      });
      later.complete(
        newerFails ? const Res.error('offline') : Res(updated('B')),
      );
      expect((await b).error, newerFails);
      if (!newerFails) {
        expect((await source.loadComicInfoForReading('book')).data.title, 'B');
      }
      earlier.complete(Res(updated('A')));
      expect((await a).success, isTrue);
      await reopenCache();
      expect(
        (await source.readCachedComicInfo('book'))?.title,
        newerFails ? 'A' : 'B',
      );
      revision = 2;
      expect(await load(), ['https://example.invalid/book/first/2.jpg']);
      expect(await load(chapter: 2), [
        'https://example.invalid/book/second/2.jpg',
      ]);
      expect(
        (await source.loadComicPagesForReading('other', 'first')).data,
        other.data,
      );
    });
  }

  test(
    'fresh details invalidate page lists even when chapter IDs stay the same',
    () async {
      await source.loadComicInfoForReading('book');
      await load();
      revision = 2;
      final refreshed = await source.loadComicInfoForReading(
        'book',
        refresh: true,
      );
      expect(refreshed.data.title, 'Book 2');
      expect(await load(), ['https://example.invalid/book/first/2.jpg']);
      await reopenCache();
      expect(
        (await source.loadComicInfoForReading('book')).data.title,
        'Book 2',
      );
      expect(await load(), ['https://example.invalid/book/first/2.jpg']);
      expect(infoCalls, 2);
      expect(pageCalls, 2);
    },
  );

  test(
    'page retry refreshes expired addresses and replaces the cached list',
    () async {
      await load();
      revision = 2;
      expect(await load(refresh: true), [
        'https://example.invalid/book/first/2.jpg',
      ]);
      await reopenCache();
      expect(await load(), ['https://example.invalid/book/first/2.jpg']);
      expect(pageCalls, 2);
    },
  );

  test(
    'page cache follows chapter IDs after reordering and isolates books',
    () async {
      final first = await load();
      expect(await load(chapter: 2), [
        'https://example.invalid/book/second/1.jpg',
      ]);
      expect(
        await load(
          chapter: 2,
          chapters: const ComicChapters({'second': 'Second', 'first': 'First'}),
        ),
        first,
      );
      expect((await source.loadComicPagesForReading('other', 'first')).data, [
        'https://example.invalid/other/first/1.jpg',
      ]);
      expect(pageCalls, 3);
    },
  );

  test(
    'account and source settings changes do not reuse another context',
    () async {
      await source.loadComicInfoForReading('book');
      await load();
      source.data['settings'] = {'language': 'zh'};
      await source.loadComicInfoForReading('book');
      await load();
      source.data['account'] = ['another', 'password'];
      await source.loadComicInfoForReading('book');
      await load();
      expect(infoCalls, 3);
      expect(pageCalls, 3);
    },
  );

  test(
    'failures and empty lists are not saved as usable reading metadata',
    () async {
      offline = true;
      expect((await source.loadComicInfoForReading('book')).error, isTrue);
      offline = false;
      expect((await source.loadComicInfoForReading('book')).success, isTrue);
      failPages = true;
      await expectLater(load(), throwsA('offline'));
      failPages = false;
      emptyPages = true;
      await expectLater(
        load(),
        throwsA('Comic source returned no chapter images.'),
      );
      emptyPages = false;
      expect(await load(), isNotEmpty);
      expect(await load(), isNotEmpty);
      expect(infoCalls, 2);
      expect(pageCalls, 3);
    },
  );
}
