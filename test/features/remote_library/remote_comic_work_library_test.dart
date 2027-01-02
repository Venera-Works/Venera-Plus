import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as archive;
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:pdfrx/pdfrx.dart';
import 'package:venera_plus/app_runtime/app_runtime.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/features/remote_library/remote_library_repository.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/network/images.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'package:venera_plus/network/request_scope.dart';

const _pdfSize = 6 * 1024 * 1024;
const _pageOffsets = [512 * 1024, 5 * 512 * 1024, 9 * 512 * 1024];
typedef _TrackedRange = ({String path, int offset, int length});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory directory;
  late _MultiFileStore store;
  late _PdfProbe probe;
  late HttpServer server;
  late RemoteLibraryEngine engine;
  late ComicSource source;
  final ranges = <_TrackedRange>[];
  final fullImagePaths = <String>{};
  final clients = <Dio>[];
  var nonRangeRequests = 0;

  setUp(() async {
    await RemoteLibrarySource.resetCacheForTesting();
    directory = Directory.systemTemp.createTempSync('remote-work-library-');
    App.dataPath = directory.path;
    App.cachePath = directory.path;
    CacheManager.debugDisableInitialScan = true;
    RemoteLibrarySource.configureMetadataScraper(null);
    RemoteLibrarySource.configureMetadataWriteGuard(null);
    appdata.implicitData.clear();
    RemoteLibrarySource.archiveSchedulerFactory = () =>
        RemoteReadScheduler(minInterval: Duration.zero);
    ranges.clear();
    fullImagePaths.clear();
    nonRangeRequests = 0;
    probe = _PdfProbe();
    RemotePdfReader.debugOpenDocument = probe.open;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      expect(request.headers.value('x-cloud-auth'), 'preserved');
      final path = request.uri.queryParameters['path'];
      final file = store.files[path];
      if (file == null) {
        request.response.statusCode = 404;
        await request.response.close();
        return;
      }
      final rangeHeader = request.headers.value('range');
      final match = RegExp(
        r'^bytes=(\d+)-(\d+)$',
      ).firstMatch(rangeHeader ?? '');
      if (match == null) {
        nonRangeRequests++;
        if (rangeHeader == null && fullImagePaths.contains(path)) {
          request.response.headers.contentType = ContentType('image', 'jpeg');
          request.response.add(file.bytes);
        } else {
          request.response.statusCode = 400;
        }
        await request.response.close();
        return;
      }
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      ranges.add((path: path!, offset: start, length: end - start + 1));
      request.response.statusCode = 206;
      request.response.headers.set(
        'content-range',
        'bytes $start-$end/${file.bytes.length}',
      );
      if (file.eTag != null) {
        request.response.headers.set('etag', file.eTag!);
      }
      if (file.modifiedAt != null) {
        request.response.headers.set(
          'last-modified',
          HttpDate.format(
            DateTime.fromMillisecondsSinceEpoch(file.modifiedAt!),
          ),
        );
      }
      try {
        request.response.add(file.bytes.sublist(start, end + 1));
        await request.response.close();
      } on SocketException {
        // Client connection closed
      } on HttpException {
        // Client stream interrupted
      }
    });

    store = _MultiFileStore(
      RemoteLink(
        url: 'http://127.0.0.1:${server.port}/file',
        headers: const {'x-cloud-auth': 'preserved'},
      ),
    );
    engine = RemoteLibraryEngine(
      library: const RemoteLibrary(
        id: 'work-library',
        sourceKey: 'work-source',
        accountId: 'work-account',
        directories: ['/library/'],
        name: 'Work library',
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
    RemotePdfReader.debugOpenDocument = null;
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
    await server.close(force: true);
    directory.deleteSync(recursive: true);
  });

  test(
    'one work groups mixed non-overlapping volumes without opening files',
    () async {
      store.addFile(
        '/library/混排作品 %/Nedpy_01.cbz',
        _createZip(1),
        eTag: '"cbz-v1"',
      );
      store.addFile(
        '/library/混排作品 %/Nedpy_02.epub',
        _createEpub(1),
        eTag: '"epub-v1"',
      );
      store.addFile(
        '/library/混排作品 %/Nedpy_03.pdf',
        _createPdfBytes(1),
        eTag: '"pdf-v1"',
      );

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      expect(ranges, isEmpty);
      expect(store.links, 0);
      expect(store.stats, 0);
      expect(store.downloads, 0);
      expect(nonRangeRequests, 0);

      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data, hasLength(1));
      final item = list.data.single;
      expect(item.id.startsWith(remoteComicWorkPrefix), isTrue);
      final location = RemoteComicWork.location(item.id);
      expect(location.directory, '/library/混排作品 %/');
      expect(location.family, isNull);
      expect(item.title, '混排作品 %');
      expect(ranges, isEmpty);

      final info = await source.loadComicInfo!(item.id);
      expect(info.success, isTrue, reason: info.errorMessage);
      expect(info.data.title, '混排作品 %');
      expect(info.data.chapters!.isGrouped, isFalse);
      expect(info.data.chapters!.allChapters.length, 3);
      expect(info.data.chapters!.allChapters.keys.toList(), [
        '/library/混排作品 %/Nedpy_01.cbz',
        '/library/混排作品 %/Nedpy_02.epub',
        '/library/混排作品 %/Nedpy_03.pdf',
      ]);
      expect(info.data.chapters!.allChapters.values.toList(), [
        'Nedpy_01',
        'Nedpy_02',
        'Nedpy_03',
      ]);
      expect(ranges, isEmpty);

      final pagesRes = await source.loadComicPages!(
        item.id,
        '/library/混排作品 %/Nedpy_02.epub',
      );
      expect(pagesRes.success, isTrue, reason: pagesRes.errorMessage);
      expect(ranges, isNotEmpty);
      expect(
        ranges.every((r) => r.path == '/library/混排作品 %/Nedpy_02.epub'),
        isTrue,
        reason: 'Only the selected volume must be opened',
      );
    },
  );

  test(
    'refresh replaces stale directory comics with one work in each ZIP layout',
    () async {
      const title = '神鬼妖怪桃花緣';
      const folder = '[yam]神鬼妖怪桃花緣 [Chinese]';
      final coverBytes = image.encodeJpg(image.Image(width: 4, height: 4));
      final firstPages = [
        image.encodeJpg(image.Image(width: 6, height: 4)),
        image.encodeJpg(image.Image(width: 8, height: 4)),
      ];
      final volumes = [
        _createZip(1, cover: coverBytes, firstPage: firstPages[0]),
        _createZip(2, firstPage: firstPages[1]),
      ];
      final library = engine.library;
      final repository = RemoteLibraryRepository.instance;
      final cacheKey = 'remote-library:${library.id}';
      await repository.setLastSuccessfulSync(cacheKey, 1);

      for (final (root, zipSubdirectory) in const [
        ('/nested/.标准/', 'zip/'),
        ('/flat/.标准/', ''),
      ]) {
        final folderId = '$root$folder/';
        final volumePaths = [
          '$folderId$zipSubdirectory[yam] $title 1卷.zip',
          '$folderId$zipSubdirectory[yam] $title 2卷.zip',
        ];
        store.texts['${folderId}metadata.json'] = RemoteTextFile(
          content: jsonEncode({'title': title, 'author': 'yam', 'tags': []}),
        );
        for (var i = 0; i < volumePaths.length; i++) {
          store.addFile(volumePaths[i], volumes[i]);
        }
        await repository.upsertSummaries(cacheKey, [
          RemoteLibraryCachedComic(
            id: folderId,
            sortIndex: 0,
            title: title,
            author: '',
            tags: const [],
            cover: '',
            snapshot: null,
            remoteETag: null,
            remoteModifiedAt: null,
          ),
        ], rootPath: root);

        await engine.cancel();
        engine = RemoteLibraryEngine(
          library: library.copyWith(directories: [root]),
          store: store,
        );
        source = engine.create();
        final loadPage = source.explorePages.single.loadPage!;

        final oldList = await loadPage(1);
        expect(oldList.success, isTrue, reason: oldList.errorMessage);
        expect(oldList.data.map((comic) => comic.id), [folderId], reason: root);
        final oldSearch = await engine.loadComics(
          1,
          keyword: title,
          showAuthor: true,
        );
        expect(oldSearch.success, isTrue, reason: oldSearch.errorMessage);
        expect(oldSearch.data.map((comic) => comic.id), [
          folderId,
        ], reason: root);

        final sync = await engine.synchronize(force: true, deep: false);
        await engine.waitForBackgroundTasks();
        expect(sync.success, isTrue, reason: sync.errorMessage);
        final list = await loadPage(1);
        expect(list.success, isTrue, reason: list.errorMessage);
        expect(list.data, hasLength(1), reason: root);
        final work = list.data.single;
        expect(work.id, startsWith(remoteComicWorkPrefix));
        expect(RemoteComicWork.location(work.id), (
          directory: folderId,
          family: null,
        ));
        expect(work.title, title);
        final search = await engine.loadComics(
          1,
          keyword: title,
          showAuthor: true,
        );
        expect(search.success, isTrue, reason: search.errorMessage);
        expect(search.data.map((comic) => comic.id), [work.id], reason: root);

        final info = await source.loadComicInfo!(work.id);
        expect(info.success, isTrue, reason: info.errorMessage);
        expect(info.data.chapters!.allChapters.keys, volumePaths);
        final cover = await ImageDownloader.loadThumbnail(
          work.cover,
          source.key,
          work.id,
        ).last;
        expect(cover.imageBytes, coverBytes);
        for (var i = 0; i < volumePaths.length; i++) {
          final volume = volumePaths[i];
          final pages = await source.loadComicPages!(work.id, volume);
          expect(pages.success, isTrue, reason: pages.errorMessage);
          expect(
            await ImageDownloader.loadComicImageBytes(
              pages.data.first,
              source.key,
              work.id,
              volume,
            ),
            firstPages[i],
            reason: volume,
          );
        }

        final refresh = await engine.synchronize(force: true, deep: false);
        await engine.waitForBackgroundTasks();
        expect(refresh.success, isTrue, reason: refresh.errorMessage);
        final refreshedList = await loadPage(1);
        expect(
          refreshedList.success,
          isTrue,
          reason: refreshedList.errorMessage,
        );
        expect(refreshedList.data.map((comic) => comic.id), [
          work.id,
        ], reason: root);
      }
    },
  );

  test(
    'a directory comic needs readable pages alongside ZIP volumes',
    () async {
      const folderId = '/library/Sidecar Cover Work/';
      const coverPath = '${folderId}cover.jpg';
      const pagePath = '${folderId}001.jpg';
      const volumePaths = [
        '${folderId}Sidecar Cover Work 1卷.zip',
        '${folderId}Sidecar Cover Work 2卷.zip',
      ];
      final coverBytes = image.encodeJpg(image.Image(width: 4, height: 4));
      final pageBytes = image.encodeJpg(image.Image(width: 8, height: 6));
      final archivePageBytes = image.encodeJpg(
        image.Image(width: 6, height: 6),
      );
      fullImagePaths.addAll([coverPath, pagePath]);
      store.texts['${folderId}metadata.json'] = const RemoteTextFile(
        content: '{"title":"Sidecar Cover Work","author":"","tags":[]}',
      );
      store.addFile(volumePaths[0], _createZip(1, firstPage: archivePageBytes));
      store.addFile(volumePaths[1], _createZip(2));
      store.addFile(coverPath, coverBytes);

      final sync = await engine.synchronize(force: true, deep: false);
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      final loadPage = source.explorePages.single.loadPage!;
      final coverOnly = await loadPage(1);
      expect(coverOnly.success, isTrue, reason: coverOnly.errorMessage);
      expect(coverOnly.data, hasLength(1));
      final onlyWork = coverOnly.data.single;
      expect(onlyWork.id, startsWith(remoteComicWorkPrefix));
      expect(RemoteComicWork.location(onlyWork.id), (
        directory: folderId,
        family: null,
      ));
      expect(onlyWork.cover, coverPath);
      final cover = await ImageDownloader.loadThumbnail(
        onlyWork.cover,
        source.key,
        onlyWork.id,
      ).last;
      expect(cover.imageBytes, coverBytes);

      store.addFile(pagePath, pageBytes);
      final refresh = await engine.synchronize(force: true, deep: false);
      await engine.waitForBackgroundTasks();
      expect(refresh.success, isTrue, reason: refresh.errorMessage);
      final mixed = await loadPage(1);
      expect(mixed.success, isTrue, reason: mixed.errorMessage);
      expect(mixed.data, hasLength(2));
      final pictureComic = mixed.data.singleWhere(
        (comic) => comic.id == folderId,
      );
      final archiveWork = mixed.data.singleWhere(
        (comic) => comic.id.startsWith(remoteComicWorkPrefix),
      );

      final pictures = await source.loadComicInfo!(pictureComic.id);
      expect(pictures.success, isTrue, reason: pictures.errorMessage);
      final picturePages = await source.loadComicPages!(pictureComic.id, null);
      expect(picturePages.success, isTrue, reason: picturePages.errorMessage);
      expect(picturePages.data, [pagePath]);
      expect(
        await ImageDownloader.loadComicImageBytes(
          picturePages.data.single,
          source.key,
          pictureComic.id,
          RemoteLibrarySource.rootChapterId,
        ),
        pageBytes,
      );

      final archives = await source.loadComicInfo!(archiveWork.id);
      expect(archives.success, isTrue, reason: archives.errorMessage);
      expect(archives.data.chapters!.allChapters.keys, volumePaths);
      final archivePages = await source.loadComicPages!(
        archiveWork.id,
        volumePaths.first,
      );
      expect(archivePages.success, isTrue, reason: archivePages.errorMessage);
      expect(
        await ImageDownloader.loadComicImageBytes(
          archivePages.data.first,
          source.key,
          archiveWork.id,
          volumePaths.first,
        ),
        archivePageBytes,
      );
    },
  );

  test(
    'selected EPUB, ZIP, and PDF volumes deliver exact image order and payload bytes',
    () async {
      store.addFile(
        '/library/混排作品 %/Nedpy_01.cbz',
        _createZip(1),
        eTag: '"cbz-v1"',
      );
      store.addFile(
        '/library/混排作品 %/Nedpy_02.epub',
        _createEpub(1),
        eTag: '"epub-v1"',
      );
      store.addFile(
        '/library/混排作品 %/Nedpy_03.pdf',
        _createPdfBytes(1),
        eTag: '"pdf-v1"',
      );

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      final list = await source.explorePages.single.loadPage!(1);
      final workId = list.data.single.id;

      // 1. EPUB spine ordering & image keys
      final epubPages = await source.loadComicPages!(
        workId,
        '/library/混排作品 %/Nedpy_02.epub',
      );
      expect(epubPages.success, isTrue, reason: epubPages.errorMessage);
      expect(epubPages.data, hasLength(3));
      for (final key in epubPages.data) {
        expect(key.startsWith(remoteComicWorkImagePrefix), isTrue);
        final parsed = RemoteComicWork.parseImageKey(key);
        expect(parsed.work, workId);
        expect(parsed.volume, '/library/混排作品 %/Nedpy_02.epub');
        expect(parsed.image, isNotNull);
      }
      expect(
        await ImageDownloader.loadComicImageBytes(
          epubPages.data[0],
          source.key,
          workId,
          '/library/混排作品 %/Nedpy_02.epub',
        ),
        [3, 1], // three
      );
      expect(
        await ImageDownloader.loadComicImageBytes(
          epubPages.data[1],
          source.key,
          workId,
          '/library/混排作品 %/Nedpy_02.epub',
        ),
        [1, 1], // one
      );
      expect(
        await ImageDownloader.loadComicImageBytes(
          epubPages.data[2],
          source.key,
          workId,
          '/library/混排作品 %/Nedpy_02.epub',
        ),
        [2, 1], // two
      );

      // 2. ZIP images & payloads
      final zipPages = await source.loadComicPages!(
        workId,
        '/library/混排作品 %/Nedpy_01.cbz',
      );
      expect(zipPages.success, isTrue, reason: zipPages.errorMessage);
      expect(zipPages.data, hasLength(3));
      expect(
        await ImageDownloader.loadComicImageBytes(
          zipPages.data[0],
          source.key,
          workId,
          '/library/混排作品 %/Nedpy_01.cbz',
        ),
        [1, 1],
      );
      expect(
        await ImageDownloader.loadComicImageBytes(
          zipPages.data[1],
          source.key,
          workId,
          '/library/混排作品 %/Nedpy_01.cbz',
        ),
        [2, 1],
      );
      expect(
        await ImageDownloader.loadComicImageBytes(
          zipPages.data[2],
          source.key,
          workId,
          '/library/混排作品 %/Nedpy_01.cbz',
        ),
        [3, 1],
      );

      // 3. PDF page rendering
      final pdfPages = await source.loadComicPages!(
        workId,
        '/library/混排作品 %/Nedpy_03.pdf',
      );
      expect(pdfPages.success, isTrue, reason: pdfPages.errorMessage);
      expect(pdfPages.data, hasLength(3));
      final pdfBytes = await ImageDownloader.loadComicImageBytes(
        pdfPages.data.first,
        source.key,
        workId,
        '/library/混排作品 %/Nedpy_03.pdf',
      );
      final pixel = _decodeJpeg(pdfBytes);
      expect(pixel.r, greaterThan(180));
      expect(pixel.b, lessThan(80));
    },
  );

  test('数字区间、紧贴书名的序号和小数卷按作品归组并保持数值顺序', () async {
    final files = {
      '数字卷': ['1-2', '3', '4-5', '6', '10'],
      '长瀞同学': ['长瀞同学01', '长瀞同学02', '长瀞同学10'],
      '欺凌者': ['欺凌者.01.0', '欺凌者.01.05', '欺凌者.01.5', '欺凌者.02.0', '欺凌者.03'],
    };
    final pdf = _createPdfBytes(1);
    for (final entry in files.entries) {
      for (final name in entry.value.reversed) {
        store.addFile('/library/${entry.key}/$name.pdf', pdf);
      }
    }
    final sync = await engine.synchronize();
    await engine.waitForBackgroundTasks();
    expect(sync.success, isTrue, reason: sync.errorMessage);
    final list = await source.explorePages.single.loadPage!(1);
    expect(list.data.map((item) => item.title), unorderedEquals(files.keys));
    for (final item in list.data) {
      final info = await source.loadComicInfo!(item.id);
      expect(info.success, isTrue, reason: info.errorMessage);
      final chapters = info.data.chapters!;
      expect(chapters.isGrouped, isFalse);
      expect(chapters.allChapters.values, files[item.title]);
    }
    expect(ranges, isEmpty);
  });

  test('嵌套作品只发布一次，数字卷、特别篇和全彩版保留各自分组', () async {
    final works = {
      '少女终末旅行': {
        '单行本': ['单行本/Snzmlx_01.pdf', '单行本/Snzmlx_02.pdf'],
        '官方同人': ['官方同人/1-2.pdf', '官方同人/3.pdf', '官方同人/4-5.pdf'],
      },
      '枪王黑泽': {
        '枪王黑泽': ['01.pdf', '02.pdf'],
        '枪王黑泽epub': [
          '枪王黑泽epub/枪王黑泽 - 第007-012話 (作者).epub',
          '枪王黑泽epub/枪王黑泽 - 第013-018話 (作者).epub',
          '枪王黑泽epub/枪王黑泽 - 特别篇IKnowYou (作者).epub',
        ],
      },
      'I”S': {
        'I”S': ['[完全版]Vol_01.zip', '[完全版]Vol_02.zip'],
        'IS【AI 全彩】': ['IS【AI 全彩】/Vol.01.pdf', 'IS【AI 全彩】/Vol.02.pdf'],
      },
    };
    final bytes = _createZip(1);
    for (final work in works.entries) {
      for (final group in work.value.values) {
        for (final member in group) {
          store.addFile('/library/分类/${work.key}/$member', bytes);
        }
      }
    }
    for (final refresh in [false, true]) {
      final sync = await engine.synchronize(force: refresh);
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data.map((item) => item.title), unorderedEquals(works.keys));
      for (final item in list.data) {
        final info = await source.loadComicInfo!(item.id);
        expect(info.success, isTrue, reason: info.errorMessage);
        final chapters = info.data.chapters!;
        final expected = works[item.title]!;
        expect(chapters.groups, unorderedEquals(expected.keys));
        for (final group in expected.entries) {
          expect(chapters.getGroup(group.key).keys, [
            for (final member in group.value)
              '/library/分类/${item.title}/$member',
          ]);
        }
      }
      expect(ranges, isEmpty);
    }
  });

  test('作者分类保留独立作品，单文件只有话号时沿用作品目录名', () async {
    final pdf = _createPdfBytes(1);
    for (final path in [
      '蓦然回首/第1话',
      '再见绘梨/短篇 再见绘梨',
      '炎拳pdf/炎拳_第01卷',
      '炎拳pdf/炎拳_第02卷',
    ]) {
      store.addFile('/library/藤本树/$path.pdf', pdf);
    }
    for (final title in ['作品甲', '作品乙']) {
      store.addFile('/library/另一作者/$title【AI 全彩】/01.pdf', pdf);
      store.addFile('/library/另一作者/$title【AI 全彩】/02.pdf', pdf);
    }
    final sync = await engine.synchronize();
    await engine.waitForBackgroundTasks();
    expect(sync.success, isTrue, reason: sync.errorMessage);
    final list = await source.explorePages.single.loadPage!(1);
    expect(
      list.data.map((item) => item.title),
      unorderedEquals(['蓦然回首', '短篇 再见绘梨', '炎拳pdf', '作品甲【AI 全彩】', '作品乙【AI 全彩】']),
    );
    final single = list.data.singleWhere((item) => item.title == '蓦然回首');
    expect(single.id, '/library/藤本树/蓦然回首/第1话.pdf');
    final info = await source.loadComicInfo!(single.id);
    expect(info.success, isTrue, reason: info.errorMessage);
    expect(info.data.title, '蓦然回首');
  });

  test(
    'explicit edition directories create native groups with stable member paths and preserve bare serial labels',
    () async {
      store.addFile(
        '/library/Nedpy/Epub格式/Nedpy_01.epub',
        _createEpub(1),
        eTag: '"epub-1"',
      );
      store.addFile(
        '/library/Nedpy/Epub格式/Nedpy_02.epub',
        _createEpub(1),
        eTag: '"epub-2"',
      );
      store.addFile(
        '/library/Nedpy/PDF/Nedpy_01.pdf',
        _createPdfBytes(1),
        eTag: '"pdf-1"',
      );
      store.addFile(
        '/library/Nedpy/PDF/Nedpy_02.pdf',
        _createPdfBytes(1),
        eTag: '"pdf-2"',
      );
      store.addFile(
        '/library/Nedpy/PDF/Nedpy_03.pdf',
        _createPdfBytes(1),
        eTag: '"pdf-3"',
      );
      store.addFile(
        '/library/Nedpy/PDF/Nedpy_04.pdf',
        _createPdfBytes(1),
        eTag: '"pdf-4"',
      );
      store.addFile(
        '/library/Nedpy/PDF/Nedpy_05.pdf',
        _createPdfBytes(1),
        eTag: '"pdf-5"',
      );
      store.addFile(
        '/library/Nedpy/PDF/Nedpy_45-53话.pdf',
        _createPdfBytes(1),
        eTag: '"pdf-45"',
      );

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data, hasLength(1));
      final workId = list.data.single.id;

      final info = await source.loadComicInfo!(workId);
      expect(info.success, isTrue, reason: info.errorMessage);
      expect(info.data.chapters!.isGrouped, isTrue);
      expect(info.data.chapters!.groups.toSet(), {'Epub格式', 'PDF'});

      final epubGroup = info.data.chapters!.getGroup('Epub格式');
      expect(epubGroup, {
        '/library/Nedpy/Epub格式/Nedpy_01.epub': 'Nedpy_01',
        '/library/Nedpy/Epub格式/Nedpy_02.epub': 'Nedpy_02',
      });

      final pdfGroup = info.data.chapters!.getGroup('PDF');
      expect(pdfGroup.keys.toList(), [
        '/library/Nedpy/PDF/Nedpy_01.pdf',
        '/library/Nedpy/PDF/Nedpy_02.pdf',
        '/library/Nedpy/PDF/Nedpy_03.pdf',
        '/library/Nedpy/PDF/Nedpy_04.pdf',
        '/library/Nedpy/PDF/Nedpy_05.pdf',
        '/library/Nedpy/PDF/Nedpy_45-53话.pdf',
      ]);
      expect(pdfGroup['/library/Nedpy/PDF/Nedpy_01.pdf'], 'Nedpy_01');
      expect(pdfGroup['/library/Nedpy/PDF/Nedpy_05.pdf'], 'Nedpy_05');
      expect(pdfGroup['/library/Nedpy/PDF/Nedpy_45-53话.pdf'], '第45–53话');
    },
  );

  test(
    'duplicate same volume across formats creates real ComicChapters.grouped alternate editions',
    () async {
      store.addFile(
        '/library/重合格式系列/Series Vol. 01.cbz',
        _createZip(1),
        eTag: '"cbz-1"',
      );
      store.addFile(
        '/library/重合格式系列/Series Vol. 01.epub',
        _createEpub(1),
        eTag: '"epub-1"',
      );
      store.addFile(
        '/library/重合格式系列/Series Vol. 02.cbz',
        _createZip(1),
        eTag: '"cbz-2"',
      );
      store.addFile(
        '/library/重合格式系列/Series Vol. 02.epub',
        _createEpub(1),
        eTag: '"epub-2"',
      );

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data, hasLength(1));
      final workId = list.data.single.id;

      final info = await source.loadComicInfo!(workId);
      expect(info.success, isTrue, reason: info.errorMessage);
      expect(info.data.chapters!.isGrouped, isTrue);
      expect(info.data.chapters!.groups.toSet(), {'CBZ', 'EPUB'});

      final cbzGroup = info.data.chapters!.getGroup('CBZ');
      expect(cbzGroup.keys.toList(), [
        '/library/重合格式系列/Series Vol. 01.cbz',
        '/library/重合格式系列/Series Vol. 02.cbz',
      ]);

      final epubGroup = info.data.chapters!.getGroup('EPUB');
      expect(epubGroup.keys.toList(), [
        '/library/重合格式系列/Series Vol. 01.epub',
        '/library/重合格式系列/Series Vol. 02.epub',
      ]);
      expect(info.data.chapters!.length, 4);
    },
  );

  test(
    'unrelated titles in flat library remain separate works and do not merge',
    () async {
      store.addFile(
        '/library/Series Alpha 01.cbz',
        _createZip(1),
        eTag: '"alpha-1"',
      );
      store.addFile(
        '/library/Series Alpha 02.cbz',
        _createZip(1),
        eTag: '"alpha-2"',
      );
      store.addFile(
        '/library/Series Beta 01.epub',
        _createEpub(1),
        eTag: '"beta-1"',
      );
      store.addFile(
        '/library/Series Beta 02.epub',
        _createEpub(1),
        eTag: '"beta-2"',
      );
      store.addFile(
        '/library/Standalone Special.cbz',
        _createZip(1),
        eTag: '"standalone-1"',
      );

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data, hasLength(3));

      final workAlpha = list.data.firstWhere((c) => c.title == 'Series Alpha');
      expect(workAlpha.id.startsWith(remoteComicWorkPrefix), isTrue);
      final locA = RemoteComicWork.location(workAlpha.id);
      expect(locA.directory, '/library/');
      expect(locA.family, 'Series Alpha');

      final workBeta = list.data.firstWhere((c) => c.title == 'Series Beta');
      expect(workBeta.id.startsWith(remoteComicWorkPrefix), isTrue);
      final locB = RemoteComicWork.location(workBeta.id);
      expect(locB.directory, '/library/');
      expect(locB.family, 'Series Beta');

      final standalone = list.data.firstWhere(
        (c) => c.title == 'Standalone Special',
      );
      expect(standalone.id.startsWith(remoteComicWorkPrefix), isFalse);
      expect(standalone.id, '/library/Standalone Special.cbz');

      final infoA = await source.loadComicInfo!(workAlpha.id);
      expect(infoA.data.chapters!.allChapters.keys.toList(), [
        '/library/Series Alpha 01.cbz',
        '/library/Series Alpha 02.cbz',
      ]);

      final infoB = await source.loadComicInfo!(workBeta.id);
      expect(infoB.data.chapters!.allChapters.keys.toList(), [
        '/library/Series Beta 01.epub',
        '/library/Series Beta 02.epub',
      ]);
    },
  );

  test(
    'reopen retains per-member parsed index cache and detects replaced volume',
    () async {
      store.addFile(
        '/library/Cache Test/Vol. 01.cbz',
        _createZip(1),
        eTag: '"v1"',
      );
      store.addFile(
        '/library/Cache Test/Vol. 02.cbz',
        _createZip(1),
        eTag: '"v1"',
      );

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      final list = await source.explorePages.single.loadPage!(1);
      final workId = list.data.single.id;

      final pages1 = await source.loadComicPages!(
        workId,
        '/library/Cache Test/Vol. 01.cbz',
      );
      expect(pages1.success, isTrue, reason: pages1.errorMessage);
      final rangeCountBefore = ranges.length;

      // Reopen library: cache retention
      await engine.cancel();
      engine = RemoteLibraryEngine(
        library: const RemoteLibrary(
          id: 'work-library',
          sourceKey: 'work-source',
          accountId: 'work-account',
          directories: ['/library/'],
          name: 'Work library',
          autoRefresh: false,
        ),
        store: store,
      );
      source = engine.create();

      final reopened = await source.loadComicPages!(
        workId,
        '/library/Cache Test/Vol. 01.cbz',
      );
      expect(reopened.success, isTrue, reason: reopened.errorMessage);
      expect(reopened.data, pages1.data);
      expect(
        ranges.length,
        rangeCountBefore,
        reason:
            'Cached parsed index must be retained without issuing new range requests',
      );

      // Replaced member with new revision
      store.addFile(
        '/library/Cache Test/Vol. 01.cbz',
        _createZip(2),
        eTag: '"v2"',
      );
      final sync2 = await engine.synchronize(force: true);
      await engine.waitForBackgroundTasks();
      expect(sync2.success, isTrue, reason: sync2.errorMessage);

      final newPages = await source.loadComicPages!(
        workId,
        '/library/Cache Test/Vol. 01.cbz',
      );
      expect(newPages.success, isTrue, reason: newPages.errorMessage);
      expect(ranges.length, greaterThan(rangeCountBefore));

      final newBytes = await ImageDownloader.loadComicImageBytes(
        newPages.data[0],
        source.key,
        workId,
        '/library/Cache Test/Vol. 01.cbz',
      );
      expect(newBytes, [1, 2]); // Revision 2 image bytes
    },
  );

  test(
    'metadata write targets root metadata.json for directory work and title.metadata.json for flat family',
    () async {
      store.addFile(
        '/library/Dir Comic/Vol. 01.cbz',
        _createZip(1),
        eTag: '"v1"',
      );
      store.addFile(
        '/library/Dir Comic/Vol. 02.cbz',
        _createZip(1),
        eTag: '"v1"',
      );
      store.addFile('/library/Flat Comic 01.cbz', _createZip(1), eTag: '"v1"');
      store.addFile('/library/Flat Comic 02.cbz', _createZip(1), eTag: '"v1"');

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data, hasLength(2));

      final dirItem = list.data.firstWhere((c) => c.title == 'Dir Comic');
      final flatItem = list.data.firstWhere((c) => c.title == 'Flat Comic');

      // 1. Directory work metadata write -> /library/Dir Comic/metadata.json
      await engine.writeMetadata(
        dirItem.id,
        const ComicMetaData(
          title: 'Updated Dir Comic',
          author: 'Dir Author',
          tags: ['Manga', 'Action'],
        ),
      );
      expect(
        store.texts.containsKey('/library/Dir Comic/metadata.json'),
        isTrue,
      );
      expect(store.textWrites.last.path, '/library/Dir Comic/metadata.json');
      final dirDocument =
          jsonDecode(store.texts['/library/Dir Comic/metadata.json']!.content)
              as Map;
      expect(dirDocument['title'], 'Updated Dir Comic');
      expect(dirDocument['author'], 'Dir Author');

      // 2. Flat family metadata write -> /library/Flat Comic.metadata.json
      await engine.writeMetadata(
        flatItem.id,
        const ComicMetaData(
          title: 'Updated Flat Comic',
          author: 'Flat Author',
          tags: ['Webtoon'],
        ),
      );
      expect(
        store.texts.containsKey('/library/Flat Comic.metadata.json'),
        isTrue,
      );
      expect(store.textWrites.last.path, '/library/Flat Comic.metadata.json');
      final flatDocument =
          jsonDecode(store.texts['/library/Flat Comic.metadata.json']!.content)
              as Map;
      expect(flatDocument['title'], 'Updated Flat Comic');
      expect(flatDocument['author'], 'Flat Author');
    },
  );

  test(
    'flat work identity survives adding and removing another title',
    () async {
      final bytes = _createZip(1);
      store.addFile('/library/Book A 01.cbz', bytes);
      store.addFile('/library/Book A 02.cbz', bytes);
      final firstSync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(firstSync.success, isTrue, reason: firstSync.errorMessage);
      final firstList = await source.explorePages.single.loadPage!(1);
      final saved = firstList.data.single;
      expect(saved.title, 'Book A');
      expect(RemoteComicWork.location(saved.id).family, 'Book A');
      await engine.writeMetadata(
        saved.id,
        const ComicMetaData(title: 'Book A', author: 'Author A', tags: []),
      );

      store.addFile('/library/Book B 01.cbz', bytes);
      store.addFile('/library/Book B 02.cbz', bytes);
      final expandedSync = await engine.synchronize(force: true);
      await engine.waitForBackgroundTasks();
      expect(expandedSync.success, isTrue, reason: expandedSync.errorMessage);
      final expanded = await source.explorePages.single.loadPage!(1);
      expect(
        expanded.data.firstWhere((item) => item.title == 'Book A').id,
        saved.id,
      );
      final info = await source.loadComicInfo!(saved.id);
      expect(info.data.tags['作者'], ['Author A']);
      expect(info.data.chapters!.allChapters.keys, [
        '/library/Book A 01.cbz',
        '/library/Book A 02.cbz',
      ]);
      expect(store.texts.keys, ['/library/Book A.metadata.json']);

      store.files.remove('/library/Book B 01.cbz');
      store.files.remove('/library/Book B 02.cbz');
      final reducedSync = await engine.synchronize(force: true);
      await engine.waitForBackgroundTasks();
      expect(reducedSync.success, isTrue, reason: reducedSync.errorMessage);
      final reduced = await source.explorePages.single.loadPage!(1);
      expect(reduced.data.single.id, saved.id);
    },
  );

  for (final layout in [
    (
      name: 'flat family',
      directory: '/library/',
      family: 'Saved 系列 %',
      members: ['Saved 系列 % 01.cbz', 'Saved 系列 % 02.cbz'],
      grouped: false,
    ),
    (
      name: 'work directory',
      directory: '/library/Saved 作品 %/',
      family: null,
      members: ['Vol. 01.cbz', 'Vol. 02.cbz'],
      grouped: false,
    ),
    (
      name: 'edition directories',
      directory: '/library/Saved 版本 %/',
      family: null,
      members: ['CBZ/Vol. 01.cbz', 'ZIP/Vol. 01.cbz'],
      grouped: true,
    ),
    (
      name: '单行本与官方同人',
      directory: '/library/少女终末旅行/',
      family: null,
      members: ['单行本/01.cbz', '官方同人/1-2.cbz', '官方同人/3.cbz'],
      grouped: true,
    ),
  ]) {
    test(
      'saved ${layout.name} opens without a local snapshot or index',
      () async {
        final bytes = _createZip(1);
        final members = [
          for (final name in layout.members) '${layout.directory}$name',
        ];
        for (final path in members) {
          store.addFile(path, bytes);
        }
        if (layout.family != null) {
          store.addFile('/library/Other Series 01.cbz', bytes);
          store.addFile('/library/Other Series 02.cbz', bytes);
        }
        final savedId = RemoteComicWork(
          directory: layout.directory,
          title: '',
          family: layout.family,
          volumes: [],
        ).id;

        final info = await source.loadComicInfo!(savedId);
        expect(info.success, isTrue, reason: info.errorMessage);
        expect(info.data.chapters!.allChapters.keys, members);
        expect(info.data.chapters!.isGrouped, layout.grouped);
        expect(store.links, 0);
        expect(ranges, isEmpty);

        final selected = members.last;
        final pages = await source.loadComicPages!(savedId, selected);
        expect(pages.success, isTrue, reason: pages.errorMessage);
        expect(pages.data, hasLength(3));
        expect(
          await ImageDownloader.loadComicImageBytes(
            pages.data.first,
            source.key,
            savedId,
            selected,
          ),
          [1, 1],
        );
        expect(ranges.map((range) => range.path).toSet(), {selected});
        expect(nonRangeRequests, 0);
        expect(store.downloads, 0);
      },
    );
  }

  test('work metadata updates preserve existing chapter ranges', () async {
    const root = '/library/Metadata Work/';
    const path = '${root}metadata.json';
    const chapters = [
      {'title': 'Opening', 'start': 1, 'end': 2},
      {'title': 'Finale', 'start': 3, 'end': 5},
    ];
    final bytes = _createZip(1);
    store.addFile('${root}Vol. 01.cbz', bytes);
    store.addFile('${root}Vol. 02.cbz', bytes);
    store.texts[path] = RemoteTextFile(
      content: jsonEncode({
        'title': 'Original title',
        'author': 'Original author',
        'tags': <String>[],
        'chapters': chapters,
        'extension': {'preserve': true},
      }),
      eTag: '"original"',
    );
    final id = RemoteComicWork(
      directory: root,
      title: 'Metadata Work',
      volumes: [],
    ).id;

    await engine.writeMetadata(
      id,
      const ComicMetaData(
        title: 'Updated title',
        author: 'Updated author',
        tags: ['Updated tag'],
      ),
    );

    final written = jsonDecode(store.texts[path]!.content) as Map;
    expect(written['title'], 'Updated title');
    expect(written['chapters'], chapters);
    expect(written['extension'], {'preserve': true});
  });

  group('夸克分卷作品刮削', () {
    const root = '/library/女儿的朋友/';
    const path = '${root}metadata.json';
    final id = RemoteComicWork(directory: root, title: '女儿的朋友', volumes: []).id;
    const matched = ComicMetaData(
      title: '女儿的朋友',
      author: '作者',
      tags: ['漫画'],
      bangumiSubjectId: 283966,
    );
    late _QuarkMetadataStore quark;
    late RemoteLibraryEngine library;

    setUp(() {
      quark = _QuarkMetadataStore(store.remoteLink);
      final bytes = _createZip(1);
      quark.addFile('${root}Vol. 01.cbz', bytes);
      quark.addFile('${root}Vol. 02.cbz', bytes);
      library = RemoteLibraryEngine(library: engine.library, store: quark);
      addTearDown(library.cancel);
      RemoteLibrarySource.configureMetadataScraper((_) async => matched);
    });

    test('仅在作品目录新建一份元数据，保留匹配条目和分卷', () async {
      final result = await library.retryMetadataScrape(id);
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(result.data, RemoteLibraryMetadataScrapeResult.matched);
      expect(quark.textWrites, isEmpty);
      expect(quark.texts.keys, [path]);
      final document = jsonDecode(quark.texts[path]!.content);
      expect(document['title'], matched.title);
      expect(document['author'], matched.author);
      expect(document['bangumiSubjectId'], matched.bangumiSubjectId);
      final details = await library.loadComicInfo(id);
      expect(details.data.chapters!.allChapters, hasLength(2));
    });

    test('整理后的 PDF 缩写和繁体 EPUB 共同匹配作品，保留两版共十五个分卷', () async {
      final previousToken = appdata.settings['bangumiAccessToken'];
      final previousUsername = appdata.settings['bangumiUsername'];
      appdata.settings['bangumiAccessToken'] = 'test-token';
      appdata.settings['bangumiUsername'] = 'test-user';
      addTearDown(() {
        appdata.settings['bangumiAccessToken'] = previousToken;
        appdata.settings['bangumiUsername'] = previousUsername;
      });
      final gateway = _MetadataGateway();
      gateway.subjects[283966] = const BangumiSubject(
        id: 283966,
        title: '女儿的朋友',
        nameCn: '女儿的朋友',
        originalTitle: '娘の友達',
        coverUrl: '',
        totalEpisodes: 62,
        totalVolumes: 7,
      );
      final bangumi = BangumiService.forTesting(gatewayFactory: (_) => gateway);
      RemoteLibrarySource.configureMetadataScraper(
        (input) =>
            scrapeBangumiMetadataForRemoteLibrary(input, service: bangumi),
      );
      quark.files.clear();
      final bytes = Uint8List(1);
      for (final part in [
        '01卷',
        '02卷',
        '03卷',
        '04卷',
        '05卷',
        '45-53话',
        '54-62话',
      ]) {
        quark.addFile('${root}01 Nedpy_PDF单页高清-62话-台版/Nedpy 第$part.pdf', bytes);
      }
      for (final part in [
        '01卷',
        '02卷',
        '03卷',
        '04卷',
        '05卷',
        '06卷',
        '51-55话',
        '56-62话',
      ]) {
        quark.addFile('$root【漫画】Epub格式/女兒的朋友 第$part.kepub.epub', bytes);
      }
      final result = await library.retryMetadataScrape(id);
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(result.data, RemoteLibraryMetadataScrapeResult.matched);
      expect(quark.texts.keys, [path]);
      expect(
        jsonDecode(quark.texts[path]!.content)['bangumiSubjectId'],
        283966,
      );
      final details = (await library.loadComicInfo(id)).data;
      expect(details.chapters!.allChapters, hasLength(15));
      expect(details.chapters!.isGrouped, isTrue);
      expect(ranges, isEmpty);
    });

    test('新建时发生同名冲突，读取并保留其他设备的文件', () async {
      const existing = RemoteTextFile(
        content: '{"title":"已有书名","author":"原作者","tags":[],"custom":1}',
      );
      quark.beforeWrite = (name, _) => quark.texts[name] = existing;
      final result = await library.retryMetadataScrape(id);
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(result.data, RemoteLibraryMetadataScrapeResult.notNeeded);
      expect(quark.texts[path], same(existing));
      expect(quark.textWrites, isEmpty);
      expect((await library.loadComicInfo(id)).data.title, '已有书名');
    });

    test('手动接管后台刮削再取消，两个迟到结果都不能写入或记录失败', () async {
      final backgroundStarted = Completer<void>();
      final background = Completer<ComicMetaData?>();
      final manualStarted = Completer<void>();
      final manual = Completer<ComicMetaData?>();
      RemoteLibrarySource.configureMetadataScraper((input) {
        if (!input.manual) {
          backgroundStarted.complete();
          return background.future;
        }
        manualStarted.complete();
        return manual.future;
      });
      expect((await library.loadComicInfo(id)).success, isTrue);
      await backgroundStarted.future;
      final scope = RequestScope();
      addTearDown(scope.dispose);
      final cancelled = expectLater(
        scope.run(() => library.retryMetadataScrape(id)),
        throwsA(isA<RequestCancelled>()),
      );
      await manualStarted.future;
      scope.cancel();
      await cancelled;
      background.complete(matched);
      manual.complete(matched);
      await library.waitForBackgroundTasks();
      expect(quark.texts, isEmpty);
      expect(quark.textWrites, isEmpty);
      final cached = await RemoteLibraryRepository.instance.find(
        'remote-library:${library.library.id}',
        id,
      );
      expect(cached!.snapshot!['metadataScrapeStatus'], 'pending');
      expect(cached.snapshot!['metadataScrapeError'], isNull);
    });
  });

  for (final duringCreate in [false, true]) {
    test(
      'work scraping reads concurrent metadata ${duringCreate ? 'on create conflict' : 'after scraping'}',
      () async {
        const root = '/library/Concurrent Work/';
        const path = '${root}metadata.json';
        const chapters = [
          {'title': 'Opening', 'start': 1, 'end': 5},
        ];
        store.backend = StorageBackend.webdav;
        final bytes = _createZip(1);
        store.addFile('${root}Vol. 01.cbz', bytes);
        store.addFile('${root}Vol. 02.cbz', bytes);
        void publishConcurrentMetadata() {
          store.texts[path] = RemoteTextFile(
            content: jsonEncode({
              'title': 'Concurrent title',
              'author': 'Concurrent author',
              'tags': <String>[],
              'chapters': chapters,
            }),
            eTag: '"concurrent"',
          );
        }

        RemoteLibrarySource.configureMetadataScraper((_) async {
          if (duringCreate) {
            store.beforeWrite = (writtenPath, _) {
              if (writtenPath == path) {
                store.beforeWrite = null;
                publishConcurrentMetadata();
              }
            };
          } else {
            publishConcurrentMetadata();
          }
          return const ComicMetaData(
            title: 'Scraped title',
            author: 'Scraped author',
            tags: [],
          );
        });
        final id = RemoteComicWork(
          directory: root,
          title: 'Concurrent Work',
          volumes: [],
        ).id;

        final inspected = await source.loadComicInfo!(id);
        expect(inspected.success, isTrue, reason: inspected.errorMessage);
        await engine.waitForBackgroundTasks();
        final info = await source.loadComicInfo!(id);
        expect(info.success, isTrue, reason: info.errorMessage);
        expect(info.data.title, 'Concurrent title');
        expect(info.data.tags['作者'], ['Concurrent author']);
        expect(
          (jsonDecode(store.texts[path]!.content) as Map)['chapters'],
          chapters,
        );
      },
    );
  }

  test(
    'compound bracket series names like [作者][作品]卷01 and 卷02 aggregate into one work preserving compound name',
    () async {
      store.addFile('/library/[作者][作品]卷01.cbz', _createZip(1), eTag: '"cbz-1"');
      store.addFile('/library/[作者][作品]卷02.cbz', _createZip(1), eTag: '"cbz-2"');

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data, hasLength(1));

      final work = list.data.single;
      expect(work.id.startsWith(remoteComicWorkPrefix), isTrue);
      final loc = RemoteComicWork.location(work.id);
      expect(loc.directory, '/library/');
      expect(loc.family, '[作者][作品]');
      expect(work.title, '[作者][作品]');

      final info = await source.loadComicInfo!(work.id);
      expect(info.data.chapters!.allChapters.keys.toList(), [
        '/library/[作者][作品]卷01.cbz',
        '/library/[作者][作品]卷02.cbz',
      ]);
    },
  );

  test(
    'automatic metadata selection keeps sibling work members isolated',
    () async {
      store.addFile(
        '/library/Series Alpha 01.cbz',
        _createZip(1),
        eTag: '"alpha-1"',
      );
      store.addFile(
        '/library/Series Alpha 02.cbz',
        _createZip(1),
        eTag: '"alpha-2"',
      );
      store.addFile(
        '/library/Series Beta 01.epub',
        _createEpub(1),
        eTag: '"beta-1"',
      );
      store.addFile(
        '/library/Series Beta 02.epub',
        _createEpub(1),
        eTag: '"beta-2"',
      );

      final previousToken = appdata.settings['bangumiAccessToken'];
      final previousUsername = appdata.settings['bangumiUsername'];
      appdata.settings['bangumiAccessToken'] = 'test-token';
      appdata.settings['bangumiUsername'] = 'test-user';
      addTearDown(() {
        appdata.settings['bangumiAccessToken'] = previousToken;
        appdata.settings['bangumiUsername'] = previousUsername;
      });
      final gateway = _MetadataGateway();
      final bangumi = BangumiService.forTesting(gatewayFactory: (_) => gateway);
      store.backend = StorageBackend.webdav;
      RemoteLibrarySource.configureMetadataScraper(
        (input) =>
            scrapeBangumiMetadataForRemoteLibrary(input, service: bangumi),
      );

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);

      final alpha =
          jsonDecode(
                store.texts['/library/Series Alpha.metadata.json']!.content,
              )
              as Map;
      final beta =
          jsonDecode(store.texts['/library/Series Beta.metadata.json']!.content)
              as Map;
      expect(alpha['title'], 'Series Alpha');
      expect(alpha['bangumiSubjectId'], 1);
      expect(beta['title'], 'Series Beta');
      expect(beta['bangumiSubjectId'], 2);
      expect(ranges, isEmpty);
    },
  );

  test(
    'unmatched works retain scrape state across volume reads, sync, and reopen',
    () async {
      store.backend = StorageBackend.webdav;
      final zip1 = _createZip(1);
      final zip2 = _createZip(1);
      store.files['/library/Multi Unmatched/Vol 01.cbz'] = _FileFixture(
        path: '/library/Multi Unmatched/Vol 01.cbz',
        bytes: zip1,
      );
      store.files['/library/Multi Unmatched/Vol 02.cbz'] = _FileFixture(
        path: '/library/Multi Unmatched/Vol 02.cbz',
        bytes: zip2,
      );

      var scraperCalls = 0;
      final scrapedTitles = <String>[];
      RemoteLibrarySource.configureMetadataScraper((input) async {
        scraperCalls++;
        scrapedTitles.add(input.title);
        return null;
      });

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      expect(scraperCalls, 1);
      expect(scrapedTitles, ['Multi Unmatched']);
      expect(store.texts, isEmpty);

      final list = await source.explorePages.single.loadPage!(1);
      expect(list.data, hasLength(1));
      final work = list.data.single;

      final cacheKey = 'remote-library:${engine.library.id}';
      final cached = await RemoteLibraryRepository.instance.find(
        cacheKey,
        work.id,
      );
      expect(cached?.snapshot?['metadataScrapeStatus'], 'noMatch');

      // Loading cover must not scrape or write member sidecars
      final info = await source.loadComicInfo!(work.id);
      expect(info.success, isTrue, reason: info.errorMessage);
      final thumbConfig = await source.getThumbnailLoadingConfig!(
        info.data.cover,
      );
      final loadBytes =
          thumbConfig['loadBytes'] as Future<Uint8List> Function(CancelToken);
      expect(await loadBytes(CancelToken()), [9, 1]);
      await engine.waitForBackgroundTasks();
      expect(scraperCalls, 1);
      expect(store.texts, isEmpty);

      // Loading distinct volumes must not scrape or write member sidecars
      final vol1Pages = await source.loadComicPages!(
        work.id,
        '/library/Multi Unmatched/Vol 01.cbz',
      );
      expect(vol1Pages.success, isTrue, reason: vol1Pages.errorMessage);
      final vol2Pages = await source.loadComicPages!(
        work.id,
        '/library/Multi Unmatched/Vol 02.cbz',
      );
      expect(vol2Pages.success, isTrue, reason: vol2Pages.errorMessage);
      await engine.waitForBackgroundTasks();
      expect(scraperCalls, 1);
      expect(store.texts, isEmpty);

      // Repeated sync on validatorless files rebuilds index but must not re-scrape
      final secondSync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(secondSync.success, isTrue, reason: secondSync.errorMessage);
      expect(scraperCalls, 1);
      expect(store.texts, isEmpty);

      // Reopening engine reloads persistent cache without calling scraper
      final reopenedEngine = RemoteLibraryEngine(
        library: engine.library,
        store: store,
      );
      addTearDown(reopenedEngine.cancel);
      final reopenedSource = reopenedEngine.create();
      final reopenedSync = await reopenedEngine.synchronize();
      await reopenedEngine.waitForBackgroundTasks();
      expect(reopenedSync.success, isTrue, reason: reopenedSync.errorMessage);
      final reopenedInfo = await reopenedSource.loadComicInfo!(work.id);
      expect(reopenedInfo.success, isTrue, reason: reopenedInfo.errorMessage);
      expect(scraperCalls, 1);
      expect(store.texts, isEmpty);

      // Manual retry on reopened engine bypasses noMatch and transitions to matched
      RemoteLibrarySource.configureMetadataScraper((input) async {
        scraperCalls++;
        return const ComicMetaData(
          title: 'Multi Matched',
          author: 'Matched Author',
          tags: ['Action'],
          bangumiSubjectId: 888,
        );
      });

      final retry = await reopenedEngine.retryMetadataScrape(work.id);
      expect(retry.success, isTrue, reason: retry.errorMessage);
      expect(retry.data, RemoteLibraryMetadataScrapeResult.matched);
      expect(scraperCalls, 2);
      expect(store.texts.keys, ['/library/Multi Unmatched/metadata.json']);
      final updatedDetails = await reopenedSource.loadComicInfo!(work.id);
      expect(updatedDetails.data.title, 'Multi Matched');
      expect(updatedDetails.data.tags['作者'], ['Matched Author']);
    },
  );

  test(
    'work-level valid metadata prevents volume-level scraping during member loading',
    () async {
      store.backend = StorageBackend.webdav;
      store.addFile(
        '/library/Valid Work/Vol 01.cbz',
        _createZip(1),
        eTag: '"v1"',
      );
      store.addFile(
        '/library/Valid Work/Vol 02.cbz',
        _createZip(1),
        eTag: '"v2"',
      );
      store.texts['/library/Valid Work/metadata.json'] = RemoteTextFile(
        content: jsonEncode({
          'title': 'Valid Work Title',
          'author': 'Valid Author',
          'tags': <String>[],
          'bangumiSubjectId': 1234,
        }),
        eTag: '"meta-1"',
      );

      var scraperCalls = 0;
      RemoteLibrarySource.configureMetadataScraper((input) async {
        scraperCalls++;
        return const ComicMetaData(
          title: 'Should Not Scrape Volume',
          author: 'Unknown',
          tags: [],
        );
      });

      final sync = await engine.synchronize();
      await engine.waitForBackgroundTasks();
      expect(sync.success, isTrue, reason: sync.errorMessage);
      expect(scraperCalls, 0);

      final list = await source.explorePages.single.loadPage!(1);
      final work = list.data.singleWhere(
        (comic) => comic.id.startsWith(remoteComicWorkPrefix),
      );

      final p1 = await source.loadComicPages!(
        work.id,
        '/library/Valid Work/Vol 01.cbz',
      );
      expect(p1.success, isTrue, reason: p1.errorMessage);
      final p2 = await source.loadComicPages!(
        work.id,
        '/library/Valid Work/Vol 02.cbz',
      );
      expect(p2.success, isTrue, reason: p2.errorMessage);

      await engine.waitForBackgroundTasks();
      expect(scraperCalls, 0);
      expect(store.textWrites, isEmpty);
      expect(store.texts.keys, ['/library/Valid Work/metadata.json']);
    },
  );
}

