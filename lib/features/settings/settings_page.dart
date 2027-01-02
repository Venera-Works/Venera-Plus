import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/navigation_bar.dart' show NaviObserver;
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/ai/ai.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/settings/about.dart';
import 'package:venera_plus/features/settings/app.dart';
import 'package:venera_plus/features/settings/appearance.dart';
import 'package:venera_plus/features/settings/comic_cards.dart';
import 'package:venera_plus/features/settings/content_sources_page.dart';
import 'package:venera_plus/features/settings/debug.dart';
import 'package:venera_plus/features/settings/explore_settings.dart';
import 'package:venera_plus/features/settings/general.dart';
import 'package:venera_plus/features/settings/library.dart';
import 'package:venera_plus/features/settings/network.dart';
import 'package:venera_plus/features/settings/reader.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/settings/storage.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

export 'setting_search.dart' show SettingsDestination;

Widget _buildSettingsContent(
  SettingsDestination destination,
  SettingSearchRequest? request, {
  ValueChanged<bool>? onDirtyChanged,
  ValueChanged<bool>? onSavingChanged,
  Key? scopeKey,
}) {
  final key = ValueKey(destination);
  final content = switch (destination) {
    SettingsDestination.general => GeneralSettings(key: key),
    SettingsDestination.appearance => AppearanceSettings(key: key),
    SettingsDestination.cards => ComicCardSettings(key: key),
    SettingsDestination.reader => ReaderSettings(key: key),
    SettingsDestination.library => LibrarySettings(key: key),
    SettingsDestination.search => ExploreSettings(key: key),
    SettingsDestination.blocking => BlockingSettings(key: key),
    SettingsDestination.sources => ContentSourcesPage(
      key: key,
      initialSection: switch (request?.target) {
        SettingEntry.cloudLibraries ||
        SettingEntry.libraryUpdates => ContentSourceSection.cloudLibraries,
        _ => ContentSourceSection.websites,
      },
    ),
    SettingsDestination.storage => StorageSettings(key: key),
    SettingsDestination.sync => SyncSettings(
      key: key,
      onDirtyChanged: onDirtyChanged,
      onSavingChanged: onSavingChanged,
    ),
    SettingsDestination.backup => BackupSettings(key: key),
    SettingsDestination.accounts => CloudAccountsSettings(key: key),
    SettingsDestination.bangumi => BangumiServiceSettings(
      key: key,
      onDirtyChanged: onDirtyChanged,
      onSavingChanged: onSavingChanged,
    ),
    SettingsDestination.readingStats => ReadingStatsPage(key: key),
    SettingsDestination.network => NetworkSettings(key: key),
    SettingsDestination.ai => AiSettingsPage(key: key),
    SettingsDestination.advanced => AdvancedSettings(key: key),
    SettingsDestination.about => AboutSettings(key: key),
  };
  return MouseDragScrollRegion(
    child: SettingSearchScope(key: scopeKey, request: request, child: content),
  );
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    this.initialDestination,
    this.isRoot = false,
    this.isActive = true,
    this.headerActions,
    super.key,
  });

  final SettingsDestination? initialDestination;
  final bool isRoot;
  final bool isActive;
  final List<Widget>? headerActions;

  static bool useTwoViews(BuildContext context) => context.width > 720;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsGroup {
  const _SettingsGroup({required this.title, required this.destinations});

  final String title;
  final List<_SettingsItem> destinations;
}

class _SettingsItem {
  const _SettingsItem({
    required this.destination,
    required this.title,
    required this.icon,
  });

  final SettingsDestination destination;
  final String title;
  final IconData icon;
}

class _SettingsPageState extends State<SettingsPage> {
  SettingsDestination? currentPage;
  GlobalKey<NavigatorState> _detailNavKey = GlobalKey<NavigatorState>();
  NaviObserver _detailObserver = NaviObserver();
  List<Page<void>> _detailPages = const [];
  bool _innerCanPop = false;
  bool _confirmingDestination = false;
  bool _hasDraft = false;
  bool _saving = false;
  GlobalKey _contentKey = GlobalKey();
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  SettingSearchRequest? _request;

  @override
  void dispose() {
    _searchFocus.dispose();
    _search.dispose();
    super.dispose();
  }

