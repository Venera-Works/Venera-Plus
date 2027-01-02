import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/settings/appearance.dart';
import 'package:venera_plus/features/settings/navigation_visibility_settings.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/navigation_settings.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';

import '../widget_test_io.dart';

void main() {
  late Map<String, dynamic> previousSettings;
  late String previousDataPath;
  late String previousCachePath;
  late Directory directory;
  late Directory fallbackDirectory;

  setUpAll(() async {
    fallbackDirectory = await Directory.systemTemp.createTemp(
      'navigation-visibility-fallback-',
    );
    App.dataPath = fallbackDirectory.path;
    App.cachePath = fallbackDirectory.path;
  });

  tearDownAll(() async {
    await fallbackDirectory.delete(recursive: true);
  });

  setUp(() async {
    previousSettings =
        jsonDecode(jsonEncode(appdata.toJson()['settings']))
            as Map<String, dynamic>;
    previousDataPath = App.dataPath;
    previousCachePath = App.cachePath;
    directory = Directory.systemTemp.createTempSync('navigation-visibility-');
    App.dataPath = directory.path;
    App.cachePath = directory.path;
    appdata.settings.replaceAll({
      ...previousSettings,
      'deviceId': '',
      'deviceSpecificSettings': <String, dynamic>{},
      'navigationVisibility': <String, bool>{},
      'language': 'en-US',
    });
  });

  tearDown(() async {
    appdata.settings.replaceAll(previousSettings);
    App.dataPath = previousDataPath;
    App.cachePath = previousCachePath;
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test(
    'previously saved navigation choices survive an unrelated settings save',
    () async {
      final original = {
        'settingsNavigationPosition': 'bottomLeft',
        'showHistoryNavigationEntry': true,
        'navigationVisibility': {
          for (final entry in NavigationEntry.values) entry.name: false,
        },
      };
      final file = File('${directory.path}/appdata.json');
      await file.writeAsString(jsonEncode({'settings': original}));
      await appdata.loadDataForTesting(directory.path);
      expect(settingsNavigationPosition, SettingsNavigationPosition.bottomLeft);
      expect(showHistoryNavigationEntry, isTrue);
      expect(NavigationEntry.values.any(isNavigationEntryVisible), isFalse);
      appdata.settings['theme_mode'] = 'dark';
      await appdata.saveData(false);
      final saved = jsonDecode(await file.readAsString())['settings'];
      for (final entry in original.entries) {
        expect(saved[entry.key], entry.value);
      }
    },
  );

  test(
    'visibility defaults to enabled and persists each entry independently',
    () async {
      expect(appdata.settings['settingsNavigationPosition'], 'normal');
      expect(appdata.settings['showHistoryNavigationEntry'], isFalse);
      expect(NavigationEntry.values.every(isNavigationEntryVisible), isTrue);

      await setNavigationEntryVisible(NavigationEntry.home, false);
      await setNavigationEntryVisible(NavigationEntry.libraryLocal, false);

      expect(isNavigationEntryVisible(NavigationEntry.home), isFalse);
      expect(isNavigationEntryVisible(NavigationEntry.libraryLocal), isFalse);
      expect(isNavigationEntryVisible(NavigationEntry.library), isTrue);
      expect(isNavigationEntryVisible(NavigationEntry.homeSearch), isTrue);

      final persisted =
          jsonDecode(File('${directory.path}/appdata.json').readAsStringSync())
              as Map<String, dynamic>;
      expect(persisted['settings'][navigationVisibilitySetting], {
        'home': false,
        'libraryLocal': false,
      });
    },
  );

  test('隐藏主入口或其子页时启动选项和实际落点一致', () async {
    appdata.settings['initialPage'] = StartupPage.categories.id;
    await setNavigationEntryVisible(NavigationEntry.exploreCategories, false);
    expect(availableStartupPages, isNot(contains(StartupPage.categories)));
    expect(availableStartupPages, contains(StartupPage.browse));
    expect(effectiveStartupPage, StartupPage.home);
    expect(appdata.settings['initialPage'], StartupPage.home.id);
    await setNavigationEntryVisible(NavigationEntry.home, false);
    expect(effectiveStartupPage, StartupPage.library);
    await setNavigationEntryVisible(NavigationEntry.libraryFavorites, false);
    expect(availableStartupPages, isNot(contains(StartupPage.favorites)));
    await setNavigationEntryVisible(NavigationEntry.libraryLocal, false);
    await setNavigationEntryVisible(
      NavigationEntry.libraryImageFavorites,
      false,
    );
    await setNavigationEntryVisible(NavigationEntry.libraryHistory, false);
    expect(effectiveStartupPage, StartupPage.browse);
    expect(historyEntryAvailable, isFalse);
    await setNavigationEntryVisible(NavigationEntry.explore, false);
    expect(availableStartupPages, isEmpty);
    expect(effectiveStartupPage, isNull);
    expect(startupPageTitle(effectiveStartupPage), 'Settings');
    appdata.settings['showHistoryNavigationEntry'] = true;
    expect(historyEntryAvailable, isTrue);
    expect(startupPageTitle(effectiveStartupPage), 'Reading Records');
  });

  testWidgets('appearance can persist the bottom-left Settings position', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: AppearanceSettings())),
    );
    await tester.pumpAndSettle();
    final position = find.byKey(const Key('settings-navigation-position'));
    await tester.ensureVisible(position);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: position, matching: find.text('Normal position')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Bottom left').hitTestable());
    await tester.pumpAndSettle();
    expect(settingsNavigationPosition, SettingsNavigationPosition.bottomLeft);
    await runWidgetIo(tester, () => appdata.saveData(false));
    final saved = jsonDecode(
      File('${directory.path}/appdata.json').readAsStringSync(),
    );
    expect(saved['settings']['settingsNavigationPosition'], 'bottomLeft');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'appearance route opens navigation controls and remains open when toggled',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: AppearanceSettings())),
      );
      await tester.pumpAndSettle();
      final settingsPosition = find.byKey(
        const Key('settings-navigation-position'),
      );
      await tester.scrollUntilVisible(settingsPosition, 300, maxScrolls: 20);
      await tester.pumpAndSettle();
      expect(settingsPosition, findsOneWidget);
      expect(
        find.byKey(const Key('show-history-navigation-entry')),
        findsOneWidget,
      );
      await tester.scrollUntilVisible(
        find.byKey(const Key('navigation-visibility-settings')),
        -300,
        maxScrolls: 20,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('navigation-visibility-settings')));
      await tester.pumpAndSettle();

      expect(find.byType(NavigationVisibilitySettings), findsOneWidget);
      expect(find.text('Always visible'), findsNothing);
      final homeSwitch = find.byKey(const ValueKey('navigation-entry-home'));
      expect(tester.widget<SwitchListTile>(homeSwitch).value, isTrue);
      await tester.tap(homeSwitch);
      await tester.pumpAndSettle();

      expect(find.byType(NavigationVisibilitySettings), findsOneWidget);
      expect(tester.widget<SwitchListTile>(homeSwitch).value, isFalse);
      expect(isNavigationEntryVisible(NavigationEntry.home), isFalse);
      expect(tester.takeException(), isNull);
    },
  );
}
