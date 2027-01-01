import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as archive;
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/history/reading_progress.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/network/images.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // This suite exercises real loopback Range responses.
  HttpOverrides.global = null;
  late Directory directory;
  late _ArchiveStore store;
  late RemoteLibraryEngine engine;
  late ComicSource source;
  late HttpServer server;
  late Uint8List zip;
  var revision = 1;
  var archiveName = '漫画 %.cbz';
  String? downloadETagPrefix = 'version';
  DateTime? downloadModified;
  final conditions = <(String?, String?)>[];
  final ranges = <(int, int)>[];
  final clients = <Dio>[];
  Completer<void>? responseGate;
  Completer<void>? responseStarted;
  const blockSize = 1024 * 1024;
  var directoryPadding = 0;
  Completer<void>? disconnectAfterBlock;
  Socket? heldSocket;

  Uint8List createZip(
    int revision, {
    bool distantPage = false,
    bool includeMetadata = true,
    int? bangumiSubjectId,
    List<Map<String, dynamic>>? chapters,
  }) {
    final book = archive.Archive();
    void add(String name, List<int> bytes) =>
        book.addFile(archive.ArchiveFile(name, bytes.length, bytes));
    add('Book/cover.jpg', [9, revision]);
    add('Book/10.jpg', [10, revision]);
    add('Book/2.jpg', [2, revision]);
    add('Book/padding.bin', List.filled(2 * 1024 * 1024, 42));
    if (distantPage) add('Book/20.jpg', [20, revision]);
    if (includeMetadata) {
      add(
        'Book/metadata.json',
        utf8.encode(
          jsonEncode({
            'title': 'Cloud book',
            'author': 'Author',
            'tags': ['comic'],
            'bangumiSubjectId': ?bangumiSubjectId,
            'chapters': ?chapters,
          }),
        ),
      );
    }
    return archive.ZipEncoder().encodeBytes(book, level: 0);
  }

  Uint8List zipFiles(Map<String, List<int>> files) {
    final book = archive.Archive();
    for (final file in files.entries) {
      book.addFile(
        archive.ArchiveFile(file.key, file.value.length, file.value),
      );
    }
    return archive.ZipEncoder().encodeBytes(book, level: 0);
  }

  setUp(() async {
    await RemoteLibrarySource.resetCacheForTesting();
    directory = Directory.systemTemp.createTempSync('remote-zip-library-');
    App.dataPath = directory.path;
    App.cachePath = directory.path;
    CacheManager.debugDisableInitialScan = true;
    RemoteLibrarySource.configureMetadataScraper(null);
    RemoteLibrarySource.configureMetadataWriteGuard(null);
    appdata.implicitData.clear();
    RemoteLibrarySource.archiveSchedulerFactory = () =>
        RemoteReadScheduler(minInterval: Duration.zero);
    ranges.clear();
    conditions.clear();
    downloadETagPrefix = 'version';
    downloadModified = null;
    responseGate = null;
    responseStarted = null;
    directoryPadding = 0;
    disconnectAfterBlock = null;
    revision = 1;
    archiveName = '漫画 %.cbz';
    zip = createZip(revision);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      expect(request.headers.value('x-cloud-auth'), 'preserved');
      conditions.add((
        request.headers.value('if-match'),
        request.headers.value('if-unmodified-since'),
      ));
      final match = RegExp(
        r'^bytes=(\d+)-(\d+)$',
      ).firstMatch(request.headers.value('range') ?? '');
      if (match == null) {
        request.response.statusCode = 400;
      } else {
        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!);
        if (end > start) {
          expect(heldSocket, isNull, reason: '旧正文连接尚未关闭就开始了新请求');
        }
        ranges.add((start, end - start + 1));
        final bytes = zip;
        final padding = directoryPadding;
        final currentRevision = revision;
        final gate = responseGate;
        responseGate = null;
        responseStarted?.complete();
        responseStarted = null;
        await gate?.future;
        request.response.statusCode = 206;
        request.response.headers.set(
          'content-range',
          'bytes $start-$end/${bytes.length + padding}',
        );
        if (downloadETagPrefix != null) {
          request.response.headers.set(
            'etag',
            '"$downloadETagPrefix-$currentRevision"',
          );
        }
        if (downloadModified != null) {
          request.response.headers.set(
            'last-modified',
            HttpDate.format(downloadModified!),
          );
        }
        final disconnected = disconnectAfterBlock;
        if (disconnected != null && end - start + 1 > blockSize) {
          // 仅发首块，保留其余正文，直接观察客户端是否主动断开连接。
          disconnectAfterBlock = null;
          request.response.contentLength = end - start + 1;
          final socket = heldSocket = await request.response.detachSocket();
          try {
            socket.add(Uint8List.sublistView(bytes, start, start + blockSize));
            await socket.flush();
            await socket.drain<void>();
          } on SocketException {
            // Windows 上取消连接也可能收到 TCP 重置。
          } finally {
            socket.destroy();
            heldSocket = null;
            disconnected.complete();
          }
          return;
        }
        // 大文件用例只访问原始文件头部和移位后的 ZIP 尾部。
        final shift = start >= bytes.length ? padding : 0;
        request.response.add(bytes.sublist(start - shift, end + 1 - shift));
      }
      await request.response.close();
    });
    store = _ArchiveStore(
      () => RemoteEntry(
        name: archiveName,
        path: '/library/$archiveName',
        isDirectory: false,
        size: zip.length + directoryPadding,
        eTag: '"version-$revision"',
        modifiedAt: DateTime.utc(2026, 10, 20).millisecondsSinceEpoch,
      ),
      RemoteLink(
        url: 'http://127.0.0.1:${server.port}/book',
        headers: {'x-cloud-auth': 'preserved'},
      ),
    );
    engine = RemoteLibraryEngine(
      library: const RemoteLibrary(
        id: 'archive-library',
        sourceKey: 'archive-source',
        accountId: 'archive-account',
        directories: ['/library/'],
        name: 'Archive library',
        autoRefresh: false,
      ),
      store: store,
    );
    source = engine.create();
    RemoteLibrarySource.archiveDioFactory = () {
      final dio = Dio()..httpClientAdapter = IOHttpClientAdapter();
      clients.add(dio);
      return dio;
    };
    ImageDownloader.configureSourceImageLoading(
      thumbnailLoadingConfig: (_, key) =>
          source.getThumbnailLoadingConfig!(key),
      comicImageLoadingConfig: (_, key, cid, eid, {target}) =>
          source.getImageLoadingConfig!(key, cid, eid, target: target),
    );
  });

  tearDown(() async {
    ImageDownloader.cancelAllLoadingImages();
    await engine.cancel();
    ImageDownloader.debugResetSourceImageLoading();
    await ImageDownloader.debugFlushImageCacheWrites();
    await CacheManager.resetForTesting();
    RemoteLibrarySource.archiveDioFactory = null;
    RemoteLibrarySource.archiveSchedulerFactory = null;
    RemoteLibrarySource.configureMetadataScraper(null);
    RemoteLibrarySource.configureMetadataWriteGuard(null);
    appdata.implicitData.clear();
    await RemoteLibrarySource.resetCacheForTesting();
    for (final client in clients) {
      client.close(force: true);
    }
    clients.clear();
    heldSocket?.destroy();
    await server.close(force: true);
    directory.deleteSync(recursive: true);
  });

  test(
    'discovery stays lazy and a page uses only its entry ranges and cache',
    () async {
      expect((await engine.synchronize()).success, isTrue);
      await engine.waitForBackgroundTasks();
      expect(ranges, isEmpty);
      expect(store.links, 0);
      expect(store.stats, 0);
      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data.single.id, '/library/漫画 %.cbz');
      expect(list.data.single.title, '漫画 %');

      final info = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(info.success, isTrue, reason: info.errorMessage);
      expect(info.data.title, 'Cloud book');
      expect(info.data.chapters!.allChapters, {'__root__': 'Full book'});
      expect(info.data.chapterPageCounts, {'__root__': 2});
      expect(info.data.chapterGroups, isEmpty);
      expect(
        ranges.fold(0, (sum, range) => sum + range.$2),
        lessThan(zip.length),
      );
      final pages = await source.loadComicPages!('/library/漫画 %.cbz', null);
      expect(pages.success, isTrue, reason: pages.errorMessage);
      expect(pages.data, hasLength(2));
      ranges.clear();
      expect(
        await ImageDownloader.loadComicImageBytes(
          pages.data.first,
          source.key,
          info.data.id,
          '',
        ),
        [2, 1],
      );
      expect(ranges, hasLength(1));
      expect(ranges.single.$2, 256 * 1024);
      final count = ranges.length;
      expect(
        await ImageDownloader.loadComicImageBytes(
          pages.data.last,
          source.key,
          info.data.id,
          '',
        ),
        [10, 1],
      );
      expect(ranges.length, count);
      expect(
        await ImageDownloader.loadComicImageBytes(
          pages.data.first,
          source.key,
          info.data.id,
          '',
        ),
        [2, 1],
      );
      expect(ranges.length, count);

      final cover = await ImageDownloader.loadThumbnail(
        info.data.cover,
        source.key,
      ).last;
      expect(cover.imageBytes, [9, 1]);
      final afterCover = ranges.length;
      await ImageDownloader.loadThumbnail(info.data.cover, source.key).last;
      expect(ranges.length, afterCover);
      final library = engine.library;
      await engine.cancel();
      engine = RemoteLibraryEngine(library: library, store: store);
      source = engine.create();
      final reopened = await source.loadComicPages!('/library/漫画 %.cbz', null);
      expect(reopened.data, pages.data);
      expect(
        await ImageDownloader.loadComicImageBytes(
          reopened.data.first,
          source.key,
          info.data.id,
          '',
        ),
        [2, 1],
      );
      expect(ranges.length, afterCover);
      expect(store.downloads, 0);
    },
  );

  group('在线阅读压缩包', () {
    const comicId = '/library/漫画 %.cbz';
    const timeout = Duration(seconds: 5);

    Future<List<String>> openPages() async {
      final pages = await source.loadComicPages!(comicId, null);
      expect(pages.success, isTrue, reason: pages.errorMessage);
      ranges.clear();
      return pages.data;
    }

    Future<Uint8List> readPage(String key) async {
      final config = await engine.getImageLoadingConfig(key, comicId, '');
      return (config['loadBytes'] as ComicImageBytesLoader)(CancelToken());
    }

    test('连续翻页跨块读取共用一个正文请求', () async {
      zip = createZip(revision, distantPage: true);
      final pages = await openPages();
      final endReading = engine.beginArchiveReading(comicId);
      addTearDown(endReading);
      expect(await Future.wait(pages.map(readPage)), [
        [2, 1],
        [10, 1],
        [20, 1],
      ]);
      expect(ranges.where((range) => range.$2 > 1), [(0, zip.length)]);
    });

    for (final (size, window) in [(512, 32), (513, 16)]) {
      test('$size MiB 压缩包首段请求 $window MiB，退出时中止', () async {
        // 在中央目录前虚拟插入填充，仅改无注释 ZIP 的 EOCD 目录偏移。
        zip = createZip(revision, includeMetadata: false);
        directoryPadding = size * blockSize - zip.length;
        final footer = ByteData.sublistView(zip, zip.length - 22);
        footer.setUint32(
          16,
          footer.getUint32(16, Endian.little) + directoryPadding,
          Endian.little,
        );
        final pages = await openPages();
        final endReading = engine.beginArchiveReading(comicId);
        final disconnected = disconnectAfterBlock = Completer<void>();
        expect(await readPage(pages.first).timeout(timeout), [2, 1]);
        expect(await readPage(pages.last).timeout(timeout), [10, 1]);
        expect(ranges.where((range) => range.$2 > 1), [
          (0, window * blockSize),
        ]);
        expect(disconnected.isCompleted, isFalse);
        endReading();
        await disconnected.future.timeout(timeout);
      });
    }

    test('首块可提前阅读，远跳取消旧流并从目标块继续', () async {
      zip = zipFiles({
        'Book/cover.jpg': [9],
        'Book/1.jpg': [1],
        'Book/padding.bin': Uint8List(6 * blockSize),
        'Book/2.jpg': [2],
        'Book/tail.bin': Uint8List(blockSize ~/ 2),
      });
      final pages = await openPages();
      final endReading = engine.beginArchiveReading(comicId);
      addTearDown(endReading);
      final disconnected = disconnectAfterBlock = Completer<void>();
      expect(await readPage(pages.first).timeout(timeout), [1]);
      expect(disconnected.isCompleted, isFalse);
      expect(await readPage(pages.last).timeout(timeout), [2]);
      await disconnected.future.timeout(timeout);
      expect(ranges.where((range) => range.$2 > 1), [
        (0, zip.length),
        (6 * blockSize, zip.length - 6 * blockSize),
      ]);
    });

    test('退出中止正文，重开复用完整块，版本变化后读取新内容', () async {
      expect((await engine.synchronize()).success, isTrue);
      await engine.waitForBackgroundTasks();
      final pages = await openPages();
      final endReading = engine.beginArchiveReading(comicId);
      final disconnected = disconnectAfterBlock = Completer<void>();
      expect(await readPage(pages.first).timeout(timeout), [2, 1]);
      expect(disconnected.isCompleted, isFalse);
      // 页数据在首块写完前即可交付，此用例验证退出后已完整落盘的块可复用。
      final timer = Stopwatch()..start();
      while (CacheManager().currentSize < blockSize &&
          timer.elapsed < timeout) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(CacheManager().currentSize, greaterThanOrEqualTo(blockSize));
      endReading();
      await disconnected.future.timeout(timeout);

      final library = engine.library;
      await engine.cancel();
      engine = RemoteLibraryEngine(library: library, store: store);
      source = engine.create();
      final reopened = await openPages();
      final closeReopened = engine.beginArchiveReading(comicId);
      expect(await readPage(reopened.last), [10, 1]);
      expect(ranges.where((range) => range.$2 > 1), isEmpty);
      closeReopened();

      zip = createZip(++revision);
      expect((await engine.synchronize(force: true)).success, isTrue);
      await engine.waitForBackgroundTasks();
      final updated = await openPages();
      addTearDown(engine.beginArchiveReading(comicId));
      expect(await readPage(updated.last), [10, 2]);
      expect(ranges.where((range) => range.$2 > 1), [(0, zip.length)]);
    });
  });

  test(
    'flat archive chapter stays readable using old root and numeric progress',
    () async {
      final info = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(info.success, isTrue, reason: info.errorMessage);
      expect(info.data.chapters!.ids, ['__root__']);
      final implicit = await source.loadComicPages!('/library/漫画 %.cbz', null);
      final explicit = await source.loadComicPages!(
        '/library/漫画 %.cbz',
        '__root__',
      );
      expect(explicit.data, implicit.data);
      final catalog = readingCatalogFromComicChapters(info.data.chapters)!;
      final oldProgress = ReadingProgress.seed(
        const ReadingPosition(ep: 1, page: 2),
      );
      final restored = oldProgress.normalizeForCatalog(catalog)!;
      expect(
        restored.maximumPositions.single,
        const ReadingPosition(ep: 1, page: 2, chapterId: '__root__'),
      );
    },
  );

  for (final folder in ['全1卷', '第03卷']) {
    test('single $folder folder remains a named root chapter', () async {
      zip = zipFiles({
        '$folder/cover.png': [9],
        '$folder/001.png': [1],
        '$folder/002.png': [2],
      });
      final info = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(info.success, isTrue, reason: info.errorMessage);
      expect(info.data.chapters!.allChapters, {'__root__': folder});
      expect(info.data.chapterPageCounts, {'__root__': 2});
      expect(info.data.chapterGroups, isEmpty);
      final pages = await source.loadComicPages!(
        '/library/漫画 %.cbz',
        '__root__',
      );
      expect(pages.data, hasLength(2));
      expect(
        await ImageDownloader.loadComicImageBytes(
          pages.data.last,
          source.key,
          info.data.id,
          '__root__',
        ),
        [2],
      );
    });
  }

  test(
    'archive file volume marker names a flat chapter without changing its id',
    () async {
      archiveName = '书名 第12话.zip';
      zip = zipFiles({
        'Book/001.jpg': [1],
        'Book/002.jpg': [2],
      });
      final info = await source.loadComicInfo!('/library/$archiveName');
      expect(info.success, isTrue, reason: info.errorMessage);
      expect(info.data.chapters!.allChapters, {'__root__': '第12话'});
      expect(info.data.chapterPageCounts, {'__root__': 2});
    },
  );

  test(
    'nested directory display groups preserve chapter ids order and legacy progress',
    () async {
      zip = zipFiles({
        'Book/第02卷/第01话/001.png': [21],
        'Book/第01卷/第02话/001.png': [12],
        'Book/第01卷/第01话/002.png': [112],
        'Book/第01卷/第01话/001.png': [111],
        'Book/第01卷/第01话/cover.png': [9],
      });
      final info = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(info.success, isTrue, reason: info.errorMessage);
      const oldNames = {
        'dir:第01卷/第01话': '第01卷/第01话',
        'dir:第01卷/第02话': '第01卷/第02话',
        'dir:第02卷/第01话': '第02卷/第01话',
      };
      final chapters = info.data.chapters!;
      expect(chapters.isGrouped, isFalse);
      expect(chapters.ids, oldNames.keys);
      expect(chapters.titles, oldNames.values);
      expect(info.data.chapterGroups, {
        'dir:第01卷/第01话': '第01卷',
        'dir:第01卷/第02话': '第01卷',
        'dir:第02卷/第01话': '第02卷',
      });
      expect(info.data.chapterPageCounts, {
        'dir:第01卷/第01话': 2,
        'dir:第01卷/第02话': 1,
        'dir:第02卷/第01话': 1,
      });
      expect(info.data.maxPage, 4);
      final oldCatalog = readingCatalogFromComicChapters(
        const ComicChapters(oldNames),
      )!;
      final catalog = readingCatalogFromComicChapters(chapters)!;
      expect(catalog.hasSameChapters(oldCatalog), isTrue);
      for (final hasCatalog in [false, true]) {
        final previous = ReadingProgress.seed(
          const ReadingPosition(ep: 3, page: 1),
          catalog: hasCatalog ? oldCatalog : null,
        );
        expect(
          previous.normalizeForCatalog(catalog)!.maximumPositions.single,
          const ReadingPosition(ep: 3, page: 1, chapterId: 'dir:第02卷/第01话'),
        );
      }
      final pages = await source.loadComicPages!(
        '/library/漫画 %.cbz',
        'dir:第02卷/第01话',
      );
      expect(
        await ImageDownloader.loadComicImageBytes(
          pages.data.single,
          source.key,
          info.data.id,
          'dir:第02卷/第01话',
        ),
        [21],
      );
      final requests = ranges.length;
      final library = engine.library;
      await engine.cancel();
      engine = RemoteLibraryEngine(library: library, store: store);
      source = engine.create();
      final reopened = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(reopened.data.chapterGroups, info.data.chapterGroups);
      expect(reopened.data.chapterPageCounts, info.data.chapterPageCounts);
      expect(
        (await source.loadComicPages!(
          '/library/漫画 %.cbz',
          'dir:第02卷/第01话',
        )).data,
        pages.data,
      );
      expect(ranges, hasLength(requests));
    },
  );

  test(
    'sidecar chapter ranges retain exact labels and override directory display groups',
    () async {
      zip = zipFiles({
        'Book/第01卷/第01话/001.jpg': [1],
        'Book/第01卷/第02话/001.jpg': [2],
        'Book/第02卷/第01话/001.jpg': [3],
      });
      store.texts['/library/漫画 %.cbz.metadata.json'] = RemoteTextFile(
        content: jsonEncode({
          'chapters': [
            {'title': '选集/第01话', 'start': 1, 'end': 2},
            {'title': '附录', 'start': 3, 'end': 3},
          ],
        }),
      );
      final info = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(info.success, isTrue, reason: info.errorMessage);
      expect(info.data.chapters!.allChapters, {
        '__cbz_range_0': '选集/第01话',
        '__cbz_range_1': '附录',
      });
      expect(info.data.chapterGroups, isEmpty);
      expect(info.data.chapterPageCounts, {
        '__cbz_range_0': 2,
        '__cbz_range_1': 1,
      });
      final pages = await source.loadComicPages!(
        '/library/漫画 %.cbz',
        '__cbz_range_1',
      );
      expect(
        await ImageDownloader.loadComicImageBytes(
          pages.data.single,
          source.key,
          info.data.id,
          '__cbz_range_1',
        ),
        [3],
      );
    },
  );

  test(
    'partial sidecar overrides embedded fields and removal restores them',
    () async {
      const sidecar = '/library/漫画 %.cbz.metadata.json';
      var scraped = 0;
      RemoteLibrarySource.configureMetadataScraper((_) async {
        scraped++;
        return null;
      });
      store.texts[sidecar] = RemoteTextFile(
        content: jsonEncode({'title': 'Sidecar title'}),
      );
      store.texts['/library/metadata.json'] = RemoteTextFile(
        content: jsonEncode({
          'title': 'Directory only',
          'author': 'Other',
          'tags': ['other'],
        }),
      );
      expect((await engine.synchronize()).success, isTrue);
      await engine.waitForBackgroundTasks();
      expect(ranges, isEmpty);
      expect(store.stats, 0);
      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data.single.title, 'Sidecar title');
      final info = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(info.success, isTrue, reason: info.errorMessage);
      expect(info.data.title, 'Sidecar title');
      expect(info.data.tags['作者'], ['Author']);
      expect(info.data.tags['标签'], ['comic']);
      expect(info.data.maxPage, 2);
      final pages = await source.loadComicPages!('/library/漫画 %.cbz', null);
      final requests = ranges.length;
      store.texts.remove(sidecar);
      await engine.synchronize(force: true);
      await engine.waitForBackgroundTasks();
      final restored = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(restored.data.title, 'Cloud book');
      expect(
        (await source.loadComicPages!('/library/漫画 %.cbz', null)).data,
        pages.data,
      );
      expect(ranges, hasLength(requests));
      expect(store.textReads, isNot(contains('/library/metadata.json')));
      expect(store.writes, 0);
      expect(scraped, 0);
    },
  );

  for (final extension in ['zip', 'CBZ']) {
    test(
      'scrapes $extension once after inspection into its own sidecar',
      () async {
        archiveName = '漫画 %.$extension';
        final id = '/library/$archiveName';
        final sidecar = '$id.metadata.json';
        final cover = '$id.cover.jpg';
        zip = createZip(revision, includeMetadata: false);
        final original = Uint8List.fromList(zip);
        store.backend = StorageBackend.webdav;
        store.texts[cover] = const RemoteTextFile(content: '');
        final scrapedInputs = <RemoteLibraryMetadataInput>[];
        RemoteLibrarySource.configureMetadataScraper((input) async {
          scrapedInputs.add(input);
          return const ComicMetaData(
            title: 'Matched title',
            author: 'Scraped author',
            tags: ['matched'],
            bangumiSubjectId: 123,
            chapters: [ComicChapter(title: 'Part', start: 1, end: 2)],
          );
        });
        expect((await engine.synchronize()).success, isTrue);
        await engine.waitForBackgroundTasks();
        expect(ranges, isNotEmpty);
        expect(scrapedInputs.single.title, '漫画 %');
        expect(scrapedInputs.single.directoryTitle, 'library');
        expect(scrapedInputs.single.fileNames, contains('漫画 %.$extension'));
        expect(
          jsonDecode(store.texts[sidecar]!.content)['bangumiSubjectId'],
          123,
        );
        expect(store.textWrites.single.path, sidecar);
        expect(store.textWrites.single.createOnly, isTrue);
        expect(zip, original);
        final requests = ranges.length;
        final list = await source.explorePages.single.loadPage!(1);
        expect(list.data.single.title, 'Matched title');
        expect(list.data.single.cover, cover);
        final info = await source.loadComicInfo!(id);
        expect(info.success, isTrue, reason: info.errorMessage);
        expect(info.data.maxPage, 2);
        expect(info.data.chapters!.titles, ['Part']);
        await engine.synchronize(force: true);
        await engine.waitForBackgroundTasks();
        expect((await source.loadComicInfo!(id)).data.title, 'Matched title');
        expect(scrapedInputs, hasLength(1));
        expect(ranges, hasLength(requests));
      },
    );
  }

  test(
    'cached archive inspection adopts embedded metadata without scraping',
    () async {
      const id = '/library/漫画 %.cbz';
      zip = createZip(revision, bangumiSubjectId: 456);
      store.backend = StorageBackend.webdav;
      var enabled = false;
      var scraped = 0;
      final detected = <(String, int)>[];
      RemoteLibrarySource.configureMetadataScraper((_) async {
        scraped++;
        return null;
      }, isEnabled: () => enabled);
      RemoteLibrarySource.configureMetadataSubjectHandler(({
        required scopeId,
        required sourceKey,
        required comicId,
        required subjectId,
      }) {
        detected.add((comicId, subjectId));
      });
      addTearDown(
        () => RemoteLibrarySource.configureMetadataSubjectHandler(null),
      );

      expect((await engine.synchronize()).success, isTrue);
      await engine.waitForBackgroundTasks();
      expect(ranges, isEmpty);
      expect(detected, isEmpty);

      enabled = true;
      await engine.processCachedMetadata();
      await engine.waitForBackgroundTasks();
      expect(ranges, isNotEmpty);
      expect(detected, [(id, 456)]);
      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data.single.title, 'Cloud book');
      final requests = ranges.length;
      expect((await engine.synchronize(force: true)).success, isTrue);
      await engine.waitForBackgroundTasks();
      expect(ranges, hasLength(requests));
      expect(scraped, 0);
      expect(store.textWrites, isEmpty);
    },
  );

  test(
    'manual binding creates a sidecar and preserves embedded chapters and keys',
    () async {
      zip = createZip(
        revision,
        chapters: [
          {'title': 'First', 'start': 1, 'end': 1},
          {'title': 'Second', 'start': 2, 'end': 2},
        ],
      );
      store.backend = StorageBackend.webdav;
      final info = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(info.success, isTrue, reason: info.errorMessage);
      final chapter = info.data.chapters!.ids.first;
      final pages = await source.loadComicPages!('/library/漫画 %.cbz', chapter);
      final requests = ranges.length;
      final original = Uint8List.fromList(zip);
      await engine.writeMetadata(
        '/library/漫画 %.cbz',
        const ComicMetaData(
          title: 'Bound title',
          author: 'Bound author',
          tags: ['bound'],
          bangumiSubjectId: 456,
        ),
      );
      expect(store.textWrites.single.path, '/library/漫画 %.cbz.metadata.json');
      expect(store.textWrites.single.createOnly, isTrue);
      final updated = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(updated.data.title, 'Bound title');
      expect(updated.data.chapters!.titles, ['First', 'Second']);
      expect(
        (await source.loadComicPages!('/library/漫画 %.cbz', chapter)).data,
        pages.data,
      );
      expect(updated.data.maxPage, 2);
      expect(zip, original);
      expect(ranges, hasLength(requests));
    },
  );

  test(
    'sidecar binding remerges a concurrent edit using its latest ETag',
    () async {
      const sidecar = '/library/漫画 %.cbz.metadata.json';
      store.backend = StorageBackend.webdav;
      store.texts[sidecar] = RemoteTextFile(
        content: jsonEncode({'title': 'Before', 'custom': 'original'}),
        eTag: '"first"',
      );
      await source.loadComicInfo!('/library/漫画 %.cbz');
      store.beforeWrite = (path) async {
        store.texts[path] = RemoteTextFile(
          content: jsonEncode({
            'title': 'Concurrent',
            'custom': 'newer',
            'chapters': [
              {'title': 'Preserved', 'start': 1, 'end': 2},
            ],
          }),
          eTag: '"newer"',
        );
      };
      await engine.writeMetadata(
        '/library/漫画 %.cbz',
        const ComicMetaData(
          title: 'Bound title',
          author: 'New author',
          tags: ['new'],
          bangumiSubjectId: 789,
        ),
      );
      expect(store.textWrites.map((write) => write.ifMatch), [
        '"first"',
        '"newer"',
      ]);
      final document = jsonDecode(store.texts[sidecar]!.content);
      expect(document['custom'], 'newer');
      expect(document['chapters'].single['title'], 'Preserved');
      expect(document['bangumiSubjectId'], 789);
      final info = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(info.data.title, 'Bound title');
      expect(info.data.chapters!.titles, ['Preserved']);
    },
  );

  for (final content in [
    '{broken',
    jsonEncode({
      'title': 'Invalid range',
      'chapters': [
        {'title': 'Bad', 'start': 1, 'end': 99},
      ],
    }),
  ]) {
    test(
      'invalid sidecar falls back without overwriting existing metadata: $content',
      () async {
        const sidecar = '/library/漫画 %.cbz.metadata.json';
        store.texts[sidecar] = RemoteTextFile(content: content);
        var scraped = 0;
        RemoteLibrarySource.configureMetadataScraper((_) async {
          scraped++;
          return null;
        });
        await engine.synchronize();
        await engine.waitForBackgroundTasks();
        final info = await source.loadComicInfo!('/library/漫画 %.cbz');
        expect(info.success, isTrue, reason: info.errorMessage);
        await engine.waitForBackgroundTasks();
        expect(info.data.title, 'Cloud book');
        expect(info.data.maxPage, 2);
        expect(scraped, 0);
        expect(store.writes, 0);
        expect(store.texts[sidecar]!.content, content);
      },
    );
  }

  for (final status in ['noMatch', 'failed']) {
    test('archive scrape $status skips inspection on refresh', () async {
      zip = createZip(revision, includeMetadata: false);
      final previousClock = RemoteLibrarySource.metadataNowProvider;
      RemoteLibrarySource.metadataNowProvider = () => 0;
      addTearDown(
        () => RemoteLibrarySource.metadataNowProvider = previousClock,
      );
      var scraped = 0;
      RemoteLibrarySource.configureMetadataScraper((_) async {
        scraped++;
        if (status == 'failed') throw StateError('Scraper unavailable');
        return null;
      });
      expect((await engine.synchronize()).success, isTrue);
      await engine.waitForBackgroundTasks();
      expect(scraped, 1);
      expect(ranges, isNotEmpty);
      final requests = ranges.length;
      final stats = store.stats;

      zip = createZip(++revision, includeMetadata: false);
      expect((await engine.synchronize(force: true)).success, isTrue);
      await engine.processCachedMetadata();
      await engine.waitForBackgroundTasks();
      expect(ranges, hasLength(requests));
      expect(store.stats, stats);
      expect(scraped, 1);
      expect(store.writes, 0);
    });
  }

  test(
    'closing a library cancels archive queries queued during cooldown',
    () async {
      RemoteLibrarySource.archiveSchedulerFactory = () =>
          RemoteReadScheduler(minInterval: Duration.zero)
            ..defer(retryAfter: '3600');
      final reading = source.loadComicInfo!('/library/漫画 %.cbz');
      await pumpEventQueue();
      expect(store.stats, 0);
      await engine.cancel();
      final result = await reading;
      expect(result.success, isFalse);
      expect(store.stats, 0);
      expect(ranges, isEmpty);
    },
  );

  test(
    'libraries on one account share their scheduler and range cache',
    () async {
      var schedulers = 0;
      RemoteLibrarySource.archiveSchedulerFactory = () {
        schedulers++;
        return RemoteReadScheduler(minInterval: Duration.zero);
      };
      final first = await source.loadComicInfo!('/library/漫画 %.cbz');
      expect(first.success, isTrue, reason: first.errorMessage);
      final requests = ranges.length;
      final other = RemoteLibraryEngine(
        library: const RemoteLibrary(
          id: 'second-library',
          sourceKey: 'second-source',
          accountId: 'archive-account',
          directories: ['/library/'],
          name: 'Second library',
          autoRefresh: false,
        ),
        store: store,
      );
      try {
        final info = await other.create().loadComicInfo!('/library/漫画 %.cbz');
        expect(info.success, isTrue, reason: info.errorMessage);
        expect(info.data.title, first.data.title);
        expect(schedulers, 1);
        expect(ranges.length, requests);
      } finally {
        await other.cancel();
      }
    },
  );

  test(
    'opening the lazy list cover resolves the ZIP index and cover entry',
    () async {
      await engine.synchronize();
      await engine.waitForBackgroundTasks();
      final list = await source.explorePages.single.loadPage!(1);
      final cover = await ImageDownloader.loadThumbnail(
        list.data.single.cover,
        source.key,
      ).last;
      expect(cover.imageBytes, [9, 1]);
      expect(
        ranges.fold(0, (sum, range) => sum + range.$2),
        lessThan(zip.length),
      );
    },
  );

  for (final hasDownloadETag in [false, true]) {
    test('uses CDN validators independently of directory metadata '
        '(download ETag: $hasDownloadETag)', () async {
      downloadETagPrefix = hasDownloadETag ? 'cdn' : null;
      downloadModified = DateTime.utc(2026, 7, 5, 18, 10, 49);
      zip = createZip(revision, distantPage: true);
      expect((await engine.synchronize()).success, isTrue);
      await engine.waitForBackgroundTasks();
      final list = await source.explorePages.single.loadPage!(1);
      final cover = await ImageDownloader.loadThumbnail(
        list.data.single.cover,
        source.key,
      ).last;
      expect(cover.imageBytes, [9, 1]);
      final pages = await source.loadComicPages!('/library/漫画 %.cbz', null);
      expect(pages.success, isTrue, reason: pages.errorMessage);
      expect(
        await ImageDownloader.loadComicImageBytes(
          pages.data.first,
          source.key,
          '/library/漫画 %.cbz',
          '',
        ),
        [2, 1],
      );
      expect(
        await ImageDownloader.loadComicImageBytes(
          pages.data.last,
          source.key,
          '/library/漫画 %.cbz',
          '',
        ),
        [20, 1],
      );
      expect(conditions.first, (null, null));
      final expected = hasDownloadETag
          ? ('"cdn-1"', null)
          : (null, HttpDate.format(downloadModified!));
      expect(conditions, contains(expected));
      expect(
        conditions.where((condition) => condition != (null, null)),
        everyElement(expected),
      );
      expect(
        ranges.fold(0, (sum, range) => sum + range.$2),
        lessThan(zip.length),
      );
    });
  }

  test(
    'refresh changes page identities and never writes metadata into a file',
    () async {
      await engine.synchronize();
      await engine.waitForBackgroundTasks();
      final first = await source.loadComicPages!('/library/漫画 %.cbz', null);
      expect(first.success, isTrue, reason: first.errorMessage);
      revision = 2;
      zip = createZip(revision);
      await engine.synchronize(force: true);
      await engine.waitForBackgroundTasks();
      final next = await source.loadComicPages!('/library/漫画 %.cbz', null);
      expect(next.success, isTrue, reason: next.errorMessage);
      expect(next.data.first, isNot(first.data.first));
      expect(
        await ImageDownloader.loadComicImageBytes(
          next.data.first,
          source.key,
          '/library/漫画 %.cbz',
          '',
        ),
        [2, 2],
      );
      expect(store.writes, 0);
    },
  );

  test(
    'a cancelled thumbnail does not cancel an active details waiter',
    () async {
      await engine.synchronize();
      await engine.waitForBackgroundTasks();
      final list = await source.explorePages.single.loadPage!(1);
      final config = await source.getThumbnailLoadingConfig!(
        list.data.single.cover,
      );
      final token = CancelToken();
      final gate = responseGate = Completer<void>();
      final started = responseStarted = Completer<void>();
      final first = (config['loadBytes'] as ComicImageBytesLoader)(token);
      final cancelled = expectLater(first, throwsA(isA<DioException>()));
      await started.future;
      final details = source.loadComicInfo!('/library/漫画 %.cbz');
      token.cancel('Thumbnail unmounted');
      gate.complete();
      await cancelled;
      final result = await details;
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(result.data.title, 'Cloud book');
    },
  );

  test(
    'force refresh applies the new version while an old index is loading',
    () async {
      await engine.synchronize();
      await engine.waitForBackgroundTasks();
      final gate = responseGate = Completer<void>();
      final started = responseStarted = Completer<void>();
      final oldOpen = source.loadComicInfo!('/library/漫画 %.cbz');
      await started.future;
      revision = 2;
      zip = createZip(revision);
      final listed = store.listed = Completer<void>();
      final refreshing = engine.synchronize(force: true);
      await listed.future;
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await oldOpen;
      final refreshed = await refreshing;
      expect(refreshed.success, isTrue, reason: refreshed.errorMessage);
      await engine.waitForBackgroundTasks();
      final pages = await source.loadComicPages!('/library/漫画 %.cbz', null);
      expect(pages.success, isTrue, reason: pages.errorMessage);
      expect(
        await ImageDownloader.loadComicImageBytes(
          pages.data.first,
          source.key,
          '/library/漫画 %.cbz',
          '',
        ),
        [2, 2],
      );
    },
  );

  test(
    'classification and overlapping roots retain full archive identities',
    () async {
      await engine.cancel();
      store.nested = true;
      engine = RemoteLibraryEngine(
        library: const RemoteLibrary(
          id: 'nested',
          sourceKey: 'nested-source',
          accountId: 'archive-account',
          directories: ['/library/', '/library/category/'],
          name: 'Nested',
          autoRefresh: false,
        ),
        store: store,
      );
      source = engine.create();
      expect((await engine.synchronize()).success, isTrue);
      await engine.waitForBackgroundTasks();
      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data.map((comic) => comic.id), [
        '/library/category/漫画 %.cbz',
      ]);
      expect(ranges, isEmpty);
      expect(store.links, 0);
    },
  );
}

