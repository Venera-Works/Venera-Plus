import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/discovery/explore_page.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/settings/settings.dart';
import 'package:venera_plus/features/storage/storage.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import '../../widget_test_io.dart';
import '../storage/storage_accounts_page_test.dart'
    show authorizeGoogleDriveForTest;

class _SettingsSource extends Fake implements ComicSource {
  _SettingsSource({
    required this.name,
    required this.key,
    required this.filePath,
  });

  @override
  final String name;
  @override
  final String key;
  @override
  final String filePath;
  @override
  String get version => '1.2.3';
}

class _LibraryPickerRpc implements OpenListRpcClient {
  final mounted = <String, Map<String, dynamic>>{};

  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    if (method == 'saveAccount') {
      mounted[request['id'] as String] = Map.of(request);
    } else if (method == 'accounts') {
      return {
        'data': {'accounts': mounted.values.toList()},
      };
    } else if (method == 'deleteAccount') {
      mounted.remove(request['id']);
    }
    if (method == 'list') {
      final path = request['path'];
      final entries = switch (path) {
        '/Sync/' => const [
          {
            'name': '1-11-remote.venera',
            'path': '/Sync/1-11-remote.venera',
            'isDirectory': false,
          },
        ],
        '/' => const [
          {'name': 'A', 'path': '/A/', 'isDirectory': true},
          {'name': 'B', 'path': '/B/', 'isDirectory': true},
        ],
        '/B/' => const [
          {'name': 'C', 'path': '/B/C/', 'isDirectory': true},
        ],
        _ => const [],
      };
      return {
        'data': {'entries': entries},
      };
    }
    return const {'data': {}};
  }
}

void _setupTestView(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(() async {
    try {
      // Run before binding.postTest, including when a widget assertion fails.
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    }
  });
}

