import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SliverConstraints;
import 'package:flutter/services.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/flyout.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/components/selection_bar.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorite_actions.dart';
import 'package:venera_plus/features/favorites/favorite_folder_title.dart';
import 'package:venera_plus/features/favorites/favorites_display.dart';
import 'package:venera_plus/features/favorites/favorites_constants.dart';
import 'package:venera_plus/features/favorites/favorites_manager.dart';
import 'package:venera_plus/features/favorites/reorder_comics_page.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/routing/comic_navigation.dart';
import 'package:venera_plus/features/follow_updates/follow_updates.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/opencc.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

/// If the number of comics in a folder exceeds this limit, it will be
/// fetched asynchronously.
const _asyncDataFetchLimit = 500;

typedef _ComicKey = (ComicType, String);

_ComicKey _keyOf(FavoriteItem comic) => (comic.type, comic.id);

class LocalFavoritesPage extends StatefulWidget {
  const LocalFavoritesPage({
    required this.folder,
    required this.showFolders,
    required this.onFolderSelected,
    required this.updateFolderList,
    this.isActive = true,
    super.key,
  });

  final String folder;
  final VoidCallback showFolders;
  final void Function(bool isNetwork, String? folder) onFolderSelected;
  final VoidCallback updateFolderList;
  final bool isActive;
  @override
  State<LocalFavoritesPage> createState() => _LocalFavoritesPageState();
}

class _LocalFavoritesPageState extends State<LocalFavoritesPage> {
  late List<FavoriteItem> comics;
  bool _historyDirty = false;
  ModalRoute<dynamic>? _route;
  bool _tickerModeEnabled = true;

  bool get _isVisible =>
      widget.isActive && _tickerModeEnabled && (_route?.isCurrent ?? true);

  String? networkSource;
  String? networkFolder;

  Map<FavoriteItem, bool> selectedComics = {};

  final _searchController = TextEditingController();

  String keyword = "";
  bool searchHasUpper = false;

  bool searchMode = false;

  void _clearSearchState() {
    _gridStart = null;
    searchMode = false;
    keyword = "";
    searchHasUpper = false;
    _searchController.clear();
  }

  void _closeSearch() {
    setState(() {
      _clearSearchState();
      _refreshComics();
    });
  }

  void _onSearchChanged(String value) {
    keyword = value;
    searchHasUpper = keyword.contains(RegExp(r'[A-Z]'));
    updateSearchResult();
  }

  bool multiSelectMode = false;

  FavoriteItem? lastSelectedComic;

  bool get isAllFolder => widget.folder == localAllFolderLabel;

  late final manager = LocalFavoritesManager();

  bool isLoading = false;
  String? loadError;
  String? _readFilterError;
  int _loadGeneration = 0;
  int _folderGeneration = 0;
  String? _folderId;
  late int _folderManagerGeneration;
  bool _comicsDirty = false;
  int _readFilteredCount = 0;
  bool _showReadNotice = false;
  ({double extent, bool reading, bool keywords})? _gridStart;

  late String readFilterSelect;
  Map<String, HistoryPageProgress>? _readingProgressByKey;
  int _readFilterGeneration = 0;
  bool _isFilteringReadStatus = false;

  var searchResults = <FavoriteItem>[];
  var _readFilteredComics = <FavoriteItem>[];
  var displayedComics = <FavoriteItem>[];
  List<KeywordRule> _blockedRules = [];
  String? _comicDisplayMode;

  bool get _busy => isLoading || _isFilteringReadStatus;
  String? get _error => loadError ?? _readFilterError;

  bool get _canReadObservedFolder {
    if (!mounted ||
        !identical(manager, LocalFavoritesManager.cache) ||
        !manager.isCurrentGeneration(manager.generation)) {
      return false;
    }
    return isAllFolder ||
        (_folderId != null && manager.getFolderId(widget.folder) == _folderId);
  }

  // A notification can precede publication of the new grid, especially
  // while a dialog covers this route. Check the source at commit time.
  bool _stillInFolder(FavoriteItem comic) => isAllFolder
      ? manager.isExist(comic.id, comic.type)
      : manager.comicExists(widget.folder, comic.id, comic.type);

  // Folder generations change on navigation or replacement, never on a
  // same-folder refresh. Resolve menu targets against the latest publication.
  List<FavoriteItem> _resolveTargets(
    int folderGeneration,
    Set<_ComicKey> requested, {
    bool selectedOnly = false,
    bool checkMembership = false,
  }) {
    if (folderGeneration != _folderGeneration || !_canReadObservedFolder) {
      return const [];
    }
    final visible = {
      for (final comic in displayedComics)
        if (requested.contains(_keyOf(comic)) &&
            (!selectedOnly || selectedComics.containsKey(comic)))
          _keyOf(comic),
    };
    return [
      for (final comic in comics)
        if (visible.contains(_keyOf(comic)) &&
            (!checkMembership || _stillInFolder(comic)))
          comic,
    ];
  }

  bool get _filtersHistory =>
      readFilterSelect == 'UnCompleted' || readFilterSelect == 'Completed';

  void _invalidateReadingProgress() {
    _readingProgressByKey = null;
    _readFilterGeneration++;
    _isFilteringReadStatus = false;
    _readFilterError = null;
  }

  void _updateDisplayedComics(KeywordFilter filter) {
    _blockedRules = filter.rules;
    // Favorite descriptions include different metadata in detailed mode.
    _comicDisplayMode = appdata.settings['comicDisplayMode'];
    displayedComics = _readFilteredComics
        .where((comic) => matchComicKeyword(comic, filter: filter) == null)
        .toList();
    _retainDisplayedSelection();
  }

  void _refreshKeywordFilter() {
    final filter = comicKeywordFilter();
    if (!listEquals(_blockedRules, filter.rules) ||
        _comicDisplayMode != appdata.settings['comicDisplayMode']) {
      _updateDisplayedComics(filter);
    }
  }

  void _publishReadFilter(List<FavoriteItem> candidates) {
    _readFilteredComics = _filtersHistory && candidates.isNotEmpty
        ? _filterByProgress(candidates, _readingProgressByKey!)
        : candidates;
    _readFilteredCount = candidates.length - _readFilteredComics.length;
    _showReadNotice = _filtersHistory;
    _updateDisplayedComics(comicKeywordFilter());
  }

