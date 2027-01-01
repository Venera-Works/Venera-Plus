import 'package:flutter/material.dart';
import 'package:venera_plus/app_shell/home_page.dart';
import 'package:venera_plus/app_shell/library_page.dart';
import 'package:venera_plus/features/discovery/discovery.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/features/search/search.dart';
import 'package:venera_plus/features/settings/settings.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/navigation_settings.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/routing/app_links.dart';

import '../components/navigation_bar.dart';
import '../foundation/app.dart';
import '../foundation/context.dart';

class MainPage extends StatefulWidget {
  const MainPage({super.key});

  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> {
  late final NaviObserver _observer;
  final _readerSystemBarsObserver = ReaderSystemBarsNavigatorObserver();
  GlobalKey<NavigatorState>? _navigatorKey;
  final _naviPaneKey = GlobalKey<NaviPaneState>();
  final _libraryKey = GlobalKey<LibraryPageState>();

  late int index;
  LibrarySection? _initialLibrarySection;
  late DiscoverySection _initialDiscoverySection;

  List<int> get _visiblePageIds => [
    if (isNavigationEntryVisible(NavigationEntry.home)) 0,
    if (isNavigationEntryVisible(NavigationEntry.library)) 1,
    if (isNavigationEntryVisible(NavigationEntry.explore)) 2,
    if (showHistoryNavigationEntry) 4,
    3,
  ];

  // Tab contents listen separately. Unrelated settings should not rebuild
  // the shell or its nested navigator.
  Object get _navigationOptions => (
    home: isNavigationEntryVisible(NavigationEntry.home),
    library: isNavigationEntryVisible(NavigationEntry.library),
    explore: isNavigationEntryVisible(NavigationEntry.explore),
    history: showHistoryNavigationEntry,
    position: settingsNavigationPosition,
    sync: isNavigationEntryVisible(NavigationEntry.homeDataSync),
    search: isNavigationEntryVisible(NavigationEntry.homeSearch),
    libraryHistory: isNavigationEntryVisible(NavigationEntry.libraryHistory),
  );
  late Object _lastNavigationOptions;

  void _onSettingsChanged() {
    if (!mounted) return;
    final options = _navigationOptions;
    if (options == _lastNavigationOptions) return;
    _lastNavigationOptions = options;
    setState(() {
      final visiblePages = _visiblePageIds;
      if (!visiblePages.contains(index)) index = visiblePages.first;
    });
  }

  void to(Widget Function() widget, {bool preventDuplicate = false}) async {
    if (preventDuplicate) {
      var page = widget();
      if ("/${page.runtimeType}" == _observer.routes.last.toString()) return;
    }
    _navigatorKey!.currentContext!.to(widget);
  }

  void back() {
    _navigatorKey!.currentContext!.pop();
  }

  void _openLibraryHistory() {
    if (showHistoryNavigationEntry) {
      _naviPaneKey.currentState?.updatePage(4);
      return;
    }
    if (_libraryKey.currentState == null) {
      _initialLibrarySection = LibrarySection.history;
    } else {
      _libraryKey.currentState?.selectSection(LibrarySection.history);
    }
    if (index != 1) {
      _naviPaneKey.currentState?.updatePage(1);
    }
  }

  @override
  void initState() {
    _observer = NaviObserver();
    _navigatorKey = GlobalKey();
    setAppLinkNavigationReady(false);
    App.mainNavigatorKey = _navigatorKey;

    final startup = StartupPage.fromId(appdata.settings['initialPage']);

    switch (startup) {
      case StartupPage.home:
        index = 0;
        _initialLibrarySection = null;
        _initialDiscoverySection = DiscoverySection.browse;
      case StartupPage.library:
        index = 1;
        _initialLibrarySection = null;
        _initialDiscoverySection = DiscoverySection.browse;
      case StartupPage.favorites:
        index = 1;
        _initialLibrarySection = LibrarySection.favorites;
        _initialDiscoverySection = DiscoverySection.browse;
      case StartupPage.browse:
        index = 2;
        _initialLibrarySection = null;
        _initialDiscoverySection = DiscoverySection.browse;
      case StartupPage.categories:
        index = 2;
        _initialLibrarySection = null;
        _initialDiscoverySection = DiscoverySection.categories;
    }

    final visiblePages = _visiblePageIds;
    if (!visiblePages.contains(index)) index = visiblePages.first;
    _lastNavigationOptions = _navigationOptions;
    appdata.settings.addListener(_onSettingsChanged);

    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          App.mainNavigatorKey == _navigatorKey &&
          _navigatorKey?.currentState != null) {
        setAppLinkNavigationReady(true);
      }
    });
  }

  @override
  void dispose() {
    appdata.settings.removeListener(_onSettingsChanged);
    if (App.mainNavigatorKey == _navigatorKey) {
      setAppLinkNavigationReady(false);
      App.mainNavigatorKey = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visiblePages = _visiblePageIds;
    final settingsHeader =
        index == 3 &&
        context.modernTheme != null &&
        SettingsPage.useTwoViews(context);
    final paneActions = <Widget>[
      if (index != 0 || isNavigationEntryVisible(NavigationEntry.homeDataSync))
        SyncActionButton(onConfigure: () => showDataSyncSettings(context)),
      if (index != 0 || isNavigationEntryVisible(NavigationEntry.homeSearch))
        Tooltip(
          message: "Search".tl,
          child: IconButton(
            icon: const Icon(Icons.search),
            onPressed: () {
              to(() => const SearchPage(), preventDuplicate: true);
            },
          ),
        ),
      if (index == 0) const ReadingFavoritesMenuButton(),
    ];
    return NaviPane(
      key: _naviPaneKey,
      initialPage: index,
      pageIds: visiblePages,
      footerPageIds:
          settingsNavigationPosition == SettingsNavigationPosition.bottomLeft
          ? [if (showHistoryNavigationEntry) 4, 3]
          : const [],
      observer: _observer,
      additionalNavigatorObservers: [_readerSystemBarsObserver],
      navigatorKey: _navigatorKey!,
      paneItems: [
        if (visiblePages.contains(0))
          PaneItemEntry(
            label: 'Home'.tl,
            icon: Icons.home_outlined,
            activeIcon: Icons.home,
          ),
        if (visiblePages.contains(1))
          PaneItemEntry(
            label: 'Library'.tl,
            icon: Icons.local_library_outlined,
            activeIcon: Icons.local_library,
          ),
        if (visiblePages.contains(2))
          PaneItemEntry(
            label: 'Explore'.tl,
            icon: Icons.explore_outlined,
            activeIcon: Icons.explore,
          ),
        if (visiblePages.contains(4))
          PaneItemEntry(
            label: 'Reading Records'.tl,
            icon: Icons.history_outlined,
            activeIcon: Icons.history,
          ),
        PaneItemEntry(
          label: 'Settings'.tl,
          icon: Icons.settings_outlined,
          activeIcon: Icons.settings,
        ),
      ],
      onPageChanged: (i) {
        setState(() {
          index = i;
        });
      },
      showTopBar: !settingsHeader,
      paneActions: paneActions,
      pageBuilder: (pageIndex) {
        return _MainShellPages(
          key: const ValueKey('main_shell_pages_container'),
          currentIndex: pageIndex,
          settingsActions: settingsHeader ? paneActions : null,
          visiblePageIds: visiblePages,
          libraryKey: _libraryKey,
          onOpenHistory:
              showHistoryNavigationEntry ||
                  (visiblePages.contains(1) &&
                      isNavigationEntryVisible(NavigationEntry.libraryHistory))
              ? _openLibraryHistory
              : null,
          initialLibrarySection: _initialLibrarySection,
          initialDiscoverySection: _initialDiscoverySection,
        );
      },
    );
  }
}

