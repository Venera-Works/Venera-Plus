import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

import 'effects.dart';
import 'gesture.dart';
import 'scroll.dart';

class AppbarLeadingScope extends InheritedWidget {
  const AppbarLeadingScope({
    super.key,
    required this.leading,
    required super.child,
  });

  final Widget? leading;

  static Widget? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppbarLeadingScope>()?.leading;

  @override
  bool updateShouldNotify(AppbarLeadingScope oldWidget) =>
      leading != oldWidget.leading;
}

class Appbar extends StatefulWidget implements PreferredSizeWidget {
  const Appbar({
    required this.title,
    this.leading,
    this.actions,
    this.backgroundColor,
    this.style = AppbarStyle.blur,
    super.key,
  });

  final Widget title;

  final Widget? leading;

  final List<Widget>? actions;

  final Color? backgroundColor;

  final AppbarStyle style;

  @override
  State<Appbar> createState() => _AppbarState();

  @override
  Size get preferredSize => const Size.fromHeight(_kAppBarHeight);
}

class _AppbarState extends State<Appbar> {
  ScrollNotificationObserverState? _scrollNotificationObserver;
  bool _scrolledUnder = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scrollNotificationObserver?.removeListener(_handleScrollNotification);
    _scrollNotificationObserver = ScrollNotificationObserver.maybeOf(context);
    _scrollNotificationObserver?.addListener(_handleScrollNotification);
  }

  @override
  void dispose() {
    if (_scrollNotificationObserver != null) {
      _scrollNotificationObserver!.removeListener(_handleScrollNotification);
      _scrollNotificationObserver = null;
    }
    super.dispose();
  }

  void _handleScrollNotification(ScrollNotification notification) {
    if (notification is ScrollUpdateNotification &&
        defaultScrollNotificationPredicate(notification)) {
      final bool oldScrolledUnder = _scrolledUnder;
      final ScrollMetrics metrics = notification.metrics;
      switch (metrics.axisDirection) {
        case AxisDirection.up:
          // Scroll view is reversed
          _scrolledUnder = metrics.extentAfter > 0;
        case AxisDirection.down:
          _scrolledUnder = metrics.extentBefore > 0;
        case AxisDirection.right:
        case AxisDirection.left:
          // Scrolled under is only supported in the vertical axis, and should
          // not be altered based on horizontal notifications of the same
          // predicate since it could be a 2D scroller.
          break;
      }

      if (_scrolledUnder != oldScrolledUnder) {
        setState(() {
          // React to a change in MaterialState.scrolledUnder
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final surface = context.colorScheme.surface;
    final translucent = widget.backgroundColor ?? surface.toOpacity(0.86);
    final content = SizedBox(
      height: _kAppBarHeight + context.padding.top,
      child: Row(
        children: [
          const SizedBox(width: 8),
          widget.leading ??
              AppbarLeadingScope.maybeOf(context) ??
              Tooltip(
                message: "Back".tl,
                child: IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => Navigator.maybePop(context),
                ),
              ),
          const SizedBox(width: 16),
          Expanded(
            child: DefaultTextStyle(
              style: context.modernTheme == null
                  ? DefaultTextStyle.of(context).style.copyWith(fontSize: 20)
                  : Theme.of(context).textTheme.titleLarge!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              child: widget.title,
            ),
          ),
          ...?widget.actions,
          const SizedBox(width: 8),
        ],
      ).paddingTop(context.padding.top),
    );
    if (widget.style == AppbarStyle.shadow) {
      return Material(
        color: surface,
        elevation: _scrolledUnder ? 2 : 0,
        child: ColoredBox(color: translucent, child: content),
      );
    }
    return _AppbarSurface(
      color: widget.backgroundColor ?? surface,
      blurColor: _scrolledUnder ? translucent : null,
      child: content,
    );
  }
}

class _AppbarSurface extends StatelessWidget {
  const _AppbarSurface({
    required this.color,
    required this.blurColor,
    required this.child,
    this.elevation = 0,
    this.borderRadius,
  });

  final Color color;
  final Color? blurColor;
  final Widget child;
  final double elevation;
  final BorderRadius? borderRadius;

  @override
  Widget build(BuildContext context) {
    final tint = context.modernTheme == null ? blurColor : null;
    return Material(
      color: tint == null ? color : Colors.transparent,
      elevation: elevation,
      borderRadius: borderRadius,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          Positioned.fill(
            child: tint == null
                ? const SizedBox.shrink()
                : BlurEffect(
                    borderRadius: borderRadius,
                    child: ColoredBox(color: tint),
                  ),
          ),
          child,
        ],
      ),
    );
  }
}

