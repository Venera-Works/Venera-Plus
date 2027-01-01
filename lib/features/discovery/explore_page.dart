import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/navigation_bar.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart'
    show
        RemoteLibraryEngine,
        RemoteLibraryEngines,
        RemoteOrganizationPage,
        RemoteLibrarySearchPage,
        RemoteLibrarySort;
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/foundation/global_state.dart';
import 'package:venera_plus/foundation/navigation_settings.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/routing/page_jump_target.dart';
import 'package:venera_plus/routing/settings.dart';

import 'categories_page.dart';

/// 只有独立状态页需要自行避让悬浮栏，正常列表由 SmoothCustomScrollView 处理。
class _DiscoveryStatus extends StatelessWidget {
  const _DiscoveryStatus({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final covered = NavigationInsets.of(context);
    if (covered == EdgeInsets.zero) return child;
    return MouseDragScrollRegion(
      child: CustomScrollView(
        // 分区页也在 PageStorage 中保存加载结果，不能与滚动偏移共用键。
        key: const PageStorageKey('discovery_status_scroll'),
        primary: false,
        slivers: [
          SliverFillRemaining(
            hasScrollBody: false,
            child: Padding(
              padding: EdgeInsets.only(
                top: covered.top,
                bottom: covered.bottom + context.padding.bottom,
              ),
              child: child,
            ),
          ),
        ],
      ),
    );
  }
}

class ExplorePage extends StatefulWidget {
  const ExplorePage({super.key, this.initialSection = DiscoverySection.browse});

  final DiscoverySection initialSection;

  /// Derive source order: first occurrence among enabled explore pages,
  /// append category-only sources in configured order.
  /// All sources matching a page title are included in deterministic registry order.
  static List<ComicSource> deriveOrderedSources({
    required List<ComicSource> allSources,
    required List<String> enabledExplorePages,
    required List<String> enabledCategories,
  }) {
    final ordered = <ComicSource>[];

    // 1. First occurrence among enabled explore pages
    for (final pageTitle in enabledExplorePages) {
      for (final source in allSources) {
        if (source.explorePages.any((p) => p.title == pageTitle)) {
          if (!ordered.contains(source)) {
            ordered.add(source);
          }
        }
      }
    }

    // 2. Append category-only sources in configured order
    for (final catKey in enabledCategories) {
      for (final source in allSources) {
        if (source.categoryData?.key == catKey) {
          if (!ordered.contains(source)) {
            ordered.add(source);
          }
        }
      }
    }

    return ordered;
  }

  /// Preserve user configured explore pages order from settings for this source.
  static List<ExplorePageData> getEnabledExplorePagesForSource({
    required ComicSource source,
    required List<String> enabledExplorePages,
  }) {
    final result = <ExplorePageData>[];
    final seenTitles = <String>{};
    for (final pageTitle in enabledExplorePages) {
      if (seenTitles.contains(pageTitle)) continue;
      final page = source.explorePages.firstWhereOrNull(
        (p) => p.title == pageTitle,
      );
      if (page != null) {
        seenTitles.add(pageTitle);
        result.add(page);
      }
    }
    return result;
  }

  /// Check whether category is enabled for source.
  static bool hasEnabledCategoryForSource({
    required ComicSource source,
    required Iterable<String> enabledCategories,
  }) {
    final catKey = source.categoryData?.key;
    if (catKey == null) return false;
    return enabledCategories.contains(catKey);
  }

  /// Resolve initial source and section honoring startup requestedSection.
  static ({String? sourceKey, DiscoverySection section})
  resolveInitialSelection({
    required List<ComicSource> orderedSources,
    required List<String> enabledExplorePages,
    required List<String> enabledCategories,
    required DiscoverySection requestedSection,
    String? rememberedSourceKey,
  }) {
    if (orderedSources.isEmpty) {
      return (sourceKey: null, section: requestedSection);
    }

    final remSource = rememberedSourceKey != null
        ? orderedSources.firstWhereOrNull((s) => s.key == rememberedSourceKey)
        : null;

    final categoriesSet = enabledCategories.toSet();
    final exploreSet = enabledExplorePages.toSet();

    if (requestedSection == DiscoverySection.categories) {
      if (remSource != null &&
          hasEnabledCategoryForSource(
            source: remSource,
            enabledCategories: categoriesSet,
          )) {
        return (sourceKey: remSource.key, section: DiscoverySection.categories);
      }
      final firstCatSource = orderedSources.firstWhereOrNull(
        (s) => hasEnabledCategoryForSource(
          source: s,
          enabledCategories: categoriesSet,
        ),
      );
      if (firstCatSource != null) {
        return (
          sourceKey: firstCatSource.key,
          section: DiscoverySection.categories,
        );
      }
      final target = remSource ?? orderedSources.first;
      return (sourceKey: target.key, section: DiscoverySection.browse);
    } else {
      if (remSource != null &&
          remSource.explorePages.any((p) => exploreSet.contains(p.title))) {
        return (sourceKey: remSource.key, section: DiscoverySection.browse);
      }
      final firstBrowseSource = orderedSources.firstWhereOrNull(
        (s) => s.explorePages.any((p) => exploreSet.contains(p.title)),
      );
      if (firstBrowseSource != null) {
        return (
          sourceKey: firstBrowseSource.key,
          section: DiscoverySection.browse,
        );
      }
      final target = remSource ?? orderedSources.first;
      return (sourceKey: target.key, section: DiscoverySection.categories);
    }
  }

  /// Resolve section for a selected source.
  static DiscoverySection resolveSectionForSource({
    required ComicSource source,
    required List<String> enabledExplorePages,
    required List<String> enabledCategories,
    String? rememberedSectionName,
  }) {
    final categoriesSet = enabledCategories.toSet();
    final exploreSet = enabledExplorePages.toSet();

    final hasBrowse = source.explorePages.any(
      (p) => exploreSet.contains(p.title),
    );
    final hasCategories = hasEnabledCategoryForSource(
      source: source,
      enabledCategories: categoriesSet,
    );

    if (hasBrowse && hasCategories) {
      if (rememberedSectionName == DiscoverySection.categories.name) {
        return DiscoverySection.categories;
      }
      return DiscoverySection.browse;
    } else if (hasBrowse) {
      return DiscoverySection.browse;
    } else {
      return DiscoverySection.categories;
    }
  }

  /// Reconcile active source and section on source/settings changes.
  /// Preserves active section when capability remains valid; otherwise falls back.
  static ({String? sourceKey, DiscoverySection section}) reconcileSelection({
    required List<ComicSource> orderedSources,
    required List<String> enabledExplorePages,
    required List<String> enabledCategories,
    required String? currentSourceKey,
    required DiscoverySection currentSection,
    String? rememberedSourceKey,
    String? rememberedSectionName,
  }) {
    if (orderedSources.isEmpty) {
      return (sourceKey: null, section: currentSection);
    }

    final existingSource = orderedSources.firstWhereOrNull(
      (s) => s.key == currentSourceKey,
    );
    if (existingSource != null) {
      final exploreSet = enabledExplorePages.toSet();
      final categoriesSet = enabledCategories.toSet();
      final hasBrowse = existingSource.explorePages.any(
        (p) => exploreSet.contains(p.title),
      );
      final hasCategories = hasEnabledCategoryForSource(
        source: existingSource,
        enabledCategories: categoriesSet,
      );

      if (currentSection == DiscoverySection.browse && hasBrowse) {
        return (
          sourceKey: existingSource.key,
          section: DiscoverySection.browse,
        );
      } else if (currentSection == DiscoverySection.categories &&
          hasCategories) {
        return (
          sourceKey: existingSource.key,
          section: DiscoverySection.categories,
        );
      } else if (hasBrowse) {
        return (
          sourceKey: existingSource.key,
          section: DiscoverySection.browse,
        );
      } else {
        return (
          sourceKey: existingSource.key,
          section: DiscoverySection.categories,
        );
      }
    }

    final fallbackSource =
        (rememberedSourceKey != null
            ? orderedSources.firstWhereOrNull(
                (s) => s.key == rememberedSourceKey,
              )
            : null) ??
        orderedSources.first;

    final resolvedSection = resolveSectionForSource(
      source: fallbackSource,
      enabledExplorePages: enabledExplorePages,
      enabledCategories: enabledCategories,
      rememberedSectionName: rememberedSectionName,
    );

    return (sourceKey: fallbackSource.key, section: resolvedSection);
  }

