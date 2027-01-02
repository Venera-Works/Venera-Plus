import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/ai/ai.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/features/settings/settings.dart' show SettingsPage;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/modern_theme.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

const _account = StorageAccount(
  id: 'cloud-test',
  name: 'Test DAV',
  driver: 'webdav',
  backend: StorageBackend.webdav,
  authorization: {'url': 'https://example.invalid/'},
  status: StorageAuthorizationStatus.valid,
);

class _Folders extends WebDavFileStore {
  _Folders(super.account);

  @override
  Future<List<RemoteEntry>> list(
    String directory, {
    bool refresh = false,
  }) async {
    expect(directory, '/');
    return [
      for (final name in ['A', 'Separate'])
        RemoteEntry(name: name, path: '/$name/', isDirectory: true),
    ];
  }
}

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  final timer = Stopwatch()..start();
  while ((finder.evaluate().isEmpty ||
          find.byType(LinearProgressIndicator).evaluate().isNotEmpty) &&
      timer.elapsed < const Duration(seconds: 5)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(finder, findsWidgets);
  expect(find.byType(LinearProgressIndicator), findsNothing);
  await tester.pumpAndSettle();
}

Future<void> _show(
  WidgetTester tester, {
  bool modern = false,
  bool manageOnly = false,
}) async {
  tester.view.physicalSize = const Size(320, 760);
  tester.view.devicePixelRatio = 1;
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(extensions: [if (modern) const ModernTheme()]),
      home: Material(child: AiSettingsPage(manageOnly: manageOnly)),
    ),
  );
  await _waitFor(tester, find.text('Add AI service'));
}

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('ai-settings-');
    App.dataPath = root.path;
    App.cachePath = root.path;
    appdata.settings[remoteStorageAccountsSetting] = [];
    appdata.settings[remoteLibrariesSetting] = [];
    await AiService.instance.settings();
  });
  tearDown(() async {
    RemoteStorageAccounts.instance.debugWebDavStoreFactory = null;
    await RemoteLibraryEngines.cancelAll();
    await root.delete(recursive: true);
  });

  testWidgets('没有服务或账号也能看到本地整理入口和添加指引', (tester) async {
    await _show(tester);
    expect(find.text('Local rules · No AI requests'), findsOneWidget);
    expect(find.textContaining('OpenAI-compatible'), findsOneWidget);
    await tester.tap(find.text('Start organizing'));
    await tester.pumpAndSettle();
    expect(find.text('Choose what to organize'), findsOneWidget);
    expect(find.text('Add Cloud Storage Account'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await _waitFor(tester, find.text('Organization history'));
    await tester.tap(find.text('Organization history'));
    await _waitFor(tester, find.text('No organization history yet.'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('通过设置搜索直接定位网盘整理，不触发扫描', (tester) async {
    tester.view.physicalSize = const Size(980, 490);
    tester.view.devicePixelRatio = 1;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.enterText(find.byType(TextField), '网盘整理');
    await tester.pump();
    await tester.tap(find.text('Cloud file organization'));
    await _waitFor(tester, find.text('Start organizing'));
    expect(find.text('Start organizing').hitTestable(), findsOneWidget);
    expect(find.byType(RemoteOrganizationPage), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('首次添加可直接设为整理默认服务，返回即显示所选模型', (tester) async {
    await _show(tester);
    await tester.tap(find.text('Add AI service'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'New AI');
    await tester.enterText(
      fields.at(1),
      'https://example.invalid/v1/chat/completions',
    );
    await tester.pump();
    await tester.enterText(fields.at(3), 'model-one');
    await tester.ensureVisible(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Save'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await _waitFor(tester, find.textContaining('New AI · model-one'));
    expect(find.text('Start organizing'), findsOneWidget);
    expect(find.text('Local rules · No AI requests'), findsNothing);
    final active = await tester.runAsync(
      () => AiService.instance.activeProfile(),
    );
    expect(active?.baseUrl.path, '/v1');
    expect(active?.model, 'model-one');
    expect(tester.takeException(), isNull);
  });

  testWidgets('现代窄屏可切换默认服务，返回本地规则后保留服务', (tester) async {
    final profile = AiProfile(
      name:
          'A very long service name that should fit in the narrow settings pane',
      address: 'https://example.invalid/gateway/v1',
      apiKey: null,
      model: 'long/model-identifier-that-is-not-a-short-label',
    );
    await tester.runAsync(() => AiService.instance.save(profile));
    await _show(tester, modern: true);
    expect(find.text('Local rules · No AI requests'), findsOneWidget);
    expect(find.text('Start organizing'), findsOneWidget);
    final row = find.byKey(ValueKey(profile.id));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await _waitFor(
      tester,
      find.textContaining('${profile.name} · ${profile.model}'),
    );
    expect(find.text('Start organizing'), findsOneWidget);
    expect(
      (await tester.runAsync(() => AiService.instance.activeProfile()))?.id,
      profile.id,
    );
    final local = find.text('Local rules');
    await tester.ensureVisible(local);
    await tester.pumpAndSettle();
    await tester.tap(local);
    await _waitFor(tester, find.text('Local rules · No AI requests'));
    expect(find.text('Start organizing'), findsOneWidget);
    expect(
      (await tester.runAsync(() => AiService.instance.settings()))!.active,
      isNull,
    );
    expect(row, findsOneWidget);
    await tester.ensureVisible(find.byTooltip('Manage ${profile.name}'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Manage ${profile.name}'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit and test'));
    await _waitFor(tester, find.text('Edit AI service'));
    expect(find.widgetWithText(TextField, profile.name), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('整理中打开服务管理不会再嵌套一个整理入口', (tester) async {
    await _show(tester, manageOnly: true);
    expect(find.text('Start organizing'), findsNothing);
    expect(find.text('Organization history'), findsNothing);
    await tester.tap(find.text('Add AI service'));
    await tester.pumpAndSettle();
    expect(find.text('Base URL'), findsOneWidget);
    expect(
      find.text('Use by default for cloud file organization'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  for (final folder in ['A', 'Separate']) {
    testWidgets('选择 /$folder/ 不会扩大到同一库的其他目录，也不静默建库', (tester) async {
      const library = RemoteLibrary(
        id: 'library',
        sourceKey: 'ai-test-library',
        accountId: 'cloud-test',
        name: 'Books',
        directories: ['/A/Comics/', '/Other/'],
        autoRefresh: false,
      );
      appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
      appdata.settings[remoteLibrariesSetting] = [library.toJson()];
      RemoteStorageAccounts.instance.debugWebDavStoreFactory = _Folders.new;
      RemoteLibraryEngines.replace(
        RemoteLibraryEngine(library: library, store: _Folders(_account)),
      );
      await _show(tester);
      await tester.tap(find.text('Start organizing'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remote Directory'));
      await _waitFor(tester, find.text(folder));
      await tester.tap(
        find.descendant(
          of: find.widgetWithText(ListTile, folder),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      final choice = find.text(
        folder == 'A' ? 'Books' : 'Organize this folder',
      );
      await tester.ensureVisible(choice);
      await tester.pumpAndSettle();
      await tester.tap(choice);
      await _waitFor(tester, find.byType(RemoteOrganizationPage));
      final page = tester.widget<RemoteOrganizationPage>(
        find.byType(RemoteOrganizationPage),
      );
      if (folder == 'A') {
        expect(page.library.id, library.id);
        expect(page.initialDirectory, '/A/Comics/');
      } else {
        expect(page.library.directories, ['/Separate/']);
        expect(page.library.accountId, _account.id);
      }
      expect(RemoteStorageAccounts.instance.libraries.single.id, library.id);
      expect(find.textContaining('/Other/'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