enum AppbarStyle { blur, shadow }

class SliverAppbar extends StatelessWidget {
  const SliverAppbar({
    super.key,
    required this.title,
    this.leading,
    this.actions,
    this.toolbarHeight = _kAppBarHeight,
    this.actionsBelowTitle = false,
    this.radius = 0,
    this.style = AppbarStyle.blur,
  });

  final Widget? leading;

  final Widget title;

  final List<Widget>? actions;
  final double toolbarHeight;
  final bool actionsBelowTitle;

  final double radius;

  final AppbarStyle style;

  /// 在滚动布局前测量标题。仅当可容纳的按钮数改变时重建工具栏。
  static Widget adaptive(
    BuildContext context, {
    required String title,
    required bool hasLeading,
    required SliverAppbar Function(int slots) builder,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: title,
        style: Theme.of(context).textTheme.titleLarge,
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final titleWidth = painter.width;
    painter.dispose();
    var previousSlots = 0;
    late SliverAppbar bar;
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        // 标题行留白为 8 + 16 + 8。长标题允许省略，尽量保留三个常用操作位。
        final available =
            constraints.crossAxisExtent -
            32 -
            (hasLeading ? kMinInteractiveDimension : 0);
        final fit = ((available - titleWidth) / kMinInteractiveDimension)
            .floor();
        final minimum = ((available - 64) / kMinInteractiveDimension)
            .floor()
            .clamp(1, 3);
        final slots = fit < minimum ? minimum : fit;
        if (previousSlots != slots) {
          bar = builder(slots);
          previousSlots = slots;
        }
        return bar;
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return SliverPersistentHeader(
      pinned: true,
      delegate: _MySliverAppBarDelegate(
        leading: leading ?? AppbarLeadingScope.maybeOf(context),
        title: title,
        actions: actions,
        toolbarHeight: toolbarHeight,
        actionsBelowTitle: actionsBelowTitle,
        topPadding: MediaQuery.of(context).padding.top,
        radius: radius,
        style: style,
      ),
    );
  }
}

const _kAppBarHeight = 52.0;

class _MySliverAppBarDelegate extends SliverPersistentHeaderDelegate {
  final Widget? leading;

  final Widget title;

  final List<Widget>? actions;

  final double topPadding;
  final double toolbarHeight;
  final bool actionsBelowTitle;

  final double radius;

  final AppbarStyle style;

  _MySliverAppBarDelegate({
    this.leading,
    required this.title,
    this.actions,
    required this.topPadding,
    required this.toolbarHeight,
    required this.actionsBelowTitle,
    this.radius = 0,
    this.style = AppbarStyle.blur,
  });

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    final titleRow = Row(
      children: [
        const SizedBox(width: 8),
        leading ??
            (Navigator.of(context).canPop()
                ? Tooltip(
                    message: "Back".tl,
                    child: IconButton(
                      icon: const Icon(Icons.arrow_back),
                      onPressed: () => Navigator.maybePop(context),
                    ),
                  )
                : const SizedBox()),
        const SizedBox(width: 16),
        Expanded(
          child: DefaultTextStyle(
            style: context.modernTheme == null
                ? DefaultTextStyle.of(context).style.copyWith(fontSize: 20)
                : Theme.of(context).textTheme.titleLarge!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            child: title,
          ),
        ),
        if (!actionsBelowTitle) ...?actions,
        const SizedBox(width: 8),
      ],
    );
    final body =
        (actionsBelowTitle
                ? Column(
                    children: [
                      Expanded(child: titleRow),
                      SizedBox(
                        height: kMinInteractiveDimension,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [...?actions, const SizedBox(width: 8)],
                        ),
                      ),
                    ],
                  )
                : titleRow)
            .paddingTop(topPadding);