  void _refreshReadFilter() {
    if (isLoading || _comicsDirty) return;
    _historyDirty = false;
    _readFilterError = null;
    final candidates = searchMode ? searchResults : comics;
    if (!_filtersHistory || comics.isEmpty || _readingProgressByKey != null) {
      _isFilteringReadStatus = false;
      _readFilterGeneration++;
      _publishReadFilter(candidates);
      return;
    }
    if (_isFilteringReadStatus) return;

    final targets = [
      for (final comic in comics) (id: comic.id, type: comic.type),
    ];
    final syncProgress = HistoryManager().tryFindReadingProgressBatchSync(
      targets,
    );
    if (syncProgress != null) {
      _readingProgressByKey = syncProgress;
      _isFilteringReadStatus = false;
      _publishReadFilter(candidates);
      return;
    }
    unawaited(_startAsyncReadFilter(targets));
  }

  Future<void> _startAsyncReadFilter(
    List<({String id, ComicType type})> targets,
  ) async {
    final requestId = ++_readFilterGeneration;
    final loadGeneration = _loadGeneration;
    final targetFolder = widget.folder;
    final targetComics = comics;
    final managerGen = manager.generation;
    _isFilteringReadStatus = true;
    // Keep the last published grid, counts and selection together until ready.
    Map<String, HistoryPageProgress>? progress;
    try {
      progress = await HistoryManager().findReadingProgressBatchAsync(targets);
    } catch (error, stackTrace) {
      Log.error("LocalFavoritesPage._refreshReadFilter", error, stackTrace);
    }
    if (!mounted ||
        requestId != _readFilterGeneration ||
        loadGeneration != _loadGeneration ||
        widget.folder != targetFolder ||
        !identical(comics, targetComics) ||
        !_filtersHistory) {
      return;
    }
    if (!manager.isCurrentGeneration(managerGen)) {
      updateComics();
      return;
    }
    setState(() {
      _isFilteringReadStatus = false;
      if (progress == null) {
        _readFilterError = "Failed to load reading status".tl;
        return;
      }
      _readingProgressByKey = progress;
      _publishReadFilter(searchMode ? searchResults : comics);
    });
  }

  void _refreshComics() {
    searchResults = !searchMode || keyword.trim().isEmpty
        ? comics
        : comics
              .where(
                (comic) =>
                    matchKeyword(keyword, comic) ||
                    matchKeywordT(keyword, comic) ||
                    matchKeywordS(keyword, comic),
              )
              .toList();
    _refreshReadFilter();
  }

  void _retainDisplayedSelection() {
    final visible = displayedComics;
    selectedComics = {
      for (final comic in visible)
        if (selectedComics.containsKey(comic)) comic: true,
    };
    if (selectedComics.isEmpty) multiSelectMode = false;
    if (lastSelectedComic != null) {
      final index = visible.indexOf(lastSelectedComic!);
      lastSelectedComic = index < 0 ? null : visible[index];
    }
  }

  void updateSearchResult() {
    setState(_refreshComics);
  }

  void _onSettingsChanged() {
    if (!mounted) return;
    setState(_refreshKeywordFilter);
  }

  void _onHistoryChanged() {
    if (!mounted) return;
    _invalidateReadingProgress();
    if (!_filtersHistory) return;
    _historyDirty = true;
    if (_isVisible) setState(_refreshReadFilter);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    _tickerModeEnabled = TickerMode.valuesOf(context).enabled;
    _resumeVisibleRefresh();
  }

  void _resumeVisibleRefresh() {
    if (!_isVisible) return;
    if (_comicsDirty && !isLoading) {
      unawaited(loadComics());
    } else if (_historyDirty) {
      _refreshReadFilter();
    }
    _refreshKeywordFilter();
  }

  void updateComics() {
    if (!mounted) return;
    if (!isAllFolder && _folderManagerGeneration != manager.generation) {
      _folderManagerGeneration = manager.generation;
      if (manager.getFolderId(widget.folder) != _folderId) {
        _enterFolder();
        return;
      }
    }
    if (isLoading || !_isVisible) {
      _comicsDirty = true;
      _invalidateReadingProgress();
      return;
    }
    unawaited(loadComics());
  }

  FutureOr<List<FavoriteItem>> _fetchComics(String folder) {
    if (folder == localAllFolderLabel) {
      return manager.totalComics < _asyncDataFetchLimit
          ? manager.getAllComics()
          : manager.getAllComicsAsync();
    }
    if (!manager.existsFolder(folder)) return [];
    return manager.folderComics(folder) < _asyncDataFetchLimit
        ? manager.getFolderComics(folder)
        : manager.getFolderComicsAsync(folder);
  }

  Future<void> loadComics() async {
    if (!mounted) return;
    final generation = ++_loadGeneration;
    final targetFolder = widget.folder;
    final managerGen = manager.generation;
    _comicsDirty = false;
    _invalidateReadingProgress();
    loadError = null;
    List<FavoriteItem>? result;
    try {
      final snapshot = _fetchComics(targetFolder);
      if (snapshot is Future<List<FavoriteItem>>) {
        setState(() => isLoading = true);
        result = await snapshot;
        if (mounted &&
            generation == _loadGeneration &&
            targetFolder != localAllFolderLabel &&
            manager.isCurrentGeneration(managerGen) &&
            !manager.existsFolder(targetFolder)) {
          result = [];
        }
      } else {
        result = snapshot;
      }
    } catch (error, stackTrace) {
      result = null;
      Log.error("LocalFavoritesPage.loadComics", error, stackTrace);
    }

    if (!mounted ||
        generation != _loadGeneration ||
        widget.folder != targetFolder) {
      return;
    }
    isLoading = false;
    // A burst invalidates both successes and errors. Only the owning request
    // can consume the dirty flag, even after a fast A -> B -> A transition.
    if (_comicsDirty || !manager.isCurrentGeneration(managerGen)) {
      _comicsDirty = true;
      if (_isVisible && manager.isCurrentGeneration(manager.generation)) {
        updateComics();
      } else {
        setState(() {});
      }
      return;
    }
    setState(() {
      if (result == null) {
        loadError = "Failed to load comics".tl;
        return;
      }
      comics = result;
      _refreshComics();
    });
  }

  void _retry() {
    if (loadError != null) {
      unawaited(loadComics());
    } else {
      setState(_refreshReadFilter);
    }
  }

