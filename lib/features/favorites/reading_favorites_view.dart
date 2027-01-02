import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/image.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorite_actions.dart';
import 'package:venera_plus/features/favorites/favorite_folder_title.dart';
import 'package:venera_plus/features/favorites/favorites_constants.dart';
import 'package:venera_plus/features/favorites/favorites_display.dart';
import 'package:venera_plus/features/favorites/favorites_manager.dart';
import 'package:venera_plus/features/favorites/reorder_comics_page.dart';
import 'package:venera_plus/features/follow_updates/follow_updates.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_open_settings.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/image_provider/cover_image_cache.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/routing/comic_navigation.dart';

String homeFolderTitle(String name) {
  final all = 'All'.tl;
  if (name == localAllFolderLabel) return all;
  // 实体收藏夹也可能名叫“全部”。
  return name == all ? '@name (folder)'.tlParams({'name': name}) : name;
}

Future<void> _createReadingFolder(LocalFavoritesManager manager) async {
  final folder = await newFolder();
  if (folder == null) return;
  await manager.setReadingFolder(folder);
}

void showReadingFolderSelector(BuildContext context) {
  final manager = LocalFavoritesManager();
  final folders = manager.folders;
  final selected = manager.readingFolder;
  Widget buildSelector(BuildContext dialogContext, ScrollController? scroll) {
    final fontSize =
        Theme.of(dialogContext).textTheme.bodyLarge?.fontSize ?? 16;
    final rowHeight = FavoriteFolderTitle.rowHeight(
      dialogContext,
      fontSize: fontSize,
      minimum: 56,
    );
    final entries = <Widget>[
      for (final (name, title) in [
        (localAllFolderLabel, 'All'.tl),
        for (final folder in folders)
          (folder.name, homeFolderTitle(folder.path)),
      ])
        SimpleDialogOption(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          onPressed: () {
            Navigator.of(dialogContext).pop();
            unawaited(manager.setReadingFolder(name));
          },
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            minTileHeight: rowHeight,
            minVerticalPadding: 6,
            titleAlignment: ListTileTitleAlignment.center,
            leading: Icon(
              selected == name
                  ? Icons.check_circle_outline
                  : name == localAllFolderLabel
                  ? Icons.folder_copy_outlined
                  : Icons.folder_outlined,
            ),
            title: FavoriteFolderTitle(title, fontSize: fontSize),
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
    ];
    final title = Text("Select a folder".tl);
    if (scroll == null) return SimpleDialog(title: title, children: entries);
    return Column(
      children: [
        ListTile(
          title: title,
          titleTextStyle: Theme.of(dialogContext).textTheme.titleMedium,
          trailing: const CloseButton(),
        ),
        Expanded(
          child: ListView(controller: scroll, children: entries),
        ),
      ],
    );
  }

  if (context.modernTheme != null) {
    showAdaptivePanel<void>(
      context,
      useRootNavigator: true,
      builder: buildSelector,
    );
    return;
  }
  showDialog<void>(
    context: App.rootContext,
    builder: (dialogContext) => buildSelector(dialogContext, null),
  );
}

class ReadingFavoritesMenuButton extends StatefulWidget {
  const ReadingFavoritesMenuButton({super.key, this.allowHistory = true});
  final bool allowHistory;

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
    final resume = appdata.settings['modernHomeResume'] == true;
    return [
      MenuEntry(
        icon: Icons.folder_open,
        text: "Folders".tl,
        onClick: () => showReadingFolderSelector(context),
      ),
      MenuEntry(
        icon: Icons.grid_view,
        text: 'Favorite display mode'.tl,
        onClick: () => showComicDisplayMenu(context),
      ),
      if (context.modernTheme != null &&
          readingFolder != null &&
          widget.allowHistory)
        MenuEntry(
          icon: resume
              ? Icons.visibility_off_outlined
              : Icons.auto_stories_outlined,
          text: (resume ? 'Hide continue reading' : 'Show continue reading').tl,
          onClick: () {
            appdata.settings['modernHomeResume'] = !resume;
            unawaited(appdata.saveData(false));
            if (mounted) setState(() {});
          },
        ),
      if (readingFolder != null && readingFolder != localAllFolderLabel)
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
    if (folder == null) {
      _historyFabController.reset();
      setState(() {
        comics = [];
        isLoading = false;
        loadError = null;
      });
      return;
    }

    final folderCount = manager.folderComics(folder);
    if (folderCount < favoritesAsyncFetchLimit) {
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
      if (folder == null) {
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
      read: FavoriteOpenAction.current.shouldRead(item.type),
      heroID: heroID,
    );
  }

  List<MenuEntry> _buildMenu(Comic c) {
    final item = c as FavoriteItem;
    final folder = manager.readingFolder;
    return [
      if (!FavoriteOpenAction.current.shouldRead(item.type))
        MenuEntry(
          icon: Icons.menu_book_outlined,
          text: 'Read'.tl,
          onClick: () => openComicFromEntry(
            App.mainNavigatorKey?.currentContext ?? context,
            item,
            read: true,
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
      if (folder != null && folder != localAllFolderLabel)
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
    final modern = context.modernTheme != null;
    Widget stateMessage(Widget child) {
      if (!modern) {
        return SliverFillRemaining(hasScrollBody: false, child: child);
      }
      // SmoothCustomScrollView 会在末尾补齐底栏和系统安全区。只用其余高度居中，
      // 长错误消息或放大字体仍可自然撑开并滚动。
      return SliverLayoutBuilder(
        builder: (context, constraints) {
          final available =
              constraints.viewportMainAxisExtent -
              constraints.precedingScrollExtent -
              NavigationInsets.of(context).bottom -
              context.padding.bottom;
          return SliverToBoxAdapter(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: available > 0 ? available : 0,
              ),
              child: child,
            ),
          );
        },
      );
    }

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
      sliverContent = stateMessage(
        Center(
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
      final folder = manager.readingFolder;
      final isFolderUnbound = folder == null;
      final canCreateFolder =
          folder == localAllFolderLabel && manager.folderNames.isEmpty;
      sliverContent = stateMessage(
        Center(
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
                (isFolderUnbound ? "No favorite folder bound" : "No Comics").tl,
                style: TextStyle(
                  fontSize: 16,
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
              if (isFolderUnbound) ...[
                const SizedBox(height: 16),
                Button.outlined(
                  onPressed: () => showReadingFolderSelector(context),
                  child: Text("Select a folder".tl),
                ),
              ] else if (canCreateFolder) ...[
                const SizedBox(height: 16),
                Button.outlined(
                  onPressed: () => newFolder(),
                  child: Text("New Folder".tl),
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
                  if (modern &&
                      !isLoading &&
                      loadError == null &&
                      comics.isNotEmpty &&
                      manager.readingFolder != null)
                    SliverToBoxAdapter(
                      child: _ReadingShelfHeader(
                        folder: manager.readingFolder!,
                        comics: comics,
                        allowHistory: onOpenHistory != null,
                      ),
                    ),
                  sliverContent,
                  if (!modern ||
                      isLoading ||
                      (loadError == null && comics.isNotEmpty))
                    SliverPadding(
                      padding: EdgeInsets.only(
                        bottom:
                            (modern ? 0 : context.padding.bottom) +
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
              builder: (context, visible, child) => Padding(
                padding: EdgeInsets.only(
                  bottom: NavigationInsets.of(context).bottom,
                ),
                child: AnimatedScrollFab(visible: visible, child: child!),
              ),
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

class _ReadingShelfHeader extends StatefulWidget {
  const _ReadingShelfHeader({
    required this.folder,
    required this.comics,
    required this.allowHistory,
  });

  final String folder;
  final List<FavoriteItemWithUpdateInfo> comics;
  final bool allowHistory;

  @override
  State<_ReadingShelfHeader> createState() => _ReadingShelfHeaderState();
}

class _ReadingShelfHeaderState extends State<_ReadingShelfHeader> {
  late int _updates = widget.comics.where((item) => item.hasNewUpdate).length;

  @override
  void didUpdateWidget(_ReadingShelfHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.comics != widget.comics) {
      _updates = widget.comics.where((item) => item.hasNewUpdate).length;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final theme = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: appdata.settings,
      builder: (context, _) {
        final updates = appdata.settings['showUpdateStatusOnTile'] == true
            ? _updates
            : 0;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Column(
            children: [
              if (widget.allowHistory &&
                  appdata.settings['modernHomeResume'] == true)
                _HomeResume(comics: widget.comics),
              Row(
                children: [
                  Expanded(
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton.icon(
                        onPressed: () => showReadingFolderSelector(context),
                        icon: const Icon(Icons.folder_open_rounded, size: 20),
                        label: Text(
                          '${homeFolderTitle(widget.folder)} · ${widget.comics.length}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        style:
                            TextButton.styleFrom(
                              textStyle: theme.titleMedium,
                              foregroundColor: colors.onSurface,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                              ),
                            ).copyWith(
                              overlayColor: context.modernTheme?.buttonOverlay,
                            ),
                      ),
                    ),
                  ),
                  if (updates > 0) ...[
                    const SizedBox(width: 8),
                    Flexible(
                      child: DecoratedBox(
                        decoration: ShapeDecoration(
                          color: colors.primaryContainer,
                          shape: const StadiumBorder(),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          child: Text(
                            '@c updates'.tlParams({'c': updates}),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.labelMedium?.copyWith(
                              color: colors.onPrimaryContainer,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

class _HomeResume extends StatefulWidget {
  const _HomeResume({required this.comics});
  final List<FavoriteItemWithUpdateInfo> comics;

  @override
  State<_HomeResume> createState() => _HomeResumeState();
}

class _HomeResumeState extends State<_HomeResume> {
  final _history = HistoryManager();
  List<(History, FavoriteItemWithUpdateInfo)> _recent = const [];
  bool _active = false;

  @override
  void initState() {
    super.initState();
    _history.addListener(_onHistory);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active =
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) != false;
    if (active && !_active) _refresh();
    _active = active;
  }

  @override
  void didUpdateWidget(_HomeResume oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_active && widget.comics != oldWidget.comics) _refresh();
  }

  void _onHistory() {
    if (_active) setState(_refresh);
  }

  @override
  void dispose() {
    _history.removeListener(_onHistory);
    super.dispose();
  }

  void _refresh() {
    // 只在书架或阅读记录变化时匹配，主题渐变时不重复遍历整份收藏。
    final recent = _history.isInitialized
        ? _history.getRecent()
        : const <History>[];
    final candidates = {
      for (final item in recent)
        if (item.hasReadingProgress) (item.type, item.id),
    };
    final matches = {
      if (candidates.isNotEmpty)
        for (final item in widget.comics)
          if (candidates.contains((item.type, item.id)))
            (item.type, item.id): item,
    };
    _recent = [
      for (final h in recent)
        if (matches[(h.type, h.id)] case final item?) (h, item),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final filter = comicKeywordFilter();
    final visible = _recent
        .where((entry) => matchComicKeyword(entry.$2, filter: filter) == null)
        .firstOrNull;
    if (visible == null) return const SizedBox.shrink();
    final (record, item) = visible;
    final image = comicTileImageProvider(item);
    final colors = context.colorScheme;
    final text = Theme.of(context).textTheme;
    final total = record.maxPage;
    final radius = BorderRadius.circular(context.modernTheme!.panelRadius);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: ModernPress(
        child: Material(
          color: colors.surfaceContainerLow,
          borderRadius: radius,
          clipBehavior: Clip.antiAlias,
          child: ClickInkWell(
            onTap: () => openComicFromEntry(
              App.mainNavigatorKey?.currentContext ?? context,
              item,
              read: true,
            ),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  Container(
                    width: 62,
                    height: 86,
                    clipBehavior: Clip.antiAlias,
                    decoration: modernComicCoverDecoration(context),
                    child: image == null
                        ? const Icon(Icons.book_outlined)
                        : AnimatedImage(
                            image: image,
                            fit: BoxFit.cover,
                            cacheWidth: comicCoverCacheWidth(
                              MediaQuery.devicePixelRatioOf(context),
                            ),
                          ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Continue reading'.tl,
                          style: text.labelMedium?.copyWith(
                            color: colors.primary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          item.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: text.titleMedium,
                        ),
                        Text(
                          record.progressDescription(
                            showTotals: true,
                            compact: true,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: text.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                        if (total != null &&
                            total >= record.page &&
                            record.page > 0) ...[
                          const SizedBox(height: 8),
                          LinearProgressIndicator(
                            value: record.page / total,
                            borderRadius: BorderRadius.circular(4),
                            stopIndicatorRadius: 0,
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  CircleAvatar(
                    backgroundColor: colors.primary,
                    foregroundColor: colors.onPrimary,
                    child: const Icon(Icons.play_arrow_rounded),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