    final useBlur =
        style == AppbarStyle.blur && (shrinkOffset > 0 || overlapsContent);
    final surface = context.colorScheme.surface;
    if (context.modernTheme != null && !AnimationPolicy.disabledOf(context)) {
      // 标题栏上方可以是覆盖在同一滚动视口上的主导航，保持该区域透明。
      final fade = topPadding.clamp(0.0, 12.0);
      return Stack(
        fit: StackFit.expand,
        children: [
          Positioned(
            top: topPadding - fade,
            left: 0,
            right: 0,
            bottom: 0,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(radius),
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      if (fade > 0) surface.withValues(alpha: 0),
                      surface,
                      surface.withValues(alpha: .94),
                      surface.withValues(alpha: 0),
                    ],
                    stops: [
                      if (fade > 0) 0,
                      fade / (maxExtent - topPadding + fade),
                      .78,
                      1,
                    ],
                  ),
                ),
              ),
            ),
          ),
          Material(color: Colors.transparent, child: body),
        ],
      );
    }
    return SizedBox.expand(
      child: _AppbarSurface(
        color: surface,
        blurColor: useBlur ? surface.toOpacity(0.86) : null,
        elevation: style == AppbarStyle.shadow && shrinkOffset > 0 ? 2 : 0,
        borderRadius: BorderRadius.circular(radius),
        child: body,
      ),
    );
  }

  @override
  double get maxExtent =>
      toolbarHeight +
      topPadding +
      (actionsBelowTitle ? kMinInteractiveDimension : 0);

  @override
  double get minExtent => maxExtent;

  @override
  bool shouldRebuild(SliverPersistentHeaderDelegate oldDelegate) {
    return oldDelegate is! _MySliverAppBarDelegate ||
        leading != oldDelegate.leading ||
        title != oldDelegate.title ||
        actions != oldDelegate.actions ||
        toolbarHeight != oldDelegate.toolbarHeight ||
        actionsBelowTitle != oldDelegate.actionsBelowTitle ||
        topPadding != oldDelegate.topPadding ||
        radius != oldDelegate.radius ||
        style != oldDelegate.style;
  }
}

class AppTabBar extends StatefulWidget {
  const AppTabBar({
    super.key,
    this.controller,
    required this.tabs,
    this.actionButton,
    this.withUnderLine = true,
  });

  final TabController? controller;

  final List<Tab> tabs;

  final Widget? actionButton;

  final bool withUnderLine;

  @override
  State<AppTabBar> createState() => _AppTabBarState();
}

class _AppTabBarState extends State<AppTabBar> {
  TabController? _tabController;
  TabController get _controller => _tabController!;

  Animation<double>? _tabAnimation;

  late List<GlobalKey> keys;

  static const _kTabHeight = 48.0;

  static const tabPadding = EdgeInsets.symmetric(horizontal: 6, vertical: 6);

  static const tabRadius = 8.0;

  _IndicatorPainter? painter;

  final scrollController = ScrollController();

  var tabBarKey = GlobalKey();

  var offsets = <double>[];

  @override
  void initState() {
    keys = widget.tabs.map((e) => GlobalKey()).toList();
    super.initState();
  }

  @override
  void dispose() {
    _tabAnimation?.removeListener(onTabChanged);
    scrollController.dispose();
    super.dispose();
  }

  PageStorageBucket get bucket => PageStorage.of(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateController();
    initPainter();
  }

