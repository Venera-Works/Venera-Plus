import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/features/remote_library/remote_library_repository.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

void main() {
  late Directory dataDir;
  final engines = <RemoteLibraryEngine>[];

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('remote-library-pipeline-');
    App.dataPath = dataDir.path;
    await RemoteLibrarySource.resetCacheForTesting();
    RemoteLibrarySource.archiveSchedulerFactory = () =>
        RemoteReadScheduler(minInterval: Duration.zero);
    RemoteLibrarySource.configureMetadataScraper(null);
  });

  tearDown(() async {
    await Future.wait(engines.map((engine) => engine.cancel()));
    engines.clear();
    await RemoteLibrarySource.resetCacheForTesting();
    RemoteLibrarySource.configureMetadataScraper(null);
    RemoteLibrarySource.archiveSchedulerFactory = null;
    RemoteLibrarySource.archiveDioFactory = null;
    await dataDir.delete(recursive: true);
  });

  RemoteLibraryEngine open(_PipelineStore store, List<String> roots) {
    final engine = RemoteLibraryEngine(
      library: RemoteLibrary(
        id: 'pipeline',
        sourceKey: 'pipeline',
        accountId: store.account.id,
        directories: roots,
        name: '云端漫画库',
        autoRefresh: false,
      ),
      store: store,
    );
    engines.add(engine);
    return engine;
  }

  test('普通封面签名失效后强制刷新直链并读取图片', () async {
    final adapter = _ImageAdapter(403);
    RemoteLibrarySource.archiveDioFactory = () =>
        Dio()..httpClientAdapter = adapter;
    final store = _PipelineStore();
    final engine = open(store, ['/books/']);
    final config = await engine.getThumbnailLoadingConfig('/books/cover.jpg');
    final load = config['loadBytes'] as Future<Uint8List> Function(CancelToken);
    expect(await load(CancelToken()), [1, 2, 3]);
    expect(store.linkRefreshes, [false, true]);
    expect(adapter.requests, 2);
  });

  test('普通图片遇到 429 后暂停同账号的后续直链请求', () async {
    RemoteLibrarySource.archiveSchedulerFactory = () => RemoteReadScheduler(
      minInterval: Duration.zero,
      failDuringCooldown: true,
    );
    final adapter = _ImageAdapter(429);
    RemoteLibrarySource.archiveDioFactory = () =>
        Dio()..httpClientAdapter = adapter;
    final store = _PipelineStore();
    final engine = open(store, ['/books/']);
    final config = await engine.getImageLoadingConfig(
      '/books/001.jpg',
      '/books/',
      '1',
    );
    final load = config['loadBytes'] as Future<Uint8List> Function(CancelToken);
    await expectLater(load(CancelToken()), throwsA(isA<DioException>()));
    await expectLater(
      engine.getThumbnailLoadingConfig('/books/cover.jpg'),
      throwsA(
        isA<RemoteStorageException>().having(
          (error) => error.isRateLimited,
          '限流',
          isTrue,
        ),
      ),
    );
    expect(store.linkRefreshes, [false]);
    expect(adapter.requests, 1);
  });

  test('取消排队中的封面直链请求后不调用远端', () async {
    final scheduler = RemoteReadScheduler(
      maxConcurrent: 1,
      minInterval: Duration.zero,
    );
    RemoteLibrarySource.archiveSchedulerFactory = () => scheduler;
    final store = _PipelineStore();
    final engine = open(store, ['/books/']);
    final started = Completer<void>();
    final release = Completer<void>();
    final occupying = scheduler.run(() {
      started.complete();
      return release.future;
    });

    try {
      await started.future.timeout(const Duration(seconds: 5));
      final token = CancelToken();
      final request = RemoteReadContext(
        priority: RemoteReadPriority.cover,
        cancelToken: token,
      ).run(() => engine.getThumbnailLoadingConfig('/books/cover.jpg'));
      final cancelled = expectLater(
        request.timeout(const Duration(seconds: 5)),
        throwsA(
          isA<DioException>().having(CancelToken.isCancel, '已取消', isTrue),
        ),
      );
      await pumpEventQueue();
      expect(store.linkRefreshes, isEmpty);
      token.cancel('封面已离屏');
      await cancelled;
    } finally {
      release.complete();
      await occupying;
    }
    await pumpEventQueue();
    expect(store.linkRefreshes, isEmpty);
  });

  test('缺失封面命中负缓存，强制同步后重新请求直链', () async {
    const path = '/books/missing.jpg';
    const missing = RemoteStorageException(
      'failed to get file: failed get dir: object not found',
    );
    final store = _PipelineStore()..linkFailures[path] = missing;
    final engine = open(store, ['/books/']);

    await expectLater(
      engine.getThumbnailLoadingConfig(path),
      throwsA(same(missing)),
    );
    expect(store.linkRefreshes, hasLength(1));
    await expectLater(
      engine.getThumbnailLoadingConfig(path),
      throwsA(
        isA<RemoteStorageException>().having(
          (error) => error.isNotFound,
          '对象不存在',
          isTrue,
        ),
      ),
    );
    expect(store.linkRefreshes, hasLength(1));

    expect((await engine.synchronize(force: true)).success, isTrue);
    final config = await engine.getThumbnailLoadingConfig(path);
    expect(config['url'], 'https://files.example$path');
    expect(store.linkRefreshes, hasLength(2));
  });

  test('重启后自动扫描复用目录，手动强刷读取外部新增作品', () async {
    final store = _PipelineStore();
    store.directories['/books/'] = [store.directory('/books/A/')];
    store.directories['/books/A/'] = [store.image('/books/A/001.jpg')];
    final first = open(store, ['/books/']);
    await first.synchronize();
    await first.waitForBackgroundTasks();
    await first.cancel();
    final reads = store.lists.length;
    store.directories['/books/']!.add(store.directory('/books/B/'));
    store.directories['/books/B/'] = [store.image('/books/B/001.jpg')];
    final reopened = open(store, ['/books/']);
    await reopened.synchronize(automatic: true);
    await reopened.waitForBackgroundTasks();
    expect(store.lists, hasLength(reads));
    expect((await reopened.loadComics(1)).data.map((comic) => comic.title), [
      'A',
    ]);
    await reopened.synchronize(force: true);
    await reopened.waitForBackgroundTasks();
    expect((await reopened.loadComics(1)).data.map((comic) => comic.title), [
      'A',
      'B',
    ]);
  });

  test('二级目录局部失败保留旧作品、提交健康变更，重开仍可恢复', () async {
    const key = 'remote-library:pipeline';
    final repository = RemoteLibraryRepository.instance;
    final store = _PipelineStore();
    const parent = '/books/Shelf/';
    const broken = '/books/Shelf/Old/';
    const good = '/books/Shelf/Healthy/';
    const removed = '/books/Shelf/Removed/';
    const added = '/books/Shelf/New/';
    store.directories['/books/'] = [store.directory(parent)];
    store.directories[parent] = [
      for (final path in [broken, good, removed]) store.directory(path),
    ];
    for (final path in [broken, good, removed, added]) {
      store.directories[path] = [store.image('${path}001.jpg')];
    }
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).success, isTrue);
    await engine.waitForBackgroundTasks();
    final original = (await repository.find(key, broken))!;
    final lastSuccessful = await repository.lastSuccessfulSync(key);
    store.directories[parent] = [
      for (final path in [broken, good, added]) store.directory(path),
    ];
    store.onList = (path, refresh) async {
      if (path == broken) throw const RemoteStorageException('not found');
      return store.directories[path] ?? [];
    };
    expect((await engine.synchronize(force: true)).error, isTrue);
    await engine.waitForBackgroundTasks();
    expect(engine.failedRoots, {'/books/': 'not found'});
    expect((await repository.rootFailureDetails(key))['/books/']!.directories, {
      broken: 'not found',
    });
    expect((await repository.find(key, broken))!.snapshot, original.snapshot);
    expect(await repository.lastSuccessfulSync(key), lastSuccessful);
    expect(
      (await engine.loadComics(1)).data.map((c) => c.id),
      unorderedEquals([broken, good, added]),
    );
    await engine.cancel();
    await repository.close();

    final reopened = open(store, ['/books/']);
    store.lists.clear();
    store.onList = null;
    expect((await repository.rootFailureDetails(key))['/books/']!.directories, {
      broken: 'not found',
    });
    expect((await reopened.synchronize(automatic: true)).success, isTrue);
    await reopened.waitForBackgroundTasks();
    expect(store.lists, contains((path: broken, refresh: true)));
    expect(reopened.failedRoots, isEmpty);
    expect(await repository.rootFailures(key), isEmpty);
    expect(
      (await reopened.loadComics(1)).data.map((c) => c.id),
      unorderedEquals([broken, good, added]),
    );
  });

  test('子目录超时保留旧条目，不保留已从父目录删除的平铺分卷系列', () async {
    const broken = '/books/Old/';
    final store = _PipelineStore();
    store.directories['/books/'] = [
      store.directory(broken),
      store.file('/books/作品 A 01.cbz'),
      store.file('/books/作品 A 02.cbz'),
    ];
    store.directories[broken] = [store.image('${broken}001.jpg')];
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).success, isTrue);
    await engine.waitForBackgroundTasks();
    final page = (await engine.loadComics(1)).data;
    final work = page.singleWhere((comic) => comic.id != broken);
    expect(RemoteComicWork.location(work.id).family, '作品 A');

    store.lists.clear();
    store.onList = (path, refresh) async {
      if (path == broken) {
        throw const RemoteStorageException('请求超时', code: 'timeout');
      }
      return [store.directory(broken), store.file('/books/New.cbz')];
    };
    expect((await engine.synchronize(force: true)).error, isTrue);
    await engine.waitForBackgroundTasks();
    expect(store.lists.where((call) => call.path == broken), hasLength(2));
    expect(
      (await engine.loadComics(1)).data.map((comic) => comic.id),
      unorderedEquals([broken, '/books/New.cbz']),
    );
  });

  test('WebDAV 子目录服务异常和接收超时各强制重读一次，健康同级仍可浏览', () async {
    final store = _PipelineStore(backend: StorageBackend.webdav);
    const unavailable = '/books/Unavailable/';
    const slow = '/books/Slow/';
    const healthy = '/books/Healthy/';
    store.onList = (path, refresh) async {
      if (path == '/books/') {
        return [
          for (final child in [unavailable, slow, healthy])
            store.directory(child),
        ];
      }
      if (path == unavailable) {
        throw const RemoteStorageException('服务暂不可用', code: '503');
      }
      if (path == slow) {
        throw RemoteStorageException(
          '读取超时',
          code: 'null',
          cause: DioException(
            requestOptions: RequestOptions(path: path),
            type: DioExceptionType.receiveTimeout,
          ),
        );
      }
      return [store.image('${healthy}001.jpg')];
    };
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).error, isTrue);
    await engine.waitForBackgroundTasks();
    for (final path in [unavailable, slow]) {
      expect(
        store.lists
            .where((call) => call.path == path)
            .map((call) => call.refresh),
        [false, true],
      );
    }
    final details = await RemoteLibraryRepository.instance.rootFailureDetails(
      'remote-library:pipeline',
    );
    expect(details['/books/']!.directories, {
      unavailable: '服务暂不可用',
      slow: '读取超时',
    });
    final reads = store.lists.length;
    expect((await engine.loadComics(1)).data.single.id, healthy);
    expect(store.lists, hasLength(reads));
  });

  test('同一作品的一个版本目录失败时，不把可读版本另列为新作品', () async {
    const series = '/books/Nedpy/';
    const pdf = '${series}PDF/';
    const epub = '${series}Epub格式/';
    final store = _PipelineStore();
    store.directories['/books/'] = [store.directory(series)];
    store.directories[series] = [store.directory(pdf), store.directory(epub)];
    store.directories[pdf] = [store.file('${pdf}Nedpy_01.pdf')];
    store.directories[epub] = [store.file('${epub}Nedpy_01.epub')];
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).success, isTrue);
    await engine.waitForBackgroundTasks();
    final original = (await engine.loadComics(1)).data.single.id;
    expect(RemoteComicWork.location(original).directory, series);
    store.onList = (path, refresh) async {
      if (path == pdf) throw TimeoutException('目录请求超时');
      return store.directories[path] ?? [];
    };
    expect((await engine.synchronize(force: true)).error, isTrue);
    await engine.waitForBackgroundTasks();
    expect((await engine.loadComics(1)).data.map((item) => item.id), [
      original,
    ]);
  });

  test('章节读取失败时不以不完整目录覆盖原作品快照', () async {
    const key = 'remote-library:pipeline';
    const series = '/books/Series/';
    const missing = '/books/Series/2/';
    final store = _PipelineStore();
    store.directories['/books/'] = [store.directory(series)];
    store.directories[series] = [
      store.directory('${series}1/'),
      store.directory(missing),
    ];
    store.directories['${series}1/'] = [store.image('${series}1/a.jpg')];
    store.directories[missing] = [store.image('${missing}b.jpg')];
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).success, isTrue);
    await engine.waitForBackgroundTasks();
    final repository = RemoteLibraryRepository.instance;
    final before = (await repository.find(key, series))!.snapshot;
    expect(before?['chapters'], hasLength(2));
    store.onList = (path, refresh) async {
      if (path == missing) {
        throw const RemoteStorageException('not found', code: 'not_found');
      }
      return store.directories[path] ?? [];
    };
    expect((await engine.synchronize(force: true)).error, isTrue);
    await engine.waitForBackgroundTasks();
    expect((await engine.loadComics(1)).data.single.id, series);
    expect((await repository.find(key, series))!.snapshot, before);
  });

  test('首次扫描两个子目录同时失败仍可读健康条目，不重复扫描；恢复后只保留剩余故障', () async {
    final store = _PipelineStore();
    final faults = {'/books/A/', '/books/B/'};
    store.directories['/books/'] = [
      for (final path in [...faults, '/books/C/']) store.directory(path),
    ];
    store.onList = (path, refresh) async {
      if (faults.contains(path)) {
        throw const RemoteStorageException(
          'operation failed',
          code: 'operation_failed',
        );
      }
      return store.directories[path] ?? [store.image('${path}001.jpg')];
    };
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize(force: true)).error, isTrue);
    await engine.waitForBackgroundTasks();
    Future<Iterable<String>> failures() async =>
        (await RemoteLibraryRepository.instance.rootFailureDetails(
          'remote-library:pipeline',
        ))['/books/']!.directories.keys;
    expect(await failures(), unorderedEquals(faults));
    expect(engine.syncStatus.value.failed, 2);
    store.lists.clear();
    expect((await engine.loadComics(1)).data.single.id, '/books/C/');
    expect(store.lists, isEmpty);
    await engine.cancel();
    await RemoteLibraryRepository.instance.close();
    final reopened = open(store, ['/books/']);
    expect((await reopened.loadComics(1)).data.single.id, '/books/C/');
    expect((await reopened.availableTags()).success, isTrue);
    expect(store.lists, isEmpty);
    faults.remove('/books/A/');
    expect((await reopened.synchronize(automatic: true)).error, isTrue);
    await reopened.waitForBackgroundTasks();
    expect(await failures(), ['/books/B/']);
    expect(
      (await reopened.loadComics(1)).data.map((c) => c.id),
      unorderedEquals(['/books/A/', '/books/C/']),
    );
  });

  test('单段目录名含分隔符不允许访问其他路径，保留可读同级', () async {
    final store = _PipelineStore();
    store.directories['/books/'] = [
      const RemoteEntry(name: 'A/B', path: '/books/A/B/', isDirectory: true),
      const RemoteEntry(name: r'C\D', path: r'/books/C\D/', isDirectory: true),
      store.directory('/books/Good/'),
    ];
    store.directories['/books/Good/'] = [store.image('/books/Good/001.jpg')];
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).error, isTrue);
    expect(engine.syncStatus.value.failed, 2);
    expect(store.lists.map((call) => call.path), ['/books/', '/books/Good/']);
    expect((await engine.loadComics(1)).data.single.id, '/books/Good/');
  });

  test('自动扫描不能用旧目录缓存清除真实的根读取失败', () async {
    final store = _PipelineStore();
    store.directories['/books/'] = [store.directory('/books/A/')];
    store.directories['/books/A/'] = [store.image('/books/A/001.jpg')];
    final engine = open(store, ['/books/']);
    await engine.synchronize();
    await engine.waitForBackgroundTasks();
    store.onList = (path, refresh) async =>
        throw const RemoteStorageException('not found', code: 'not_found');
    expect((await engine.synchronize(force: true)).error, isTrue);
    store.lists.clear();
    expect((await engine.synchronize(automatic: true)).error, isTrue);
    expect(store.lists, [(path: '/books/', refresh: true)]);
    expect(engine.failedRoots.keys, ['/books/']);
    expect((await engine.loadComics(1)).data.single.id, '/books/A/');
  });

  test('子目录消失必须先重读父目录，保留同根其他作品', () async {
    final store = _PipelineStore();
    final kept = store.directory('/books/Kept/');
    final gone = store.directory('/books/Gone/');
    var parentReads = 0;
    store.onList = (path, refresh) async {
      if (path == '/books/') {
        parentReads++;
        return parentReads == 1 ? [kept, gone] : [kept];
      }
      if (path == '/books/Gone/') {
        throw const RemoteStorageException('not found');
      }
      return [store.image('/books/Kept/001.jpg')];
    };
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).success, isTrue);
    expect(
      store.lists
          .where((item) => item.path == '/books/')
          .map((item) => item.refresh),
      [false, true],
    );
    expect((await engine.loadComics(1)).data.single.id, '/books/Kept/');
    expect(engine.failedRoots, isEmpty);
  });

  test('父目录仍列出子目录时重试一次，成功后才写入索引', () async {
    final store = _PipelineStore();
    var attempts = 0;
    store.onList = (path, refresh) async {
      if (path == '/books/') return [store.directory('/books/Book/')];
      if (attempts++ == 0) {
        throw const RemoteStorageException('not found', code: '404');
      }
      expect(refresh, isTrue);
      return [store.image('/books/Book/001.jpg')];
    };
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).success, isTrue);
    expect(attempts, 2);
    expect((await engine.loadComics(1)).data.single.id, '/books/Book/');
  });

  test('授权失败即使同样返回 not found 也不能当作子目录已删除', () async {
    final store = _PipelineStore();
    store.onList = (path, refresh) async {
      if (path == '/books/') return [store.directory('/books/Book/')];
      throw const RemoteStorageException(
        'not found',
        code: 'invalid_grant',
        structured: true,
      );
    };
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).error, isTrue);
    expect(engine.failedRoots.keys, ['/books/']);
    expect(store.lists.map((item) => item.path), ['/books/', '/books/Book/']);
  });

  test('慢刮削期间新增作品先显示，后续作品与前台阅读继续推进', () async {
    final store = _PipelineStore();
    store.directories['/books/'] = [
      store.directory('/books/A/'),
      store.directory('/books/B/'),
    ];
    store.directories['/books/A/'] = [store.image('/books/A/001.jpg')];
    store.directories['/books/B/'] = [store.image('/books/B/001.jpg')];
    final scraperStarted = Completer<void>();
    final scrape = Completer<ComicMetaData?>();
    RemoteLibrarySource.configureMetadataScraper((input) {
      if (!scraperStarted.isCompleted) scraperStarted.complete();
      return scrape.future;
    });
    final engine = open(store, ['/books/']);
    try {
      expect((await engine.synchronize()).success, isTrue);
      await scraperStarted.future;
      final page = await engine.loadComics(1);
      expect(page.data.map((comic) => comic.title), ['A', 'B']);
      expect((await engine.loadComicPages('/books/B/', null)).data, [
        '/books/B/001.jpg',
      ]);
      expect(store.writes, isEmpty);
    } finally {
      scrape.complete(null);
      await engine.waitForBackgroundTasks();
    }
  });

  test('慢元数据文件不会阻塞后续发现，摘要和根成员同时可见', () async {
    final store = _PipelineStore();
    store.directories['/books/'] = [
      store.directory('/books/A/'),
      store.directory('/books/B/'),
    ];
    store.directories['/books/A/'] = [
      store.image('/books/A/001.jpg'),
      store.file('/books/A/metadata.json'),
    ];
    store.directories['/books/B/'] = [store.image('/books/B/001.jpg')];
    final metadata = Completer<void>();
    store.textGate = metadata;
    store.texts['/books/A/metadata.json'] = jsonEncode({
      'title': '作品 A',
      'author': '作者',
      'tags': [],
    });
    final engine = open(store, ['/books/']);
    try {
      expect((await engine.synchronize()).success, isTrue);
      await store.textStarted.future;
      final page = await engine.loadComics(1);
      expect(page.data.map((comic) => comic.id), ['/books/A/', '/books/B/']);
      expect(page.data.first.title, 'A');
      expect(
        await RemoteLibraryRepository.instance.count(
          'remote-library:pipeline',
          roots: ['/books/'],
        ),
        2,
      );
    } finally {
      metadata.complete();
      await engine.waitForBackgroundTasks();
    }
    expect((await engine.loadComics(1)).data.first.title, '作品 A');
  });

  test('运行中强刷重新读取目录，并拒绝旧扫描晚到结果', () async {
    final store = _PipelineStore();
    final oldRoot = Completer<List<RemoteEntry>>();
    final oldStarted = Completer<void>();
    store.onList = (path, refresh) async {
      if (path == '/books/' && !refresh) {
        if (!oldStarted.isCompleted) oldStarted.complete();
        return oldRoot.future;
      }
      if (path == '/books/') return [store.directory('/books/New/')];
      return [
        store.image(
          '$path'
          '001.jpg',
        ),
      ];
    };
    final engine = open(store, ['/books/']);
    final oldSync = engine.synchronize();
    await oldStarted.future;
    try {
      expect((await engine.synchronize(force: true)).success, isTrue);
      expect(store.lists, contains((path: '/books/', refresh: true)));
      expect(store.lists, contains((path: '/books/New/', refresh: true)));
    } finally {
      oldRoot.complete([store.directory('/books/Old/')]);
      await oldSync;
      await engine.waitForBackgroundTasks();
    }
    expect((await engine.loadComics(1)).data.map((comic) => comic.id), [
      '/books/New/',
    ]);
  });

  test('强刷取新目录，版本未变时保留摘要并跳过元数据重读', () async {
    final store = _PipelineStore();
    store.directories['/books/'] = [store.directory('/books/Book/')];
    store.directories['/books/Book/'] = [
      store.image('/books/Book/001.jpg'),
      store.file('/books/Book/metadata.json'),
    ];
    store.texts['/books/Book/metadata.json'] = jsonEncode({
      'title': '正式书名',
      'author': '作者',
      'tags': ['标签'],
    });
    final engine = open(store, ['/books/']);
    await engine.synchronize();
    await engine.waitForBackgroundTasks();
    final reads = store.textReads;
    await engine.synchronize(force: true);
    await engine.waitForBackgroundTasks();
    expect(
      store.lists.where((item) => item.refresh).map((item) => item.path),
      containsAll(['/books/', '/books/Book/']),
    );
    expect(store.textReads, reads);
    final page = await engine.loadComics(1);
    expect(page.data.single.title, '正式书名');
    expect(page.data.single.tags, ['标签']);
  });

  test('首次列目录失败不通知列表重扫，无缓存时仍可主动重试', () async {
    final store = _PipelineStore();
    store.onList = (_, _) async => throw StateError('目录不可用');
    final engine = open(store, ['/books/']);
    final before = engine.contentVersion.value;
    final first = await engine.loadComics(1);
    expect(first.errorMessage, contains('目录不可用'));
    expect(engine.contentVersion.value, before);
    expect(engine.failedRoots.keys, ['/books/']);
    expect(store.lists, hasLength(1));

    store.onList = null;
    store.directories['/books/'] = [store.file('/books/Book.cbz')];
    final retry = await engine.loadComics(1);
    expect(retry.data.single.id, '/books/Book.cbz');
    expect(store.lists, hasLength(2));
  });

  test('首次扫描仍在等待慢目录时，仅优先补全当前列表缺失的封面', () async {
    final store = _PipelineStore();
    final slow = Completer<List<RemoteEntry>>();
    store.onList = (path, _) async {
      if (path == '/slow/') return slow.future;
      return [store.file('/books/Alpha.cbz'), store.file('/books/Zebra.cbz')];
    };
    final engine = open(store, ['/books/', '/slow/']);
    final published = Completer<void>();
    void onChanged() async {
      if (published.isCompleted) return;
      final page = await engine.loadComics(1, initializeIndex: false);
      if (page.data.length == 2 && !published.isCompleted) published.complete();
    }

    engine.contentVersion.addListener(onChanged);
    final scan = engine.synchronize();
    try {
      await published.future.timeout(const Duration(seconds: 3));
      final page = await engine.loadComics(1, keyword: 'Zebra');
      expect(page.data.single.cover, isEmpty);
      await engine.waitForBackgroundTasks().timeout(const Duration(seconds: 3));
      final comics = (await engine.loadComics(1, initializeIndex: false)).data;
      expect(comics.singleWhere((c) => c.title == 'Zebra').cover, isNotEmpty);
      expect(comics.singleWhere((c) => c.title == 'Alpha').cover, isEmpty);
      expect(engine.syncStatus.value.isSyncing, isTrue);
      expect(store.statCalls, 0);
      expect(store.linkRefreshes, isEmpty);
      expect(store.lists, hasLength(2));
    } finally {
      engine.contentVersion.removeListener(onChanged);
      slow.complete([]);
      await scan;
      await engine.waitForBackgroundTasks();
    }
    final all = await engine.loadComics(1);
    expect(all.data.map((comic) => comic.cover), everyElement(isNotEmpty));
  });

  test('首次部分扫描失败后列表只读已发现作品，重开先显示缓存且可刷新恢复', () async {
    final store = _PipelineStore();
    store.onList = (path, _) async {
      if (path == '/bad/') throw StateError('根目录不可用');
      return [store.file('/ok/Book.cbz')];
    };
    const roots = ['/bad/', '/ok/'];
    final engine = open(store, roots);
    expect((await engine.synchronize()).error, isTrue);
    await engine.waitForBackgroundTasks();
    for (var i = 0; i < 2; i++) {
      expect((await engine.loadComics(1)).data.single.id, '/ok/Book.cbz');
      expect((await engine.availableTags()).success, isTrue);
    }
    expect(store.lists, hasLength(2));
    expect(engine.failedRoots.keys, ['/bad/']);
    const key = 'remote-library:pipeline';
    final cache = RemoteLibraryRepository.instance;
    expect(await cache.hasDirectoryIndex(key), isFalse);
    expect(await cache.lastSuccessfulSync(key), 0);
    await engine.cancel();

    final pending = Completer<void>();
    final started = Completer<void>();
    store.onList = (_, _) async {
      if (!started.isCompleted) started.complete();
      await pending.future;
      throw StateError('仍不可用');
    };
    final reopened = open(store, roots);
    try {
      final page = await reopened
          .loadComics(1)
          .timeout(const Duration(seconds: 3));
      expect(page.data.single.id, '/ok/Book.cbz');
      await started.future.timeout(const Duration(seconds: 3));
    } finally {
      pending.complete();
      await reopened.synchronize();
    }
    expect(store.lists, hasLength(4));
    expect((await reopened.loadComics(1)).data.single.id, '/ok/Book.cbz');
    expect(store.lists, hasLength(4));
    store.onList = null;
    store.directories['/ok/'] = [store.file('/ok/Book.cbz')];
    store.directories['/bad/'] = [store.file('/bad/Restored.cbz')];
    expect((await reopened.synchronize(force: true)).success, isTrue);
    expect((await reopened.loadComics(1)).data, hasLength(2));
    expect(reopened.failedRoots, isEmpty);
    expect(await cache.hasDirectoryIndex(key), isTrue);
  });

  test('首次索引中断留下的无封面摘要可从目录缓存补全，失败根不逐本重试', () async {
    const key = 'remote-library:pipeline';
    final cache = RemoteLibraryRepository.instance;
    await cache.upsertSummaries(key, [
      for (final name in ['Cached', 'Missing'])
        RemoteLibraryCachedComic(
          id: '/books/$name/Book.cbz',
          sortIndex: 0,
          title: name,
          author: '',
          tags: const [],
          cover: '',
          snapshot: null,
          remoteETag: null,
          remoteModifiedAt: null,
        ),
    ], rootPath: '/books/');
    await cache.cacheDirectoryEntries(key, '/books/Cached/', const [
      {'name': 'Book.cbz', 'isDirectory': false, 'size': 4096, 'eTag': 'v1'},
    ], DateTime.now().millisecondsSinceEpoch);
    final store = _PipelineStore();
    store.onList = (_, _) async => throw StateError('目录暂时不可用');
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).error, isTrue);
    expect((await engine.loadComics(1)).data, hasLength(2));
    await engine.waitForBackgroundTasks();
    final rows = (await engine.loadComics(1)).data;
    expect(
      rows.singleWhere((c) => c.id.contains('/Cached/')).cover,
      isNotEmpty,
    );
    expect(rows.singleWhere((c) => c.id.contains('/Missing/')).cover, isEmpty);
    expect(store.lists.map((item) => item.path), ['/books/']);
    expect(store.statCalls, 0);
    expect(store.linkRefreshes, isEmpty);
    expect(await cache.hasDirectoryIndex(key), isFalse);
  });

  test('慢根与失败根保留各自状态，其他根先显示且缓存不被删除', () async {
    final store = _PipelineStore();
    store.directories['/slow/'] = [store.directory('/slow/Old/')];
    store.directories['/slow/Old/'] = [store.image('/slow/Old/001.jpg')];
    store.directories['/fast/'] = [store.directory('/fast/New/')];
    store.directories['/fast/New/'] = [store.image('/fast/New/001.jpg')];
    final engine = open(store, ['/slow/', '/fast/']);
    await engine.synchronize();
    final slow = Completer<List<RemoteEntry>>();
    store.onList = (path, refresh) async {
      if (path == '/slow/') return slow.future;
      return store.directories[path] ?? [];
    };
    final published = Completer<void>();
    void changed() async {
      if (published.isCompleted) return;
      final page = await engine.loadComics(1);
      if (page.data.any((comic) => comic.id == '/fast/New/') &&
          !published.isCompleted) {
        published.complete();
      }
    }

    engine.contentVersion.addListener(changed);
    final sync = engine.synchronize(force: true);
    try {
      await published.future.timeout(const Duration(seconds: 2));
      expect(engine.syncStatus.value.isSyncing, isTrue);
      slow.completeError(StateError('根目录不可用'));
      expect((await sync).error, isTrue);
      expect(engine.failedRoots.keys, ['/slow/']);
      expect(
        (await engine.loadComics(1)).data.map((comic) => comic.id),
        containsAll(['/slow/Old/', '/fast/New/']),
      );
    } finally {
      engine.contentVersion.removeListener(changed);
      if (!slow.isCompleted) slow.complete([]);
      await sync;
    }
  });

  test('重启后逐次恢复失败子目录，不重扫健康兄弟或覆盖其他根，首次恢复完成后不重建', () async {
    RemoteLibrarySource.archiveSchedulerFactory = () =>
        RemoteReadScheduler(maxConcurrent: 1, minInterval: Duration.zero);
    const key = 'remote-library:pipeline';
    const roots = ['/books/', '/other/'];
    const shelf = '/books/Shelf/';
    const first = '${shelf}A/';
    const second = '${shelf}B/';
    const healthy = '${shelf}Healthy/';
    final repository = RemoteLibraryRepository.instance;
    final store = _PipelineStore();
    store.directories['/books/'] = [
      store.directory(shelf),
      store.directory('/books/Skip/'),
    ];
    store.directories['/other/'] = [store.directory('/other/Book/')];
    store.directories[shelf] = [
      for (final path in [first, second, healthy]) store.directory(path),
    ];
    for (final path in [
      first,
      second,
      healthy,
      '/books/Skip/',
      '/other/Book/',
    ]) {
      store.directories[path] = [store.image('${path}1.jpg')];
    }
    final failures = {first, second};
    var authorizationExpired = false;
    store.onList = (path, refresh) async {
      if (authorizationExpired) {
        throw const RemoteStorageException('expired', code: '401');
      }
      if (failures.contains(path)) throw TimeoutException('offline');
      return store.directories[path] ?? [];
    };
    final engine = open(store, roots);
    expect((await engine.synchronize()).error, isTrue);
    await engine.waitForBackgroundTasks();
    final snapshot = (await repository.find(key, healthy))!.snapshot;
    await engine.cancel();
    await repository.close();

    final reopened = open(store, roots);
    authorizationExpired = true;
    store.lists.clear();
    expect((await reopened.retryFailedRoots()).errorMessage, 'expired');
    expect(store.lists, hasLength(1));
    expect(reopened.failedPaths, failures);
    authorizationExpired = false;
    failures.remove(first);
    store.lists.clear();
    expect((await reopened.retryFailedRoots()).error, isTrue);
    await reopened.waitForBackgroundTasks();
    expect(
      store.lists.map((item) => item.path),
      unorderedEquals([first, second, second]),
    );
    expect(reopened.statusMessage, contains(second));
    expect(reopened.statusMessage, isNot(contains(first)));
    expect(await repository.hasDirectoryIndex(key), isFalse);
    failures.clear();
    store.lists.clear();
    expect((await reopened.retryFailedRoots()).success, isTrue);
    await reopened.waitForBackgroundTasks();
    expect(store.lists, [(path: second, refresh: true)]);
    expect(await repository.rootFailures(key), isEmpty);
    expect(await repository.hasDirectoryIndex(key), isTrue);
    expect(await repository.lastSuccessfulSync(key), 0);
    expect((await repository.find(key, healthy))!.snapshot, snapshot);
    await reopened.cancel();
    await repository.close();
    store.lists.clear();
    final finalEngine = open(store, roots);
    expect(
      (await finalEngine.loadComics(1)).data.map((item) => item.id),
      unorderedEquals([first, second, healthy, '/books/Skip/', '/other/Book/']),
    );
    expect(store.lists, isEmpty);
  });

  test('重试失败版本沿用同作品其他版本缓存，保留聚合身份和全库时间', () async {
    const key = 'remote-library:pipeline';
    const book = '/books/Series/';
    const pdf = '${book}PDF/';
    const epub = '${book}Epub格式/';
    final store = _PipelineStore();
    store.directories['/books/'] = [store.directory(book)];
    store.directories[book] = [store.directory(pdf), store.directory(epub)];
    store.directories[pdf] = [store.file('${pdf}Series_01.pdf')];
    store.directories[epub] = [store.file('${epub}Series_01.epub')];
    final engine = open(store, ['/books/']);
    expect((await engine.synchronize()).success, isTrue);
    await engine.waitForBackgroundTasks();
    final original = (await engine.loadComics(1)).data.single.id;
    final repository = RemoteLibraryRepository.instance;
    final last = await repository.lastSuccessfulSync(key);
    store.onList = (path, refresh) async {
      if (path == pdf) throw TimeoutException('offline');
      return store.directories[path] ?? [];
    };
    expect((await engine.synchronize(force: true)).error, isTrue);
    await engine.waitForBackgroundTasks();
    store.onList = null;
    store.lists.clear();
    expect((await engine.retryFailedRoots()).success, isTrue);
    await engine.waitForBackgroundTasks();
    expect(store.lists, [(path: pdf, refresh: true)]);
    expect((await engine.loadComics(1)).data.single.id, original);
    expect(await repository.lastSuccessfulSync(key), last);
  });

  test('重启后只重试仍在库中的失败根，保留健康根和全库同步时间', () async {
    const key = 'remote-library:pipeline';
    final repository = RemoteLibraryRepository.instance;
    final store = _PipelineStore();
    for (final root in ['/good/', '/bad/']) {
      store.directories[root] = [store.directory('${root}Book/')];
      store.directories['${root}Book/'] = [store.image('${root}Book/1.jpg')];
    }
    final first = open(store, ['/good/', '/bad/']);
    expect((await first.synchronize()).success, isTrue);
    await first.waitForBackgroundTasks();
    await first.cancel();
    await repository.markRootFailure(key, '/removed/', 'removed');
    await repository.markRootFailure(key, '/bad/', 'old failure');
    final previous = await repository.lastSuccessfulSync(key);

    final engine = open(store, ['/good/', '/bad/']);
    store.lists.clear();
    String? retryProgress;
    store.onList = (path, refresh) async {
      retryProgress = engine.statusMessage;
      throw StateError('offline');
    };
    expect((await engine.retryFailedRoots()).error, isTrue);
    expect(retryProgress, isNotNull);
    expect(retryProgress, isNot(contains('/bad/')));
    expect(engine.failedRoots.keys, ['/bad/']);
    expect(engine.statusMessage, contains('/bad/'));
    expect(store.lists, [(path: '/bad/', refresh: true)]);
    expect(
      (await engine.loadComics(1)).data.map((item) => item.id),
      containsAll(['/good/Book/', '/bad/Book/']),
    );

    store.lists.clear();
    final gate = Completer<void>();
    store.onList = (path, refresh) async {
      await gate.future;
      return store.directories[path] ?? [];
    };
    final one = engine.retryFailedRoots();
    final two = engine.retryFailedRoots();
    gate.complete();
    expect((await one).success, isTrue);
    expect((await two).success, isTrue);
    expect(engine.failedRoots, isEmpty);
    expect(engine.syncStatus.value.errorMessage, isNull);
    expect(store.lists, [
      (path: '/bad/', refresh: true),
      (path: '/bad/Book/', refresh: true),
    ]);
    expect(await repository.rootFailures(key), {'/removed/': 'removed'});
    expect(await repository.lastSuccessfulSync(key), previous);
    store.lists.clear();
    expect((await engine.retryFailedRoots()).success, isTrue);
    expect(store.lists, isEmpty);
  });

  test('ZIP EPUB PDF 首次扫描仅登记作品，退出拒绝晚到刮削写回', () async {
    final store = _PipelineStore();
    store.directories['/books/'] = [
      store.file('/books/book.zip'),
      store.file('/books/story.epub'),
      store.file('/books/document.pdf'),
      store.directory('/books/Images/'),
    ];
    store.directories['/books/Images/'] = [
      store.image('/books/Images/001.jpg'),
    ];
    final engine = open(store, ['/books/']);
    await engine.synchronize();
    await engine.waitForBackgroundTasks();
    expect((await engine.loadComics(1)).data, hasLength(4));
    expect(store.statCalls, 0);

    final scrape = Completer<ComicMetaData?>();
    final started = Completer<void>();
    RemoteLibrarySource.configureMetadataScraper((input) async {
      if (input.title != 'Images') return null;
      if (!started.isCompleted) started.complete();
      return scrape.future;
    });
    await engine.processCachedMetadata();
    await started.future;
    await engine.cancel().timeout(const Duration(seconds: 2));
    expect(store.cancellations, 1);
    scrape.complete(const ComicMetaData(title: '晚到书名', author: '', tags: []));
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(store.writes, isEmpty);
    expect(
      (await RemoteLibraryRepository.instance.find(
        'remote-library:pipeline',
        '/books/Images/',
      ))?.title,
      'Images',
    );
  });
}