void main() {
  late Directory fallbackRoot;
  Directory? testRoot;
  late String originalDataPath;
  late String originalCachePath;
  late Map<String, dynamic> settingsSnapshot;
  late Map<String, dynamic> implicitDataSnapshot;

  setUpAll(() async {
    fallbackRoot = await Directory.systemTemp.createTemp(
      'venera-settings-fallback-',
    );
    // App's paths are late at process startup, so establish suite-owned
    // fallbacks rather than pretending an uninitialized value can be restored.
    // Accessing App also initializes appdata's write queue in this real zone.
    App.dataPath = fallbackRoot.path;
    App.cachePath = fallbackRoot.path;
    // Keep the manager's mutation queue out of an earlier widget test's fake
    // async zone, which cannot be pumped by later tests.
    ComicSourceManager();
  });

  tearDownAll(() async {
    await fallbackRoot.delete(recursive: true);
  });

  setUp(() async {
    DataSync.resetForTesting();
    DataSync.debugDisableWindowCloseHandler = true;
    originalDataPath = App.dataPath;
    originalCachePath = App.cachePath;
    settingsSnapshot =
        jsonDecode(jsonEncode(appdata.toJson()['settings']))
            as Map<String, dynamic>;
    implicitDataSnapshot = Map<String, dynamic>.from(appdata.implicitData);
    final root = await Directory.systemTemp.createTemp('venera-settings-');
    testRoot = root;
    App.cachePath = (await Directory('${root.path}/cache').create()).path;
    App.dataPath = (await Directory('${root.path}/data').create()).path;
    // Match app startup: finish migration writes in the real async zone before
    // opening settings in a widget test's fake async zone.
    await RemoteStorageAccounts.instance.migrateLegacyWebDavLocations();
  });

  tearDown(() async {
    DataSync.resetForTesting();
    try {
      try {
        await RemoteLibrarySource.resetCacheForTesting();
      } finally {
        await CacheManager.resetForTesting();
      }
    } finally {
      appdata.settings.replaceAll(settingsSnapshot);
      appdata.implicitData = implicitDataSnapshot;
      App.dataPath = originalDataPath;
      App.cachePath = originalCachePath;
    }
    // These routes do not save on disposal. There are no queued writes or cache
    // scans to drain; a cleanup-only save would introduce unnecessary file I/O.
    final root = testRoot;
    testRoot = null;
    if (root != null && await root.exists()) {
      await root.delete(recursive: true);
    }
  });

  for (final width in [420.0, 1000.0]) {
    testWidgets('设置搜索按别名定位屏幕外选项并短暂高亮，不改变开关（宽度 $width）', (tester) async {
      _setupTestView(tester, Size(width, 490));
      appdata.settings['directOpenComic'] = false;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          home: const SettingsPage(),
        ),
      );
      final search = find.byType(TextField);
      await tester.enterText(search, 'missing-setting-123456');
      await tester.pump();
      expect(find.text('No matching settings'), findsOneWidget);
      await tester.enterText(search, '直接阅读');
      await tester.pump();
      final target = find.text('Tap comics to read directly');
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(target.hitTestable(), findsOneWidget);
      final highlight = find.ancestor(
        of: target,
        matching: find.byWidgetPredicate(
          (w) =>
              w is DecoratedBox &&
              w.position == DecorationPosition.foreground &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).color != null,
        ),
      );
      expect(highlight, findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(highlight, findsNothing);
      expect(appdata.settings['directOpenComic'], isFalse);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('搜索自动同步只打开一次同步设置，返回后保持手动模式', (tester) async {
    _setupTestView(tester, const Size(990, 700));
    appdata.implicitData['webdavSyncMode'] = 'manual';
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: const SettingsPage(),
      ),
    );
    await tester.enterText(find.byType(TextField), '自动同步');
    await tester.pump();
    await tester.tap(find.text('Sync Timing'));
    await tester.pumpAndSettle();
    expect(
      find.byType(DropdownButton<DataSyncMode>).hitTestable(),
      findsOneWidget,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(DropdownButton<DataSyncMode>), findsNothing);
    expect(find.byKey(const Key('data-sync-entry')), findsOneWidget);
    expect(DataSync.mode, DataSyncMode.manual);
  });

  testWidgets('首次开启自动同步时展示目标和方向，取消后保持手动模式', (tester) async {
    _setupTestView(tester, const Size(700, 1200));
    final storage = RemoteStorageAccounts.instance;
    storage.configureOpenList(_LibraryPickerRpc());
    appdata.implicitData['webdavSyncMode'] = 'manual';
    appdata.settings[remoteStorageAccountsSetting] = [
      const StorageAccount(
        id: 'cloud',
        backend: StorageBackend.openlist,
        driver: 'GoogleDrive',
        name: 'Personal Drive',
        authorization: {'refresh_token': 'sync'},
      ).toJson(),
    ];
    final location = const RemoteLocation(
      accountId: 'cloud',
      directory: '/Sync/',
    ).toJson();
    appdata.settings['syncRemoteLocation'] = location;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: const SettingsPage(initialDestination: SettingsDestination.sync),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('data-sync-entry')));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButton<DataSyncMode>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Scheduled').hitTestable().last);
    await tester.pumpAndSettle();
    final save = find.byKey(const Key('data-sync-save'));
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Cloud snapshot found'), findsOneWidget);
    expect(
      find.textContaining('Personal Drive · /Sync/').hitTestable(),
      findsOneWidget,
    );
    expect(find.text('Download').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Upload').hitTestable());
    // 方向确认期间保存按钮仍在播放加载动画。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Upload to Cloud'), findsOneWidget);
    await tester.tap(find.text('Cancel').hitTestable());
    await tester.pumpAndSettle();
    expect(DataSync.mode, DataSyncMode.manual);
    expect(appdata.settings['syncRemoteLocation'], location);
    expect(save, findsOneWidget);
  });

  testWidgets(
    'narrow layout initial destination opens detail and back returns to settings list',
    (tester) async {
      _setupTestView(tester, const Size(700, 1400));

      await tester.pumpWidget(
        const MaterialApp(
          home: SettingsPage(initialDestination: SettingsDestination.sync),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(SyncSettings), findsOneWidget);

      final bangumiEntry = find.byKey(const Key('bangumi-settings-entry'));
      expect(bangumiEntry, findsOneWidget);
      expect(find.byKey(const Key('data-sync-entry')), findsOneWidget);
      await tester.ensureVisible(bangumiEntry);
      await tester.tap(
        find.descendant(of: bangumiEntry, matching: find.text('Set')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(BangumiSettingsPage), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();

      expect(find.byType(SyncSettings), findsNothing);
      expect(find.text('Sync'), findsOneWidget);
      expect(find.byType(SettingsPage), findsOneWidget);
    },
  );

  testWidgets(
    'inactive root settings releases system back to the outer route',
    (tester) async {
      _setupTestView(tester, const Size(1000, 800));
      var settingsActive = true;
      StateSetter? updateSettings;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () {
                  Navigator.of(context).push<void>(
                    MaterialPageRoute<void>(
                      builder: (_) => StatefulBuilder(
                        builder: (context, setState) {
                          updateSettings = setState;
                          return SettingsPage(
                            isRoot: true,
                            isActive: settingsActive,
                          );
                        },
                      ),
                    ),
                  );
                },
                child: const Text('Open Settings'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sources'));
      await tester.pumpAndSettle();
      expect(find.byType(ContentSourcesPage), findsOneWidget);

      updateSettings!(() {
        settingsActive = false;
      });
      await tester.pumpAndSettle();

      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsNothing);
      expect(find.text('Open Settings'), findsOneWidget);
    },
  );

  testWidgets(
    'wide layout handles nested route push, system pop, left back, and destination change',
    (tester) async {
      _setupTestView(tester, const Size(1000, 800));

      await tester.pumpWidget(
        const MaterialApp(home: SettingsPage(isRoot: true)),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AdvancedSettings), findsNothing);

      await tester.tap(find.text('Advanced'));
      await tester.pumpAndSettle();
      expect(find.byType(AdvancedSettings), findsOneWidget);

      await tester.tap(find.text('Logs'));
      await tester.pumpAndSettle();
      expect(find.byType(LogsPage), findsOneWidget);

      final settingsBackFinder = find.byKey(const Key('settings-back-button'));
      await tester.tap(settingsBackFinder);
      await tester.pumpAndSettle();
      expect(find.byType(LogsPage), findsNothing);
      expect(find.byType(AdvancedSettings), findsOneWidget);

      await tester.tap(find.text('Logs'));
      await tester.pumpAndSettle();
      expect(find.byType(LogsPage), findsOneWidget);

      final didPop = await tester.binding.handlePopRoute();
      expect(didPop, isTrue);
      await tester.pumpAndSettle();
      expect(find.byType(LogsPage), findsNothing);
      expect(find.byType(AdvancedSettings), findsOneWidget);

      await tester.tap(find.text('Network'));
      await tester.pumpAndSettle();
      expect(find.byType(AdvancedSettings), findsNothing);
      expect(find.byType(NetworkSettings), findsOneWidget);

      // Tap left Back button: deselects active section
      await tester.tap(settingsBackFinder);
      await tester.pumpAndSettle();
      expect(find.byType(NetworkSettings), findsNothing);
    },
  );
  testWidgets(
    'narrow layout opens cloud libraries in Sources and app data settings in Sync',
    (tester) async {
      _setupTestView(tester, const Size(390, 1000));
      appdata.implicitData['webdavSyncMode'] = 'manual';
      appdata.settings[remoteStorageAccountsSetting] = [
        const StorageAccount(
          id: 'cloud',
          backend: StorageBackend.openlist,
          driver: 'GoogleDrive',
          name: 'Personal Drive',
          authorization: {},
        ).toJson(),
      ];
      appdata.settings['syncRemoteLocation'] = const RemoteLocation(
        accountId: 'cloud',
        directory: '/Sync/',
      ).toJson();
      appdata.settings['backupRemoteLocation'] = const RemoteLocation(
        accountId: 'cloud',
        directory: '/Backups/',
      ).toJson();
      await tester.pumpWidget(
        const MaterialApp(
          home: SettingsPage(initialDestination: SettingsDestination.sync),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Cloud Services'), findsOneWidget);
      expect(find.byKey(const Key('bangumi-settings-entry')), findsOneWidget);
      expect(find.textContaining('Cloud Comic Libraries'), findsNothing);
      expect(find.textContaining('Personal Drive · /Sync/'), findsOneWidget);
      expect(find.textContaining('Personal Drive · /Backups/'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sources'));
      await tester.pumpAndSettle();
      expect(find.byType(ContentSourcesPage), findsOneWidget);
      final cloudLibrariesTab = find.textContaining('Cloud Comic Libraries');
      await tester.ensureVisible(cloudLibrariesTab);
      await tester.pumpAndSettle();
      await tester.tap(cloudLibrariesTab);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TabBarView>(find.byType(TabBarView)).controller!.index,
        1,
      );
      expect(find.text('Add Comic Library'), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(ContentSourcesPage), findsNothing);
      await tester.tap(find.text('Sync'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('data-sync-entry')));
      await tester.pumpAndSettle();
      expect(find.byType(RemoteLocationFields), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(RemoteLocationFields),
          matching: find.text('Personal Drive'),
        ),
        findsOneWidget,
      );
      expect(find.text('/Sync/'), findsOneWidget);
      final mode = find.byType(DropdownButton<DataSyncMode>);
      await tester.ensureVisible(mode);
      await tester.tap(mode);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Scheduled').hitTestable().last);
      await tester.pumpAndSettle();
      expect(find.byType(DropdownButton<int>), findsOneWidget);
      expect(find.text('Upload local data first'), findsNothing);
      expect(find.text('URL'), findsNothing);
      expect(find.text('WebDAV (legacy)'), findsNothing);
      expect(find.text('Skip Setting Fields (Optional)'), findsNothing);
      await tester.ensureVisible(find.text('Advanced field exclusions'));
      await tester.tap(find.text('Advanced field exclusions'));
      await tester.pumpAndSettle();
      expect(find.text('Skip Setting Fields (Optional)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Sync opens shared backup settings and local settings are available directly',
    (tester) async {
      _setupTestView(tester, const Size(390, 1200));
      CacheManager.debugDisableInitialScan = true;
      // Create the worker future outside the widget test's fake async zone.
      await tester.runAsync(() => CacheManager().debugInitialScanTask);
      LocalManager().path = App.dataPath;
      appdata.implicitData['webdavSyncMode'] = 'manual';
      appdata.settings[remoteStorageAccountsSetting] = [
        const StorageAccount(
          id: 'backup-drive',
          backend: StorageBackend.openlist,
          driver: 'GoogleDrive',
          name: 'Backup Drive',
          authorization: {},
        ).toJson(),
      ];
      appdata.settings['backupRemoteLocation'] = const RemoteLocation(
        accountId: 'backup-drive',
        directory: '/Archive/',
      ).toJson();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          home: const SettingsPage(
            initialDestination: SettingsDestination.sync,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('comic-backup-entry')));
      await tester.pumpAndSettle();
      expect(find.byType(RemoteLocationFields), findsOneWidget);
      expect(find.text('/Archive/'), findsOneWidget);
      expect(find.text('Sync archive config'), findsNothing);
      expect(find.text('URL'), findsNothing);
      expect(find.text('Browse Backed-up Comics'), findsOneWidget);
      App.rootPop();
      await tester.pumpAndSettle();

      expect(find.text('Export App Data'), findsOneWidget);
      expect(find.text('Import App Data'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Storage'));
      await tester.pumpAndSettle();
      expect(find.text('Storage Path'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unified sources distinguish website scripts from virtual libraries and open website import',
    (tester) async {
      _setupTestView(tester, const Size(390, 1100));
      final manager = ComicSourceManager();
      final library = RemoteComicLibraryRegistry.create(
        accountId: 'drive',
        directories: const ['/Comics/'],
        name: 'Cloud Comics',
      );
      appdata.settings[remoteStorageAccountsSetting] = [
        const StorageAccount(
          id: 'drive',
          backend: StorageBackend.webdav,
          driver: 'webdav',
          name: 'My Drive',
          authorization: {},
        ).toJson(),
      ];
      appdata.settings[remoteLibrariesSetting] = [library.toJson()];
      appdata.settings['comicSourceRepositories'] = [];
      final website = _SettingsSource(
        name: 'Website with a long name that must fit on a narrow screen',
        key: 'settings-website',
        filePath: '${App.dataPath}/website.js',
      );
      manager.add(website);
      manager.add(
        _SettingsSource(
          name: library.name,
          key: library.sourceKey,
          filePath: '',
        ),
      );
      addTearDown(() {
        manager.remove(website.key);
        manager.remove(library.sourceKey);
      });
      await tester.pumpWidget(const MaterialApp(home: ContentSourcesPage()));
      await tester.pumpAndSettle();
      expect(find.text(website.name), findsOneWidget);
      expect(find.text('Cloud Comics').hitTestable(), findsNothing);
      expect(find.text('Website Sources · 1'), findsOneWidget);
      expect(find.text('Cloud Comic Libraries · 1'), findsOneWidget);
      await tester.ensureVisible(find.byType(Tab).at(1));
      await tester.tap(find.byType(Tab).at(1));
      await tester.pumpAndSettle();
      expect(find.text('Cloud Comics').hitTestable(), findsOneWidget);
      expect(find.textContaining('My Drive').hitTestable(), findsOneWidget);
      await tester.ensureVisible(find.byType(Tab).first);
      await tester.tap(find.byType(Tab).first);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Source actions'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('Source actions'));
      await tester.pumpAndSettle();
      expect(find.text('Manage source origin'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-content-source')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Import Link or File').last);
      await tester.pumpAndSettle();
      expect(find.text('Detect and preview'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Source Repositories'));
      await tester.pumpAndSettle();
      expect(find.text('No repositories yet'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('内容来源标签支持点击和左右滑动并分别恢复列表滚动位置', (tester) async {
    _setupTestView(tester, const Size(600, 600));
    final manager = ComicSourceManager();
    final websites = List.generate(
      25,
      (index) => _SettingsSource(
        name: 'Website $index',
        key: 'tab-website-$index',
        filePath: '${App.dataPath}/website-$index.js',
      ),
    );
    for (final source in websites) {
      manager.add(source);
    }
    addTearDown(() {
      for (final source in websites) {
        manager.remove(source.key);
      }
    });
    appdata.settings[remoteStorageAccountsSetting] = [
      const StorageAccount(
        id: 'tab-drive',
        backend: StorageBackend.webdav,
        driver: 'webdav',
        name: 'Tab Drive',
        authorization: {},
      ).toJson(),
    ];
    appdata.settings[remoteLibrariesSetting] = List.generate(
      25,
      (index) => RemoteComicLibraryRegistry.create(
        accountId: 'tab-drive',
        directories: ['/Comics/$index/'],
        name: 'Library $index',
      ).toJson(),
    );
    await tester.pumpWidget(const MaterialApp(home: ContentSourcesPage()));
    await tester.pumpAndSettle();

    final websitesView = find.byKey(
      const PageStorageKey('content_sources_websites'),
    );
    final librariesView = find.byKey(
      const PageStorageKey('content_sources_remote_libraries'),
    );
    final tabController = tester
        .widget<TabBarView>(find.byType(TabBarView))
        .controller!;
    ScrollPosition positionOf(Finder view) => tester
        .state<ScrollableState>(
          find.descendant(of: view, matching: find.byType(Scrollable)).first,
        )
        .position;

    expect(tabController.index, 0);
    positionOf(websitesView).jumpTo(320);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(TabBarView), const Offset(-520, 0));
    await tester.pumpAndSettle();
    expect(tabController.index, 1);
    expect(positionOf(librariesView).pixels, 0);
    positionOf(librariesView).jumpTo(640);
    await tester.pumpAndSettle();

    await tester.drag(find.byType(TabBarView), const Offset(520, 0));
    await tester.pumpAndSettle();
    expect(tabController.index, 0);
    expect(positionOf(websitesView).pixels, closeTo(320, 0.1));
    await tester.tap(find.byType(Tab).at(1));
    await tester.pumpAndSettle();
    expect(tabController.index, 1);
    expect(positionOf(librariesView).pixels, closeTo(640, 0.1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('携带账号进入内容来源页时选中云端漫画库并预选账号', (tester) async {
    _setupTestView(tester, const Size(600, 1000));
    appdata.settings[remoteStorageAccountsSetting] = [
      for (final id in ['other-drive', 'selected-drive'])
        StorageAccount(
          id: id,
          backend: StorageBackend.webdav,
          driver: 'webdav',
          name: id,
          authorization: const {},
        ).toJson(),
    ];
    appdata.settings[remoteLibrariesSetting] = [];
    await tester.pumpWidget(
      const MaterialApp(
        home: ContentSourcesPage(initialAccountId: 'selected-drive'),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<TabBarView>(find.byType(TabBarView, skipOffstage: false))
          .controller!
          .index,
      1,
    );
    expect(find.text('Add Comic Library'), findsOneWidget);
    expect(
      tester
          .widget<DropdownButton<String>>(find.byType(DropdownButton<String>))
          .value,
      'selected-drive',
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('No Cloud Comic Libraries').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'empty comic libraries allow adding an account without losing the library name',
    (tester) async {
      _setupTestView(tester, const Size(390, 1000));
      final storage = RemoteStorageAccounts.instance;
      storage.configureOpenList(_LibraryPickerRpc());
      appdata.settings[remoteStorageAccountsSetting] = [];
      appdata.settings[remoteLibrariesSetting] = [];
      await tester.pumpWidget(const MaterialApp(home: ContentSourcesPage()));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byType(Tab).at(1));
      await tester.tap(find.byType(Tab).at(1));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-content-source')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'My library');
      await tester.tap(find.byType(DropdownButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add Cloud Storage Account').last);
      await tester.pumpAndSettle();
      expect(find.text('Add Cloud Storage Account'), findsOneWidget);
      await tester.tap(find.widgetWithText(ListTile, 'GoogleDrive'));
      await tester.pumpAndSettle();
      expect(find.text('Add GoogleDrive Account'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextField, 'Name'),
        'New Account',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Client ID'),
        'test-client-id',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Client Secret'),
        'test-client-secret',
      );
      final connected = Completer<void>();
      void onSaved() {
        if (storage.accounts.any(
              (a) => a.status == StorageAuthorizationStatus.valid,
            ) &&
            !connected.isCompleted) {
          connected.complete();
        }
      }

      storage.addListener(onSaved);
      try {
        await authorizeGoogleDriveForTest(
          tester,
          clientId: 'test-client-id',
          clientSecret: 'test-client-secret',
          dataPath: App.dataPath,
        );
        await runWidgetIo(tester, () => connected.future);
        await tester.pumpAndSettle();
      } finally {
        storage.removeListener(onSaved);
      }
      expect(find.text('My library'), findsOneWidget);
      expect(find.text('New Account'), findsOneWidget);
      expect(find.text('Recognition Directories'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await runWidgetIo(tester, () => appdata.saveData(false));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'comic libraries create, edit, delete and recreate without changing manual page order',
    (tester) async {
      _setupTestView(tester, const Size(1000, 1600));
      final storage = RemoteStorageAccounts.instance;
      final manager = ComicSourceManager();
      final engines = <String, RemoteLibraryEngine>{};
      final closingEngines = <Future<void>>[];
      storage.configureOpenList(_LibraryPickerRpc());
      configureRuntimeComicSourcesProvider(() {
        final active = <String>{};
        final sources = <ComicSource>[];
        for (final library in storage.libraries) {
          final account = storage.account(library.accountId)!;
          active.add(library.sourceKey);
          final current = engines[library.sourceKey];
          final engine = current != null && current.matches(library, account)
              ? current
              : RemoteLibraryEngine(
                  library: library,
                  store: storage.storeFor(library.accountId),
                );
          if (!identical(engine, current) && current != null) {
            closingEngines.add(current.cancel());
          }
          engines[library.sourceKey] = engine;
          sources.add(engine.create());
        }
        for (final key in engines.keys.toList()) {
          if (!active.contains(key)) {
            closingEngines.add(engines.remove(key)!.cancel());
          }
        }
        return sources;
      });
      addTearDown(() async {
        configureRuntimeComicSourcesProvider(null);
        for (final key in engines.keys) {
          manager.remove(key);
        }
        for (final engine in engines.values) {
          await engine.cancel();
        }
        await Future.wait(closingEngines);
        await RemoteLibraryEngines.cancelAll();
      });
      appdata.settings[remoteStorageAccountsSetting] = [];
      appdata.settings[remoteLibrariesSetting] = [];
      appdata.settings['explore_pages'] = [
        'manual browse second',
        'manual browse first',
      ];
      await runWidgetIo(
        tester,
        () => storage.save(
          const StorageAccount(
            id: 'drive-account',
            backend: StorageBackend.openlist,
            driver: 'GoogleDrive',
            name: 'Test Drive',
            authorization: {'access_token': 'test-token'},
          ),
        ),
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: ContentSourcesPage(
            initialSection: ContentSourceSection.cloudLibraries,
          ),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> selectDirectories() async {
        await tester.tap(find.text('Recognition Directories'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('A'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.widgetWithText(ListTile, 'Current folder'),
            matching: find.byType(Checkbox),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Parent directory'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('B'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('C'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.widgetWithText(ListTile, 'Current folder'),
            matching: find.byType(Checkbox),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Done'));
        await tester.pumpAndSettle();
      }

      Future<void> saveDialog() async {
        final saved = Completer<void>();
        void onSaved() {
          if (!saved.isCompleted) saved.complete();
        }

        storage.addListener(onSaved);
        try {
          await tester.tap(find.text('Save'));
          await runWidgetIo(tester, () => saved.future);
        } finally {
          storage.removeListener(onSaved);
        }
        await tester.pumpAndSettle();
      }

      Future<void> addLibrary(String name) async {
        await tester.tap(find.byKey(const Key('add-content-source')));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), name);
        await selectDirectories();
        await saveDialog();
      }

      Future<void> reloadSources() =>
          runWidgetIo(tester, () => manager.refreshRuntimeSources());

      List<String> orderedSourceKeys() => ExplorePage.deriveOrderedSources(
        allSources: manager.all(),
        enabledExplorePages: (appdata.settings['explore_pages'] as List)
            .whereType<String>()
            .toList(),
        enabledCategories: const [],
      ).map((source) => source.key).toList();

      await addLibrary('Remote Comics');
      expect(tester.takeException(), isNull);
      expect(storage.libraries, hasLength(1));
      final original = storage.libraries.single;
      expect(find.text('Remote Comics'), findsOneWidget);
      await reloadSources();
      expect(manager.find(original.sourceKey), isNotNull);
      expect(find.text('Remote Comics'), findsOneWidget);
      expect(orderedSourceKeys(), contains(original.sourceKey));
      expect(original.directories, ['/A/', '/B/C/']);
      expect(original.autoRefresh, isTrue);
      expect(original.refreshIntervalMinutes, 360);
      expect(appdata.settings['explore_pages'], [
        'manual browse second',
        'manual browse first',
        'Remote Comics',
      ]);

      await tester.tap(find.text('Remote Comics'));
      await tester.pumpAndSettle();
      // 未修改的配置不会落盘，也不会触发保存通知。
      final beforeSave = appdata.dataWriteGeneration;
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(appdata.dataWriteGeneration, beforeSave);
      await reloadSources();
      expect(
        (appdata.settings['explore_pages'] as List).where(
          (page) => page == 'Remote Comics',
        ),
        hasLength(1),
      );
      expect(
        manager.all().where((source) => source.key == original.sourceKey),
        hasLength(1),
      );

      await tester.tap(find.text('Remote Comics'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Renamed Comics');
      await tester.tap(find.text('Every 6 hours'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Every hour').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(SwitchListTile));
      await saveDialog();
      await reloadSources();

      expect(storage.libraries, hasLength(1));
      expect(storage.libraries.single.id, original.id);
      expect(storage.libraries.single.sourceKey, original.sourceKey);
      expect(storage.libraries.single.name, 'Renamed Comics');
      expect(storage.libraries.single.directories, ['/A/', '/B/C/']);
      expect(storage.libraries.single.autoRefresh, isFalse);
      expect(storage.libraries.single.refreshIntervalMinutes, 60);
      expect(appdata.settings['explore_pages'], [
        'manual browse second',
        'manual browse first',
        'Renamed Comics',
      ]);
      expect(manager.find(original.sourceKey), isNotNull);
      expect(orderedSourceKeys(), contains(original.sourceKey));

      appdata.settings['explore_pages'] = [
        'manual browse second',
        'manual browse first',
      ];
      await tester.tap(find.text('Renamed Comics'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Hidden Comics');
      await saveDialog();
      await reloadSources();
      expect(appdata.settings['explore_pages'], [
        'manual browse second',
        'manual browse first',
      ]);
      expect(manager.find(original.sourceKey), isNotNull);
      expect(orderedSourceKeys(), isNot(contains(original.sourceKey)));

      final removed = Completer<void>();
      void onRemoved() {
        if (!removed.isCompleted) removed.complete();
      }

      storage.addListener(onRemoved);
      try {
        await tester.tap(find.byIcon(Icons.delete_outline));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
        await runWidgetIo(tester, () => removed.future);
      } finally {
        storage.removeListener(onRemoved);
      }
      await tester.pumpAndSettle();
      await reloadSources();
      expect(storage.libraries, isEmpty);
      expect(manager.find(original.sourceKey), isNull);

      await addLibrary('Replacement Comics');
      expect(storage.libraries, hasLength(1));
      expect(storage.libraries.single.name, 'Replacement Comics');
      expect(storage.libraries.single.sourceKey, isNot(original.sourceKey));
      await reloadSources();
      expect(manager.find(storage.libraries.single.sourceKey), isNotNull);
      expect(orderedSourceKeys(), contains(storage.libraries.single.sourceKey));
      expect(appdata.settings['explore_pages'], [
        'manual browse second',
        'manual browse first',
        'Replacement Comics',
      ]);
      expect(tester.takeException(), isNull);
    },
  );
}
