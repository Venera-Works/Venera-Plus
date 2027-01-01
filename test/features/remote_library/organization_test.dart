import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/ai/ai.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/remote_library/organization/organization_analyzer.dart';
import 'package:venera_plus/features/remote_library/organization/organization_plan.dart';
import 'package:venera_plus/features/remote_library/organization/organization_session.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import '../../support/sqlite.dart';

const _library = RemoteLibrary(
  id: 'org',
  sourceKey: 'test_organization',
  accountId: 'dav',
  directories: ['/library/'],
  name: '组织',
  autoRefresh: false,
);
final _type = ComicType.fromKey(_library.sourceKey);

class _Store implements OrganizationRemoteFileStore {
  @override
  final account = const StorageAccount(
    id: 'dav',
    backend: StorageBackend.webdav,
    driver: 'webdav',
    name: 'DAV',
    authorization: {'url': 'https://example.invalid'},
  );
  final files = <String, RemoteEntry>{};
  final texts = <String, String>{};
  final writes = <String>[];
  String? failMove;
  String? intermediate;
  void add(String path, {String tag = '"1"', int size = 900}) {
    final dir = path.endsWith('/');
    files[path] = RemoteEntry(
      path: path,
      name: path.split('/').where((e) => e.isNotEmpty).last,
      isDirectory: dir,
      size: size,
      eTag: tag,
    );
  }

  @override
  Future<List<RemoteEntry>> list(
    String directory, {
    bool refresh = false,
  }) async => [
    for (final file in files.values)
      if (file.path == '$directory${file.name}${file.isDirectory ? '/' : ''}')
        file,
  ];
  @override
  Future<OrganizationCapabilities> organizationCapabilities() async =>
      (create: true, move: true);
  @override
  Future<void> mkdir(String path) async {
    writes.add(path);
    add(path);
  }

  @override
  Future<void> moveForOrganization(
    RemoteEntry source,
    String destination,
  ) async {
    if (destination == failMove) {
      if (intermediate case final path?) {
        files.remove(source.path);
        add(path);
        writes.add(path);
        throw RemoteStorageException(
          '移动结果未确认',
          code: 'organization_unconfirmed',
          organizationPath: path,
        );
      }
      throw const RemoteStorageException('移动失败');
    }
    if (files.containsKey(destination) ||
        files[source.path]?.eTag != source.eTag) {
      throw StateError('冲突');
    }
    files.remove(source.path);
    writes.add(destination);
    add(destination, size: source.size!);
  }

  @override
  Future<void> createOrganizationText(String path, String content) async {
    if (files.containsKey(path)) throw StateError('同名文件');
    writes.add(path);
    texts[path] = content;
    add(path, size: utf8.encode(content).length);
  }

