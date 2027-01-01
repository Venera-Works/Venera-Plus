import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/app_page_route.dart';
import 'package:venera_plus/foundation/context.dart';

class SideBarRoute<T> extends PopupRoute<T> {
  SideBarRoute(
    this.widget, {
    this.showBarrier = true,
    this.useSurfaceTintColor = false,
    this.dismissible = true,
    required this.width,
    this.addBottomPadding = true,
    this.addTopPadding = true,
    this.animationPolicy,
  });

  final Widget widget;

  final AnimationPolicy? animationPolicy;

  final bool showBarrier;

  final bool useSurfaceTintColor;

  final bool dismissible;

  final double width;

  final bool addTopPadding;

  final bool addBottomPadding;

  bool _barrierSawPointerDown = false;

  @override
  void install() {
    super.install();
    animationPolicy?.listenable.addListener(changedInternalState);
  }

  @override
  void dispose() {
    animationPolicy?.listenable.removeListener(changedInternalState);
    super.dispose();
  }

  @override
  Color? get barrierColor =>
      showBarrier && animationPolicy?.animationsDisabled() != true
      ? Colors.black54
      : Colors.transparent;

  @override
  bool get barrierDismissible => dismissible;

  @override
  String? get barrierLabel => "exit";

  @override
  TickerFuture didPush() {
    _barrierSawPointerDown = false;
    return super.didPush();
  }

  @override
  Widget buildModalBarrier() {
    if (!showBarrier) {
      return const SizedBox.shrink();
    }
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        if (event.position == Offset.zero) {
          return;
        }
        _barrierSawPointerDown = true;
      },
      child: ModalBarrier(
        dismissible: dismissible,
        onDismiss: dismissible
            ? () {
                if (!_barrierSawPointerDown) {
                  return;
                }
                navigator?.maybePop();
              }
            : null,
        color: barrierColor,
        semanticsLabel: barrierLabel,
      ),
    );
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final child = Builder(builder: _buildContent);
    return animationPolicy?.wrap(context, child) ?? child;
  }

  Widget _buildContent(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    bool showSideBar = mediaQuery.size.width > width;
    final eInk = animationPolicy?.animationsDisabled() == true;

    Widget body = widget;

    if (addTopPadding || addBottomPadding) {
      // 移除已由外层侧栏消费的 safe padding / view insets，避免子组件重复键盘避让
      body = MediaQuery(
        data: mediaQuery
            .removePadding(
              removeTop: addTopPadding,
              removeBottom: addBottomPadding,
            )
            .removeViewInsets(removeBottom: addBottomPadding),
        child: body,
      );
    }

    if (addTopPadding) {
      body = Padding(
        padding: EdgeInsets.only(top: mediaQuery.padding.top),
        child: body,
      );
    }

    final sideBarWidth = math.min(width, mediaQuery.size.width);
    final colors = context.colorScheme;
    final modern = context.modernTheme;
    final borderRadius = showSideBar
        ? BorderRadius.horizontal(
            left: Radius.circular(modern?.panelRadius ?? 16),
          )
        : BorderRadius.zero;

    body = Container(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: !eInk && showSideBar
            ? [
                BoxShadow(
                  color: colors.shadow.withValues(alpha: 0.18),
                  blurRadius: 16,
                  offset: const Offset(-4, 0),
                ),
              ]
            : null,
      ),
      constraints: BoxConstraints(maxWidth: sideBarWidth),
      height: mediaQuery.size.height,
      child: Material(
        color: modern != null && !eInk
            ? colors.surfaceContainerLow
            : useSurfaceTintColor
            ? eInk
                  ? colors.surfaceContainer
                  : Color.alphaBlend(
                      colors.surfaceTint.withAlpha(20),
                      colors.surface,
                    )
            : colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: borderRadius,
          side: showSideBar
              ? BorderSide(color: colors.outlineVariant)
              : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: EdgeInsets.only(
            right: mediaQuery.padding.right,
            bottom: addBottomPadding
                ? mediaQuery.padding.bottom + mediaQuery.viewInsets.bottom
                : 0,
          ),
          child: body,
        ),
      ),
    );

    if (App.isIOS) {
      body = IOSBackGestureDetector(
        enabledCallback: () => true,
        gestureWidth: 20.0,
        onStartPopGesture: () =>
            IOSBackGestureController(controller!, navigator!),
        child: body,
      );
    }

    return Align(alignment: Alignment.centerRight, child: body);
  }

  @override
  Duration get transitionDuration =>
      animationPolicy?.animationsDisabled() == true
      ? Duration.zero
      : const Duration(milliseconds: 300);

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
    if (animationPolicy?.animationsDisabled() == true) return child;
    var offset = Tween<Offset>(
      begin: const Offset(1, 0),
      end: const Offset(0, 0),
    );
    return SlideTransition(
      position: offset.animate(
        CurvedAnimation(parent: animation, curve: Curves.fastOutSlowIn),
      ),
      child: child,
    );
  }
}

Future<void> showSideBar(
  BuildContext context,
  Widget widget, {
  bool showBarrier = true,
  bool useSurfaceTintColor = false,
  bool dismissible = true,
  double width = 500,
  bool addTopPadding = false,
}) {
  return Navigator.of(context).push(
    SideBarRoute(
      InheritedTheme.captureAll(context, widget),
      animationPolicy: AnimationPolicy.maybeOf(context),
      showBarrier: showBarrier,
      useSurfaceTintColor: useSurfaceTintColor,
      dismissible: dismissible,
      width: width,
      addTopPadding: addTopPadding,
      addBottomPadding: true,
    ),
  );
}
