import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/image_favorites/image_favorites.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/navigation_settings.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';
import 'package:venera_plus/foundation/translations.dart';

/// Wraps a kept-alive view with focus, hero, ticker, pointer, and semantics
/// isolation. [isVisible] can keep a page painted during a page-view transition.
class KeepAliveView extends StatefulWidget {
  const KeepAliveView({
    super.key,
    required this.isActive,
    this.isVisible,
    required this.child,
  });

  final bool isActive;
  final bool? isVisible;
  final Widget child;

  @override
  State<KeepAliveView> createState() => _KeepAliveViewState();
}

class _KeepAliveViewState extends State<KeepAliveView>
    with AutomaticKeepAliveClientMixin {
  final FocusScopeNode _focusScopeNode = FocusScopeNode();

  @override
  bool get wantKeepAlive => true;

  @override
  void didUpdateWidget(covariant KeepAliveView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive && !widget.isActive) {
      if (_focusScopeNode.hasFocus) {
        _focusScopeNode.unfocus();
      }
    }
  }

  @override
  void dispose() {
    _focusScopeNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return FocusScope(
      node: _focusScopeNode,
      canRequestFocus: widget.isActive,
      child: ExcludeFocus(
        excluding: !widget.isActive,
        child: ExcludeSemantics(
          excluding: !widget.isActive,
          child: HeroMode(
            enabled: widget.isActive,
            child: TickerMode(
              enabled: widget.isActive,
              child: IgnorePointer(
                ignoring: !widget.isActive,
                child: Offstage(
                  offstage: !(widget.isVisible ?? widget.isActive),
                  child: widget.child,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key, this.initialSection, this.isActive = true});

  final LibrarySection? initialSection;
  final bool isActive;

  @override
  State<LibraryPage> createState() => LibraryPageState();
}

class LibraryPageState extends State<LibraryPage>
    with TickerProviderStateMixin {
  late TabController _tabController;
  late LibrarySection _currentSection;

  static const _allSections = [
    LibrarySection.favorites,
    LibrarySection.local,
    LibrarySection.images,
    LibrarySection.history,
  ];

  late List<LibrarySection> _sections;

  LibrarySection get currentSection => _currentSection;

  List<LibrarySection> _visibleSections() => [
    for (final section in _allSections)
      if (isNavigationEntryVisible(switch (section) {
        LibrarySection.favorites => NavigationEntry.libraryFavorites,
        LibrarySection.local => NavigationEntry.libraryLocal,
        LibrarySection.images => NavigationEntry.libraryImageFavorites,
        LibrarySection.history => NavigationEntry.libraryHistory,
      }))
        section,
  ];

  LibrarySection _resolveInitialSection() {
    if (widget.initialSection != null) {
      return widget.initialSection!;
    }
    final savedName = appdata.implicitData['librarySection'];
    if (savedName is String) {
      for (final s in LibrarySection.values) {
        if (s.name == savedName) {
          return s;
        }
      }
    }
    return LibrarySection.favorites;
  }

  @override
  void initState() {
    super.initState();
    _sections = _visibleSections();
    _currentSection = _resolveInitialSection();
    if (!_sections.contains(_currentSection) && _sections.isNotEmpty) {
      _currentSection = _sections.first;
    }
    _tabController = TabController(
      length: _sections.length,
      initialIndex: _sections.isEmpty ? 0 : _sections.indexOf(_currentSection),
      vsync: this,
    );
    _tabController.addListener(_onTabChanged);
    appdata.settings.addListener(_onVisibilityChanged);

    appdata.implicitData['librarySection'] = _currentSection.name;
    appdata.writeImplicitData();
  }

  void _onVisibilityChanged() {
    final sections = _visibleSections();
    if (listEquals(sections, _sections)) return;
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    _sections = sections;
    if (!_sections.contains(_currentSection) && _sections.isNotEmpty) {
      _currentSection = _sections.first;
      appdata.implicitData['librarySection'] = _currentSection.name;
      appdata.writeImplicitData();
    }
    _tabController = TabController(
      length: _sections.length,
      initialIndex: _sections.isEmpty ? 0 : _sections.indexOf(_currentSection),
      vsync: this,
    )..addListener(_onTabChanged);
    if (mounted) setState(() {});
  }

  void _onTabChanged() {
    if (_sections.isEmpty) return;
    final newSection = _sections[_tabController.index];
    if (newSection != _currentSection) {
      setState(() {
        _currentSection = newSection;
      });
      appdata.implicitData['librarySection'] = newSection.name;
      appdata.writeImplicitData();
    }
  }

  void selectSection(LibrarySection section) {
    final targetIndex = _sections.indexOf(section);
    if (targetIndex < 0) return;
    if (_tabController.index != targetIndex) {
      _tabController.animateTo(targetIndex);
    }
    if (_currentSection != section) {
      setState(() {
        _currentSection = section;
      });
      appdata.implicitData['librarySection'] = section.name;
      appdata.writeImplicitData();
    }
  }

  @override
  void didUpdateWidget(covariant LibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialSection != null &&
        widget.initialSection != oldWidget.initialSection &&
        widget.initialSection != _currentSection) {
      selectSection(widget.initialSection!);
    }
  }

  @override
  void dispose() {
    appdata.settings.removeListener(_onVisibilityChanged);
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    super.dispose();
  }

  String _sectionTitle(LibrarySection section) {
    switch (section) {
      case LibrarySection.favorites:
        return 'Comic Favorites'.tl;
      case LibrarySection.local:
        return 'Local Comics'.tl;
      case LibrarySection.images:
        return 'Image Favorites'.tl;
      case LibrarySection.history:
        return 'Reading Records'.tl;
    }
  }

  Widget _buildSectionWidget(LibrarySection section) {
    final isSectionActive = widget.isActive && (_currentSection == section);
    switch (section) {
      case LibrarySection.favorites:
        return FavoritesPage(
          key: const PageStorageKey('library_favorites'),
          isRoot: true,
          isActive: isSectionActive,
        );
      case LibrarySection.local:
        return LocalComicsPage(
          key: const PageStorageKey('library_local'),
          isRoot: true,
          isActive: isSectionActive,
        );
      case LibrarySection.images:
        return ImageFavoritesPage(
          key: const PageStorageKey('library_images'),
          isRoot: true,
          isActive: isSectionActive,
        );
      case LibrarySection.history:
        return HistoryPage(
          key: const PageStorageKey('library_history'),
          isRoot: true,
          isActive: isSectionActive,
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final insets = NavigationInsets.of(context);
    if (_sections.isEmpty) {
      return Padding(
        padding: insets,
        child: Center(
          child: Text('All navigation entries in this section are hidden'.tl),
        ),
      );
    }
    final modern = context.modernTheme != null;
    final tabsHeader = AppTabBar(
      key: ValueKey(_sections.map((section) => section.name).join(',')),
      controller: _tabController,
      tabs: _sections
          .map((section) => Tab(text: _sectionTitle(section)))
          .toList(),
    );
    final libraryView = NestedScrollView(
      floatHeaderSlivers: true,
      headerSliverBuilder: (context, innerBoxIsScrolled) => [
        if (modern)
          SliverOverlapAbsorber(
            handle: NestedScrollView.sliverOverlapAbsorberHandleFor(context),
            sliver: SliverPersistentHeader(
              pinned: true,
              delegate: _LibraryTabsHeader(top: insets.top, child: tabsHeader),
            ),
          )
        else
          SliverToBoxAdapter(child: Material(child: tabsHeader)),
      ],
      body: Builder(
        builder: (context) {
          final nestedController = PrimaryScrollController.of(context);
          final behavior = ScrollConfiguration.of(context);
          final tabs = TabBarView(
            controller: _tabController,
            children: [
              for (final section in _sections)
                ScrollConfiguration(
                  key: ValueKey(section),
                  behavior: behavior,
                  child: PrimaryScrollController.none(
                    child: KeepAliveView(
                      key: ValueKey('library_section_${section.name}'),
                      isActive: widget.isActive && _currentSection == section,
                      // 现代主导航在退场期间仍会绘制书库，外层负责隐藏整页。
                      isVisible: widget.isActive || context.modernTheme != null,
                      child: NestedScrollScope(
                        controller: nestedController,
                        isActive: widget.isActive && _currentSection == section,
                        child: _buildSectionWidget(section),
                      ),
                    ),
                  ),
                ),
            ],
          );
          final direction = Directionality.of(context);
          // 透明的主标题区域由内层吸顶栏占位，不再给列表叠加顶部滚动间距。
          final media = MediaQuery.of(context);
          return MediaQuery(
            data: insets.top > 0
                ? media.copyWith(
                    padding: media.padding.copyWith(top: insets.top),
                  )
                : media,
            child: RawGestureDetector(
              gestures: {
                if (widget.isActive && ModalRoute.isCurrentOf(context) != false)
                  _LibrarySwipeRecognizer:
                      GestureRecognizerFactoryWithHandlers<
                        _LibrarySwipeRecognizer
                      >(() => _LibrarySwipeRecognizer(_tabController), (
                        recognizer,
                      ) {
                        recognizer.updateController(_tabController);
                        recognizer.direction = direction;
                      }),
              },
              // 仅移除分页器的触屏拖动，分栏内的列表仍使用原有滚动配置。
              child: ScrollConfiguration(
                behavior: behavior.copyWith(
                  dragDevices: {...behavior.dragDevices}
                    ..remove(PointerDeviceKind.touch),
                ),
                child: tabs,
              ),
            ),
          );
        },
      ),
    );
    return NavigationInsets(
      insets: EdgeInsets.only(bottom: insets.bottom),
      child: MouseDragScrollRegion(child: libraryView),
    );
  }
}

class _LibraryTabsHeader extends SliverPersistentHeaderDelegate {
  const _LibraryTabsHeader({required this.top, required this.child});

  final double top;
  final Widget child;

  static const _padding = EdgeInsets.fromLTRB(12, 2, 12, 8);

  @override
  double get minExtent => top;

  @override
  double get maxExtent => top + kMinInteractiveDimension + _padding.vertical;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    // 收起时只裁剪滑出可见区域的部分，保持标签高度和横向滚动位置。
    return Padding(
      padding: EdgeInsets.only(top: top),
      child: Stack(
        children: [
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: maxExtent - minExtent,
            child: Material(
              type: MaterialType.transparency,
              child: Padding(padding: _padding, child: child),
            ),
          ),
        ],
      ),
    );
  }

  @override
  bool shouldRebuild(_LibraryTabsHeader oldDelegate) =>
      oldDelegate.top != top || oldDelegate.child != child;
}

class _LibrarySwipeRecognizer extends PrimaryPointerGestureRecognizer {
  _LibrarySwipeRecognizer(this.controller)
    : super(
        supportedDevices: const {PointerDeviceKind.touch},
        preAcceptSlopTolerance: null,
        postAcceptSlopTolerance: null,
      ) {
    controller.addListener(_onTabChanged);
  }

  TabController controller;

  void updateController(TabController next) {
    if (identical(next, controller)) return;
    _cancel();
    controller.removeListener(_onTabChanged);
    controller = next;
    controller.addListener(_onTabChanged);
  }

  late TextDirection direction;
  int? _startIndex;
  bool _horizontal = false;

  bool get _settled => !controller.indexIsChanging && controller.offset == 0;

  void _onTabChanged() {
    final index = _startIndex;
    if (index != null &&
        (controller.indexIsChanging || controller.index != index)) {
      _cancel();
    }
  }

  @override
  void dispose() {
    controller.removeListener(_onTabChanged);
    super.dispose();
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    if (event.pointer != primaryPointer || !_settled) {
      _cancel();
      return;
    }
    _startIndex = controller.index;
    _horizontal = false;
  }

  void _cancel() {
    // 即使已经赢得竞争，第二根手指也要使本次滑动失效。
    _startIndex = null;
    resolve(GestureDisposition.rejected);
  }

  @override
  void handlePrimaryPointer(PointerEvent event) {
    final index = _startIndex;
    if (index == null) return;
    if (event is PointerCancelEvent || !_settled || controller.index != index) {
      _cancel();
      return;
    }

    final delta = event.position - initialPosition!.global;
    if (event is PointerMoveEvent && !_horizontal) {
      if (delta.distance < 24) return;
      if (delta.dx.abs() < 2 * delta.dy.abs()) {
        _cancel();
        return;
      }
      _horizontal = true;
      resolve(GestureDisposition.accepted);
    } else if (event is PointerUpEvent && _horizontal && delta.dx.abs() >= 60) {
      final forward = (delta.dx < 0) == (direction == TextDirection.ltr);
      final target = index + (forward ? 1 : -1);
      if (target >= 0 && target < controller.length) {
        _startIndex = null;
        controller.animateTo(target);
      }
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _cancel();
    super.didStopTrackingLastPointer(pointer);
  }

  @override
  String get debugDescription => 'library swipe';
}
