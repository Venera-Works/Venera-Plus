import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/message.dart';

void main() {
  testWidgets('showToast stacks multiple messages without overlap', (
    tester,
  ) async {
    late BuildContext toastContext;

    await tester.pumpWidget(
      MaterialApp(
        home: OverlayWidget(
          Builder(
            builder: (context) {
              toastContext = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    showToast(message: 'First toast', context: toastContext, seconds: 1);
    showToast(message: 'Second toast', context: toastContext, seconds: 1);
    await tester.pump();

    final firstRect = tester.getRect(find.text('First toast'));
    final secondRect = tester.getRect(find.text('Second toast'));

    expect(firstRect.overlaps(secondRect), isFalse);
    expect(firstRect.top, lessThan(secondRect.top));

    await tester.pump(const Duration(seconds: 2));
    expect(find.text('First toast'), findsNothing);
    expect(find.text('Second toast'), findsNothing);
  });

  testWidgets('普通提示透传触摸和滚轮，堆叠的撤销按钮仍可点击', (tester) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OverlayWidget(
          ListView(
            controller: scroll,
            children: const [SizedBox(height: 2400)],
          ),
        ),
      ),
    );
    final context = tester.element(find.byType(ListView));
    showToast(context: context, message: 'Saved');
    await tester.pump();
    final message = find.text('Saved');
    await tester.dragFrom(tester.getCenter(message), const Offset(0, -100));
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(0));

    var undone = false;
    showToast(
      context: context,
      message: 'Deleted',
      trailing: TextButton(
        onPressed: () => undone = true,
        child: const Text('Undo'),
      ),
    );
    await tester.pump();
    final beforeWheel = scroll.offset;
    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: tester.getCenter(message),
        scrollDelta: const Offset(0, 80),
      ),
    );
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(beforeWheel));
    await tester.tap(find.text('Undo'));
    expect(undone, isTrue);
    await tester.pump(const Duration(seconds: 3));
  });
}