  @override
  void didUpdateWidget(covariant AppTabBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.tabs.length != oldWidget.tabs.length) {
      keys = widget.tabs.map((e) => GlobalKey()).toList();
      offsets = [];
    }
    if (widget.controller != oldWidget.controller) {
      _updateController();
      initPainter();
    }
  }

  void _updateController() {
    final controller = widget.controller ?? DefaultTabController.of(context);
    if (identical(controller, _tabController)) return;

    // DefaultTabController 调整长度时会把动画转交给新控制器。
    _tabAnimation?.removeListener(onTabChanged);
    if (_tabController == null) {
      final storedIndex = bucket.readState(context) as int?;
      if (storedIndex != null &&
          storedIndex >= 0 &&
          storedIndex < widget.tabs.length &&
          storedIndex < controller.length) {
        controller.index = storedIndex;
      }
    }
    _tabController = controller;
    previousIndex = null;
    _tabAnimation = controller.animation;
    _tabAnimation?.addListener(onTabChanged);
    // 从上次的标签恢复时没有切换动画，窄屏要等布局完成后再滚动到选中项。
    if (context.modernTheme != null && controller.index > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && controller == _tabController) {
          updateScrollOffset(controller.index);
        }
      });
    }
  }

  void initPainter() {
    var old = painter;
    final modern = context.modernTheme != null;
    painter = _IndicatorPainter(
      controller: _controller,
      color: modern
          ? context.colorScheme.primaryContainer
          : context.colorScheme.primary,
      padding: tabPadding,
      radius: tabRadius,
      segmented: modern,
    );
    if (old != null && old.offsets != null && old.itemHeight != null) {
      painter!.update(old.offsets!, old.itemHeight!);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller.animation ?? _controller,
      builder: buildTabBar,
    );
  }

  void _tabLayoutCallback(List<double> offsets, double itemHeight) {
    painter!.update(offsets, itemHeight);
    this.offsets = offsets;
  }

  Widget buildTabBar(BuildContext context, Widget? _) {
    final modern = context.modernTheme != null;
    var child = SmoothScrollProvider(
      controller: scrollController,
      builder: (context, controller, physics) {
        return SingleChildScrollView(
          key: const PageStorageKey('scroll'),
          scrollDirection: Axis.horizontal,
          padding: EdgeInsets.zero,
          controller: controller,
          physics: physics is BouncingScrollPhysics
              ? const ClampingScrollPhysics()
              : physics,
          child: CustomPaint(
            painter: painter,
            child: _TabRow(
              callback: _tabLayoutCallback,
              children: List.generate(widget.tabs.length, buildTab)
                ..addIfNotNull(widget.actionButton?.padding(tabPadding)),
            ),
          ).paddingHorizontal(4),
        );
      },
    );
    return Container(
      key: tabBarKey,
      height: _kTabHeight,
      width: double.infinity,
      decoration: modern
          ? BoxDecoration(
              color: context.colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(24),
            )
          : widget.withUnderLine
          ? BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: context.colorScheme.outlineVariant,
                  width: 0.6,
                ),
              ),
            )
          : null,
      child: widget.tabs.isEmpty ? const SizedBox() : child,
    );
  }

  int? previousIndex;

  void onTabChanged() {
    final int i = _controller.index;
    if (i == previousIndex) {
      return;
    }
    updateScrollOffset(i);
    previousIndex = i;
    bucket.writeState(context, i);
  }

  void updateScrollOffset(int i) {
    if (!scrollController.hasClients ||
        !scrollController.position.hasContentDimensions ||
        i + 1 >= offsets.length) {
      return;
    }
    // try to scroll to center the tab
    final RenderBox tabBarBox =
        tabBarKey.currentContext!.findRenderObject() as RenderBox;
    final double tabLeft = offsets[i];
    final double tabRight = offsets[i + 1];
    final double tabWidth = tabRight - tabLeft;
    final double tabCenter = tabLeft + tabWidth / 2;
    final double tabBarWidth = tabBarBox.size.width;
    double scrollOffset = tabCenter - tabBarWidth / 2;
    if (scrollOffset == scrollController.offset) {
      return;
    }
    scrollOffset = scrollOffset.clamp(
      0.0,
      scrollController.position.maxScrollExtent,
    );
    if (AnimationPolicy.reduceMotionOf(context)) {
      scrollController.jumpTo(scrollOffset);
      return;
    }
    scrollController.animateTo(
      scrollOffset,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeInOut,
    );
  }

  void onTabClicked(int i) {
    final modern = context.modernTheme != null;
    _controller.animateTo(
      i,
      duration: AnimationPolicy.reduceMotionOf(context)
          ? Duration.zero
          : modern
          ? ModernTheme.selection
          : null,
      curve: modern ? ModernTheme.ease : Curves.ease,
    );
  }

  Widget buildTab(int i) {
    final modern = context.modernTheme;
    final selected = i == _controller.animation?.value.round();
    final inactiveColor = modern == null
        ? context.colorScheme.onSurface
        : context.colorScheme.onSurfaceVariant;
    return ClickInkWell(
      onTap: () => onTabClicked(i),
      borderRadius: BorderRadius.circular(modern == null ? tabRadius : 20),
      child: KeyedSubtree(
        key: keys[i],
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: modern == null ? 16 : 13),
          child: DefaultTextStyle(
            style: DefaultTextStyle.of(context).style.copyWith(
              color: !selected
                  ? inactiveColor
                  : modern == null
                  ? context.colorScheme.primary
                  : context.colorScheme.onPrimaryContainer,
              fontWeight: modern != null && selected
                  ? FontWeight.w600
                  : FontWeight.w500,
            ),
            child: widget.tabs[i],
          ),
        ),
      ),
    ).padding(
      modern == null
          ? tabPadding
          : const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
    );
  }
}