class _MainShellPages extends StatefulWidget {
  const _MainShellPages({
    super.key,
    this.settingsActions,
    required this.currentIndex,
    required this.visiblePageIds,
    required this.libraryKey,
    required this.onOpenHistory,
    required this.initialLibrarySection,
    required this.initialDiscoverySection,
  });

  final int currentIndex;
  final List<Widget>? settingsActions;
  final List<int> visiblePageIds;
  final GlobalKey<LibraryPageState> libraryKey;
  final VoidCallback? onOpenHistory;
  final LibrarySection? initialLibrarySection;
  final DiscoverySection initialDiscoverySection;

  @override
  State<_MainShellPages> createState() => _MainShellPagesState();
}

class _MainShellPagesState extends State<_MainShellPages> {
  late final Set<int> _visitedIndices;

  @override
  void initState() {
    super.initState();
    _visitedIndices = {widget.currentIndex};
  }

  @override
  void didUpdateWidget(covariant _MainShellPages oldWidget) {
    super.didUpdateWidget(oldWidget);
    _visitedIndices.add(widget.currentIndex);
  }

  Widget _buildPage(int pageIndex) {
    switch (pageIndex) {
      case 0:
        return HomePage(
          key: const PageStorageKey('main_home'),
          onOpenHistory: widget.onOpenHistory,
        );
      case 1:
        return LibraryPage(
          key: widget.libraryKey,
          initialSection: widget.initialLibrarySection,
          isActive: widget.currentIndex == 1,
        );
      case 2:
        return ExplorePage(
          key: const PageStorageKey('main_explore'),
          initialSection: widget.initialDiscoverySection,
        );
      case 3:
        return SettingsPage(
          isRoot: true,
          isActive: widget.currentIndex == 3,
          headerActions: widget.settingsActions,
        );
      case 4:
        return HistoryPage(
          key: const PageStorageKey('main_history'),
          isRoot: true,
          isActive: widget.currentIndex == 4,
        );
      default:
        return const SizedBox.shrink();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        for (final i in widget.visiblePageIds)
          if (_visitedIndices.contains(i))
            Positioned.fill(
              key: ValueKey('main_dest_$i'),
              child: KeepAliveView(
                isActive: widget.currentIndex == i,
                child: _buildPage(i),
              ),
            ),
      ],
    );
  }
}
