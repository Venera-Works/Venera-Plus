import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/selection_bar.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_open_settings.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/features/local_comics/downloading_page.dart';
import 'download.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/local_comics/import_export/import_export.dart';
import 'package:venera_plus/features/search/library_tag_picker.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/routing/comic_navigation.dart';
import 'package:url_launcher/url_launcher_string.dart';

import 'local_bangumi_tags.dart';
import 'local_category_picker.dart';
import 'download_chapter_index_dialog.dart';
import 'local_comic_metadata_rules.dart' show localComicRangeChapterPrefix;

class LocalComicsPage extends StatefulWidget {
  const LocalComicsPage({super.key, this.isRoot = false, this.isActive = true});

  final bool isRoot;
  final bool isActive;
  @override
  State<LocalComicsPage> createState() => _LocalComicsPageState();
}

enum _FavoriteFilter {
  all,
  favorited,
  notFavorited;

  String get label => switch (this) {
    all => 'All'.tl,
    favorited => 'Favorited'.tl,
    notFavorited => 'Not favorited'.tl,
  };
}

class _LocalComicsPageState extends State<LocalComicsPage> {
  final _favorites = LocalFavoritesManager();
  var _favoriteFilter = _FavoriteFilter.all;
  bool _favoritesDirty = false;
  late List<LocalComic> _searchMatches;
  late List<LocalComic> comics;
  late List<LocalComicCategory> _categories;

  late LocalSortType sortType;

  final _searchController = TextEditingController();
  var _categoryId = LocalManager.allCategories;
  Set<String> _selectedTags = {};

  bool searchMode = false;

  bool multiSelectMode = false;

  Map<LocalComic, bool> selectedComics = {};

  List<LocalComic> get visibleComics {
    final filter = comicKeywordFilter();
    return comics
        .where((comic) => matchComicKeyword(comic, filter: filter) == null)
        .toList();
  }

  void reconcileSelection() {
    final identities = {
      for (final entry in selectedComics.entries)
        if (entry.value) (entry.key.id, entry.key.comicType.value),
    };
    selectedComics = {
      for (final comic in visibleComics)
        if (identities.contains((comic.id, comic.comicType.value))) comic: true,
    };
    if (selectedComics.isEmpty) multiSelectMode = false;
  }

  void onSettingsChanged() {
    if (mounted) setState(reconcileSelection);
  }

  void update() {
    if (!mounted) return;
    setState(() {
      _loadComics();
      reconcileSelection();
    });
  }

  void _loadComics() {
    final manager = LocalManager();
    _categories = manager.comicCategories;
    if (_categoryId > LocalManager.uncategorized &&
        !_categories.any((category) => category.id == _categoryId)) {
      _categoryId = LocalManager.uncategorized;
    }
    _searchMatches = manager.search(
      _searchController.text,
      sortType: sortType,
      categoryId: _categoryId,
      tags: _selectedTags,
    );
    _applyFavoriteFilter();
  }

  bool _matchesFavoriteFilter(LocalComic comic) =>
      _favoriteFilter == _FavoriteFilter.all ||
      _favorites.isExist(comic.id, comic.comicType) ==
          (_favoriteFilter == _FavoriteFilter.favorited);

  void _applyFavoriteFilter() {
    _favoritesDirty = false;
    comics = _favoriteFilter == _FavoriteFilter.all
        ? _searchMatches
        : _searchMatches.where(_matchesFavoriteFilter).toList();
  }

  void _onFavoritesChanged() {
    // 批量加夹会逐本通知。合并同一批通知，写操作则在确认前同步刷新。
    if (_favoriteFilter == _FavoriteFilter.all || _favoritesDirty) return;
    _favoritesDirty = true;
    scheduleMicrotask(_flushPendingFavoriteFilterRefresh);
  }

  void _flushPendingFavoriteFilterRefresh() {
    if (!mounted || !_favoritesDirty) return;
    setState(() {
      _applyFavoriteFilter();
      reconcileSelection();
    });
  }

  void _closeSearch() {
    searchMode = false;
    _searchController.clear();
    update();
  }

  Future<void> _pickCategory() async {
    final id = await showLocalCategoryPicker(
      context,
      selectedCategory: _categoryId,
    );
    if (!mounted || id == null || id == _categoryId) return;
    _categoryId = id;
    update();
  }

  Future<void> _pickTags() async {
    final tags = await showLibraryTagPicker(
      context,
      availableTags: LocalManager().availableTags(_categoryId),
      selectedTags: _selectedTags,
    );
    if (!mounted || tags == null) return;
    _selectedTags = tags;
    update();
  }