typedef _TabRenderCallback =
    void Function(List<double> offsets, double itemHeight);

class _TabRow extends Row {
  const _TabRow({required this.callback, required super.children});

  final _TabRenderCallback callback;

  @override
  RenderFlex createRenderObject(BuildContext context) {
    return _RenderTabFlex(
      direction: Axis.horizontal,
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.start,
      crossAxisAlignment: CrossAxisAlignment.center,
      textDirection: Directionality.of(context),
      verticalDirection: VerticalDirection.down,
      callback: callback,
    );
  }

  @override
  void updateRenderObject(BuildContext context, _RenderTabFlex renderObject) {
    super.updateRenderObject(context, renderObject);
    renderObject.callback = callback;
  }
}

class _RenderTabFlex extends RenderFlex {
  _RenderTabFlex({
    required super.direction,
    required super.mainAxisSize,
    required super.mainAxisAlignment,
    required super.crossAxisAlignment,
    required TextDirection super.textDirection,
    required super.verticalDirection,
    required this.callback,
  });

  _TabRenderCallback callback;

  @override
  void performLayout() {
    super.performLayout();
    RenderBox? child = firstChild;
    final List<double> xOffsets = <double>[];
    while (child != null) {
      final FlexParentData childParentData =
          child.parentData! as FlexParentData;
      xOffsets.add(childParentData.offset.dx);
      assert(child.parentData == childParentData);
      child = childParentData.nextSibling;
    }
    xOffsets.add(size.width);
    callback(xOffsets, firstChild!.size.height);
  }
}

class _IndicatorPainter extends CustomPainter {
  _IndicatorPainter({
    required this.controller,
    required this.color,
    required this.padding,
    required this.segmented,
    this.radius = 4.0,
  }) : super(repaint: controller.animation);

  final TabController controller;
  final bool segmented;
  final Color color;
  final EdgeInsets padding;
  final double radius;

  List<double>? offsets;
  double? itemHeight;
  Rect? _currentRect;

  void update(List<double> offsets, double itemHeight) {
    this.offsets = offsets;
    this.itemHeight = itemHeight;
  }

  int get maxTabIndex => offsets!.length - 2;

