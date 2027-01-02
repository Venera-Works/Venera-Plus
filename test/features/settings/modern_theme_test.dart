import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/app_shell/main_page.dart';
import 'package:venera_plus/features/settings/about.dart';
import 'package:venera_plus/features/settings/appearance.dart';
import 'package:venera_plus/features/settings/content_sources_page.dart';
import 'package:venera_plus/features/settings/general.dart';
import 'package:venera_plus/features/settings/reader.dart';
import 'package:venera_plus/features/settings/settings_page.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/eink_theme.dart';

import '../../widget_test_io.dart';

void main() {
  setUpAll(() async {
    // 让多个 Widget 测试的设置写入使用同一个真实异步队列。
    await appdata.waitForQueuedDataSaves();
  });

  testWidgets('现代设置整行打开行尾菜单，手机和分栏可切换并保存历史记录入口', (tester) async {
    final directory = Directory.systemTemp.createTempSync(
      'venera-select-tile-',
    );
    final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
    App.dataPath = App.cachePath = directory.path;
    appdata.settings.replaceAll({
      'language': 'en-US',
      'interfaceStyle': 'modern',
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 960);
    addTearDown(tester.view.reset);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      // 在真实异步区排空队列，后续用例不会依赖本用例已结束的模拟时钟。
      await runWidgetIo(tester, appdata.writeImplicitData);
      appdata.settings.replaceAll(previous);
      directory.deleteSync(recursive: true);
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: const ModernTheme().apply(ThemeData()),
        home: Scaffold(
          body: Builder(
            builder: (context) => Row(
              children: [
                SizedBox(
                  width: MediaQuery.sizeOf(context).width > 700 ? 280 : 0,
                ),
                Expanded(
                  child: Navigator(
                    onGenerateRoute: (_) => MaterialPageRoute<void>(
                      builder: (_) =>
                          const Material(child: AppearanceSettings()),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final position = find.byKey(const Key('settings-navigation-position'));
    final history = find.byKey(const Key('show-history-navigation-entry'));
    final options = find.byType(PopupMenuItem<int>);
    Finder arrow(Finder row) => find.descendant(
      of: row,
      matching: find.byIcon(Icons.keyboard_arrow_down),
    );
    void checkAnchor(Finder row) {
      expect(options, findsNWidgets(2));
      final anchor = tester.getRect(arrow(row));
      final first = tester.getRect(options.first);
      expect(first.right, closeTo(anchor.right, 4));
      expect(first.top, greaterThanOrEqualTo(anchor.bottom));
      expect(
        find.descendant(of: options, matching: find.byIcon(Icons.check)),
        findsOneWidget,
      );
    }

    for (final wide in [false, true]) {
      tester.view.physicalSize = Size(wide ? 1240 : 390, 960);
      await tester.pumpAndSettle();
      for (final row in [position, history]) {
        final title = row == position
            ? 'Settings position'
            : 'Show history entry';
        await tester.tap(find.text(title));
        await tester.pumpAndSettle();
        checkAnchor(row);
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();
        expect(options, findsNothing);
        final rect = tester.getRect(row);
        await tester.tapAt(Offset(rect.left + 8, rect.center.dy));
        await tester.pumpAndSettle();
        checkAnchor(row);
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();
        await tester.tap(arrow(row));
        await tester.pumpAndSettle();
        checkAnchor(row);
        if (row == history) {
          await tester.tap(wide ? options.first : options.last);
          await tester.pumpAndSettle();
          late bool success;
          await runWidgetIo(tester, () async {
            success = await appdata.waitForQueuedDataSaves();
          });
          expect(success, isTrue);
          final saved = jsonDecode(
            File('${directory.path}/appdata.json').readAsStringSync(),
          );
          expect(saved['settings']['showHistoryNavigationEntry'], !wide);
          expect(
            find.descendant(
              of: history,
              matching: find.text(wide ? 'Hide' : 'Show'),
            ),
            findsOneWidget,
          );
        } else {
          await tester.tapAt(const Offset(5, 5));
          await tester.pumpAndSettle();
        }
      }
    }
    await tester.tap(find.text('Settings position'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(390, 960);
    await tester.pumpAndSettle();
    checkAnchor(position);
    await tester.tap(options.last);
    await tester.pumpAndSettle();
    expect(appdata.settings['settingsNavigationPosition'], 'bottomLeft');
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧版设置默认经典，切换风格只保存到本机并可恢复原主题', (tester) async {
    final directory = Directory.systemTemp.createTempSync('venera-style-');
    App.dataPath = App.cachePath = directory.path;
    final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
    addTearDown(() async {
      App.registerForceRebuild(({bool themeOnly = false}) {});
      await runWidgetIo(tester, appdata.writeImplicitData);
      appdata.settings.replaceAll(previous);
      directory.deleteSync(recursive: true);
    });
    appdata.settings.replaceAll({
      'language': 'en-US',
      'theme_mode': 'dark',
      'color': 'green',
    });
    expect(appdata.settings['interfaceStyle'], 'classic');
    final source = ColorScheme.fromSeed(
      seedColor: Colors.green,
      brightness: Brightness.dark,
    );
    await tester.binding.setSurfaceSize(const Size(375, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) {
          App.registerForceRebuild(
            ({bool themeOnly = false}) => setState(() {}),
          );
          final modern = ModernTheme.forStyle(
            appdata.settings['interfaceStyle'],
          );
          final theme = ThemeData(
            colorScheme: modern?.colorScheme(source) ?? source,
          );
          return MaterialApp(
            theme: modern?.apply(theme) ?? theme,
            home: const Scaffold(body: AppearanceSettings()),
          );
        },
      ),
    );
    BuildContext appearance() =>
        tester.element(find.byType(AppearanceSettings));
    expect(appearance().modernTheme, isNull);
    expect(find.text('Classic'), findsOneWidget);

    Future<void> select(String current, String next) async {
      await tester.tap(find.text(current));
      await tester.pumpAndSettle();
      await tester.tap(find.text(next).hitTestable());
      await tester.pumpAndSettle();
      late bool saved;
      await runWidgetIo(tester, () async {
        saved = await appdata.waitForQueuedDataSaves();
      });
      expect(saved, isTrue);
    }

    Map<String, dynamic> saved(String name) => jsonDecode(
      File('${directory.path}/$name.json').readAsStringSync(),
    )['settings'];

    await select('Classic', 'Modern');
    expect(appearance().modernTheme, isNotNull);
    expect(appearance().colorScheme.brightness, Brightness.dark);
    expect(appearance().colorScheme.primary, source.primary);
    expect(saved('appdata')['interfaceStyle'], 'modern');
    expect(saved('syncdata'), isNot(contains('interfaceStyle')));
    appdata.applySyncSetting('interfaceStyle', 'classic');
    expect(appdata.settings['interfaceStyle'], 'modern');

    await tester.binding.setSurfaceSize(const Size(860, 740));
    await tester.pumpAndSettle();
    await select('Modern', 'Classic');
    expect(appearance().modernTheme, isNull);
    expect(appearance().colorScheme, source);
    final stored = saved('appdata');
    expect(stored['interfaceStyle'], 'classic');
    expect(stored['theme_mode'], 'dark');
    expect(stored['color'], 'green');
    expect(tester.takeException(), isNull);
  });

  for (final width in [390.0, 1240.0]) {
    testWidgets('设置中双向切换风格后可直接点击搜索并输入，宽度 $width', (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'venera-style-search-',
      );
      final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
      final implicit = Map<String, dynamic>.from(appdata.implicitData);
      final previousHandler = DataSync.debugDisableWindowCloseHandler;
      DataSync.resetForTesting();
      DataSync.debugDisableWindowCloseHandler = true;
      App.dataPath = App.cachePath = directory.path;
      appdata.settings.replaceAll({
        'language': 'en-US',
        'interfaceStyle': 'classic',
        'navigationVisibility': {
          'home': false,
          'library': false,
          'explore': false,
        },
      });
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 920);
      addTearDown(tester.view.reset);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        App.registerForceRebuild(({bool themeOnly = false}) {});
        await runWidgetIo(tester, appdata.writeImplicitData);
        DataSync.resetForTesting();
        DataSync.debugDisableWindowCloseHandler = previousHandler;
        appdata.settings.replaceAll(previous);
        appdata.implicitData = implicit;
        directory.deleteSync(recursive: true);
      });
      final base = ThemeData();
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) {
            App.registerForceRebuild(
              ({bool themeOnly = false}) => setState(() {}),
            );
            final modern = ModernTheme.forStyle(
              appdata.settings['interfaceStyle'],
            );
            return MaterialApp(
              navigatorKey: App.rootNavigatorKey,
              theme: modern?.apply(base) ?? base,
              home: const MainPage(),
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      final search = find.byWidgetPredicate(
        (widget) =>
            widget is TextField &&
            widget.decoration?.hintText == 'Search settings',
      );
      for (final (from, to) in [('Classic', 'Modern'), ('Modern', 'Classic')]) {
        if (find.byType(AppearanceSettings).evaluate().isEmpty) {
          await tester.tap(
            find.byKey(const ValueKey(SettingsDestination.appearance)),
          );
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text(from).hitTestable());
        await tester.pumpAndSettle();
        await tester.tap(find.text(to).hitTestable());
        await tester.pumpAndSettle();
        expect(appdata.settings['interfaceStyle'], to.toLowerCase());
        if (width < 720) {
          await tester.tap(find.byIcon(Icons.arrow_back).hitTestable());
          await tester.pumpAndSettle();
        }
        expect(tester.element(search).modernTheme != null, to == 'Modern');
        // tester.enterText 会主动请求焦点，必须先验证真实点击建立的输入连接。
        await tester.tap(search);
        await tester.pumpAndSettle();
        final editable = tester.widget<EditableText>(
          find.descendant(of: search, matching: find.byType(EditableText)),
        );
        expect(editable.focusNode.hasPrimaryFocus, isTrue);
        expect(tester.testTextInput.hasAnyClients, isTrue);
        expect(tester.testTextInput.isVisible, isTrue);
        tester.testTextInput.enterText('cacheLimit');
        await tester.pumpAndSettle();
        expect(find.text('Cache Limit').hitTestable(), findsOneWidget);
        await tester.tap(
          find.descendant(of: search, matching: find.byIcon(Icons.clear)),
        );
        await tester.pumpAndSettle();
        expect(editable.controller.text, isEmpty);
        expect(find.text('Cache Limit'), findsNothing);
        expect(tester.takeException(), isNull);
      }
    });
  }

  testWidgets('切换阅读模式、窗口宽度和界面风格后保留适用的设置项', (tester) async {
    final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
    addTearDown(() => appdata.settings.replaceAll(previous));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    appdata.settings.replaceAll({
      'language': 'en-US',
      'autoReaderMode': false,
      'readerMode': 'galleryLeftToRight',
      'readerScreenPicNumberForLandscape': 2,
      'readerScreenPicNumberForPortrait': 1,
      'splitDualPage': false,
    });
    const modern = ModernTheme();
    final colors = ColorScheme.fromSeed(seedColor: Colors.blue);
    final classic = ThemeData(colorScheme: colors);
    final styled = modern.apply(
      ThemeData(colorScheme: modern.colorScheme(colors)),
    );
    Future<void> mount(Widget page, ThemeData theme) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(body: page),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    await tester.binding.setSurfaceSize(const Size(375, 800));
    await mount(const GeneralSettings(), styled);
    expect(find.text('Language'), findsOneWidget);
    expect(find.text('Startup Page'), findsOneWidget);

    await mount(ReaderSettings(), styled);
    expect(find.text('Gallery (Left to Right)'), findsOneWidget);
    expect(find.text('Landscape images per screen'), findsOneWidget);
    expect(find.text('Side margins (each side)'), findsNothing);
    // 在原页面上更新排版偏好，不触发跨测试共用的磁盘写入队列。
    appdata.settings['readerMode'] = 'waterfallTopToBottom';
    await mount(ReaderSettings(), styled);
    expect(find.text('Waterfall (Top to Bottom)'), findsOneWidget);
    expect(find.text('Landscape images per screen'), findsNothing);
    final margins = find.text('Side margins (each side)');
    expect(margins, findsOneWidget);
    await tester.binding.setSurfaceSize(const Size(900, 800));
    await tester.pumpAndSettle();
    expect(margins, findsOneWidget);
    await mount(const ReaderSettings(), classic);
    expect(margins, findsOneWidget);
  });

  testWidgets('宽屏设置支持切换子页、返回并在切回经典风格后保留当前页面', (tester) async {
    DataSync.resetForTesting();
    DataSync.debugDisableWindowCloseHandler = true;
    addTearDown(DataSync.resetForTesting);
    final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
    addTearDown(() => appdata.settings.replaceAll(previous));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    appdata.settings.replaceAll({
      'language': 'en-US',
      'navigationVisibility': {
        'home': false,
        'library': false,
        'explore': false,
      },
    });
    await tester.binding.setSurfaceSize(const Size(1680, 1100));
    final classic = ThemeData();
    Future<void> mount(ThemeData theme) async {
      await tester.pumpWidget(
        MaterialApp(theme: theme, home: const MainPage()),
      );
      await tester.pumpAndSettle();
    }

    Future<void> select(SettingsDestination destination) async {
      final tile = find.byKey(ValueKey(destination));
      final list = find
          .descendant(
            of: find.byType(SettingsPage),
            matching: find.byType(ListView),
          )
          .first;
      await tester.scrollUntilVisible(
        tile,
        destination == SettingsDestination.about ? 320 : -320,
        scrollable: find
            .descendant(of: list, matching: find.byType(Scrollable))
            .first,
      );
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pumpAndSettle();
    }

    await mount(const ModernTheme().apply(classic));
    await select(SettingsDestination.about);
    final leftTitle = find.descendant(
      of: find.byType(SettingsPage),
      matching: find.text('Settings'),
    );
    expect(leftTitle, findsOneWidget);
    expect(find.byType(AboutSettings), findsOneWidget);
    expect(find.byTooltip('Search'), findsOneWidget);

    await select(SettingsDestination.sources);
    expect(find.byType(ContentSourcesPage), findsOneWidget);
    expect(find.byKey(const Key('add-content-source')), findsOneWidget);
    await select(SettingsDestination.appearance);
    await tester.tap(find.text('Navigation entry management'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('navigation-entry-home')), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    await select(SettingsDestination.about);
    await mount(classic);
    expect(leftTitle, findsNothing);
    expect(find.byType(AboutSettings), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('现代风格保持深浅主题的强调色，墨水屏仅将界面转为灰阶', () {
    const modern = ModernTheme();
    for (final brightness in Brightness.values) {
      final source = ColorScheme.fromSeed(
        seedColor: Colors.deepPurple,
        brightness: brightness,
      );
      final theme = modern.apply(
        ThemeData(colorScheme: modern.colorScheme(source)),
      );
      final gray = eInkTheme(theme);
      expect(theme.colorScheme.primary, source.primary);
      expect(gray.brightness, brightness);
      expect(gray.extension<ModernTheme>(), isNotNull);
      for (final color in [
        gray.colorScheme.primary,
        gray.cardColor,
        gray.inputDecorationTheme.fillColor!,
        gray.listTileTheme.subtitleTextStyle!.color!,
      ]) {
        expect(color.r, closeTo(color.g, 0.001));
        expect(color.g, closeTo(color.b, 0.001));
      }
    }
  });
}