class _ImageAdapter implements HttpClientAdapter {
  _ImageAdapter(this.firstStatus);
  final int firstStatus;
  var requests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests++;
    return requests == 1
        ? ResponseBody.fromBytes(
            [],
            firstStatus,
            headers: {
              'retry-after': ['120'],
            },
          )
        : ResponseBody.fromBytes([1, 2, 3], 200);
  }

  @override
  void close({bool force = false}) {}
}

class _PipelineStore extends Fake implements RemoteFileStore {
  _PipelineStore({StorageBackend backend = StorageBackend.openlist})
    : account = StorageAccount(
        id: 'pipeline-account',
        backend: backend,
        driver: backend == StorageBackend.webdav ? 'webdav' : 'test',
        name: '测试账号',
        authorization: const {},
      );

  @override
  final StorageAccount account;
  final directories = <String, List<RemoteEntry>>{};
  final texts = <String, String>{};
  final writes = <String>[];
  final linkRefreshes = <bool>[];
  final linkFailures = <String, RemoteStorageException>{};
  final lists = <({String path, bool refresh})>[];
  final textStarted = Completer<void>();
  Completer<void>? textGate;
  Future<List<RemoteEntry>> Function(String path, bool refresh)? onList;
  int textReads = 0;
  int statCalls = 0;
  int cancellations = 0;

