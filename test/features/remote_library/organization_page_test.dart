import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/ai/ai.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart'
    show ComicMetaData;
import 'package:venera_plus/features/remote_library/organization/organization_log.dart'
    show OrganizationLog;
import 'package:venera_plus/features/remote_library/organization/organization_plan.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/modern_theme.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import '../../widget_test_io.dart';

const _library = RemoteLibrary(
  id: 'plan',
  sourceKey: 'test-plan',
  name: 'Books',
  accountId: 'widget-drive',
  directories: ['/books/'],
  autoRefresh: false,
);
const _account = StorageAccount(
  id: 'widget-drive',
  backend: StorageBackend.webdav,
  driver: 'webdav',
  name: 'Cloud',
  authorization: {'url': 'https://example.invalid/'},
  status: StorageAuthorizationStatus.valid,
);

class _Store extends WebDavFileStore {
  _Store() : super(_account);

  final entries = <RemoteEntry>[];
  final reads = <String>[];
  final writes = <String>[];
  final metadata = <String, String>{};
  Completer<void>? listing;
  bool writable = true;

  void add(String path, {int size = 512}) {
    entries.add(
      RemoteEntry(
        name: path.split('/').where((part) => part.isNotEmpty).last,
        path: path,
        isDirectory: path.endsWith('/'),
        eTag: '"v1"',
        size: size,
      ),
    );
  }

  @override
  Future<List<RemoteEntry>> list(
    String directory, {
    bool refresh = false,
  }) async {
    reads.add(directory);
    await listing?.future;
    return [
      for (final file in entries)
        if (file.path == '$directory${file.name}${file.isDirectory ? '/' : ''}')
          file,
    ];
  }

  @override
  Future<OrganizationCapabilities> organizationCapabilities() async =>
      (create: writable, move: writable);

  @override
  Future<void> createOrganizationText(String path, String content) async {
    writes.add(path);
    metadata[path] = content;
    add(path, size: utf8.encode(content).length);
  }

  @override
  Future<RemoteTextFile> readText(String path) async =>
      RemoteTextFile(content: metadata[path]!);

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
    writes.add(destination);
    entries.remove(source);
    add(destination);
  }
}

// 设置、历史与写入日志均走真实的临时文件。等待目标控件出现，避免卡在循环进度动画上。
Future<void> _ready(WidgetTester tester, Finder expected) async {
  final timer = Stopwatch()..start();
  do {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  } while ((expected.evaluate().isEmpty ||
          find.byType(LinearProgressIndicator).evaluate().isNotEmpty) &&
      timer.elapsed < const Duration(seconds: 5));
  expect(expected, findsWidgets);
  expect(find.byType(LinearProgressIndicator), findsNothing);
  await tester.pumpAndSettle();
}

