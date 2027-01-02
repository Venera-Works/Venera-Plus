import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/navigation_bar.dart';
import 'package:venera_plus/foundation/app_page_route.dart';
import 'package:venera_plus/foundation/modern_theme.dart';

const _labels = ['Home', 'Library', 'Explore', 'Settings', 'Reading Records'];
const _icons = [
  Icons.home,
  Icons.book,
  Icons.explore,
  Icons.settings,
  Icons.history,
];

class _NavigationHarness {
  _NavigationHarness({
    required List<int> visiblePages,
    List<int> footerPages = const [],
    this.initialPage = 0,
    this.safePadding = EdgeInsets.zero,
    this.textScale = 1,
  }) : visiblePages = ValueNotifier(visiblePages),
       footerPages = ValueNotifier(footerPages);

  final ValueNotifier<List<int>> visiblePages;
  final ValueNotifier<List<int>> footerPages;
  final int initialPage;
  final EdgeInsets safePadding;
  final double textScale;
  final key = GlobalKey<NaviPaneState>();
  final navigatorKey = GlobalKey<NavigatorState>();
  final observer = NaviObserver();
  final selectedPages = <int>[];

  Future<void> mount(WidgetTester tester, {bool modern = false}) async {
    addTearDown(visiblePages.dispose);
    addTearDown(footerPages.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: modern ? const ModernTheme().apply(ThemeData()) : null,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            padding: safePadding,
            textScaler: TextScaler.linear(textScale),
          ),
          child: child!,
        ),
        home: ListenableBuilder(
          listenable: Listenable.merge([visiblePages, footerPages]),
          builder: (context, _) => NaviPane(
            key: key,
            pageIds: visiblePages.value,
            footerPageIds: footerPages.value,
            initialPage: initialPage,
            paneItems: [
              for (final page in visiblePages.value)
                PaneItemEntry(
                  label: _labels[page],
                  icon: _icons[page],
                  activeIcon: _icons[page],
                ),
            ],
            paneActions: const [],
            pageBuilder: (page) => Center(
              key: ValueKey('destination_$page'),
              child: Text('Content for ${_labels[page]}'),
            ),
            onPageChanged: selectedPages.add,
            observer: observer,
            navigatorKey: navigatorKey,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }
}

class _SettingsDetail extends StatefulWidget {
  const _SettingsDetail({super.key});

  @override
  State<_SettingsDetail> createState() => _SettingsDetailState();
}

class _SettingsDetailState extends State<_SettingsDetail> {
  var changes = 0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Navigation visibility')),
      body: Center(
        child: FilledButton(
          onPressed: () => setState(() => changes++),
          child: Text('Changed $changes entries'),
        ),
      ),
    );
  }
}