  @override
  Future<RemoteTextFile> readText(String path) async =>
      RemoteTextFile(content: texts[path]!);
  @override
  Future<void> cancelAll() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory dir;
  late _Store store;
  late RemoteLibraryEngine engine;
  late OrganizationSession session;
  Future<List<RemoteEntry>> scan() => session.scan(
    _library.directories,
    cancelToken: CancelToken(),
    onProgress: (_) {},
  );
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('organize-library-');
    App.dataPath = dir.path;
    App.cachePath = dir.path;
    appdata.implicitData.clear();
    CacheManager.debugDisableInitialScan = true;
    await RemoteLibrarySource.resetCacheForTesting();
    RemoteLibrarySource.archiveSchedulerFactory = () =>
        RemoteReadScheduler(minInterval: Duration.zero);
    RemoteLibrarySource.configureMetadataScraper(null);
    store = _Store();
    engine = RemoteLibraryEngine(library: _library, store: store);
    RemoteLibraryEngines.replace(engine);
    session = OrganizationSession(_library);
    if (isSqliteAvailable()) {
      HistoryManager.cache = null;
      LocalFavoritesManager.cache = null;
      await HistoryManager().init();
      await LocalFavoritesManager().init();
    }
  });
  tearDown(() async {
    session.dispose();
    RemoteLibraryEngines.remove(_library.sourceKey);
    await engine.cancel();
    await RemoteLibrarySource.resetCacheForTesting();
    RemoteLibrarySource.archiveSchedulerFactory = null;
    if (HistoryManager().isInitialized) {
      await HistoryManager().flushReadingProgress();
      await HistoryManager().waitForAsyncWrites();
      HistoryManager().close();
      LocalFavoritesManager().close();
      HistoryManager.cache = null;
      LocalFavoritesManager.cache = null;
    }
    await CacheManager.resetForTesting();
    await dir.delete(recursive: true);
  });

  test('模型只接收局部名称，按原文字段归组并在真实扫描逻辑下模拟两卷，不改动文件', () async {
    store
      ..add('/library/[作者]夜航-01[精].cbz')
      ..add('/library/夜航 02 [扫描].pdf')
      ..add('/library/readme.txt');
    final entries = await scan();
    final analyzer = OrganizationAnalyzer(
      entries,
      _library.directories,
      _library.directories,
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final input = jsonDecode(await utf8.decoder.bind(request).join());
      final prompt = input['messages'][1]['content'] as String;
      expect(prompt, isNot(contains('/library/')));
      expect(prompt, isNot(contains('readme.txt')));
      expect(prompt, isNot(contains('example.invalid')));
      final records = jsonDecode(prompt) as List;
      final reply = [
        for (final row in records)
          {
            'id': row['id'],
            'title': '夜航',
            'author': '',
            'review': false,
            'serial': row['names'].toString().contains('01') ? '01' : '02',
          },
      ];
      request.response.write(
        jsonEncode({
          'choices': [
            {
              'message': {'content': jsonEncode(reply)},
            },
          ],
        }),
      );
      await request.response.close();
    });
    final profile = AiProfile(
      name: '本机',
      address: 'http://127.0.0.1:${server.port}',
      apiKey: null,
      model: 'test',
    );
    await analyzer.suggest(
      profile,
      CancelToken(),
      OrganizationMode.full,
      (_, _) {},
    );
    final work = analyzer.works.single;
    expect(work.review, isTrue);
    expect(work.volumes.length, 2);
    work
      ..move = true
      ..create = true;
    final proposal = analyzer.compile(OrganizationMode.full).single;
    expect(proposal.conflicts, isEmpty);
    final changes = proposal.selected.toList();
    expect(changes.length, 3);
    expect(changes.last.destination, '/library/夜航/metadata.json');
    final result = await session.preview(changes);
    expect(result, contains('2 → 1'));
    expect(store.writes, isEmpty);
  });

  test('目标存在、路径越界、预览后版本变化和替换方案均在写入前拒绝', () async {
    store
      ..add('/library/A.cbz')
      ..add('/library/B.cbz');
    final file = (await scan()).first;
    OrganizationChange move(String path) =>
        OrganizationChange(groupId: 'a', destination: path, source: file);
    for (final path in [
      '/library/b.cbz',
      '/else/A.cbz',
      '/library/../other.cbz',
    ]) {
      await expectLater(session.preview([move(path)]), throwsFormatException);
    }
    final actions = [move('/library/C.cbz')];
    await session.preview(actions);
    await expectLater(
      session.execute([move('/library/D.cbz')], onProgress: (_) {}),
      throwsStateError,
    );
    store.add('/library/A.cbz', tag: '"changed"');
    await expectLater(
      session.execute(actions, onProgress: (_) {}),
      throwsStateError,
    );
    expect(store.writes, isEmpty);
  });

  test('完整整理保留附属封面并关联原收藏和阅读页数', () async {
    const old = '/library/旧书.cbz';
    const target = '/library/新书/新书.cbz';
    store
      ..add(old)
      ..add('$old.cover.png');
    final entries = await scan();
    final analyzer = OrganizationAnalyzer(
      entries,
      _library.directories,
      _library.directories,
    );
    analyzer.works.single
      ..title = '新书'
      ..move = true
      ..create = true;
    final changes = analyzer
        .compile(OrganizationMode.full)
        .single
        .selected
        .toList();
    expect(
      changes.map((change) => change.destination),
      containsAll([target, '$target.cover.png', '$target.metadata.json']),
    );
    final folder = LocalFavoritesManager().createFolder('阅读');
    LocalFavoritesManager().addComic(
      folder,
      FavoriteItem(
        id: old,
        name: '旧书',
        coverPath: '$old.cover.png',
        author: '作者',
        type: _type,
        tags: ['tag'],
      ),
    );
    HistoryManager().addHistory(
      History.fromMap({
        'id': old,
        'type': _type.value,
        'title': '旧书',
        'cover': '$old.cover.png',
        'ep': 1,
        'page': 12,
        'time': 1000,
      }),
    );
    await session.preview(changes);
    expect(store.writes, isEmpty);
    final result = await session.execute(changes, onProgress: (_) {});
    expect(result, contains('3'));
    expect(store.files.containsKey(old), isFalse);
    expect(store.files.containsKey(target), isTrue);
    expect(jsonDecode(store.texts['$target.metadata.json']!)['title'], '新书');
    expect(HistoryManager().find(old, _type), isNull);
    expect(HistoryManager().find(target, _type)?.page, 12);
    expect(LocalFavoritesManager().find(target, _type), [folder]);
    expect(
      LocalFavoritesManager().getComic(folder, target, _type).coverPath,
      '$target.cover.png',
    );
    expect(
      await File.fromUri(
        (await Directory(
          '${dir.path}/organization',
        ).list(recursive: true).where((e) => e is File).single).uri,
      ).readAsString(),
      contains('"state":"done"'),
    );
  }, skip: !isSqliteAvailable());

  test('图片目录仅补全作品级元数据，保留作者目录及已有资料', () async {
    store
      ..add('/library/作者/')
      ..add('/library/作者/甲/')
      ..add('/library/作者/甲/第01话/')
      ..add('/library/作者/甲/第01话/001.jpg')
      ..add('/library/作者/甲/第02话/')
      ..add('/library/作者/甲/第02话/001.jpg')
      ..add('/library/作者/乙/')
      ..add('/library/作者/乙/001.jpg')
      ..add('/library/作者/乙/metadata.json');
    store.texts['/library/作者/乙/metadata.json'] = '{"title":"用户自定义"}';
    final analyzer = OrganizationAnalyzer(
      await scan(),
      _library.directories,
      _library.directories,
    );
    final plans = analyzer.compile(OrganizationMode.metadata);
    final changes = [for (final plan in plans) ?plan.originalMetadata];
    expect(changes.single.destination, '/library/作者/甲/metadata.json');
    await session.preview(changes);
    expect(session.previewBooks.length, 2);
    expect(store.writes, isEmpty);
    await session.execute(changes, onProgress: (_) {});
    expect(store.writes, ['/library/作者/甲/metadata.json']);
    expect(store.texts['/library/作者/乙/metadata.json'], '{"title":"用户自定义"}');
  }, skip: !isSqliteAvailable());

  test('同名路径拒绝扫描，快捷方式只占用名称且不能作为整理源或目标', () async {
    store
      ..add('/library/A.cbz')
      ..add('/library/a.cbz');
    await expectLater(scan(), throwsFormatException);
    store.files.remove('/library/a.cbz');
    const shortcut = RemoteEntry(
      name: 'B.cbz',
      path: '/library/B.cbz',
      isDirectory: false,
      organizationBlocked: true,
      eTag: '"1"',
    );
    store.files[shortcut.path] = shortcut;
    final files = await scan();
    expect(session.canMove(shortcut), isFalse);
    for (final change in [
      OrganizationChange(
        groupId: 'A',
        source: files.first,
        destination: shortcut.path,
      ),
      OrganizationChange(
        groupId: 'B',
        source: shortcut,
        destination: '/library/C.cbz',
      ),
    ]) {
      await expectLater(session.preview([change]), throwsFormatException);
    }
    expect(store.writes, isEmpty);
  });

  test('两步移动中断后记录中间路径，不将其标为完成或继续执行原计划', () async {
    const intermediate = '/library/dest/A.cbz';
    store
      ..add('/library/A.cbz')
      ..add('/library/B.cbz')
      ..add('/library/dest/')
      ..failMove = '/library/dest/New A.cbz'
      ..intermediate = intermediate;
    final files = await scan();
    final changes = [
      for (final file in files.where((f) => !f.isDirectory))
        OrganizationChange(
          groupId: file.name,
          source: file,
          destination: '/library/dest/New ${file.name}',
        ),
    ];
    await session.preview(changes);
    await expectLater(
      session.execute(changes, onProgress: (_) {}),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains(intermediate),
        ),
      ),
    );
    expect(session.needsRescan, isTrue);
    await expectLater(
      session.execute(changes, onProgress: (_) {}),
      throwsStateError,
    );
    expect(store.writes, [intermediate]);
    expect(store.files.containsKey('/library/B.cbz'), isTrue);
    final log =
        await Directory(
              '${dir.path}/organization',
            ).list(recursive: true).where((entry) => entry is File).single
            as File;
    final events = (await log.readAsLines())
        .map((line) => jsonDecode(line) as Map)
        .toList();
    expect(events.last, {'state': 'stopped', 'intermediate': intermediate});
    expect(events.any((item) => item.containsKey('completed')), isFalse);
  }, skip: !isSqliteAvailable());

  test('后续移动失败时停止写入，仅迁移已核实成功的作品记录', () async {
    store
      ..add('/library/A.cbz')
      ..add('/library/B.cbz')
      ..add('/library/C.cbz')
      ..failMove = '/library/New B.cbz';
    final files = await scan();
    for (final file in files) {
      HistoryManager().addHistory(
        History.fromMap({
          'id': file.path,
          'type': _type.value,
          'time': 1000,
          'ep': 1,
          'page': 7,
        }),
      );
    }
    final changes = [
      for (final file in files)
        OrganizationChange(
          groupId: file.name,
          source: file,
          destination: '/library/New ${file.name}',
        ),
    ];
    await session.preview(changes);
    await expectLater(
      session.execute(changes, onProgress: (_) {}),
      throwsStateError,
    );
    expect(store.writes, ['/library/New A.cbz']);
    expect(HistoryManager().find('/library/New A.cbz', _type)?.page, 7);
    expect(HistoryManager().find('/library/B.cbz', _type)?.page, 7);
    expect(HistoryManager().find('/library/C.cbz', _type)?.page, 7);
    expect(session.needsRescan, isTrue);
  }, skip: !isSqliteAvailable());

  test('已有阅读进度的两本单卷不能在整理中静默合并', () async {
    store
      ..add('/library/甲.cbz')
      ..add('/library/乙.cbz');
    final files = await scan();
    HistoryManager().addHistory(
      History.fromMap({
        'id': files.first.path,
        'type': _type.value,
        'time': 1000,
        'ep': 1,
        'page': 3,
      }),
    );
    final changes = [
      for (final (i, file) in files.indexed)
        OrganizationChange(
          groupId: 'book',
          source: file,
          destination: '/library/作品 第${i + 1}卷.cbz',
        ),
    ];
    await session.preview(changes);
    await expectLater(
      session.execute(changes, onProgress: (_) {}),
      throwsStateError,
    );
    expect(store.writes, isEmpty);
    expect(HistoryManager().find(files.first.path, _type)?.page, 3);
  }, skip: !isSqliteAvailable());
}