  ColorScheme get colors => Theme.of(context).colorScheme;

  bool get enableTwoViews => SettingsPage.useTwoViews(context);

  // 根设置页没有 Scaffold 代为缩小视口，键盘与悬浮底栏占用的区域重叠。
  double get _listBottomInset => math.max(
    NavigationInsets.of(context).bottom + context.padding.bottom,
    MediaQuery.viewInsetsOf(context).bottom,
  );

  @override
  void initState() {
    super.initState();
    currentPage = widget.initialDestination;
  }

  Future<bool> _confirmDiscard() async {
    if (_confirmingDestination) return false;
    var confirmed = false;
    _confirmingDestination = true;
    try {
      await showConfirmDialog(
        context: context,
        title: 'Discard unsaved changes?'.tl,
        content: 'Leaving this page will discard your unsaved changes.'.tl,
        confirmText: 'Discard changes',
        onConfirm: () => confirmed = true,
      );
    } finally {
      _confirmingDestination = false;
    }
    return mounted && confirmed;
  }

  Future<void> _selectDestination(
    SettingsDestination destination, {
    SettingEntry? entry,
  }) async {
    if (_confirmingDestination ||
        (currentPage == destination && _search.text.isEmpty)) {
      return;
    }
    if (_saving) {
      context.showMessage(message: 'Saving changes, please wait.'.tl);
      return;
    }
    _searchFocus.unfocus();
    final request = entry == null ? null : SettingSearchRequest(entry);
    if (!App.isDesktop && !enableTwoViews && currentPage == null) {
      _search.clear();
      await context.to(
        () => Material(child: _buildSettingsContent(destination, request)),
      );
      return;
    }
    // 脚本编辑器等子页面自行处理退出拦截，普通子页面可直接切换分类。
    if (_detailObserver.routes.any(
      (route) =>
          route.isCurrent &&
          route.popDisposition == RoutePopDisposition.doNotPop,
    )) {
      await _detailNavKey.currentState?.maybePop();
      return;
    }
    if (_hasDraft && !await _confirmDiscard()) return;
    _search.clear();
    setState(() {
      _hasDraft = false;
      _request = request;
      _detailPages = const [];
      _contentKey = GlobalKey();
      _detailNavKey = GlobalKey<NavigatorState>();
      _detailObserver = NaviObserver();
      currentPage = destination;
      _innerCanPop = false;
    });
  }

  Future<void> _handleBack() async {
    if (currentPage != null) {
      final innerNav = _detailNavKey.currentState;
      // 紧凑布局有一层列表占位，canPop 本身无法区分编辑表单和它打开的目录选择页。
      final form = _contentKey.currentContext;
      if (form != null && ModalRoute.isCurrentOf(form) == false) {
        await innerNav?.maybePop();
        return;
      }
      if (_saving) {
        context.showMessage(message: 'Saving changes, please wait.'.tl);
        return;
      }
      if (_hasDraft && !await _confirmDiscard()) return;
      if (innerNav != null && (_innerCanPop || innerNav.canPop())) {
        final didPop = await innerNav.maybePop();
        if (didPop || !mounted) return;
      }
      if (!enableTwoViews || widget.initialDestination == null) {
        setState(() {
          currentPage = null;
          _hasDraft = false;
          _innerCanPop = false;
        });
        return;
      }
    }
    if (widget.isRoot) return;
    context.pop();
  }

  @override
  Widget build(BuildContext context) {
    final covered = NavigationInsets.of(context);
    return PopScope(
      canPop:
          !widget.isActive ||
          currentPage == null ||
          (enableTwoViews &&
              widget.initialDestination != null &&
              !_saving &&
              !_hasDraft &&
              !_innerCanPop &&
              (_detailNavKey.currentState?.canPop() != true) &&
              !_confirmingDestination),
      onPopInvokedWithResult: (didPop, result) {
        if (didPop || !widget.isActive) return;
        _handleBack();
      },
      child: Material(
        child: Padding(
          padding: EdgeInsets.only(top: covered.top),
          child: NavigationInsets(
            insets: EdgeInsets.only(bottom: covered.bottom),
            child: buildBody(),
          ),
        ),
      ),
    );
  }

