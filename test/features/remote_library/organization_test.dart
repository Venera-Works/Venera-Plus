import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/ai/ai.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart'
    show BangumiService, BangumiProgressMode, bangumiBindingKey;
import 'package:venera_plus/features/comic_storage/comic_storage.dart'
    show ComicMetaData;
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/remote_library/organization/organization_analyzer.dart';
import 'package:venera_plus/features/remote_library/organization/organization_log.dart';
import 'package:venera_plus/features/remote_library/organization/organization_metadata.dart';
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
  final listed = <String>[];
  String? failMove;
  RemoteStorageException? createFailure;
  bool corruptCreatedMetadata = false;
  String? intermediate;
  bool failReadBack = false;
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
  }) async {
    listed.add(directory);
    if (failReadBack && files.containsKey(intermediate)) {
      throw const RemoteStorageException('回读失败');
    }
    return [
      for (final file in files.values)
        if (file.path == '$directory${file.name}${file.isDirectory ? '/' : ''}')
          file,
    ];
  }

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
    if (texts.remove(source.path) case final text?) texts[destination] = text;
    writes.add(destination);
    add(destination, size: source.size!);
  }

  @override
  Future<void> createOrganizationText(String path, String content) async {
    if (createFailure case final failure?) throw failure;
    if (files.containsKey(path)) throw StateError('同名文件');
    writes.add(path);
    texts[path] = corruptCreatedMetadata
        ? content.replaceFirst('条目简介', '回读异常')
        : content;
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

class _FolderStore extends _Store implements WebDavFileStore {
  @override
  void close() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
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

  Future<OrganizationAnalyzer> analyze() async => OrganizationAnalyzer(
    await scan(),
    _library.directories,
    _library.directories,
  );

  Future<AiProfile> serveModel(
    String Function(List<Map<String, dynamic>>) reply,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final input = jsonDecode(await utf8.decoder.bind(request).join());
      final prompt = input['messages'][1]['content'] as String;
      final rows = (jsonDecode(prompt) as List).cast<Map<String, dynamic>>();
      request.response.write(
        jsonEncode({
          'choices': [
            {
              'message': {'content': reply(rows)},
            },
          ],
        }),
      );
      await request.response.close();
    });
    return AiProfile(
      name: '本机',
      address: 'http://127.0.0.1:${server.port}',
      apiKey: null,
      model: 'test',
    );
  }

  const matched = ComicMetaData(
    title: '女儿的朋友',
    author: '匹配作者',
    tags: ['漫画', '剧情'],
    description: '条目简介',
    bangumiSubjectId: 283966,
  );

  void metadataFile(String path, {Map<String, dynamic> extra = const {}}) {
    final content = jsonEncode({
      'title': '女儿的朋友',
      'author': '原作者',
      'tags': ['原标签'],
      'description': '',
      'chapters': null,
      ...extra,
    });
    store.texts[path] = content;
    store.add(path, size: utf8.encode(content).length);
  }

  Future<void> organizeFiles(
    OrganizationAnalyzer analyzer,
    AiProfile profile, {
    Set<String>? selected,
  }) async {
    await analyzer.suggestLayout(
      profile,
      CancelToken(),
      (_, _) {},
      scope: OrganizationAiScope.all,
      groupEditions: true,
      selectedIds:
          selected ??
          analyzer.layoutNames(OrganizationAiScope.all).keys.toSet(),
    );
  }

  for (final enrich in [false, true]) {
    test('智能归档跨格式的 15 个源文件，模拟后按两类回读，补齐已有资料=$enrich', () async {
      const parent = '/library/N 女儿的朋友/';
      const pdf = '${parent}01 Nedpy_PDF单页高清-62话-台版/';
      const epub = '$parent【漫画】Epub格式/';
      const oldMetadata = '${parent}metadata.json';
      store
        ..add(parent)
        ..add(enrich ? epub : pdf)
        ..add(enrich ? pdf : epub);
      metadataFile(oldMetadata);
      final oldText = store.texts[oldMetadata];
      for (final part in ['01', '02', '03', '04', '05', '45-53话', '54-62话']) {
        store.add('${pdf}Nedpy_$part.pdf');
      }
      for (final part in [
        '卷01',
        '卷02',
        '卷03',
        '卷04',
        '卷05',
        '卷06',
        '話051-055',
        '話056-062',
      ]) {
        store.add('$epub[女兒的朋友]$part.kepub.epub');
      }
      final analyzer = await analyze();
      final allowed = analyzer.layoutNames(OrganizationAiScope.all);
      expect(allowed, hasLength(15));
      final requests = <List<Map<String, dynamic>>>[];
      final model = await serveModel((rows) {
        requests.add(rows);
        return jsonEncode(
          rows.map((row) {
            final file = (row['names'] as List).first as String;
            final range = file.contains('-');
            final serial = RegExp(r'\d+').firstMatch(file)![0]!;
            return {
              'id': row['id'],
              'title': file.endsWith('.pdf') ? '女儿的朋友' : '女兒的朋友',
              'author': '',
              'review': false,
              'serial': range
                  ? (enrich ? RegExp(r'\d+-\d+').firstMatch(file)![0] : '')
                  : enrich
                  ? int.parse(serial)
                  : serial,
              'unit': range ? (enrich ? '話' : '话') : '卷',
              'edition': file.endsWith('.pdf') ? '台版' : '',
            };
          }).toList(),
        );
      });
      await organizeFiles(analyzer, model);
      expect(requests.single, hasLength(15));
      for (final row in requests.single) {
        expect(row['names'], allowed[row['id']]);
        expect(row['names'], contains('N 女儿的朋友'));
        expect(row['names'].toString(), isNot(contains('/library/')));
        expect(row['names'].toString(), isNot(contains('metadata.json')));
      }
      final work = analyzer.works.single;
      expect(work.title, '女儿的朋友');
      expect(work.smartLayout, isTrue);
      expect(work.recognitions, hasLength(15));
      expect(work.review, isFalse);
      expect(work.move || work.create, isFalse);
      var plan = analyzer.compile(OrganizationMode.full).single;
      expect(plan.moveConflicts, isEmpty);
      expect(plan.conflicts, isEmpty);
      expect(plan.missingNumbers, isEmpty);
      expect(plan.duplicateNumbers, isEmpty);
      final lookup = OrganizationMetadataLookup(
        session,
        analyzer.entries,
        existing: enrich
            ? ExistingMetadataPolicy.enrich
            : ExistingMetadataPolicy.keep,
      );
      final candidates = lookup.candidates([plan]);
      expect(candidates.length, enrich ? 1 : 0);
      final queries = <RemoteLibraryMetadataInput>[];
      RemoteLibrarySource.configureMetadataScraper((input) async {
        queries.add(input);
        return matched;
      }, isEnabled: () => false);
      await lookup.match(
        [plan],
        candidates.map((item) => item.id).toSet(),
        CancelToken(),
        (_, _) {},
      );
      expect(queries.length, enrich ? 1 : 0);
      if (enrich) {
        expect(queries.single.manual, isTrue);
        expect(queries.single.title, '女儿的朋友');
        expect(queries.single.fileNames, isEmpty);
        expect(queries.single.directoryTitle, isNull);
        expect(work.metadataStatus, OrganizationMetadataStatus.matched);
      }
      plan = analyzer.compile(OrganizationMode.full).single;
      work
        ..move = true
        ..create = enrich;
      final changes = plan.selected.toList();
      const target = '/library/女儿的朋友/';
      final targets = changes.map((item) => item.destination).toSet();
      expect(targets, {
        for (final part in [
          '01卷',
          '02卷',
          '03卷',
          '04卷',
          '05卷',
          '45-53话',
          '54-62话',
        ])
          '${target}PDF 台版/第$part.pdf',
        for (final part in [
          '01卷',
          '02卷',
          '03卷',
          '04卷',
          '05卷',
          '06卷',
          '51-55话',
          '56-62话',
        ])
          '${target}EPUB/第$part.kepub.epub',
        if (enrich) '$oldMetadata.bak',
        '${target}metadata.json',
      });
      if (enrich) {
        expect(changes[changes.length - 2].isMetadataBackup, isTrue);
        expect(changes.last.source, isNull);
        work.create = false;
        expect(plan.selected.last.source?.path, oldMetadata);
        work.create = true;
      }
      final expected = plan.expectedWork!;
      await expectLater(
        session.preview(
          changes,
          expectedWorks: [
            (
              title: work.title,
              metadataPath: expected.metadataPath,
              editions: {...expected.editions}
                ..remove(expected.editions.keys.first),
            ),
          ],
        ),
        throwsStateError,
      );
      await session.preview(changes, expectedWorks: [expected]);
      final book = session.previewBooks.single;
      expect(book.volumes, hasLength(15));
      expect(
        book.volumes.where((item) => item.edition == 'EPUB'),
        hasLength(8),
      );
      expect(
        book.volumes.where((item) => item.edition == 'PDF 台版'),
        hasLength(7),
      );
      expect(book.volumes.where((item) => item.name.unit == '话'), hasLength(4));
      expect(
        book.volumes.where((item) => item.name.unit == '卷'),
        hasLength(11),
      );
      expect(book.metadataPath, '${target}metadata.json');
      expect(store.writes, isEmpty);
      final previousBindings = appdata.settings['bangumiBindings'];
      final originalId = session.previewBeforeBooks.single.id;
      if (enrich) {
        addTearDown(
          () => appdata.settings['bangumiBindings'] = previousBindings,
        );
        appdata.settings['bangumiBindings'] = {
          bangumiBindingKey(_library.sourceKey, originalId): {
            'comicId': originalId,
            'sourceKey': _library.sourceKey,
            'subjectId': matched.bangumiSubjectId,
            'subjectTitle': matched.title,
            'progressMode': 'episode',
          },
        };
      }
      await session.execute(changes, onProgress: (_) {});
      for (final path in targets) {
        expect(store.files, contains(path));
      }
      expect(store.files.containsKey(oldMetadata), isFalse);
      if (enrich) {
        expect(originalId, isNot(book.id));
        expect(
          BangumiService().bindingFor(_library.sourceKey, originalId),
          isNull,
        );
        final binding = BangumiService().bindingFor(
          _library.sourceKey,
          book.id,
        );
        expect(binding?.subjectId, matched.bangumiSubjectId);
        expect(binding?.progressMode, BangumiProgressMode.episode);
        expect(store.texts['$oldMetadata.bak'], oldText);
        final saved = jsonDecode(store.texts[book.metadataPath]!);
        expect(saved['bangumiSubjectId'], matched.bangumiSubjectId);
        expect(saved['author'], '原作者');
        expect(saved['description'], matched.description);
        expect(saved['tags'], ['原标签', ...matched.tags]);
      } else {
        expect(store.texts[book.metadataPath], oldText);
      }
    });
  }

  test('智能归档按同一选择根跨散落目录合并，校对单位仍保留卷号证据', () async {
    store
      ..add('/library/散装/')
      ..add('/library/散装/夜航_01.pdf')
      ..add('/library/散装/夜航_01.pdf.cover.png')
      ..add('/library/补档/')
      ..add('/library/补档/夜航 第02话.pdf')
      ..add('/library/私密/')
      ..add('/library/私密/其他 03.pdf');
    final analyzer = await analyze();
    final names = analyzer.layoutNames(OrganizationAiScope.all);
    final selected = names.keys
        .where((key) => names[key]!.first.contains('夜航'))
        .toSet();
    final sent = <String>[];
    final model = await serveModel((rows) {
      sent.add(jsonEncode(rows));
      return jsonEncode([
        for (final row in rows)
          {
            'id': row['id'],
            'title': '夜航',
            'author': '',
            'review': false,
            'serial': row['names'].first.contains('01') ? '01' : '02',
            'unit': '话',
            'edition': '',
          },
      ]);
    });
    await organizeFiles(analyzer, model, selected: selected);
    expect(sent.single, isNot(contains('私密')));
    expect(sent.single, isNot(contains('其他')));
    final work = analyzer.works.singleWhere((w) => w.smartLayout);
    expect(work.review, isFalse);
    expect(
      analyzer.works.singleWhere((w) => !w.smartLayout).analyzedByAi,
      isFalse,
    );
    final plan = analyzer
        .compile(OrganizationMode.full, createMetadata: false)
        .singleWhere((p) => p.work == work);
    expect(plan.moveConflicts, isEmpty);
    expect(
      plan.moves.map((m) => m.destination),
      unorderedEquals([
        '/library/夜航/PDF/第01话.pdf',
        '/library/夜航/PDF/第01话.pdf.cover.png',
        '/library/夜航/PDF/第02话.pdf',
      ]),
    );
    work.move = true;
    await session.preview(
      plan.selected.toList(),
      expectedWorks: [plan.expectedWork!],
    );
    final first = work.volumes.singleWhere((v) => v.serial == '1');
    final second = work.volumes.singleWhere((v) => v.serial == '2');
    expect(analyzer.setSerial(work, second, '2', unit: '卷'), isFalse);
    expect(analyzer.setSerial(work, first, '1', unit: '卷'), isTrue);
    expect(work.move, isFalse);
    expect(work.review, isTrue);
    expect(
      work.recognitions.firstWhere((r) => r.fileName == first.file.name).unit,
      '话',
    );
    expect(
      analyzer
          .compile(OrganizationMode.full)
          .singleWhere((p) => p.work == work)
          .moves
          .map((m) => m.destination),
      contains('/library/夜航/PDF/第01卷.pdf'),
    );
    expect(store.writes, isEmpty);
  });

  test('同名同卷与越界书名不能写入，未完整选择时不替用户拆组', () async {
    store
      ..add('/library/A/')
      ..add('/library/B/')
      ..add('/library/A/夜航 第01卷.pdf')
      ..add('/library/A/夜航 第02卷.pdf')
      ..add('/library/B/夜航 第01卷.pdf');
    final analyzer = await analyze();
    String title = '../夜航';
    final model = await serveModel(
      (rows) => jsonEncode([
        for (final row in rows)
          {
            'id': row['id'],
            'title': title,
            'author': '',
            'review': false,
            'serial': '',
            'unit': '卷',
            'edition': '',
          },
      ]),
    );
    await expectLater(organizeFiles(analyzer, model), throwsFormatException);
    expect(analyzer.works.any((w) => w.analyzedByAi), isFalse);
    title = '夜航';
    final selected = analyzer
        .layoutNames(OrganizationAiScope.all)
        .entries
        .where((row) => row.value.first.contains('01'))
        .map((row) => row.key)
        .toSet();
    await organizeFiles(analyzer, model, selected: selected);
    expect(analyzer.works.any((w) => w.smartLayout), isFalse);
    expect(analyzer.works.first.volumes, hasLength(2));
    final full = OrganizationAnalyzer(
      analyzer.entries,
      _library.directories,
      _library.directories,
    );
    await organizeFiles(full, model);
    final duplicate = full.compile(OrganizationMode.full).single;
    expect(duplicate.duplicate, isTrue);
    expect(duplicate.moveConflicts, contains('/library/夜航/PDF/第01卷.pdf'));
    duplicate.work.move = true;
    expect(duplicate.selected, isEmpty);
    expect(store.writes, isEmpty);
  });

  test('已有基础元数据只在完整配对时原位补全，不覆盖已有绑定或备份', () async {
    const file = '/library/夜航.cbz';
    const path = '$file.metadata.json';
    store.add(file);
    metadataFile(path, extra: {'title': '夜航', 'tags': <String>[]});
    final old = store.texts[path];
    final analyzer = await analyze();
    final lookup = OrganizationMetadataLookup(session, analyzer.entries);
    var plans = analyzer.compile(OrganizationMode.metadata);
    final work = lookup.candidates(plans).single;
    RemoteLibrarySource.configureMetadataScraper(
      (_) async => const ComicMetaData(
        title: '夜航',
        author: '作者',
        description: '漫画介绍',
        tags: ['冒险'],
        bangumiSubjectId: 52,
      ),
      isEnabled: () => false,
    );
    await lookup.match(plans, {work.id}, CancelToken(), (_, _) {});
    plans = analyzer.compile(OrganizationMode.metadata);
    work.create = true;
    final changes = plans.single.selected.toList();
    expect(changes.map((change) => change.destination), ['$path.bak', path]);
    await expectLater(session.preview([changes.first]), throwsFormatException);
    await expectLater(
      session.preview(changes.reversed.toList()),
      throwsFormatException,
    );
    await session.preview(changes);
    final previousBindings = appdata.settings['bangumiBindings'];
    final id = session.previewBeforeBooks.single.id;
    try {
      appdata.settings['bangumiBindings'] = {
        bangumiBindingKey(_library.sourceKey, id): {
          'comicId': id,
          'sourceKey': _library.sourceKey,
          'subjectId': 53,
          'subjectTitle': '另一部作品',
        },
      };
      await expectLater(
        session.execute(changes, onProgress: (_) {}),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'reason',
            contains('Bangumi'),
          ),
        ),
      );
    } finally {
      appdata.settings['bangumiBindings'] = previousBindings;
    }
    await session.preview(changes);
    expect(store.writes, isEmpty);
    await session.execute(changes, onProgress: (_) {});
    expect(store.texts['$path.bak'], old);
    expect(jsonDecode(store.texts[path]!)['bangumiSubjectId'], 52);
    expect(store.writes, ['$path.bak', path]);
  });

  test('未匹配、查询取消或已有备份和自定义资料时，不创建占位文件', () async {
    for (final name in [
      '普通',
      '未选',
      '已备份',
      '自定义',
      '已关联',
      '章节',
      '已有标签',
      '其他作品',
      '仅剩备份',
    ]) {
      store.add('/library/$name.cbz');
    }
    metadataFile(
      '/library/其他作品.cbz.metadata.json',
      extra: {'tags': <String>[]},
    );
    store.add('/library/仅剩备份.cbz.metadata.json.bak');
    metadataFile('/library/已备份.cbz.metadata.json');
    store.add('/library/已备份.cbz.metadata.json.bak');
    metadataFile('/library/自定义.cbz.metadata.json', extra: {'custom': 10});
    metadataFile(
      '/library/已关联.cbz.metadata.json',
      extra: {'bangumiSubjectId': 89},
    );
    metadataFile('/library/章节.cbz.metadata.json', extra: {'chapters': []});
    metadataFile('/library/已有标签.cbz.metadata.json');
    final analyzer = await analyze();
    final lookup = OrganizationMetadataLookup(session, analyzer.entries);
    final plans = analyzer.compile(OrganizationMode.metadata);
    final choices = lookup.candidates(plans);
    expect(choices.map((w) => w.title), isNot(contains('已备份')));
    expect(choices.map((w) => w.title), isNot(contains('仅剩备份')));
    expect(
      plans.singleWhere((p) => p.work.title == '仅剩备份').conflicts,
      contains('/library/仅剩备份.cbz.metadata.json.bak'),
    );
    final calls = <String>[];
    RemoteLibrarySource.configureMetadataScraper((input) async {
      calls.add(input.title);
      return null;
    });
    await lookup.match(
      plans,
      {
        for (final work in choices)
          if (work.title != '未选') work.id,
      },
      CancelToken(),
      (_, _) {},
    );
    expect(calls, ['普通']);
    expect(
      choices.firstWhere((w) => w.title == '其他作品').metadataStatus,
      OrganizationMetadataStatus.kept,
    );
    final normal = choices.firstWhere((w) => w.title == '普通');
    expect(normal.metadataStatus, OrganizationMetadataStatus.noMatch);
    final token = CancelToken();
    RemoteLibrarySource.configureMetadataScraper((input) async {
      token.cancel();
      return matched;
    });
    await lookup.match(plans, {normal.id}, token, (_, _) {});
    expect(normal.metadata, isNull);
    expect(
      analyzer
          .compile(OrganizationMode.metadata)
          .every((p) => p.originalMetadata == null && p.metadata == null),
      isTrue,
    );
    expect(store.writes, isEmpty);
  });

  test('补全后回读到等长错误内容立即中止，保留原资料和备份位置', () async {
    const file = '/library/女儿的朋友.cbz';
    const path = '$file.metadata.json';
    store
      ..add(file)
      ..corruptCreatedMetadata = true;
    metadataFile(path, extra: {'tags': <String>[]});
    final old = store.texts[path];
    final analyzer = await analyze();
    final lookup = OrganizationMetadataLookup(session, analyzer.entries);
    final plans = analyzer.compile(OrganizationMode.metadata);
    final work = lookup.candidates(plans).single;
    RemoteLibrarySource.configureMetadataScraper((_) async => matched);
    await lookup.match(plans, {work.id}, CancelToken(), (_, _) {});
    work.create = true;
    final changes = analyzer
        .compile(OrganizationMode.metadata)
        .single
        .selected
        .toList();
    await session.preview(changes);
    await expectLater(
      session.execute(changes, onProgress: (_) {}),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'backup',
          contains('$path.bak'),
        ),
      ),
    );
    expect(store.texts['$path.bak'], old);
    expect(store.writes, ['$path.bak', path]);
    expect(session.needsRescan, isTrue);
  });

  for (final action in OrganizationBatchAction.values) {
    test('分批分析失败后 ${action.name} 不会重复发送已识别项或混入未选名称', () async {
      for (var i = 0; i < 22; i++) {
        store.add('/library/[原稿]作品$i完结.cbz');
      }
      store.add('/library/已整理.cbz');
      final analyzer = await analyze();
      final scope = OrganizationAiScope.uncertain;
      final names = analyzer.aiNames(scope);
      expect(names, hasLength(22));
      final selected = names.keys.take(21).toSet();
      expect(
        analyzer.aiNames(scope, selectedIds: selected).keys,
        selected.toList(),
      );
      final calls = <List<String>>[];
      final model = await serveModel((rows) {
        calls.add([for (final row in rows) row['id'] as String]);
        // 模型返回的路径既不是原文证据，也不能当作写入目标使用。
        final invalid = calls.length == 2;
        final data = [
          for (final row in rows)
            {
              'id': row['id'],
              'title': invalid
                  ? '../other'
                  : (row['names'][0] as String)
                        .split(']')
                        .last
                        .split('.')
                        .first,
              'author': '',
              'review': false,
              'serial': '',
            },
        ];
        return '```json\n${jsonEncode(data)}\n```';
      });
      final token = CancelToken();
      var errors = 0;
      await analyzer.suggest(
        model,
        token,
        OrganizationMode.metadata,
        (_, _) {},
        scope: scope,
        selectedIds: selected,
        onBatchError: (batch, total, error) async {
          errors++;
          expect((batch, total), (2, 2));
          expect(error, isFormatException);
          expect(analyzer.works.any((w) => w.suggested), isFalse);
          return action;
        },
      );
      expect(errors, 1);
      expect(calls[0], selected.take(20));
      expect(calls[1], [selected.last]);
      if (action == OrganizationBatchAction.retry) {
        expect(calls, hasLength(3));
        expect(calls.last, calls[1]);
      } else {
        expect(calls, hasLength(2));
      }
      expect(token.isCancelled, action == OrganizationBatchAction.stop);
      final adopted = analyzer.works.where((w) => w.suggested).map((w) => w.id);
      expect(adopted, switch (action) {
        OrganizationBatchAction.retry => selected.toList(),
        OrganizationBatchAction.skip => selected.take(20).toList(),
        _ => <String>[],
      });
      expect(store.writes, isEmpty);
    });
  }

  test('只归类时保留漫画和同名附件原名，不生成元数据，模拟仍能识别两卷', () async {
    store
      ..add('/library/夜航 第1卷.cbz')
      ..add('/library/夜航 第1卷.cbz.cover.png')
      ..add('/library/夜航 第2卷.cbz');
    final analyzer = await analyze();
    final plan = analyzer
        .compile(
          OrganizationMode.full,
          naming: OrganizationNaming.volume,
          renameFiles: false,
          createMetadata: false,
        )
        .single;
    expect(plan.conflicts, isEmpty);
    expect(plan.moveConflicts, isEmpty);
    expect(plan.originalMetadata, isNull);
    expect(plan.metadata, isNull);
    expect(
      plan.moves.map((c) => c.destination),
      unorderedEquals([
        '/library/夜航/夜航 第1卷.cbz',
        '/library/夜航/夜航 第1卷.cbz.cover.png',
        '/library/夜航/夜航 第2卷.cbz',
      ]),
    );
    await session.preview(plan.moves);
    expect(session.previewBooks.single.volumes, hasLength(2));
    expect(store.writes, isEmpty);
    final queries = <String>[];
    RemoteLibrarySource.configureMetadataScraper((input) async {
      queries.add(input.title);
      return matched;
    }, isEnabled: () => true);
    await session.execute(plan.moves, onProgress: (_) {});
    await engine.waitForBackgroundTasks();
    expect(queries, isEmpty);
    expect(
      store.writes,
      unorderedEquals([
        '/library/夜航/',
        for (final change in plan.moves) change.destination,
      ]),
    );
  });

  test('平铺分卷的系列前缀写法不同，按书库顺序找到并迁移已有资料', () async {
    store
      ..add('/library/A_B 第01卷.cbz')
      ..add('/library/A B 第02卷.cbz')
      ..add('/library/A B.metadata.json')
      ..add('/library/A B.cover.jpg');
    final analyzer = await analyze();
    final plan = analyzer
        .compile(
          OrganizationMode.full,
          renameFiles: false,
          createMetadata: false,
        )
        .single;
    expect(plan.moveConflicts, isEmpty);
    expect(plan.metadata, isNull);
    expect(
      plan.moves.map((c) => c.destination),
      unorderedEquals([
        '/library/A B/A_B 第01卷.cbz',
        '/library/A B/A B 第02卷.cbz',
        '/library/A B/metadata.json',
        '/library/A B/cover.jpg',
      ]),
    );
    expect(analyzer.retained, isEmpty);
  });

  test('仅归类也拦截同名目标和同路径已有元数据，不能把旧资料串到新作品', () async {
    store
      ..add('/library/夜航.cbz')
      ..add('/library/夜航/')
      ..add('/library/夜航/夜航.cbz.metadata.json');
    final analyzer = await analyze();
    final plan = analyzer
        .compile(
          OrganizationMode.full,
          renameFiles: false,
          createMetadata: false,
        )
        .single;
    expect(plan.moveConflicts, contains('/library/夜航/夜航.cbz.metadata.json'));
    plan.work.move = true;
    expect(plan.selected, isEmpty);
  });

  test('统一命名后的目录名遮蔽原有话号时，标出冲突并禁止执行', () async {
    store
      ..add('/library/第1卷/')
      ..add('/library/第1卷/第01话.cbz')
      ..add('/library/第1卷/第02话.cbz');
    final analyzer = await analyze();
    final plan = analyzer
        .compile(
          OrganizationMode.full,
          naming: OrganizationNaming.volume,
          createMetadata: false,
        )
        .single;
    expect(
      plan.moveConflicts,
      containsAll(['/library/第1卷/第1卷 第01话.cbz', '/library/第1卷/第1卷 第02话.cbz']),
    );
    plan.work.move = true;
    expect(plan.selected, isEmpty);
  });

  test('同目录同作品的明确版本生成待确认子目录，未选择元数据也能识别', () async {
    store
      ..add('/library/夜航 [台版] 01.cbz')
      ..add('/library/夜航 [台版] 01.cbz.cover.jpg')
      ..add('/library/夜航 [台版] 02.cbz')
      ..add('/library/夜航 [日版] 01.cbz')
      ..add('/library/夜航 01 [全彩版].zip');
    final analyzer = await analyze();
    expect(analyzer.works.length, greaterThan(1));
    analyzer.groupEditions();
    final work = analyzer.works.single;
    expect(work.review, isTrue);
    expect(work.move || work.create, isFalse);
    expect(work.canRegroup, isFalse);
    final plan = analyzer.compile(OrganizationMode.full).single;
    expect(plan.conflicts, isEmpty);
    expect(plan.moveConflicts, isEmpty);
    expect(plan.duplicate, isFalse);
    expect(
      plan.moves.map((c) => c.destination),
      unorderedEquals([
        '/library/夜航/台版/夜航 01.cbz',
        '/library/夜航/台版/夜航 01.cbz.cover.jpg',
        '/library/夜航/台版/夜航 02.cbz',
        '/library/夜航/日版/夜航 01.cbz',
        '/library/夜航/全彩版/夜航 01.zip',
      ]),
    );
    await session.preview(plan.moves);
    final book = session.previewBooks.single;
    expect(book.volumes.map((v) => v.edition).toSet(), {'台版', '日版', '全彩版'});
    expect(book.volumes, hasLength(4));
    expect(store.writes, isEmpty);
  });

  test('同一原系列的不同版别共用原处元数据，分目录后仍可模拟两版', () async {
    store
      ..add('/library/夜航 第01卷 [台版].cbz')
      ..add('/library/夜航 第01卷 [日版].cbz');
    final analyzer = await analyze();
    final original = analyzer.compile(OrganizationMode.metadata).single;
    expect(original.originalMetadata?.destination, '/library/夜航.metadata.json');
    await session.preview([original.originalMetadata!]);
    expect(session.previewBooks, hasLength(1));
    analyzer.groupEditions();
    final plan = analyzer.compile(OrganizationMode.full).single;
    expect(plan.originalMetadata?.destination, '/library/夜航.metadata.json');
    expect(
      plan.moves.map((c) => c.destination),
      unorderedEquals([
        '/library/夜航/台版/夜航 第01卷.cbz',
        '/library/夜航/日版/夜航 第01卷.cbz',
      ]),
    );
    await session.preview(plan.moves);
    expect(session.previewBooks.single.volumes.map((v) => v.edition).toSet(), {
      '台版',
      '日版',
    });
    expect(store.writes, isEmpty);
  });

  test('手动将单卷并入已有单卷时不重复卷号，扫描后仍为第一、二卷', () async {
    store
      ..add('/library/乙 第01卷.cbz')
      ..add('/library/甲 第02卷.cbz')
      ..add('/library/甲 第02卷.cbz.cover.jpg');
    final analyzer = await analyze();
    final target = analyzer.works.first;
    final source = analyzer.works.last;
    analyzer.reassign(source, source.volumes.single, target.title);
    final plan = analyzer.compile(OrganizationMode.full).single;
    expect(plan.work.title, '乙');
    expect(plan.work.review, isTrue);
    expect(plan.moveConflicts, isEmpty);
    expect(
      plan.moves.map((c) => c.destination),
      containsAll([
        '/library/乙/乙 第01卷.cbz',
        '/library/乙/乙 第02卷.cbz',
        '/library/乙/乙 第02卷.cbz.cover.jpg',
      ]),
    );
    await session.preview(plan.moves);
    expect(session.previewBooks.single.volumes.map((v) => v.name.first), [
      1,
      2,
    ]);
    expect(store.writes, isEmpty);
  });

  test('版本归组不拆共享资料、合并重号或跨目录', () async {
    store
      ..add('/library/夜航 [台版] 01.cbz')
      ..add('/library/夜航 [日版] 01.cbz')
      ..add('/library/夜航.metadata.json')
      ..add('/library/春日 [台版] 01.cbz')
      ..add('/library/春日 [台版] 01.pdf')
      ..add('/library/春日 [日版] 02.cbz')
      ..add('/library/冬日 [台版] 01.cbz')
      ..add('/library/分类/')
      ..add('/library/分类/冬日 [日版] 01.cbz');
    final analyzer = await analyze();
    final original = analyzer.works.length;
    analyzer.groupEditions();
    expect(analyzer.works, hasLength(original));
    expect(analyzer.works.any((work) => work.regrouped), isFalse);
    expect(store.writes, isEmpty);
  });

  test('规范文件名也保留 AI 识别的卷号、双扩展名和同名封面', () async {
    store
      ..add('/library/夜航 01 完结.kepub.epub')
      ..add('/library/夜航 01 完结.kepub.epub.cover.jpg');
    final analyzer = await analyze();
    final model = await serveModel(
      (rows) => jsonEncode([
        {
          'id': rows.single['id'],
          'title': '夜航',
          'author': '',
          'review': false,
          'serial': '01',
        },
      ]),
    );
    await analyzer.suggest(
      model,
      CancelToken(),
      OrganizationMode.rename,
      (_, _) {},
    );
    final plan = analyzer.compile(OrganizationMode.rename).single;
    expect(plan.moves.map((c) => c.destination), [
      '/library/夜航 01.kepub.epub',
      '/library/夜航 01.kepub.epub.cover.jpg',
    ]);
    await session.preview(plan.moves);
    expect(session.previewBooks.single.archive, plan.moves.first.destination);
    expect(store.writes, isEmpty);
  });

  test('缺卷和重号按版本独立计算，更正卷号重新编译，保留合卷与话号单位', () async {
    store
      ..add('/library/夜航/')
      ..add('/library/夜航/台版/')
      ..add('/library/夜航/台版/01.cbz')
      ..add('/library/夜航/台版/03.cbz')
      ..add('/library/夜航/台版/03.pdf')
      ..add('/library/夜航/日版/')
      ..add('/library/夜航/日版/01-02.cbz')
      ..add('/library/夜航/日版/第03话.cbz');
    final analyzer = await analyze();
    final work = analyzer.works.single;
    final original = analyzer.compile(OrganizationMode.rename).single;
    expect(original.missingNumbers, ['台版 2卷']);
    expect(original.duplicateNumbers, ['台版 3卷']);
    final pdf = work.volumes.singleWhere((v) => v.file.name == '03.pdf');
    final range = work.volumes.singleWhere((v) => v.file.name == '01-02.cbz');
    expect(analyzer.setSerial(work, range, '3'), isFalse);
    expect(analyzer.setSerial(work, pdf, 'not a number'), isFalse);
    work.move = work.create = true;
    expect(analyzer.setSerial(work, pdf, '2'), isTrue);
    expect(work.move || work.create, isFalse);
    final plan = analyzer
        .compile(OrganizationMode.rename, naming: OrganizationNaming.volume)
        .single;
    expect(plan.duplicateNumbers, isEmpty);
    expect(plan.missingNumbers, isEmpty);
    expect(
      plan.moves.map((c) => c.destination),
      containsAll([
        '/library/夜航/台版/夜航 第02卷.pdf',
        '/library/夜航/日版/夜航 第01-02卷.cbz',
        '/library/夜航/日版/夜航 第03话.cbz',
      ]),
    );
    expect(store.writes, isEmpty);
  });

  test('版本旁有空目录时只生成作品级元数据，模拟结果保持分卷归属', () async {
    store
      ..add('/library/夜航/')
      ..add('/library/夜航/台版/')
      ..add('/library/夜航/台版/01.cbz')
      ..add('/library/夜航/台版/02.cbz')
      ..add('/library/夜航/日版/');
    final plan = (await analyze()).compile(OrganizationMode.metadata).single;
    expect(plan.originalMetadata?.destination, '/library/夜航/metadata.json');
    await session.preview([plan.originalMetadata!]);
    expect(session.previewBeforeBooks.single.volumes, hasLength(2));
    expect(session.previewBooks.single.title, '夜航');
    expect(session.previewDirectories, isEmpty);
    expect(store.writes, isEmpty);
  });

  test('目录名与卷名不同时保留共享封面，需确认且不能拆散', () async {
    store
      ..add('/library/作者/')
      ..add('/library/作者/夜航 第01卷.cbz')
      ..add('/library/作者/夜航 第02卷.cbz')
      ..add('/library/作者/cover.jpg');
    final analyzer = await analyze();
    final work = analyzer.works.single;
    expect(work.review, isTrue);
    expect(work.canRegroup, isFalse);
    work.title = '夜航';
    final plan = analyzer.compile(OrganizationMode.full).single;
    expect(
      plan.moves.map((e) => e.destination),
      contains('/library/夜航/cover.jpg'),
    );
    await session.preview(plan.moves);
    expect(session.previewDirectories, ['/library/夜航/']);
    expect(store.writes, isEmpty);
  });

  test('库根无书名的卷标仅按明确单位归组，裸数字仍独立', () async {
    store
      ..add('/library/第01卷.cbz')
      ..add('/library/第02卷.cbz')
      ..add('/library/01.cbz')
      ..add('/library/02.cbz');
    final analyzer = await analyze();
    final plans = analyzer.compile(OrganizationMode.metadata);
    expect(plans, hasLength(3));
    final changes = [for (final plan in plans) ?plan.originalMetadata];
    expect(
      changes.map((change) => change.destination),
      unorderedEquals([
        '/library/library.metadata.json',
        '/library/01.cbz.metadata.json',
        '/library/02.cbz.metadata.json',
      ]),
    );
    await session.preview(changes);
    expect(session.previewBooks, hasLength(3));
    expect(store.writes, isEmpty);
  });

  test('移动冲突不影响原位置补元数据，目录快捷方式不能浏览、递归或作为目标', () async {
    const shortcut = RemoteEntry(
      name: 'Alias',
      path: '/library/Alias/',
      isDirectory: true,
      organizationBlocked: true,
      organizationVersion: 'version',
    );
    store.files[shortcut.path] = shortcut;
    store
      ..add('/library/A.cbz')
      ..add('/library/Alias/Hidden.cbz');
    expect(await session.listDirectories('/library/'), isEmpty);
    final analyzer = await analyze();
    expect(store.listed, isNot(contains(shortcut.path)));
    expect(analyzer.entries.first.organizationBlocked, isTrue);
    expect(analyzer.entries.first.organizationVersion, 'version');
    final work = analyzer.works.single
      ..title = 'Alias'
      ..move = true
      ..create = true;
    final plan = analyzer.compile(OrganizationMode.full).single;
    expect(plan.moveConflicts, contains('/library/Alias/'));
    expect(plan.selected, isEmpty);
    await expectLater(session.preview(plan.moves), throwsFormatException);
    work.move = false;
    expect(plan.selected.single.destination, '/library/A.cbz.metadata.json');
    await session.preview(plan.selected.toList());
    expect(store.writes, isEmpty);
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
    expect(work.analyzedByAi, isTrue);
    expect(
      work.recognitions.map((item) => item.localTitle),
      unorderedEquals(['[作者]夜航-01[精]', '夜航 02 [扫描]']),
    );
    expect(
      work.recognitions.every((item) => item.changed && item.ai.title == '夜航'),
      isTrue,
    );
    final first = work.volumes.firstWhere((v) => v.file.name.contains('01'));
    expect(analyzer.setSerial(work, first, '03'), isTrue);
    analyzer.reassign(work, first, '另册');
    final separate = analyzer.works.firstWhere((w) => w.title == '另册');
    expect(separate.volumes.single.serial, '03');
    expect(separate.suggested, isFalse);
    expect(separate.analyzedByAi, isTrue);
    expect(separate.recognitions.single.fileName, '[作者]夜航-01[精].cbz');
    expect(separate.recognitions.single.ai.serial, '01');
    expect(work.recognitions.single.ai.serial, '02');
    expect(work.recognitions.single.fileName, '夜航 02 [扫描].pdf');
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

  test('元数据校验失败时提示阶段，整理记录保留中间路径且不记为完成', () async {
    const temporary = '/library/作品/venera-organize-example.tmp.json';
    store
      ..add('/library/作品/')
      ..add('/library/作品/001.jpg')
      ..createFailure = const RemoteStorageException(
        'operation failed',
        code: 'organization_unconfirmed',
        organizationPath: temporary,
        metadataStage: MetadataWriteStage.readBack,
      );
    final analyzer = OrganizationAnalyzer(
      await scan(),
      _library.directories,
      _library.directories,
    );
    final changes = [
      analyzer.compile(OrganizationMode.metadata).single.originalMetadata!,
    ];
    await session.preview(changes);
    await expectLater(
      session.execute(changes, onProgress: (_) {}),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains(temporary),
            contains(MetadataWriteStage.readBack.message),
          ),
        ),
      ),
    );
    final log = (await OrganizationLog(_library).files()).single;
    final record = await OrganizationRecord.read(log.path);
    expect(record.intermediate, temporary);
    expect(record.metadataStage, MetadataWriteStage.readBack);
    expect(record.done, isEmpty);
    expect(record.verified, isFalse);
  }, skip: !isSqliteAvailable());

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

  test('部分移动和回读同时失败时历史仍保留中间路径与已确认计数', () async {
    const intermediate = '/library/dest/B.cbz';
    store
      ..add('/library/A.cbz')
      ..add('/library/B.cbz')
      ..add('/library/dest/')
      ..failMove = '/library/dest/New B.cbz'
      ..intermediate = intermediate
      ..failReadBack = true;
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
          allOf(contains(intermediate), contains('Could not verify')),
        ),
      ),
    );
    final log =
        await Directory(
              '${dir.path}/organization',
            ).list(recursive: true).where((entry) => entry is File).single
            as File;
    final events = (await log.readAsLines())
        .map((line) => jsonDecode(line) as Map)
        .toList();
    expect(events.last, {'state': 'stopped', 'intermediate': intermediate});
    expect(
      events.where((row) => row.containsKey('completed')).single['completed'],
      '/library/dest/New A.cbz',
    );
    expect(session.needsRescan, isTrue);
  }, skip: !isSqliteAvailable());

  test('整理记录区分 WebDAV 用户和地址，不受密码轮换影响', () {
    String identity(String server, String user, String password) =>
        OrganizationLog.accountIdentity(
          store.account.copyWith(
            authorization: {'url': server, 'user': user, 'password': password},
          ),
        );
    final before = identity('https://example.invalid/dav/', 'a', 'one');
    expect(before, isNotEmpty);
    expect(identity('https://example.invalid/dav/', 'a', 'two'), before);
    expect(identity('https://example.invalid/dav/', 'b', 'one'), isNot(before));
    expect(
      identity('https://example.invalid/other/', 'a', 'one'),
      isNot(before),
    );
    expect(before, isNot(contains('example.invalid')));
  });

  for (final overlap in [false, true]) {
    test('库外单部图片漫画识别不越出目录，执行前新建重叠书库时阻止写入 ($overlap)', () async {
      final storage = RemoteStorageAccounts.instance;
      final previousAccounts = appdata.settings[remoteStorageAccountsSetting];
      final previousLibraries = appdata.settings[remoteLibrariesSetting];
      final detached = _FolderStore()
        ..add('/other/夜航/001.jpg')
        ..add('/other/夜航/002.jpg')
        ..add('/other/不可访问.cbz');
      appdata.settings[remoteStorageAccountsSetting] = [
        detached.account.toJson(),
      ];
      appdata.settings[remoteLibrariesSetting] = [];
      storage.debugWebDavStoreFactory = (_) => detached;
      final folder = OrganizationFolder(
        accountId: detached.account.id,
        name: detached.account.name,
        directory: '/other/夜航/',
      );
      final temporary = OrganizationSession(folder);
      addTearDown(() {
        temporary.dispose();
        storage.debugWebDavStoreFactory = null;
        appdata.settings[remoteStorageAccountsSetting] = previousAccounts;
        appdata.settings[remoteLibrariesSetting] = previousLibraries;
      });
      final entries = await temporary.scan(
        folder.directories,
        cancelToken: CancelToken(),
        onProgress: (_) {},
      );
      expect(entries, hasLength(2));
      final analyzer = OrganizationAnalyzer(
        entries,
        folder.directories,
        temporary.libraryRoots,
      );
      final plan = analyzer.compile(OrganizationMode.metadata).single;
      final changes = [plan.originalMetadata!];
      expect(changes.single.destination, '/other/夜航/metadata.json');
      await temporary.preview(changes);
      expect(temporary.previewBooks.single.images.length, 2);
      expect(detached.writes, isEmpty);
      expect(RemoteLibraryEngines.find(folder.sourceKey), isNull);
      if (overlap) {
        appdata.settings[remoteLibrariesSetting] = [
          _library.copyWith(directories: ['/other/']).toJson(),
        ];
        await expectLater(
          temporary.execute(changes, onProgress: (_) {}),
          throwsStateError,
        );
        expect(detached.writes, isEmpty);
      } else {
        await temporary.execute(changes, onProgress: (_) {});
        expect(detached.writes, ['/other/夜航/metadata.json']);
        expect(storage.libraries, isEmpty);
      }
      expect(detached.listed.toSet(), {'/other/夜航/'});
    });
  }

  test('模拟时拒绝整理后无法再次完整扫描的目标深度', () async {
    store.add('/library/Book.cbz');
    final file = (await scan()).single;
    final target =
        '/library/${List.filled(organizationMaxDepth, 'sub').join('/')}/Book.cbz';
    await expectLater(
      session.preview([
        OrganizationChange(groupId: 'book', source: file, destination: target),
      ]),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('Too many'),
        ),
      ),
    );
    expect(store.writes, isEmpty);
  });

  test('待写入的书库元数据也会阻止同一目标的新建操作', () async {
    store.add('/library/Book.cbz');
    final analyzer = await analyze();
    analyzer.works.single.title = '更正书名';
    final changes = [
      analyzer.compile(OrganizationMode.metadata).single.originalMetadata!,
    ];
    await session.preview(changes);
    expect(session.previewBooks.single.title, '更正书名');
    expect(session.previewBeforeBooks.single.title, isNot('更正书名'));
    final id = session.previewBeforeBooks.single.id;
    appdata.implicitData['webdavMetadataPending:${_library.id}'] = {
      id: {
        'comicId': id,
        'libraryId': _library.id,
        'metadata': {'title': '原有书名', 'author': '', 'tags': <String>[]},
      },
    };
    expect(engine.metadataPendingStatuses.single.comicId, id);
    await expectLater(
      session.execute(changes, onProgress: (_) {}),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('pending'),
        ),
      ),
    );
    expect(store.writes, isEmpty);
  });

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
