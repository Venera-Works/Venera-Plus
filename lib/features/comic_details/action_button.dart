import 'package:flutter/material.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

class ComicDetailActionButton extends StatelessWidget {
  const ComicDetailActionButton({
    super.key,
    required this.icon,
    required this.text,
    required this.onPressed,
    this.onLongPressed,
    this.activeIcon,
    this.isActive,
    this.isLoading,
    this.iconColor,
  });

  final Widget icon;

  final Widget? activeIcon;

  final bool? isActive;

  final String text;

  final void Function() onPressed;

  final bool? isLoading;

  final Color? iconColor;

  final void Function()? onLongPressed;

  @override
  Widget build(BuildContext context) {
    final enabled = !(isLoading ?? false);
    final modern = context.modernTheme;
    final active = isActive == true;
    final radius = BorderRadius.circular(modern?.controlRadius ?? 18);
    final leading = !enabled
        ? SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              value: modern != null && AnimationPolicy.reduceMotionOf(context)
                  ? .5
                  : null,
              strokeWidth: 1.8,
            ),
          )
        : active
        ? (activeIcon ?? icon)
        : icon;
    final content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (modern != null && !AnimationPolicy.reduceMotionOf(context))
          AnimatedSwitcher(
            duration: ModernTheme.feedback,
            switchInCurve: ModernTheme.settle,
            transitionBuilder: (child, animation) => ScaleTransition(
              scale: animation,
              child: FadeTransition(opacity: animation, child: child),
            ),
            child: KeyedSubtree(
              key: ValueKey((enabled, active)),
              child: leading,
            ),
          )
        else
          leading,
        SizedBox(width: modern == null ? 8 : 6),
        if (modern == null)
          Text(text)
        else
          Flexible(
            child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
      ],
    );
    if (modern != null) {
      final colors = context.colorScheme;
      final foreground = active
          ? colors.onPrimaryContainer
          : colors.onSurfaceVariant;
      final background = active
          ? colors.primaryContainer
          : colors.surfaceContainerLow;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        // 横向列表会强制子项高 48，先解除紧约束，由按钮补齐底板外的点击区。
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: TextButton(
            onPressed: enabled ? onPressed : null,
            onLongPress: enabled ? onLongPressed : null,
            style: TextButton.styleFrom(
              minimumSize: const Size(48, 36),
              tapTargetSize: MaterialTapTargetSize.padded,
              visualDensity: VisualDensity.standard,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              shape: RoundedRectangleBorder(borderRadius: radius),
              foregroundColor: foreground,
              disabledForegroundColor: foreground,
              backgroundColor: background,
              disabledBackgroundColor: background,
              iconSize: 18,
              textStyle: Theme.of(context).textTheme.labelLarge!.copyWith(
                fontSize: 13,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              ),
            ).copyWith(overlayColor: modern.buttonOverlay),
            child: content,
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Semantics(
        button: true,
        enabled: enabled,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          child: ClickInkWell(
            onTap: enabled ? onPressed : null,
            onLongPress: enabled ? onLongPressed : null,
            mouseCursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            borderRadius: radius,
            child: Container(
              margin: const EdgeInsets.symmetric(vertical: 6),
              decoration: BoxDecoration(
                borderRadius: radius,
                border: Border.all(
                  color: context.colorScheme.outlineVariant,
                  width: 0.6,
                ),
              ),
              child: IconTheme.merge(
                data: IconThemeData(size: 20, color: iconColor),
                child: content.paddingHorizontal(16),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