  Future<void> _moveComicsToCategory(
    List<LocalComic> comics, {
    bool fromSelection = false,
  }) async {
    final id = await showLocalCategoryPicker(
      context,
      selectedCategory: _categoryId,
      moving: true,
    );
    if (!mounted || id == null) return;
    _flushPendingFavoriteFilterRefresh();
    final candidates = {
      for (final comic in fromSelection ? selectedComics.keys : visibleComics)
        (comic.id, comic.comicType): comic,
    };
    for (final comic in comics) {
      final current = candidates[(comic.id, comic.comicType)];
      if (current == null ||
          (comic.comicType == ComicType.local &&
              (current.directory != comic.directory ||
                  current.createdAt != comic.createdAt))) {
        return;
      }
    }
    LocalManager().moveComicsToCategory(comics, id);
    setState(() {
      multiSelectMode = false;
      selectedComics.clear();
    });
  }

  Widget _buildFilters() {
    final modern = context.modernTheme != null;
    ButtonStyle? filterStyle(bool active) => modern
        ? TextButton.styleFrom(
            backgroundColor: active
                ? context.colorScheme.primaryContainer
                : context.colorScheme.surfaceContainerLow,
            shape: const StadiumBorder(),
            iconSize: 18,
            padding: const EdgeInsets.symmetric(horizontal: 12),
          )
        : null;
    final categoryName = switch (_categoryId) {
      LocalManager.allCategories => 'All Comics'.tl,
      LocalManager.uncategorized => 'Uncategorized'.tl,
      _ =>
        _categories.firstWhere((category) => category.id == _categoryId).name,
    };
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: modern ? 16 : 8),
      child: Wrap(
        alignment: modern ? WrapAlignment.start : WrapAlignment.spaceBetween,
        spacing: modern ? 8 : 0,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          TextButton.icon(
            style: filterStyle(_categoryId != LocalManager.allCategories),
            onPressed: _pickCategory,
            icon: const Icon(Icons.folder_outlined),
            label: Text(
              categoryName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          MenuAnchor(
            menuChildren: [
              for (final option in _FavoriteFilter.values)
                MenuItemButton(
                  leadingIcon: option == _favoriteFilter
                      ? const Icon(Icons.check)
                      : const SizedBox.square(dimension: 24),
                  onPressed: () {
                    if (_favoriteFilter == option) return;
                    setState(() {
                      _favoriteFilter = option;
                      _applyFavoriteFilter();
                      reconcileSelection();
                    });
                  },
                  child: Text(option.label),
                ),
            ],
            builder: (context, controller, _) => Tooltip(
              message: 'Local Favorites'.tl,
              child: TextButton.icon(
                key: const Key('local-favorite-filter'),
                style: filterStyle(_favoriteFilter != _FavoriteFilter.all),
                onPressed: controller.isOpen
                    ? controller.close
                    : controller.open,
                icon: Icon(
                  _favoriteFilter == _FavoriteFilter.favorited
                      ? Icons.favorite
                      : Icons.favorite_border,
                ),
                label: Text(
                  _favoriteFilter.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ),
          TextButton.icon(
            style: filterStyle(_selectedTags.isNotEmpty),
            onPressed: _pickTags,
            icon: Badge.count(
              count: _selectedTags.length,
              isLabelVisible: _selectedTags.isNotEmpty,
              child: const Icon(Icons.sell_outlined),
            ),
            label: Text('Tags'.tl),
          ),
        ],
      ),
    );
  }

  @override
  void initState() {
    var sort = appdata.implicitData["local_sort"] ?? "name";
    sortType = LocalSortType.fromString(sort);
    _loadComics();
    LocalManager().addListener(update);
    _favorites.addListener(_onFavoritesChanged);
    appdata.settings.addListener(onSettingsChanged);
    super.initState();
  }

  @override
  void dispose() {
    LocalManager().removeListener(update);
    _favorites.removeListener(_onFavoritesChanged);
    appdata.settings.removeListener(onSettingsChanged);
    _searchController.dispose();
    super.dispose();
  }

  Future<void> sort() async {
    var selectedSortType = sortType;
    final confirmedSortType = await showDialog<LocalSortType>(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setState) {
            return ContentDialog(
              title: "Sort".tl,
              content: RadioGroup<LocalSortType>(
                groupValue: selectedSortType,
                onChanged: (v) {
                  setState(() {
                    selectedSortType = v ?? selectedSortType;
                  });
                },
                child: Column(
                  children: [
                    RadioListTile<LocalSortType>(
                      title: Text("Name".tl),
                      value: LocalSortType.name,
                    ),
                    RadioListTile<LocalSortType>(
                      title: Text("Date".tl),
                      value: LocalSortType.timeAsc,
                    ),
                    RadioListTile<LocalSortType>(
                      title: Text("Date Desc".tl),
                      value: LocalSortType.timeDesc,
                    ),
                  ],
                ),
              ),
              actions: [
                FilledButton(
                  onPressed: () => Navigator.pop(context, selectedSortType),
                  child: Text("Confirm".tl),
                ),
              ],
            );
          },
        );
      },
    );
    if (!mounted || confirmedSortType == null) return;
    sortType = confirmedSortType;
    appdata.implicitData["local_sort"] = sortType.value;
    appdata.writeImplicitData();
    update();
  }

  bool _isVisibleDeleteTarget(
    LocalComic target, {
    bool requireSelection = false,
  }) {
    if (!mounted) return false;
    _flushPendingFavoriteFilterRefresh();
    if (requireSelection &&
        (selectedComics.length != 1 ||
            !selectedComics.values.single ||
            !_sameLocalWork(selectedComics.keys.single, target))) {
      return false;
    }
    return visibleComics.any((comic) => _sameLocalWork(comic, target));
  }

  Widget buildMultiSelectMenu({int slots = 4}) {
    final selection = selectedComics.keys.toList();
    bool isCurrent() {
      if (!mounted || selection.isEmpty) return false;
      _flushPendingFavoriteFilterRefresh();
      return listEquals(selectedComics.keys.toList(), selection) &&
          selection.every((comic) => matchComicKeyword(comic) == null);
    }

    return MenuButton(
      entries: [
        if (slots < 2)
          MenuEntry(
            icon: Icons.select_all,
            text: "Select All".tl,
            onClick: () {
              if (mounted && multiSelectMode) selectAll();
            },
          ),
        if (slots < 3)
          MenuEntry(
            icon: Icons.deselect,
            text: "Deselect".tl,
            onClick: () {
              if (mounted && multiSelectMode) deSelect();
            },
          ),
        if (slots < 4)
          MenuEntry(
            icon: Icons.flip,
            text: "Invert Selection".tl,
            onClick: () {
              if (mounted && multiSelectMode) invertSelection();
            },
          ),
        MenuEntry(
          icon: Icons.delete_outline,
          text: "Delete".tl,
          onClick: () {
            if (!isCurrent()) return;
            deleteLocalComics(
              selection,
              isCurrent: isCurrent,
              // 部分删章成功会重建实例，重试时核对同一本作品和有效选择。
              isChapterTargetCurrent: selection.length == 1
                  ? () => _isVisibleDeleteTarget(
                      selection.single,
                      requireSelection: true,
                    )
                  : null,
            ).then((value) {
              if (value && mounted) {
                setState(() {
                  multiSelectMode = false;
                  selectedComics.clear();
                });
              }
            });
          },
        ),
        MenuEntry(
          icon: Icons.favorite_border,
          text: "Add to favorites".tl,
          onClick: () {
            if (!isCurrent()) return;
            addFavoriteSelection(
              () => isCurrent()
                  ? selectedComics.keys.toList()
                  : const <LocalComic>[],
            );
          },
        ),
        if (selection.isNotEmpty)
          MenuEntry(
            icon: Icons.drive_file_move_outlined,
            text: 'Move to category'.tl,
            onClick: () {
              if (isCurrent()) {
                _moveComicsToCategory(selection, fromSelection: true);
              }
            },
          ),
        if (selection.isNotEmpty)
          MenuEntry(
            icon: Icons.playlist_add_check,
            text: 'Rebuild missing chapter indexes'.tl,
            onClick: () {
              if (isCurrent()) showChapterIndexRebuild(context, selection);
            },
          ),
        if (selection.length == 1 &&
            selection.single.comicType == ComicType.local)
          MenuEntry(
            icon: Icons.sell_outlined,
            text: 'Match Bangumi metadata'.tl,
            onClick: () {
              if (isCurrent()) {
                showLocalBangumiTagMatch(context, selection.single);
              }
            },
          ),
        if (selectedComics.length == 1)
          MenuEntry(
            icon: Icons.folder_open,
            text: "Open Folder".tl,
            onClick: () {
              if (isCurrent()) openComicFolder(selection.single);
            },
          ),
        if (selectedComics.length == 1)
          MenuEntry(
            icon: Icons.chrome_reader_mode_outlined,
            text: "View Detail".tl,
            onClick: () {
              if (!isCurrent()) return;
              openComic(context, selection.single, read: false);
            },
          ),
        if (selectedComics.isNotEmpty)
          MenuEntry(
            icon: Icons.cloud_upload_outlined,
            text: "Archive to Remote Storage".tl,
            onClick: () {
              if (!isCurrent()) return;
              archiveComics(selection).then((value) {
                if (value && mounted) {
                  setState(() {
                    multiSelectMode = false;
                    selectedComics.clear();
                  });
                }
              });
            },
          ),
        if (selectedComics.isNotEmpty)
          ...exportActions(selection, isCurrent: isCurrent),
      ],
    );
  }

  void selectAll() {
    _flushPendingFavoriteFilterRefresh();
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
    _flushPendingFavoriteFilterRefresh();
    setState(() {
      selectedComics = {
        for (final comic in visibleComics)
          if (selectedComics[comic] != true) comic: true,
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    final hasSearch =
        _searchController.text.trim().isNotEmpty ||
        _selectedTags.isNotEmpty ||
        _favoriteFilter != _FavoriteFilter.all;
    final toolbarHeight = selectionBarHeight(context);
    final showBack = !widget.isRoot && context.canPop();
    final title = multiSelectMode
        ? selectedComics.length.toString()
        : "Local Comics".tl;

    void openSearch() {
      if (mounted) setState(() => searchMode = true);
    }

    void openDownloads() {
      if (mounted) showPopUpWidget(context, const DownloadingPage());
    }

    void openImport() {
      if (mounted) showImportComicsDialog(context);
    }

    List<Widget> selectActions(int slots) => [
      if (slots >= 2)
        IconButton(
          icon: const Icon(Icons.select_all),
          tooltip: "Select All".tl,
          onPressed: selectAll,
        ),
      if (slots >= 3)
        IconButton(
          icon: const Icon(Icons.deselect),
          tooltip: "Deselect".tl,
          onPressed: deSelect,
        ),
      if (slots >= 4)
        IconButton(
          icon: const Icon(Icons.flip),
          tooltip: "Invert Selection".tl,
          onPressed: invertSelection,
        ),
      buildMultiSelectMenu(slots: slots),
    ];

    List<Widget> normalActions(int slots) {
      final isWide = slots >= 7;
      final downloadingButton = IconButton(
        tooltip: 'Downloading'.tl,
        icon: const Icon(Icons.download),
        onPressed: openDownloads,
      );
      return [
        if (slots >= 3)
          Tooltip(
            message: "Search".tl,
            child: IconButton(
              icon: const Icon(Icons.search),
              onPressed: openSearch,
            ),
          ),
        if (isWide)
          Tooltip(
            message: "Sort".tl,
            child: IconButton(icon: const Icon(Icons.sort), onPressed: sort),
          ),
        if (slots >= 2) downloadingButton,
        if (isWide)
          IconButton(
            tooltip: 'Rebuild missing chapter indexes'.tl,
            icon: const Icon(Icons.playlist_add_check),
            onPressed: () => showChapterIndexRebuild(context),
          ),
        if (isWide && BackupConfig.fromSettings().isValid)
          Tooltip(
            message: "Archive".tl,
            child: IconButton(
              icon: const Icon(Icons.archive_outlined),
              onPressed: () {
                context.to(() => const ComicArchivePage());
              },
            ),
          ),
        if (slots >= 4)
          Tooltip(
            message: "Import".tl,
            child: IconButton(
              icon: const Icon(Icons.add),
              onPressed: openImport,
            ),
          ),
        if (!isWide)
          MenuButton(
            entries: [
              if (slots < 2)
                MenuEntry(
                  icon: Icons.download,
                  text: 'Downloading'.tl,
                  onClick: openDownloads,
                ),
              if (slots < 3)
                MenuEntry(
                  icon: Icons.search,
                  text: 'Search'.tl,
                  onClick: openSearch,
                ),
              if (slots < 4)
                MenuEntry(
                  icon: Icons.add,
                  text: 'Import'.tl,
                  onClick: openImport,
                ),
              MenuEntry(icon: Icons.sort, text: "Sort".tl, onClick: sort),
              MenuEntry(
                icon: Icons.playlist_add_check,
                text: 'Rebuild missing chapter indexes'.tl,
                onClick: () => showChapterIndexRebuild(context),
              ),
              if (BackupConfig.fromSettings().isValid)
                MenuEntry(
                  icon: Icons.archive_outlined,
                  text: "Archive".tl,
                  onClick: () {
                    context.to(() => const ComicArchivePage());
                  },
                ),
              MenuEntry(
                icon: Icons.picture_as_pdf_outlined,
                text: "PDF import tasks".tl,
                onClick: () {
                  showPdfImportTasksDialog(context: context);
                },
              ),
            ],
          ),
      ];
    }

    SliverAppbar buildHeader(int slots) => SliverAppbar(
      toolbarHeight: toolbarHeight,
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
                onPressed: () {
                  context.pop();
                },
                icon: const Icon(Icons.arrow_back),
              ),
            )
          : const SizedBox.shrink(),
      title: selectionBarTitle(
        context,
        Text(title),
        selecting: multiSelectMode,
      ),
      actions: [
        // 无导入任务时按钮自行收起，不为其预留空白操作位。
        if (!multiSelectMode && slots >= 5) const PdfImportTasksButton(),
        ...selectionBarActions(
          context,
          multiSelectMode ? selectActions(slots) : normalActions(slots),
          selecting: multiSelectMode,
        ),
      ],
    );

    var body = Scaffold(
      body: RefreshIndicator(
        edgeOffset: NavigationInsets.overlayTopOf(context),
        onRefresh: () async => update(),
        child: SmoothCustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            if (!searchMode || multiSelectMode)
              SliverAppbar.adaptive(
                context,
                title: title,
                hasLeading: multiSelectMode || showBack,
                builder: buildHeader,
              )
            else
              SliverAppbar(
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
                    border: InputBorder.none,
                  ),
                  onChanged: (_) => update(),
                ),
                actions: [
                  if (_searchController.text.isNotEmpty)
                    IconButton(
                      tooltip: 'Clear'.tl,
                      iconSize: 20,
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _searchController.clear();
                        update();
                      },
                    ),
                ],
              ),
            SliverToBoxAdapter(child: _buildFilters()),
            if (comics.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.folder_open_outlined,
                        size: 64,
                        color: context.colorScheme.outlineVariant,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        hasSearch ? "No Comics Found".tl : "No Comics".tl,
                        style: const TextStyle(fontSize: 16),
                      ),
                      if (!hasSearch) ...[
                        const SizedBox(height: 16),
                        FilledButton.icon(
                          icon: const Icon(Icons.add),
                          label: Text("Import".tl),
                          onPressed: () => showImportComicsDialog(context),
                        ),
                      ],
                    ],
                  ),
                ),
              )
            else
              SliverGridComics(
                showHiddenCount: true,
                badgeBuilder: (comic) {
                  if (comic is! LocalComic) return null;
                  if (comic.cloudOriginal?.isIncomplete == true) {
                    return 'Incomplete download'.tl;
                  }
                  return comic.incompleteChapters.isEmpty
                      ? null
                      : 'Incomplete: @a missing pages'.tlParams({
                          'a': comic.missingImageCount,
                        });
                },
                comics: comics,
                selections: selectedComics,
                onLongPressed: (c, heroID) {
                  if (!_matchesFavoriteFilter(c as LocalComic)) return;
                  setState(() {
                    multiSelectMode = true;
                    selectedComics[c] = true;
                  });
                },
                onTap: (c, heroID) {
                  if (!_matchesFavoriteFilter(c as LocalComic)) return;
                  if (multiSelectMode) {
                    setState(() {
                      if (selectedComics.containsKey(c)) {
                        selectedComics.remove(c);
                      } else {
                        selectedComics[c] = true;
                      }
                      if (selectedComics.isEmpty) {
                        multiSelectMode = false;
                      }
                    });
                  } else {
                    openComicFromEntry(
                      context,
                      c,
                      read:
                          c.cloudOriginal?.isIncomplete == true ||
                          readComicOnTap,
                      heroID: heroID,
                    );
                  }
                },
                menuBuilder: (comic) {
                  final c = comic as LocalComic;
                  final cloud = c.cloudOriginal;
                  return [
                    if (cloud?.isIncomplete == true)
                      MenuEntry(
                        icon: Icons.download_outlined,
                        text: 'Resume download'.tl,
                        onClick: () {
                          final manager = LocalManager();
                          final current = manager.find(c.id, c.comicType);
                          final state = current?.cloudOriginal;
                          if (current == null || state?.isIncomplete != true) {
                            return;
                          }
                          final task = manager.downloadingTasks
                              .where(
                                (task) =>
                                    task.id == c.id &&
                                    task.comicType == c.comicType,
                              )
                              .firstOrNull;
                          if (task != null) {
                            manager.resumeTask(task);
                            return;
                          }
                          final source = ComicSource.find(current.sourceKey);
                          if (source == null) {
                            context.showMessage(
                              message: 'Comic source is unavailable'.tl,
                            );
                            return;
                          }
                          manager.addTask(
                            createComicDownloadTask(
                              source: source,
                              comicId: current.id,
                              comicTitle: current.title,
                              chapters: current.chapters == null
                                  ? null
                                  : [
                                      for (final chapter
                                          in state!.chapters.entries)
                                        if (!chapter.value.complete)
                                          chapter.key,
                                    ],
                            ),
                          );
                        },
                      ),
                    if (c.incompleteChapters.isNotEmpty)
                      MenuEntry(
                        icon: Icons.download_outlined,
                        text: 'Retry missing images'.tl,
                        onClick: () {
                          try {
                            final manager = LocalManager();
                            final task = manager.downloadingTasks
                                .where(
                                  (task) =>
                                      task.id == c.id &&
                                      task.comicType == c.comicType,
                                )
                                .firstOrNull;
                            if (task != null) {
                              manager.resumeTask(task);
                            } else {
                              manager.addTask(ImagesDownloadTask.repair(c));
                            }
                          } catch (error) {
                            context.showMessage(message: error.toString());
                          }
                        },
                      ),
                    MenuEntry(
                      icon: Icons.menu_book_outlined,
                      text: "Read".tl,
                      onClick: () => openComic(context, c, read: true),
                    ),
                    MenuEntry(
                      icon: Icons.folder_open,
                      text: "Open Folder".tl,
                      onClick: () {
                        openComicFolder(c);
                      },
                    ),
                    MenuEntry(
                      icon: Icons.drive_file_move_outlined,
                      text: 'Move to category'.tl,
                      onClick: () => _moveComicsToCategory([c]),
                    ),
                    if (c.comicType == ComicType.local)
                      MenuEntry(
                        icon: Icons.sell_outlined,
                        text: 'Match Bangumi metadata'.tl,
                        onClick: () => showLocalBangumiTagMatch(context, c),
                      ),
                    MenuEntry(
                      icon: Icons.delete,
                      text: "Delete".tl,
                      onClick: () {
                        bool isCurrent() => _isVisibleDeleteTarget(c);
                        if (!isCurrent()) return;
                        deleteLocalComics([c], isCurrent: isCurrent).then((
                          value,
                        ) {
                          if (value && mounted && multiSelectMode) {
                            setState(() {
                              multiSelectMode = false;
                              selectedComics.clear();
                            });
                          }
                        });
                      },
                    ),
                    MenuEntry(
                      icon: Icons.cloud_upload_outlined,
                      text: "Archive to Remote Storage".tl,
                      onClick: () {
                        archiveComics([c]);
                      },
                    ),
                    ...exportActions([c]),
                  ];
                },
              ),
          ],
        ),
      ),
    );

    final canPopScope = widget.isActive
        ? (!multiSelectMode && !searchMode)
        : true;
    return PopScope(
      canPop: canPopScope,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop || !widget.isActive) return;
        if (multiSelectMode) {
          setState(() {
            multiSelectMode = false;
            selectedComics.clear();
          });
        } else if (searchMode) {
          _closeSearch();
        }
      },
      child: body,
    );
  }

  Future<bool> archiveComics(List<LocalComic> comics) async {
    if (comics.isEmpty) return false;
    if (!BackupConfig.fromSettings().isValid) {
      context.showMessage(message: 'Invalid WebDAV archive configuration'.tl);
      return false;
    }
    final result = await showComicArchiveTransferDialog(
      context,
      title: 'Archive to Remote Storage'.tl,
      batch: ComicBackupManager.createBackupBatch(comics),
    );
    return result.success > 0;
  }

  List<MenuEntry> exportActions(
    List<LocalComic> comics, {
    bool Function()? isCurrent,
  }) {
    return [
      MenuEntry(
        icon: Icons.outbox_outlined,
        text: "Export as cbz".tl,
        onClick: () {
          if (isCurrent?.call() != false) {
            unawaited(exportComics(comics, CBZ.export, ".cbz"));
          }
        },
      ),
      if (comics.any((comic) => comic.hasChapters))
        MenuEntry(
          icon: Icons.library_books_outlined,
          text: 'Export separate CBZ files by chapter or volume'.tl,
          onClick: () {
            if (isCurrent?.call() != false) {
              unawaited(
                exportComics(comics, CBZ.export, '.cbz', splitChapters: true),
              );
            }
          },
        ),
      MenuEntry(
        icon: Icons.picture_as_pdf_outlined,
        text: "Export as pdf".tl,
        onClick: () {
          if (isCurrent?.call() != false) {
            unawaited(exportComics(comics, createPdfFromComicIsolate, ".pdf"));
          }
        },
      ),
      MenuEntry(
        icon: Icons.import_contacts_outlined,
        text: "Export as epub".tl,
        onClick: () {
          if (isCurrent?.call() != false) {
            unawaited(exportComics(comics, createEpubWithLocalComic, ".epub"));
          }
        },
      ),
    ];
  }

  /// Export given comics to a file
  Future<void> exportComics(
    List<LocalComic> comics,
    ExportComicFunc export,
    String ext, {
    bool splitChapters = false,
  }) async {
    if (comics.isEmpty) return;
    final isBatch = comics.length > 1 || splitChapters;
    final cancellation = DocumentImportCancellation(
      shouldCancel: () => !mounted,
    );
    final loadingController = showLoadingDialog(
      context,
      allowCancel: true,
      message: "${"Exporting".tl} 0/${comics.length}",
      withProgress: isBatch,
      onCancel: cancellation.cancel,
    );
    Directory? workspace;
    try {
      final exportDirectory = await Directory(
        App.cachePath,
      ).createTemp('comics-export-');
      workspace = exportDirectory;
      final outputDirectory = isBatch
          ? await Directory(
              FilePath.join(exportDirectory.path, 'comics'),
            ).create()
          : exportDirectory;
      cancellation.throwIfCancelled();

      final usedFileNames = <String>{};
      for (final (index, comic) in comics.indexed) {
        if (splitChapters && comic.hasChapters) {
          await CBZ.exportChapters(
            comic,
            outputDirectory,
            usedFileNames,
            checkStop: cancellation.throwIfCancelled,
            onProgress: (current, total) {
              final position = comics.length > 1
                  ? '${index + 1}/${comics.length} · '
                  : '';
              loadingController.setMessage(
                '${"Exporting".tl} $position$current/$total',
              );
              loadingController.setProgress(
                (index + current / total) / comics.length,
              );
            },
          );
          continue;
        }
        final filename = CBZ.allocateExportFileName(
          splitChapters
              ? "${(usedFileNames.length + 1).toString().padLeft(6, '0')} - ${comic.title}"
              : comic.title,
          ext,
          usedFileNames,
        );
        final file = await export(
          comic,
          FilePath.join(outputDirectory.path, filename),
        );
        cancellation.throwIfCancelled();
        if (!isBatch) {
          await saveFile(file: file, filename: filename);
          return;
        }
        final current = index + 1;
        loadingController.setMessage(
          "${"Exporting".tl} $current/${comics.length}",
        );
        loadingController.setProgress(current / comics.length);
      }

      loadingController.setProgress(null);
      loadingController.setMessage("Compressing".tl);
      final filename = comics.length == 1
          ? CBZ.allocateExportFileName(comics.single.title, '.zip', <String>{})
          : 'comics_export.zip';
      final archive = File(FilePath.join(exportDirectory.path, filename));
      await CBZ.compressDirectory(outputDirectory.path, archive.path);
      cancellation.throwIfCancelled();
      await saveFile(file: archive, filename: filename);
    } on DocumentImportCancelled {
      return;
    } catch (error, stack) {
      Log.error("Export Comics", error, stack);
      if (!cancellation.isCancelled) {
        context.showMessage(message: error.toString());
      }
    } finally {
      loadingController.close();
      await workspace?.deleteIgnoreError(recursive: true);
    }
  }
}

