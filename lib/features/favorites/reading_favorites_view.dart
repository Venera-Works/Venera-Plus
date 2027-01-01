import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorite_actions.dart';
import 'package:venera_plus/features/favorites/favorite_folder_title.dart';
import 'package:venera_plus/features/favorites/favorites_display.dart';
import 'package:venera_plus/features/favorites/favorites_manager.dart';
import 'package:venera_plus/features/favorites/reorder_comics_page.dart';
import 'package:venera_plus/features/follow_updates/follow_updates.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/routing/comic_navigation.dart';

const _asyncDataFetchLimit = 500;
Future<void> _createReadingFolder(LocalFavoritesManager manager) async {
  final folder = await newFolder();
  if (folder == null) return;
  await manager.setReadingFolder(folder);
}

void _showReadingFolderSelector() {
  final manager = LocalFavoritesManager();
  final folders = manager.folders;
  showDialog<void>(
    context: App.rootContext,
    builder: (dialogContext) {
      final fontSize =
          Theme.of(dialogContext).textTheme.bodyLarge?.fontSize ?? 16;
      final rowHeight = FavoriteFolderTitle.rowHeight(
        dialogContext,
        fontSize: fontSize,
        minimum: 56,
      );
      return SimpleDialog(
        title: Text("Select a folder".tl),
        children: [
          if (folders.isEmpty)
            Padding(padding: const EdgeInsets.all(24), child: Text("Empty".tl)),
          for (final folder in folders)
            SimpleDialogOption(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              onPressed: () {
                Navigator.of(dialogContext).pop();
                unawaited(manager.setReadingFolder(folder.name));
              },
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                minTileHeight: rowHeight,
                minVerticalPadding: 6,
                titleAlignment: ListTileTitleAlignment.center,
                leading: Icon(
                  manager.readingFolder == folder.name
                      ? Icons.check_circle_outline
                      : Icons.folder_outlined,
                ),
                title: FavoriteFolderTitle(folder.path, fontSize: fontSize),
              ),
            ),
          SimpleDialogOption(
            onPressed: () {
              Navigator.of(dialogContext).pop();
              WidgetsBinding.instance.addPostFrameCallback((_) {
                unawaited(_createReadingFolder(manager));
              });
            },
            child: Row(
              children: [
                const Icon(Icons.add),
                const SizedBox(width: 12),
                Flexible(child: Text("New Folder".tl)),
              ],
            ),
          ),
        ],
      );
    },
  );
}

class ReadingFavoritesMenuButton extends StatefulWidget {
  const ReadingFavoritesMenuButton({super.key});

  @override
  State<ReadingFavoritesMenuButton> createState() =>
      _ReadingFavoritesMenuButtonState();
}