class _ArchiveStore implements RemoteFileStore {
  _ArchiveStore(this.file, this.remoteLink);
  final RemoteEntry Function() file;
  final RemoteLink remoteLink;
  var nested = false;
  var links = 0;
  var stats = 0;
  var downloads = 0;
  var writes = 0;
  var backend = StorageBackend.openlist;
  final texts = <String, RemoteTextFile>{};
  final textReads = <String>[];
  final textWrites =
      <
        ({
          String path,
          bool createOnly,
          String? ifMatch,
          int? ifUnmodifiedSince,
        })
      >[];
  Future<void> Function(String path)? beforeWrite;
  Completer<void>? listed;

  @override
  StorageAccount get account => StorageAccount(
    id: 'archive-account',
    backend: backend,
    driver: 'GoogleDrive',
    name: 'Archive account',
    authorization: {},
  );
  @override
  Future<List<RemoteEntry>> list(
    String directory, {
    bool refresh = false,
  }) async {
    listed?.complete();
    listed = null;
    return nested && directory == '/library/'
        ? const [
            RemoteEntry(
              name: 'category',
              path: '/library/category/',
              isDirectory: true,
            ),
          ]
        : [
            file(),
            for (final entry in texts.entries)
              if (entry.key.substring(0, entry.key.lastIndexOf('/') + 1) ==
                  directory)
                RemoteEntry(
                  name: entry.key.split('/').last,
                  path: entry.key,
                  isDirectory: false,
                  eTag: entry.value.eTag,
                  modifiedAt: entry.value.modifiedAt,
                ),
          ];
  }

