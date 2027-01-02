import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/volume_navigation.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/app_page_route.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/foundation/edge_back_gesture.dart';
import 'package:window_manager/window_manager.dart';

import 'consts.dart';
import 'gesture.dart';
import 'scroll.dart';
import 'window_frame.dart';

class PaneItemEntry {
  String label;

  IconData icon;

  IconData activeIcon;

  PaneItemEntry({
    required this.label,
    required this.icon,
    required this.activeIcon,
  });
}

class NaviPane extends StatefulWidget {
  const NaviPane({
    required this.paneItems,
    required this.paneActions,
    this.showTopBar = true,
    required this.pageBuilder,
    this.pageIds,
    this.footerPageIds = const [],
    this.initialPage = 0,
    this.onPageChanged,
    required this.observer,
    this.additionalNavigatorObservers = const [],
    required this.navigatorKey,
    super.key,
  });

  final List<PaneItemEntry> paneItems;

  /// Stable destination IDs corresponding to [paneItems].
  /// Callers that omit this keep the original zero-based IDs.
  final List<int>? pageIds;

  /// 固定在侧栏底部的入口。只有现代风格的底栏也将这些入口独立放在左侧。
  final List<int> footerPageIds;

  final List<Widget> paneActions;
  final bool showTopBar;

  final Widget Function(int page) pageBuilder;

  final void Function(int index)? onPageChanged;

  final int initialPage;

  final NaviObserver observer;

  final List<NavigatorObserver> additionalNavigatorObservers;

  final GlobalKey<NavigatorState> navigatorKey;

  @override
  State<NaviPane> createState() => NaviPaneState();

  static NaviPaneState of(BuildContext context) {
    return context.findAncestorStateOfType<NaviPaneState>()!;
  }
}

typedef NaviItemTapListener = void Function(int);

