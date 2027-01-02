import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/app_shell/library_page.dart';
import 'package:venera_plus/app_shell/main_page.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/navigation_bar.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/sync/data_sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/modern_theme.dart';

import '../widget_test_io.dart';

void main() {
  // 在真实异步环境初始化共享写入队列，避免它归属首个 Widget 测试的模拟时钟。
  setUpAll(() async {
    await appdata.waitForQueuedDataSaves();
  });

  const modern = ModernTheme();
  final theme = modern.apply(
    ThemeData(
      colorScheme: modern.colorScheme(
        ColorScheme.fromSeed(seedColor: Colors.indigo),
      ),
    ),
  );

  testWidgets('现代按钮按住时仅缩放内容，保留点击区、圆角和键盘焦点提示', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Center(
            child: FilledButton(
              style: actionButtonStyle,
              onPressed: () {},
              child: const Text('确定'),
            ),
          ),
        ),
      ),
    );
    final button = find.byType(FilledButton);
    final bounds = tester.getRect(button);
    final ink = tester.widget<InkWell>(
      find.descendant(of: button, matching: find.byType(InkWell)),
    );
    expect(ink.splashFactory, NoSplash.splashFactory);
    expect(
      ink.overlayColor!.resolve({WidgetState.pressed}),
      Colors.transparent,
    );
    expect(ink.overlayColor!.resolve({WidgetState.focused})!.a, greaterThan(0));
    final surface = tester.widget<Material>(
      find.descendant(of: button, matching: find.byType(Material)),
    );
    expect(surface.shape, ink.customBorder);
    expect(
      (surface.shape! as RoundedRectangleBorder).borderRadius,
      BorderRadius.circular(modern.controlRadius),
    );
    final scale = find.descendant(
      of: button,
      matching: find.byType(AnimatedScale),
    );
    final gesture = await tester.startGesture(bounds.center);
    await tester.pump(kPressTimeout);
    await tester.pump(ModernTheme.press);
    expect(tester.widget<AnimatedScale>(scale).scale, 0.98);
    expect(tester.getRect(button), bounds);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.widget<AnimatedScale>(scale).scale, 1);
  });

  testWidgets('现代书库四栏按宽度均分，窗口变窄和字号放大后选中项完整可见', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = TabController(length: 4, vsync: tester);
    addTearDown(controller.dispose);
    const labels = ['漫画收藏', '本地漫画', '单页收藏', '阅读记录'];
    Future<void> mount(double width, double scale) async {
      tester.view.physicalSize = Size(width, 640);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: AppTabBar(
                controller: controller,
                tabs: [for (final label in labels) Tab(text: label)],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    final bar = find.byType(AppTabBar);
    final viewport = find.descendant(
      of: bar,
      matching: find.byType(Scrollable),
    );
    void checkVisible(String label) {
      final inside = tester.getRect(bar).deflate(4);
      final text = tester.getRect(find.text(label));
      expect(text.left, greaterThanOrEqualTo(inside.left));
      expect(text.right, lessThanOrEqualTo(inside.right));
      expect(find.text(label).hitTestable(), findsOneWidget);
    }

    for (final width in [390.0, 360.0, 320.0]) {
      await mount(width, 1);
      final slot = (tester.getSize(bar).width - 8) / labels.length;
      for (final (i, label) in labels.indexed) {
        checkVisible(label);
        expect(
          tester.getCenter(find.text(label)).dx,
          closeTo(tester.getTopLeft(bar).dx + 4 + slot * (i + .5), 1),
        );
      }
    }
    await tester.tap(find.text(labels.last));
    await tester.pumpAndSettle();
    expect(controller.index, 3);
    for (final scale in [1.0, 1.6]) {
      await mount(280, scale);
      checkVisible(labels.last);
    }
    final scroll = tester.state<ScrollableState>(viewport).position;
    expect(scroll.pixels, greaterThan(0));
    expect(scroll.pixels, closeTo(scroll.maxScrollExtent, 1));
    final surface = tester.widget<Material>(
      find.descendant(of: bar, matching: find.byType(Material)).first,
    );
    expect(surface.shape, isA<StadiumBorder>());
    expect(surface.clipBehavior, Clip.antiAlias);
    controller.animateTo(0);
    await tester.pumpAndSettle();
    checkVisible(labels.first);
    expect(scroll.pixels, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('现代导航覆盖完整视口，漫画可从栏后滚过且首尾与滑块始终能操作', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    int? tapped;
    var actions = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(padding: const EdgeInsets.only(top: 30, bottom: 24)),
          child: child!,
        ),
        home: NaviPane(
          navigatorKey: GlobalKey<NavigatorState>(),
          observer: NaviObserver(),
          paneItems: [
            PaneItemEntry(
              label: 'Home',
              icon: Icons.home_outlined,
              activeIcon: Icons.home,
            ),
            PaneItemEntry(
              label: 'Library',
              icon: Icons.local_library_outlined,
              activeIcon: Icons.local_library,
            ),
          ],
          paneActions: [
            IconButton(
              icon: const Icon(Icons.search),
              onPressed: () => actions++,
            ),
          ],
          pageBuilder: (_) => Scaffold(
            body: AppScrollBar(
              controller: scroll,
              child: SmoothCustomScrollView(
                controller: scroll,
                slivers: [
                  SliverFixedExtentList.builder(
                    itemExtent: 100,
                    itemCount: 40,
                    itemBuilder: (_, i) => GestureDetector(
                      key: ValueKey('row-$i'),
                      behavior: HitTestBehavior.opaque,
                      onTap: () => tapped = i,
                      child: Text('Comic $i'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final view = find.byType(CustomScrollView);
    final dock = find.byType(ModernNavigationBar);
    final first = find.byKey(const ValueKey('row-0'));
    final thumb = find.byKey(const ValueKey('modern-scroll-thumb'));
    expect(tester.getRect(view), const Rect.fromLTWH(0, 0, 390, 800));
    expect(
      tester.getTopLeft(first).dy,
      greaterThan(tester.getBottomLeft(find.byIcon(Icons.search)).dy),
    );
    await tester.tap(first);
    expect(tapped, 0);
    scroll.jumpTo(65);
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(first).dy,
      lessThan(tester.getCenter(find.byIcon(Icons.search)).dy),
    );
    expect(
      tester.getBottomLeft(find.byKey(const ValueKey('row-7'))).dy,
      greaterThan(tester.getCenter(dock).dy),
    );
    tapped = null;
    await tester.tap(find.byIcon(Icons.search));
    expect(actions, 1);
    expect(tapped, isNull);
    await tester.tapAt(
      Offset(180, tester.getCenter(find.byIcon(Icons.search)).dy),
    );
    expect(tapped, isNull);
    expect(find.byIcon(Icons.arrow_drop_up), findsNothing);
    expect(tester.getTopLeft(thumb).dy, greaterThan(80));
    final beforeWheel = scroll.offset;
    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        position: tester.getCenter(thumb),
        scrollDelta: const Offset(0, 40),
      ),
    );
    await tester.pumpAndSettle();
    expect(scroll.offset, closeTo(beforeWheel + 40, 1));
    await tester.drag(thumb, const Offset(0, 680));
    await tester.pumpAndSettle();
    expect(scroll.offset, closeTo(scroll.position.maxScrollExtent, 1));
    final last = find.byKey(const ValueKey('row-39'));
    expect(
      tester.getBottomLeft(last).dy,
      lessThanOrEqualTo(tester.getTopLeft(dock).dy),
    );
    expect(
      tester.getBottomLeft(thumb).dy,
      lessThan(tester.getTopLeft(dock).dy),
    );
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    await tester.tapAt(tester.getCenter(thumb));
    expect(tapped, 39);
  });

  testWidgets('现代书库收起分栏后，漫画滚到吸顶栏后方，首尾与多选仍可操作', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 760);
    addTearDown(tester.view.reset);
    final settings = Map<String, dynamic>.from(appdata.toJson()['settings']);
    final implicit = Map<String, dynamic>.from(appdata.implicitData);
    final previous = HistoryManager.cache;
    final history = _LibraryHistory();
    HistoryManager.cache = history;
    final directory = Directory.systemTemp.createTempSync(
      'venera-modern-library-',
    );
    App.dataPath = App.cachePath = directory.path;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await runWidgetIo(tester, appdata.writeImplicitData);
      HistoryManager.cache = previous;
      history.dispose();
      appdata.settings.replaceAll(settings);
      appdata.implicitData = implicit;
      directory.deleteSync(recursive: true);
    });
    appdata.settings.replaceAll({
      'language': 'en-US',
      'interfaceStyle': 'modern',
      'navigationVisibility': {
        'libraryFavorites': false,
        'libraryLocal': false,
        'libraryImageFavorites': false,
      },
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(padding: const EdgeInsets.only(top: 24, bottom: 16)),
          child: child!,
        ),
        home: NaviPane(
          navigatorKey: GlobalKey<NavigatorState>(),
          observer: NaviObserver(),
          paneItems: [
            PaneItemEntry(
              label: 'Library',
              icon: Icons.local_library_outlined,
              activeIcon: Icons.local_library,
            ),
          ],
          paneActions: [
            IconButton(icon: const Icon(Icons.search), onPressed: () {}),
          ],
          pageBuilder: (_) => const LibraryPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final tabs = find.byType(AppTabBar);
    final select = find.byTooltip('Multi-Select');
    final search = find.byIcon(Icons.search);
    final nested = tester.state<NestedScrollViewState>(
      find.byType(NestedScrollView),
    );
    Finder comic(int index) => find.byWidgetPredicate(
      (widget) => widget is ComicTile && widget.comic.id == 'item-$index',
    );
    expect(
      tester.getTopLeft(tabs).dy,
      greaterThan(tester.getBottomLeft(search).dy),
    );
    expect(
      tester.getTopLeft(select).dy,
      greaterThan(tester.getBottomLeft(tabs).dy),
    );
    expect(
      tester.getTopLeft(comic(0)).dy,
      greaterThan(tester.getBottomLeft(select).dy),
    );
    expect(comic(0).hitTestable(), findsOneWidget);
    await tester.dragFrom(const Offset(180, 460), const Offset(0, -210));
    await tester.pumpAndSettle();
    expect(tabs.hitTestable(), findsNothing);
    expect(
      tester.getTopLeft(select).dy,
      greaterThan(tester.getBottomLeft(search).dy),
    );
    expect(
      tester.getTopLeft(comic(0)).dy,
      lessThan(tester.getCenter(search).dy),
    );
    await tester.tap(select);
    await tester.pumpAndSettle();
    nested.innerController.jumpTo(
      nested.innerController.position.maxScrollExtent,
    );
    await tester.pumpAndSettle();
    final last = comic(29);
    expect(
      tester.getBottomLeft(last).dy,
      lessThanOrEqualTo(tester.getTopLeft(find.byType(ModernNavigationBar)).dy),
    );
    await tester.tap(last);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: find.byType(SliverAppbar), matching: find.text('1')),
      findsOneWidget,
    );
    nested.outerController.jumpTo(0);
    await tester.pumpAndSettle();
    expect(tabs.hitTestable(), findsOneWidget);
    expect(comic(0).hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final reduced in [false, true]) {
    testWidgets('现代底栏快速切换保留输入，隐藏页立即停止交互，减少动效=$reduced', (tester) async {
      final saved = Map<String, dynamic>.from(appdata.toJson()['settings']);
      final implicit = Map<String, dynamic>.from(appdata.implicitData);
      final directory = Directory.systemTemp.createTempSync(
        'venera-modern-nav-',
      );
      App.dataPath = App.cachePath = directory.path;
      final previousHistory = HistoryManager.cache;
      final history = _LibraryHistory();
      HistoryManager.cache = history;
      final previous = DataSync.debugDisableWindowCloseHandler;
      DataSync.resetForTesting();
      DataSync.debugDisableWindowCloseHandler = true;
      addTearDown(() {
        HistoryManager.cache = previousHistory;
        history.dispose();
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

class _LibraryHistory extends HistoryManager {
  _LibraryHistory() : super.create();

  @override
  List<History> getAll() => List.generate(
    30,
    (index) => History.fromMap({
      'id': 'item-$index',
      'type': 0,
      'title': 'Story $index',
      'ep': 1,
      'page': 1,
      'time': 1234,
    }),
  );
}