  Widget buildBody() {
    if (!enableTwoViews && currentPage == null) return buildLeft();
    final covered = NavigationInsets.of(context);
    return Row(
      children: [
        if (enableTwoViews) ...[
          SizedBox(width: 280, height: double.infinity, child: buildLeft()),
          Container(
            height: double.infinity,
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(
                  color: context.colorScheme.outlineVariant,
                  width: 0.6,
                ),
              ),
            ),
          ),
        ],
        Expanded(
          key: const ValueKey('settings-detail'),
          child: Padding(
            padding: EdgeInsets.only(bottom: covered.bottom),
            child: NavigationInsets(
              insets: EdgeInsets.zero,
              child: enableTwoViews && context.modernTheme != null
                  ? Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 960),
                        // 每次只挂载当前分类的导航器，旧页面不会继续接收返回和搜索通知。
                        child: TweenAnimationBuilder<double>(
                          key: ValueKey(_detailNavKey),
                          tween: Tween(begin: 0.0, end: 1.0),
                          duration: AnimationPolicy.durationOf(
                            context,
                            ModernTheme.switchPage,
                          ),
                          curve: ModernTheme.ease,
                          builder: (context, value, child) => Opacity(
                            opacity: value,
                            child: Transform.translate(
                              offset: Offset(12 * (1 - value), 0),
                              child: child,
                            ),
                          ),
                          child: buildRight(),
                        ),
                      ),
                    )
                  : buildRight(),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildBackButton() => IconButton(
    key: const Key('settings-back-button'),
    tooltip: 'Back'.tl,
    icon: const Icon(Icons.arrow_back),
    onPressed: _handleBack,
  );

  Widget buildLeft() {
    final modern = context.modernTheme != null;
    return Material(
      color: modern && enableTwoViews ? colors.surfaceContainerLow : null,
      child: Column(
        children: [
          if (!widget.isRoot || widget.headerActions != null) ...[
            SizedBox(height: MediaQuery.of(context).padding.top),
            SizedBox(
              height: modern && enableTwoViews ? 52 : 56,
              child: Row(
                children: [
                  if (!widget.isRoot && currentPage == null) ...[
                    const SizedBox(width: 8),
                    _buildBackButton(),
                    const SizedBox(width: 24),
                  ] else
                    const SizedBox(width: 16),
                  if (widget.headerActions case final actions?) ...[
                    Expanded(
                      child: Text(
                        "Settings".tl,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    ...actions,
                    const SizedBox(width: 8),
                  ] else
                    Text(
                      "Settings".tl,
                      style: modern
                          ? Theme.of(context).textTheme.titleLarge
                          : ts.s20,
                    ),
                ],
              ),
            ),
            const SizedBox(height: 4),
          ],
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: TextField(
              controller: _search,
              focusNode: _searchFocus,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search),
                hintText: 'Search settings'.tl,
                isDense: true,
                suffixIcon: ValueListenableBuilder(
                  valueListenable: _search,
                  builder: (_, value, _) => value.text.isEmpty
                      ? const SizedBox.shrink()
                      : IconButton(
                          icon: const Icon(Icons.clear, size: 20),
                          tooltip: 'Clear'.tl,
                          onPressed: _search.clear,
                        ),
                ),
              ),
            ),
          ),
          Expanded(
            child: ValueListenableBuilder(
              valueListenable: _search,
              builder: (_, value, _) => buildCategories(value.text.trim()),
            ),
          ),
        ],
      ),
    );
  }

