import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/app_page_route.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';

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
    this.reduceMotion = false,
  });

  final Widget widget;

  final AnimationPolicy? animationPolicy;
  final bool reduceMotion;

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
          side: showSideBar && (modern == null || eInk)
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
      reduceMotion || animationPolicy?.animationsDisabled() == true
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
    if (reduceMotion ||
        MediaQuery.disableAnimationsOf(context) ||
        animationPolicy?.animationsDisabled() == true) {
      return child;
    }
    var offset = Tween<Offset>(
      begin: const Offset(1, 0),
      end: const Offset(0, 0),
    );
    return SlideTransition(
      position: offset.animate(
        CurveTween(
          curve: context.modernTheme == null
              ? Curves.fastOutSlowIn
              : ModernTheme.settle,
        ).animate(animation),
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
      reduceMotion:
          MediaQuery.maybeDisableAnimationsOf(context) == true &&
          !AnimationPolicy.disabledOf(context),
      showBarrier: showBarrier,
      useSurfaceTintColor: useSurfaceTintColor,
      dismissible: dismissible,
      width: width,
      addTopPadding: addTopPadding,
      addBottomPadding: true,
    ),
  );
}

/// 窄屏的单列表与面板共用滑动手势。拥有多个独立滚动位置的页面
/// 由手柄控制面板高度，列表保留各自的定位和滚动控制器。
Future<T?> showAdaptivePanel<T>(
  BuildContext context, {
  required Widget Function(BuildContext, ScrollController) builder,
  double width = 460,
  bool independentScroll = false,
  bool useRootNavigator = false,
}) {
  final reduced = AnimationPolicy.reduceMotionOf(context);
  if (context.width > changePoint) {
    return Navigator.of(context, rootNavigator: useRootNavigator).push<T>(
      SideBarRoute<T>(
        InheritedTheme.captureAll(
          context,
          Builder(
            builder: (panel) =>
                builder(panel, PrimaryScrollController.of(panel)),
          ),
        ),
        width: width,
        animationPolicy: AnimationPolicy.maybeOf(context),
        reduceMotion: reduced && !AnimationPolicy.disabledOf(context),
      ),
    );
  }
  return showModalBottomSheet<T>(
    context: context,
    useRootNavigator: useRootNavigator,
    isScrollControlled: true,
    useSafeArea: true,
    enableDrag: false,
    backgroundColor: Colors.transparent,
    elevation: 0,
    sheetAnimationStyle: reduced
        ? AnimationStyle.noAnimation
        : const AnimationStyle(
            duration: ModernTheme.sheet,
            reverseDuration: ModernTheme.switchPage,
          ),
    builder: (sheet) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(sheet).bottom),
      child: MediaQuery.removeViewInsets(
        context: sheet,
        removeBottom: true,
        child: _SnapPanel(
          builder: builder,
          independentScroll: independentScroll,
        ),
      ),
    ),
  );
}

class _SnapPanel extends StatefulWidget {
  const _SnapPanel({required this.builder, required this.independentScroll});

  final Widget Function(BuildContext, ScrollController) builder;
  final bool independentScroll;

  @override
  State<_SnapPanel> createState() => _SnapPanelState();
}

class _SnapPanelState extends State<_SnapPanel> {
  static const _half = 0.56;
  static const _full = 0.92;
  final _extent = DraggableScrollableController();

  @override
  void dispose() {
    _extent.dispose();
    super.dispose();
  }

  void _settle(double velocity) {
    if (!_extent.isAttached) return;
    final size = _extent.size;
    if (size < 0.44 || (velocity > 800 && size <= _half)) {
      Navigator.maybePop(context);
      return;
    }
    final expand = velocity.abs() > 400
        ? velocity < 0
        : size > (_half + _full) / 2;
    final target = expand ? _full : _half;
    if (AnimationPolicy.reduceMotionOf(context)) {
      _extent.jumpTo(target);
    } else {
      _extent.animateTo(
        target,
        duration: ModernTheme.switchPage,
        curve: ModernTheme.ease,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final reduced = AnimationPolicy.reduceMotionOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        // 横屏、键盘弹出或大字号时为固定标题和底部操作留出空间。
        final short =
            constraints.maxHeight < 560 ||
            (constraints.maxHeight < 660 &&
                MediaQuery.textScalerOf(context).scale(16) > 26);
        return DraggableScrollableSheet(
          controller: _extent,
          expand: false,
          minChildSize: short ? _full : 0.34,
          initialChildSize: short ? _full : _half,
          maxChildSize: _full,
          shouldCloseOnMinExtent: !short,
          snap: !short,
          snapSizes: short ? null : const [_half],
          snapAnimationDuration: reduced
              ? const Duration(milliseconds: 1)
              : ModernTheme.switchPage,
          builder: (context, scroll) {
            Widget handle = SizedBox(
              height: 32,
              width: double.infinity,
              child: Center(
                child: Container(
                  width: 40,
                  height: 5,
                  decoration: BoxDecoration(
                    color: colors.onSurfaceVariant.withValues(alpha: 0.38),
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
            );
            if (widget.independentScroll) {
              handle = SingleChildScrollView(
                controller: scroll,
                physics: const NeverScrollableScrollPhysics(),
                child: handle,
              );
            }
            return Material(
              color: colors.surfaceContainerLow,
              borderRadius: BorderRadius.vertical(
                top: Radius.circular(context.modernTheme?.sheetRadius ?? 28),
              ),
              clipBehavior: Clip.antiAlias,
              child: SafeArea(
                top: false,
                child: Column(
                  children: [
                    if (!short)
                      Semantics(
                        button: true,
                        label: '${"Expand".tl} / ${"Collapse".tl}',
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            if (_extent.isAttached) {
                              _settle(_extent.size > _half ? 500 : -500);
                            }
                          },
                          onVerticalDragUpdate: (details) {
                            if (!_extent.isAttached) return;
                            _extent.jumpTo(
                              (_extent.size -
                                      details.delta.dy / constraints.maxHeight)
                                  .clamp(0.35, _full),
                            );
                          },
                          onVerticalDragEnd: (details) =>
                              _settle(details.primaryVelocity ?? 0),
                          onVerticalDragCancel: () => _settle(0),
                          child: handle,
                        ),
                      ),
                    Expanded(child: widget.builder(context, scroll)),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}