  /// Purge visited view entries whose source was removed or whose section capability was disabled.
  static Set<({String sourceKey, DiscoverySection section})> purgeInvalidViews({
    required Set<({String sourceKey, DiscoverySection section})> visitedViews,
    required List<ComicSource> orderedSources,
    required List<String> enabledExplorePages,
    required List<String> enabledCategories,
  }) {
    final validSourceKeys = orderedSources.map((s) => s.key).toSet();
    final categoriesSet = enabledCategories.toSet();
    final exploreSet = enabledExplorePages.toSet();

    return visitedViews.where((item) {
      if (!validSourceKeys.contains(item.sourceKey)) return false;
      final s = orderedSources.firstWhereOrNull(
        (src) => src.key == item.sourceKey,
      );
      if (s == null) return false;
      if (item.section == DiscoverySection.browse) {
        return s.explorePages.any((p) => exploreSet.contains(p.title));
      }
      if (item.section == DiscoverySection.categories) {
        final catKey = s.categoryData?.key;
        return catKey != null && categoriesSet.contains(catKey);
      }
      return false;
    }).toSet();
  }

  @override
  State<ExplorePage> createState() => _ExplorePageState();
}

class _ExplorePageState extends State<ExplorePage>
    with
        AutomaticKeepAliveClientMixin<ExplorePage>,
        SingleTickerProviderStateMixin {
  List<ComicSource> orderedSources = [];
  String? currentSourceKey;
  DiscoverySection currentSection = DiscoverySection.browse;

  List<String> _enabledExplorePages = const [];
  List<String> _enabledCategories = const [];
  Set<String> _enabledExplorePagesSet = const {};
  Set<String> _enabledCategoriesSet = const {};

  /// Set of visited view typed identities: (sourceKey, section).
  /// Stored as typed identities; widgets are reconstructed in buildContentBody
  /// from current orderedSources and settings, allowing didUpdateWidget to fire
  /// on updates while preserving element states under stable ValueKeys.
  final Set<({String sourceKey, DiscoverySection section})> _visitedViews = {};
  late final AnimationController _sectionController;
  final _refreshFabController = ScrollAutoHideFabController();
  double _contentHorizontalDragDistance = 0;
  NaviPaneState? naviPane;

  ComicSource? get currentSource {
    final key = currentSourceKey;
    if (key == null) return null;
    return orderedSources.firstWhereOrNull((s) => s.key == key);
  }

  void _loadSettingsData() {
    _enabledExplorePages =
        isNavigationEntryVisible(NavigationEntry.exploreBrowse)
        ? (appdata.settings["explore_pages"] as List?)
                  ?.whereType<String>()
                  .toList() ??
              const []
        : const [];
    _enabledCategories =
        isNavigationEntryVisible(NavigationEntry.exploreCategories)
        ? (appdata.settings["categories"] as List?)
                  ?.whereType<String>()
                  .toList() ??
              const []
        : const [];
    _enabledExplorePagesSet = _enabledExplorePages.toSet();
    _enabledCategoriesSet = _enabledCategories.toSet();
  }

  bool _sourceHasBrowse(ComicSource source) {
    return source.explorePages.any(
      (p) => _enabledExplorePagesSet.contains(p.title),
    );
  }

  bool _sourceHasCategories(ComicSource source) {
    final catKey = source.categoryData?.key;
    return catKey != null && _enabledCategoriesSet.contains(catKey);
  }

  void _syncSourcesAndState({bool isInitial = false}) {
    final previousSources = orderedSources;
    final previousSourceKey = currentSourceKey;
    final previousSection = currentSection;
    final previousExplorePages = _enabledExplorePages;
    final previousCategories = _enabledCategories;

    _loadSettingsData();
    final capabilitiesChanged =
        !listEquals(previousExplorePages, _enabledExplorePages) ||
        !listEquals(previousCategories, _enabledCategories);

    final newOrdered = ExplorePage.deriveOrderedSources(
      allSources: ComicSource.all(),
      enabledExplorePages: _enabledExplorePages,
      enabledCategories: _enabledCategories,
    );
    var sourcesChanged = previousSources.length != newOrdered.length;
    if (!sourcesChanged) {
      for (var i = 0; i < newOrdered.length; i++) {
        if (previousSources[i].key != newOrdered[i].key ||
            !identical(previousSources[i], newOrdered[i])) {
          sourcesChanged = true;
          break;
        }
      }
    }

    orderedSources = newOrdered;

    if (newOrdered.isEmpty) {
      currentSourceKey = null;
      _visitedViews.clear();
      _refreshFabController.reset();
      _resetSectionTransition();
      return;
    }

    if (isInitial) {
      final rememberedSourceKey =
          appdata.implicitData['discovery_source'] as String?;
      final initialSelection = ExplorePage.resolveInitialSelection(
        orderedSources: newOrdered,
        enabledExplorePages: _enabledExplorePages,
        enabledCategories: _enabledCategories,
        requestedSection: widget.initialSection,
        rememberedSourceKey: rememberedSourceKey,
      );
      currentSourceKey = initialSelection.sourceKey;
      currentSection = initialSelection.section;

      // Persist canonical initial state so subsequent unrelated settings changes
      // do not flip requested section back to browse
      if (currentSourceKey != null) {
        appdata.implicitData['discovery_source'] = currentSourceKey;
        appdata.implicitData['discovery_section_$currentSourceKey'] =
            currentSection.name;
        appdata.writeImplicitData();
      }
    } else {
      final rememberedSourceKey =
          appdata.implicitData['discovery_source'] as String?;
      final rememberedSectionName = currentSourceKey != null
          ? appdata.implicitData['discovery_section_$currentSourceKey']
                as String?
          : null;

      final reconciled = ExplorePage.reconcileSelection(
        orderedSources: newOrdered,
        enabledExplorePages: _enabledExplorePages,
        enabledCategories: _enabledCategories,
        currentSourceKey: currentSourceKey,
        currentSection: currentSection,
        rememberedSourceKey: rememberedSourceKey,
        rememberedSectionName: rememberedSectionName,
      );
      currentSourceKey = reconciled.sourceKey;
      currentSection = reconciled.section;
    }

    final purged = ExplorePage.purgeInvalidViews(
      visitedViews: _visitedViews,
      orderedSources: newOrdered,
      enabledExplorePages: _enabledExplorePages,
      enabledCategories: _enabledCategories,
    );
    _visitedViews
      ..clear()
      ..addAll(purged);

    _recordActiveViewVisited();
    if (isInitial ||
        sourcesChanged ||
        capabilitiesChanged ||
        previousSourceKey != currentSourceKey ||
        previousSection != currentSection) {
      _refreshFabController.reset();
      _resetSectionTransition();
    }
  }

  void _resetSectionTransition() {
    _sectionController
      ..stop()
      ..value = currentSection.index.toDouble();
  }

  void _recordActiveViewVisited() {
    final sKey = currentSourceKey;
    if (sKey != null) {
      _visitedViews.add((sourceKey: sKey, section: currentSection));
    }
  }

  void _onSettingsOrSourcesChanged() {
    if (!mounted) return;
    setState(() {
      _syncSourcesAndState();
    });
  }

  void selectSource(String sourceKey) {
    if (currentSourceKey == sourceKey) return;
    final source = orderedSources.firstWhereOrNull((s) => s.key == sourceKey);
    if (source == null) return;

    setState(() {
      currentSourceKey = sourceKey;
      appdata.implicitData['discovery_source'] = sourceKey;

      final rememberedSectionName =
          appdata.implicitData['discovery_section_$sourceKey'] as String?;
      currentSection = ExplorePage.resolveSectionForSource(
        source: source,
        enabledExplorePages: _enabledExplorePages,
        enabledCategories: _enabledCategories,
        rememberedSectionName: rememberedSectionName,
      );

      appdata.implicitData['discovery_section_$sourceKey'] =
          currentSection.name;
      appdata.writeImplicitData();

      _refreshFabController.reset();
      _resetSectionTransition();
      _recordActiveViewVisited();
    });
  }

  void setSection(DiscoverySection section) {
    if (currentSection == section) return;
    final source = currentSource;
    if (source == null) return;
    if ((section == DiscoverySection.browse && !_sourceHasBrowse(source)) ||
        (section == DiscoverySection.categories &&
            !_sourceHasCategories(source))) {
      return;
    }

    setState(() {
      currentSection = section;
      _refreshFabController.reset();
      appdata.implicitData['discovery_section_${source.key}'] = section.name;
      appdata.writeImplicitData();

      _recordActiveViewVisited();
    });
    _sectionController.animateTo(
      section.index.toDouble(),
      duration: AnimationPolicy.reduceMotionOf(context)
          ? Duration.zero
          : context.modernTheme != null
          ? ModernTheme.selection
          : null,
      curve: context.modernTheme != null ? ModernTheme.ease : Curves.easeInOut,
    );
  }

  void _onContentHorizontalDragStart(DragStartDetails _) {
    _contentHorizontalDragDistance = 0;
  }

  void _onContentHorizontalDragUpdate(DragUpdateDetails details) {
    _contentHorizontalDragDistance += details.delta.dx;
  }

  void _onContentHorizontalDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity;
    final direction = velocity == null || velocity == 0
        ? _contentHorizontalDragDistance
        : velocity;
    _contentHorizontalDragDistance = 0;

    final source = currentSource;
    if (source == null ||
        !_sourceHasBrowse(source) ||
        !_sourceHasCategories(source) ||
        direction == 0) {
      return;
    }

    setSection(
      direction < 0 ? DiscoverySection.categories : DiscoverySection.browse,
    );
  }