class _MetadataGateway extends Fake implements BangumiGateway {
  final subjects = {
    1: const BangumiSubject(
      id: 1,
      title: 'Series Alpha',
      originalTitle: 'Series Alpha',
      coverUrl: '',
      totalEpisodes: 0,
      totalVolumes: 2,
    ),
    2: const BangumiSubject(
      id: 2,
      title: 'Series Beta',
      originalTitle: 'Series Beta',
      coverUrl: '',
      totalEpisodes: 0,
      totalVolumes: 2,
    ),
  };

  @override
  Future<List<BangumiSubject>> searchSubjects(
    String keyword, {
    bool includeMagazines = false,
  }) async => subjects.values.toList();

  @override
  Future<BangumiSubject> getSubject(int subjectId) async =>
      subjects[subjectId]!;
}

image.Pixel _decodeJpeg(Uint8List bytes) {
  expect(bytes.take(2), [0xff, 0xd8]);
  final decoded = image.decodeJpg(bytes);
  expect(decoded, isNotNull);
  return decoded!.getPixel(decoded.width ~/ 2, decoded.height ~/ 2);
}

Uint8List _createPdfBytes(int revision, {bool bookmarks = true}) {
  final bytes = Uint8List(_pdfSize)..fillRange(0, _pdfSize, 46);
  bytes.setRange(0, 10, ascii.encode('%PDF-FAKE\n'));
  bytes[16] = revision;
  bytes[17] = bookmarks ? 1 : 0;
  bytes.setRange(bytes.length - 5, bytes.length, ascii.encode('%%EOF'));
  final colors = revision == 1
      ? const [
          [220, 40, 20],
          [20, 40, 220],
          [210, 200, 20],
        ]
      : const [
          [30, 210, 50],
          [30, 210, 50],
          [30, 210, 50],
        ];
  for (var i = 0; i < _pageOffsets.length; i++) {
    bytes.setRange(_pageOffsets[i], _pageOffsets[i] + 4, [i + 1, ...colors[i]]);
  }
  return bytes;
}