typedef ExportComicFunc =
    Future<File> Function(LocalComic comic, String outFilePath);

bool _sameLocalWork(LocalComic current, LocalComic target) =>
    current.id == target.id &&
    current.comicType == target.comicType &&
    current.createdAt == target.createdAt &&
    current.directory == target.directory;

Future<bool> deleteLocalComics(
  List<LocalComic> comics, {
  bool Function()? isCurrent,
  bool Function()? isChapterTargetCurrent,
}) async {
  final rootContext = App.rootContext;
  final manager = LocalManager();
  List<LocalComic>? currentComics() {
    if (isCurrent?.call() == false) return null;
    final current = <LocalComic>[];
    for (final selected in comics) {
      final comic = manager.find(selected.id, selected.comicType);
      if (comic == null || !_sameLocalWork(comic, selected)) return null;
      current.add(comic);
    }
    return current;
  }

  var removeComicFile = true;
  var removeFavoriteAndHistory = true;
  final action = await showDialog<_LocalDeleteAction>(
    context: rootContext,
    builder: (context) => StatefulBuilder(
      builder: (context, state) => ContentDialog(
        title: 'Delete'.tl,
        content: Column(
          children: [
            CheckboxListTile(
              title: Text('Remove local favorite and history'.tl),
              value: removeFavoriteAndHistory,
              onChanged: (value) =>
                  state(() => removeFavoriteAndHistory = value!),
            ),
            CheckboxListTile(
              title: Text('Also remove files on disk'.tl),
              value: removeComicFile,
              onChanged: (value) => state(() => removeComicFile = value!),
            ),
          ],
        ),
        actions: [
          if (comics.length == 1 &&
              _deletableChapterIds(comics.single).isNotEmpty)
            TextButton(
              onPressed: () => context.pop(_LocalDeleteAction.chapters),
              child: Text('Delete Chapters'.tl),
            ),
          FilledButton(
            onPressed: () => context.pop(_LocalDeleteAction.work),
            child: Text('Confirm'.tl),
          ),
        ],
      ),
    ),
  );
  if (action == null || !rootContext.mounted) return false;
  final current = currentComics();
  if (current == null || current.isEmpty) return false;
  if (action == _LocalDeleteAction.chapters) {
    showDeleteChaptersPopWindow(
      rootContext,
      current.single,
      isCurrent: isChapterTargetCurrent ?? isCurrent,
    );
    return false;
  }
  final loading = removeComicFile
      ? showLoadingDialog(rootContext, allowCancel: false)
      : null;
  final LocalComicDeleteResult result;
  try {
    result = await manager.batchDeleteComics(
      current,
      removeComicFile,
      removeFavoriteAndHistory,
    );
  } finally {
    loading?.close();
  }
  if (!rootContext.mounted) return false;
  if (result.failures.isNotEmpty || result.relatedDataFailed) {
    final messages = [
      for (final entry in result.failures.entries)
        '${entry.key.title}\n${entry.value.tl}',
      if (result.relatedDataFailed)
        'Could not remove some favorites or reading history.'.tl,
    ];
    await showDialog<void>(
      context: rootContext,
      builder: (context) => AlertDialog(
        title: Text(
          'Success: @a, Failed: @b'.tlParams({
            'a': result.deleted,
            'b': result.failures.length,
          }),
        ),
        content: SingleChildScrollView(
          child: SelectableText(messages.join('\n\n')),
        ),
        actions: [
          TextButton(onPressed: () => context.pop(), child: Text('Close'.tl)),
        ],
      ),
    );
  }
  return result.deleted == current.length;
}