  Widget buildCategories(String query) {
    final modern = context.modernTheme;
    const groups = [
      _SettingsGroup(
        title: 'Preferences',
        destinations: [
          _SettingsItem(
            destination: SettingsDestination.general,
            title: 'General',
            icon: Icons.settings_outlined,
          ),
          _SettingsItem(
            destination: SettingsDestination.appearance,
            title: 'Appearance',
            icon: Icons.palette_outlined,
          ),
          _SettingsItem(
            destination: SettingsDestination.cards,
            title: 'Comic Cards',
            icon: Icons.grid_view_outlined,
          ),
          _SettingsItem(
            destination: SettingsDestination.reader,
            title: 'Reader',
            icon: Icons.menu_book_outlined,
          ),
        ],
      ),
      _SettingsGroup(
        title: 'Content',
        destinations: [
          _SettingsItem(
            destination: SettingsDestination.library,
            title: 'Library',
            icon: Icons.collections_bookmark_outlined,
          ),
          _SettingsItem(
            destination: SettingsDestination.search,
            title: 'Search',
            icon: Icons.search,
          ),
          _SettingsItem(
            destination: SettingsDestination.blocking,
            title: 'Blocking rules',
            icon: Icons.block,
          ),
          _SettingsItem(
            destination: SettingsDestination.sources,
            title: 'Sources',
            icon: Icons.extension_outlined,
          ),
        ],
      ),
      _SettingsGroup(
        title: 'Data',
        destinations: [
          _SettingsItem(
            destination: SettingsDestination.storage,
            title: 'Storage',
            icon: Icons.storage_outlined,
          ),
          _SettingsItem(
            destination: SettingsDestination.sync,
            title: 'Sync',
            icon: Icons.cloud_sync_outlined,
          ),
          _SettingsItem(
            destination: SettingsDestination.backup,
            title: 'Backup',
            icon: Icons.backup_outlined,
          ),
          _SettingsItem(
            destination: SettingsDestination.readingStats,
            title: 'Reading statistics',
            icon: Icons.query_stats,
          ),
        ],
      ),
      _SettingsGroup(
        title: 'Services',
        destinations: [
          _SettingsItem(
            destination: SettingsDestination.accounts,
            title: 'Cloud Accounts',
            icon: Icons.cloud_outlined,
          ),
          _SettingsItem(
            destination: SettingsDestination.bangumi,
            title: 'Bangumi',
            icon: Icons.track_changes_outlined,
          ),
          _SettingsItem(
            destination: SettingsDestination.ai,
            title: 'AI services',
            icon: Icons.auto_awesome_outlined,
          ),
        ],
      ),
      _SettingsGroup(
        title: 'System',
        destinations: [
          _SettingsItem(
            destination: SettingsDestination.network,
            title: 'Network',
            icon: Icons.public,
          ),
          _SettingsItem(
            destination: SettingsDestination.advanced,
            title: 'Debugging',
            icon: Icons.bug_report_outlined,
          ),
          _SettingsItem(
            destination: SettingsDestination.about,
            title: 'About',
            icon: Icons.info_outline,
          ),
        ],
      ),
    ];

    if (query.isNotEmpty) {
      // 宽屏中可以一边保留搜索词，一边在详情页调整选项的生效条件。
      return ListenableBuilder(
        listenable: appdata.settings,
        builder: (context, _) => _searchResults(groups, query),
      );
    }

    Widget buildItem(_SettingsItem item) {
      final bool selected = item.destination == currentPage;

      if (modern != null) {
        final sidebar = enableTwoViews;
        final radius = BorderRadius.circular(modern.controlRadius);
        final tile = ListTile(
          key: ValueKey(item.destination),
          selected: selected,
          selectedColor: colors.onPrimaryContainer,
          selectedTileColor: Colors.transparent,
          iconColor: colors.onSurfaceVariant,
          shape: sidebar ? RoundedRectangleBorder(borderRadius: radius) : null,
          minTileHeight: sidebar ? 44 : 52,
          minLeadingWidth: 20,
          horizontalTitleGap: 12,
          contentPadding: EdgeInsets.symmetric(horizontal: sidebar ? 12 : 16),
          leading: AnimatedScale(
            scale: selected ? 1.1 : 1,
            duration: AnimationPolicy.durationOf(context, ModernTheme.feedback),
            curve: ModernTheme.ease,
            child: Icon(item.icon, size: 20),
          ),
          title: Text(
            item.title.tl,
            style: selected
                ? const TextStyle(fontWeight: FontWeight.w600)
                : null,
          ),
          trailing: sidebar ? null : const Icon(Icons.arrow_right),
          onTap: () => _selectDestination(item.destination),
        );
        if (!sidebar) return ModernPress(child: tile);
        final duration = AnimationPolicy.durationOf(
          context,
          ModernTheme.selection,
        );
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
          child: ModernPress(
            child: AnimatedContainer(
              duration: duration,
              curve: ModernTheme.ease,
              decoration: BoxDecoration(
                color: selected
                    ? colors.primaryContainer
                    : colors.primaryContainer.withValues(alpha: 0),
                borderRadius: radius,
              ),
              child: Material(
                type: MaterialType.transparency,
                child: Stack(
                  alignment: AlignmentDirectional.centerStart,
                  children: [
                    AnimatedContainer(
                      duration: duration,
                      curve: ModernTheme.settle,
                      width: 3,
                      height: selected ? 20 : 0,
                      decoration: BoxDecoration(
                        color: colors.primary,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    tile,
                  ],
                ),
              ),
            ),
          ),
        );
      }

      Widget content = AnimatedContainer(
        key: ValueKey(item.destination),
        duration: const Duration(milliseconds: 200),
        width: double.infinity,
        height: 46,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: selected ? colors.primaryContainer.toOpacity(0.36) : null,
          border: Border(
            left: BorderSide(
              color: selected ? colors.primary : Colors.transparent,
              width: 3,
            ),
          ),
        ),
        child: Row(
          children: [
            Icon(item.icon, size: 20, color: selected ? colors.primary : null),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                item.title.tl,
                style: ts.s16.copyWith(
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  color: selected ? colors.primary : null,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (selected) Icon(Icons.arrow_right, color: colors.primary),
          ],
        ),
      );

      return Padding(
        padding: enableTwoViews
            ? const EdgeInsets.fromLTRB(8, 0, 8, 0)
            : const EdgeInsets.symmetric(horizontal: 8),
        child: ClickInkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => _selectDestination(item.destination),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: content,
          ),
        ).paddingVertical(2),
      );
    }