Uint8List _createEpub(int revision) {
  final book = archive.Archive();
  void add(String name, List<int> bytes) =>
      book.addFile(archive.ArchiveFile.noCompress(name, bytes.length, bytes));
  void xml(String name, String content) => add(name, utf8.encode(content));
  add('mimetype', utf8.encode('application/epub+zip'));
  xml('META-INF/container.xml', '''<?xml version="1.0" encoding="utf-8"?>
<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
  <rootfiles><rootfile full-path="OPS/package.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>''');
  xml('OPS/package.opf', '''<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="book-id">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="book-id">epub-test</dc:identifier>
    <dc:title>Spine ordered work volume</dc:title><dc:creator>EPUB author</dc:creator>
    <dc:language>en</dc:language>
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="jacket" href="Images/jacket.jpg" media-type="image/jpeg" properties="cover-image"/>
    <item id="cover-page" href="Text/jacket.xhtml" media-type="application/xhtml+xml"/>
    <item id="one" href="Text/1.xhtml" media-type="application/xhtml+xml"/>
    <item id="two" href="Text/2.xhtml" media-type="application/xhtml+xml"/>
    <item id="three" href="Text/3.xhtml" media-type="application/xhtml+xml"/>
    <item id="image-one" href="Images/1.jpg" media-type="image/jpeg"/>
    <item id="image-two" href="Images/2.jpg" media-type="image/jpeg"/>
    <item id="image-three" href="Images/3.jpg" media-type="image/jpeg"/>
  </manifest>
  <spine><itemref idref="cover-page"/><itemref idref="three"/><itemref idref="one"/><itemref idref="two"/></spine>
</package>''');
  xml(
    'OPS/nav.xhtml',
    '''<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <head><title>Contents</title></head><body><nav epub:type="toc"><ol>
    <li><a href="Text/3.xhtml">Opening</a></li><li><a href="Text/2.xhtml">Finale</a></li>
  </ol></nav></body></html>''',
  );
  xml(
    'OPS/Text/jacket.xhtml',
    '''<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Jacket</title></head>
<body><img src="../Images/jacket.jpg" alt="Jacket"/></body></html>''',
  );
  for (final number in [1, 2, 3]) {
    xml(
      'OPS/Text/$number.xhtml',
      '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Page $number</title></head><body><img src="../Images/$number.jpg" alt="Page $number"/></body></html>',
    );
  }
  add('before-images.padding', List.filled(2 * 1024 * 1024, 42));
  final imageBytes = <String, List<int>>{
    'OPS/Images/jacket.jpg': [9, revision],
    'OPS/Images/1.jpg': [1, revision],
    'OPS/Images/2.jpg': [2, revision],
    'OPS/Images/3.jpg': [3, revision],
  };
  for (final image in imageBytes.entries) {
    add(image.key, image.value);
  }
  add('after-images.padding', List.filled(2 * 1024 * 1024, 43));
  return Uint8List.fromList(archive.ZipEncoder().encodeBytes(book, level: 0));
}

