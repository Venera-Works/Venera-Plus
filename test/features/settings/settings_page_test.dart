import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/discovery/explore_page.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/features/settings/settings.dart';
import 'package:venera_plus/features/storage/storage.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';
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
  Completer<void>? pendingList;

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
      await pendingList?.future;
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

  testWidgets('现代运行日志按条目居中分组，筛选和更多操作在窄屏可用', (tester) async {
    _setupTestView(tester, const Size(1680, 900));
    final original = List.of(Log.logs);
    addTearDown(
      () => Log.logs
        ..clear()
        ..addAll(original),
    );
    Log.logs
      ..clear()
      ..add(LogItem(LogLevel.info, '同步记录', '同步完成'))
      ..add(LogItem(LogLevel.error, '目录记录', '路径无效'));
    await tester.pumpWidget(
      MaterialApp(
        theme: const ModernTheme().apply(ThemeData()),
        home: const LogsPage(),
      ),
    );
    await tester.pumpAndSettle();
    Finder group(String text) =>
        find.ancestor(of: find.text(text), matching: find.byType(Card));
    final recent = tester.getRect(group('目录记录'));
    expect(recent.center.dx, closeTo(840, 1));
    expect(recent.width, lessThanOrEqualTo(960));
    expect(tester.getRect(group('路径无效')), recent);
    expect(tester.getRect(group('同步记录')).bottom, lessThanOrEqualTo(recent.top));
    tester.view.physicalSize = const Size(320, 800);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.filter_list_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'Error'.tl));
    await tester.pumpAndSettle();
    expect(find.text('同步完成'), findsNothing);
    expect(find.text('路径无效'), findsOneWidget);
    expect(find.byIcon(Icons.copy_outlined).hitTestable(), findsOneWidget);
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    expect(find.text('Export'.tl), findsOneWidget);
    expect(find.text('Clear'.tl), findsOneWidget);
    await tester.tapAt(const Offset(24, 720));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('简体中文目录保留五组入口，按原名和意图都可找到同一设置', (tester) async {
    _setupTestView(tester, const Size(400, 1750));
    final translations = AppTranslation.translations;
    addTearDown(() => AppTranslation.translations = translations);
    await AppTranslation.init();
    appdata.settings['language'] = 'zh-CN';
    await tester.pumpWidget(
      MaterialApp(
        theme: const ModernTheme().apply(ThemeData()),
        navigatorKey: App.rootNavigatorKey,
        home: const SettingsPage(),
      ),
    );
    await tester.pumpAndSettle();
    final titles = tester
        .widgetList<Text>(
          find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Text),
          ),
        )
        .map((t) => t.data);
    expect(titles, [
      '偏好',
      '常规',
      '界面',
      '漫画卡片',
      '阅读器',
      '内容',
      '书库',
      '搜索',
      '屏蔽规则',
      '漫画源',
      '数据',
      '存储',
      '同步',
      '备份',
      '阅读统计',
      '服务',
      '网盘账号',
      'Bangumi',
      'AI 服务',
      '系统',
      '网络',
      '调试',
      '关于',
    ]);
    final search = find.byType(TextField);
    for (final (term, title) in [
      ('查看详情', '默认打开方式'),
      ('点击封面', '默认打开方式'),
      ('点击漫画直接阅读', '默认打开方式'),
      ('点击收藏项行为', '本地收藏'),
      ('点击卡片时', '默认打开方式'),
      ('绑定全部', '主页收藏夹'),
      ('阅读时调整排序', '阅读后调整排序'),
      ('收藏直接阅读', '本地收藏'),
      ('长按收藏', '快速收藏夹'),
      ('反转默认章节顺序', '章节排序'),
      ('单手模式', '点击翻页方式'),
      ('夜间模式', '主题模式'),
      ('网盘整理', '网盘整理'),
      ('清空统计', '清空阅读统计'),
      ('显示历史记录', '独立显示阅读记录'),
      ('DNS', 'DNS 覆写'),
    ]) {
      await tester.enterText(search, term);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: find.byType(ListView), matching: find.text(title)),
        findsOneWidget,
        reason: term,
      );
    }
    await tester.enterText(search, '点击收藏项行为');
    await tester.pumpAndSettle();
    expect(find.text('偏好 › 漫画卡片 › 点击漫画时'), findsOneWidget);
    await tester.tap(find.text('本地收藏'));
    await tester.pumpAndSettle();
    expect(find.byType(ComicCardSettings), findsOneWidget);
    expect(find.text('跟随默认（查看详情）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final width in [420.0, 1000.0]) {
    testWidgets('设置搜索按原名定位漫画卡片并短暂高亮，不改变偏好（宽度 $width）', (tester) async {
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
      await tester.enterText(search, '点击漫画直接阅读');
      await tester.pump();
      final target = find.text('Default opening action');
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

  testWidgets('搜索隐藏的阅读设置时定位到前置项，宽屏更改后实时转到目标', (tester) async {
    _setupTestView(tester, const Size(1080, 760));
    appdata.settings['readerMode'] = 'waterfallTopToBottom';
    appdata.settings['splitDualPage'] = false;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: const SettingsPage(
          initialDestination: SettingsDestination.reader,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final search = find.byType(TextField).first;
    await tester.enterText(search, '左右交换');
    await tester.pump();
    expect(
      find.textContaining('Enable split dual pages first'),
      findsOneWidget,
    );
    final split = find.widgetWithText(ListTile, 'Split dual pages');
    await tester.ensureVisible(split);
    await tester.tap(find.descendant(of: split, matching: find.byType(Switch)));
    // 在真实异步区把写入队列交还给后续用例的迁移步骤。
    await runWidgetIo(tester, () => appdata.saveData(false));
    await tester.pumpAndSettle();
    expect(find.textContaining('Enable split dual pages first'), findsNothing);
    await tester.tap(
      find
          .descendant(
            of: find.byType(ListView),
            matching: find.text('Swap split dual page order'),
          )
          .first,
    );
    await tester.pumpAndSettle();
    expect(
      find.text('Swap split dual page order').hitTestable(),
      findsOneWidget,
    );
    expect(appdata.settings['splitDualPageInvert'], isFalse);
    await tester.enterText(search, 'Landscape images');
    await tester.pump();
    expect(find.textContaining('Available in Gallery'), findsOneWidget);
    await tester.tap(find.text('Landscape images per screen'));
    await tester.pumpAndSettle();
    expect(find.text('Reading mode').hitTestable(), findsOneWidget);
    expect(appdata.settings['readerMode'], 'waterfallTopToBottom');
    expect(tester.takeException(), isNull);
  });

  testWidgets('未设置归档位置时，搜索已备份漫画会提示并定位归档设置', (tester) async {
    _setupTestView(tester, const Size(1000, 600));
    appdata.settings['backupRemoteLocation'] = null;
    appdata.settings['backupWebdav'] = const [];
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: const SettingsPage(),
      ),
    );
    await tester.enterText(find.byType(TextField), '浏览已备份漫画');
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Set an archive location first'),
      findsOneWidget,
    );
    await tester.tap(find.text('Browse Backed-up Comics'));
    await tester.pumpAndSettle();
    final target = find.byKey(const Key('comic-backup-entry'));
    expect(target.hitTestable(), findsOneWidget);
    expect(
      SettingSearchScope.of(tester.element(target))?.target,
      SettingEntry.comicArchiveBackup,
    );
    expect(
      tester
          .widget<ListTile>(
            find.widgetWithText(ListTile, 'Browse Backed-up Comics'),
          )
          .enabled,
      isFalse,
    );
    expect(appdata.settings['backupRemoteLocation'], isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('嵌套搜索打开导航页并定位，切换入口不会执行清理或重载', (tester) async {
    _setupTestView(tester, const Size(1040, 630));
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: const SettingsPage(),
      ),
    );
    final search = find.byType(TextField).first;
    await tester.enterText(search, '书库阅读记录');
    await tester.pump();
    await tester.tap(find.text(SettingEntry.navigationLibraryHistory.title));
    await tester.pumpAndSettle();
    final entry = find.byKey(const ValueKey('navigation-entry-libraryHistory'));
    expect(entry.hitTestable(), findsOneWidget);
    expect(tester.widget<SwitchListTile>(entry).value, isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.enterText(search, '重载漫画源');
    await tester.pump();
    await tester.tap(find.text('Reload Comic Sources'));
    await tester.pumpAndSettle();
    expect(find.byType(ContentSourcesPage), findsOneWidget);
    expect(find.text('Reload Comic Sources'), findsNothing);
    expect(find.text('Source reloaded'), findsNothing);
    await tester.enterText(search, '自动扫描');
    await tester.pump();
    await tester.tap(find.text('Automatic library updates'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TabBarView>(find.byType(TabBarView)).controller!.index,
      1,
    );
    expect(
      find.text('Select a cloud comic library to configure automatic updates.'),
      findsOneWidget,
    );
    expect(find.text('Add Comic Library'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('编辑同步表单时先返回目录选择，切换分类需确认放弃草稿', (tester) async {
    _setupTestView(tester, const Size(1080, 850));
    final storage = RemoteStorageAccounts.instance;
    storage.configureOpenList(_LibraryPickerRpc());
    appdata.implicitData['webdavSyncMode'] = 'manual';
    appdata.settings[remoteStorageAccountsSetting] = [
      const StorageAccount(
        id: 'dirty-drive',
        backend: StorageBackend.openlist,
        driver: 'GoogleDrive',
        name: 'Test Drive',
        authorization: {},
      ).toJson(),
    ];
    appdata.settings['syncRemoteLocation'] = const RemoteLocation(
      accountId: 'dirty-drive',
      directory: '/Sync/',
    ).toJson();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: const SettingsPage(initialDestination: SettingsDestination.sync),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Advanced field exclusions'));
    await tester.pumpAndSettle();
    final excluded = find.byType(TextField).last;
    await tester.enterText(excluded, 'language');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remote Directory'));
    await tester.pumpAndSettle();
    expect(find.byType(RemoteDirectoryPicker), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(RemoteDirectoryPicker), findsNothing);
    expect(find.text('Discard unsaved changes?'), findsNothing);
    expect(find.text('language'), findsOneWidget);
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    expect(find.text('Discard unsaved changes?'), findsOneWidget);
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    expect(find.text('language'), findsOneWidget);
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard changes'));
    await tester.pumpAndSettle();
    expect(find.byType(GeneralSettings), findsOneWidget);
    expect(appdata.settings['disableSyncFields'], '');
    expect(DataSync.mode, DataSyncMode.manual);
    // 目录选择会刷新账号状态，确保这次写入结束后再切换测试数据目录。
    await runWidgetIo(tester, () => appdata.saveData(false));
    final saved = jsonDecode(
      File('${App.dataPath}/appdata.json').readAsStringSync(),
    );
    expect(saved['settings']['disableSyncFields'], isNot('language'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Bangumi 令牌草稿跨宽窄屏保留，取消退出不会提交或丢失', (tester) async {
    _setupTestView(tester, const Size(1150, 900));
    appdata.settings['bangumiAccessToken'] = '';
    await tester.pumpWidget(
      MaterialApp(
        theme: const ModernTheme().apply(ThemeData()),
        navigatorKey: App.rootNavigatorKey,
        home: const SettingsPage(),
      ),
    );
    await tester.enterText(find.byType(TextField), '访问令牌');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Bangumi Access Token'));
    await tester.pumpAndSettle();
    final token = find.byKey(const Key('bangumi-token-field'));
    expect(token.hitTestable(), findsOneWidget);
    await tester.enterText(token, 'test-draft');
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(410, 760);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(token).controller!.text, 'test-draft');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Discard unsaved changes?'), findsOneWidget);
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(token).controller!.text, 'test-draft');
    await tester.tap(find.byKey(const Key('settings-back-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard changes'));
    await tester.pumpAndSettle();
    expect(find.byType(BangumiSettingsPage), findsNothing);
    expect(appdata.settings['bangumiAccessToken'], isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('同步保存后保留内嵌页面，顶栏配置只关闭弹窗', (tester) async {
    _setupTestView(tester, const Size(1100, 970));
    appdata.settings.remove('syncRemoteLocation');
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: const SettingsPage(),
      ),
    );
    await tester.enterText(find.byType(TextField), '排除字段');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Advanced field exclusions'));
    await tester.pumpAndSettle();

    Future<void> saveDraft(String field) async {
      final edit = find.widgetWithText(
        TextField,
        'Skip Setting Fields (Optional)',
      );
      await tester.ensureVisible(edit);
      await tester.enterText(edit, field);
      await tester.pump();
      final save = find.byKey(const Key('data-sync-save'));
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pump();
      for (
        var i = 0;
        i < 300 &&
            save.evaluate().isNotEmpty &&
            tester.widget<FilledButton>(save).onPressed == null;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();
      final data = jsonDecode(
        File('${App.dataPath}/appdata.json').readAsStringSync(),
      );
      expect(data['settings']['disableSyncFields'], field);
    }

    await saveDraft('language');
    expect(find.byType(SyncSettings), findsOneWidget);
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    expect(find.byType(GeneralSettings), findsOneWidget);
    expect(find.text('Discard unsaved changes?'), findsNothing);
    final popup = showDataSyncSettings(
      tester.element(find.byType(GeneralSettings)),
    );
    await tester.pumpAndSettle();
    final exclusions = find.text('Advanced field exclusions');
    await tester.ensureVisible(exclusions);
    await tester.tap(exclusions);
    await tester.pumpAndSettle();
    await saveDraft('cacheSize');
    expect(find.byType(SyncSettings), findsNothing);
    await popup;
    expect(find.byType(GeneralSettings), findsOneWidget);
    expect(tester.takeException(), isNull);
    await runWidgetIo(tester, appdata.writeImplicitData);
  });

  testWidgets('搜索自动同步直接定位到同步表单，返回后保持手动模式', (tester) async {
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
    expect(
      find.byKey(const ValueKey(SettingsDestination.sync)),
      findsOneWidget,
    );
    expect(DataSync.mode, DataSyncMode.manual);
  });

  testWidgets('保存中拦截切页，首次同步确认可取消并保留手动模式', (tester) async {
    _setupTestView(tester, const Size(1050, 1200));
    final storage = RemoteStorageAccounts.instance;
    final pendingList = Completer<void>();
    final rpc = _LibraryPickerRpc()..pendingList = pendingList;
    storage.configureOpenList(rpc);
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
    expect(find.byKey(const Key('data-sync-entry')), findsOneWidget);
    await tester.tap(find.byType(DropdownButton<DataSyncMode>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Scheduled').hitTestable().last);
    await tester.pumpAndSettle();
    final save = find.byKey(const Key('data-sync-save'));
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pump();
    await tester.tap(find.text('General'));
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(SyncSettings), findsOneWidget);
    expect(find.text('Discard unsaved changes?'), findsNothing);
    pendingList.complete();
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

      expect(find.byType(BangumiSettingsPage), findsNothing);
      expect(find.byKey(const Key('data-sync-entry')), findsOneWidget);
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      expect(find.byType(SyncSettings), findsNothing);

      await tester.tap(find.byKey(const ValueKey(SettingsDestination.bangumi)));
      await tester.pumpAndSettle();
      expect(find.byType(BangumiSettingsPage), findsOneWidget);
      expect(find.byKey(const Key('bangumi-token-field')), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(BangumiSettingsPage), findsNothing);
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

      final debug = find.text('Debugging');
      await tester.scrollUntilVisible(
        debug,
        360,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      await tester.tap(debug);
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
      expect(find.byType(RemoteLocationFields), findsOneWidget);
      expect(find.byType(BangumiSettingsPage), findsNothing);
      expect(find.textContaining('Cloud Comic Libraries'), findsNothing);
      expect(find.text('Personal Drive'), findsOneWidget);
      expect(find.text('/Sync/'), findsOneWidget);
      expect(find.textContaining('/Backups/'), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Backup'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Personal Drive · /Backups/'), findsOneWidget);
      expect(find.byType(SyncSettings), findsNothing);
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
      expect(find.byKey(const Key('data-sync-entry')), findsOneWidget);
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

  testWidgets('备份支持浏览远端归档和本地导入导出，存储入口可独立打开', (tester) async {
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
          initialDestination: SettingsDestination.backup,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Browse Backed-up Comics').hitTestable(), findsOneWidget);
    await tester.tap(find.byKey(const Key('comic-backup-entry')));
    await tester.pumpAndSettle();
    expect(find.byType(RemoteLocationFields), findsOneWidget);
    expect(find.text('/Archive/'), findsOneWidget);
    expect(find.text('Sync archive config'), findsNothing);
    expect(find.text('URL'), findsNothing);
    // 编辑归档位置时只显示配置，浏览入口始终对应已经保存的目录。
    expect(find.text('Browse Backed-up Comics').hitTestable(), findsNothing);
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
  });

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
