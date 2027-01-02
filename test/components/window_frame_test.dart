import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/window_frame.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/app_exit.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/modern_theme.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:window_manager/window_manager.dart'
    show DragToMoveArea, WindowListener;

Widget _app() => MaterialApp(
  navigatorKey: App.rootNavigatorKey,
  builder: (_, child) => WindowFrame(OverlayWidget(child!)),
  home: const SizedBox.shrink(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    Log.isMuted = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('window_manager'),
          (call) async => false,
        );
  });

  tearDown(() {
    configureAppExitPreparation(null);
    debugExitProcess = null;
    Log.clear();
    Log.isMuted = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('window_manager'), null);
  });

  testWidgets('现代标题栏整行使用侧栏底色，图标可收放且保留拖动区域', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1560, 900);
    addTearDown(tester.view.reset);
    const modern = ModernTheme();
    final theme = modern.apply(
      ThemeData(colorScheme: modern.colorScheme(const ColorScheme.light())),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        navigatorKey: App.rootNavigatorKey,
        builder: (_, child) => WindowFrame(child!),
        home: const SizedBox.expand(),
      ),
    );
    await tester.pumpAndSettle();
    final bar = find.byKey(const Key('window-title-bar'));
    final button = find.byKey(const Key('window-sidebar-toggle'));
    final drag = find
        .descendant(of: bar, matching: find.byType(DragToMoveArea))
        .last;
    final bounds = tester.getRect(bar);
    expect(bounds.width, 1560);
    expect(
      tester.widget<Material>(bar).color,
      theme.colorScheme.surfaceContainerLow,
    );
    expect(find.text('VeneraPlus'), findsOneWidget);
    for (final collapsed in [true, false]) {
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(WindowFrame.of(App.rootContext).sidebarCollapsed, collapsed);
      expect(
        find.text('VeneraPlus'),
        collapsed ? findsNothing : findsOneWidget,
      );
      expect(tester.getRect(drag).height, bounds.height);
      expect(tester.getRect(drag).overlaps(tester.getRect(button)), isFalse);
    }
    tester.view.physicalSize = const Size(900, 720);
    await tester.pumpAndSettle();
    expect(button, findsNothing);
    expect(find.byType(Image), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Linux 虚拟窗框铺满主题背景，只有普通窗口启用边缘缩放', (tester) async {
    const surface = Color(0xff355164);
    const content = Key('content');
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: const ColorScheme.light(surface: surface),
        ),
        home: const VirtualWindowFrame(
          child: ColoredBox(
            key: content,
            color: Colors.transparent,
            child: SizedBox.expand(),
          ),
        ),
      ),
    );
    final frame = find.byType(VirtualWindowFrame);
    final listener = tester.state(frame) as WindowListener;
    final body = find.byKey(content);
    final background = find.ancestor(
      of: body,
      matching: find.byWidgetPredicate(
        (widget) => widget is ColoredBox && widget.color == surface,
      ),
    );
    final edge = body.hitTestable(at: const Alignment(0.995, 0));
    void checkFrame({required bool resizable}) {
      expect(tester.getRect(background), tester.getRect(frame));
      expect(tester.getRect(body), tester.getRect(frame));
      expect(body.hitTestable(), findsOneWidget);
      // 普通窗口的边缘由缩放手势接收，最大化或全屏后交还内容。
      expect(edge, resizable ? findsNothing : findsOneWidget);
    }

    checkFrame(resizable: true);
    listener.onWindowMaximize();
    await tester.pump();
    checkFrame(resizable: false);
    listener.onWindowUnmaximize();
    await tester.pump();
    checkFrame(resizable: true);
    listener.onWindowEnterFullScreen();
    await tester.pump();
    checkFrame(resizable: false);
    listener.onWindowLeaveFullScreen();
    await tester.pump();
    checkFrame(resizable: true);
  });

  for (final readerRegisteredFirst in [false, true]) {
    testWidgets(
      'reader veto precedes sync regardless of registration order (readerFirst=$readerRegisteredFirst)',
      (tester) async {
        final events = <String>[];
        configureAppExitPreparation(() async => events.add('prepare'));
        debugExitProcess = (_) => events.add('exit');
        await tester.pumpWidget(_app());
        addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
        final frame = WindowFrame.of(App.rootContext);
        late WindowCloseListener sync;
        sync = () {
          events.add('sync');
          frame.removeCloseListener(sync);
          return true;
        };
        late WindowCloseListener reader;
        reader = () {
          events.add('reader');
          frame.removeCloseListener(reader);
          return false;
        };
        if (readerRegisteredFirst) {
          frame.addCloseListener(reader, runFirst: true);
          frame.addCloseListener(sync);
        } else {
          frame.addCloseListener(sync);
          frame.addCloseListener(reader, runFirst: true);
        }

        await tester.tap(find.byType(WindowButton).last);
        await tester.pump();
        expect(events, ['reader']);
        await tester.tap(find.byType(WindowButton).last);
        await tester.pump();
        expect(events, ['reader', 'sync', 'prepare', 'exit']);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('repeated close waits for one preparation before exiting', (
    tester,
  ) async {
    final saved = Completer<void>();
    addTearDown(() {
      if (!saved.isCompleted) saved.complete();
    });
    var preparations = 0;
    var exits = 0;
    configureAppExitPreparation(() {
      preparations++;
      return saved.future;
    });
    debugExitProcess = (_) => exits++;
    await tester.pumpWidget(_app());
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));

    await tester.tap(find.byType(WindowButton).last);
    await tester.tap(find.byType(WindowButton).last);
    expect(preparations, 1);
    expect(exits, 0);
    final closing = exitApp();
    saved.complete();
    await closing;
    await tester.pump();
    expect(exits, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('save failure keeps the window responsive to another close', (
    tester,
  ) async {
    var preparations = 0;
    var exits = 0;
    configureAppExitPreparation(() async {
      preparations++;
      throw StateError('history write failed');
    });
    debugExitProcess = (_) => exits++;
    await tester.pumpWidget(_app());
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));

    await tester.tap(find.byType(WindowButton).last);
    await tester.pump();
    expect(preparations, 1);
    expect(exits, 0);
    expect(find.text('Saved Failed'.tl), findsOneWidget);
    await tester.tap(find.byType(WindowButton).last);
    await tester.pump();
    expect(preparations, 2);
    expect(exits, 0);
    expect(tester.takeException(), isNull);
  });
}