Future<void> _open(
  WidgetTester tester, {
  RemoteLibrary library = _library,
  bool modern = false,
  String? directory,
}) async {
  tester.view.physicalSize = const Size(340, 780);
  tester.view.devicePixelRatio = 1;
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await runWidgetIo(tester, RemoteLibraryEngines.cancelAll);
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  await tester.pumpWidget(
    MaterialApp(
      theme: modern ? const ModernTheme().apply(ThemeData()) : null,
      home: RemoteOrganizationPage(
        library: library,
        initialDirectory: directory,
      ),
    ),
  );
  await _ready(tester, find.text('Organize'));
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _metadataOnly(WidgetTester tester) async {
  await _tap(tester, find.text('Advanced'));
  await _tap(tester, find.text('Standardize file names'));
  await _tap(tester, find.text('Group by title'));
  await _tap(tester, find.text('Add missing metadata'));
}

void main() {
  late Directory root;
  late _Store store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('venera-organizer-page-');
    App.dataPath = App.cachePath = root.path;
    await RemoteLibrarySource.resetCacheForTesting();
    appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
    appdata.settings[remoteLibrariesSetting] = [_library.toJson()];
    store = _Store();
    RemoteStorageAccounts.instance.debugWebDavStoreFactory = (_) => store;
    RemoteLibrarySource.archiveSchedulerFactory = () =>
        RemoteReadScheduler(minInterval: Duration.zero);
    RemoteLibraryEngines.replace(
      RemoteLibraryEngine(library: _library, store: store),
    );
  });

  tearDown(() async {
    RemoteStorageAccounts.instance.debugWebDavStoreFactory = null;
    RemoteLibrarySource.configureMetadataScraper(null);
    await RemoteLibrarySource.resetCacheForTesting();
    RemoteLibrarySource.archiveSchedulerFactory = null;
    await root.delete(recursive: true);
  });

  void connectBangumi(RemoteLibraryMetadataScraper scraper) {
    final token = appdata.settings['bangumiAccessToken'];
    final username = appdata.settings['bangumiUsername'];
    appdata.settings['bangumiAccessToken'] = 'test-token';
    appdata.settings['bangumiUsername'] = 'test-user';
    addTearDown(() {
      appdata.settings['bangumiAccessToken'] = token;
      appdata.settings['bangumiUsername'] = username;
    });
    RemoteLibrarySource.configureMetadataScraper(
      scraper,
      isEnabled: () => false,
    );
  }

  testWidgets('点整理自动归档并匹配 Bangumi，确认一次后按清单写入', (tester) async {
    final folder = OrganizationFolder(
      accountId: _account.id,
      name: _account.name,
      directory: '/.TEMP/',
    );
    store
      ..add('/.TEMP/下载甲/')
      ..add('/.TEMP/下载甲/Night_01.pdf')
      ..add('/.TEMP/下载乙/')
      ..add('/.TEMP/下载乙/[Night]卷02.kepub.epub');
    final prompts = <String>[];
    final lookups = <String>[];
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final input = jsonDecode(await utf8.decoder.bind(request).join());
        final prompt = input['messages'][1]['content'] as String;
        prompts.add(prompt);
        final records = jsonDecode(prompt) as List;
        request.response.write(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': jsonEncode([
                    for (final row in records)
                      {
                        'id': row['id'],
                        'title': 'Night',
                        'author': '',
                        'review': false,
                        'serial':
                            (row['names'] as List).first.toString().endsWith(
                              '.pdf',
                            )
                            ? '01'
                            : '02',
                        'unit': '卷',
                        'edition': '',
                      },
                  ]),
                },
              },
            ],
          }),
        );
        await request.response.close();
      });
      await AiService.instance.save(
        AiProfile(
          name: 'My AI',
          address: 'http://127.0.0.1:${server.port}',
          apiKey: null,
          model: 'test-model',
        ),
        selectForOrganization: true,
      );
    });
    connectBangumi((input) async {
      lookups.add(input.title);
      return const ComicMetaData(
        title: 'Night',
        author: 'Ada',
        tags: ['Travel'],
        description: 'Through the night',
        bangumiSubjectId: 321,
      );
    });
    await _open(tester, library: folder, modern: true);
    expect(find.text('Advanced'), findsOneWidget);
    expect(find.text('Choose names before sending'), findsNothing);
    expect(find.textContaining('Charges may apply'), findsOneWidget);
    expect(find.textContaining('Bangumi will look up'), findsOneWidget);
    expect(prompts, isEmpty);
    expect(lookups, isEmpty);
    await tester.tap(find.text('Organize'));
    await _ready(tester, find.text('Review changes'));
    expect(prompts, hasLength(1));
    expect(prompts.single, isNot(contains('/.TEMP/')));
    expect(lookups, ['Night']);
    expect(find.textContaining('Bangumi metadata for 1 works'), findsOneWidget);
    expect(store.writes, isEmpty);
    expect(find.text('Confirm 3 changes').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Confirm 3 changes'));
    await _ready(tester, find.text('Organize'));
    expect(
      store.writes,
      containsAll([
        '/.TEMP/Night/PDF/第01卷.pdf',
        '/.TEMP/Night/EPUB/第02卷.kepub.epub',
        '/.TEMP/Night/metadata.json',
      ]),
    );
    final saved = jsonDecode(store.metadata.values.single);
    expect(saved['bangumiSubjectId'], 321);
    expect(saved['author'], 'Ada');
    expect(saved['tags'], ['Travel']);
    expect(saved['description'], 'Through the night');
    expect(tester.takeException(), isNull);
  });

  testWidgets('高级可单独核对 Bangumi 查询，取消或匹配失败均不建占位资料', (tester) async {
    store.add('/books/Night.cbz');
    var calls = 0;
    connectBangumi((input) async {
      calls++;
      throw const SocketException('offline');
    });
    await _open(tester);
    await _tap(tester, find.text('Advanced'));
    await _tap(tester, find.text('Choose works before lookup'));
    await _tap(tester, find.text('Organize'));
    expect(find.text('Review Bangumi lookup'), findsOneWidget);
    expect(calls, 0);
    await _tap(tester, find.text('Cancel'));
    expect(find.text('Organize'), findsOneWidget);
    expect(store.writes, isEmpty);
    await _tap(tester, find.text('Organize'));
    await _tap(tester, find.text('Look up 1 works'));
    expect(calls, 1);
    expect(find.text('Review changes'), findsOneWidget);
    expect(
      find.textContaining('Bangumi lookup failed · 1 works'),
      findsOneWidget,
    );
    expect(find.text('Confirm 1 changes'), findsOneWidget);
    expect(find.textContaining('metadata.json'), findsNothing);
    await _tap(tester, find.text('Adjust plan'));
    expect(find.textContaining('Bangumi lookup failed'), findsOneWidget);
    expect(store.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('仅补元数据时未匹配可重试，匹配成功后允许核对和确认', (tester) async {
    store.add('/books/Night.cbz');
    var calls = 0;
    connectBangumi((input) async {
      if (++calls == 1) return null;
      return const ComicMetaData(
        title: 'Night',
        author: 'Ada',
        tags: ['Travel'],
        bangumiSubjectId: 321,
      );
    });
    await _open(tester);
    await _tap(tester, find.text('Advanced'));
    await _tap(tester, find.text('Standardize file names'));
    await _tap(tester, find.text('Group by title'));
    await _tap(tester, find.text('Organize'));
    expect(find.textContaining('Expand a work to retry.'), findsOneWidget);
    expect(find.text('Preview 0 changes'), findsOneWidget);
    expect(store.writes, isEmpty);
    await _tap(tester, find.text('Night'));
    await _tap(tester, find.text('Match with Bangumi'));
    expect(find.text('Bangumi matched (1)'), findsOneWidget);
    expect(find.text('Preview only'), findsNothing);
    await _tap(tester, find.text('Select safe matches'));
    await _tap(tester, find.text('Preview 1 changes'));
    expect(find.text('Confirm 1 changes'), findsOneWidget);
    expect(store.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('现代整理分组限宽，切换整理内容后可以进入并选择库内子目录', (tester) async {
    store.add('/books/sub/');
    await _open(tester, modern: true);
    tester.view.physicalSize = const Size(1600, 1000);
    await tester.pumpAndSettle();
    Finder panel(String label) =>
        find.ancestor(of: find.text(label), matching: find.byType(Card));
    final options = tester.getRect(panel('Books'));
    expect(options.width, lessThanOrEqualTo(900));
    expect(options.center.dx, closeTo(800, 1));
    expect(find.text('Standardize file names'), findsNothing);
    expect(find.text('AI services'), findsNothing);
    await _tap(tester, find.text('Advanced'));
    expect(
      tester.getRect(panel('Advanced')),
      tester.getRect(panel('Standardize file names')),
    );
    expect(
      tester.getRect(panel('AI services')).top,
      greaterThanOrEqualTo(options.bottom),
    );
    await _tap(tester, find.text('Standardize file names'));
    expect(find.text('Volume naming'), findsNothing);
    await _tap(tester, find.text('Standardize file names'));
    expect(find.text('Volume naming'), findsOneWidget);
    await _tap(tester, find.text('Books'));
    final root = tester.getRect(panel('Entire library'));
    expect(root.width, lessThanOrEqualTo(760));
    expect(root.center.dx, closeTo(800, 1));
    await _tap(tester, find.text('/books/'));
    expect(
      tester.getRect(panel('Parent directory')),
      tester.getRect(panel('/books/')),
    );
    await _tap(tester, find.text('sub'));
    await _tap(tester, find.text('Select'));
    expect(find.text('/books/sub/'), findsOneWidget);
    expect(find.text('Volume naming'), findsOneWidget);
    expect(store.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('仅按作品归类保留原名，预览说明撤销条件，返回不写入', (tester) async {
    store
      ..add('/books/夜航 第1卷.cbz')
      ..add('/books/夜航 第2卷.cbz');
    await _open(tester, modern: true);
    await _tap(tester, find.text('Advanced'));
    await _tap(tester, find.text('Group by title'));
    expect(find.text('Group editions in one work folder'), findsNothing);
    await _tap(tester, find.text('Standardize file names'));
    expect(find.text('Volume naming'), findsNothing);
    expect(find.text('Choose at least one action to scan.'), findsOneWidget);
    await tester.tap(find.text('Organize'));
    await tester.pumpAndSettle();
    expect(store.reads, isEmpty);
    await _tap(tester, find.text('Group by title'));
    await _tap(tester, find.text('Organize'));
    expect(find.text('Review changes'), findsOneWidget);
    expect(find.text('Confirm 2 changes'), findsOneWidget);
    expect(
      find.textContaining('Undo requires matching file versions'),
      findsOneWidget,
    );
    expect(find.textContaining('/books/夜航/夜航 第1卷.cbz'), findsOneWidget);
    expect(find.textContaining('metadata.json'), findsNothing);
    await _tap(tester, find.text('Adjust plan'));
    expect(find.text('Preview 2 changes'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Discard the current plan?'), findsOneWidget);
    await _tap(tester, find.text('Discard'));
    expect(find.text('Organize'), findsOneWidget);
    await _tap(tester, find.text('Advanced'));
    expect(find.text('Volume naming'), findsNothing);
    expect(store.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('只取消新建元数据后，批选安全项仍保留纯移动方案', (tester) async {
    store.add('/books/Title.cbz');
    await _open(tester);
    await _tap(tester, find.text('Advanced'));
    await _tap(tester, find.text('Add missing metadata'));
    expect(
      find.textContaining('prevents undo for this entire batch'),
      findsOneWidget,
    );
    await _tap(tester, find.text('Organize'));
    await _tap(tester, find.text('Adjust plan'));
    expect(find.text('Preview 2 changes'), findsOneWidget);
    await _tap(tester, find.text('Title'));
    await _tap(tester, find.text('Create metadata'));
    expect(find.text('Preview 1 changes'), findsOneWidget);
    final primary = find
        .descendant(
          of: find.widgetWithText(ExpansionTile, 'Title'),
          matching: find.byType(Checkbox),
        )
        .first;
    expect(tester.widget<Checkbox>(primary).value, isNull);
    await _tap(tester, find.text('Select safe matches'));
    expect(find.text('Preview 1 changes'), findsOneWidget);
    await _tap(tester, find.text('Preview 1 changes'));
    expect(
      find.textContaining('Undo requires matching file versions'),
      findsOneWidget,
    );
    expect(find.textContaining('metadata.json'), findsNothing);
    expect(store.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('范围选择回显当前目录，取消扫描后没有预览和写入', (tester) async {
    store
      ..add('/books/sub/')
      ..add('/books/sub/Alpha.cbz')
      ..add('/books/Other.cbz');
    await _open(tester, directory: '/books/sub/');
    await _tap(tester, find.text('Books'));
    expect(find.text('/books/sub/'), findsOneWidget);
    await _tap(tester, find.text('Select'));
    store.reads.clear();
    final pending = store.listing = Completer<void>();
    await tester.tap(find.text('Organize'));
    await tester.pump();
    expect(find.text('Scanning folders…'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    pending.complete();
    store.listing = null;
    await tester.pumpAndSettle();
    expect(find.text('Organize'), findsOneWidget);
    expect(find.text('Preview 1 changes'), findsNothing);
    expect(store.reads, ['/books/sub/']);
    expect(store.writes, isEmpty);
  });

  testWidgets('复核名称时只选择搜索结果，返回本地分析不发送请求', (tester) async {
    store
      ..add('/books/[scan]Alpha.cbz')
      ..add('/books/[scan]Beta.cbz')
      ..add('/books/Plain.cbz');
    await tester.runAsync(
      () => AiService.instance.save(
        AiProfile(
          name: 'Test AI',
          address: 'https://example.invalid',
          apiKey: null,
          model: 'model',
        ),
        selectForOrganization: true,
      ),
    );
    await _open(tester, modern: true);
    await _tap(tester, find.text('Advanced'));
    await _tap(
      tester,
      find.widgetWithText(SwitchListTile, 'Smart AI organization'),
    );
    await _tap(tester, find.text('Choose names before sending'));
    await _tap(tester, find.text('Organize'));
    expect(find.text('Review names for AI'), findsOneWidget);
    expect(find.text('2 works · about 1 AI requests'), findsOneWidget);
    expect(find.textContaining('Plain.cbz'), findsNothing);
    await tester.enterText(find.byType(TextField), 'Alpha');
    await tester.pumpAndSettle();
    expect(
      find.text('1 selected works are hidden and will also be sent.'),
      findsOneWidget,
    );
    await _tap(tester, find.text('Select only matches'));
    expect(find.text('1 works · about 1 AI requests'), findsOneWidget);
    expect(find.textContaining('will also be sent'), findsNothing);
    await _tap(tester, find.text('Use local rules'));
    await _tap(tester, find.text('Adjust plan'));
    expect(find.text('3 works'), findsOneWidget);
    expect(find.text('Needs review (2)'), findsOneWidget);
    expect(find.text('Preview 1 changes'), findsOneWidget);
    expect(store.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有疑难名称时允许手动选择清晰的书名，不自动扩大发送范围', (tester) async {
    store.add('/books/Plain.cbz');
    await tester.runAsync(
      () => AiService.instance.save(
        AiProfile(
          name: 'Test AI',
          address: 'https://example.invalid',
          apiKey: null,
          model: 'model',
        ),
        selectForOrganization: true,
      ),
    );
    await _open(tester);
    await _tap(tester, find.text('Advanced'));
    await _tap(
      tester,
      find.widgetWithText(SwitchListTile, 'Smart AI organization'),
    );
    await _tap(tester, find.text('Choose names before sending'));
    await _tap(tester, find.text('Organize'));
    expect(find.text('Review names for AI'), findsOneWidget);
    expect(find.textContaining('No uncertain titles found.'), findsOneWidget);
    expect(find.text('0 works · about 0 AI requests'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Plain.cbz'),
      180,
      scrollable: find
          .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await _tap(tester, find.text('Plain.cbz'));
    expect(find.text('1 works · about 1 AI requests'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Organize'), findsOneWidget);
    expect(store.writes, isEmpty);
  });

  testWidgets('临时开启 AI 只发送授权名称，标出识别差异并保留人工选择', (tester) async {
    store
      ..add('/books/[Ada]Night.cbz')
      ..add('/books/Plain.cbz');
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final prompts = <String>[];
    await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final input = jsonDecode(await utf8.decoder.bind(request).join());
        final prompt = input['messages'][1]['content'] as String;
        prompts.add(prompt);
        final records = jsonDecode(prompt) as List;
        request.response.write(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': jsonEncode([
                    for (final row in records)
                      {
                        'id': row['id'],
                        'title': 'Night',
                        'author': 'Ada',
                        'serial': '',
                        'review': false,
                      },
                  ]),
                },
              },
            ],
          }),
        );
        await request.response.close();
      });
      await AiService.instance.save(
        AiProfile(
          name: 'My AI',
          address: 'http://127.0.0.1:${server.port}',
          apiKey: null,
          model: 'test-model',
        ),
      );
    });
    await _open(tester, modern: true);
    await _tap(tester, find.text('Advanced'));
    expect(find.text('Local rules · No AI requests'), findsOneWidget);
    await _tap(tester, find.text('AI identification'));
    expect(find.text('My AI'), findsOneWidget);
    expect(find.textContaining('test-model'), findsWidgets);
    await _tap(
      tester,
      find.widgetWithText(SwitchListTile, 'Smart AI organization'),
    );
    await _tap(tester, find.text('Choose names before sending'));
    await _tap(tester, find.text('Organize'));
    expect(find.text('Review names for AI'), findsOneWidget);
    expect(prompts, isEmpty);
    expect(find.text('1 works · about 1 AI requests'), findsOneWidget);
    await tester.tap(find.text('Send and analyze'));
    await _ready(tester, find.text('Review changes'));
    await _tap(tester, find.text('Adjust plan'));
    expect(find.text('AI identification (1)'), findsOneWidget);
    expect(prompts, hasLength(1));
    expect(prompts.single, contains('[Ada]Night.cbz'));
    expect(prompts.single, isNot(contains('Plain.cbz')));
    expect(prompts.single, isNot(contains('/books/')));
    expect(
      await tester.runAsync(() => AiService.instance.activeProfile()),
      isNull,
    );
    expect(find.text('Local only 1 · AI-assisted 1'), findsOneWidget);
    expect(find.text('Preview 1 changes'), findsOneWidget);
    await _tap(tester, find.text('AI identification (1)'));
    expect(find.textContaining('1 selected works are hidden'), findsOneWidget);
    await _tap(tester, find.text('Deselect all'));
    expect(find.text('Preview 0 changes'), findsOneWidget);
    await _tap(tester, find.text('Night'));
    expect(
      find.textContaining('Original file · [Ada]Night.cbz'),
      findsOneWidget,
    );
    expect(find.textContaining('Local result · [Ada]Night'), findsOneWidget);
    expect(
      find.textContaining('AI suggestion · Night · Author Ada'),
      findsOneWidget,
    );
    expect(find.textContaining('→ /books/Night/Night.cbz'), findsWidgets);
    final selected = find
        .descendant(
          of: find.widgetWithText(ExpansionTile, 'Night'),
          matching: find.byType(Checkbox),
        )
        .first;
    expect(tester.widget<Checkbox>(selected).value, isFalse);
    await _tap(tester, selected);
    expect(find.text('Preview 1 changes'), findsOneWidget);
    expect(store.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('搜索仅影响可见项，隐藏选择有提示，模拟和取消确认不会写网盘', (tester) async {
    store
      ..add('/books/Alpha.cbz')
      ..add('/books/Beta.zip')
      ..add('/books/[raw]Other.pdf');
    await _open(tester);
    await _metadataOnly(tester);
    await _tap(tester, find.text('Organize'));
    await _tap(tester, find.text('Adjust plan'));
    expect(find.text('Preview 2 changes'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'alpha');
    await tester.pumpAndSettle();
    expect(find.text('Selected (1)'), findsOneWidget);
    expect(
      find.text('1 selected works are hidden and included in the preview.'),
      findsOneWidget,
    );
    await _tap(tester, find.text('Deselect matches'));
    expect(find.text('Preview 1 changes'), findsOneWidget);
    await _tap(tester, find.text('Select safe matches'));
    expect(find.text('Preview 2 changes'), findsOneWidget);
    await _tap(tester, find.text('Deselect matches'));
    await _tap(tester, find.text('Preview 1 changes'));
    expect(find.text('Review changes'), findsOneWidget);
    expect(
      find.textContaining('prevents undo for this entire batch'),
      findsOneWidget,
    );
    tester.view.physicalSize = const Size(320, 520);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('/books/Beta.zip.metadata.json'),
      findsOneWidget,
    );
    await _tap(tester, find.text('After'));
    expect(find.text('Alpha'), findsWidgets);
    expect(find.text('Confirm 1 changes'), findsOneWidget);
    expect(
      find.textContaining('prevents undo for this entire batch'),
      findsOneWidget,
    );
    expect(store.writes, isEmpty);
    await _tap(tester, find.text('Adjust plan'));
    expect(find.text('Preview 1 changes'), findsOneWidget);
    expect(find.text('alpha'), findsOneWidget);
    expect(store.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('仅支持预览的存储没有写入入口', (tester) async {
    store
      ..add('/books/Title.cbz')
      ..writable = false;
    await _open(tester);
    await _tap(tester, find.text('Organize'));
    expect(find.text('Preview only'), findsOneWidget);
    expect(find.textContaining('No changes will be written'), findsOneWidget);
    expect(find.text('Confirm 1 changes'), findsNothing);
    expect(store.writes, isEmpty);
  });

  testWidgets('独立目录的普通文档默认不选，人工勾选且最终确认后才写元数据', (tester) async {
    store.add('/outside/Title.pdf');
    final folder = OrganizationFolder(
      accountId: _account.id,
      name: _account.name,
      directory: '/outside/',
    );
    await _open(tester, library: folder);
    await _metadataOnly(tester);
    await _tap(tester, find.text('Organize'));
    expect(find.text('Needs review (1)'), findsOneWidget);
    expect(find.text('Preview 0 changes'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Title'),
      220,
      scrollable: find
          .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
    await _tap(
      tester,
      find.descendant(
        of: find.widgetWithText(ExpansionTile, 'Title'),
        matching: find.byType(Checkbox),
      ),
    );
    await _tap(tester, find.text('Preview 1 changes'));
    expect(store.writes, isEmpty);
    await tester.tap(find.text('Confirm 1 changes'));
    await _ready(tester, find.text('Organize'));
    expect(store.writes, ['/outside/Title.pdf.metadata.json']);
    expect(store.reads.toSet(), {'/outside/'});
    expect(find.textContaining('Verified 1 file changes'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('撤销移动也需预览确认，撤销后旧方案不能继续执行', (tester) async {
    final folder = OrganizationFolder(
      accountId: _account.id,
      name: _account.name,
      directory: '/outside/',
    );
    const from = RemoteEntry(
      name: 'Before.cbz',
      path: '/outside/Before.cbz',
      isDirectory: false,
    );
    store.add('/outside/After.cbz');
    await tester.runAsync(() async {
      final log = OrganizationLog(folder);
      await log.begin(folder.directories, [
        OrganizationChange(
          groupId: 'one',
          source: from,
          destination: store.entries.single.path,
        ),
      ], account: _account);
      await log.completed(store.entries.single.path);
      await log.finish(store.entries);
    });
    await _open(tester, library: folder);
    await _tap(tester, find.text('Organize'));
    await tester.tap(find.byTooltip('Organization history'));
    await _ready(tester, find.textContaining('Verified · 1/1'));
    await tester.tap(find.textContaining('Verified · 1/1'));
    await _ready(tester, find.text('Undo file moves'));
    await _tap(tester, find.text('Undo file moves'));
    expect(find.text('Undo file moves?'), findsOneWidget);
    await _tap(tester, find.text('Cancel'));
    expect(store.writes, isEmpty);
    await _tap(tester, find.text('Undo file moves'));
    await tester.tap(find.text('Undo'));
    await _ready(tester, find.textContaining('Undone · 1/1'));
    expect(store.writes, [from.path]);
    expect(find.text('Undo file moves'), findsNothing);
    await tester.binding.handlePopRoute();
    await _ready(tester, find.textContaining('Undo verified · 1/1'));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Organize'), findsOneWidget);
    expect(find.text('Preview 0 changes'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('查看截断的整理记录仍能核对已建目录和来源，返回后保留方案', (tester) async {
    store.add('/books/Alpha.cbz');
    await tester.runAsync(() async {
      final log = OrganizationLog(_library);
      await log.begin(_library.directories, [
        OrganizationChange(
          groupId: 'alpha',
          source: store.entries.single,
          destination: '/books/New/Alpha.cbz',
        ),
      ], account: _account);
      await log.createdDirectory('/books/New/');
      final file =
          await Directory(
                '${root.path}/organization',
              ).list(recursive: true).where((e) => e is File).single
              as File;
      await file.writeAsBytes([
        ...utf8.encode('{"completed":"'),
        0xe6,
      ], mode: FileMode.append);
    });
    await _open(tester);
    await _tap(tester, find.text('Organize'));
    await _tap(tester, find.text('Adjust plan'));
    await tester.tap(find.byTooltip('Organization history'));
    await _ready(tester, find.textContaining('Incomplete log.'));
    await tester.tap(find.textContaining('Incomplete log.'));
    await _ready(tester, find.text('Search paths'));
    expect(find.textContaining('Created folder'), findsOneWidget);
    expect(
      find.textContaining('Original path: /books/Alpha.cbz'),
      findsOneWidget,
    );
    expect(find.text('Undo file moves'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Preview 1 changes'), findsOneWidget);
    expect(store.writes, isEmpty);
  });
}
