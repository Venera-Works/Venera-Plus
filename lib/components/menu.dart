import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:venera_plus/foundation/context.dart';

import 'effects.dart';
import 'gesture.dart';

void showMenuX(
  BuildContext context,
  Offset location,
  List<MenuEntry> entries, {
  bool centerHorizontally = false,
}) {
  if (entries.isEmpty) return;
  // 长按封面用底部操作列表，鼠标右键和带锚点的菜单仍在点击处展开。
  if (centerHorizontally &&
      context.modernTheme != null &&
      context.width <= changePoint) {
    showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      useSafeArea: true,
      showDragHandle: true,
      scrollControlDisabledMaxHeightRatio: 0.8,
      sheetAnimationStyle: AnimationPolicy.reduceMotionOf(context)
          ? AnimationStyle.noAnimation
          : const AnimationStyle(
              duration: ModernTheme.selection,
              reverseDuration: ModernTheme.feedback,
            ),
      builder: (panel) => SafeArea(
        top: false,
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          children: [
            for (final entry in entries)
              ListTile(
                textColor: AnimationPolicy.disabledOf(panel)
                    ? null
                    : entry.color,
                iconColor: AnimationPolicy.disabledOf(panel)
                    ? null
                    : entry.color ?? panel.colorScheme.primary,
                leading: entry.icon == null ? null : Icon(entry.icon, size: 21),
                title: Text(entry.text),
                onTap: () {
                  Navigator.pop(panel);
                  entry.onClick();
                },
              ),
          ],
        ),
      ),
    );
    return;
  }
  final navigator = Navigator.of(context, rootNavigator: true);
  final overlay = navigator.overlay!.context.findRenderObject() as RenderBox;
  navigator.push(
    _MenuRoute(
      entries,
      overlay.globalToLocal(location),
      centerHorizontally,
      InheritedTheme.capture(from: context, to: navigator.context),
      AnimationPolicy.maybeOf(context),
    ),
  );
}

class _MenuRoute<T> extends PopupRoute<T> {
  final List<MenuEntry> entries;
  final Offset location;
  final bool centerHorizontally;

  _MenuRoute(
    this.entries,
    this.location,
    this.centerHorizontally,
    this.themes,
    this.animationPolicy,
  );
  final CapturedThemes themes;
  final AnimationPolicy? animationPolicy;

  static const _menuPadding = 6.0;
  static const _entryPadding = 12.0;
  static const _iconWidth = 28.0;

  @override
  Color? get barrierColor => Colors.transparent;

  @override
  bool get barrierDismissible => true;

  @override
  String? get barrierLabel => "menu";

  double get entryHeight => App.isMobile ? 42 : 36;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => themes.wrap(
    Builder(builder: (context) => _buildMenu(context, animation)),
  );

  Widget _buildMenu(BuildContext context, Animation<double> animation) {
    final size = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);
    final safeTop = math.max(padding.top, App.isDesktop ? 36.0 : 0.0);
    final safeBottom = padding.bottom + MediaQuery.viewInsetsOf(context).bottom;
    final bounds = Rect.fromLTRB(
      padding.left + 8,
      safeTop + 8,
      size.width - padding.right - 8,
      size.height - safeBottom - 8,
    );
    if (bounds.isEmpty) return const SizedBox.shrink();