  List<FavoriteItem> _filterByProgress(
    List<FavoriteItem> currentComics,
    Map<String, HistoryPageProgress> progressByKey,
  ) {
    if (!_filtersHistory) return currentComics;
    return currentComics.where((comic) {
      final completed = HistoryManager.isCompletedProgress(
        progressByKey[HistoryManager.historyKey(comic.id, comic.type)],
      );
      return readFilterSelect == 'Completed' ? completed : !completed;
    }).toList();
  }

  bool matchKeyword(String keyword, FavoriteItem comic) {
    var list = keyword.split(" ");
    for (var k in list) {
      if (k.isEmpty) continue;
      if (checkKeyWordMatch(k, comic.title, false)) {
        continue;
      } else if (comic.subtitle != null &&
          checkKeyWordMatch(k, comic.subtitle!, false)) {
        continue;
      } else if (comic.tags.any((tag) {
        if (checkKeyWordMatch(k, tag, true)) {
          return true;
        } else if (tag.contains(':') &&
            checkKeyWordMatch(k, tag.split(':')[1], true)) {
          return true;
        } else if (App.locale.languageCode != 'en' &&
            checkKeyWordMatch(k, tag.translateTagsToCN, true)) {
          return true;
        }
        return false;
      })) {
        continue;
      } else if (checkKeyWordMatch(k, comic.author, true)) {
        continue;
      }
      return false;
    }
    return true;
  }

  bool checkKeyWordMatch(String keyword, String compare, bool needEqual) {
    String temp = compare;
    // 没有大写的话, 就转成小写比较, 避免搜索需要注意大小写
    if (!searchHasUpper) {
      temp = temp.toLowerCase();
    }
    if (needEqual) {
      return keyword == temp;
    }
    return temp.contains(keyword);
  }

  // Convert keyword to traditional Chinese to match comics
  bool matchKeywordT(String keyword, FavoriteItem comic) {
    if (!OpenCC.hasChineseSimplified(keyword)) {
      return false;
    }
    keyword = OpenCC.simplifiedToTraditional(keyword);
    return matchKeyword(keyword, comic);
  }

  // Convert keyword to simplified Chinese to match comics
  bool matchKeywordS(String keyword, FavoriteItem comic) {
    if (!OpenCC.hasChineseTraditional(keyword)) {
      return false;
    }
    keyword = OpenCC.traditionalToSimplified(keyword);
    return matchKeyword(keyword, comic);
  }

  @override
  void initState() {
    readFilterSelect =
        appdata.implicitData["local_favorites_read_filter"] ??
        readFilterList[0];
    _enterFolder();
    manager.addListener(updateComics);
    appdata.settings.addListener(_onSettingsChanged);
    HistoryManager().addListener(_onHistoryChanged);
    super.initState();
  }

  void _enterFolder() {
    _folderGeneration++;
    _folderManagerGeneration = manager.generation;
    _folderId = isAllFolder ? null : manager.getFolderId(widget.folder);
    comics = [];
    searchResults = [];
    _readFilteredComics = [];
    displayedComics = [];
    _readFilteredCount = 0;
    _showReadNotice = false;
    selectedComics = {};
    multiSelectMode = false;
    lastSelectedComic = null;
    _clearSearchState();
    _historyDirty = false;
    final linked = isAllFolder
        ? (null, null)
        : manager.findLinked(widget.folder);
    networkSource = linked.$1;
    networkFolder = linked.$2;
    unawaited(loadComics());
  }

