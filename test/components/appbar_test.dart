import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/effects.dart';
import 'package:venera_plus/foundation/modern_theme.dart';

void main() {
  testWidgets('现代吸顶标题从状态栏或书库主标题连续渐隐，滚动后没有横带且操作可点', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    const viewport = ValueKey('header-viewport');
    var presses = 0;
    for (final top in [32.0, 92.0]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: const ModernTheme().apply(ThemeData.light()),
          home: MediaQuery(
            data: MediaQueryData(padding: EdgeInsets.only(top: top)),
            child: Scaffold(
              body: RepaintBoundary(
                key: viewport,
                child: CustomScrollView(
                  controller: controller,
                  slivers: [
                    SliverAppbar(
                      title: const Text('Title'),
                      actions: [
                        IconButton(
                          icon: const Icon(Icons.search),
                          onPressed: () => presses++,
                        ),
                      ],
                    ),
                    const SliverToBoxAdapter(
                      child: ColoredBox(
                        color: Colors.black,
                        child: SizedBox(height: 1500),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      controller.jumpTo(240);
      await tester.pumpAndSettle();
      final action = find.byIcon(Icons.search);
      expect(tester.getCenter(action).dy, closeTo(top + 26, 1));
      // 用黑色内容衬托浅色标题，沿无文字或图标的列采样实际合成后的亮度。
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(viewport),
      );
      final pixels = await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          return await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        } finally {
          image.dispose();
        }
      });
      final width = boundary.size.width.toInt();
      int brightness(int y) => pixels!.getUint8((y * width + width ~/ 2) * 4);
      expect(brightness(1), greaterThan(220));
      expect(brightness(top.toInt() + 52), lessThan(10));
      for (var y = 2; y <= top + 52; y++) {
        expect(
          brightness(y),
          lessThanOrEqualTo(brightness(y - 1) + 2),
          reason: '第 $y 行出现横带',
        );
      }
      await tester.tap(action);
      await tester.pumpAndSettle();
    }
    expect(presses, 2);
  });

  testWidgets('零模糊仅保留请求的圆角裁剪', (tester) async {
    for (final radius in [null, BorderRadius.circular(8)]) {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BlurEffect(
            blur: 0,
            borderRadius: radius,
            child: const Text('Content'),
          ),
        ),
      );
      expect(find.byType(BackdropFilter), findsNothing);
      expect(find.text('Content'), findsOneWidget);
      expect(
        find.byType(ClipRRect),
        radius == null ? findsNothing : findsOneWidget,
      );
    }
  });

  for (final sliver in [false, true]) {
    testWidgets('顶栏模糊切换时保留搜索框与焦点（sliver=$sliver）', (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      const search = TextField(autofocus: true);
      await tester.pumpWidget(
        MaterialApp(
          home: ScrollNotificationObserver(
            child: Scaffold(
              appBar: sliver ? null : const Appbar(title: search),
              body: CustomScrollView(
                controller: controller,
                slivers: [
                  if (sliver) const SliverAppbar(title: search),
                  const SliverToBoxAdapter(child: SizedBox(height: 2000)),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final editable = find.byType(EditableText);
      final state = tester.state<EditableTextState>(editable);
      expect(state.widget.focusNode.hasFocus, isTrue);
      expect(tester.testTextInput.isVisible, isTrue);
      tester.testTextInput.hide();
      await tester.pump();
      expect(find.byType(BackdropFilter), findsNothing);
      for (final offset in [120.0, 0.0]) {
        controller.jumpTo(offset);
        await tester.pump();
        expect(tester.state<EditableTextState>(editable), same(state));
        expect(state.widget.focusNode.hasFocus, isTrue);
        expect(tester.testTextInput.isVisible, isFalse);
        expect(
          find.byType(BackdropFilter),
          offset == 0 ? findsNothing : findsOneWidget,
        );
      }
    });
  }
}
