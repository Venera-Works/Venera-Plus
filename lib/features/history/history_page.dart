import 'package:venera_plus/foundation/appdata.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/flyout.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/selection_bar.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/routing/comic_navigation.dart';

class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key, this.isRoot = false, this.isActive = true});

  final bool isRoot;
  final bool isActive;
  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  ModalRoute<dynamic>? _route;
  bool _tickerModeEnabled = true;
  bool _needsRefresh = true;
  List<KeywordRule> _blockedRules = [];

  int? get _galleryColumns =>
      appdata.settings['historyDisplayMode'] == favoriteDisplayGallery
      ? normalizeFavoriteGalleryColumns(
          appdata.settings['historyGalleryColumns'],
        )
      : null;
  int? _lastGalleryColumns;

  bool get _isVisible =>
      widget.isActive && _tickerModeEnabled && (_route?.isCurrent ?? true);

  @override
  void initState() {
    HistoryManager().addListener(onUpdate);
    appdata.settings.addListener(_onSettingsChanged);
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    // A reader on the root navigator also covers the library's nested route.
    _tickerModeEnabled = TickerMode.valuesOf(context).enabled;
    _refreshIfVisible();
  }

  @override
  void didUpdateWidget(covariant HistoryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _refreshIfVisible();
  }

  @override
  void dispose() {
    HistoryManager().removeListener(onUpdate);
    appdata.settings.removeListener(_onSettingsChanged);
    super.dispose();
  }

  void _onSettingsChanged() {
    if (_lastGalleryColumns == _galleryColumns &&
        listEquals(_blockedRules, comicKeywordFilter().rules)) {
      return;
    }
    if (_isVisible) setState(_refreshIfVisible);
  }

  void onUpdate() {
    _needsRefresh = true;
    // Reading progress changes during a swipe. Query only when this tab and
    // its route are visible again, coalescing all intervening notifications.
    if (_isVisible) setState(_refreshIfVisible);
  }

  void _refreshIfVisible() {
    if (!_isVisible) return;
    _lastGalleryColumns = _galleryColumns;
    _refreshComics();
  }

  void _refreshComics() {
    final filter = comicKeywordFilter();
    if (!_needsRefresh && listEquals(_blockedRules, filter.rules)) return;
    if (_needsRefresh) {
      comics = HistoryManager().getAll();
      _needsRefresh = false;
    }
    _blockedRules = filter.rules;
    visibleComics = comics
        .where((comic) => matchComicKeyword(comic, filter: filter) == null)
        .toList();
    if (multiSelectMode) {
      selectedComics = {
        for (final comic in visibleComics)
          if (selectedComics.containsKey(comic)) comic: true,
      };
      if (selectedComics.isEmpty) {
        multiSelectMode = false;
      }
    }
  }

  List<History> comics = [];
  List<History> visibleComics = [];
  var controller = FlyoutController();

  bool multiSelectMode = false;
  Map<History, bool> selectedComics = {};

  void selectAll() {
    setState(() {
      selectedComics = {for (final comic in visibleComics) comic: true};
    });
  }

  void deSelect() {
    setState(() {
      selectedComics.clear();
    });
  }

  void invertSelection() {
    setState(() {
      selectedComics = {
        for (final comic in visibleComics)
          if (!selectedComics.containsKey(comic)) comic: true,
      };
    });
  }

  Future<void> _addSelectedToFavorites() async {
    final requested = selectedComics.keys.toSet();
    final folder = await selectLocalFavoriteFolder();
    if (!mounted || folder == null || !multiSelectMode) return;

    // 弹窗覆盖期间历史和屏蔽规则可能已经同步，先应用待处理的刷新。
    _refreshComics();
    LocalFavoritesManager().batchAddFavorites(folder, [
      for (final history in selectedComics.keys.where(requested.contains))
        FavoriteItem(
          id: history.id,
          name: history.title,
          coverPath: history.cover,
          author: history.subtitle,
          type: history.type,
          tags: const [],
        ),
    ]);
    setState(() {
      multiSelectMode = false;
      selectedComics.clear();
    });
  }

  void _confirmRemoveHistories(
    Iterable<History> histories, {
    bool exitMultiSelect = false,
  }) {
    final ids = [
      for (final history in histories) ComicID(history.type, history.id),
    ];
    if (ids.isEmpty) return;
    showConfirmDialog(
      context: context,
      title: 'Remove'.tl,
      content: 'Remove reading records (@count)?'.tlParams({
        'count': ids.length,
      }),
      confirmText: 'Remove',
      btnColor: context.colorScheme.error,
      onConfirm: () {
        if (!mounted) return;
        HistoryManager().batchDeleteHistories(ids);
        if (exitMultiSelect) {
          setState(() {
            multiSelectMode = false;
            selectedComics.clear();
          });
        }
      },
    );
  }

  void _refreshHistory(History source) async {
    var result = await HistoryManager().refreshHistoryInfo(source);
    if (result) {
      if (mounted) {
        App.rootContext.showMessage(message: "Refresh Success".tl);
      }
    } else {
      if (mounted) {
        App.rootContext.showMessage(message: "Refresh Failed".tl);
      }
    }
  }

  void _refreshAllHistories() async {
    bool isCanceled = false;
    void onCancel() {
      isCanceled = true;
    }

    var loadingController = showLoadingDialog(
      App.rootContext,
      withProgress: true,
      cancelButtonText: "Cancel".tl,
      onCancel: onCancel,
      message: "Refreshing Histories".tl,
    );

    int success = 0;
    int failed = 0;
    int skipped = 0;

    await for (var progress in HistoryManager().refreshAllHistoriesStream()) {
      if (isCanceled) {
        return;
      }
      if (progress.total > 0) {
        loadingController.setProgress(progress.current / progress.total);
      }
      success = progress.success;
      failed = progress.failed;
      skipped = progress.skipped;
    }

    loadingController.close();

    if (mounted) {
      App.rootContext.showMessage(
        message:
            "Refresh Completed: Success @success, Failed @failed, Skipped @skipped"
                .tlParams({
                  'success': success,
                  'failed': failed,
                  'skipped': skipped,
                }),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final galleryColumns = _galleryColumns;
    final modern = context.modernTheme != null;
    final title = multiSelectMode
        ? selectedComics.length.toString()
        : 'Reading Records'.tl;
    final showBack = !widget.isRoot && context.canPop();
    final toolbarHeight = selectionBarHeight(context);

    SliverAppbar buildHeader(int slots, {bool belowTitle = false}) {
      final actions = <Widget>[];
      final overflow = <MenuEntry>[];
      void addAction(
        int requiredSlots,
        IconData icon,
        String label,
        VoidCallback? onPressed,
      ) {
        if (slots >= requiredSlots) {
          actions.add(
            IconButton(icon: Icon(icon), tooltip: label, onPressed: onPressed),
          );
        } else if (onPressed != null) {
          overflow.add(
            MenuEntry(
              icon: icon,
              text: label,
              onClick: () {
                if (mounted) onPressed();
              },
            ),
          );
        }
      }

      if (multiSelectMode) {
        addAction(4, Icons.select_all, "Select All".tl, selectAll);
        addAction(5, Icons.deselect, "Deselect".tl, deSelect);
        addAction(5, Icons.flip, "Invert Selection".tl, invertSelection);
        addAction(
          2,
          Icons.playlist_add,
          'Add to local favorites'.tl,
          selectedComics.isEmpty ? null : _addSelectedToFavorites,
        );
        addAction(
          3,
          Icons.delete_outline,
          "Delete".tl,
          selectedComics.isEmpty
              ? null
              : () => _confirmRemoveHistories(
                  selectedComics.keys,
                  exitMultiSelect: true,
                ),
        );
        if (overflow.isNotEmpty) actions.add(MenuButton(entries: overflow));
      } else {
        void showDisplay(BuildContext anchor) => showComicDisplayMenu(
          anchor,
          modeKey: 'historyDisplayMode',
          columnsKey: 'historyGalleryColumns',
        );
        final displayIcon = galleryColumns == null
            ? Icons.view_list
            : Icons.grid_view;
        if (slots >= 2) {
          actions.add(
            Builder(
              builder: (context) => Button.icon(
                icon: Icon(displayIcon),
                tooltip: 'History display mode'.tl,
                onPressed: () => showDisplay(context),
              ),
            ),
          );
        }
        addAction(
          4,
          Icons.query_stats,
          'Reading statistics'.tl,
          () => context.to(() => const ReadingStatsPage()),
        );
        addAction(
          5,
          Icons.refresh,
          'Refresh All Histories'.tl,
          _refreshAllHistories,
        );
        addAction(
          3,
          Icons.checklist,
          "Multi-Select".tl,
          () => setState(() => multiSelectMode = true),
        );
        actions.add(
          Flyout(
            controller: controller,
            flyoutBuilder: (context) {
              final keepLocalFavorites = 'Clear Except Local Favorites'.tl;
              return FlyoutContent(
                title: 'Clear History'.tl,
                content: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Clear reading history? Reading statistics will be kept.'
                          .tl,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '@action keeps reading progress only for works in local favorite folders and clears progress for works saved only in network favorites.'
                          .tlParams({'action': keepLocalFavorites}),
                    ),
                  ],
                ),
                actions: [
                  Button.outlined(
                    onPressed: () {
                      HistoryManager().clearUnfavoritedHistory();
                      context.pop();
                    },
                    child: Text(keepLocalFavorites),
                  ),
                  const SizedBox(width: 4),
                  Button.filled(
                    color: context.colorScheme.error,
                    onPressed: () {
                      HistoryManager().clearHistory();
                      context.pop();
                    },
                    child: Text('Clear'.tl),
                  ),
                ],
              );
            },
            child: overflow.isEmpty
                ? IconButton(
                    tooltip: 'Clear History'.tl,
                    icon: const Icon(Icons.clear_all),
                    onPressed: controller.show,
                  )
                : Builder(
                    builder: (anchor) => MenuButton(
                      entries: [
                        if (slots < 2)
                          MenuEntry(
                            icon: displayIcon,
                            text: 'History display mode'.tl,
                            onClick: () {
                              if (anchor.mounted) showDisplay(anchor);
                            },
                          ),
                        ...overflow,
                        MenuEntry(
                          icon: Icons.clear_all,
                          text: 'Clear History'.tl,
                          onClick: () {
                            if (anchor.mounted) Flyout.of(anchor).show();
                          },
                        ),
                      ],
                    ),
                  ),
          ),
        );
      }
      return SliverAppbar(
        toolbarHeight: toolbarHeight,
        actionsBelowTitle: belowTitle,
        leading: multiSelectMode
            ? Tooltip(
                message: "Cancel".tl,
                child: IconButton(
                  onPressed: () {
                    setState(() {
                      multiSelectMode = false;
                      selectedComics.clear();
                    });
                  },
                  icon: const Icon(Icons.close),
                ),
              )
            : showBack
            ? Tooltip(
                message: "Back".tl,
                child: IconButton(
                  onPressed: () => context.pop(),
                  icon: const Icon(Icons.arrow_back),
                ),
              )
            : const SizedBox.shrink(),
        title: selectionBarTitle(
          context,
          Text(title),
          selecting: multiSelectMode,
        ),
        actions: selectionBarActions(
          context,
          actions,
          selecting: multiSelectMode,
        ),
      );
    }

    final canPopScope = widget.isActive ? !multiSelectMode : true;
    final covered = NavigationInsets.of(context);
    return PopScope(
      canPop: canPopScope,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop || !widget.isActive) return;
        if (multiSelectMode) {
          setState(() {
            multiSelectMode = false;
            selectedComics.clear();
          });
        }
      },
      child: Scaffold(
        body: NavigationInsets(
          insets: EdgeInsets.only(bottom: covered.bottom),
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(
              padding: context.padding.copyWith(
                top: context.padding.top + covered.top,
              ),
            ),
            child: SmoothCustomScrollView(
              slivers: [
                if (modern)
                  SliverAppbar.adaptive(
                    context,
                    title: title,
                    hasLeading: multiSelectMode || showBack,
                    builder: buildHeader,
                  )
                else
                  SliverLayoutBuilder(
                    builder: (context, constraints) => buildHeader(
                      5,
                      belowTitle:
                          constraints.crossAxisExtent <
                          320 + MediaQuery.textScalerOf(context).scale(160),
                    ),
                  ),
                if (comics.length > visibleComics.length)
                  SliverToBoxAdapter(
                    child: KeywordHiddenNotice(
                      count: comics.length - visibleComics.length,
                      comics: () => comics,
                    ),
                  ),
                if (comics.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(child: Text('No reading records'.tl)),
                  )
                else
                  SliverLayoutBuilder(
                    builder: (context, constraints) {
                      final minWidth =
                          56 + MediaQuery.textScalerOf(context).scale(18);
                      // 列数只在本次布局中收窄，放宽窗口时恢复已保存的选择。
                      final columns =
                          galleryColumns == null || galleryColumns == 0
                          ? galleryColumns
                          : (constraints.crossAxisExtent ~/ minWidth).clamp(
                              1,
                              galleryColumns,
                            );
                      return SliverGridComics(
                        comics: visibleComics,
                        galleryColumns: columns,
                        galleryProgressBuilder: galleryColumns == null
                            ? null
                            : (comic) => (comic as History).progressDescription(
                                showTotals:
                                    appdata
                                        .settings['showDetailedReadingProgress'] ==
                                    true,
                                compact: true,
                              ),
                        selections: selectedComics,
                        onLongPressed: null,
                        onTap: (c, heroID) {
                          final group = c as History;
                          if (!multiSelectMode) {
                            openComicFromEntry(context, group, heroID: heroID);
                            return;
                          }
                          setState(() {
                            if (selectedComics.containsKey(group)) {
                              selectedComics.remove(group);
                            } else {
                              selectedComics[group] = true;
                            }
                            if (selectedComics.isEmpty) {
                              multiSelectMode = false;
                            }
                          });
                        },
                        badgeBuilder: (c) {
                          return c.sourceKey == 'local'
                              ? 'Local'.tl
                              : ComicSource.find(c.sourceKey)?.name ??
                                    c.sourceKey;
                        },
                        menuBuilder: (c) {
                          final group = c as History;
                          return [
                            MenuEntry(
                              icon: Icons.play_arrow,
                              text: 'Continue'.tl,
                              onClick: () =>
                                  openComic(context, group, read: true),
                            ),
                            MenuEntry(
                              icon: Icons.refresh,
                              text: 'Refresh Info'.tl,
                              onClick: () => _refreshHistory(group),
                            ),
                            MenuEntry(
                              icon: Icons.remove,
                              text: 'Remove'.tl,
                              color: context.colorScheme.error,
                              onClick: () => _confirmRemoveHistories([group]),
                            ),
                          ];
                        },
                      );
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String getDescription(History h) => h.progressDescription(
    showTotals: appdata.settings['showDetailedReadingProgress'] == true,
  );
}