enum _LocalDeleteAction { chapters, work }

Set<String> _deletableChapterIds(LocalComic comic) {
  if (comic.isVolumeWork ||
      comic.originalFileName != null ||
      comic.cloudOriginal != null ||
      !comic.hasChapters) {
    return {};
  }
  return {
    for (final id in {
      ...comic.downloadedChapters,
      ...comic.incompleteChapters.keys,
    })
      if (comic.comicType != ComicType.local ||
          !id.startsWith(localComicRangeChapterPrefix))
        id,
  };
}

/// Opens the folder containing the comic in the system file explorer
Future<void> openComicFolder(LocalComic comic) async {
  try {
    final folderPath = comic.baseDir;

    if (App.isWindows) {
      await Process.run('explorer', [folderPath]);
    } else if (App.isMacOS) {
      await Process.run('open', [folderPath]);
    } else if (App.isLinux) {
      // Try different file managers commonly found on Linux
      try {
        await Process.run('xdg-open', [folderPath]);
      } catch (e) {
        // Fallback to other common file managers
        try {
          await Process.run('nautilus', [folderPath]);
        } catch (e) {
          try {
            await Process.run('dolphin', [folderPath]);
          } catch (e) {
            try {
              await Process.run('thunar', [folderPath]);
            } catch (e) {
              // Last resort: use the URL launcher with file:// protocol
              await launchUrlString('file://$folderPath');
            }
          }
        }
      }
    } else {
      // For mobile platforms, use the URL launcher with file:// protocol
      await launchUrlString('file://$folderPath');
    }
  } catch (e, s) {
    Log.error("Open Folder", "Failed to open comic folder: $e", s);
    // Show error message to user
    if (App.rootContext.mounted) {
      App.rootContext.showMessage(message: '${"Failed to open folder".tl}: $e');
    }
  }
}

