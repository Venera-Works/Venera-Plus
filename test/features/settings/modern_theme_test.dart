import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/settings/appearance.dart';
import 'package:venera_plus/features/settings/general.dart';
import 'package:venera_plus/features/settings/reader.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/eink_theme.dart';

import '../../widget_test_io.dart';

void main() {
  testWidgets('旧版设置默认经典，切换风格只保存到本机并可恢复原主题', (tester) async {
    final directory = Directory.systemTemp.createTempSync('venera-style-');
    App.dataPath = App.cachePath = directory.path;
    final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
    addTearDown(() {
      App.registerForceRebuild(() {});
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
          App.registerForceRebuild(() => setState(() {}));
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

  testWidgets('常规和阅读分组只在现代风格显示，切换阅读模式和窗口宽度保留动态选项', (tester) async {
    final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
    addTearDown(() => appdata.settings.replaceAll(previous));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    appdata.settings.replaceAll({
      'language': 'en-US',
      'autoReaderMode': false,
      'readerMode': 'galleryLeftToRight',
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
    await mount(const GeneralSettings(), classic);
    expect(find.byType(SettingsPanel), findsNothing);
    await mount(const GeneralSettings(), styled);
    final basics = find.ancestor(
      of: find.text('Language'),
      matching: find.byType(SettingsPanel),
    );
    expect(basics, findsOneWidget);
    expect(
      find.descendant(of: basics, matching: find.text('Startup Page')),
      findsOneWidget,
    );

    await mount(ReaderSettings(), styled);
    final mode = find.text('Gallery (Left to Right)');
    expect(
      find.ancestor(of: mode, matching: find.byType(DecoratedSliver)),
      findsOneWidget,
    );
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
    expect(
      find.ancestor(of: margins, matching: find.byType(DecoratedSliver)),
      findsOneWidget,
    );
    await mount(const ReaderSettings(), classic);
    expect(find.byType(DecoratedSliver), findsNothing);
    expect(margins, findsOneWidget);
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
      expect(theme.colorScheme.surface, isNot(theme.cardColor));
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