  Rect indicatorRect(Size tabBarSize, int tabIndex) {
    assert(offsets != null);
    assert(offsets!.isNotEmpty);
    assert(tabIndex >= 0);
    assert(tabIndex <= maxTabIndex);
    var (tabLeft, tabRight) = (offsets![tabIndex], offsets![tabIndex + 1]);
    if (segmented) {
      return Rect.fromLTRB(tabLeft + 2, 4, tabRight - 2, tabBarSize.height - 4);
    }

    const horizontalPadding = 12.0;

    var rect = Rect.fromLTWH(
      tabLeft + padding.left + horizontalPadding,
      _AppTabBarState._kTabHeight - 3.6,
      tabRight - tabLeft - padding.horizontal - horizontalPadding * 2,
      3,
    );

    return rect;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (offsets == null || itemHeight == null) {
      return;
    }
    final double index = controller.index.toDouble();
    final double value = controller.animation!.value;
    final bool ltr = index > value;
    final int from = (ltr ? value.floor() : value.ceil()).clamp(0, maxTabIndex);
    final int to = (ltr ? from + 1 : from - 1).clamp(0, maxTabIndex);
    final Rect fromRect = indicatorRect(size, from);
    final Rect toRect = indicatorRect(size, to);
    _currentRect = Rect.lerp(fromRect, toRect, (value - from).abs());
    final Paint paint = Paint()..color = color;
    if (segmented) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(_currentRect!, const Radius.circular(20)),
        paint,
      );
      return;
    }
    final RRect rrect = RRect.fromRectAndCorners(
      _currentRect!,
      topLeft: Radius.circular(radius),
      topRight: Radius.circular(radius),
    );
    canvas.drawRRect(rrect, paint);
  }

  @override
  bool shouldRepaint(covariant _IndicatorPainter oldDelegate) {
    return controller != oldDelegate.controller ||
        color != oldDelegate.color ||
        segmented != oldDelegate.segmented;
  }
}

class TabViewBody extends StatefulWidget {
  /// Create a tab view body, which will show the child at the current tab index.
  const TabViewBody({super.key, required this.children, this.controller});

  final List<Widget> children;

  final TabController? controller;

  @override
  State<TabViewBody> createState() => _TabViewBodyState();
}

class _TabViewBodyState extends State<TabViewBody> {
  late TabController _controller;

  int _currentIndex = 0;

  void updateIndex() {
    if (_controller.index != _currentIndex) {
      setState(() {
        _currentIndex = _controller.index;
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _controller = widget.controller ?? DefaultTabController.of(context);
    _currentIndex = _controller.index;
    _controller.addListener(updateIndex);
  }

  @override
  void dispose() {
    super.dispose();
    _controller.removeListener(updateIndex);
  }

  @override
  Widget build(BuildContext context) {
    return widget.children[_currentIndex];
  }
}

class SearchBarController {
  _SearchBarMixin? _state;

  final void Function(String text)? onSearch;

  String currentText;

  void setText(String text) {
    _state?.setText(text);
  }

  String get text => _state?.getText() ?? '';

  set text(String text) {
    setText(text);
  }

  SearchBarController({this.onSearch, this.currentText = ''});
}

abstract mixin class _SearchBarMixin {
  void setText(String text);

  String getText();
}

class SliverSearchBar extends StatefulWidget {
  const SliverSearchBar({
    super.key,
    required this.controller,
    this.onChanged,
    this.action,
    this.focusNode,
    this.fromNavigation = false,
  });

  static const toolbarHeight = _kAppBarHeight;
  static const navigationHeroTag = 'main-search-field';
  final bool fromNavigation;

  final SearchBarController controller;

  final void Function(String)? onChanged;

  final Widget? action;

  final FocusNode? focusNode;

  @override
  State<SliverSearchBar> createState() => _SliverSearchBarState();
}

class _SliverSearchBarState extends State<SliverSearchBar>
    with _SearchBarMixin {
  late TextEditingController _editingController;

  late SearchBarController _controller;

  @override
  void initState() {
    _controller = widget.controller;
    _controller._state = this;
    _editingController = TextEditingController(text: _controller.currentText);
    super.initState();
  }

  @override
  void setText(String text) {
    _editingController.text = text;
  }

  @override
  String getText() {
    return _editingController.text;
  }

  @override
  void dispose() {
    if (identical(_controller._state, this)) _controller._state = null;
    _editingController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SliverPersistentHeader(
      pinned: true,
      delegate: _SliverSearchBarDelegate(
        editingController: _editingController,
        controller: _controller,
        topPadding: MediaQuery.of(context).padding.top,
        onChanged: widget.onChanged,
        action: widget.action,
        focusNode: widget.focusNode,
        fromNavigation: widget.fromNavigation,
      ),
    );
  }
}

class _SliverSearchBarDelegate extends SliverPersistentHeaderDelegate {
  final TextEditingController editingController;

  final SearchBarController controller;

  final double topPadding;

  final void Function(String)? onChanged;

  final Widget? action;

  final FocusNode? focusNode;
  final bool fromNavigation;

  const _SliverSearchBarDelegate({
    required this.editingController,
    required this.controller,
    required this.topPadding,
    required this.fromNavigation,
    this.onChanged,
    this.action,
    this.focusNode,
  });

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    if (context.modernTheme != null) {
      return _ModernSearchToolbar(
        editingController: editingController,
        controller: controller,
        topPadding: topPadding,
        focusNode: focusNode,
        action: action,
        onChanged: onChanged,
        fromNavigation: fromNavigation,
      );
    }
    return Container(
      height: _kAppBarHeight + topPadding,
      width: double.infinity,
      padding: EdgeInsets.only(top: topPadding),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: Border(
          bottom: BorderSide(
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
        ),
      ),
      child: Row(
        children: [
          const SizedBox(width: 8),
          const BackButton(),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: TextField(
                focusNode: focusNode,
                controller: editingController,
                decoration: InputDecoration(
                  hintText: "Search".tl,
                  border: InputBorder.none,
                ),
                onSubmitted: (text) {
                  controller.onSearch?.call(text);
                },
                onChanged: onChanged,
              ),
            ),
          ),
          ListenableBuilder(
            listenable: editingController,
            builder: (context, child) {
              return editingController.text.isEmpty
                  ? const SizedBox()
                  : IconButton(
                      tooltip: 'Clear'.tl,
                      iconSize: 20,
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        editingController.clear();
                        onChanged?.call("");
                      },
                    );
            },
          ),
          ?action,
          const SizedBox(width: 8),
        ],
      ),
    );
  }

  @override
  double get maxExtent => _kAppBarHeight + topPadding;

  @override
  double get minExtent => _kAppBarHeight + topPadding;

  @override
  bool shouldRebuild(covariant SliverPersistentHeaderDelegate oldDelegate) {
    return oldDelegate is! _SliverSearchBarDelegate ||
        editingController != oldDelegate.editingController ||
        controller != oldDelegate.controller ||
        focusNode != oldDelegate.focusNode ||
        action != oldDelegate.action ||
        fromNavigation != oldDelegate.fromNavigation ||
        topPadding != oldDelegate.topPadding;
  }
}