void showDeleteChaptersPopWindow(
  BuildContext context,
  LocalComic selectedComic, {
  bool Function()? isCurrent,
}) {
  final manager = LocalManager();
  final comic = manager.find(selectedComic.id, selectedComic.comicType);
  if (comic == null) return;

  final selectedChapters = <String>{};
  final available = _deletableChapterIds(comic);
  if (available.isEmpty) return;
  final chapterIds = <String>[];
  if (comic.chapters != null) {
    for (final id in comic.chapters!.ids) {
      if (available.remove(id)) {
        chapterIds.add(id);
      }
    }
  }
  chapterIds.addAll(available);
  var deleting = false;
  LocalChapterDeleteResult? lastResult;

  late final PopUpWidget<void> route;
  route = PopUpWidget<void>(
    PopUpWidgetScaffold(
      title: "Delete Chapters".tl,
      body: StatefulBuilder(
        builder: (context, setState) {
          return Column(
            children: [
              Expanded(
                child: ListView.builder(
                  itemCount: chapterIds.length,
                  itemBuilder: (context, index) {
                    var id = chapterIds[index];
                    var chapter = comic.chapters?[id] ?? "Unknown Chapter";
                    return CheckboxListTile(
                      title: Text(chapter),
                      value: selectedChapters.contains(id),
                      subtitle: switch (lastResult?.failures[id]) {
                        final reason? => Text(reason.tl),
                        null => null,
                      },
                      onChanged: deleting
                          ? null
                          : (v) {
                              setState(() {
                                if (v == true) {
                                  selectedChapters.add(id);
                                } else {
                                  selectedChapters.remove(id);
                                }
                              });
                            },
                    );
                  },
                ),
              ),
              if (lastResult case final result?)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    'Success: @a, Failed: @b'.tlParams({
                      'a': result.deleted,
                      'b': result.failures.length,
                    }),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.all(8.0),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    FilledButton(
                      onPressed: deleting || selectedChapters.isEmpty
                          ? null
                          : () async {
                              if (deleting || !route.isCurrent) return;
                              if (isCurrent?.call() == false) {
                                route.navigator?.pop();
                                return;
                              }
                              setState(() => deleting = true);
                              final loading = showLoadingDialog(
                                context,
                                allowCancel: false,
                              );
                              final LocalChapterDeleteResult result;
                              try {
                                result = await manager.deleteComicChapters(
                                  comic,
                                  selectedChapters.toList(),
                                );
                              } finally {
                                loading.close();
                                if (context.mounted) {
                                  setState(() => deleting = false);
                                }
                              }
                              if (!context.mounted) return;
                              if (result.failures.isEmpty) {
                                if (route.isCurrent) {
                                  route.navigator?.pop();
                                } else if (route.isActive) {
                                  route.navigator?.removeRoute(route);
                                }
                                return;
                              }
                              setState(() {
                                chapterIds.removeWhere(
                                  (id) =>
                                      selectedChapters.contains(id) &&
                                      !result.failures.containsKey(id),
                                );
                                selectedChapters.retainAll(
                                  result.failures.keys,
                                );
                                lastResult = result;
                              });
                            },
                      child: Text("Submit".tl),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    ),
  );
  unawaited(Navigator.of(context, rootNavigator: true).push(route));
}