Uint8List _createZip(int revision, {Uint8List? cover, Uint8List? firstPage}) {
  final book = archive.Archive();
  void add(String name, List<int> bytes) =>
      book.addFile(archive.ArchiveFile.noCompress(name, bytes.length, bytes));
  add('Book/cover.jpg', cover ?? [9, revision]);
  add('Book/01.jpg', firstPage ?? [1, revision]);
  add('Book/02.jpg', [2, revision]);
  add('Book/03.jpg', [3, revision]);
  add('Book/padding.bin', List.filled(2 * 1024 * 1024, 42));
  return Uint8List.fromList(archive.ZipEncoder().encodeBytes(book, level: 0));
}

class _PdfProbe {
  var openCount = 0;
  final documents = <_PdfDocument>[];
  final nativeReads = <({int offset, int length})>[];

  Future<Uint8List> _readAligned(
    ZipRangeRead read,
    int position,
    int length,
    int size,
  ) async {
    nativeReads.add((offset: position, length: length));
    if (position < 0 ||
        length < 0 ||
        position > size ||
        length > size - position) {
      throw const FormatException('PDF byte range is outside the document');
    }
    const window = 256 * 1024;
    const maxRead = 2 * 1024 * 1024;
    var copied = 0;
    final result = Uint8List(length);
    while (copied < length) {
      final current = position + copied;
      final start = current ~/ window * window;
      final room = maxRead - (current - start);
      final count = length - copied < room ? length - copied : room;
      final roundedEnd = (current + count + window - 1) ~/ window * window;
      final end = roundedEnd < size ? roundedEnd : size;
      final bytes = await read(start, end - start);
      if (bytes.length != end - start) {
        throw const FormatException(
          'PDF range response has an unexpected length',
        );
      }
      result.setRange(copied, copied + count, bytes, current - start);
      copied += count;
    }
    return result;
  }