class AppSearchBar extends StatefulWidget {
  const AppSearchBar({
    super.key,
    required this.controller,
    this.action,
    this.onChanged,
    this.hintText,
  });

  final SearchBarController controller;

  final Widget? action;

  final ValueChanged<String>? onChanged;

  final String? hintText;

  @override
  State<AppSearchBar> createState() => _SearchBarState();
}

class _SearchBarState extends State<AppSearchBar> with _SearchBarMixin {
  late TextEditingController _editingController;

  late SearchBarController _controller;

  @override
  void setText(String text) {
    _editingController.text = text;
  }

  @override
  String getText() {
    return _editingController.text;
  }

  @override
  void initState() {
    _controller = widget.controller;
    _controller._state = this;
    _editingController = TextEditingController(text: _controller.currentText);
    super.initState();
  }

  @override
  void dispose() {
    if (identical(_controller._state, this)) _controller._state = null;
    _editingController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final topPadding = MediaQuery.of(context).padding.top;
    if (context.modernTheme != null) {
      return _ModernSearchToolbar(
        editingController: _editingController,
        controller: _controller,
        topPadding: topPadding,
        action: widget.action,
        onChanged: widget.onChanged,
        hintText: widget.hintText,
      );
    }
    return Container(
      height: _kAppBarHeight + topPadding,
      width: double.infinity,
      padding: EdgeInsets.only(top: topPadding),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: Border(
          bottom: BorderSide(
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
        ),
      ),
      child: Row(
        children: [
          const SizedBox(width: 8),
          const BackButton(),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: TextField(
                controller: _editingController,
                decoration: InputDecoration(
                  hintText: widget.hintText ?? "Search".tl,
                  border: InputBorder.none,
                ),
                onChanged: widget.onChanged,
                textInputAction: TextInputAction.search,
                onSubmitted: (text) {
                  _controller.onSearch?.call(text);
                },
              ),
            ),
          ),
          ListenableBuilder(
            listenable: _editingController,
            builder: (context, child) {
              return _editingController.text.isEmpty
                  ? const SizedBox()
                  : IconButton(
                      tooltip: 'Clear'.tl,
                      iconSize: 20,
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _editingController.clear();
                        widget.onChanged?.call('');
                      },
                    );
            },
          ),
          if (widget.action != null) widget.action!,
          const SizedBox(width: 8),
        ],
      ),
    );
  }
}