class NaviPaneState extends State<NaviPane>
    with SingleTickerProviderStateMixin, WindowListener {
  final _volumeNavigationObserver = VolumeNavigationObserver();
  bool _canPop = true;
  bool _windowMinimized = false;
  bool _snapOnRestore = false;

  late int _currentPage = _resolvePage(widget.initialPage);
  int? _pageAfterPop;

  int _pageIdAt(int index) => widget.pageIds?[index] ?? index;

  List<int> get _footerIndices => [
    for (var i = 0; i < widget.paneItems.length; i++)
      if (widget.footerPageIds.contains(_pageIdAt(i))) i,
  ];

  List<int> get _mainIndices => [
    for (var i = 0; i < widget.paneItems.length; i++)
      if (!widget.footerPageIds.contains(_pageIdAt(i))) i,
  ];

  PaneItemEntry get _currentItem =>
      widget.paneItems[widget.pageIds?.indexOf(currentPage) ?? currentPage];

  int _resolvePage(int page) {
    for (var i = 0; i < widget.paneItems.length; i++) {
      if (_pageIdAt(i) == page) return page;
    }
    return _pageIdAt(0);
  }

  int get currentPage => _currentPage;

  set currentPage(int value) {
    value = _resolvePage(value);
    if (value == _currentPage) return;
    _currentPage = value;
    widget.onPageChanged?.call(value);
  }

  void Function()? mainViewUpdateHandler;

  late AnimationController controller;

  final _naviItemTapListeners = <NaviItemTapListener>[];

  void addNaviItemTapListener(NaviItemTapListener listener) {
    _naviItemTapListeners.add(listener);
  }

  void removeNaviItemTapListener(NaviItemTapListener listener) {
    _naviItemTapListeners.remove(listener);
  }

  static const _kBottomBarHeight = 58.0;

  static const _kFoldedSideBarWidth = 72.0;

  static const _kSideBarWidth = 224.0;

  static const _kTopBarHeight = 48.0;
  static const _modernTopHeight = 60.0;

  double get _bottomNavigationHeight => context.modernTheme == null
      ? _kBottomBarHeight
      : 14 + math.max(64.0, 52.0 * _footerIndices.length);

  double get bottomBarHeight =>
      _bottomNavigationHeight + MediaQuery.of(context).padding.bottom;

  void onNavigatorStateChange() {
    onRebuild(context);
  }

  void updatePage(int index) {
    index = _resolvePage(index);
    for (var listener in _naviItemTapListeners) {
      listener(index);
    }
    if (_pageAfterPop != null) {
      _pageAfterPop = index;
      return;
    }
    final routes = widget.observer.routes;
    if (routes.length > 1) {
      final navigator = widget.navigatorKey.currentState!;
      final aboveRoot = routes.elementAt(1);
      navigator.popUntil((route) => route.isFirst);
      if (aboveRoot is PageRoute && currentPage != index) {
        // 返回主页面的转场结束前保持原栏目激活，否则 Hero 会跳过封面并留下占位。
        _pageAfterPop = index;
        aboveRoot.completed.then((_) {
          final target = _pageAfterPop!;
          _pageAfterPop = null;
          if (!mounted ||
              widget.navigatorKey.currentState != navigator ||
              navigator.canPop()) {
            return;
          }
          _switchPage(target);
        });
        return;
      }
    }
    _switchPage(index);
  }

  void _switchPage(int index) {
    if (currentPage == index) {
      return;
    }
    setState(() {
      currentPage = index;
    });
    mainViewUpdateHandler?.call();
  }

  @override
  void initState() {
    assert(widget.paneItems.isNotEmpty);
    assert(
      widget.pageIds == null ||
          widget.pageIds!.length == widget.paneItems.length,
    );
    controller = AnimationController(
      duration: const Duration(milliseconds: 250),
      lowerBound: 0,
      upperBound: 3,
      vsync: this,
    );
    widget.observer.addListener(onNavigatorStateChange);
    if (App.isWindows) windowManager.addListener(this);
    super.initState();
  }

  @override
  void didUpdateWidget(covariant NaviPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    assert(widget.paneItems.isNotEmpty);
    assert(
      widget.pageIds == null ||
          widget.pageIds!.length == widget.paneItems.length,
    );
    final previousPage = _currentPage;
    _currentPage = _resolvePage(_currentPage);
    mainViewUpdateHandler?.call();
    if (previousPage != _currentPage) {
      final nextPage = _currentPage;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && currentPage == nextPage) {
          widget.onPageChanged?.call(nextPage);
        }
      });
    }
  }

  @override
  void dispose() {
    if (App.isWindows) windowManager.removeListener(this);
    controller.dispose();
    widget.observer.removeListener(onNavigatorStateChange);
    super.dispose();
  }

  @override
  void onWindowMinimize() {
    _windowMinimized = true;
    controller.stop();
  }

  @override
  void onWindowRestore() {
    if (!_windowMinimized) return;
    setState(() {
      _windowMinimized = false;
      _snapOnRestore = true;
    });
  }

  // Windows 从最小化回到最大化时只发送 maximize 事件。
  @override
  void onWindowMaximize() => onWindowRestore();

  double targetFormContext(BuildContext context) {
    var width = MediaQuery.of(context).size.width;
    double target = 0;
    if (width > changePoint) {
      target = 2;
    }
    if (width > changePoint2 &&
        WindowFrame.maybeOf(context)?.sidebarCollapsed != true) {
      target = 3;
    }
    return target;
  }

  double? animationTarget;

  void onRebuild(BuildContext context) {
    if (_windowMinimized) return;
    double target = targetFormContext(context);
    if (AnimationPolicy.reduceMotionOf(context) || _snapOnRestore) {
      _snapOnRestore = false;
      if (controller.value != target || controller.isAnimating) {
        controller.value = target;
      }
      animationTarget = target;
      return;
    }
    if (controller.value != target || animationTarget != target) {
      if (controller.isAnimating) {
        if (animationTarget == target) {
          return;
        } else {
          controller.stop();
        }
      }
      controller.animateTo(target);
      animationTarget = target;
    }
  }

  @override
  Widget build(BuildContext context) {
    onRebuild(context);
    final mq = MediaQuery.of(context);
    final mobileLandscape =
        App.isMobile && mq.orientation == Orientation.landscape;
    final sideInsets = mobileLandscape
        ? EdgeInsets.only(
            left: math.max(mq.viewPadding.left, mq.systemGestureInsets.left),
            right: math.max(mq.viewPadding.right, mq.systemGestureInsets.right),
          )
        : targetFormContext(context) >= 2
        ? EdgeInsets.only(
            left: mq.viewPadding.left,
            right: mq.viewPadding.right,
          )
        : EdgeInsets.zero;
    return _NaviPopScope(
      action: () {
        final nav = App.mainNavigatorKey?.currentState;
        if (nav != null && nav.canPop()) {
          nav.maybePop();
        }
      },
      popGesture: App.isIOS && !App.isDesktop && context.width >= changePoint,
      child: AnimatedBuilder(
        animation: controller,
        child: buildMainView(),
        builder: (context, child) {
          final value = controller.value;
          Widget content = Stack(
            children: [
              Positioned(
                left: _kFoldedSideBarWidth * ((value - 2.0).clamp(-1.0, 0.0)),
                top: 0,
                bottom: 0,
                child: ExcludeFocus(excluding: value < 2, child: buildLeft()),
              ),
              Positioned.fill(
                left:
                    _kFoldedSideBarWidth * ((value - 1).clamp(0, 1)) +
                    (_kSideBarWidth - _kFoldedSideBarWidth) *
                        ((value - 2).clamp(0, 1)),
                child: child!,
              ),
            ],
          );
          if (sideInsets != EdgeInsets.zero) {
            content = Padding(padding: sideInsets, child: content);
          }
          return content;
        },
      ),
    );
  }

  Widget buildMainView() {
    return _NaviHeroScope(
      key: ValueKey(widget.navigatorKey),
      child: PopScope(
        canPop: _canPop,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop && !_canPop) {
            widget.navigatorKey.currentState?.maybePop(result);
          }
        },
        child: NotificationListener<NavigationNotification>(
          onNotification: (NavigationNotification notification) {
            final bool nextCanPop = !notification.canHandlePop;
            if (nextCanPop != _canPop) {
              setState(() {
                _canPop = nextCanPop;
              });
            }
            return false;
          },
          child: Navigator(
            observers: [
              widget.observer,
              _volumeNavigationObserver,
              ...widget.additionalNavigatorObservers,
            ],
            key: widget.navigatorKey,
            onGenerateRoute: (settings) => AppPageRoute(
              preventRebuild: false,
              builder: (context) {
                return _NaviMainView(state: this);
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget buildMainViewContent() {
    return widget.pageBuilder(currentPage);
  }

  Widget buildTop(BuildContext context, {required bool compact}) {
    if (!widget.showTopBar) return const SizedBox.shrink();
    final modern = context.modernTheme != null;
    final duration = AnimationPolicy.durationOf(context, ModernTheme.feedback);
    final title = Text(
      _currentItem.label,
      style: modern
          ? null
          : const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    final colors = context.colorScheme;
    return Material(
      type: modern ? MaterialType.transparency : MaterialType.canvas,
      child: AnimatedContainer(
        duration: modern ? duration : Duration.zero,
        curve: ModernTheme.ease,
        // 透明标题栏也要接住空隙中的点击，避免打开已滚到栏后的漫画。
        color: modern ? Colors.transparent : null,
        padding: const EdgeInsets.only(left: 16, right: 8),
        height: modern && !compact ? _modernTopHeight : _kTopBarHeight,
        width: double.infinity,
        child: Row(
          children: [
            Expanded(
              child: modern
                  ? Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: AnimatedSwitcher(
                        duration: duration,
                        switchInCurve: ModernTheme.ease,
                        layoutBuilder: (shown, previous) => Stack(
                          alignment: AlignmentDirectional.centerStart,
                          children: [...previous, ?shown],
                        ),
                        child: AnimatedDefaultTextStyle(
                          key: ValueKey(currentPage),
                          duration: duration,
                          curve: ModernTheme.ease,
                          style: Theme.of(context).textTheme.titleLarge!
                              .copyWith(fontSize: compact ? 20 : 26),
                          child: title,
                        ),
                      ),
                    )
                  : title,
            ),
            if (!modern)
              ...widget.paneActions
            else
              for (final action in widget.paneActions)
                Padding(
                  padding: const EdgeInsetsDirectional.only(start: 4),
                  child: IconButtonTheme(
                    data: IconButtonThemeData(
                      style:
                          (Theme.of(context).iconButtonTheme.style ??
                                  const ButtonStyle())
                              .copyWith(
                                backgroundColor: WidgetStatePropertyAll(
                                  colors.surfaceContainerLow,
                                ),
                                foregroundColor: WidgetStatePropertyAll(
                                  colors.onSurface,
                                ),
                                shape: const WidgetStatePropertyAll(
                                  CircleBorder(),
                                ),
                                elevation: WidgetStatePropertyAll(
                                  AnimationPolicy.disabledOf(context) ? 0 : 2,
                                ),
                                shadowColor: WidgetStatePropertyAll(
                                  colors.shadow.withValues(alpha: .22),
                                ),
                              ),
                    ),
                    child: action,
                  ),
                ),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomEntry(int index) {
    return SizedBox(
      height: _kBottomBarHeight,
      child: _SingleBottomNaviWidget(
        enabled: currentPage == _pageIdAt(index),
        entry: widget.paneItems[index],
        onTap: () => updatePage(_pageIdAt(index)),
        key: ValueKey(_pageIdAt(index)),
      ),
    );
  }

  Widget buildBottom(BuildContext context) {
    if (context.modernTheme != null) {
      final footerIndices = _footerIndices;
      final mainIndices = _mainIndices;
      Widget dock(List<int> indices) => ModernNavigationBar(
        items: [for (final i in indices) widget.paneItems[i]],
        selectedIndex: indices.indexWhere((i) => _pageIdAt(i) == currentPage),
        onSelected: (index) => updatePage(_pageIdAt(indices[index])),
      );
      return SizedBox(
        height: _bottomNavigationHeight,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (footerIndices.isNotEmpty)
                SizedBox(
                  width: 56,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final index in footerIndices)
                        SizedBox(height: 52, child: dock([index])),
                    ],
                  ),
                ),
              if (mainIndices.isNotEmpty)
                Expanded(
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: Padding(
                      padding: EdgeInsets.only(
                        left: footerIndices.isEmpty ? 0 : 8,
                      ),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: math.max(112, mainIndices.length * 112.0),
                        ),
                        child: SizedBox(height: 64, child: dock(mainIndices)),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    }
    return Material(
      textStyle: Theme.of(context).textTheme.labelSmall,
      elevation: 0,
      child: Container(
        height: _bottomNavigationHeight,
        foregroundDecoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              color: Theme.of(context).colorScheme.outlineVariant,
              width: 1,
            ),
          ),
        ),
        // 经典风格的「左下角」只适用于侧栏，底栏保持单排和原始顺序。
        child: Row(
          children: [
            for (var i = 0; i < widget.paneItems.length; i++)
              Expanded(child: _buildBottomEntry(i)),
          ],
        ),
      ),
    );
  }

  Widget buildLeft() {
    final value = controller.value;
    final frame = WindowFrame.maybeOf(context);
    final showToggle =
        frame != null &&
        frame.isWindowFrameHidden &&
        frame.toggleSidebar != null;
    final mq = MediaQuery.of(context);
    // 经典桌面标题栏通过 padding.top 预留高度，现代标题栏已在内容区域之外。
    final topPadding = math.max(
      mq.padding.top,
      math.max(mq.viewPadding.top, mq.viewInsets.top),
    );
    final bottomPadding = math.max(
      mq.padding.bottom,
      math.max(mq.viewPadding.bottom, mq.viewInsets.bottom),
    );
    final dividerColor = Theme.of(context).colorScheme.outlineVariant;
    return Material(
      color: context.modernTheme == null
          ? null
          : context.colorScheme.surfaceContainerLow,
      child: SizedBox(
        width:
            _kFoldedSideBarWidth +
            (_kSideBarWidth - _kFoldedSideBarWidth) * ((value - 2).clamp(0, 1)),
        height: double.infinity,
        child: Stack(
          children: [
            Positioned.fill(
              top: topPadding,
              bottom: bottomPadding,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final main = _mainIndices;
                  final footer = _footerIndices;
                  Widget entries(List<int> indices) {
                    final modern = context.modernTheme != null;
                    final selected = indices.indexWhere(
                      (i) => _pageIdAt(i) == currentPage,
                    );
                    final itemHeight = math.max(
                      52.0,
                      MediaQuery.textScalerOf(context).scale(16) + 24,
                    );
                    final tiles = Column(
                      children: [
                        for (final index in indices)
                          SizedBox(
                            height: modern ? itemHeight : null,
                            child: _buildSideEntry(
                              index,
                              showTitle: modern ? value > 2.4 : value == 3,
                            ),
                          ),
                      ],
                    );
                    return SingleChildScrollView(
                      primary: false,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: !modern
                          ? tiles
                          : Stack(
                              children: [
                                tiles,
                                if (selected >= 0)
                                  AnimatedPositionedDirectional(
                                    duration: AnimationPolicy.durationOf(
                                      context,
                                      ModernTheme.selection,
                                    ),
                                    curve: ModernTheme.settle,
                                    start: 0,
                                    top: (selected + 0.5) * itemHeight - 10,
                                    child: IgnorePointer(
                                      child: Container(
                                        width: 3,
                                        height: 20,
                                        decoration: BoxDecoration(
                                          color: context.colorScheme.primary,
                                          borderRadius: BorderRadius.circular(
                                            3,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                    );
                  }

                  final inset = math.min(16.0, constraints.maxHeight / 8);
                  // 现代导航首项本身高 52，与设置栏和详情栏的标题对齐。
                  final top = showToggle
                      ? math.min(
                          kMinInteractiveDimension,
                          constraints.maxHeight / 2,
                        )
                      : context.modernTheme == null
                      ? inset
                      : 0.0;
                  final height = constraints.maxHeight - top - inset;
                  return Padding(
                    padding: EdgeInsets.only(bottom: inset),
                    child: Column(
                      children: [
                        SizedBox(
                          height: top,
                          child: showToggle
                              ? Align(
                                  alignment: AlignmentDirectional.centerStart,
                                  child: Padding(
                                    padding: const EdgeInsetsDirectional.only(
                                      start: 12,
                                    ),
                                    child: IconButton(
                                      key: const Key(
                                        'fullscreen-sidebar-toggle',
                                      ),
                                      tooltip:
                                          (frame.sidebarCollapsed
                                                  ? 'Expand sidebar'
                                                  : 'Collapse sidebar')
                                              .tl,
                                      icon: Icon(
                                        frame.sidebarCollapsed
                                            ? Icons.menu
                                            : Icons.menu_open,
                                      ),
                                      onPressed: frame.toggleSidebar,
                                    ),
                                  ),
                                )
                              : null,
                        ),
                        Expanded(child: entries(main)),
                        if (footer.isNotEmpty)
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight: main.isEmpty ? height : height * 0.7,
                            ),
                            child: entries(footer),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
            Positioned(
              top: topPadding,
              right: 0,
              bottom: bottomPadding,
              child: ColoredBox(
                color: dividerColor,
                child: const SizedBox(width: 1),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSideEntry(int index, {required bool showTitle}) {
    return _SideNaviWidget(
      enabled: currentPage == _pageIdAt(index),
      entry: widget.paneItems[index],
      showTitle: showTitle,
      labelOpacity: ((controller.value - 2.4) / 0.6).clamp(0.0, 1.0),
      onTap: () => updatePage(_pageIdAt(index)),
      key: ValueKey(_pageIdAt(index)),
    );
  }
}

class _SideNaviWidget extends StatelessWidget {
  const _SideNaviWidget({
    required this.enabled,
    required this.entry,
    required this.onTap,
    required this.showTitle,
    required this.labelOpacity,
    super.key,
  });

  final bool enabled;

  final PaneItemEntry entry;

  final VoidCallback onTap;

  final bool showTitle;
  final double labelOpacity;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final modern = context.modernTheme;
    final radius = BorderRadius.circular(modern?.controlRadius ?? 12);
    final foreground = enabled
        ? colorScheme.primary
        : colorScheme.onSurfaceVariant;
    final icon = Icon(
      enabled ? entry.activeIcon : entry.icon,
      color: modern == null ? null : foreground,
    );
    final item = ClickInkWell(
      borderRadius: radius,
      onTap: onTap,
      child: AnimatedContainer(
        duration: AnimationPolicy.durationOf(
          context,
          const Duration(milliseconds: 180),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        constraints: BoxConstraints(minHeight: modern == null ? 38 : 44),
        decoration: BoxDecoration(
          color: enabled
              ? modern == null
                    ? colorScheme.primaryContainer
                    : colorScheme.primary.withValues(alpha: 0.11)
              : null,
          borderRadius: radius,
        ),
        child: showTitle
            ? Row(
                children: [
                  icon,
                  const SizedBox(width: 12),
                  Expanded(
                    child: Opacity(
                      opacity: modern == null ? 1 : labelOpacity,
                      child: Text(
                        entry.label,
                        style: modern == null
                            ? null
                            : TextStyle(
                                color: foreground,
                                fontWeight: enabled
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                              ),
                        maxLines: modern == null ? 2 : 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              )
            : Align(alignment: Alignment.centerLeft, child: icon),
      ),
    );
    return (showTitle
            ? item
            : Semantics(
                container: true,
                label: entry.label,
                selected: enabled,
                button: true,
                child: Tooltip(
                  message: entry.label,
                  excludeFromSemantics: true,
                  child: item,
                ),
              ))
        .paddingVertical(4);
  }
}

/// 主导航和外观预览共用同一条指示器，索引只表示当前可见项的顺序。
class ModernNavigationBar extends StatelessWidget {
  const ModernNavigationBar({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onSelected,
  });

  final List<PaneItemEntry> items;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final duration = AnimationPolicy.durationOf(context, ModernTheme.selection);
    return Material(
      shape: const StadiumBorder(),
      color: colors.surfaceContainerLow,
      surfaceTintColor: Colors.transparent,
      elevation: AnimationPolicy.disabledOf(context) ? 0 : 5,
      shadowColor: colors.shadow.withValues(alpha: 0.24),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: LayoutBuilder(
          builder: (context, box) {
            final width = box.maxWidth / items.length;
            final labels =
                width >= 58 &&
                box.maxHeight >= 51 &&
                MediaQuery.textScalerOf(context).scale(11) <= 14;
            return Stack(
              fit: StackFit.expand,
              children: [
                if (selectedIndex >= 0)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(end: selectedIndex.toDouble()),
                      duration: duration,
                      curve: ModernTheme.settle,
                      builder: (context, position, child) {
                        // 位移与伸展共用一条时间线，连点时从当前位置继续。
                        final index = position.clamp(0.0, items.length - 1.0);
                        final distance = (index - selectedIndex).abs().clamp(
                          0.0,
                          1.0,
                        );
                        final stretch = math.sin(math.pi * distance);
                        final direction =
                            Directionality.of(context) == TextDirection.ltr
                            ? 1
                            : -1;
                        return FractionalTranslation(
                          translation: Offset(direction * index, 0),
                          child: Transform.scale(
                            scaleX: 1 + 0.11 * stretch,
                            scaleY: 1 - 0.04 * stretch,
                            child: child,
                          ),
                        );
                      },
                      child: Container(
                        width: width,
                        height: box.maxHeight,
                        decoration: ShapeDecoration(
                          color: colors.primaryContainer,
                          shape: const StadiumBorder(),
                        ),
                      ),
                    ),
                  ),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < items.length; i++)
                      Expanded(child: _item(context, i, labels)),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _item(BuildContext context, int index, bool labels) {
    final item = items[index];
    final selected = selectedIndex == index;
    final colors = context.colorScheme;
    final color = selected
        ? colors.onPrimaryContainer
        : colors.onSurfaceVariant;
    return Semantics(
      label: item.label,
      button: true,
      selected: selected,
      onTap: () => onSelected(index),
      excludeSemantics: true,
      child: Tooltip(
        message: item.label,
        child: ClickInkWell(
          customBorder: const StadiumBorder(),
          onTap: () => onSelected(index),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              AnimatedScale(
                scale: selected ? 1.06 : 1,
                curve: ModernTheme.ease,
                duration: AnimationPolicy.durationOf(
                  context,
                  ModernTheme.feedback,
                ),
                child: Icon(
                  selected ? item.activeIcon : item.icon,
                  color: color,
                  size: 23,
                ),
              ),
              if (labels)
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 2, 4, 0),
                  child: Text(
                    item.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: color,
                      height: 1.15,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SingleBottomNaviWidget extends StatefulWidget {
  const _SingleBottomNaviWidget({
    required this.enabled,
    required this.entry,
    required this.onTap,
    super.key,
  });

  final bool enabled;

  final PaneItemEntry entry;

  final VoidCallback onTap;

  @override
  State<_SingleBottomNaviWidget> createState() =>
      _SingleBottomNaviWidgetState();
}

class _SingleBottomNaviWidgetState extends State<_SingleBottomNaviWidget>
    with SingleTickerProviderStateMixin {
  late AnimationController controller;

  bool isHovering = false;

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _SingleBottomNaviWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled) {
      if (AnimationPolicy.disabledOf(context)) {
        controller.value = widget.enabled ? 1 : 0;
      } else if (widget.enabled) {
        controller.forward(from: 0);
      } else {
        controller.reverse(from: 1);
      }
    }
  }

  @override
  void initState() {
    super.initState();
    controller = AnimationController(
      value: widget.enabled ? 1 : 0,
      vsync: this,
      duration: fastAnimationDuration,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AnimationPolicy.disabledOf(context)) {
      controller.value = widget.enabled ? 1 : 0;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      label: widget.entry.label,
      selected: widget.enabled,
      button: true,
      child: AnimatedBuilder(
        animation: CurvedAnimation(parent: controller, curve: Curves.ease),
        builder: (context, child) {
          return MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (details) => setState(() => isHovering = true),
            onExit: (details) => setState(() => isHovering = false),
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: widget.onTap,
              child: buildContent(),
            ),
          );
        },
      ),
    );
  }

  Widget buildContent() {
    final value = controller.value;
    final colorScheme = Theme.of(context).colorScheme;
    const height = 28.0;
    final selectedColor = colorScheme.secondaryContainer;
    final icon = Icon(
      widget.enabled ? widget.entry.activeIcon : widget.entry.icon,
    );
    return Center(
      child: Container(
        width: 64,
        height: height,
        decoration: BoxDecoration(
          borderRadius: const BorderRadius.all(Radius.circular(32)),
          color: isHovering ? colorScheme.surfaceContainer : Colors.transparent,
        ),
        child: Center(
          child: Container(
            width: 32 + value * 32,
            height: height,
            decoration: BoxDecoration(
              borderRadius: const BorderRadius.all(Radius.circular(32)),
              color: value != 0 ? selectedColor : Colors.transparent,
            ),
            child: Center(child: icon),
          ),
        ),
      ),
    );
  }
}

class NaviObserver extends NavigatorObserver implements Listenable {
  var routes = Queue<Route>();

  int get pageCount {
    int count = 0;
    for (var route in routes) {
      if (route is AppPageRoute) {
        count++;
      }
    }
    return count;
  }

  @override
  void didPop(Route route, Route? previousRoute) {
    routes.removeLast();
    notifyListeners();
  }

  @override
  void didPush(Route route, Route? previousRoute) {
    routes.addLast(route);
    notifyListeners();
  }

  @override
  void didRemove(Route route, Route? previousRoute) {
    routes.remove(route);
    notifyListeners();
  }

  @override
  void didReplace({Route? newRoute, Route? oldRoute}) {
    routes.remove(oldRoute);
    if (newRoute != null) {
      routes.add(newRoute);
    }
    notifyListeners();
  }

  List<VoidCallback> listeners = [];

  @override
  void addListener(VoidCallback listener) {
    listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners.remove(listener);
  }

  void notifyListeners() {
    for (var listener in listeners) {
      listener();
    }
  }
}

class _NaviPopScope extends StatefulWidget {
  const _NaviPopScope({
    required this.child,
    this.popGesture = false,
    required this.action,
  });

  final Widget child;
  final bool popGesture;
  final VoidCallback action;

  @override
  State<_NaviPopScope> createState() => _NaviPopScopeState();
}

class _NaviPopScopeState extends State<_NaviPopScope> {
  double _progress = 0;
  bool _userGestureStarted = false;

  bool _isGestureEnabled() {
    if (!widget.popGesture) return false;
    if (App.isDesktop) return false;
    final nav = App.mainNavigatorKey?.currentState;
    if (nav == null || !nav.canPop() || nav.userGestureInProgress) {
      return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return EdgeBackGestureDetector(
      enabled: _isGestureEnabled,
      onStart: () {
        _progress = 0;
        final nav = App.mainNavigatorKey?.currentState;
        if (nav != null && !nav.userGestureInProgress) {
          nav.didStartUserGesture();
          _userGestureStarted = true;
        }
      },
      onUpdate: (delta) => _progress = (_progress + delta).clamp(0, 1),
      onEnd: (velocity) {
        final shouldPop = velocity.abs() >= 1
            ? velocity > 0 && _progress >= 0.1
            : _progress >= 0.5;
        _progress = 0;
        if (_userGestureStarted) {
          _userGestureStarted = false;
          App.mainNavigatorKey?.currentState?.didStopUserGesture();
        }
        if (shouldPop) {
          final nav = App.mainNavigatorKey?.currentState;
          if (nav != null && nav.canPop()) {
            widget.action();
          }
        }
      },
      onCancel: () {
        _progress = 0;
        if (_userGestureStarted) {
          _userGestureStarted = false;
          App.mainNavigatorKey?.currentState?.didStopUserGesture();
        }
      },
      child: widget.child,
    );
  }
}

class _NaviHeroScope extends StatefulWidget {
  const _NaviHeroScope({required this.child, super.key});

  final Widget child;

  @override
  State<_NaviHeroScope> createState() => _NaviHeroScopeState();
}

class _NaviHeroScopeState extends State<_NaviHeroScope> {
  // Keep active cover flights attached until their navigator is removed.
  late final _controller = MaterialApp.createMaterialHeroController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      HeroControllerScope(controller: _controller, child: widget.child);
}

class _NaviMainView extends StatefulWidget {
  const _NaviMainView({required this.state});

  final NaviPaneState state;

  @override
  State<_NaviMainView> createState() => _NaviMainViewState();
}

class _NaviMainViewState extends State<_NaviMainView> {
  NaviPaneState get state => widget.state;
  final _compactHeaders = ValueNotifier<Set<int>>({});

  @override
  void dispose() {
    _compactHeaders.dispose();
    super.dispose();
  }

  bool _trackScroll(ScrollUpdateNotification notice) {
    if (notice.depth != 0 ||
        notice.metrics.axis != Axis.vertical ||
        !state.widget.showTopBar ||
        context.modernTheme == null) {
      return false;
    }
    final page = state.currentPage;
    final compact = _compactHeaders.value.contains(page);
    // 收起和展开使用两个阈值，避免内容区高度变化导致标题反复跳动。
    final offset = notice.metrics.extentBefore;
    if (!compact && offset > 48) {
      _compactHeaders.value = {..._compactHeaders.value, page};
    } else if (compact && offset < 8) {
      _compactHeaders.value = {..._compactHeaders.value}..remove(page);
    }
    return false;
  }

  @override
  void initState() {
    state.mainViewUpdateHandler = () {
      setState(() {});
    };
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme != null;
    final padding = context.padding;
    final showTop = state.widget.showTopBar;
    final surface = context.colorScheme.surface;
    final header = ValueListenableBuilder(
      valueListenable: _compactHeaders,
      builder: (context, compact, _) =>
          state.buildTop(context, compact: compact.contains(state.currentPage)),
    );
    return AnimatedBuilder(
      animation: state.controller,
      child: MediaQuery.removePadding(
        context: context,
        removeTop: true,
        child: NotificationListener<ScrollUpdateNotification>(
          onNotification: _trackScroll,
          child: AnimatedSwitcher(
            duration: AnimationPolicy.durationOf(
              context,
              fastAnimationDuration,
            ),
            child: state.buildMainViewContent(),
          ),
        ),
      ),
      builder: (context, content) {
        final showBottom = state.controller.value < 2;
        final dock = showBottom ? state._bottomNavigationHeight : 0.0;
        final top =
            padding.top +
            (modern
                ? NaviPaneState._modernTopHeight
                : NaviPaneState._kTopBarHeight);
        final bottom = dock + padding.bottom;
        // 布局层级在切换主题和跨过分栏断点时保持不变，避免重建页面导航器。
        return Stack(
          children: [
            Positioned.fill(
              top: !showTop
                  ? padding.top
                  : modern
                  ? 0
                  : top,
              bottom: modern || !showBottom ? 0 : bottom,
              child: NavigationInsets(
                insets: modern
                    ? EdgeInsets.only(top: showTop ? top : 0, bottom: dock)
                    : EdgeInsets.zero,
                child: content!,
              ),
            ),
            if (showTop && modern)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: top + 18,
                child: _EdgeFade(surface: surface, top: true),
              ),
            if (showTop)
              Positioned(top: padding.top, left: 0, right: 0, child: header),
            if (showBottom && modern)
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                height: bottom + 14,
                child: _EdgeFade(surface: surface, top: false),
              ),
            if (showBottom)
              Positioned(
                bottom: padding.bottom,
                left: 0,
                right: 0,
                child: state.buildBottom(context),
              ),
          ],
        );
      },
    );
  }
}

class _EdgeFade extends StatelessWidget {
  const _EdgeFade({required this.surface, required this.top});

  final Color surface;
  final bool top;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: top ? Alignment.topCenter : Alignment.bottomCenter,
          end: top ? Alignment.bottomCenter : Alignment.topCenter,
          colors: [
            surface.withValues(alpha: top ? .99 : .68),
            surface.withValues(alpha: top ? .88 : .28),
            surface.withValues(alpha: 0),
          ],
          stops: [0, top ? .58 : .46, 1],
        ),
      ),
    ),
  );
}