  Future<RemotePdfDocument> open({
    required ZipRangeRead read,
    required int size,
    required String sourceName,
    CancelToken? cancelToken,
  }) async {
    openCount++;
    expect(size, _pdfSize);
    expect(sourceName, isNotEmpty);
    final header = await _readAligned(read, 0, 32, size);
    if (header.length != 32 || ascii.decode(header.sublist(0, 5)) != '%PDF-') {
      throw const FormatException('Native bridge could not open the PDF');
    }
    final document = _PdfDocument(
      this,
      (offset, length) => _readAligned(read, offset, length, size),
      size,
      header[17] == 1,
    );
    documents.add(document);
    return document;
  }
}

class _PdfDocument implements RemotePdfDocument {
  _PdfDocument(this.probe, this.read, this.size, this.bookmarks);
  final _PdfProbe probe;
  final ZipRangeRead read;
  final int size;
  final bool bookmarks;
  var disposeCount = 0;

  @override
  int get pageCount => 3;

  @override
  bool get isEncrypted => false;

  @override
  Future<List<PdfOutlineNode>> loadOutline() async {
    final trailer = await read(size - 32, 32);
    if (trailer.length != 32) {
      throw const FormatException('Native bridge could not load the outline');
    }
    return bookmarks
        ? const [
            PdfOutlineNode(
              title: 'Opening',
              dest: PdfDest(1, PdfDestCommand.fit, null),
              children: [],
            ),
            PdfOutlineNode(
              title: 'Finale',
              dest: PdfDest(3, PdfDestCommand.fit, null),
              children: [],
            ),
          ]
        : const [];
  }

