import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/routing/comic_source_switch.dart';
import 'package:venera_plus/features/comic_details/comic_details.dart';
import 'package:venera_plus/features/comic_details/archive_download.dart';
import 'package:venera_plus/features/comic_details/comments_page.dart';
import 'package:venera_plus/features/comic_details/cover_viewer.dart';
import 'package:venera_plus/features/comic_details/favorite.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/features/search/search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/file_type.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/network/cache.dart';
import 'package:venera_plus/routing/comic_navigation.dart';
import 'package:venera_plus/routing/page_jump_target.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';

abstract mixin class ComicPageActions {
  BuildContext get context;
  void update();

  Future<void> refreshDetails({bool coverOnly = false});

  @protected
  void refreshCachedRemoteDetails();

  @protected
  bool get isUpdatingRemoteDetails =>
      _isUpdatingCover || _isRetryingMetadataScrape;

  LocalComic? get localComic;

  bool get isRemoteLibraryComic =>
      localComic == null &&
      (RemoteLibraryEngines.find(comic.sourceKey) != null ||
          comic.sourceKey == RemoteLibrarySource.sourceKey);

  bool get hasRemoteCustomCover =>
      isRemoteLibraryComic &&
      comic.cover.trim().isNotEmpty &&
      _hasRemoteCustomCover(comic, comic.cover);

  bool _hasRemoteCustomCover(ComicDetails target, String cover) {
    final engine = RemoteLibraryEngines.find(target.sourceKey);
    return engine?.hasCustomCover(target.id, cover) ??
        (target.sourceKey == RemoteLibrarySource.sourceKey &&
            RemoteLibrarySource.hasCustomCover(target.id, cover));
  }

  bool _isUpdatingCover = false;

  Future<ComicCoverUpdate?> replaceRemoteCover() =>
      _updateRemoteCover(restore: false);

  Future<ComicCoverUpdate?> restoreRemoteDefaultCover() =>
      _updateRemoteCover(restore: true);

  Future<ComicCoverUpdate?> _updateRemoteCover({required bool restore}) async {
    if (_isUpdatingCover || !isRemoteLibraryComic) return null;
    final target = comic;
    final engine = RemoteLibraryEngines.find(target.sourceKey);
    final pageContext = context;
    final rootContext = App.rootContext;
    final errorMessage = restore
        ? 'Could not restore default cover. @error'
        : 'Could not replace cover. @error';
    LoadingDialogController? loading;
    var coverChanged = false;
    _isUpdatingCover = true;
    try {
      Uint8List? bytes;
      final Res<RemoteLibraryCoverUpdateResult> response;
      if (restore) {
        var confirmed = false;
        await showConfirmDialog(
          context: rootContext,
          title: 'Restore default cover'.tl,
          content:
              'This will delete the custom cover files in the cloud and restore the default cover.'
                  .tl,
          onConfirm: () => confirmed = true,
        );
        if (!confirmed || !pageContext.mounted || !rootContext.mounted) {
          return null;
        }
        loading = showLoadingDialog(
          rootContext,
          barrierDismissible: false,
          allowCancel: false,
          message: 'Restoring default cover...'.tl,
        );
        response =
            await (engine?.restoreDefaultCover(target.id) ??
                RemoteLibrarySource.restoreDefaultCover(target.id));
      } else {
        final file = await selectFile(
          ext: comicImageExtensions.toList(),
          mimeType: 'image/*',
          allowUnknownExtension: true,
        );
        if (file == null || !pageContext.mounted || !rootContext.mounted) {
          return null;
        }
        bytes = await file.readAsBytes();
        if (!pageContext.mounted || !rootContext.mounted) return null;
        final fileType = detectFileType(bytes);
        final detectedExtension = fileType.ext.substring(1).toLowerCase();
        if (bytes.isEmpty ||
            !fileType.mime.startsWith('image/') ||
            !comicImageExtensions.contains(detectedExtension)) {
          rootContext.showMessage(message: 'Select a supported image file.'.tl);
          return null;
        }
        final selectedExtension = comicFileExtension(file.name);
        final extension =
            comicImageExtensions.contains(selectedExtension) &&
                FileType.fromExtension(selectedExtension).mime == fileType.mime
            ? selectedExtension
            : detectedExtension;
        loading = showLoadingDialog(
          rootContext,
          barrierDismissible: false,
          allowCancel: false,
          message: 'Uploading cover...'.tl,
        );
        response =
            await (engine?.replaceCover(
                  target.id,
                  localPath: file.path,
                  extension: extension,
                ) ??
                RemoteLibrarySource.replaceCover(
                  target.id,
                  localPath: file.path,
                  extension: extension,
                ));
      }

      if (response.error) {
        if (rootContext.mounted) {
          rootContext.showMessage(
            message: errorMessage.tlParams({
              'error': (response.errorMessage ?? 'Error').tl,
            }),
          );
        }
        return null;
      }
      final result = response.data;
      coverChanged = result.changed;
      if (result.changed || result.previousCover != result.cover) {
        await _syncRemoteCover(target, result, bytes);
      }
      if (pageContext.mounted) await refreshDetails(coverOnly: true);
      if (rootContext.mounted) {
        final message = switch (result) {
          RemoteLibraryCoverUpdateResult(changed: false) =>
            'Already using default cover'.tl,
          _ when restore => 'Default cover restored'.tl,
          RemoteLibraryCoverUpdateResult(failedOldCoverRemovals: final files)
              when files.isNotEmpty =>
            'Cover updated, but some old cover files could not be deleted (@files).'
                .tlParams({'files': files.join(', ')}),
          _ => 'Cover updated'.tl,
        };
        rootContext.showMessage(message: message);
      }
      return (
        imageProvider: result.cover.isEmpty
            ? null
            : CachedImageProvider(
                result.cover,
                sourceKey: target.sourceKey,
                cid: target.id,
              ),
        hasCustomCover: _hasRemoteCustomCover(target, result.cover),
      );
    } catch (error, stackTrace) {
      Log.error('Remote Library cover update', error, stackTrace);
      if (rootContext.mounted) {
        final message = coverChanged
            ? 'The cloud cover changed, but the local update failed. @error'
            : errorMessage;
        rootContext.showMessage(message: message.tlParams({'error': error}));
      }
      return null;
    } finally {
      loading?.close();
      _isUpdatingCover = false;
      refreshCachedRemoteDetails();
    }
  }

  Future<void> _syncRemoteCover(
    ComicDetails target,
    RemoteLibraryCoverUpdateResult result,
    Uint8List? bytes,
  ) async {
    final sourceKey = target.sourceKey;
    final id = target.id;
    final cache = CacheManager();
    final imageCache = PaintingBinding.instance.imageCache;
    final paths = result.invalidatedCoverPaths
        .where((path) => path.trim().isNotEmpty)
        .toSet();
    List<String> cacheKeys(String path) => [
      '$path@$sourceKey@$id',
      '$path@$sourceKey',
    ];

    for (final path in paths) {
      for (final key in cacheKeys(path)) {
        await cache.delete(key);
      }
    }
    if (bytes != null && result.cover.isNotEmpty) {
      for (final key in cacheKeys(result.cover)) {
        await cache.writeCache(key, bytes);
      }
    }
    NetworkCacheManager().clear();
    for (final path in paths) {
      imageCache.evict(
        CachedImageProvider(path, sourceKey: sourceKey, cid: id),
      );
      imageCache.evict(CachedImageProvider(path, sourceKey: sourceKey));
    }

    final histories = HistoryManager();
    final history = histories.find(id, target.comicType);
    if (history != null) {
      imageCache.evict(HistoryImageProvider(history));
      await histories.updateCover(history, result.cover);
    }
    LocalFavoritesManager().updateCover(id, target.comicType, result.cover);
  }

  bool _isRetryingMetadataScrape = false;

  Future<void> retryMetadataScrape() async {
    if (_isRetryingMetadataScrape) return;
    final pageContext = context;
    if (!BangumiService().isConnected) {
      App.rootContext.showMessage(
        message: 'Connect Bangumi in Settings first'.tl,
      );
      return;
    }
    _isRetryingMetadataScrape = true;
    final loadingController = showLoadingDialog(
      App.rootContext,
      barrierDismissible: false,
      allowCancel: false,
      message: 'Rescraping metadata...'.tl,
    );
    try {
      final local = localComic;
      final Res<RemoteLibraryMetadataScrapeResult> res;
      if (local != null) {
        res = Res(await LocalComicMetadata.rescrape(local));
      } else {
        final engine = RemoteLibraryEngines.find(comic.sourceKey);
        res =
            await (engine?.retryMetadataScrape(comic.id) ??
                RemoteLibrarySource.retryMetadataScrape(comic.id));
      }
      if (!pageContext.mounted) return;
      if (res.error) {
        App.rootContext.showMessage(message: (res.errorMessage ?? 'Error').tl);
      } else {
        switch (res.data) {
          case RemoteLibraryMetadataScrapeResult.matched:
            if (local == null) {
              await refreshDetails();
            } else {
              App.rootContext.showMessage(message: 'Local metadata updated'.tl);
            }
            break;
          case RemoteLibraryMetadataScrapeResult.noMatch:
            App.rootContext.showMessage(message: 'No match found'.tl);
            break;
          case RemoteLibraryMetadataScrapeResult.notNeeded:
            App.rootContext.showMessage(
              message:
                  'Existing metadata does not need automatic scraping. Use manual binding to adjust.'
                      .tl,
            );
            break;
        }
      }
    } catch (error, stackTrace) {
      Log.error('Comic metadata', error, stackTrace);
      if (pageContext.mounted) {
        App.rootContext.showMessage(message: error.toString().tl);
      }
    } finally {
      loadingController.close();
      _isRetryingMetadataScrape = false;
      refreshCachedRemoteDetails();
    }
  }

  ComicDetails get comic;

  ComicSource? get comicSource =>
      localComic == null ? ComicSource.find(comic.sourceKey) : null;

  History? get history;

  bool isLiking = false;

  bool isLiked = false;

  void likeOrUnlike() async {
    final like = comicSource?.likeOrUnlikeComic;
    if (isLiking || like == null) return;
    isLiking = true;
    update();
    var res = await like(comic.id, isLiked);
    if (res.error) {
      App.rootContext.showMessage(message: res.errorMessage!);
    } else {
      isLiked = !isLiked;
    }
    isLiking = false;
    update();
  }

  /// whether the comic is added to local favorite
  bool isAddToLocalFav = false;

  /// whether the comic is favorite on the server
  bool isFavorite = false;

  FavoriteItem _toFavoriteItem() {
    return FavoriteItem(
      id: comic.id,
      name: comic.title,
      coverPath: comic.cover,
      author: comic.subTitle ?? comic.uploader ?? '',
      type: comic.comicType,
      tags: comic.plainTags,
    );
  }

  ComicUpdateSnapshot? _favoriteUpdateSnapshot() {
    if (localComic case final local? when local.comicType != ComicType.local) {
      return null;
    }
    return ComicUpdateSnapshot.fromChapters(
      comic.chapters?.toJson(),
      updateTime: comic.findUpdateTime(),
      maxPage: comic.maxPage,
      chapterPageCounts: comic.chapterPageCounts,
    );
  }

  void openFavPanel() {
    final pageContext = context;
    final updateSnapshot = _favoriteUpdateSnapshot();
    showSideBar(
      App.rootContext,
      ComicFavoritePanel(
        cid: comic.id,
        type: comic.comicType,
        allowNetwork: localComic == null,
        isFavorite: isFavorite,
        onFavorite: (local, network) {
          if (!pageContext.mounted) return;
          if (network != null) {
            isFavorite = network;
            if (network && updateSnapshot != null) {
              final manager = LocalFavoritesManager();
              manager.saveUpdateState(
                comic.id,
                comic.comicType,
                manager
                    .getUpdateState(comic.id, comic.comicType)
                    .observe(updateSnapshot)
                    .state,
              );
            }
          }
          if (local != null) {
            isAddToLocalFav = local;
          }
          update();
        },
        favoriteItem: _toFavoriteItem(),
        updateSnapshot: updateSnapshot,
      ),
    );
  }

  bool _switchingSource = false;

  Future<void> changeSource() async {
    if (_switchingSource) return;
    _switchingSource = true;
    try {
      final selected = await switchComicSource(
        context,
        id: comic.id,
        sourceKey: comic.sourceKey,
        title: comic.title,
      );
      if (selected != null && context.mounted) {
        replaceSourcePage(selected);
      }
    } finally {
      _switchingSource = false;
    }
  }

  void replaceSourcePage(ComicDetails selected, {bool read = false}) {
    context.toReplacement(
      () => ComicPage(
        id: selected.id,
        sourceKey: selected.sourceKey,
        title: selected.title,
        cover: selected.cover,
        continueReading: read,
      ),
    );
  }

  void openBangumiProgress() {
    if (localComic case final local? when local.comicType == ComicType.local) {
      showLocalBangumiProgress(App.rootContext, local, history: history);
      return;
    }
    showSideBar(
      App.rootContext,
      BangumiProgressPanel(
        sourceKey: comic.sourceKey,
        comicId: comic.id,
        comicTitle: comic.title,
        initialSubjectId: int.tryParse(comic.externalIds['bangumi'] ?? ''),
        chapters: comic.chapters,
        history: history,
      ),
    );
  }

  void quickFavorite() {
    var folder = appdata.settings['quickFavorite'];
    if (folder is! String) {
      return;
    }
    LocalFavoritesManager().addComic(
      folder,
      _toFavoriteItem(),
      null,
      _favoriteUpdateSnapshot(),
    );
    isAddToLocalFav = true;
    update();
    App.rootContext.showMessage(
      message: "Added to @folder".tlParams({"folder": folder}),
    );
  }

  void share() {
    var text = comic.title;
    if (comic.url != null) {
      text += '\n${comic.url}';
    }
    Share.shareText(text);
  }

  /// read the comic
  ///
  /// [ep] the episode number, start from 1
  ///
  /// [page] the page number, start from 1
  ///
  /// [group] the chapter group number, start from 1
  void read([int? ep, int? page, int? group]) {
    if (localComic case final local?) {
      openLocalComicReader(local, chapter: ep, page: page, group: group);
      return;
    }
    final currentHistory =
        HistoryManager().find(comic.id, comic.comicType) ??
        History.fromModel(model: comic, ep: 0, page: 0);
    final hasExplicitTarget = ep != null || page != null || group != null;
    final updateSnapshot = ComicUpdateSnapshot.fromChapters(
      comic.chapters?.toJson(),
      updateTime: comic.findUpdateTime(),
      maxPage: comic.maxPage,
      chapterPageCounts: comic.chapterPageCounts,
    );
    App.rootContext
        .to<ComicDetails>(
          () => Reader(
            returnSourceChanges: true,
            type: comic.comicType,
            cid: comic.id,
            name: comic.title,
            chapters: comic.chapters,
            initialChapter: ep,
            initialPage: page,
            initialChapterGroup: group,
            initialNavigationSource: hasExplicitTarget
                ? ReadingNavigationSource.userSeek
                : ReadingNavigationSource.restore,
            history: currentHistory,
            author: comic.findAuthor() ?? '',
            tags: comic.plainTags,
            updateSnapshot: updateSnapshot,
          ),
        )
        .then((selected) {
          if (!context.mounted) return;
          if (selected != null) {
            replaceSourcePage(selected, read: true);
          } else {
            onReadEnd();
          }
        });
  }

  void continueRead() {
    read();
  }

  void onReadEnd();

  void download() async {
    final source = comicSource;
    if (source == null) return;
    final pageContext = context;
    if (isRemoteLibraryComic) {
      await downloadComicChapters(App.rootContext, comic);
      if (pageContext.mounted) update();
      return;
    }
    if (LocalManager().isDownloading(comic.id, comic.comicType)) {
      App.rootContext.showMessage(message: "The comic is downloading".tl);
      return;
    }
    if (comic.chapters == null &&
        LocalManager().isDownloaded(comic.id, comic.comicType, 0)) {
      App.rootContext.showMessage(message: "The comic is downloaded".tl);
      return;
    }

    final archiveDownloader = source.archiveDownloader;
    if (archiveDownloader != null) {
      bool useNormalDownload = false;
      List<ArchiveInfo>? archives;
      int selected = -1;
      bool isLoading = false;
      bool isGettingLink = false;
      String? archiveLoadError;
      await showDialog(
        context: App.rootContext,
        builder: (context) {
          return StatefulBuilder(
            builder: (context, setState) {
              Future<void> loadArchives() async {
                if (isLoading) return;
                isLoading = true;
                archives = null;
                archiveLoadError = null;
                selected = -1;
                setState(() {});
                final value = await loadArchiveOptions(
                  archiveDownloader,
                  comic.id,
                );
                if (value.success) {
                  archives = value.dataOrNull ?? [];
                  if (archives!.isEmpty) {
                    archiveLoadError = "No archive options available".tl;
                  }
                } else {
                  archives = [];
                  archiveLoadError =
                      (value.errorMessage ?? "Failed to load archive options")
                          .tl;
                }
                isLoading = false;
                if (context.mounted) {
                  setState(() {});
                }
              }

              return ContentDialog(
                title: "Download".tl,
                content: RadioGroup<int>(
                  groupValue: selected,
                  onChanged: (v) {
                    setState(() {
                      selected = v ?? selected;
                    });
                  },
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      RadioListTile<int>(value: -1, title: Text("Normal".tl)),
                      ExpansionTile(
                        title: Text("Archive".tl),
                        shape: const RoundedRectangleBorder(
                          borderRadius: BorderRadius.zero,
                        ),
                        collapsedShape: const RoundedRectangleBorder(
                          borderRadius: BorderRadius.zero,
                        ),
                        onExpansionChanged: (b) {
                          if (b &&
                              (archives == null || archiveLoadError != null)) {
                            loadArchives();
                          }
                        },
                        children: [
                          if (archives == null)
                            const ListLoadingIndicator().toCenter()
                          else if (archiveLoadError != null)
                            Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                ListTile(title: Text(archiveLoadError!)),
                                Button.text(
                                  onPressed: loadArchives,
                                  child: Text("Retry".tl),
                                ),
                              ],
                            )
                          else
                            for (int i = 0; i < archives!.length; i++)
                              RadioListTile<int>(
                                value: i,
                                title: Text(archives![i].title),
                                subtitle: Text(archives![i].description),
                              ),
                        ],
                      ),
                    ],
                  ),
                ),
                actions: [
                  Button.filled(
                    isLoading: isGettingLink,
                    onPressed: () async {
                      if (selected == -1) {
                        useNormalDownload = true;
                        context.pop();
                        return;
                      }
                      setState(() {
                        isGettingLink = true;
                      });
                      if (archives == null ||
                          selected < 0 ||
                          selected >= archives!.length) {
                        App.rootContext.showMessage(
                          message: "Select an archive option".tl,
                        );
                      } else {
                        final res = await loadArchiveDownloadLink(
                          archiveDownloader,
                          comic.id,
                          archives![selected].id,
                        );
                        if (res.error) {
                          App.rootContext.showMessage(
                            message: (res.errorMessage ?? "Error").tl,
                          );
                        } else if (context.mounted) {
                          LocalManager().addTask(
                            ArchiveDownloadTask(res.data, comic),
                          );
                          App.rootContext.showMessage(
                            message: "Download started".tl,
                          );
                          context.pop();
                        }
                      }
                      if (context.mounted) {
                        isGettingLink = false;
                        setState(() {});
                      }
                    },
                    child: Text("Confirm".tl),
                  ),
                ],
              );
            },
          );
        },
      );
      if (!useNormalDownload) {
        return;
      }
    }

    await downloadComicChapters(App.rootContext, comic);
    if (pageContext.mounted) update();
  }

  void onTapTag(String tag, String namespace) {
    searchTargetForTag(tag, namespace)?.jump(context);
  }

  PageJumpTarget? searchTargetForTag(String tag, String namespace) {
    return localComic != null
        ? resolveSearchShortcut(_shortcutForTag(tag, namespace))
        : comicSource?.handleClickTagEvent?.call(namespace, tag);
  }

  SearchShortcut _shortcutForTag(String tag, String namespace) =>
      SearchShortcut(
        kind: isAuthorNamespace(namespace)
            ? SearchShortcutKind.author
            : SearchShortcutKind.tag,
        sourceKey: localComic == null ? comic.sourceKey : localSearchTargetKey,
        namespace: namespace,
        value: tag,
      );

  void showTagMenu(
    String tag,
    String namespace,
    BuildContext tagContext, {
    Offset? location,
  }) {
    if (location == null) {
      final renderBox = tagContext.findRenderObject() as RenderBox;
      final offset = renderBox.localToGlobal(Offset.zero);
      location = Offset(
        offset.dx + renderBox.size.width / 2 - 121,
        offset.dy + renderBox.size.height - 8,
      );
    }

    final target = searchTargetForTag(tag, namespace);
    final entries = [
      if (target != null)
        MenuEntry(
          icon: Icons.remove_red_eye,
          text: 'View'.tl,
          onClick: () => target.jump(context),
        ),
      MenuEntry(
        icon: Icons.copy,
        text: 'Copy'.tl,
        onClick: () {
          Clipboard.setData(ClipboardData(text: tag));
          tagContext.showMessage(message: 'Copied'.tl);
        },
      ),
    ];
    if (target != null) {
      final shortcut = _shortcutForTag(tag, namespace);
      final manager = SearchShortcutManager.instance;
      final saved = manager.contains(shortcut);
      entries.add(
        MenuEntry(
          icon: saved ? Icons.bookmark_remove : Icons.bookmark_add,
          text: saved
              ? (shortcut.isAuthor
                    ? 'Unfavorite author'.tl
                    : 'Remove tag shortcut'.tl)
              : (shortcut.isAuthor
                    ? 'Favorite author'.tl
                    : 'Save tag shortcut'.tl),
          onClick: () {
            manager.toggle(shortcut);
            tagContext.showMessage(
              message: saved
                  ? 'Search shortcut removed'.tl
                  : 'Search shortcut saved'.tl,
            );
          },
        ),
      );
    }
    showMenuX(tagContext, location, entries);
  }

  void showMoreActions() {
    final pageContext = context;
    final menuContext = App.rootContext;
    final local = localComic;
    final location = Offset(
      menuContext.width - 16,
      menuContext.padding.top + 52,
    );
    showMenuX(menuContext, location, [
      if (local == null)
        MenuEntry(
          icon: Icons.swap_horiz,
          text: 'Switch source'.tl,
          onClick: changeSource,
        ),
      if (local != null) ...[
        if (local.comicType == ComicType.local) ...[
          MenuEntry(
            icon: Icons.auto_awesome,
            text: 'Rescrape metadata'.tl,
            onClick: retryMetadataScrape,
          ),
          MenuEntry(
            icon: Icons.sell_outlined,
            text: 'Match Bangumi metadata'.tl,
            onClick: () => showLocalBangumiTagMatch(pageContext, local),
          ),
        ],
        MenuEntry(
          icon: Icons.folder_open,
          text: 'Open Folder'.tl,
          onClick: () => openComicFolder(local),
        ),
        MenuEntry(
          icon: Icons.delete_outline,
          text: 'Delete'.tl,
          onClick: () async {
            final deleted = await deleteLocalComics([
              local,
            ], isCurrent: () => pageContext.mounted);
            if (deleted && pageContext.mounted) pageContext.pop();
          },
        ),
      ],
      if (isRemoteLibraryComic) ...[
        MenuEntry(
          icon: Icons.auto_awesome,
          text: 'Rescrape metadata'.tl,
          onClick: retryMetadataScrape,
        ),
        MenuEntry(
          icon: Icons.add_photo_alternate_outlined,
          text: 'Replace cover'.tl,
          onClick: replaceRemoteCover,
        ),
        if (hasRemoteCustomCover)
          MenuEntry(
            icon: Icons.restore,
            text: 'Restore default cover'.tl,
            onClick: restoreRemoteDefaultCover,
          ),
      ],
      MenuEntry(icon: Icons.share, text: 'Share'.tl, onClick: share),
      MenuEntry(
        icon: Icons.copy,
        text: "Copy Title".tl,
        onClick: () {
          Clipboard.setData(ClipboardData(text: comic.title));
          menuContext.showMessage(message: "Copied".tl);
        },
      ),
      MenuEntry(
        icon: Icons.copy_rounded,
        text: "Copy ID".tl,
        onClick: () {
          Clipboard.setData(ClipboardData(text: comic.id));
          menuContext.showMessage(message: "Copied".tl);
        },
      ),
      if (comic.url != null)
        MenuEntry(
          icon: Icons.link,
          text: "Copy URL".tl,
          onClick: () {
            Clipboard.setData(ClipboardData(text: comic.url!));
            menuContext.showMessage(message: "Copied".tl);
          },
        ),
      if (comic.url != null)
        MenuEntry(
          icon: Icons.open_in_browser,
          text: "Open in Browser".tl,
          onClick: () {
            launchUrlString(comic.url!);
          },
        ),
    ]);
  }

  void showComments() {
    final source = comicSource;
    if (source == null) return;
    showSideBar(App.rootContext, CommentsPage(data: comic, source: source));
  }

  void starRating() {
    final source = comicSource;
    final rate = source?.starRatingFunc;
    if (rate == null || !source!.isLogged) {
      return;
    }
    var rating = 1.0;
    var isLoading = false;
    showDialog(
      context: App.rootContext,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setState) => SimpleDialog(
          title: Text("Rating".tl),
          alignment: Alignment.center,
          children: [
            SizedBox(
              height: 100,
              child: Center(
                child: SizedBox(
                  width: 210,
                  child: Column(
                    children: [
                      const SizedBox(height: 10),
                      RatingWidget(
                        padding: 2,
                        onRatingUpdate: (value) => rating = value,
                        value: rating,
                        selectable: true,
                        size: 40,
                      ),
                      const Spacer(),
                      Button.filled(
                        isLoading: isLoading,
                        onPressed: () {
                          setState(() {
                            isLoading = true;
                          });
                          rate(comic.id, rating.round()).then((value) {
                            if (value.success) {
                              App.rootContext.showMessage(
                                message: "Success".tl,
                              );
                              Navigator.of(dialogContext).pop();
                            } else {
                              App.rootContext.showMessage(
                                message: value.errorMessage!,
                              );
                              setState(() {
                                isLoading = false;
                              });
                            }
                          });
                        },
                        child: Text("Submit".tl),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