class _ModernSearchToolbar extends StatelessWidget {
  const _ModernSearchToolbar({
    required this.editingController,
    required this.controller,
    required this.topPadding,
    this.action,
    this.onChanged,
    this.focusNode,
    this.hintText,
    this.fromNavigation = false,
  });

  final TextEditingController editingController;
  final SearchBarController controller;
  final double topPadding;
  final Widget? action;
  final ValueChanged<String>? onChanged;
  final FocusNode? focusNode;
  final String? hintText;
  final bool fromNavigation;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final morph = fromNavigation && !AnimationPolicy.reduceMotionOf(context);
    return Material(
      color: colors.surface,
      child: SizedBox(
        height: _kAppBarHeight + topPadding,
        child: Padding(
          padding: EdgeInsets.fromLTRB(4, topPadding, 8, 0),
          child: Row(
            children: [
              const BackButton(),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, box) {
                    final icon = box.maxWidth >= 190;
                    Widget shell = Material(
                      color: colors.surfaceContainer,
                      shape: const StadiumBorder(),
                      child: icon
                          ? Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: SizedBox(
                                width: 44,
                                child: Icon(
                                  Icons.search,
                                  size: 20,
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            )
                          : null,
                    );
                    // 只让背景和放大镜参与飞行，输入法与选区始终留在目标页。
                    if (morph) {
                      shell = Hero(
                        tag: SliverSearchBar.navigationHeroTag,
                        transitionOnUserGestures: true,
                        child: shell,
                      );
                    }
                    return SizedBox(
                      height: 44,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          shell,
                          TextField(
                            focusNode: focusNode,
                            controller: editingController,
                            autofocus: fromNavigation,
                            textAlignVertical: TextAlignVertical.center,
                            textInputAction: TextInputAction.search,
                            decoration: InputDecoration(
                              hintText: hintText ?? 'Search'.tl,
                              isDense: true,
                              filled: false,
                              border: InputBorder.none,
                              contentPadding: EdgeInsetsDirectional.only(
                                start: icon ? 42 : 14,
                                end: 12,
                              ),
                              suffixIcon: ListenableBuilder(
                                listenable: editingController,
                                builder: (context, _) =>
                                    editingController.text.isEmpty
                                    ? const SizedBox.shrink()
                                    : IconButton(
                                        tooltip: 'Clear'.tl,
                                        icon: const Icon(
                                          Icons.cancel,
                                          size: 18,
                                        ),
                                        onPressed: () {
                                          editingController.clear();
                                          onChanged?.call('');
                                          focusNode?.requestFocus();
                                        },
                                      ),
                              ),
                            ),
                            onChanged: onChanged,
                            onSubmitted: (text) =>
                                controller.onSearch?.call(text),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              ?action,
            ],
          ),
        ),
      ),
    );
  }
}

class TabActionButton extends StatelessWidget {
  const TabActionButton({
    super.key,
    required this.icon,
    required this.text,
    required this.onPressed,
  });

  final Icon icon;

  final String text;

  final void Function() onPressed;

  static const _kTabHeight = 46.0;

  @override
  Widget build(BuildContext context) {
    return ClickInkWell(
      onTap: onPressed,
      borderRadius: BorderRadius.circular(
        context.modernTheme?.controlRadius ?? 8,
      ),
      child: Container(
        height: _kTabHeight,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: IconTheme(
          data: IconThemeData(size: 20, color: context.colorScheme.primary),
          child: Row(
            children: [
              icon,
              const SizedBox(width: 8),
              Text(text, style: ts.withColor(context.colorScheme.primary)),
            ],
          ),
        ),
      ),
    );
  }
}