  @override
  Future<Uint8List> renderPage(int pageNumber) async {
    final buffer = await read(_pageOffsets[pageNumber - 1], 64);
    if (buffer.length != 64) {
      throw const FormatException('Native bridge could not render the page');
    }
    expect(buffer[0], pageNumber);
    const width = 12;
    const height = 9;
    final img = image.Image(width: width, height: height);
    for (final pixel in img) {
      pixel
        ..r = buffer[1]
        ..g = buffer[2]
        ..b = buffer[3];
    }
    return Uint8List.fromList(image.encodeJpg(img, quality: 92));
  }

  @override
  Future<void> dispose() async => disposeCount++;
}

class _FileFixture {
  _FileFixture({
    required this.path,
    required this.bytes,
    this.eTag,
    this.modifiedAt,
  });

  final String path;
  final Uint8List bytes;
  final String? eTag;
  final int? modifiedAt;

  String get name => path.split('/').where((part) => part.isNotEmpty).last;
  int get size => bytes.length;
}

class _QuarkMetadataStore extends _MultiFileStore
    implements OrganizationRemoteFileStore {
  _QuarkMetadataStore(super.remoteLink);

  @override
  StorageAccount get account => const StorageAccount(
    id: 'work-account',
    backend: StorageBackend.openlist,
    driver: 'Quark',
    name: '夸克测试',
    authorization: {},
  );

  @override
  Future<void> createOrganizationText(String path, String content) async {
    beforeWrite?.call(path, 1);
    if (texts.containsKey(path)) {
      throw const RemoteStorageException('文件已存在', code: 'conflict');
    }
    texts[path] = RemoteTextFile(content: content);
  }
}