    if (modern != null) {
      return MouseDragScrollRegion(
        child: ListView(
          padding: EdgeInsets.only(bottom: 20 + _listBottomInset),
          children: [
            for (final group in groups) ...[
              Padding(
                padding: enableTwoViews
                    ? const EdgeInsets.fromLTRB(24, 18, 16, 8)
                    : const EdgeInsets.fromLTRB(16, 20, 16, 10),
                child: Semantics(
                  header: true,
                  child: Text(
                    group.title.tl,
                    style: enableTwoViews
                        ? Theme.of(context).textTheme.labelLarge?.copyWith(
                            color: colors.onSurfaceVariant,
                          )
                        : Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              ),
              if (enableTwoViews)
                ...group.destinations.map(buildItem)
              else
                SettingsPanel(
                  children: group.destinations.map(buildItem).toList(),
                ),
            ],
          ],
        ),
      );
    }

    final categoryList = ListView(
      padding: EdgeInsets.zero,
      children: [
        for (final group in groups) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(
              group.title.tl,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: colors.primary,
                letterSpacing: 0.5,
              ),
            ),
          ),
          for (final item in group.destinations) buildItem(item),
        ],
        const SizedBox(height: 16),
      ],
    );
    return MouseDragScrollRegion(child: categoryList);
  }

  Widget _searchResults(List<_SettingsGroup> groups, String query) {
    String normalize(String text) =>
        text.toLowerCase().replaceAll(RegExp(r'[\s_\-]+'), '');
    final terms = query.split(RegExp(r'\s+')).map(normalize).toList();
    final results = <Widget>[];
    final related = <Widget>[];

    for (final group in groups) {
      for (final item in group.destinations) {
        final destination = item.destination;
        final category =
            '${group.title.tl} ${group.title} ${item.title.tl} ${item.title} ${destination.name}';
        final aliases = switch (destination) {
          SettingsDestination.readingStats =>
            '阅读时长 阅读排行 阅读时间 reading time duration ranking',
          SettingsDestination.appearance => '外观 外觀 导航 界面',
          SettingsDestination.advanced => '高级 高級 advanced',
          SettingsDestination.blocking => '黑名单 屏蔽规则 关键词过滤',
          SettingsDestination.storage => '下载 缓存 downloads cache',
          SettingsDestination.backup => '恢复 还原 导出 导入 archive restore',
          SettingsDestination.ai => '人工智能 模型 OpenAI',
          _ => '',
        };

        void match(SettingEntry? entry) {
          final title = entry?.title ?? item.title.tl;
          final keywords = normalize(
            entry == null
                ? '$title ${item.title} $aliases'
                : '$title ${entry.titleKey} ${entry.name} ${entry.aliases}',
          );
          final section = entry?.section ?? '';
          final all = normalize('$keywords $category $section ${section.tl}');
          if (!terms.every(all.contains)) return;
          (SettingEntry, String)? requirement;
          if (entry != null && !entry.visible(context)) {
            if (!entry.supported) return;
            requirement = entry.prerequisite(context);
            if (requirement == null) return;
          }
          final path = [
            group.title.tl,
            if (entry != null) item.title.tl,
            if (entry?.parent case final parent?
                when parent.titleKey != section)
              parent.title,
            if (section.isNotEmpty && section != item.title) section.tl,
          ];
          final directMatch = terms.every(keywords.contains);
          final list = directMatch ? results : related;
          final tile = ListTile(
            leading: Icon(item.icon, size: 20),
            title: Text(
              title,
              style: directMatch
                  ? TextStyle(
                      color: colors.primary,
                      fontWeight: FontWeight.w600,
                    )
                  : null,
            ),
            subtitle: Text(
              [
                path.join(' › '),
                if (requirement != null) requirement.$2.tl,
              ].join('\n'),
            ),
            onTap: () => _selectDestination(
              destination,
              entry: requirement?.$1 ?? entry,
            ),
          );
          list.add(
            context.modernTheme == null ? tile : ModernPress(child: tile),
          );
        }

        // 网盘账号的搜索锚点就在页面标题上，保留一个命中项。
        if (destination != SettingsDestination.accounts) match(null);
        for (final entry in SettingEntry.values) {
          if (entry.destination == destination) match(entry);
        }
      }
    }
    if (results.isEmpty && related.isEmpty) {
      final empty = Center(child: Text('No matching settings'.tl));
      return context.modernTheme == null
          ? empty
          : Padding(
              padding: EdgeInsets.only(bottom: _listBottomInset),
              child: empty,
            );
    }
    return MouseDragScrollRegion(
      child: ListView(
        key: ValueKey(query),
        padding: context.modernTheme == null
            ? EdgeInsets.zero
            : EdgeInsets.only(bottom: _listBottomInset),
        children: [...results, ...related],
      ),
    );
  }

  Widget buildRight() {
    final destination = currentPage;
    if (destination == null) {
      return const SizedBox();
    }
    final compact = !enableTwoViews;
    final pageKey = ValueKey(destination);
    // 只在布局或分类实际变化时更新页面列表，避免返回状态通知反复重建路由。
    if (_detailPages.length != (compact ? 2 : 1) ||
        _detailPages.last.key != pageKey) {
      final navKey = _detailNavKey;
      _detailPages = [
        if (compact)
          const MaterialPage<void>(
            key: ValueKey('settings-list'),
            child: SizedBox.shrink(),
          ),
        MaterialPage<void>(
          key: pageKey,
          child: _buildSettingsContent(
            destination,
            _request,
            scopeKey: _contentKey,
            onSavingChanged: (saving) {
              if (mounted && navKey == _detailNavKey && _saving != saving) {
                setState(() => _saving = saving);
              }
            },
            onDirtyChanged: (dirty) {
              if (mounted && navKey == _detailNavKey && _hasDraft != dirty) {
                setState(() => _hasDraft = dirty);
              }
            },
          ),
        ),
      ];
    }
    return NotificationListener<NavigationNotification>(
      onNotification: (notification) {
        if (_innerCanPop != notification.canHandlePop) {
          setState(() {
            _innerCanPop = notification.canHandlePop;
          });
        }
        return false;
      },
      child: AppbarLeadingScope(
        leading: compact && !_hasDraft && !_saving ? null : _buildBackButton(),
        child: Navigator(
          key: _detailNavKey,
          observers: [_detailObserver],
          pages: _detailPages,
          onDidRemovePage: (page) {
            if (page.key == pageKey && currentPage == destination) {
              setState(() {
                currentPage = null;
                _hasDraft = false;
                _innerCanPop = false;
              });
            }
          },
        ),
      ),
    );
  }
}
