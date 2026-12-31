import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/components/navigation_bar.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/volume_navigation.dart';

void main() {
  const channel = MethodChannel('venera/volume');
  var subscriptions = 0;
  var maxSubscriptions = 0;
  final configurations = <Object?>[];

  setUp(() {
    subscriptions = 0;
    maxSubscriptions = 0;
    configurations.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(channel.name, (message) {
          final call = channel.codec.decodeMethodCall(message!);
          if (call.method == 'listen') {
            configurations.add(call.arguments);
            subscriptions++;
            if (subscriptions > maxSubscriptions) {
              maxSubscriptions = subscriptions;
            }
          } else if (call.method == 'cancel') {
            subscriptions--;
          }
          return SynchronousFuture(channel.codec.encodeSuccessEnvelope(null));
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(channel.name, null);
    VolumePageScope.debugPlatformSupportedOverride = null;
  });

  Future<void> settle(WidgetTester tester) async {
    await tester.pumpAndSettle();
    if (VolumePageScope.debugSynchronizationPending) {
      // StreamController.broadcast cancels synchronously but returns Dart's
      // shared completed future from Zone.root. Its await continuation cannot
      // run while FakeAsync only drains its own microtasks. Let that root-zone
      // continuation run, then pump the remaining volume-broker microtasks.
      await tester.runAsync(() => Future<void>.value());
      await tester.pumpAndSettle();
    }
    expect(
      VolumePageScope.debugSynchronizationPending,
      isFalse,
      reason: 'the volume subscription reconciliation must finish',
    );
  }

  Future<void> withSimulatedPlatform(
    WidgetTester tester,
    Future<void> Function() body, {
    bool simulateAndroid = true,
  }) async {
    VolumePageScope.debugPlatformSupportedOverride = simulateAndroid
        ? true
        : null;
    try {
      await body();
    } finally {
      // Dispose before the mock channel is removed, including failed cases.
      // Otherwise a delayed cancellation can leak into the next test.
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      VolumePageScope.debugPlatformSupportedOverride = null;
    }
  }

  Future<void> emit(WidgetTester tester, int event) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeSuccessEnvelope(event),
      (_) {},
    );
    await tester.pump();
  }

  Future<void> clear(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    expect(subscriptions, 0);
  }

  testWidgets('interface scrolling and long press are both opt-in', (
    tester,
  ) async {
    await withSimulatedPlatform(tester, () async {
      expect(appdata.settings['interfaceVolumeKeys'], isFalse);
      expect(appdata.settings['volumeUpLongPressBack'], isFalse);
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => VolumeKeyScrollScope(
            enabled: appdata.settings['interfaceVolumeKeys'] == true,
            longPressUpBack: true,
            child: child!,
          ),
          home: const Scaffold(),
        ),
      );
      await settle(tester);
      expect(subscriptions, 0);
      await clear(tester);
    });
  });

  testWidgets(
    'Android styling on a non-Android host does not open a native channel',
    (tester) async {
      await withSimulatedPlatform(tester, () async {
        var next = 0;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            navigatorObservers: [VolumeNavigationObserver()],
            home: VolumePageScope(
              onPrevious: () {},
              onNext: () => next++,
              child: const SizedBox(),
            ),
          ),
        );
        await settle(tester);
        expect(subscriptions, 0);
        await emit(tester, 2);
        expect(next, 0);
        await clear(tester);
      }, simulateAndroid: false);
    },
    skip: Platform.isAndroid,
  );

  testWidgets('only the innermost active page owns one native listener', (
    tester,
  ) async {
    await withSimulatedPlatform(tester, () async {
      var outer = 0;
      var innerPrevious = 0;
      var innerNext = 0;
      var showInner = true;
      late StateSetter rebuild;
      await tester.pumpWidget(
        MaterialApp(
          navigatorObservers: [VolumeNavigationObserver()],
          home: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return VolumePageScope(
                onPrevious: () => outer++,
                onNext: () => outer++,
                child: showInner
                    ? VolumePageScope(
                        onPrevious: () => innerPrevious++,
                        onNext: () => innerNext++,
                        child: const SizedBox(),
                      )
                    : const SizedBox(),
              );
            },
          ),
        ),
      );
      await tester.pump();
      await emit(tester, 1);
      await emit(tester, 2);
      expect([outer, innerPrevious, innerNext], [0, 1, 1]);
      expect(subscriptions, 1);
      rebuild(() => showInner = false);
      await tester.pump();
      await emit(tester, 2);
      expect(outer, 1);
      expect(maxSubscriptions, 1);
      await clear(tester);
    });
  });

  testWidgets('root dialogs suspend nested pages and reader takes ownership', (
    tester,
  ) async {
    await withSimulatedPlatform(tester, () async {
      final root = GlobalKey<NavigatorState>();
      final nested = GlobalKey<NavigatorState>();
      var directoryNext = 0;
      var readerNext = 0;
      late BuildContext directoryContext;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: root,
          navigatorObservers: [VolumeNavigationObserver()],
          home: Navigator(
            key: nested,
            observers: [VolumeNavigationObserver()],
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (context) {
                directoryContext = context;
                return VolumePageScope(
                  onPrevious: () {},
                  onNext: () => directoryNext++,
                  child: const Scaffold(body: Text('directory')),
                );
              },
            ),
          ),
        ),
      );
      await settle(tester);
      await emit(tester, 2);
      expect(directoryNext, 1);
      showDialog<void>(
        context: directoryContext,
        builder: (_) => const AlertDialog(content: Text('dialog')),
      );
      await settle(tester);
      expect(subscriptions, 0);
      await emit(tester, 2);
      expect(directoryNext, 1);
      root.currentState!.pop();
      await settle(tester);
      expect(subscriptions, 1, reason: 'closing the root dialog restores keys');
      await emit(tester, 2);
      expect(directoryNext, 2);
      nested.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => VolumePageScope(
            onPrevious: () {},
            onNext: () => readerNext++,
            child: const Scaffold(body: Text('reader')),
          ),
        ),
      );
      await settle(tester);
      await emit(tester, 2);
      expect([directoryNext, readerNext], [2, 1]);
      nested.currentState!.pop();
      await settle(tester);
      await emit(tester, 2);
      expect([directoryNext, readerNext], [3, 1]);
      expect(maxSubscriptions, 1);
      await clear(tester);
    });
  });

  testWidgets(
    'hidden pages, editing, disabled settings and background release keys',
    (tester) async {
      await withSimulatedPlatform(tester, () async {
        var enabled = true;
        var active = true;
        var tickers = true;
        var next = 0;
        final focus = FocusNode();
        late StateSetter rebuild;
        await tester.pumpWidget(
          MaterialApp(
            navigatorObservers: [VolumeNavigationObserver()],
            home: StatefulBuilder(
              builder: (context, setState) {
                rebuild = setState;
                return TickerMode(
                  enabled: tickers,
                  child: VolumePageScope(
                    enabled: enabled,
                    active: active,
                    onPrevious: () {},
                    onNext: () => next++,
                    child: Scaffold(body: TextField(focusNode: focus)),
                  ),
                );
              },
            ),
          ),
        );
        await settle(tester);
        await emit(tester, 2);
        expect(next, 1);
        for (final change in <VoidCallback>[
          () => enabled = false,
          () => active = false,
          () => tickers = false,
        ]) {
          rebuild(change);
          await settle(tester);
          expect(subscriptions, 0);
          await emit(tester, 2);
          expect(next, 1);
          rebuild(() => enabled = active = tickers = true);
          await settle(tester);
          expect(subscriptions, 1);
        }
        focus.requestFocus();
        await settle(tester);
        expect(subscriptions, 0);
        await emit(tester, 2);
        expect(next, 1);
        focus.unfocus();
        await settle(tester);
        expect(subscriptions, 1);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await settle(tester);
        expect(subscriptions, 0);
        await emit(tester, 2);
        expect(next, 1);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await settle(tester);
        await emit(tester, 2);
        expect(next, 2);
        await clear(tester);
        focus.dispose();
      });
    },
  );

  testWidgets('restoring a page while cancellation is pending reopens keys', (
    tester,
  ) async {
    await withSimulatedPlatform(tester, () async {
      var enabled = true;
      var next = 0;
      late StateSetter rebuild;
      await tester.pumpWidget(
        MaterialApp(
          navigatorObservers: [VolumeNavigationObserver()],
          home: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return VolumePageScope(
                enabled: enabled,
                onPrevious: () {},
                onNext: () => next++,
                child: const SizedBox(),
              );
            },
          ),
        ),
      );
      await settle(tester);
      expect(subscriptions, 1);
      rebuild(() => enabled = false);
      await tester.pump();
      expect(subscriptions, 0);
      expect(VolumePageScope.debugSynchronizationPending, isTrue);
      rebuild(() => enabled = true);
      await settle(tester);
      expect(subscriptions, 1);
      await emit(tester, 2);
      expect(next, 1);
      expect(maxSubscriptions, 1);
      await clear(tester);
    });
  });

  testWidgets(
    'interface scrolling targets visible lists and releases keys in a form',
    (tester) async {
      await withSimulatedPlatform(tester, () async {
        final shown = ScrollController();
        final hidden = ScrollController();
        final focus = FocusNode();
        var enabled = true;
        late StateSetter rebuild;
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => StatefulBuilder(
              builder: (context, setState) {
                rebuild = setState;
                return VolumeKeyScrollScope(enabled: enabled, child: child!);
              },
            ),
            home: Scaffold(
              body: Stack(
                children: [
                  ListView(
                    controller: shown,
                    children: [
                      TextField(focusNode: focus),
                      const SizedBox(height: 2400),
                    ],
                  ),
                  Offstage(
                    offstage: true,
                    child: ListView(
                      controller: hidden,
                      children: const [SizedBox(height: 4800)],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await settle(tester);
        expect(subscriptions, 1);
        await emit(tester, 2);
        expect(
          shown.offset,
          closeTo(shown.position.viewportDimension * 0.9, 0.1),
        );
        expect(shown.position.isScrollingNotifier.value, isFalse);
        expect(hidden.offset, 0);
        await emit(tester, 1);
        expect(shown.offset, 0);

        focus.requestFocus();
        await settle(tester);
        expect(subscriptions, 0, reason: 'editing restores system volume');
        await emit(tester, 2);
        expect(shown.offset, 0);
        focus.unfocus();
        await settle(tester);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await settle(tester);
        expect(subscriptions, 0);
        await emit(tester, 2);
        expect(shown.offset, 0);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await settle(tester);
        expect(subscriptions, 1);
        rebuild(() => enabled = false);
        await settle(tester);
        expect(subscriptions, 0);
        await emit(tester, 2);
        expect(shown.offset, 0);
        expect(maxSubscriptions, 1);
        await clear(tester);
        shown.dispose();
        hidden.dispose();
        focus.dispose();
      });
    },
  );

  testWidgets('dialogs scroll without moving the page below them', (
    tester,
  ) async {
    await withSimulatedPlatform(tester, () async {
      final root = GlobalKey<NavigatorState>();
      final nested = GlobalKey<NavigatorState>();
      final pageScroll = ScrollController();
      final dialogScroll = ScrollController();
      late BuildContext pageContext;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: root,
          navigatorObservers: [VolumeNavigationObserver()],
          builder: (context, child) =>
              VolumeKeyScrollScope(enabled: true, child: child!),
          home: Navigator(
            key: nested,
            observers: [VolumeNavigationObserver()],
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (context) {
                pageContext = context;
                return Scaffold(
                  body: ListView(
                    controller: pageScroll,
                    children: const [SizedBox(height: 4000)],
                  ),
                );
              },
            ),
          ),
        ),
      );
      await settle(tester);
      await emit(tester, 2);
      final pageOffset = pageScroll.offset;
      expect(pageOffset, greaterThan(0));
      showDialog<void>(
        context: pageContext,
        builder: (_) => AlertDialog(
          content: SizedBox(
            width: 300,
            height: 200,
            child: ListView(
              controller: dialogScroll,
              children: const [SizedBox(height: 1000)],
            ),
          ),
        ),
      );
      await settle(tester);
      expect(subscriptions, 1);
      await emit(tester, 2);
      expect(dialogScroll.offset, greaterThan(0));
      expect(pageScroll.offset, pageOffset);
      root.currentState!.pop();
      await settle(tester);

      showDialog<void>(
        context: pageContext,
        builder: (_) => const AlertDialog(content: Text('No scrolling here')),
      );
      await settle(tester);
      expect(
        subscriptions,
        1,
        reason: 'a short dialog must still consume keys',
      );
      await emit(tester, 2);
      expect(pageScroll.offset, pageOffset);
      root.currentState!.pop();
      await settle(tester);
      await emit(tester, 2);
      expect(pageScroll.offset, greaterThan(pageOffset));
      expect(maxSubscriptions, 1);
      await clear(tester);
      pageScroll.dispose();
      dialogScroll.dispose();
    });
  });

  testWidgets('generic scrolling respects disabled pagers and busy views', (
    tester,
  ) async {
    await withSimulatedPlatform(tester, () async {
      final scroll = ScrollController();
      var busy = false;
      var dedicated = true;
      late StateSetter rebuild;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) =>
              VolumeKeyScrollScope(enabled: true, child: child!),
          home: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              final list = ListView(
                controller: scroll,
                children: const [SizedBox(height: 3000)],
              );
              return Scaffold(
                body: dedicated
                    ? VolumePageScope(
                        enabled: false,
                        onPrevious: () {},
                        onNext: () {},
                        child: list,
                      )
                    : AbsorbPointer(absorbing: busy, child: list),
              );
            },
          ),
        ),
      );
      await settle(tester);
      expect(subscriptions, 0);
      await emit(tester, 2);
      expect(scroll.offset, 0);
      rebuild(() {
        dedicated = false;
        busy = true;
      });
      await settle(tester);
      await emit(tester, 2);
      expect(scroll.offset, 0);
      rebuild(() => busy = false);
      await settle(tester);
      await emit(tester, 2);
      expect(scroll.offset, greaterThan(0));
      await clear(tester);
      scroll.dispose();
    });
  });

  testWidgets('comic-scoped retains capture in its reader dialog only', (
    tester,
  ) async {
    await withSimulatedPlatform(tester, () async {
      final root = GlobalKey<NavigatorState>();
      var readerTurns = 0;
      late BuildContext readerContext;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: root,
          navigatorObservers: [VolumeNavigationObserver()],
          home: VolumeKeyScrollScope(
            enabled: true,
            child: VolumePageScope(
              onPrevious: () {},
              onNext: () => readerTurns++,
              child: Builder(
                builder: (context) {
                  readerContext = context;
                  // The fallback is mounted after the dedicated pager. It must
                  // never take precedence or scroll this reader list directly.
                  return VolumeKeyScrollScope(
                    enabled: true,
                    child: ListView(children: const [SizedBox(height: 2000)]),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      await emit(tester, 2);
      expect(readerTurns, 1);
      showDialog<void>(
        context: readerContext,
        builder: (_) => const AlertDialog(content: Text('Reader menu')),
      );
      await settle(tester);
      expect(subscriptions, 1);
      await emit(tester, 2);
      expect(readerTurns, 1);
      root.currentState!.pop();
      await settle(tester);

      root.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Ordinary page')),
        ),
      );
      await settle(tester);
      expect(subscriptions, 0, reason: 'the comic policy is now offstage');
      root.currentState!.pop();
      await settle(tester);
      await emit(tester, 2);
      expect(readerTurns, 2);
      expect(maxSubscriptions, 1);
      await clear(tester);
    });
  });

  testWidgets('volume scrolling coordinates nested headers and content', (
    tester,
  ) async {
    await withSimulatedPlatform(tester, () async {
      final nested = GlobalKey<NestedScrollViewState>();
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) =>
              VolumeKeyScrollScope(enabled: true, child: child!),
          home: Scaffold(
            body: NestedScrollView(
              key: nested,
              floatHeaderSlivers: true,
              headerSliverBuilder: (context, _) => const [
                SliverToBoxAdapter(child: SizedBox(height: 80)),
              ],
              body: ListView.builder(
                itemExtent: 80,
                itemCount: 40,
                itemBuilder: (_, index) => Text('Row $index'),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      await emit(tester, 2);
      expect(nested.currentState!.outerController.offset, 80);
      expect(nested.currentState!.innerController.offset, greaterThan(0));
      await emit(tester, 1);
      expect(nested.currentState!.outerController.offset, 0);
      expect(nested.currentState!.innerController.offset, closeTo(0, 0.1));
      expect(tester.takeException(), isNull);
      await clear(tester);
    });
  });

  testWidgets('long Volume Up is mode gated and respects a blocked Back', (
    tester,
  ) async {
    await withSimulatedPlatform(tester, () async {
      var back = false;
      var attempts = 0;
      var previous = 0;
      var next = 0;
      late StateSetter rebuild;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return VolumeKeyScrollScope(
                enabled: true,
                longPressUpBack: back,
                child: child!,
              );
            },
          ),
          home: PopScope(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              expect(didPop, isFalse);
              attempts++;
            },
            child: VolumePageScope(
              onPrevious: () => previous++,
              onNext: () => next++,
              child: const Scaffold(body: Text('Root')),
            ),
          ),
        ),
      );
      await settle(tester);
      expect(configurations.last, isNull);
      await emit(tester, 3);
      expect(attempts, 0);
      rebuild(() => back = true);
      await settle(tester);
      expect(configurations.last, {'longPressUpBack': true});
      await emit(tester, 3);
      await settle(tester);
      expect(attempts, 1);
      expect([previous, next], [0, 0]);
      await emit(tester, 1);
      await emit(tester, 2);
      expect([previous, next], [1, 1]);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await settle(tester);
      await emit(tester, 3);
      expect(attempts, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
      rebuild(() => back = false);
      await settle(tester);
      expect(configurations.last, isNull);
      await emit(tester, 3);
      expect(attempts, 1);
      expect(maxSubscriptions, 1);
      await clear(tester);
    });
  });

  testWidgets(
    'long Volume Up closes root overlays before the actual nested page',
    (tester) async {
      await withSimulatedPlatform(tester, () async {
        final root = GlobalKey<NavigatorState>();
        final nested = GlobalKey<NavigatorState>();
        final oldMain = App.mainNavigatorKey;
        App.mainNavigatorKey = nested;

        var scrolling = 0;
        var systemExits = 0;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'SystemNavigator.pop') systemExits++;
            return null;
          },
        );
        try {
          await tester.pumpWidget(
            MaterialApp(
              navigatorKey: root,
              navigatorObservers: [VolumeNavigationObserver()],
              builder: (context, child) => VolumeKeyScrollScope(
                enabled: true,
                longPressUpBack: true,
                child: child!,
              ),
              home: NaviPane(
                paneItems: [
                  PaneItemEntry(
                    label: 'Home',
                    icon: Icons.home,
                    activeIcon: Icons.home,
                  ),
                ],
                paneActions: const [],
                observer: NaviObserver(),
                navigatorKey: nested,
                pageBuilder: (_) => VolumePageScope(
                  onPrevious: () => scrolling++,
                  onNext: () => scrolling++,
                  child: const Scaffold(body: Text('Shelf')),
                ),
              ),
            ),
          );
          await settle(tester);
          nested.currentState!.push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Nested details')),
            ),
          );
          await settle(tester);
          final beforeDialog = configurations.length;
          showDialog<void>(
            context: nested.currentContext!,
            builder: (_) => const AlertDialog(content: Text('Root dialog')),
          );
          await settle(tester);
          expect(
            configurations.length,
            greaterThan(beforeDialog),
            reason: 'Route changes discard any pending long press',
          );
          await emit(tester, 3);
          await settle(tester);
          expect(find.text('Root dialog'), findsNothing);
          expect(find.text('Nested details'), findsOneWidget);
          expect(nested.currentState!.canPop(), isTrue);

          root.currentState!.push(
            MaterialPageRoute<void>(
              builder: (_) => VolumePageScope(
                onPrevious: () => scrolling++,
                onNext: () => scrolling++,
                child: const Scaffold(body: Text('Root reader')),
              ),
            ),
          );
          await settle(tester);
          await emit(tester, 3);
          await settle(tester);
          expect(find.text('Root reader'), findsNothing);
          expect(find.text('Nested details'), findsOneWidget);
          await emit(tester, 3);
          await settle(tester);
          expect(find.text('Nested details'), findsNothing);
          expect(find.text('Shelf'), findsOneWidget);
          expect(nested.currentState!.canPop(), isFalse);
          await emit(tester, 3);
          await settle(tester);
          expect(find.text('Shelf'), findsOneWidget);
          expect(systemExits, 0);
          expect(scrolling, 0);
          expect(maxSubscriptions, 1);
        } finally {
          await clear(tester);

          App.mainNavigatorKey = oldMain;
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        }
      });
    },
  );

  testWidgets(
    'comic-scoped long Back releases its protocol after leaving reader',
    (tester) async {
      await withSimulatedPlatform(tester, () async {
        final root = GlobalKey<NavigatorState>();

        var previous = 0;
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: root,
            navigatorObservers: [VolumeNavigationObserver()],
            home: VolumePageScope(
              onPrevious: () => previous++,
              onNext: () {},
              child: const Scaffold(body: Text('Ordinary home')),
            ),
          ),
        );
        await settle(tester);
        expect(configurations.last, isNull);
        root.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => VolumeKeyScrollScope(
              enabled: true,
              longPressUpBack: true,
              child: VolumePageScope(
                onPrevious: () => previous++,
                onNext: () {},
                child: const Scaffold(body: Text('Comic-scoped reader')),
              ),
            ),
          ),
        );
        await settle(tester);
        expect(configurations.last, {'longPressUpBack': true});
        await emit(tester, 3);
        await settle(tester);
        expect(find.text('Comic-scoped reader'), findsNothing);
        expect(find.text('Ordinary home'), findsOneWidget);
        expect(configurations.last, isNull);
        await emit(tester, 3);
        expect(previous, 0);
        expect(find.text('Ordinary home'), findsOneWidget);
        expect(maxSubscriptions, 1);
        await clear(tester);
      });
    },
  );
}