void main() {
  testWidgets('filtered navigation keeps canonical page IDs and fallback', (
    tester,
  ) async {
    final harness = _NavigationHarness(
      visiblePages: [0, 1, 2, 3],
      initialPage: 2,
    );
    await harness.mount(tester);
    expect(harness.key.currentState!.currentPage, 2);

    harness.visiblePages.value = [1, 3];
    await tester.pumpAndSettle();
    expect(harness.key.currentState!.currentPage, 1);
    expect(harness.selectedPages, [1]);
    expect(find.byKey(const ValueKey('destination_1')), findsOneWidget);

    await tester.tap(find.byIcon(Icons.settings).hitTestable().last);
    await tester.pumpAndSettle();
    expect(harness.key.currentState!.currentPage, 3);
    expect(harness.selectedPages, [1, 3]);
    expect(find.byKey(const ValueKey('destination_3')), findsOneWidget);

    harness.key.currentState!.updatePage(2);
    await tester.pumpAndSettle();
    expect(harness.key.currentState!.currentPage, 1);
    expect(harness.selectedPages, [1, 3, 1]);
    expect(find.byKey(const ValueKey('destination_2')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings alone works in bottom and wide side navigation', (
    tester,
  ) async {
    final harness = _NavigationHarness(visiblePages: [3]);
    await harness.mount(tester);
    expect(harness.key.currentState!.currentPage, 3);
    expect(find.byKey(const ValueKey('destination_3')), findsOneWidget);
    expect(find.text('Home'), findsNothing);
    expect(find.text('Library'), findsNothing);
    expect(find.text('Explore'), findsNothing);
    await tester.tap(find.byIcon(Icons.settings).hitTestable().last);
    await tester.pumpAndSettle();

    tester.view.physicalSize = const Size(1440, 900);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.settings).hitTestable().first);
    await tester.pumpAndSettle();
    expect(harness.key.currentState!.currentPage, 3);
    expect(find.byKey(const ValueKey('destination_3')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('visibility updates preserve the open Settings detail route', (
    tester,
  ) async {
    final harness = _NavigationHarness(
      visiblePages: [0, 1, 2, 3],
      initialPage: 3,
    );
    await harness.mount(tester);
    final detailKey = GlobalKey<_SettingsDetailState>();
    final detailRoute = AppPageRoute<void>(
      builder: (_) => _SettingsDetail(key: detailKey),
    );
    harness.navigatorKey.currentState!.push(detailRoute);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Changed 0 entries'));
    await tester.pump();
    final detailState = detailKey.currentState;
    expect(find.text('Changed 1 entries'), findsOneWidget);

    harness.visiblePages.value = [0, 1, 2, 4, 3];
    harness.footerPages.value = [4, 3];
    await tester.pumpAndSettle();
    expect(detailRoute.isCurrent, isTrue);
    expect(detailKey.currentState, same(detailState));
    expect(find.text('Changed 1 entries'), findsOneWidget);

    harness.visiblePages.value = [3];
    harness.footerPages.value = [3];
    await tester.pumpAndSettle();
    expect(harness.key.currentState!.currentPage, 3);
    expect(detailRoute.isCurrent, isTrue);
    expect(harness.observer.routes, hasLength(2));
    expect(detailKey.currentState, same(detailState));
    expect(find.text('Changed 1 entries'), findsOneWidget);

    harness.visiblePages.value = [0, 3];
    harness.footerPages.value = [];
    await tester.pumpAndSettle();
    expect(detailRoute.isCurrent, isTrue);
    expect(detailKey.currentState, same(detailState));
    harness.navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    expect(harness.key.currentState!.currentPage, 3);
    expect(find.byKey(const ValueKey('destination_3')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('经典底栏不因左下角选项改变顺序和高度，切换到侧栏才固定到底部', (tester) async {
    final harness = _NavigationHarness(
      visiblePages: [0, 1, 2, 4, 3],
      safePadding: const EdgeInsets.only(bottom: 20),
    );
    await harness.mount(tester);
    final history = find.byIcon(Icons.history).hitTestable();
    final settings = find.byIcon(Icons.settings).hitTestable();
    final originalHistory = tester.getRect(history);
    final originalSettings = tester.getRect(settings);
    final height = harness.key.currentState!.bottomBarHeight;
    for (final footer in [
      <int>[3],
      <int>[4, 3],
    ]) {
      harness.footerPages.value = footer;
      await tester.pumpAndSettle();
      expect(tester.getRect(history), originalHistory);
      expect(tester.getRect(settings), originalSettings);
      expect(harness.key.currentState!.bottomBarHeight, height);
    }
    await tester.tap(history);
    await tester.pumpAndSettle();
    await tester.tap(settings);
    await tester.pumpAndSettle();
    expect(harness.selectedPages, [4, 3]);
    tester.view.physicalSize = const Size(900, 844);
    await tester.pumpAndSettle();
    expect(tester.getCenter(settings).dx, lessThan(72));
    expect(tester.getCenter(settings).dy, greaterThan(744));
    expect(
      tester.getCenter(history).dy,
      lessThan(tester.getCenter(settings).dy),
    );
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    expect(tester.getCenter(settings).dx, originalSettings.center.dx);
    expect(harness.key.currentState!.currentPage, 3);
    expect(harness.key.currentState!.bottomBarHeight, height);
    expect(tester.takeException(), isNull);
  });

  testWidgets('现代底栏的左下角选项保留独立分组和点击目标', (tester) async {
    final harness = _NavigationHarness(
      visiblePages: [0, 1, 2, 4, 3],
      safePadding: const EdgeInsets.only(bottom: 20),
    );
    await harness.mount(tester, modern: true);
    final history = find.byIcon(Icons.history).hitTestable();
    final settings = find.byIcon(Icons.settings).hitTestable();
    final originalHistory = tester.getCenter(history);
    final originalSettings = tester.getCenter(settings);
    expect(originalHistory.dy, originalSettings.dy);
    expect(originalHistory.dx, lessThan(originalSettings.dx));

    harness.footerPages.value = [4, 3];
    await tester.pumpAndSettle();
    final historyCenter = tester.getCenter(history);
    final settingsCenter = tester.getCenter(settings);
    expect(historyCenter.dx, closeTo(settingsCenter.dx, 0.01));
    expect(historyCenter.dy, lessThan(settingsCenter.dy));
    expect(settingsCenter.dx, lessThan(72));
    expect(settingsCenter.dy, greaterThan(844 - 100));
    expect(settingsCenter.dy, lessThan(844 - 20));

    await tester.tap(history);
    await tester.pumpAndSettle();
    expect(harness.key.currentState!.currentPage, 4);
    expect(find.byKey(const ValueKey('destination_4')), findsOneWidget);
    await tester.tap(settings);
    await tester.pumpAndSettle();
    expect(harness.key.currentState!.currentPage, 3);
    expect(harness.selectedPages, [4, 3]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'side navigation pins history and Settings in wide and short views',
    (tester) async {
      final harness = _NavigationHarness(
        visiblePages: [0, 1, 2, 4, 3],
        safePadding: const EdgeInsets.only(top: 12, bottom: 20),
        textScale: 2,
      );
      await harness.mount(tester);
      tester.view.physicalSize = const Size(1440, 900);
      await tester.pumpAndSettle();
      final history = find.byIcon(Icons.history).hitTestable();
      final settings = find.byIcon(Icons.settings).hitTestable();
      final ordinarySettingsY = tester.getCenter(settings).dy;
      expect(tester.getCenter(history).dy, lessThan(ordinarySettingsY));
      expect(ordinarySettingsY, lessThan(450));

      harness.footerPages.value = [4, 3];
      await tester.pumpAndSettle();
      for (final size in [const Size(1440, 900), const Size(844, 260)]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        final historyCenter = tester.getCenter(history);
        final settingsCenter = tester.getCenter(settings);
        final homeCenter = tester.getCenter(
          find.byIcon(Icons.home).hitTestable(),
        );
        expect(historyCenter.dy, lessThan(settingsCenter.dy));
        expect(historyCenter.dx, closeTo(settingsCenter.dx, 0.01));
        expect(homeCenter.dy, lessThan(historyCenter.dy));
        expect(settingsCenter.dy, greaterThan(size.height - 100));
        expect(settingsCenter.dy, lessThan(size.height - 20));
        expect(settingsCenter.dx, lessThan(224));
        await tester.tap(history);
        await tester.pumpAndSettle();
        expect(harness.key.currentState!.currentPage, 4);
        await tester.tap(settings);
        await tester.pumpAndSettle();
        expect(harness.key.currentState!.currentPage, 3);
        expect(tester.takeException(), isNull);
      }
    },
  );
}