    final colors = context.colorScheme;
    final textStyle = Theme.of(
      context,
    ).textTheme.bodyMedium!.copyWith(fontSize: 14);
    final hasAnyIcon = entries.any((entry) => entry.icon != null);
    final textPainter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    );
    var textWidth = 0.0;
    for (final entry in entries) {
      textPainter.text = TextSpan(text: entry.text, style: textStyle);
      textPainter.layout();
      textWidth = math.max(textWidth, textPainter.width);
    }
    textPainter.dispose();

    final maxWidth = math.min(220.0, math.min(size.width * 0.58, bounds.width));
    final minWidth = math.min(132.0, maxWidth);
    final contentWidth =
        textWidth.ceilToDouble() +
        (_menuPadding + _entryPadding) * 2 +
        (hasAnyIcon ? _iconWidth : 0);
    final menuWidth = contentWidth.clamp(minWidth, maxWidth);
    final maxMenuHeight = math.min(
      bounds.height,
      math.max(entryHeight + _menuPadding * 2, bounds.height * 0.72),
    );
    final menuHeight = math.min(
      entryHeight * entries.length + _menuPadding * 2,
      maxMenuHeight,
    );
    final anchorLeft = centerHorizontally
        ? location.dx - menuWidth / 2
        : location.dx;
    final modern = context.modernTheme;
    final borderRadius = BorderRadius.circular(modern?.controlRadius ?? 12);

    return Stack(
      children: [
        Positioned(
          left: anchorLeft.clamp(
            bounds.left,
            bounds.left + (bounds.width - menuWidth),
          ),
          top: location.dy.clamp(
            bounds.top,
            bounds.top + (bounds.height - menuHeight),
          ),
          width: menuWidth,
          child: ScaleTransition(
            scale: AnimationPolicy.reduceMotionOf(context)
                ? const AlwaysStoppedAnimation(1.0)
                : animation.drive(
                    Tween(
                      begin: 0.96,
                      end: 1.0,
                    ).chain(CurveTween(curve: Curves.ease)),
                  ),
            alignment: centerHorizontally
                ? Alignment.topCenter
                : Alignment.topLeft,
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: borderRadius,
                boxShadow: AnimationPolicy.disabledOf(context)
                    ? null
                    : [
                        BoxShadow(
                          color: colors.shadow.withValues(alpha: 0.18),
                          blurRadius: 14,
                          offset: const Offset(0, 4),
                        ),
                      ],
              ),
              child: BlurEffect(
                borderRadius: borderRadius,
                blur: modern == null ? 10 : 0,
                child: Material(
                  color: AnimationPolicy.disabledOf(context)
                      ? colors.surface
                      : modern == null
                      ? colors.surfaceContainerHigh.withValues(alpha: 0.96)
                      : colors.surfaceContainerLow,
                  shape: RoundedRectangleBorder(
                    borderRadius: borderRadius,
                    side: BorderSide(color: colors.outlineVariant),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: maxMenuHeight),
                    child: SingleChildScrollView(
                      primary: false,
                      padding: const EdgeInsets.all(_menuPadding),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final entry in entries)
                            _buildEntry(context, entry, hasAnyIcon, textStyle),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildEntry(
    BuildContext context,
    MenuEntry entry,
    bool hasAnyIcon,
    TextStyle textStyle,
  ) {
    return ClickInkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () {
        Navigator.of(context).pop();
        entry.onClick();
      },
      child: SizedBox(
        height: entryHeight,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: _entryPadding),
          child: Row(
            children: [
              if (entry.icon != null) ...[
                Icon(
                  entry.icon,
                  size: 18,
                  color: AnimationPolicy.disabledOf(context)
                      ? context.colorScheme.onSurface
                      : entry.color ??
                            (context.modernTheme == null
                                ? null
                                : context.colorScheme.primary),
                ),
                const SizedBox(width: 10),
              ] else if (hasAnyIcon)
                const SizedBox(width: _iconWidth),
              Expanded(
                child: Tooltip(
                  message: entry.text,
                  child: Text(
                    entry.text,
                    style: textStyle.copyWith(
                      color: AnimationPolicy.disabledOf(context)
                          ? context.colorScheme.onSurface
                          : entry.color,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Duration get transitionDuration =>
      animationPolicy?.animationsDisabled() == true
      ? Duration.zero
      : const Duration(milliseconds: 200);

  @override
  bool didPop(T? result) {
    controller?.reverseDuration = transitionDuration;
    return super.didPop(result);
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (animationPolicy?.animationsDisabled() == true ||
        MediaQuery.disableAnimationsOf(context)) {
      return child;
    }
    return FadeTransition(
      opacity: animation.drive(CurveTween(curve: Curves.ease)),
      child: child,
    );
  }
}

class MenuEntry {
  final String text;
  final IconData? icon;
  final Color? color;
  final void Function() onClick;

  MenuEntry({required this.text, this.icon, this.color, required this.onClick});
}
