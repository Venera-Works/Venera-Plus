import 'package:flutter/material.dart';
import 'package:venera_plus/components/gesture.dart';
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
    final foreground = active
        ? context.colorScheme.onPrimaryContainer
        : context.colorScheme.onSurfaceVariant;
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
            // Keep the compact outline inside the full-height touch target.
            child: Container(
              margin: const EdgeInsets.symmetric(vertical: 6),
              decoration: BoxDecoration(
                borderRadius: radius,
                color: modern == null
                    ? null
                    : active
                    ? context.colorScheme.primaryContainer
                    : context.colorScheme.surfaceContainerLow,
                border: modern != null
                    ? null
                    : Border.all(
                        color: context.colorScheme.outlineVariant,
                        width: 0.6,
                      ),
              ),
              child: IconTheme.merge(
                data: IconThemeData(
                  size: modern == null ? 20 : 18,
                  color: modern == null ? iconColor : foreground,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!enabled)
                      const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 1.8),
                      )
                    else
                      (isActive ?? false) ? (activeIcon ?? icon) : icon,
                    SizedBox(width: modern == null ? 8 : 6),
                    Text(
                      text,
                      style: modern == null
                          ? null
                          : TextStyle(
                              color: foreground,
                              fontSize: 13,
                              fontWeight: active
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                            ),
                    ),
                  ],
                ).paddingHorizontal(modern == null ? 16 : 12),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