  @override
  void didUpdateWidget(covariant LocalFavoritesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.folder != widget.folder) {
      _enterFolder();
    } else {
      _resumeVisibleRefresh();
    }
  }

  @override
  void dispose() {
    _readFilterGeneration++;
    manager.removeListener(updateComics);
    appdata.settings.removeListener(_onSettingsChanged);
    HistoryManager().removeListener(_onHistoryChanged);
    _searchController.dispose();
    scrollController.dispose();
    super.dispose();
  }

  Future<void> _onRefresh() async {
    UpdateProgress? lastProgress;
    String? lastError;
    final targetFolder = widget.folder;
    final folderGeneration = _folderGeneration;
    try {
      if (!isAllFolder && !LocalFavoritesManager().existsFolder(targetFolder)) {
        if (mounted) {
          context.showMessage(message: "Favorite folder no longer exists".tl);
        }
        return;
      }
      await for (var progress in updateFolder(targetFolder, true)) {
        lastProgress = progress;
        if (progress.errorMessage != null) {
          lastError = progress.errorMessage;
        }
      }
      if (mounted && _folderGeneration == folderGeneration) {
        if (lastProgress != null) {
          final summary = buildRefreshSummary(
            total: lastProgress.total,
            updated: lastProgress.updated,
            unchanged: lastProgress.unchanged,
            baseline: lastProgress.baseline,
            unknown: lastProgress.unknown,
            errors: lastProgress.errors,
            newChapters: lastProgress.newChapters,
            firstError: lastError,
          );
          context.showMessage(message: summary);
        }
      }
    } catch (e, s) {
      Log.error("LocalFavoritesPage._onRefresh", e, s);
      if (mounted && _folderGeneration == folderGeneration) {
        final errorText = e is StateError ? e.message : e.toString();
        context.showMessage(
          message: "Failed to check for updates: @e".tlParams({'e': errorText}),
        );
      }
    } finally {
      if (mounted && _folderGeneration == folderGeneration) {
        await loadComics();
      }
    }
  }

  void selectAll() {
    setState(() {
      selectedComics = {for (final group in displayedComics) group: true};
      multiSelectMode = selectedComics.isNotEmpty;
    });
  }

  void invertSelection() {
    setState(() {
      selectedComics = {
        for (final group in displayedComics)
          if (!selectedComics.containsKey(group)) group: true,
      };
      multiSelectMode = selectedComics.isNotEmpty;
    });
  }

  void _toggleSelection(FavoriteItem group) {
    setState(() {
      if (selectedComics.containsKey(group)) {
        selectedComics.remove(group);
      } else {
        selectedComics[group] = true;
      }
      multiSelectMode = selectedComics.isNotEmpty;
      lastSelectedComic = group;
    });
  }

  void _selectRange(FavoriteItem group) {
    setState(() {
      final visible = displayedComics;
      final start = visible.indexWhere((entry) => entry == lastSelectedComic);
      final end = visible.indexOf(group);
      if (end < 0) return;
      if (!multiSelectMode || start < 0) {
        selectedComics[group] = true;
      } else {
        final from = start < end ? start : end;
        final to = start < end ? end : start;
        for (var index = from; index <= to; index++) {
          if (index == start) continue;
          final entry = visible[index];
          if (selectedComics.containsKey(entry)) {
            selectedComics.remove(entry);
          } else {
            selectedComics[entry] = true;
          }
        }
      }
      lastSelectedComic = group;
      multiSelectMode = selectedComics.isNotEmpty;
    });
  }

  Future<void> _downloadComics(
    List<FavoriteItem> groups, {
    bool selectedOnly = false,
  }) async {
    final folderGeneration = _folderGeneration;
    final manager = LocalManager();
    bool canDownload(FavoriteItem comic) =>
        !manager.isDownloading(comic.id, comic.type) &&
        !manager.isDownloaded(comic.id, comic.type);

    final targets = [
      for (final comic in groups)
        if (comic.type.comicSource case final source? when canDownload(comic))
          (comic, source),
    ];
    final requested = {for (final (comic, _) in targets) _keyOf(comic)};
    final cloudCount = targets
        .where((target) => isCloudDownloadSource(target.$2))
        .length;
    var asImages = false;
    if (cloudCount > 0) {
      final selectedFormat = await showDialog<bool>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, setState) => ContentDialog(
            title: "Download".tl,
            content: DownloadAsImagesTile(
              hasWebsiteSources: cloudCount != targets.length,
              value: asImages,
              onChanged: (checked) => setState(() => asImages = checked),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text("Cancel".tl),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, asImages),
                child: Text("Download".tl),
              ),
            ],
          ),
        ),
      );
      if (selectedFormat == null) return;
      asImages = selectedFormat;
    }

    final current = _resolveTargets(
      folderGeneration,
      requested,
      selectedOnly: selectedOnly,
      checkMembership: true,
    );
    int count = 0;
    for (final comic in current) {
      final source = comic.type.comicSource;
      if (source == null || !canDownload(comic)) continue;
      manager.addTask(
        createComicDownloadTask(
          source: source,
          comicId: comic.id,
          comicTitle: comic.title,
          asImages: asImages,
        ),
      );
      count++;
    }
    if (mounted && count > 0) {
      context.showMessage(
        message: "Added @c comics to download queue.".tlParams({"c": count}),
      );
    }
  }

  void _openComic(FavoriteItem group, {required bool read, int? heroID}) {
    unawaited(
      openComic(
        App.mainNavigatorKey?.currentContext ?? context,
        group,
        read: read,
        heroID: heroID,
      ),
    );
  }

  final scrollController = ScrollController();

  // SliverGridComics anchors row changes during build. Measure the independent
  // change above the grid during layout, then add it to the corrected offset.
  Widget _measureGridStart(
    BuildContext context,
    SliverConstraints constraints,
  ) {
    final previous = _gridStart;
    final current = (
      extent: constraints.precedingScrollExtent,
      reading: _showReadNotice,
      keywords: _readFilteredComics.length > displayedComics.length,
    );
    _gridStart = current;
    if (previous != null &&
        previous.extent != current.extent &&
        (previous.reading != current.reading ||
            previous.keywords != current.keywords)) {
      final position = Scrollable.of(context).position;
      if (position.pixels > position.minScrollExtent) {
        final delta = current.extent - previous.extent;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!context.mounted ||
              _gridStart != current ||
              !position.hasContentDimensions) {
            return;
          }
          position.jumpTo(
            (position.pixels + delta).clamp(
              position.minScrollExtent,
              position.maxScrollExtent,
            ),
          );
        });
      }
    }
    return const SliverToBoxAdapter();
  }

  @override
  Widget build(BuildContext context) {
    final folderGeneration = _folderGeneration;
    final snapshot = displayedComics;
    final error = _error;
    // Menus may outlive the grid that opened them.
    final sourceFolder = widget.folder;
    final wasSearching = searchMode;
    bool sameFolder() =>
        folderGeneration == _folderGeneration &&
        _canReadObservedFolder &&
        widget.folder == sourceFolder;
    FavoriteItem? currentTile(_ComicKey key) {
      if (!sameFolder() || wasSearching != searchMode) return null;
      return displayedComics.where((comic) => _keyOf(comic) == key).firstOrNull;
    }

    // A popup route retains these callbacks while the page below it rebuilds.
    final selection = selectedComics.keys.map(_keyOf).toSet();
    VoidCallback whenSelected(void Function(List<FavoriteItem>) action) => () {
      if (!multiSelectMode || wasSearching != searchMode) return;
      final current = _resolveTargets(
        folderGeneration,
        selection,
        selectedOnly: true,
      );
      if (current.isNotEmpty) action(current);
    };
    final blockedCount = _readFilteredComics.length - displayedComics.length;
    final canRead = _canReadObservedFolder;
    final folders = isAllFolder || !canRead
        ? const <FavoriteFolder>[]
        : manager.folders;
    final currentFolder = folders
        .where((folder) => folder.name == widget.folder)
        .firstOrNull;
    final parentName = currentFolder?.parentName;
    final hasSubfolders =
        currentFolder != null &&
        folders.any((folder) => folder.parentId == currentFolder.id);
    final narrow = context.width <= favoritesTwoPanelChangeWidth;
    final title = isAllFolder ? 'All'.tl : widget.folder;

    final modern = context.modernTheme != null;
    final toolbarHeight = FavoriteFolderTitle.rowHeight(
      context,
      fontSize: 20,
      minimum: 52,
    );

    SliverAppbar buildHeader(int slots) {
      final sync = networkSource != null && !isAllFolder;
      final showDisplay = slots >= (currentFolder == null && !sync ? 3 : 4);
      final showSync = sync && slots >= 5;
      void filter() {
        showDialog(
          context: context,
          builder: (context) {
            return _LocalFavoritesFilterDialog(
              initReadFilterSelect: readFilterSelect,
              updateConfig: (readFilter) {
                if (!mounted || folderGeneration != _folderGeneration) {
                  return;
                }
                setState(() {
                  readFilterSelect = readFilter;
                  _refreshReadFilter();
                });
              },
            );
          },
        );
      }

      void search() {
        setState(() {
          _clearSearchState();
          searchMode = true;
          _refreshComics();
        });
      }

      Widget withSyncFlyout(Widget child) => Flyout(
        flyoutBuilder: (context) {
          final GlobalKey<_SelectUpdatePageNumState> selectUpdatePageNumKey =
              GlobalKey<_SelectUpdatePageNumState>();
          var updatePageWidget = _SelectUpdatePageNum(
            networkSource: networkSource!,
            networkFolder: networkFolder,
            key: selectUpdatePageNumKey,
          );
          return FlyoutContent(
            title: "Sync".tl,
            content: updatePageWidget,
            actions: [
              Button.filled(
                child: Text("Update".tl),
                onPressed: () {
                  context.pop();
                  if (!sameFolder()) return;
                  importNetworkFolder(
                    networkSource!,
                    selectUpdatePageNumKey.currentState!.updatePageNum,
                    widget.folder,
                    networkFolder!,
                  ).then((value) {
                    updateComics();
                  });
                },
              ),
            ],
          );
        },
        child: child,
      );

      final menu = Builder(
        builder: (anchor) => MenuButton(
          entries: [
            if (!showDisplay)
              MenuEntry(
                icon: Icons.grid_view,
                text: 'Favorite display mode'.tl,
                onClick: () {
                  if (anchor.mounted) showComicDisplayMenu(anchor);
                },
              ),
            if (slots < 3)
              MenuEntry(
                icon: Icons.sort_rounded,
                text: "Filter".tl,
                onClick: () {
                  if (sameFolder()) filter();
                },
              ),
            if (slots < 2)
              MenuEntry(
                icon: Icons.search,
                text: "Search".tl,
                onClick: () {
                  if (sameFolder()) search();
                },
              ),
            if (sync && !showSync)
              MenuEntry(
                icon: Icons.sync,
                text: "Sync".tl,
                onClick: () {
                  if (anchor.mounted && sameFolder() && networkSource != null) {
                    Flyout.of(anchor).show();
                  }
                },
              ),
            if (currentFolder != null) ...[
              MenuEntry(
                icon: Icons.edit_outlined,
                text: "Rename".tl,
                onClick: () {
                  if (!sameFolder()) return;
                  showInputDialog(
                    context: App.rootContext,
                    title: "Rename".tl,
                    hintText: "New Name".tl,
                    initialValue: currentFolder.name,
                    selectInitialValue: true,
                    onConfirm: (value) {
                      final originalName = currentFolder.name;
                      if (!sameFolder() ||
                          manager.getFolderNameById(currentFolder.id) !=
                              originalName) {
                        return 'This favorite folder has changed. Reopen it and try again.'
                            .tl;
                      }
                      if (value == originalName) return null;
                      final name = value.trim();
                      final error = validateFolderName(
                        name,
                        currentName: originalName,
                      );
                      if (error != null) return error;
                      if (name == originalName) return null;
                      manager.rename(originalName, name);
                      widget.updateFolderList();
                      widget.onFolderSelected(false, name);
                      return null;
                    },
                  );
                },
              ),
              if (currentFolder.parentId == null)
                MenuEntry(
                  icon: Icons.create_new_folder_outlined,
                  text: 'New subfolder'.tl,
                  onClick: () async {
                    if (!sameFolder()) return;
                    final folder = await newFolder(
                      parentFolderId: currentFolder.id,
                    );
                    if (sameFolder() && folder != null) {
                      widget.onFolderSelected(false, folder);
                    }
                  },
                ),
              if (!hasSubfolders &&
                  (currentFolder.parentId != null ||
                      folders.any(
                        (folder) =>
                            folder.parentId == null &&
                            folder.id != currentFolder.id,
                      )))
                MenuEntry(
                  icon: Icons.drive_file_move_outlined,
                  text: 'Move folder'.tl,
                  onClick: () {
                    if (sameFolder()) moveFavoriteFolder(currentFolder);
                  },
                ),
              if (hasSubfolders)
                MenuEntry(
                  icon: Icons.sort,
                  text: 'Sort subfolders'.tl,
                  onClick: () {
                    if (sameFolder()) {
                      sortFolders(parentFolderId: currentFolder.id);
                    }
                  },
                ),
              MenuEntry(
                icon: manager.readingFolder == widget.folder
                    ? Icons.home
                    : Icons.home_outlined,
                text:
                    (manager.readingFolder == widget.folder
                            ? "Remove from Home Page"
                            : "Show on Home Page")
                        .tl,
                onClick: () {
                  if (!sameFolder()) return;
                  unawaited(
                    manager.setReadingFolder(
                      manager.readingFolder == widget.folder
                          ? null
                          : widget.folder,
                    ),
                  );
                },
              ),
              MenuEntry(
                icon: Icons.reorder,
                text: "Reorder".tl,
                onClick: () {
                  if (!sameFolder()) return;
                  context.to(() => ReorderComicsPage(sourceFolder));
                },
              ),
              MenuEntry(
                icon: Icons.upload_file,
                text: "Export".tl,
                onClick: () {
                  if (!sameFolder()) return;
                  var json = LocalFavoritesManager().folderToJson(
                    widget.folder,
                  );
                  saveFile(
                    data: utf8.encode(json),
                    filename: "${widget.folder}.json",
                  );
                },
              ),
              MenuEntry(
                icon: Icons.update,
                text: "Update Comics Info".tl,
                onClick: () {
                  if (!sameFolder()) return;
                  updateComicsInfo(widget.folder).then((_) {
                    if (mounted) updateComics();
                  });
                },
              ),
              MenuEntry(
                icon: Icons.delete_outline,
                text: "Delete Folder".tl,
                color: context.colorScheme.error,
                onClick: () {
                  if (!sameFolder()) return;
                  if (hasSubfolders) {
                    context.showMessage(
                      message: 'Move or delete subfolders first'.tl,
                    );
                    return;
                  }
                  showConfirmDialog(
                    context: App.rootContext,
                    title: "Delete".tl,
                    content: "Delete folder '@f' ?".tlParams({
                      "f": widget.folder,
                    }),
                    btnColor: context.colorScheme.error,
                    onConfirm: () {
                      if (!sameFolder()) return;
                      final folders = manager.folders;
                      final folder = folders
                          .where((folder) => folder.id == currentFolder.id)
                          .firstOrNull;
                      if (!mounted || folder == null) return;
                      if (folders.any((child) => child.parentId == folder.id)) {
                        context.showMessage(
                          message: 'Move or delete subfolders first'.tl,
                        );
                        return;
                      }
                      widget.onFolderSelected(false, folder.parentName);
                      manager.deleteFolder(folder.name);
                      widget.updateFolderList();
                    },
                  );
                },
              ),
            ],
          ],
        ),
      );
      final actions = [
        if (showSync)
          Tooltip(
            message: "Sync".tl,
            child: withSyncFlyout(
              Builder(
                builder: (context) => IconButton(
                  icon: const Icon(Icons.sync),
                  onPressed: () => Flyout.of(context).show(),
                ),
              ),
            ),
          ),
        if (showDisplay) const FavoriteDisplayButton(),
        if (slots >= 3)
          Tooltip(
            message: "Filter".tl,
            child: IconButton(
              icon: const Icon(Icons.sort_rounded),
              color: readFilterSelect != readFilterList[0]
                  ? context.colorScheme.primary
                  : null,
              onPressed: filter,
            ),
          ),
        if (slots >= 2)
          Tooltip(
            message: "Search".tl,
            child: IconButton(
              icon: const Icon(Icons.search),
              onPressed: search,
            ),
          ),
        if (sync && !showSync)
          withSyncFlyout(menu)
        else if (currentFolder != null || !showDisplay)
          menu,
      ];
      return SliverAppbar(
        toolbarHeight: toolbarHeight,
        actionsBelowTitle: !modern && context.width <= 360,
        style: !modern && context.width < changePoint
            ? AppbarStyle.shadow
            : AppbarStyle.blur,
        leading: narrow
            ? IconButton(
                tooltip: (parentName == null ? 'Folders' : 'Back').tl,
                icon: Icon(parentName == null ? Icons.menu : Icons.arrow_back),
                color: context.colorScheme.primary,
                onPressed: parentName == null
                    ? widget.showFolders
                    : () => widget.onFolderSelected(false, parentName),
              )
            : const SizedBox.shrink(),
        title: selectionBarTitle(
          context,
          parentName != null && !narrow
              ? Row(
                  children: [
                    Flexible(
                      child: TextButton(
                        onPressed: () =>
                            widget.onFolderSelected(false, parentName),
                        child: FavoriteFolderTitle(parentName),
                      ),
                    ),
                    const Icon(Icons.chevron_right),
                    Flexible(child: FavoriteFolderTitle(title)),
                  ],
                )
              : GestureDetector(
                  onTap: narrow ? widget.showFolders : null,
                  child: Tooltip(
                    message: currentFolder?.path ?? title,
                    child: FavoriteFolderTitle(title),
                  ),
                ),
        ),
        actions: selectionBarActions(context, actions),
      );
    }

    Widget body = SmoothCustomScrollView(
      controller: scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        if (!searchMode && !multiSelectMode)
          if (modern)
            SliverAppbar.adaptive(
              context,
              title: title,
              hasLeading: narrow,
              builder: buildHeader,
            )
          else
            buildHeader(5)
        else if (multiSelectMode)
          SliverAppbar(
            toolbarHeight: modern ? toolbarHeight : 52,
            style: !modern && context.width < changePoint
                ? AppbarStyle.shadow
                : AppbarStyle.blur,
            leading: Tooltip(
              message: "Cancel".tl,
              child: IconButton(
                icon: const Icon(Icons.close),
                onPressed: _cancel,
              ),
            ),
            title: selectionBarTitle(
              context,
              Text("Selected @c comics".tlParams({"c": selectedComics.length})),
              selecting: true,
            ),
            actions: selectionBarActions(context, [
              if (canRead)
                MenuButton(
                  entries: [
                    if (!isAllFolder)
                      MenuEntry(
                        icon: Icons.drive_file_move,
                        text: "Move to folder".tl,
                        onClick: whenSelected(
                          (items) => favoriteOption('move', items),
                        ),
                      ),
                    if (!isAllFolder)
                      MenuEntry(
                        icon: Icons.copy,
                        text: "Copy to folder".tl,
                        onClick: whenSelected(
                          (items) => favoriteOption('add', items),
                        ),
                      ),
                    MenuEntry(
                      icon: Icons.select_all,
                      text: "Select All".tl,
                      onClick: whenSelected((_) => selectAll()),
                    ),
                    MenuEntry(
                      icon: Icons.deselect,
                      text: "Deselect".tl,
                      onClick: whenSelected((_) => _cancel()),
                    ),
                    MenuEntry(
                      icon: Icons.flip,
                      text: "Invert Selection".tl,
                      onClick: whenSelected((_) => invertSelection()),
                    ),
                    if (!isAllFolder)
                      MenuEntry(
                        icon: Icons.delete_outline,
                        text: "Delete Comic".tl,
                        color: context.colorScheme.error,
                        onClick: whenSelected((items) {
                          final requested = items.map(_keyOf).toSet();
                          showConfirmDialog(
                            context: context,
                            title: "Delete".tl,
                            content: "Delete @c comics?".tlParams({
                              "c": requested.length,
                            }),
                            btnColor: context.colorScheme.error,
                            onConfirm: () {
                              final targets = _resolveTargets(
                                folderGeneration,
                                requested,
                                selectedOnly: true,
                                checkMembership: true,
                              );
                              if (targets.isEmpty) return;
                              manager.batchDeleteComics(sourceFolder, targets);
                              _cancel();
                            },
                          );
                        }),
                      ),
                    MenuEntry(
                      icon: Icons.download,
                      text: "Download".tl,
                      onClick: whenSelected(
                        (items) => unawaited(
                          _downloadComics(items, selectedOnly: true),
                        ),
                      ),
                    ),
                    if (selection.length == 1) ...[
                      MenuEntry(
                        icon: Icons.copy,
                        text: "Copy Title".tl,
                        onClick: whenSelected((items) {
                          Clipboard.setData(
                            ClipboardData(text: items.single.title),
                          );
                          context.showMessage(message: "Copied".tl);
                        }),
                      ),
                      MenuEntry(
                        icon: Icons.chrome_reader_mode_outlined,
                        text: "Read".tl,
                        onClick: whenSelected(
                          (items) => _openComic(items.single, read: true),
                        ),
                      ),
                      MenuEntry(
                        icon: Icons.arrow_forward_ios,
                        text: "Jump to Detail".tl,
                        onClick: whenSelected(
                          (items) => _openComic(items.single, read: false),
                        ),
                      ),
                    ],
                  ],
                ),
            ], selecting: true),
          )
        else if (searchMode)
          SliverAppbar(
            style: !modern && context.width < changePoint
                ? AppbarStyle.shadow
                : AppbarStyle.blur,
            leading: Tooltip(
              message: "Cancel".tl,
              child: IconButton(
                icon: const Icon(Icons.close),
                onPressed: _closeSearch,
              ),
            ),
            title: TextField(
              controller: _searchController,
              autofocus: true,
              decoration: InputDecoration(
                hintText: "Search".tl,
                border: UnderlineInputBorder(),
              ),
              onChanged: _onSearchChanged,
            ).paddingBottom(8).paddingRight(8),
            actions: [
              if (_searchController.text.isNotEmpty)
                IconButton(
                  tooltip: 'Clear'.tl,
                  iconSize: 20,
                  icon: const Icon(Icons.clear),
                  onPressed: () {
                    _searchController.clear();
                    _onSearchChanged('');
                  },
                ),
            ],
          ),
        if (_busy && snapshot.isEmpty)
          SliverToBoxAdapter(
            child: SizedBox(
              height: 200,
              child: const Center(child: CircularProgressIndicator()),
            ),
          )
        else if (error != null && snapshot.isEmpty)
          SliverToBoxAdapter(
            child: SizedBox(
              height: 200,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.error_outline,
                      size: 48,
                      color: Theme.of(context).colorScheme.error,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      error,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Button.filled(onPressed: _retry, child: Text("Retry".tl)),
                  ],
                ),
              ),
            ),
          )
        else ...[
          // Reserve the same line even when a batch hides zero comics.
          if (_showReadNotice)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Text(
                  'Hidden by reading-status filter: @a comics'.tlParams({
                    'a': _readFilteredCount,
                  }),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          if (blockedCount > 0)
            SliverToBoxAdapter(
              child: KeywordHiddenNotice(
                count: blockedCount,
                comics: () => _readFilteredComics,
              ),
            ),
          if (canRead) SliverLayoutBuilder(builder: _measureGridStart),
          if (canRead)
            SliverGridComics(
              key: ValueKey((folderGeneration, wasSearching)),
              preserveScrollPosition: true,
              comics: snapshot,
              selections: selectedComics,
              useFavoriteDisplaySettings: true,
              hideFavoriteBadge: true,
              menuBuilder: (c) {
                final group = c as FavoriteItem;
                final key = _keyOf(group);
                VoidCallback whenCurrent(void Function(FavoriteItem) action) =>
                    () {
                      if (wasSearching != searchMode) return;
                      final current = _resolveTargets(folderGeneration, {key});
                      if (current.isNotEmpty) action(current.first);
                    };
                final readOnTap =
                    appdata.settings['directOpenComic'] == true ||
                    (group.type != ComicType.local &&
                        appdata.settings['onClickFavorite'] != 'viewDetail');
                return [
                  if (!isAllFolder)
                    MenuEntry(
                      icon: Icons.delete,
                      text: "Delete".tl,
                      onClick: whenCurrent((group) {
                        if (_stillInFolder(group)) {
                          manager.batchDeleteComics(sourceFolder, [group]);
                        }
                      }),
                    ),
                  MenuEntry(
                    icon: Icons.check,
                    text: "Select".tl,
                    onClick: whenCurrent(_toggleSelection),
                  ),
                  MenuEntry(
                    icon: Icons.download,
                    text: "Download".tl,
                    onClick: whenCurrent(
                      (group) => unawaited(_downloadComics([group])),
                    ),
                  ),
                  MenuEntry(
                    icon: readOnTap
                        ? Icons.info_outline
                        : Icons.menu_book_outlined,
                    text: (readOnTap ? 'View Detail' : 'Read').tl,
                    onClick: whenCurrent(
                      (group) => _openComic(group, read: !readOnTap),
                    ),
                  ),
                  if (manager.hasNewUpdate(group.id, group.type))
                    MenuEntry(
                      icon: Icons.done_all,
                      text: 'Mark as read'.tl,
                      onClick: whenCurrent((group) {
                        if (_stillInFolder(group)) {
                          manager.markAsRead(group.id, group.type);
                        }
                      }),
                    ),
                ];
              },
              onTap: (c, heroID) {
                final group = currentTile(_keyOf(c as FavoriteItem));
                if (group == null) return;
                if (multiSelectMode) {
                  _toggleSelection(group);
                } else {
                  openComicFromEntry(
                    App.mainNavigatorKey?.currentContext ?? context,
                    group,
                    read:
                        group.type != ComicType.local &&
                        appdata.settings['onClickFavorite'] != 'viewDetail',
                    heroID: heroID,
                  );
                }
              },
              onLongPressed:
                  !multiSelectMode &&
                      appdata.settings['directOpenComic'] == true
                  ? null
                  : (c, heroID) {
                      final group = currentTile(_keyOf(c as FavoriteItem));
                      if (group != null) _selectRange(group);
                    },
            ),
        ],
      ],
    );
    body = AppRefreshIndicator(
      onRefresh: _onRefresh,
      child: AppScrollBar(
        topPadding: 48,
        controller: scrollController,
        child: ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: body,
        ),
      ),
    );
    // Keep the scrollable at the same element depth through every transition.
    body = Stack(
      fit: StackFit.expand,
      children: [
        body,
        if (snapshot.isNotEmpty && _busy)
          Positioned(
            top: NavigationInsets.overlayTopOf(context),
            left: 0,
            right: 0,
            child: const LinearProgressIndicator(),
          )
        else if (snapshot.isNotEmpty && error != null)
          Positioned(
            left: 0,
            right: 0,
            bottom: NavigationInsets.of(context).bottom,
            child: Material(
              color: context.colorScheme.errorContainer,
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          error,
                          style: TextStyle(
                            color: context.colorScheme.onErrorContainer,
                          ),
                        ),
                      ),
                      TextButton(onPressed: _retry, child: Text('Retry'.tl)),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
    final canPopScope =
        !widget.isActive ||
        (!multiSelectMode && !searchMode && parentName == null);
    return PopScope(
      canPop: canPopScope,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop || !widget.isActive) return;
        if (multiSelectMode) {
          _cancel();
        } else if (searchMode) {
          _closeSearch();
        } else if (parentName != null) {
          widget.onFolderSelected(false, parentName);
        }
      },
      child: body,
    );
  }

  void favoriteOption(String option, List<FavoriteItem> items) {
    final folderGeneration = _folderGeneration;
    final sourceFolder = widget.folder;
    final requested = items.map(_keyOf).toSet();
    final destinations = <String, String>{};
    var query = '';

    showPopUpWidget(
      App.rootContext,
      StatefulBuilder(
        builder: (context, setState) {
          if (folderGeneration != _folderGeneration ||
              !_canReadObservedFolder) {
            return const SizedBox.shrink();
          }
          final targetFolders = manager.folders
              .where(
                (folder) =>
                    folder.name != sourceFolder && folder.matchesPath(query),
              )
              .toList();
          return PopUpWidgetScaffold(
            title: sourceFolder,
            body: Padding(
              padding: EdgeInsets.only(bottom: context.padding.bottom + 16),
              child: Container(
                constraints: const BoxConstraints(
                  maxHeight: 700,
                  maxWidth: 500,
                ),
                child: Column(
                  children: [
                    FavoriteFolderSearchField(
                      onChanged: (value) => setState(() => query = value),
                    ),
                    Expanded(
                      child: ListView.builder(
                        itemCount: targetFolders.length + 1,
                        itemBuilder: (context, index) {
                          if (index == targetFolders.length) {
                            return SizedBox(
                              height: 36,
                              child: Center(
                                child: TextButton(
                                  onPressed: () {
                                    newFolder().then((_) {
                                      if (context.mounted) setState(() {});
                                    });
                                  },
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.add, size: 20),
                                      const SizedBox(width: 4),
                                      Text("New Folder".tl),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          }
                          final target = targetFolders[index];
                          final folder = target.name;
                          return CheckboxListTile(
                            title: Text(target.path),
                            value: destinations[folder] == target.id,
                            onChanged: (checked) {
                              setState(() {
                                if (checked == true) {
                                  destinations[folder] = target.id;
                                } else {
                                  destinations.remove(folder);
                                }
                              });
                            },
                          );
                        },
                      ),
                    ),
                    Center(
                      child: FilledButton(
                        onPressed: () {
                          if (destinations.isEmpty) return;
                          final comics = _resolveTargets(
                            folderGeneration,
                            requested,
                            selectedOnly: true,
                            checkMembership: true,
                          );
                          if (comics.isEmpty ||
                              destinations.entries.any(
                                (entry) =>
                                    manager.getFolderId(entry.key) !=
                                    entry.value,
                              )) {
                            App.rootContext.pop();
                            return;
                          }
                          final folders = destinations.keys.toList();
                          for (final folder in folders) {
                            if (option == 'move' && folder == folders.last) {
                              manager.batchMoveFavorites(
                                sourceFolder,
                                folder,
                                comics,
                              );
                            } else {
                              manager.batchCopyFavorites(
                                sourceFolder,
                                folder,
                                comics,
                              );
                            }
                          }
                          App.rootContext.pop();
                          updateComics();
                          _cancel();
                        },
                        child: Text(option == 'move' ? "Move".tl : "Add".tl),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  void _cancel() {
    setState(() {
      selectedComics.clear();
      multiSelectMode = false;
      lastSelectedComic = null;
    });
  }
}

class _SelectUpdatePageNum extends StatefulWidget {
  const _SelectUpdatePageNum({
    required this.networkSource,
    this.networkFolder,
    super.key,
  });

  final String? networkFolder;
  final String networkSource;

  @override
  State<_SelectUpdatePageNum> createState() => _SelectUpdatePageNumState();
}

class _SelectUpdatePageNumState extends State<_SelectUpdatePageNum> {
  int updatePageNum = 9999999;

  String get _allPageText => 'All'.tl;

  List<String> get pageNumList => [
    '1',
    '2',
    '3',
    '5',
    '10',
    '20',
    '50',
    '100',
    '200',
    _allPageText,
  ];

  @override
  void initState() {
    updatePageNum =
        appdata.implicitData["local_favorites_update_page_num"] ?? 9999999;
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    var source = ComicSource.find(widget.networkSource);
    var sourceName = source?.name ?? widget.networkSource;
    var text = "The folder is Linked to @source".tlParams({
      "source": sourceName,
    });
    if (widget.networkFolder != null && widget.networkFolder!.isNotEmpty) {
      text += "\n${"Source Folder".tl}: ${widget.networkFolder}";
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(text),
        Row(
          children: [
            Expanded(
              child: Text("Update the page number by the latest collection".tl),
            ),
            const SizedBox(width: 8),
            Select(
              current: updatePageNum.toString() == '9999999'
                  ? _allPageText
                  : updatePageNum.toString(),
              values: pageNumList,
              minWidth: 48,
              onTap: (index) {
                setState(() {
                  updatePageNum = int.parse(
                    pageNumList[index] == _allPageText
                        ? '9999999'
                        : pageNumList[index],
                  );
                  appdata.implicitData["local_favorites_update_page_num"] =
                      updatePageNum;
                  appdata.writeImplicitData();
                });
              },
            ),
          ],
        ),
      ],
    );
  }
}

class _LocalFavoritesFilterDialog extends StatefulWidget {
  const _LocalFavoritesFilterDialog({
    required this.initReadFilterSelect,
    required this.updateConfig,
  });

  final String initReadFilterSelect;
  final Function updateConfig;

  @override
  State<_LocalFavoritesFilterDialog> createState() =>
      _LocalFavoritesFilterDialogState();
}

const readFilterList = ['All', 'UnCompleted', 'Completed'];

class _LocalFavoritesFilterDialogState
    extends State<_LocalFavoritesFilterDialog> {
  late var readFilter = widget.initReadFilterSelect;
  @override
  Widget build(BuildContext context) {
    return ContentDialog(
      title: 'Filter'.tl,
      content: ListTile(
        title: Text("Filter reading status".tl),
        trailing: Select(
          current: readFilter.tl,
          values: readFilterList.map((e) => e.tl).toList(),
          minWidth: 64,
          onTap: (index) {
            setState(() {
              readFilter = readFilterList[index];
            });
          },
        ),
      ),
      actions: [
        FilledButton(
          onPressed: () {
            appdata.implicitData["local_favorites_read_filter"] = readFilter;
            appdata.writeImplicitData();
            if (mounted) {
              Navigator.pop(context);
              widget.updateConfig(readFilter);
            }
          },
          child: Text("Confirm".tl),
        ),
      ],
    );
  }
}
