import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/effects.dart';

void main() {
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
