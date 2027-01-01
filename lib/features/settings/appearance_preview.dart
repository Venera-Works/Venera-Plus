import 'package:flutter/material.dart';
import 'package:venera_plus/components/navigation_bar.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';

/// 只在预览内切换示例页，配色和导航交互跟随应用主题。
class AppearancePreview extends StatefulWidget {
  const AppearancePreview({super.key});

  @override
  State<AppearancePreview> createState() => _AppearancePreviewState();
}

class _AppearancePreviewState extends State<AppearancePreview> {
  int _page = 0;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final items = [
      PaneItemEntry(
        label: 'Home'.tl,
        icon: Icons.home_outlined,
        activeIcon: Icons.home,
      ),
      PaneItemEntry(
        label: 'Library'.tl,
        icon: Icons.local_library_outlined,
        activeIcon: Icons.local_library,
      ),
      PaneItemEntry(
        label: 'Explore'.tl,
        icon: Icons.explore_outlined,
        activeIcon: Icons.explore,
      ),
    ];
    final heading = Row(
      children: [
        Expanded(
          child: Text(
            'Preview'.tl,
            style: Theme.of(
              context,
            ).textTheme.labelLarge?.copyWith(color: colors.onPrimaryContainer),
          ),
        ),
        for (final color in [colors.primary, colors.secondary, colors.tertiary])
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 4),
            child: DecoratedBox(
              decoration: BoxDecoration(shape: BoxShape.circle, color: color),
              child: const SizedBox.square(dimension: 12),
            ),
          ),
      ],
    );
    final shelf = SizedBox(
      height: 82,
      width: double.infinity,
      child: AnimatedSwitcher(
        duration: AnimationPolicy.durationOf(context, ModernTheme.switchPage),
        switchInCurve: ModernTheme.ease,
        child: CustomPaint(
          key: ValueKey(_page),
          size: Size.infinite,
          painter: _BookshelfPainter(colors, _page),
        ),
      ),
    );
    final navigation = SizedBox(
      width: 280,
      height: 60,
      child: ModernNavigationBar(
        items: items,
        selectedIndex: _page,
        onSelected: (index) {
          if (index != _page) setState(() => _page = index);
        },
      ),
    );
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        margin: const EdgeInsets.all(12),
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(
            context.modernTheme!.controlRadius,
          ),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [colors.primaryContainer, colors.surfaceContainer],
          ),
        ),
        child: LayoutBuilder(
          builder: (_, box) {
            const gap = SizedBox(height: 12);
            if (box.maxWidth < 540) {
              return Column(children: [heading, gap, shelf, gap, navigation]);
            }
            return Row(
              children: [
                SizedBox(
                  width: 240,
                  child: Column(children: [heading, gap, navigation]),
                ),
                const SizedBox(width: 24),
                Expanded(child: shelf),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 主页展示续读进度，书库展示带书签的封面，发现页展示横幅。
class _BookshelfPainter extends CustomPainter {
  const _BookshelfPainter(this.colors, this.page);

  final ColorScheme colors;
  final int page;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final count = (size.width / (page == 2 ? 122 : 64)).round().clamp(1, 14);
    final gap = count == 1 ? 0.0 : 8.0;
    final width = (size.width + gap) / count - gap;
    final palette = [colors.primary, colors.tertiary, colors.secondary];
    final paint = Paint();
    for (var i = 0; i < count; i++) {
      final ink = palette[(i + page) % palette.length];
      final paper = Color.lerp(ink, colors.surfaceContainerLow, .68)!;
      final height = page == 0 ? size.height - 9 : size.height;
      final rect = Rect.fromLTWH(i * (width + gap), 0, width, height);
      canvas.save();
      canvas.clipRRect(RRect.fromRectAndRadius(rect, const Radius.circular(8)));
      canvas.drawRect(rect, paint..color = paper);
      canvas.translate(rect.left, 0);
      canvas.drawCircle(
        Offset(width * (i.isEven ? .68 : .32), height * .32),
        height * (.13 + .025 * (i % 3)),
        paint..color = colors.surfaceContainerLow,
      );
      for (var layer = 0; layer < 2; layer++) {
        final peak = (i + layer).isEven ? .25 : .75;
        final ridge = Path()
          ..moveTo(0, height * .84)
          ..lineTo(width * peak, height * (.32 + layer * .22))
          ..lineTo(width, height * .86)
          ..lineTo(width, height)
          ..lineTo(0, height)
          ..close();
        canvas.drawPath(
          ridge,
          paint..color = layer == 0 ? Color.lerp(paper, ink, .55)! : ink,
        );
      }
      if (page == 1 && i.isEven) {
        final bookmark = Path()
          ..moveTo(7, 0)
          ..lineTo(7, 18)
          ..lineTo(12, 14)
          ..lineTo(17, 18)
          ..lineTo(17, 0)
          ..close();
        canvas.drawPath(bookmark, paint..color = ink);
      }
      canvas.restore();
      if (page == 0) {
        final track = Rect.fromLTWH(rect.left, height + 5, width, 4);
        const radius = Radius.circular(2);
        canvas.drawRRect(
          RRect.fromRectAndRadius(track, radius),
          paint..color = colors.surfaceContainerLow,
        );
        final progress = track.width * [.72, .43, .85, .26][i % 4];
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(track.left, track.top, progress, track.height),
            radius,
          ),
          paint..color = ink,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_BookshelfPainter oldDelegate) =>
      colors != oldDelegate.colors || page != oldDelegate.page;
}