class _ReadingFavoritesMenuButtonState
    extends State<ReadingFavoritesMenuButton> {
  late final LocalFavoritesManager _manager;

  @override
  void initState() {
    super.initState();
    _manager = LocalFavoritesManager();
    _manager.addListener(_onManagerChanged);
  }

  @override
  void dispose() {
    _manager.removeListener(_onManagerChanged);
    super.dispose();
  }

  void _onManagerChanged() {
    if (mounted) setState(() {});
  }

  List<MenuEntry> _buildMenu() {
    final readingFolder = _manager.readingFolder;
    return [
      MenuEntry(
        icon: Icons.folder_open,
        text: "Folders".tl,
        onClick: _showReadingFolderSelector,
      ),
      MenuEntry(
        icon: Icons.grid_view,
        text: 'Favorite display mode'.tl,
        onClick: () => showFavoriteDisplayMenu(context),
      ),
      if (readingFolder != null)
        MenuEntry(
          icon: Icons.reorder,
          text: "Reorder".tl,
          onClick: () {
            context.to(() => ReorderComicsPage(readingFolder));
          },
        ),
      if (readingFolder != null)
        MenuEntry(
          icon: Icons.link_off,
          text: "Remove from Home Page".tl,
          onClick: () => unawaited(_manager.setReadingFolder(null)),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) => MenuButton(entries: _buildMenu());
}

/// Home page view displaying the bound local favorite folder.
class ReadingFavoritesView extends StatefulWidget {
  const ReadingFavoritesView({super.key, this.onOpenHistory});

  final VoidCallback? onOpenHistory;
  @override
  State<ReadingFavoritesView> createState() => _ReadingFavoritesViewState();
}

class _ReadingFavoritesViewState extends State<ReadingFavoritesView> {
  List<FavoriteItemWithUpdateInfo> comics = [];
  bool isLoading = false;
  String? loadError;
  int _loadGeneration = 0;
  final ScrollController _scrollController = ScrollController();
  final _historyFabController = ScrollAutoHideFabController();

  LocalFavoritesManager get manager => LocalFavoritesManager();

  void updateComics() {
    unawaited(loadComics());
  }

  Future<void> loadComics() async {
    if (!mounted) return;
    final generation = ++_loadGeneration;
    final managerGen = manager.generation;
    final folder = manager.readingFolder;
    if (folder == null || !manager.existsFolder(folder)) {
      _historyFabController.reset();
      setState(() {
        comics = [];
        isLoading = false;
        loadError = null;
      });
      return;
    }

    final folderCount = manager.folderComics(folder);
    if (folderCount < _asyncDataFetchLimit) {
      final items = manager.getComicsWithUpdatesInfo(folder);
      if (items.isEmpty) _historyFabController.reset();
      setState(() {
        comics = items;
        isLoading = false;
        loadError = null;
      });
      return;
    }

    _historyFabController.reset();
    setState(() {
      isLoading = true;
      loadError = null;
    });

    final future = manager.getComicsWithUpdatesInfoAsync(folder);
    try {
      final value = await future;
      if (mounted &&
          _loadGeneration == generation &&
          manager.isCurrentGeneration(managerGen) &&
          manager.readingFolder == folder) {
        setState(() {
          isLoading = false;
          comics = value;
          loadError = null;
        });
      }
    } catch (error, stackTrace) {
      Log.error("ReadingFavoritesView.loadComics", error, stackTrace);
      if (mounted &&
          _loadGeneration == generation &&
          manager.isCurrentGeneration(managerGen) &&
          manager.readingFolder == folder) {
        setState(() {
          isLoading = false;
          comics = [];
          loadError = "Failed to load comics".tl;
        });
        context.showMessage(message: "Failed to load comics".tl);
      }
    }
  }

  @override
  void initState() {
    super.initState();
    loadComics();
    manager.addListener(updateComics);
  }

  @override
  void dispose() {
    manager.removeListener(updateComics);
    _scrollController.dispose();
    _historyFabController.dispose();
    super.dispose();
  }

  Future<void> _onRefresh() async {
    UpdateProgress? lastProgress;
    String? lastError;
    String? refreshedFolder;
    try {
      await manager.reconcileReadingFolderBinding();
      if (!mounted) return;
      final folder = manager.readingFolder;
      refreshedFolder = folder;
      if (folder == null || !manager.existsFolder(folder)) {
        return;
      }

      await for (var progress in updateFolder(folder, true)) {
        lastProgress = progress;
        if (progress.errorMessage != null) {
          lastError = progress.errorMessage;
        }
      }
      if (mounted && manager.readingFolder == refreshedFolder) {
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
      Log.error("ReadingFavoritesView._onRefresh", e, s);
      if (mounted) {
        final errorText = e is StateError ? e.message : e.toString();
        context.showMessage(
          message: "Failed to check for updates: @e".tlParams({'e': errorText}),
        );
      }
    } finally {
      if (mounted) {
        await loadComics();
      }
    }
  }

  void _onComicTap(Comic c, int heroID) {
    final item = c as FavoriteItem;
    openComicFromEntry(
      App.mainNavigatorKey?.currentContext ?? context,
      item,
      read: _readOnTap(item),
      heroID: heroID,
    );
  }

  bool _readOnTap(FavoriteItem item) =>
      appdata.settings['directOpenComic'] == true ||
      (item.type != ComicType.local &&
          appdata.settings['onClickFavorite'] != 'viewDetail');

  List<MenuEntry> _buildMenu(Comic c) {
    final item = c as FavoriteItem;
    final folder = manager.readingFolder;
    final readOnTap = _readOnTap(item);
    return [
      MenuEntry(
        icon: readOnTap ? Icons.info_outline : Icons.menu_book_outlined,
        text: (readOnTap ? 'View Detail' : 'Read').tl,
        onClick: () => openComic(
          App.mainNavigatorKey?.currentContext ?? context,
          item,
          read: !readOnTap,
          heroID: readOnTap ? item.id.hashCode : null,
        ),
      ),
      if (manager.hasNewUpdate(item.id, item.type))
        MenuEntry(
          icon: Icons.done_all,
          text: "Mark as read".tl,
          onClick: () {
            manager.markAsRead(item.id, item.type);
          },
        ),
      if (folder != null)
        MenuEntry(
          icon: Icons.delete_outline,
          text: "Delete".tl,
          onClick: () {
            manager.deleteComicWithId(folder, item.id, item.type);
          },
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final onOpenHistory = widget.onOpenHistory;
    final canAutoHide =
        onOpenHistory != null &&
        !isLoading &&
        loadError == null &&
        comics.isNotEmpty;
    Widget sliverContent;
    if (isLoading) {
      sliverContent = const SliverToBoxAdapter(
        child: SizedBox(
          height: 240,
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    } else if (loadError != null) {
      sliverContent = SliverFillRemaining(
        hasScrollBody: false,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.error_outline,
                size: 64,
                color: Theme.of(context).colorScheme.error,
              ),
              const SizedBox(height: 16),
              Text(
                loadError!,
                style: TextStyle(
                  fontSize: 16,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
              const SizedBox(height: 16),
              Button.filled(onPressed: loadComics, child: Text("Retry".tl)),
            ],
          ),
        ),
      );
    } else if (comics.isEmpty) {
      final isFolderUnbound = manager.readingFolder == null;
      sliverContent = SliverFillRemaining(
        hasScrollBody: false,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.menu_book_outlined,
                size: 64,
                color: Theme.of(context).colorScheme.outlineVariant,
              ),
              const SizedBox(height: 16),
              Text(
                (isFolderUnbound ? "No favorite folder bound" : "Empty").tl,
                style: TextStyle(
                  fontSize: 16,
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
              if (isFolderUnbound) ...[
                const SizedBox(height: 16),
                Button.outlined(
                  onPressed: _showReadingFolderSelector,
                  child: Text("Select a folder".tl),
                ),
              ],
            ],
          ),
        ),
      );
    } else {
      sliverContent = SliverGridComics(
        comics: comics,
        useFavoriteDisplaySettings: true,
        hideFavoriteBadge: true,
        menuBuilder: _buildMenu,
        onTap: _onComicTap,
      );
    }

    return Scaffold(
      body: AppRefreshIndicator(
        onRefresh: _onRefresh,
        child: NotificationListener<Notification>(
          onNotification: (notification) =>
              canAutoHide &&
              _historyFabController.handleNotification(
                notification,
                _scrollController,
              ),
          child: AppScrollBar(
            controller: _scrollController,
            child: ScrollConfiguration(
              behavior: ScrollConfiguration.of(
                context,
              ).copyWith(scrollbars: false),
              child: SmoothCustomScrollView(
                controller: _scrollController,
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                  sliverContent,
                  SliverPadding(
                    padding: EdgeInsets.only(
                      bottom:
                          context.padding.bottom +
                          (onOpenHistory == null ? 16 : 96),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      floatingActionButton: onOpenHistory == null
          ? null
          : ValueListenableBuilder<bool>(
              valueListenable: _historyFabController,
              builder: (_, visible, child) =>
                  AnimatedScrollFab(visible: visible, child: child!),
              child: FloatingActionButton(
                tooltip: "Reading Records".tl,
                heroTag: 'home_history_fab',
                onPressed: onOpenHistory,
                child: const Icon(Icons.history),
              ),
            ),
    );
  }
}
