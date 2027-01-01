import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/navigation_bar.dart';

void main() {
  testWidgets('E-Ink main navigation updates its indicator in one frame', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final disabled = ValueNotifier(true);
    addTearDown(disabled.dispose);
    final navigation = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => AnimationPolicy(
          listenable: disabled,
          animationsDisabled: () => disabled.value,
          child: child!,
        ),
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
          pageBuilder: (index) => Center(child: Text('Destination $index')),
          observer: NaviObserver(),
          navigatorKey: navigation,
        ),
      ),
    );
    await tester.pumpAndSettle();

    double indicatorWidth(IconData icon) {
      final ancestors = find.ancestor(
        of: find.byIcon(icon).hitTestable(),
        matching: find.byType(Container),
      );
      final widths = ancestors
          .evaluate()
          .where((element) {
            final widget = element.widget as Container;
            return widget.constraints?.maxHeight == 28;
          })
          .map(
            (element) => tester.getSize(find.byWidget(element.widget)).width,
          );
      return widths.reduce((a, b) => a < b ? a : b);
    }

    expect(indicatorWidth(Icons.book_outlined), 32);
    await tester.tap(find.byIcon(Icons.book_outlined).hitTestable());
    await tester.pump();
    expect(find.text('Destination 1'), findsOneWidget);
    expect(indicatorWidth(Icons.book), 64);
    expect(indicatorWidth(Icons.home_outlined), 32);

    tester.view.physicalSize = const Size(1440, 844);
    await tester.pump();
    final pane = tester.state<NaviPaneState>(find.byType(NaviPane));
    expect(pane.controller.value, 3);
    expect(pane.controller.isAnimating, isFalse);
    expect(tester.takeException(), isNull);

    disabled.value = false;
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.home_outlined).hitTestable());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(indicatorWidth(Icons.home), greaterThan(32));
    expect(indicatorWidth(Icons.home), lessThan(64));
    await tester.pumpAndSettle();
    expect(indicatorWidth(Icons.home), 64);
    expect(tester.takeException(), isNull);
  });
}
