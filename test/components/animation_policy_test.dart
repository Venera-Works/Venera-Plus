import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/context.dart';

void main() {
  testWidgets(
    'reduced motion keeps touch scrolling and platform accessibility settings',
    (tester) async {
      final disabled = ValueNotifier(true);
      final scroll = ScrollController();
      addTearDown(disabled.dispose);
      addTearDown(scroll.dispose);
      const probe = ValueKey('eink-touch');
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: AnimationPolicy(
                listenable: disabled,
                animationsDisabled: () => disabled.value,
                child: Scaffold(
                  body: ListView.builder(
                    key: probe,
                    controller: scroll,
                    itemExtent: 60,
                    itemCount: 100,
                    itemBuilder: (_, i) => Text('Row $i'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final list = find.byKey(probe);
      await tester.drag(list, const Offset(0, -180));
      await tester.pumpAndSettle();
      expect(scroll.offset, greaterThan(0));
      disabled.value = false;
      await tester.pump();
      final context = tester.element(list);
      expect(AnimationPolicy.disabledOf(context), isFalse);
      expect(MediaQuery.disableAnimationsOf(context), isTrue);
      expect(scroll.offset, greaterThan(0));
    },
  );

  testWidgets('open sidebar reacts to the reader motion preference', (
    tester,
  ) async {
    final disabled = ValueNotifier(false);
    addTearDown(disabled.dispose);
    late BuildContext sidebarContext;
    late SideBarRoute<void> sidebarRoute;
    var mediaQueryDisablesAnimations = false;
    var imageTickersEnabled = false;

    await tester.pumpWidget(
      MaterialApp(
        home: AnimationPolicy(
          listenable: disabled,
          animationsDisabled: () => disabled.value,
          child: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showSideBar(
                  context,
                  Builder(
                    builder: (context) {
                      sidebarContext = context;
                      sidebarRoute =
                          ModalRoute.of(context)! as SideBarRoute<void>;
                      mediaQueryDisablesAnimations =
                          MediaQuery.disableAnimationsOf(context);
                      imageTickersEnabled = TickerMode.valuesOf(
                        context,
                      ).enabled;
                      return Text(
                        AnimationPolicy.disabledOf(context)
                            ? 'Motion disabled'
                            : 'Motion enabled',
                      );
                    },
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Motion enabled'), findsOneWidget);
    expect(sidebarRoute.transitionDuration, const Duration(milliseconds: 300));

    disabled.value = true;
    await tester.pump();

    expect(find.text('Motion disabled'), findsOneWidget);
    expect(mediaQueryDisablesAnimations, isTrue);
    expect(imageTickersEnabled, isTrue);
    expect(sidebarRoute.transitionDuration, Duration.zero);
    expect(
      tester
          .widgetList<ModalBarrier>(find.byType(ModalBarrier))
          .any((barrier) => barrier.color == Colors.transparent),
      isTrue,
    );

    Navigator.of(sidebarContext).pop();
    await tester.pumpAndSettle();
    expect(find.text('Motion disabled'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('sidebar opened in E-Ink mode restores its live palette', (
    tester,
  ) async {
    final disabled = ValueNotifier(true);
    addTearDown(disabled.dispose);
    const seed = Color(0xff6842a6);
    final rootTheme = ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: seed),
    );
    late BuildContext sidebarContext;
    late SideBarRoute<void> sidebarRoute;

    await tester.pumpWidget(
      MaterialApp(
        theme: rootTheme,
        home: AnimationPolicy(
          listenable: disabled,
          animationsDisabled: () => disabled.value,
          child: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showSideBar(
                  context,
                  Builder(
                    builder: (context) {
                      sidebarContext = context;
                      sidebarRoute =
                          ModalRoute.of(context)! as SideBarRoute<void>;
                      return const Text('Sidebar');
                    },
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(
      (Theme.of(sidebarContext).colorScheme.primary.r -
              Theme.of(sidebarContext).colorScheme.primary.g)
          .abs(),
      lessThan(0.01),
    );
    expect(
      tester
          .widgetList<ModalBarrier>(find.byType(ModalBarrier))
          .any((barrier) => barrier.color == Colors.transparent),
      isTrue,
    );

    disabled.value = false;
    await tester.pumpAndSettle();
    expect(
      Theme.of(sidebarContext).colorScheme.primary,
      rootTheme.colorScheme.primary,
    );
    expect(sidebarRoute.transitionDuration, const Duration(milliseconds: 300));
    expect(
      tester
          .widgetList<ModalBarrier>(find.byType(ModalBarrier))
          .any((barrier) => barrier.color == Colors.black54),
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('ordinary pages follow changes to the application theme', (
    tester,
  ) async {
    final dark = ValueNotifier(false);
    addTearDown(dark.dispose);

    await tester.pumpWidget(
      ValueListenableBuilder<bool>(
        valueListenable: dark,
        builder: (context, isDark, _) => MaterialApp(
          theme: ThemeData.light(),
          darkTheme: ThemeData.dark(),
          themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => context.to(
                  () => Scaffold(
                    body: Builder(
                      builder: (context) => Text(
                        Theme.of(context).brightness == Brightness.dark
                            ? 'Dark page'
                            : 'Light page',
                      ),
                    ),
                  ),
                ),
                child: const Text('Open page'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open page'));
    await tester.pumpAndSettle();
    expect(find.text('Light page'), findsOneWidget);

    dark.value = true;
    await tester.pumpAndSettle();
    expect(find.text('Dark page'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('comic-scoped E-Ink motion does not gray a destination page', (
    tester,
  ) async {
    final disabled = ValueNotifier(true);
    addTearDown(disabled.dispose);
    final rootTheme = ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepOrange),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: rootTheme,
        home: AnimationPolicy(
          listenable: disabled,
          animationsDisabled: () => disabled.value,
          applyGrayscale: false,
          child: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => context.to(
                  () => Scaffold(
                    body: Builder(
                      builder: (context) => Text(
                        Theme.of(
                          context,
                        ).colorScheme.primary.toARGB32().toString(),
                        key: const ValueKey('destination-primary'),
                      ),
                    ),
                  ),
                ),
                child: const Text('Open destination'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open destination'));
    await tester.pumpAndSettle();

    final destinationContext = tester.element(
      find.byKey(const ValueKey('destination-primary')),
    );
    expect(
      Theme.of(destinationContext).colorScheme.primary,
      rootTheme.colorScheme.primary,
    );
    expect(AnimationPolicy.disabledOf(destinationContext), isTrue);
    expect(
      ModalRoute.of(destinationContext)!.transitionDuration,
      Duration.zero,
    );
    expect(tester.takeException(), isNull);
  });
}