  void onNaviItemTapped(int index) {
    if (index == 2 && naviPane?.currentPage == 2) {
      toTop();
    }
  }

  void toTop() {
    if (currentSection == DiscoverySection.browse) {
      _activeBrowseView?.toTop();
    } else {
      _activeCategoryView?.toTop();
    }
  }

  void refresh() {
    if (currentSection == DiscoverySection.browse) {
      _activeBrowseView?.refresh();
    } else {
      _activeCategoryView?.refresh();
    }
  }

  _SourceBrowseViewState? get _activeBrowseView =>
      GlobalState.findOrNull<_SourceBrowseViewState>(
        'browse:$currentSourceKey',
      );

  SourceCategoryViewState? get _activeCategoryView =>
      GlobalState.findOrNull<SourceCategoryViewState>(
        'category:$currentSourceKey',
      );

  ScrollController? get _activeScrollController =>
      currentSection == DiscoverySection.browse
      ? _activeBrowseView?._activePageState?.scrollController
      : _activeCategoryView?.scrollController;

  void deepRefresh() {
    if (currentSection == DiscoverySection.browse) {
      _activeBrowseView?.deepRefresh();
    }
  }

  @override
  void initState() {
    super.initState();
    _sectionController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 250),
      value: widget.initialSection.index.toDouble(),
    );
    _syncSourcesAndState(isInitial: true);
    appdata.settings.addListener(_onSettingsOrSourcesChanged);
    ComicSourceManager().addListener(_onSettingsOrSourcesChanged);
    NaviPane.of(context).addNaviItemTapListener(onNaviItemTapped);
  }

  @override
  void didChangeDependencies() {
    naviPane = NaviPane.of(context);
    super.didChangeDependencies();
  }

  @override
  void dispose() {
    appdata.settings.removeListener(_onSettingsOrSourcesChanged);
    ComicSourceManager().removeListener(_onSettingsOrSourcesChanged);
    naviPane?.removeNaviItemTapListener(onNaviItemTapped);
    _refreshFabController.dispose();
    _sectionController.dispose();
    super.dispose();
  }

  void _showSourceSelector(BuildContext context) {
    Widget content(BuildContext sheetContext, ScrollController? scroll) {
      final modern = sheetContext.modernTheme != null;
      final text = Theme.of(sheetContext).textTheme;
      return SafeArea(
        child: Column(
          mainAxisSize: modern ? MainAxisSize.max : MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      "Comic Source".tl,
                      style: modern ? text.titleMedium : ts.s18.bold,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(sheetContext),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: ListView(
                controller: scroll,
                shrinkWrap: !modern,
                padding: modern
                    ? const EdgeInsets.symmetric(horizontal: 12, vertical: 8)
                    : null,
                children: [
                  for (final source in orderedSources) ...[
                    ListTile(
                      leading: const Icon(Icons.source_outlined),
                      title: Text(source.name),
                      subtitle: Text(
                        _getSourceCapabilitiesDesc(source),
                        style: modern ? null : ts.s12,
                      ),
                      trailing: source.key == currentSourceKey
                          ? Icon(
                              Icons.check,
                              color: context.colorScheme.primary,
                            )
                          : null,
                      selected: source.key == currentSourceKey,
                      selectedTileColor: modern
                          ? sheetContext.colorScheme.primaryContainer
                          : null,
                      onTap: () {
                        Navigator.pop(sheetContext);
                        selectSource(source.key);
                      },
                    ),
                  ],
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(Icons.extension_outlined),
                    title: Text("Content Sources".tl),
                    onTap: () {
                      Navigator.pop(sheetContext);
                      context.to(() => const ContentSourcesPage());
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    if (context.modernTheme != null) {
      showAdaptivePanel<void>(context, builder: content);
      return;
    }
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheet) => content(sheet, null),
    );
  }

  String _getSourceCapabilitiesDesc(ComicSource source) {
    final hasBrowse = _sourceHasBrowse(source);
    final hasCategories = _sourceHasCategories(source);
    if (hasBrowse && hasCategories) {
      return "${"Browse".tl} / ${"Categories".tl}";
    } else if (hasBrowse) {
      return "Browse".tl;
    } else if (hasCategories) {
      return "Categories".tl;
    }
    return '';
  }

  Widget _sourceMenu(
    BuildContext context,
    Widget Function(VoidCallback) button,
  ) {
    final colors = context.colorScheme;
    final text = Theme.of(context).textTheme;
    final modern = context.modernTheme!;
    final covered = NavigationInsets.of(context);
    final height =
        (context.height -
                context.padding.vertical -
                context.viewInsets.bottom -
                covered.vertical -
                66)
            .clamp(96.0, 480.0)
            .toDouble();
    final width = (MediaQuery.textScalerOf(context).scale(14) * 22)
        .clamp(312.0, 420.0)
        .toDouble();
    return MenuAnchor(
      useRootOverlay: true,
      alignmentOffset: const Offset(0, 6),
      crossAxisUnconstrained: false,
      consumeOutsideTap: true,
      style: MenuStyle(
        alignment: AlignmentDirectional.bottomStart,
        minimumSize: WidgetStatePropertyAll(Size(width, 0)),
        maximumSize: WidgetStatePropertyAll(Size(width, height)),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(6)),
        backgroundColor: WidgetStatePropertyAll(colors.surfaceContainerLow),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(modern.panelRadius),
            side: BorderSide(color: colors.outlineVariant),
          ),
        ),
      ),
      builder: (context, controller, _) =>
          button(controller.isOpen ? controller.close : controller.open),
      menuChildren: [
        for (final source in orderedSources)
          Semantics(
            selected: source.key == currentSourceKey,
            child: MenuItemButton(
              onPressed: () {
                if (mounted) selectSource(source.key);
              },
              leadingIcon: Icon(
                source.key == currentSourceKey
                    ? Icons.check_rounded
                    : Icons.source_outlined,
                size: 20,
              ),
              style: MenuItemButton.styleFrom(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                backgroundColor: source.key == currentSourceKey
                    ? colors.primaryContainer
                    : null,
                foregroundColor: source.key == currentSourceKey
                    ? colors.onPrimaryContainer
                    : null,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(modern.controlRadius),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Tooltip(
                    message: source.name,
                    child: Text(
                      source.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    _getSourceCapabilitiesDesc(source),
                    style: text.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        const Divider(height: 12),
        MenuItemButton(
          leadingIcon: const Icon(Icons.extension_outlined, size: 20),
          onPressed: () {
            if (context.mounted) context.to(() => const ContentSourcesPage());
          },
          child: Text('Content Sources'.tl),
        ),
      ],
    );
  }

  void _showManageChoices(BuildContext context) {
    showDialog(
      context: context,
      builder: (dialogContext) {
        return SimpleDialog(
          title: Text("Manage".tl),
          children: [
            SimpleDialogOption(
              onPressed: () {
                Navigator.pop(dialogContext);
                showPopUpWidget(App.rootContext, setExplorePagesWidget());
              },
              child: Row(
                children: [
                  const Icon(Icons.tune),
                  const SizedBox(width: 12),
                  Text("Explore Pages".tl),
                ],
              ),
            ),
            SimpleDialogOption(
              onPressed: () {
                Navigator.pop(dialogContext);
                showPopUpWidget(App.rootContext, setCategoryPagesWidget());
              },
              child: Row(
                children: [
                  const Icon(Icons.category_outlined),
                  const SizedBox(width: 12),
                  Text("Category Pages".tl),
                ],
              ),
            ),
            SimpleDialogOption(
              onPressed: () {
                Navigator.pop(dialogContext);
                context.to(() => const ContentSourcesPage());
              },
              child: Row(
                children: [
                  const Icon(Icons.extension_outlined),
                  const SizedBox(width: 12),
                  Text("Content Sources".tl),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget buildEmptyNoSources() {
    return NetworkError(
      message: "${"No Comic Sources".tl}\n${"Please add some sources".tl}",
      retry: () {
        context.to(() => const ContentSourcesPage());
      },
      withAppbar: false,
      buttonText: "Content Sources".tl,
    );
  }

  Widget buildEmptyAllHidden() {
    return NetworkError(
      message: "${"All Pages Hidden".tl}\n${"Please check your settings".tl}",
      retry: () => _showManageChoices(context),
      withAppbar: false,
      buttonText: "Manage".tl,
    );
  }

  Future<void> _showRemoteLibrarySortDialog(
    BuildContext context,
    RemoteLibraryEngine engine,
  ) async {
    var selection = engine.sort;
    final selected = await showDialog<RemoteLibrarySort>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => ContentDialog(
          title: 'Sort'.tl,
          content: RadioGroup<RemoteLibrarySort>(
            groupValue: selection,
            onChanged: (value) {
              if (value != null) setState(() => selection = value);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RadioListTile<RemoteLibrarySort>(
                  title: Text('Name'.tl),
                  value: RemoteLibrarySort.name,
                ),
                RadioListTile<RemoteLibrarySort>(
                  title: Text('Recently added'.tl),
                  value: RemoteLibrarySort.recentlyAdded,
                ),
                RadioListTile<RemoteLibrarySort>(
                  title: Text('Recently updated'.tl),
                  value: RemoteLibrarySort.recentlyModified,
                ),
              ],
            ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context, selection),
              child: Text('Confirm'.tl),
            ),
          ],
        ),
      ),
    );
    if (selected == null) return;
    await engine.setSort(selected);
    if (mounted &&
        currentSourceKey == engine.library.sourceKey &&
        currentSection == DiscoverySection.browse) {
      toTop();
    }
  }

  Widget buildTopBar(BuildContext context) {
    final source = currentSource!;
    final hasBrowse = _sourceHasBrowse(source);
    final hasCategories = _sourceHasCategories(source);
    final canSearchLibrary = RemoteLibraryEngines.forSearch(source.key) != null;
    final remoteEngine = currentSection == DiscoverySection.browse
        ? RemoteLibraryEngines.find(source.key)
        : null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final modern = context.modernTheme;
        final radius = BorderRadius.circular(modern == null ? 8 : 24);
        final colors = context.colorScheme;
        final elevation = modern != null && !AnimationPolicy.disabledOf(context)
            ? 2.0
            : 0.0;
        final shadow = colors.shadow.withValues(alpha: .20);
        final inset = constraints.maxWidth < 300 ? 4.0 : 12.0;
        final rowWidth = constraints.maxWidth - inset * 2;
        final hasTabs = hasBrowse && hasCategories;
        // 以操作按钮的实际数量预留空间。极窄的分屏允许横向滚动，不压缩点击区。
        final actionCount = hasTabs
            ? 1
            : 1 + (canSearchLibrary ? 1 : 0) + (remoteEngine != null ? 1 : 0);
        final fixedWidth =
            actionCount * kMinInteractiveDimension + (hasTabs ? 16.0 : 8.0);
        final minimumWidth =
            fixedWidth + kMinInteractiveDimension + (hasTabs ? 104.0 : 0.0);
        final iconOnly =
            modern != null && rowWidth - fixedWidth - (hasTabs ? 104 : 0) < 76;
        final sourceName = Text(
          source.name,
          style: modern == null
              ? ts.s16.bold
              : Theme.of(context).textTheme.titleSmall,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        );
        Widget sourceButton(VoidCallback onTap) => Material(
          key: const ValueKey('discovery_source_selector'),
          borderRadius: radius,
          elevation: elevation,
          shadowColor: shadow,
          color: modern == null
              ? context.colorScheme.surfaceContainerHighest.toOpacity(0.6)
              : colors.surfaceContainerLow,
          child: InkWell(
            borderRadius: radius,
            onTap: onTap,
            child: iconOnly
                ? Tooltip(
                    message: source.name,
                    child: const SizedBox.square(
                      dimension: kMinInteractiveDimension,
                      child: Icon(Icons.source_outlined, size: 20),
                    ),
                  )
                : Container(
                    height: modern == null ? null : 48,
                    constraints: modern == null
                        ? null
                        : const BoxConstraints(
                            minWidth: kMinInteractiveDimension,
                          ),
                    padding: modern == null
                        ? const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          )
                        : const EdgeInsets.only(left: 12, right: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: modern == null
                              ? sourceName
                              : Tooltip(
                                  message: source.name,
                                  excludeFromSemantics: true,
                                  child: sourceName,
                                ),
                        ),
                        if (modern == null) const SizedBox(width: 4),
                        Icon(
                          Icons.arrow_drop_down,
                          size: 20,
                          color: context.colorScheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
          ),
        );
        final sourceSelector =
            modern != null && (App.isDesktop || context.width > changePoint)
            ? _sourceMenu(context, sourceButton)
            : sourceButton(() => _showSourceSelector(context));

        final sectionSelector = !hasBrowse || !hasCategories
            ? null
            : modern != null
            ? _sectionTabs(
                context,
                rowWidth -
                    fixedWidth -
                    (iconOnly ? kMinInteractiveDimension : 80),
              )
            : SegmentedButton<DiscoverySection>(
                showSelectedIcon: false,
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: WidgetStatePropertyAll(
                    EdgeInsets.symmetric(horizontal: 10),
                  ),
                ),
                segments: [
                  ButtonSegment<DiscoverySection>(
                    value: DiscoverySection.browse,
                    label: Text("Browse".tl),
                  ),
                  ButtonSegment<DiscoverySection>(
                    value: DiscoverySection.categories,
                    label: Text("Categories".tl),
                  ),
                ],
                selected: {currentSection},
                onSelectionChanged: (selected) {
                  setSection(selected.first);
                },
              );

        final manageMenu = PopupMenuButton<String>(
          icon: const Icon(Icons.more_vert),
          tooltip: "Manage".tl,
          onSelected: (action) {
            if (action == 'explore') {
              showPopUpWidget(App.rootContext, setExplorePagesWidget());
            } else if (action == 'categories') {
              showPopUpWidget(App.rootContext, setCategoryPagesWidget());
            } else if (action == 'sources') {
              context.to(() => const ContentSourcesPage());
            } else if (action == 'deepRefresh') {
              deepRefresh();
            } else if (action == 'organize' && remoteEngine != null) {
              context.to<void>(
                () => RemoteOrganizationPage(library: remoteEngine.library),
              );
            }
          },
          itemBuilder: (context) => [
            if (currentSection == DiscoverySection.browse &&
                _activeBrowseView?.canDeepRefresh == true)
              PopupMenuItem(
                value: 'deepRefresh',
                child: Row(
                  children: [
                    const Icon(Icons.sync, size: 20),
                    const SizedBox(width: 12),
                    Text('Full refresh'.tl),
                  ],
                ),
              ),
            if (remoteEngine != null)
              PopupMenuItem(
                value: 'organize',
                child: Row(
                  children: [
                    const Icon(Icons.auto_awesome_outlined, size: 20),
                    const SizedBox(width: 12),
                    Text('AI organization'.tl),
                  ],
                ),
              ),
            PopupMenuItem(
              value: 'explore',
              child: Row(
                children: [
                  const Icon(Icons.tune, size: 20),
                  const SizedBox(width: 12),
                  Text("Explore Pages".tl),
                ],
              ),
            ),
            PopupMenuItem(
              value: 'categories',
              child: Row(
                children: [
                  const Icon(Icons.category_outlined, size: 20),
                  const SizedBox(width: 12),
                  Text("Category Pages".tl),
                ],
              ),
            ),
            PopupMenuItem(
              value: 'sources',
              child: Row(
                children: [
                  const Icon(Icons.extension_outlined, size: 20),
                  const SizedBox(width: 12),
                  Text("Content Sources".tl),
                ],
              ),
            ),
          ],
        );

        final actions = <Widget>[
          if (sectionSelector == null && canSearchLibrary)
            IconButton(
              tooltip: 'Search'.tl,
              icon: const Icon(Icons.search),
              onPressed: () => context.to(
                () => RemoteLibrarySearchPage(sourceKey: source.key),
              ),
            ),
          if (sectionSelector == null && remoteEngine != null)
            IconButton(
              tooltip: 'Sort'.tl,
              icon: const Icon(Icons.sort),
              onPressed: () =>
                  _showRemoteLibrarySortDialog(context, remoteEngine),
            ),
          manageMenu,
        ];
        if (modern != null) {
          final row = Row(
            children: [
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: sourceSelector,
                ),
              ),
              if (sectionSelector != null) ...[
                const SizedBox(width: 8),
                sectionSelector,
              ],
              const SizedBox(width: 8),
              Material(
                color: colors.surfaceContainerLow,
                elevation: elevation,
                shadowColor: shadow,
                shape: const StadiumBorder(),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final action in actions)
                      SizedBox.square(dimension: 48, child: action),
                  ],
                ),
              ),
            ],
          );
          return Padding(
            padding: EdgeInsets.symmetric(horizontal: inset, vertical: 4),
            child: SizedBox(
              height: kMinInteractiveDimension,
              child: rowWidth >= minimumWidth
                  ? row
                  : SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(width: minimumWidth, child: row),
                    ),
            ),
          );
        }

        final padding = EdgeInsets.fromLTRB(12, context.padding.top + 4, 12, 4);
        const minWingWidth = 48.0 + 8.0;
        final maxSectionWidth =
            (constraints.maxWidth - padding.horizontal - minWingWidth * 2)
                .clamp(0.0, double.infinity)
                .toDouble();

        return Container(
          padding: padding,
          child: Row(
            children: sectionSelector == null
                ? [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: sourceSelector,
                      ),
                    ),
                    const SizedBox(width: 8),
                    ...actions,
                  ]
                : [
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: sourceSelector,
                        ),
                      ),
                    ),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxSectionWidth),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: sectionSelector,
                      ),
                    ),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: manageMenu,
                        ),
                      ),
                    ),
                  ],
          ),
        );
      },
    );
  }

  Widget _sectionTabs(BuildContext context, double availableWidth) {
    final colors = context.colorScheme;
    final style = Theme.of(context).textTheme.labelLarge;
    String label(DiscoverySection section) =>
        (section == DiscoverySection.browse ? 'Browse' : 'Categories').tl;
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    );
    var longest = 0.0;
    for (final section in DiscoverySection.values) {
      painter.text = TextSpan(text: label(section), style: style);
      painter.layout();
      if (painter.width > longest) longest = painter.width;
    }
    final labelHeight = painter.height;
    painter.dispose();
    // 空间不足时用带语义和提示的图标，避免把大字号缩成难以阅读的小字。
    final width = availableWidth
        .clamp(104.0, (longest * 2 + 40).clamp(144.0, 256.0))
        .toDouble();
    final icons = longest > (width / 2 - 12) * 1.1 || labelHeight > 44;
    return SizedBox(
      width: icons ? 104 : width,
      height: 48,
      child: Material(
        color: colors.surfaceContainerLow,
        elevation: AnimationPolicy.disabledOf(context) ? 0 : 2,
        shadowColor: colors.shadow.withValues(alpha: .20),
        shape: const StadiumBorder(),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Stack(
            fit: StackFit.expand,
            children: [
              AnimatedBuilder(
                animation: _sectionController,
                builder: (context, child) => Align(
                  alignment: AlignmentDirectional(
                    _sectionController.value * 2 - 1,
                    0,
                  ),
                  child: child,
                ),
                child: FractionallySizedBox(
                  widthFactor: 0.5,
                  heightFactor: 1,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        shape: const StadiumBorder(),
                        color: colors.primaryContainer,
                      ),
                    ),
                  ),
                ),
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final section in DiscoverySection.values)
                    Expanded(
                      child: Semantics(
                        selected: currentSection == section,
                        child: TextButton(
                          onPressed: () => setSection(section),
                          style: TextButton.styleFrom(
                            shape: const StadiumBorder(),
                            minimumSize: Size.zero,
                            textStyle: style,
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            foregroundColor: currentSection == section
                                ? colors.onPrimaryContainer
                                : colors.onSurfaceVariant,
                          ),
                          child: icons
                              ? Tooltip(
                                  message: label(section),
                                  child: Icon(
                                    section == DiscoverySection.browse
                                        ? Icons.explore_outlined
                                        : Icons.category_outlined,
                                    size: 20,
                                  ),
                                )
                              : FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(label(section), maxLines: 1),
                                ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  bool _canRefresh(DiscoverySection section, ComicSource? source) =>
      section == DiscoverySection.browse ||
      SourceCategoryView.canRefresh(source?.categoryData);

  Widget buildFAB() {
    final canRefresh = _canRefresh(currentSection, currentSource);
    return ValueListenableBuilder<bool>(
      valueListenable: _refreshFabController,
      builder: (_, visible, child) =>
          AnimatedScrollFab(visible: canRefresh && visible, child: child!),
      child: FloatingActionButton(
        key: const Key("FAB"),
        tooltip: 'Refresh'.tl,
        heroTag: 'explore_refresh_fab',
        onPressed: refresh,
        child: const Icon(Icons.refresh),
      ),
    );
  }

  Widget buildContentBody(BuildContext context) {
    final source = currentSource;
    if (source == null) {
      return _DiscoveryStatus(child: Center(child: Text("Empty Page".tl)));
    }

    _recordActiveViewVisited();

    final covered = NavigationInsets.of(context);
    final activeKey = (sourceKey: source.key, section: currentSection);
    final views =
        <({String sourceKey, DiscoverySection section, Widget child})>[];
    for (final item in _visitedViews) {
      final itemSource = orderedSources.firstWhereOrNull(
        (s) => s.key == item.sourceKey,
      );
      if (itemSource == null) continue;

      Widget contentWidget;
      if (item.section == DiscoverySection.browse) {
        contentWidget = _SourceBrowseView(
          key: ValueKey('browse_view_${item.sourceKey}'),
          source: itemSource,
          enabledExplorePages: _enabledExplorePages,
          sectionSwipeEnabled:
              _sourceHasBrowse(itemSource) && _sourceHasCategories(itemSource),
          onTabChanged: () {
            if (currentSourceKey == item.sourceKey &&
                currentSection == DiscoverySection.browse) {
              _refreshFabController.reset();
            }
          },
        );
      } else {
        final catData = itemSource.categoryData;
        if (catData == null) continue;
        contentWidget = SourceCategoryView(
          key: ValueKey('category_view_${item.sourceKey}'),
          sourceKey: itemSource.key,
          data: catData,
        );
      }

      // 只在可刷新的列表末尾留出按钮和外边距，切换栏目时不改变其他列表的滚动范围。
      if (context.modernTheme != null &&
          _canRefresh(item.section, itemSource)) {
        contentWidget = NavigationInsets(
          insets: covered.copyWith(bottom: covered.bottom + 72),
          child: contentWidget,
        );
      }
      views.add((
        sourceKey: item.sourceKey,
        section: item.section,
        child: contentWidget,
      ));
    }

    return AnimatedBuilder(
      animation: _sectionController,
      builder: (context, _) {
        final progress = _sectionController.value;
        final isAnimating = _sectionController.isAnimating;
        final children = <Widget>[];
        for (final view in views) {
          final isActive =
              view.sourceKey == activeKey.sourceKey &&
              view.section == activeKey.section;
          final offset = view.section.index.toDouble() - progress;
          final isVisible =
              isActive ||
              (view.sourceKey == source.key && isAnimating && offset.abs() < 1);

          children.add(
            FractionalTranslation(
              key: ValueKey('offstage_${view.section.name}_${view.sourceKey}'),
              translation: Offset(offset, 0),
              child: _buildOffstageView(
                child: view.child,
                isActive: isActive,
                isVisible: isVisible,
              ),
            ),
          );
        }

        return ClipRect(
          child: Stack(fit: StackFit.expand, children: children),
        );
      },
    );
  }

  Widget _buildOffstageView({
    required Widget child,
    required bool isActive,
    required bool isVisible,
  }) {
    return Offstage(
      offstage: !isVisible,
      child: TickerMode(
        enabled: isActive,
        child: IgnorePointer(
          ignoring: !isActive,
          child: ExcludeFocus(
            excluding: !isActive,
            child: ExcludeSemantics(
              excluding: !isActive,
              child: HeroMode(enabled: isActive, child: child),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);

    if (!isNavigationEntryVisible(NavigationEntry.exploreBrowse) &&
        !isNavigationEntryVisible(NavigationEntry.exploreCategories)) {
      return Material(
        child: _DiscoveryStatus(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                'All navigation entries in this section are hidden'.tl,
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ),
      );
    }

    if (ComicSource.isEmpty) {
      return Material(child: _DiscoveryStatus(child: buildEmptyNoSources()));
    }

    if (orderedSources.isEmpty || currentSourceKey == null) {
      return Material(child: _DiscoveryStatus(child: buildEmptyAllHidden()));
    }

    final covered = NavigationInsets.of(context);
    return Material(
      child: Stack(
        children: [
          Positioned.fill(
            child: _DiscoveryToolbar(
              toolbar: buildTopBar(context),
              height: 56,
              // 嵌套的横向列表优先响应滑动。
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragStart: _onContentHorizontalDragStart,
                onHorizontalDragUpdate: _onContentHorizontalDragUpdate,
                onHorizontalDragEnd: _onContentHorizontalDragEnd,
                child: NotificationListener<Notification>(
                  onNotification: (notification) =>
                      _refreshFabController.handleNotification(
                        notification,
                        _activeScrollController,
                      ),
                  child: MediaQuery.removePadding(
                    context: context,
                    removeTop: true,
                    child: MouseDragScrollRegion(
                      child: Builder(builder: buildContentBody),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            right: 16,
            bottom: context.padding.bottom + covered.bottom + 16,
            child: buildFAB(),
          ),
        ],
      ),
    );
  }

  @override
  bool get wantKeepAlive => true;
}

/// 源选择和多页标签可以叠加。累计高度只在最内层的滚动列表首部预留一次。
class _DiscoveryToolbar extends StatelessWidget {
  const _DiscoveryToolbar({
    required this.toolbar,
    required this.child,
    required this.height,
  });

  final Widget toolbar;
  final Widget child;
  final double height;

  @override
  Widget build(BuildContext context) {
    if (context.modernTheme == null) {
      return Column(
        children: [
          toolbar,
          Expanded(child: child),
        ],
      );
    }
    final covered = NavigationInsets.of(context);
    final top = covered.top + context.padding.top;
    return Stack(
      fit: StackFit.expand,
      children: [
        NavigationInsets(
          insets: EdgeInsets.only(top: top + height, bottom: covered.bottom),
          child: child,
        ),
        Positioned(top: top, left: 0, right: 0, height: height, child: toolbar),
      ],
    );
  }
}

/// Dedicated browsing view for a single comic source with its own TabController.
class _SourceBrowseView extends StatefulWidget {
  const _SourceBrowseView({
    required this.source,
    required this.enabledExplorePages,
    required this.sectionSwipeEnabled,
    required this.onTabChanged,
    super.key,
  });

  final ComicSource source;
  final List<String> enabledExplorePages;
  final bool sectionSwipeEnabled;
  final VoidCallback onTabChanged;

  @override
  State<_SourceBrowseView> createState() => _SourceBrowseViewState();
}

class _SourceBrowseViewState extends AutomaticGlobalState<_SourceBrowseView>
    with
        TickerProviderStateMixin,
        AutomaticKeepAliveClientMixin<_SourceBrowseView> {
  @override
  Object? get key => 'browse:${widget.source.key}';

  TabController? _tabController;
  int _lastTabIndex = 0;
  List<ExplorePageData> _pages = const [];

  void _syncPagesAndController() {
    String? activeTitle;
    if (_tabController != null &&
        _tabController!.index >= 0 &&
        _tabController!.index < _pages.length) {
      activeTitle = _pages[_tabController!.index].title;
    } else if (_pages.isNotEmpty) {
      activeTitle = _pages.first.title;
    }

    if (activeTitle == null) {
      final saved = appdata.implicitData['discovery_page_${widget.source.key}'];
      if (saved is String) {
        activeTitle = saved;
      }
    }

    _pages = ExplorePage.getEnabledExplorePagesForSource(
      source: widget.source,
      enabledExplorePages: widget.enabledExplorePages,
    );

    if (_pages.isEmpty) {
      _disposeTabController();
      return;
    }

    int initialIndex = 0;
    if (activeTitle != null) {
      final idx = _pages.indexWhere((p) => p.title == activeTitle);
      if (idx != -1) {
        initialIndex = idx;
      }
    }

    final chosenTitle = _pages[initialIndex].title;
    final storageKey = 'discovery_page_${widget.source.key}';
    if (appdata.implicitData[storageKey] != chosenTitle) {
      appdata.implicitData[storageKey] = chosenTitle;
      appdata.writeImplicitData();
    }

    _lastTabIndex = initialIndex;
    if (_pages.length > 1) {
      if (_tabController == null || _tabController!.length != _pages.length) {
        _disposeTabController();
        _tabController = TabController(
          length: _pages.length,
          initialIndex: initialIndex,
          vsync: this,
        );
        _tabController!.addListener(_onTabChanged);
      } else if (_tabController!.index != initialIndex) {
        _tabController!.index = initialIndex;
      }
    } else {
      _disposeTabController();
    }
  }

  void _onTabChanged() {
    final controller = _tabController;
    if (controller == null) return;
    final index = controller.index;
    if (index != _lastTabIndex) {
      _lastTabIndex = index;
      widget.onTabChanged();
    }
    if (!controller.indexIsChanging && index >= 0 && index < _pages.length) {
      appdata.implicitData['discovery_page_${widget.source.key}'] =
          _pages[index].title;
      appdata.writeImplicitData();
    }
  }

  void _disposeTabController() {
    _tabController?.removeListener(_onTabChanged);
    _tabController?.dispose();
    _tabController = null;
  }

  ExplorePageData? get _activePage {
    final index = _tabController?.index ?? 0;
    return index >= 0 && index < _pages.length ? _pages[index] : null;
  }

  _SingleExplorePageState? get _activePageState {
    final page = _activePage;
    if (page == null) return null;
    return GlobalState.findOrNull<_SingleExplorePageState>(
      '${widget.source.key}:${page.title}',
    );
  }

  bool get canDeepRefresh => _activePage?.onDeepRefresh != null;

  void toTop() => _activePageState?.toTop();

  @override
  void refresh() => _activePageState?.refresh();

  void deepRefresh() => _activePageState?.deepRefresh();

  @override
  void initState() {
    super.initState();
    _syncPagesAndController();
  }

  @override
  void didUpdateWidget(covariant _SourceBrowseView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source ||
        oldWidget.enabledExplorePages != widget.enabledExplorePages) {
      setState(() {
        _syncPagesAndController();
      });
    }
  }

  @override
  void dispose() {
    _disposeTabController();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);

    if (_pages.isEmpty) {
      return _DiscoveryStatus(child: Center(child: Text("Empty Page".tl)));
    }

    if (_pages.length == 1) {
      return _SingleExplorePage(
        sourceKey: widget.source.key,
        title: _pages.first.title,
        key: PageStorageKey('${widget.source.key}:${_pages.first.title}'),
      );
    }

    final modern = context.modernTheme != null;
    return _DiscoveryToolbar(
      height: modern ? 54 : 48,
      toolbar: Material(
        type: modern ? MaterialType.transparency : MaterialType.canvas,
        child: Padding(
          padding: modern
              ? const EdgeInsets.fromLTRB(12, 2, 12, 4)
              : EdgeInsets.zero,
          child: AppTabBar(
            // 按源隔离标签索引和分页位置，两者的存储类型也不同。
            key: PageStorageKey('${widget.source.key}_tabs_${_pages.length}'),
            controller: _tabController,
            tabs: _pages
                .map(
                  (p) => Tab(
                    text: p.title.ts(widget.source.key),
                    key: Key('${widget.source.key}:${p.title}'),
                  ),
                )
                .toList(),
            actionButton: TabActionButton(
              icon: const Icon(Icons.add),
              text: "Add".tl,
              onPressed: () {
                showPopUpWidget(App.rootContext, setExplorePagesWidget());
              },
            ),
          ),
        ),
      ),
      child: TabBarView(
        key: PageStorageKey('${widget.source.key}_pages_${_pages.length}'),
        controller: _tabController,
        physics: widget.sectionSwipeEnabled
            ? const NeverScrollableScrollPhysics()
            : null,
        children: _pages
            .map(
              (p) => _SingleExplorePage(
                sourceKey: widget.source.key,
                title: p.title,
                key: PageStorageKey('${widget.source.key}:${p.title}'),
              ),
            )
            .toList(),
      ),
    );
  }

  @override
  bool get wantKeepAlive => true;
}

class _SingleExplorePage extends StatefulWidget {
  const _SingleExplorePage({
    required this.sourceKey,
    required this.title,
    super.key,
  });

  final String sourceKey;
  final String title;

  @override
  State<_SingleExplorePage> createState() => _SingleExplorePageState();
}

class _SingleExplorePageState extends AutomaticGlobalState<_SingleExplorePage>
    with AutomaticKeepAliveClientMixin<_SingleExplorePage> {
  ExplorePageData? data;
  String? comicSourceKey;

  bool _isRefreshing = false;
  bool _wantKeepAlive = true;
  final ScrollController scrollController = ScrollController();
  VoidCallback? refreshHandler;
  VoidCallback? reloadHandler;

  @override
  Object? get key => '${widget.sourceKey}:${widget.title}';

  void onDataChanged() {
    if (mounted) setState(() {});
    reloadHandler?.call();
  }

  void onSettingsChanged() {
    final explorePages =
        (appdata.settings["explore_pages"] as List?)
            ?.whereType<String>()
            .toList() ??
        const [];
    if (!explorePages.contains(widget.title)) {
      _wantKeepAlive = false;
      updateKeepAlive();
    }
  }

  void _bindSourceData() {
    final oldData = data;
    final source =
        ComicSource.find(widget.sourceKey) ??
        ComicSource.all().firstWhereOrNull((s) => s.key == widget.sourceKey);
    ExplorePageData? newData;
    if (source != null) {
      newData = source.explorePages.firstWhereOrNull(
        (d) => d.title == widget.title,
      );
    }
    if (oldData != newData) {
      _isRefreshing = false;
      oldData?.changeListenable?.removeListener(onDataChanged);
      data = newData;
      comicSourceKey = source?.key;
      newData?.changeListenable?.addListener(onDataChanged);
      refreshHandler = null;
      reloadHandler = null;
      if (mounted) {
        setState(() {});
      }
    }
  }

  void _onSourcesManagerChanged() {
    _bindSourceData();
  }

  @override
  void initState() {
    super.initState();
    _bindSourceData();
    appdata.settings.addListener(onSettingsChanged);
    ComicSourceManager().addListener(_onSourcesManagerChanged);
  }

  @override
  void didUpdateWidget(covariant _SingleExplorePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sourceKey != widget.sourceKey ||
        oldWidget.title != widget.title) {
      _bindSourceData();
    }
  }

  @override
  void dispose() {
    appdata.settings.removeListener(onSettingsChanged);
    ComicSourceManager().removeListener(_onSourcesManagerChanged);
    data?.changeListenable?.removeListener(onDataChanged);
    scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final currentData = data;
    if (currentData == null) {
      return _DiscoveryStatus(child: Center(child: Text("Empty Page".tl)));
    }

    final childStorageKey = PageStorageKey(currentData);

    if (currentData.loadMultiPart != null) {
      return _MultiPartExplorePage(
        key: childStorageKey,
        data: currentData,
        controller: scrollController,
        comicSourceKey: comicSourceKey ?? widget.sourceKey,
        refreshHandlerCallback: (c) {
          refreshHandler = c;
        },
      );
    } else if (currentData.loadPage != null || currentData.loadNext != null) {
      Widget? buildStatus() {
        final message = currentData.statusMessage?.call();
        return message == null
            ? null
            : Padding(padding: const EdgeInsets.all(12), child: Text(message));
      }

      final statusListenable = currentData.statusListenable;
      final status = statusListenable == null
          ? buildStatus()
          : ListenableBuilder(
              listenable: Listenable.merge([
                statusListenable,
                currentData.changeListenable,
              ]),
              builder: (_, _) => buildStatus() ?? const SizedBox.shrink(),
            );
      final hasCustomRefresh =
          currentData.onRefresh != null || currentData.onDeepRefresh != null;
      final list = ComicList(
        enablePageStorage: true,
        preserveScrollPosition: hasCustomRefresh,
        loadPage: currentData.loadPage,
        loadNext: currentData.loadNext,
        key: childStorageKey,
        controller: scrollController,
        refreshHandlerCallback: (c) {
          refreshHandler = c;
        },
        reloadHandlerCallback: (c) {
          reloadHandler = c;
        },
        leadingSliver: status == null
            ? null
            : SliverToBoxAdapter(child: status),
        errorLeading: statusListenable == null ? null : status,
      );
      if (!hasCustomRefresh) return list;

      return Stack(
        fit: StackFit.expand,
        children: [
          list,
          if (_isRefreshing)
            Positioned(
              top: NavigationInsets.of(context).top,
              left: 0,
              right: 0,
              child: const LinearProgressIndicator(),
            ),
        ],
      );
    } else if (currentData.loadMixed != null) {
      return _MixedExplorePage(
        currentData,
        comicSourceKey ?? widget.sourceKey,
        key: childStorageKey,
        controller: scrollController,
        refreshHandlerCallback: (c) {
          refreshHandler = c;
        },
      );
    } else {
      return _DiscoveryStatus(child: Center(child: Text("Empty Page".tl)));
    }
  }

  @override
  void refresh() => _refresh();

  void deepRefresh() => _refresh(deep: true);

  void _refresh({bool deep = false}) {
    final currentData = data;
    if (currentData == null) return;
    final onRefresh = deep ? currentData.onDeepRefresh : currentData.onRefresh;
    if (onRefresh == null) {
      if (!deep) refreshHandler?.call();
      return;
    }
    if (_isRefreshing) return;
    setState(() => _isRefreshing = true);
    unawaited(
      Future<void>.sync(onRefresh).whenComplete(() {
        if (mounted && identical(data, currentData)) {
          setState(() => _isRefreshing = false);
          // 云端漫画库已按实际索引变更通知列表，失败后再次加载会触发首次扫描。
          if (currentData.changeListenable == null ||
              RemoteLibraryEngines.forSearch(widget.sourceKey) == null) {
            reloadHandler?.call();
          }
        }
      }),
    );
  }

  @override
  bool get wantKeepAlive => _wantKeepAlive;

  void toTop() {
    if (scrollController.hasClients) {
      scrollController.animateTo(
        scrollController.position.minScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeInOut,
      );
    }
  }
}

class _MixedExplorePage extends StatefulWidget {
  const _MixedExplorePage(
    this.data,
    this.sourceKey, {
    super.key,
    this.controller,
    required this.refreshHandlerCallback,
  });

  final ExplorePageData data;
  final String sourceKey;
  final ScrollController? controller;
  final void Function(VoidCallback c) refreshHandlerCallback;

  @override
  State<_MixedExplorePage> createState() => _MixedExplorePageState();
}

class _MixedExplorePageState
    extends MultiPageLoadingState<_MixedExplorePage, Object> {
  @override
  Widget buildLoading(BuildContext context) =>
      _DiscoveryStatus(child: super.buildLoading(context));

  @override
  Widget buildError(BuildContext context, String error) =>
      _DiscoveryStatus(child: super.buildError(context, error));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    widget.refreshHandlerCallback(refresh);
  }

  @override
  void didUpdateWidget(covariant _MixedExplorePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    widget.refreshHandlerCallback(refresh);
    if (oldWidget.data != widget.data) {
      reset();
    }
  }

  void refresh() {
    reset();
  }

  Iterable<Widget> buildSlivers(BuildContext context, List<Object> data) sync* {
    List<Comic> cache = [];
    for (var part in data) {
      if (part is ExplorePagePart) {
        if (cache.isNotEmpty) {
          yield SliverGridComics(comics: cache);
          yield const SliverToBoxAdapter(child: Divider());
          cache = [];
        }
        yield* _buildExplorePagePart(part, widget.sourceKey);
        yield const SliverToBoxAdapter(child: Divider());
      } else {
        cache.addAll(part as List<Comic>);
      }
    }
    if (cache.isNotEmpty) {
      yield SliverGridComics(comics: cache);
    }
  }

  @override
  Widget buildContent(BuildContext context, List<Object> data) {
    return SmoothCustomScrollView(
      controller: widget.controller,
      slivers: [
        ...buildSlivers(context, data),
        if (haveNextPage) const SliverListLoadingIndicator(),
      ],
    );
  }

  @override
  Future<Res<List<Object>>> loadData(int page) async {
    var res = await widget.data.loadMixed!(page);
    if (res.error) {
      return res;
    }
    for (var element in res.data) {
      if (element is! ExplorePagePart && element is! List<Comic>) {
        return const Res.error("function loadMixed return invalid data");
      }
    }
    return res;
  }
}

Iterable<Widget> _buildExplorePagePart(
  ExplorePagePart part,
  String sourceKey,
) sync* {
  Widget buildTitle(BuildContext context) {
    final modern = context.modernTheme != null;
    return ConstrainedBox(
      constraints: modern
          ? const BoxConstraints(minHeight: 56)
          : const BoxConstraints.tightFor(height: 60),
      child: Padding(
        padding: modern
            ? const EdgeInsets.fromLTRB(16, 4, 8, 4)
            : const EdgeInsets.fromLTRB(16, 10, 5, 10),
        child: Row(
          children: [
            Expanded(
              child: Text(
                part.title,
                style: modern
                    ? Theme.of(context).textTheme.titleMedium
                    : const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w500,
                      ),
                maxLines: modern ? 2 : 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (part.viewMore != null)
              TextButton(
                onPressed: () {
                  var context = App.mainNavigatorKey!.currentContext!;
                  part.viewMore!.jump(context);
                },
                child: Text("View more".tl),
              ),
          ],
        ),
      ),
    );
  }

  Widget buildComics(ExplorePagePart part) {
    return SliverGridComics(comics: part.comics);
  }

  yield SliverToBoxAdapter(child: Builder(builder: buildTitle));
  yield buildComics(part);
}

class _MultiPartExplorePage extends StatefulWidget {
  const _MultiPartExplorePage({
    super.key,
    required this.data,
    required this.controller,
    required this.comicSourceKey,
    required this.refreshHandlerCallback,
  });

  final ExplorePageData data;
  final ScrollController controller;
  final String comicSourceKey;
  final void Function(VoidCallback c) refreshHandlerCallback;

  @override
  State<_MultiPartExplorePage> createState() => _MultiPartExplorePageState();
}

class _MultiPartExplorePageState extends State<_MultiPartExplorePage> {
  List<ExplorePagePart>? parts;
  bool loading = true;
  bool _inFlight = false;
  String? message;

  Map<String, dynamic> get state => {
    "loading": loading,
    "message": message,
    "parts": parts,
  };

  void restoreState(dynamic state) {
    if (state == null) return;
    loading = state["loading"] ?? true;
    message = state["message"];
    parts = state["parts"];
  }

  void storeState() {
    PageStorage.of(context).writeState(context, state);
  }

  void refresh() {
    if (!mounted) return;
    setState(() {
      loading = true;
      message = null;
      parts = null;
    });
    storeState();
    _fetch();
  }

  @override
  void initState() {
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    restoreState(PageStorage.of(context).readState(context));
    widget.refreshHandlerCallback(refresh);
    if (loading && parts == null && message == null) {
      _fetch();
    }
  }

  @override
  void didUpdateWidget(covariant _MultiPartExplorePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    widget.refreshHandlerCallback(refresh);
    if (oldWidget.data != widget.data) {
      refresh();
    }
  }

  void _fetch() async {
    if (_inFlight) return;
    _inFlight = true;
    final loadFunc = widget.data.loadMultiPart;
    if (loadFunc == null) {
      _inFlight = false;
      return;
    }
    final expectedData = widget.data;
    final res = await loadFunc();
    _inFlight = false;
    if (mounted && identical(widget.data, expectedData)) {
      setState(() {
        loading = false;
        if (res.error) {
          message = res.errorMessage;
        } else {
          parts = res.data;
        }
      });
      storeState();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (loading) {
      return const _DiscoveryStatus(
        child: Center(child: CircularProgressIndicator()),
      );
    } else if (message != null) {
      return _DiscoveryStatus(
        child: NetworkError(
          message: message!,
          retry: refresh,
          withAppbar: false,
        ),
      );
    } else {
      return buildPage();
    }
  }

  Widget buildPage() {
    return SmoothCustomScrollView(
      key: const PageStorageKey('scroll'),
      controller: widget.controller,
      slivers: _buildPage().toList(),
    );
  }

  Iterable<Widget> _buildPage() sync* {
    for (var part in parts!) {
      yield* _buildExplorePagePart(part, widget.comicSourceKey);
    }
  }
}
