import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/navigation_bar.dart';
import 'package:venera_plus/components/window_frame.dart';
import 'package:venera_plus/foundation/modern_theme.dart';
import 'package:venera_plus/main.dart' show androidStatusBarPadding;

void main() {
  test('Android 状态栏兜底只修正异常的顶部边距', () {
    const data = MediaQueryData(
      padding: EdgeInsets.fromLTRB(18, 0, 24, 0),
      viewPadding: EdgeInsets.fromLTRB(18, 0, 24, 48),
      viewInsets: EdgeInsets.only(bottom: 180),
      systemGestureInsets: EdgeInsets.fromLTRB(12, 0, 12, 28),
    );
    for (final top in [0.0, 240.0]) {
      final corrected = androidStatusBarPadding(
        data.copyWith(viewPadding: data.viewPadding.copyWith(top: top)),
      );
      expect(corrected.padding, const EdgeInsets.fromLTRB(18, 15, 24, 0));
      expect(corrected.viewPadding, const EdgeInsets.fromLTRB(18, 15, 24, 48));
      expect(corrected.viewInsets, data.viewInsets);
      expect(corrected.systemGestureInsets, data.systemGestureInsets);
    }

    final normal = data.copyWith(
      viewPadding: data.viewPadding.copyWith(top: 24),
    );
    expect(androidStatusBarPadding(normal), same(normal));
  });

  testWidgets('主导航侧栏移出屏幕后不参与焦点遍历，重新展开恢复', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: NaviPane(
          paneItems: [
            PaneItemEntry(
              label: 'Home',
              icon: Icons.home_outlined,
              activeIcon: Icons.home,
            ),
            PaneItemEntry(
              label: 'Library',
              icon: Icons.book_outlined,
              activeIcon: Icons.book,
            ),
          ],
          paneActions: const [],
          pageBuilder: (_) => const SizedBox.shrink(),
          observer: NaviObserver(),
          navigatorKey: GlobalKey<NavigatorState>(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final icon = find.descendant(
      of: find.byType(SingleChildScrollView),
      matching: find.byIcon(Icons.home),
    );
    for (final width in [390.0, 880.0, 1400.0, 390.0]) {
      tester.view.physicalSize = Size(width, 800);
      await tester.pumpAndSettle();
      final node = Focus.of(tester.element(icon));
      final visible = width > 390;
      expect(node.canRequestFocus, visible);
      expect(node.enclosingScope!.traversalDescendants.contains(node), visible);
      node.requestFocus();
      await tester.pump();
      expect(node.hasFocus, visible);
    }
  });

  testWidgets('现代侧栏收放和全屏切换保留所选标签、子路由及手动收起状态', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    const channel = MethodChannel('window_manager');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => false,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    final navigator = GlobalKey<NavigatorState>();
    final changed = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: const ModernTheme().apply(ThemeData()),
        builder: (_, child) => WindowFrame(child!),
        home: NaviPane(
          paneItems: [
            PaneItemEntry(
              label: '主页',
              icon: Icons.home_outlined,
              activeIcon: Icons.home,
            ),
            PaneItemEntry(
              label: '书库',
              icon: Icons.book_outlined,
              activeIcon: Icons.book,
            ),
          ],
          paneActions: const [],
          onPageChanged: changed.add,
          pageBuilder: (index) => Center(child: Text('标签 $index')),
          observer: NaviObserver(),
          navigatorKey: navigator,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final pane = tester.state<NaviPaneState>(find.byType(NaviPane));
    final brand = find.byKey(const Key('window-sidebar-toggle'));
    final fullScreenButton = find.byKey(const Key('fullscreen-sidebar-toggle'));
    double width() => tester.getTopLeft(find.byKey(navigator)).dx;
    final expanded = width();
    await tester.tap(find.byIcon(Icons.book_outlined));
    await tester.pumpAndSettle();
    expect(find.text('标签 1'), findsOneWidget);
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Center(child: Text('子页'))),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(brand);
    await tester.pumpAndSettle();
    final collapsed = width();
    expect(collapsed, inExclusiveRange(0, expanded));
    expect(fullScreenButton, findsNothing);
    for (final size in [880.0, 520.0, 1440.0]) {
      tester.view.physicalSize = Size(size, 900);
      await tester.pumpAndSettle();
      expect(width(), size == 520 ? 0 : collapsed);
      expect(find.text('子页'), findsOneWidget);
    }
    WindowFrame.of(navigator.currentContext!).setWindowFrame(false);
    await tester.pumpAndSettle();
    expect(brand, findsNothing);
    expect(fullScreenButton.hitTestable(), findsOneWidget);
    expect(
      tester.getBottomLeft(fullScreenButton).dy,
      lessThanOrEqualTo(tester.getTopLeft(find.byIcon(Icons.home_outlined)).dy),
    );
    for (final expected in [expanded, collapsed, expanded]) {
      await tester.tap(fullScreenButton);
      await tester.pumpAndSettle();
      expect(width(), expected);
      expect(find.text('子页'), findsOneWidget);
    }
    WindowFrame.of(navigator.currentContext!).setWindowFrame(true);
    await tester.pumpAndSettle();
    expect(brand.hitTestable(), findsOneWidget);
    expect(fullScreenButton, findsNothing);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text('标签 1'), findsOneWidget);
    expect(pane.currentPage, 1);
    expect(changed, [1]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows 最小化恢复时侧栏直接就位，正常调整宽度仍有动画', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    const content = ValueKey('content');
    final minimized = ValueNotifier(false);
    addTearDown(minimized.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder(
          valueListenable: minimized,
          builder: (context, isMinimized, child) {
            final data = MediaQuery.of(context);
            // 模拟 150% 缩放下的最小化尺寸，内容区仍保留原来的布局约束。
            return MediaQuery(
              data: isMinimized
                  ? data.copyWith(size: const Size(221 / 1.5, 30 / 1.5))
                  : data,
              child: child!,
            );
          },
          child: NaviPane(
            paneItems: [
              PaneItemEntry(
                label: '书库',
                icon: Icons.book_outlined,
                activeIcon: Icons.book,
              ),
            ],
            paneActions: const [],
            pageBuilder: (_) => const SizedBox.expand(key: content),
            observer: NaviObserver(),
            navigatorKey: GlobalKey<NavigatorState>(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final pane = tester.state<NaviPaneState>(find.byType(NaviPane));
    double contentLeft() => tester.getTopLeft(find.byKey(content)).dx;
    final expanded = contentLeft();
    late final double collapsed;

    for (final maximize in [false, true]) {
      final before = contentLeft();
      pane.onWindowMinimize();
      minimized.value = true;
      await tester.pumpAndSettle();
      expect(contentLeft(), before);

      minimized.value = false;
      tester.view.physicalSize = Size(maximize ? 1440 : 880, 900);
      if (maximize) {
        pane.onWindowMaximize();
      } else {
        pane.onWindowRestore();
      }
      await tester.pump();
      if (maximize) {
        expect(contentLeft(), expanded);
      } else {
        collapsed = contentLeft();
        expect(collapsed, inExclusiveRange(0, expanded));
      }
      expect(pane.controller.isAnimating, isFalse);
    }

    tester.view.physicalSize = const Size(880, 900);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(contentLeft(), inExclusiveRange(collapsed, expanded));
    await tester.pumpAndSettle();
    expect(contentLeft(), collapsed);
  });

  testWidgets('桌面侧栏首项避开标题栏，隐藏标题栏后收回留白', (tester) async {
    const titleBarHeight = 36.0;
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: titleBarHeight);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);

    final changed = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: NaviPane(
          initialPage: 1,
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
          paneActions: const [],
          pageBuilder: (_) => const SizedBox.shrink(),
          observer: NaviObserver(),
          navigatorKey: GlobalKey<NavigatorState>(),
          onPageChanged: changed.add,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final home = find.ancestor(
      of: find.text('Home'),
      matching: find.byType(ClickInkWell),
    );
    await tester.tap(home);
    await tester.pumpAndSettle();
    expect(changed, [0]);
    final top = tester.getTopLeft(home).dy;
    expect(top, greaterThanOrEqualTo(titleBarHeight));

    tester.view.resetPadding();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(home).dy, top - titleBarHeight);
  });

  for (final width in [880.0, 1400.0]) {
    testWidgets('矮窗口的侧栏四个入口都可在安全区内点击 ($width)', (tester) async {
      const height = 180.0;
      const insets = EdgeInsets.fromLTRB(30, 15, 44, 48);
      tester.view.physicalSize = Size(width, height);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final changed = <int>[];
      final navigatorKey = GlobalKey<NavigatorState>();
      final observer = NaviObserver();
      const items = {
        'Home': Icons.home,
        'Library': Icons.local_library,
        'Explore': Icons.explore,
        'Settings': Icons.settings,
      };
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: androidStatusBarPadding(
              MediaQuery.of(context).copyWith(
                padding: insets.copyWith(top: 0),
                viewPadding: insets.copyWith(top: 0),
                textScaler: const TextScaler.linear(2.5),
              ),
            ),
            child: child!,
          ),
          home: NaviPane(
            paneItems: [
              for (final item in items.entries)
                PaneItemEntry(
                  label: item.key,
                  icon: item.value,
                  activeIcon: item.value,
                ),
            ],
            paneActions: const [],
            pageBuilder: (_) => const SizedBox.shrink(),
            observer: observer,
            navigatorKey: navigatorKey,
            onPageChanged: changed.add,
          ),
        ),
      );
      await tester.pumpAndSettle();

      Finder entry(IconData icon) => find.ancestor(
        of: find.byIcon(icon),
        matching: find.byType(ClickInkWell),
      );

      expect(entry(Icons.settings).hitTestable(), findsNothing);
      for (final icon in items.values) {
        final item = entry(icon);
        await tester.ensureVisible(item);
        await tester.pumpAndSettle();
        final rect = tester.getRect(item);
        expect(rect.left, greaterThanOrEqualTo(insets.left));
        expect(rect.top, greaterThanOrEqualTo(insets.top));
        expect(rect.bottom, lessThanOrEqualTo(height - insets.bottom));
        expect(item.hitTestable(), findsOneWidget);
        await tester.tap(item);
        await tester.pumpAndSettle();
      }
      expect(changed, [1, 2, 3]);
      expect(tester.takeException(), isNull);
    });
  }
}