class _MultiFileStore implements RemoteFileStore {
  _MultiFileStore(this.remoteLink);

  final RemoteLink remoteLink;
  final files = <String, _FileFixture>{};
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
  void Function(String path, int writeNumber)? beforeWrite;
  var links = 0;
  var stats = 0;
  var downloads = 0;
  var backend = StorageBackend.openlist;

  void addFile(String path, Uint8List bytes, {String? eTag, int? modifiedAt}) {
    files[path] = _FileFixture(
      path: path,
      bytes: bytes,
      eTag: eTag ?? '"etag-${files.length + 1}"',
      modifiedAt: modifiedAt ?? 1730000000000,
    );
  }

  @override
  StorageAccount get account => StorageAccount(
    id: 'work-account',
    backend: backend,
    driver: 'GoogleDrive',
    name: 'Work account',
    authorization: {},
  );

  @override
  Future<List<RemoteEntry>> list(
    String directory, {
    bool refresh = false,
  }) async {
    final normalized = directory.endsWith('/') ? directory : '$directory/';
    final entries = <RemoteEntry>[];
    final subdirs = <String>{};

    for (final file in files.values) {
      if (!file.path.startsWith(normalized)) continue;
      final rest = file.path.substring(normalized.length);
      final slash = rest.indexOf('/');
      if (slash == -1) {
        entries.add(
          RemoteEntry(
            name: file.name,
            path: file.path,
            isDirectory: false,
            size: file.size,
            eTag: file.eTag,
            modifiedAt: file.modifiedAt,
          ),
        );
      } else {
        final dirName = rest.substring(0, slash);
        subdirs.add(dirName);
      }
    }

    for (final dirName in subdirs) {
      entries.add(
        RemoteEntry(
          name: dirName,
          path: '$normalized$dirName/',
          isDirectory: true,
        ),
      );
    }

    for (final entry in texts.entries) {
      if (!entry.key.startsWith(normalized)) continue;
      final rest = entry.key.substring(normalized.length);
      if (!rest.contains('/')) {
        entries.add(
          RemoteEntry(
            name: entry.key.split('/').last,
            path: entry.key,
            isDirectory: false,
            eTag: entry.value.eTag,
            modifiedAt: entry.value.modifiedAt,
          ),
        );
      }
    }

    entries.sort((a, b) => a.name.compareTo(b.name));
    return entries;
  }

