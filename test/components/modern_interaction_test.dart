import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/app_shell/main_page.dart';
import 'package:venera_plus/components/navigation_bar.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/features/sync/data_sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/modern_theme.dart';

import '../widget_test_io.dart';

void main() {
  const modern = ModernTheme();
  final theme = modern.apply(
    ThemeData(
      colorScheme: modern.colorScheme(
        ColorScheme.fromSeed(seedColor: Colors.indigo),
      ),
    ),
  );

  for (final reduced in [false, true]) {
    testWidgets('现代底栏快速切换保留输入，隐藏页立即停止交互，减少动效=$reduced', (tester) async {
      final saved = Map<String, dynamic>.from(appdata.toJson()['settings']);
      final implicit = Map<String, dynamic>.from(appdata.implicitData);
      final directory = Directory.systemTemp.createTempSync(
        'venera-modern-nav-',
      );
      App.dataPath = App.cachePath = directory.path;
      final previous = DataSync.debugDisableWindowCloseHandler;
      DataSync.resetForTesting();
      DataSync.debugDisableWindowCloseHandler = true;
      addTearDown(() {
        appdata.settings.replaceAll(saved);
        appdata.implicitData = implicit;
        DataSync.resetForTesting();
        DataSync.debugDisableWindowCloseHandler = previous;
        directory.deleteSync(recursive: true);
      });
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 700);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      const hidden = {
        'home': false,
        'explore': false,
        'libraryFavorites': false,
        'libraryLocal': false,
        'libraryImageFavorites': false,
        'libraryHistory': false,
      };
      appdata.settings.replaceAll({
        'language': 'en-US',
        'interfaceStyle': 'modern',
        'initialPage': 'library',
        'navigationVisibility': hidden,
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: reduced,
              padding: const EdgeInsets.only(bottom: 24),
            ),
            child: child!,
          ),
          home: const MainPage(),
        ),
      );
      await tester.pumpAndSettle();
      await runWidgetIo(tester, appdata.writeImplicitData);
      final dock = find.byType(ModernNavigationBar);
      final pane = tester.state<NaviPaneState>(find.byType(NaviPane));
      Finder button(String title) =>
          find.descendant(of: dock, matching: find.byTooltip(title));
      expect(tester.getBottomLeft(dock).dy, lessThanOrEqualTo(676));
      expect(pane.currentPage, 1);
      await tester.tap(button('Settings'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'cache');
      await tester.pump();
      await tester.tap(button('Library'));
      await tester.pump();
      expect(pane.currentPage, 1);
      expect(find.byType(TextField).hitTestable(), findsNothing);
      expect(find.byType(TextField), reduced ? findsNothing : findsOneWidget);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(button('Settings'));
      await tester.pump(const Duration(milliseconds: 30));
      await tester.tap(button('Library'));
      await tester.pumpAndSettle();
      expect(tester.widget<ModernNavigationBar>(dock).selectedIndex, 0);
      expect(find.byType(TextField), findsNothing);
      appdata.settings['navigationVisibility'] = {...hidden, 'library': false};
      await tester.pumpAndSettle();
      expect(pane.currentPage, 3);
      expect(button('Library'), findsNothing);
      expect(find.text('cache'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final independent in [false, true]) {
    testWidgets('窄屏面板可在两档高度间拖动，宽屏经侧栏返回选择，独立列表=$independent', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      const key = ValueKey('content');
      int? choice;
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: TextButton(
                  onPressed: () async {
                    choice = await showAdaptivePanel<int>(
                      context,
                      independentScroll: independent,
                      builder: (panel, scroll) => ListView.builder(
                        key: key,
                        controller: independent ? null : scroll,
                        itemCount: 32,
                        itemBuilder: (context, index) => ListTile(
                          title: Text('item $index'),
                          onTap: () => Navigator.pop(panel, index),
                        ),
                      ),
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final list = find.byKey(key);
      final half = tester.getSize(list).height;
      expect(half, inInclusiveRange(380, 460));
      await tester.dragFrom(
        tester.getTopLeft(list) + const Offset(140, -16),
        const Offset(0, -245),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(list).height, greaterThan(half + 200));
      await tester.timedDragFrom(
        tester.getTopLeft(list) + const Offset(140, -16),
        const Offset(0, 220),
        const Duration(milliseconds: 700),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(list).height, closeTo(half, 1));
      await tester.tap(find.text('item 1'));
      await tester.pumpAndSettle();
      expect(choice, 1);
      tester.view.physicalSize = const Size(960, 720);
      await tester.pumpAndSettle();
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.byType(DraggableScrollableSheet), findsNothing);
      expect(tester.getSize(list).width, 460);
      expect(tester.getTopRight(list).dx, 960);
      await tester.tap(find.text('item 2'));
      await tester.pumpAndSettle();
      expect(choice, 2);
      expect(tester.takeException(), isNull);
    });
  }
}