  @override
  Future<RemoteEntry> stat(String path) async {
    stats++;
    return file();
  }

  @override
  Future<RemoteLink> link(String path, {bool refresh = false}) async {
    links++;
    return remoteLink;
  }

  @override
  Future<void> cancelAll() async {}
  @override
  Future<void> download(
    String remotePath,
    String localPath, {
    void Function(RemoteTransferProgress)? onProgress,
  }) async {
    downloads++;
  }

  @override
  Future<RemoteTextFile> readText(String path) async {
    textReads.add(path);
    return texts[path] ??
        (throw const RemoteStorageException('Not found', code: '404'));
  }

  @override
  Future<RemoteWriteResult> writeText(
    String path,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  }) async {
    writes++;
    textWrites.add((
      path: path,
      createOnly: createOnly,
      ifMatch: ifMatch,
      ifUnmodifiedSince: ifUnmodifiedSince,
    ));
    final hook = beforeWrite;
    beforeWrite = null;
    await hook?.call(path);
    final previous = texts[path];
    if (createOnly && previous != null ||
        ifMatch != null && previous?.eTag != ifMatch ||
        ifUnmodifiedSince != null &&
            previous?.modifiedAt != ifUnmodifiedSince) {
      throw RemoteLibraryPreconditionFailedException(path);
    }
    final eTag = '"sidecar-$writes"';
    texts[path] = RemoteTextFile(
      content: content,
      eTag: eTag,
      modifiedAt: writes,
    );
    return RemoteWriteResult(eTag: eTag, modifiedAt: writes);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