  @override
  Future<RemoteEntry> stat(String path) async {
    stats++;
    final file = files[path];
    if (file != null) {
      return RemoteEntry(
        name: file.name,
        path: file.path,
        isDirectory: false,
        size: file.size,
        eTag: file.eTag,
        modifiedAt: file.modifiedAt,
      );
    }
    final text = texts[path];
    if (text != null) {
      return RemoteEntry(
        name: path.split('/').last,
        path: path,
        isDirectory: false,
        eTag: text.eTag,
        modifiedAt: text.modifiedAt,
      );
    }
    final normalized = path.endsWith('/') ? path : '$path/';
    if (files.keys.any((k) => k.startsWith(normalized))) {
      final name = path.endsWith('/')
          ? path.substring(0, path.length - 1).split('/').last
          : path.split('/').last;
      return RemoteEntry(name: name, path: normalized, isDirectory: true);
    }
    throw const RemoteStorageException('Not found', code: '404');
  }

  @override
  Future<RemoteLink> link(String path, {bool refresh = false}) async {
    links++;
    return RemoteLink(
      url: '${remoteLink.url}?path=${Uri.encodeQueryComponent(path)}',
      headers: remoteLink.headers,
    );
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
    textWrites.add((
      path: path,
      createOnly: createOnly,
      ifMatch: ifMatch,
      ifUnmodifiedSince: ifUnmodifiedSince,
    ));
    beforeWrite?.call(path, textWrites.length);
    final existing = texts[path];
    if (createOnly && existing != null) {
      throw const RemoteLibraryPreconditionFailedException('Conflict');
    }
    if (ifMatch != null && existing?.eTag != ifMatch) {
      throw const RemoteLibraryPreconditionFailedException('ETag mismatch');
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final text = RemoteTextFile(
      content: content,
      eTag: '"text-${textWrites.length}"',
      modifiedAt: now,
    );
    texts[path] = text;
    return RemoteWriteResult(eTag: text.eTag, modifiedAt: now);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected remote operation: ${invocation.memberName}');
}