  RemoteEntry directory(String path) => RemoteEntry(
    name: path.split('/').where((part) => part.isNotEmpty).last,
    path: path,
    isDirectory: true,
    eTag: 'directory-v1',
  );
  RemoteEntry file(String path) => RemoteEntry(
    name: path.split('/').last,
    path: path,
    isDirectory: false,
    eTag: 'file-v1',
    size: 4096,
  );
  RemoteEntry image(String path) => file(path);

  @override
  Future<List<RemoteEntry>> list(String path, {bool refresh = false}) async {
    lists.add((path: path, refresh: refresh));
    return onList != null
        ? await onList!(path, refresh)
        : directories[path] ?? [];
  }

  @override
  Future<RemoteTextFile> readText(String path) async {
    textReads++;
    if (!textStarted.isCompleted) textStarted.complete();
    await textGate?.future;
    return RemoteTextFile(content: texts[path]!, eTag: 'metadata-v1');
  }

  @override
  Future<RemoteWriteResult> writeText(
    String path,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  }) async {
    writes.add(path);
    texts[path] = content;
    return const RemoteWriteResult();
  }

  @override
  Future<RemoteEntry> stat(String path) async {
    statCalls++;
    return file(path);
  }

  @override
  Future<RemoteLink> link(String path, {bool refresh = false}) async {
    linkRefreshes.add(refresh);
    if (linkFailures.remove(path) case final failure?) throw failure;
    return RemoteLink(url: 'https://files.example$path');
  }

  @override
  Future<void> cancelAll() async {
    cancellations++;
  }
}
