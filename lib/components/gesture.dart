import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/context.dart';

import 'consts.dart';

class ClickInkWell extends InkWell {
  const ClickInkWell({
    super.key,
    super.child,
    super.onTap,
    super.onDoubleTap,
    super.onLongPress,
    super.onTapDown,
    super.onTapUp,
    super.onTapCancel,
    super.onSecondaryTapDown,
    super.onSecondaryTapUp,
    super.onSecondaryTapCancel,
    super.onHighlightChanged,
    super.onHover,
    MouseCursor mouseCursor = SystemMouseCursors.click,
    super.focusNode,
    super.autofocus,
    super.canRequestFocus,
    super.focusColor,
    super.hoverColor,
    super.highlightColor,
    super.overlayColor,
    super.splashColor,
    super.splashFactory,
    super.radius,
    super.borderRadius,
    super.customBorder,
    super.enableFeedback,
    super.excludeFromSemantics,
  }) : super(mouseCursor: mouseCursor);
}

/// 仅跟踪指针，不参与漫画长按、右键菜单和滚动的手势竞争。
class ModernPress extends StatefulWidget {
  const ModernPress({super.key, required this.child, this.liftOnHover = false});

  final Widget child;
  final bool liftOnHover;

  @override
  State<ModernPress> createState() => _ModernPressState();
}

class _ModernPressState extends State<ModernPress> {
  PointerDownEvent? _down;
  var _hover = false;

  void _release(PointerEvent event) {
    if (event.pointer == _down?.pointer) setState(() => _down = null);
  }

  @override
  Widget build(BuildContext context) {
    if (AnimationPolicy.reduceMotionOf(context)) {
      _down = null;
      _hover = false;
      return widget.child;
    }
    final held = _down != null;
    final body = Listener(
      onPointerDown: (event) {
        if (event.buttons == kPrimaryButton && _down == null) {
          setState(() => _down = event);
        }
      },
      onPointerMove: (event) {
        final down = _down;
        if (down != null &&
            (event.position - down.position).distance > kTouchSlop) {
          _release(event);
        }
      },
      onPointerUp: _release,
      onPointerCancel: _release,
      child: AnimatedScale(
        duration: held ? ModernTheme.press : ModernTheme.feedback,
        curve: ModernTheme.ease,
        scale: held
            ? ModernTheme.pressedScale
            : _hover
            ? 1.012
            : 1,
        child: widget.child,
      ),
    );
    if (!widget.liftOnHover) return body;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: body,
    );
  }
}

class MouseBackDetector extends StatelessWidget {
  const MouseBackDetector({
    super.key,
    required this.onTapDown,
    required this.child,
  });

  final Widget child;

  final void Function() onTapDown;

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: (event) {
        if (event.buttons == kBackMouseButton) {
          onTapDown();
        }
      },
      behavior: HitTestBehavior.translucent,
      child: child,
    );
  }
}

class AnimatedTapRegion extends StatefulWidget {
  const AnimatedTapRegion({
    super.key,
    required this.child,
    required this.onTap,
    this.borderRadius = 0,
  });

  final Widget child;

  final void Function() onTap;

  final double borderRadius;

  @override
  State<AnimatedTapRegion> createState() => _AnimatedTapRegionState();
}

class _AnimatedTapRegionState extends State<AnimatedTapRegion> {
  bool isHovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) {
        setState(() {
          isHovered = true;
        });
      },
      onExit: (_) {
        setState(() {
          isHovered = false;
        });
      },
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedPhysicalModel(
          duration: AnimationPolicy.durationOf(context, fastAnimationDuration),
          elevation: isHovered ? 3 : 1,
          color: context.colorScheme.surface,
          shadowColor: context.colorScheme.shadow,
          borderRadius: BorderRadius.circular(widget.borderRadius),
          child: widget.child,
        ),
      ),
    );
  }
}
