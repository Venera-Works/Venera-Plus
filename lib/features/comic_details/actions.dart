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
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/file_type.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'package:venera_plus/foundation/image_provider/cover_image_cache.dart';
import 'package:venera_plus/foundation/image_provider/thumbnail_cache_version.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/network/cache.dart';
import 'package:venera_plus/network/request_scope.dart';
import 'package:venera_plus/routing/comic_navigation.dart';
import 'package:venera_plus/routing/page_jump_target.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';

abstract mixin class ComicPageActions {
  BuildContext get context;
  void update();

  Future<void> refreshDetails({bool coverOnly = false});

  void applyRemoteCoverUpdate({String? cover, ComicDetails? details});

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

  Future<ComicCoverUpdate?> refreshRemoteCover() async {
    if (_isUpdatingCover || !isRemoteLibraryComic) return null;
    final target = comic;
    final engine = RemoteLibraryEngines.find(target.sourceKey);
    final pageContext = context;
    final rootContext = App.rootContext;
    _isUpdatingCover = true;
    try {
      final response =
          await (engine?.loadComicInfo(target.id, forceRefresh: true) ??
              RemoteLibrarySource.loadComicInfo(target.id, forceRefresh: true));
      if (response.error) {
        if (pageContext.mounted && rootContext.mounted) {
          rootContext.showMessage(
            message: (response.errorMessage ?? 'Error').tl,
          );
        }
        return null;
      }
      final updated = response.data;
      if (updated.cover != target.cover) {
        await _syncRemoteCoverRecords(target, updated.cover);
      }
      if (pageContext.mounted) {
        applyRemoteCoverUpdate(details: updated);
      }
      return (
        imageProvider: updated.cover.trim().isEmpty
            ? null
            : CachedImageProvider(
                updated.cover,
                sourceKey: updated.sourceKey,
                cid: updated.id,
              ),
        hasCustomCover: _hasRemoteCustomCover(updated, updated.cover),
        kind: ComicCoverUpdateKind.confirmed,
      );
    } catch (error, stackTrace) {
      Log.error('Remote Library cover refresh', error, stackTrace);
      if (pageContext.mounted && rootContext.mounted) {
        rootContext.showMessage(message: error.toString());
      }
      return null;
    } finally {
      _isUpdatingCover = false;
      refreshCachedRemoteDetails();
    }
  }

  Future<ComicCoverUpdate?> _updateRemoteCover({required bool restore}) async {
    if (_isUpdatingCover || !isRemoteLibraryComic) return null;
    final target = comic;
    final cacheUpdate = ThumbnailCacheUpdate(target.sourceKey);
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
            await (engine?.restoreDefaultCover(
                  target.id,
                  onCoverPaths: cacheUpdate.include,
                ) ??
                RemoteLibrarySource.restoreDefaultCover(
                  target.id,
                  onCoverPaths: cacheUpdate.include,
                ));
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
                  onCoverPaths: cacheUpdate.include,
                ) ??
                RemoteLibrarySource.replaceCover(
                  target.id,
                  localPath: file.path,
                  extension: extension,
                  onCoverPaths: cacheUpdate.include,
                ));
      }

      if (response.error) {
        final failure = response.subData is RemoteLibraryCoverUpdateFailure
            ? response.subData as RemoteLibraryCoverUpdateFailure
            : const RemoteLibraryCoverUpdateFailure.uncertain();
        switch (failure.kind) {
          case RemoteLibraryCoverUpdateFailureKind.remoteUnchanged:
            final restoringCover = cacheUpdate.owns(target.cover);
            cacheUpdate.rollback();
            if (restoringCover && pageContext.mounted) applyRemoteCoverUpdate();
            if (pageContext.mounted && rootContext.mounted) {
              rootContext.showMessage(
                message: errorMessage.tlParams({
                  'error': (response.errorMessage ?? 'Error').tl,
                }),
              );
            }
            if (!restoringCover) return null;
            return (
              imageProvider: null,
              hasCustomCover: _hasRemoteCustomCover(target, target.cover),
              kind: ComicCoverUpdateKind.rolledBack,
            );
          case RemoteLibraryCoverUpdateFailureKind.uploadedButRefreshFailed:
            final confirmedCover = failure.cover!;
            coverChanged = true;
            await _publishRemoteCoverCache(
              cacheUpdate,
              target.id,
              cover: confirmedCover,
              bytes: bytes,
            );
            if (cacheUpdate.owns(confirmedCover)) {
              await _syncRemoteCoverRecords(target, confirmedCover);
            }
            if (pageContext.mounted) {
              applyRemoteCoverUpdate(cover: confirmedCover);
            }
            if (pageContext.mounted && rootContext.mounted) {
              rootContext.showMessage(
                message: errorMessage.tlParams({
                  'error': (response.errorMessage ?? 'Error').tl,
                }),
              );
            }
            return (
              imageProvider: CachedImageProvider(
                confirmedCover,
                sourceKey: target.sourceKey,
                cid: target.id,
              ),
              hasCustomCover: _hasRemoteCustomCover(target, confirmedCover),
              kind: ComicCoverUpdateKind.confirmed,
            );
          case RemoteLibraryCoverUpdateFailureKind.uncertain:
            await _publishRemoteCoverCache(cacheUpdate, target.id);
            if (pageContext.mounted) {
              applyRemoteCoverUpdate();
            }
            if (pageContext.mounted && rootContext.mounted) {
              rootContext.showMessage(
                message: errorMessage.tlParams({
                  'error': (response.errorMessage ?? 'Error').tl,
                }),
              );
            }
            return (
              imageProvider: null,
              hasCustomCover: _hasRemoteCustomCover(target, target.cover),
              kind: ComicCoverUpdateKind.uncertain,
            );
        }
      }
      final result = response.data;
      coverChanged = result.changed;
      if (result.changed || result.previousCover != result.cover) {
        await _publishRemoteCoverCache(
          cacheUpdate,
          target.id,
          cover: result.cover,
          bytes: bytes,
        );
        if (result.cover.isEmpty || cacheUpdate.owns(result.cover)) {
          await _syncRemoteCoverRecords(target, result.cover);
        }
      } else {
        cacheUpdate.finish();
      }
      if (pageContext.mounted) await refreshDetails(coverOnly: true);
      if (pageContext.mounted && rootContext.mounted) {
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
        kind: ComicCoverUpdateKind.confirmed,
      );
    } catch (error, stackTrace) {
      Log.error('Remote Library cover update', error, stackTrace);
      if (pageContext.mounted && rootContext.mounted) {
        final message = coverChanged
            ? 'The cloud cover changed, but the local update failed. @error'
            : errorMessage;
        rootContext.showMessage(message: message.tlParams({'error': error}));
      }
      return null;
    } finally {
      cacheUpdate.finish();
      loading?.close();
      _isUpdatingCover = false;
      refreshCachedRemoteDetails();
    }
  }

  Future<void> _publishRemoteCoverCache(
    ThumbnailCacheUpdate update,
    String id, {
    String? cover,
    Uint8List? bytes,
  }) async {
    final sourceKey = update.sourceKey;
    if (update.previousVersions.isEmpty) {
      update.finish();
      return;
    }
    final cache = CacheManager();
    for (final entry in update.previousVersions) {
      final path = entry.key;
      for (final cid in [id, null]) {
        await evictComicCover(
          CachedImageProvider(
            path,
            sourceKey: sourceKey,
            cid: cid,
            version: entry.value,
          ),
        );
        await CachedImageProvider.evictFallbackVariants(
          url: path,
          sourceKey: sourceKey,
          cid: cid,
          version: entry.value,
        );
        if (update.owns(path)) {
          await cache.delete(
            ThumbnailCacheVersion.diskKey(path, sourceKey, cid),
          );
        }
      }
    }
    if (bytes != null && cover != null && cover.isNotEmpty) {
      for (final cid in [id, null]) {
        if (!update.owns(cover)) break;
        await cache.writeCache(
          ThumbnailCacheVersion.diskKey(cover, sourceKey, cid),
          bytes,
        );
      }
    }
    NetworkCacheManager().clear();
    update.finish();
  }

  Future<void> _syncRemoteCoverRecords(
    ComicDetails target,
    String cover,
  ) async {
    final id = target.id;
    final histories = HistoryManager();
    final history = histories.find(id, target.comicType);
    if (history != null) {
      await evictComicCover(HistoryImageProvider(history));
      await histories.updateCover(history, cover);
    }
    LocalFavoritesManager().updateCover(id, target.comicType, cover);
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
    final scope = RequestScope();
    final loadingController = showLoadingDialog(
      App.rootContext,
      barrierDismissible: false,
      onCancel: scope.cancel,
      message: 'Rescraping metadata...'.tl,
    );
    try {
      final local = localComic;
      final res = await scope.run(() async {
        if (local != null) {
          return Res(await LocalComicMetadata.rescrape(local));
        }
        final engine = RemoteLibraryEngines.find(comic.sourceKey);
        return engine?.retryMetadataScrape(comic.id) ??
            RemoteLibrarySource.retryMetadataScrape(comic.id);
      });
      loadingController.close();
      if (!pageContext.mounted || scope.isCancelled) return;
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
    } on RequestCancelled {
      return;
    } catch (error, stackTrace) {
      Log.error('Comic metadata', error, stackTrace);
      if (pageContext.mounted) {
        App.rootContext.showMessage(message: error.toString().tl);
      }
    } finally {
      scope.dispose();
      loadingController.close();
      _isRetryingMetadataScrape = false;
      refreshCachedRemoteDetails();
    }
  }

  ComicDetails get comic;

  bool get showingCachedDetails;

  ComicSource? get comicSource =>
      localComic == null ? ComicSource.find(comic.sourceKey) : null;

  History? get history;

  bool isLiking = false;

  bool isLiked = false;
  int likeRevision = 0;
  int _sourceActionGeneration = 0;

  /// 切换漫画或来源身份时，由页面与详情数据一起重置。
  void resetSourceActions() {
    _sourceActionGeneration++;
    isLiking = false;
    isLiked = false;
    likeRevision = 0;
    _networkFavorites = null;
    _needsFavoriteSnapshot = false;
    isFavorite = false;
    isAddToLocalFav = false;
  }

  Future<void> likeOrUnlike() async {
    final source = comicSource;
    final like = source?.likeOrUnlikeComic;
    if (isLiking || source == null || like == null) return;
    final pageContext = context;
    final generation = _sourceActionGeneration;
    final session = source.readingSession;
    final comicId = comic.id;
    bool isCurrent() =>
        pageContext.mounted &&
        generation == _sourceActionGeneration &&
        comic.id == comicId &&
        identical(comicSource, source) &&
        source.readingSession == session;
    // 内层路由仍可能是当前页，但外层导航器已经打开阅读器。
    final routes = <ModalRoute<dynamic>>[];
    for (BuildContext? scope = pageContext; scope != null;) {
      final route = ModalRoute.of(scope);
      if (route == null) break;
      routes.add(route);
      scope = route.navigator?.context;
    }
    final wasLiked = isLiked;
    isLiking = true;
    update();
    String? message;
    try {
      final result = await like(comicId, wasLiked);
      if (!isCurrent()) return;
      message = result.errorMessage;
      if (message == null) {
        isLiked = !wasLiked;
        likeRevision++;
      }
    } catch (error, stack) {
      if (!isCurrent()) return;
      Log.error('Comic like', error, stack);
      message = error.toString();
    } finally {
      if (generation == _sourceActionGeneration) {
        isLiking = false;
        if (pageContext.mounted) update();
      }
    }
    if (message != null &&
        pageContext.mounted &&
        routes.every((route) => route.isActive && route.isCurrent)) {
      pageContext.showMessage(message: message);
    }
  }

  /// whether the comic is added to local favorite
  bool isAddToLocalFav = false;

  /// whether the comic is favorite on the server
  bool isFavorite = false;

  NetworkFavoriteState? _networkFavorites;

  void invalidateStaleFavorites() {
    final state = _networkFavorites;
    if (state == null || state.isCurrent) return;
    _networkFavorites = null;
    isFavorite = false;
    update();
  }

  NetworkFavoriteState get networkFavorites {
    final state = _networkFavorites;
    if (state != null &&
        state.cid == comic.id &&
        state.type == comic.comicType &&
        state.isCurrent) {
      return state;
    }
    if (state != null) isFavorite = false;
    return _networkFavorites = NetworkFavoriteState(
      comic.id,
      comic.comicType,
      isFavorite,
      comicSource,
    );
  }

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
    if (showingCachedDetails) return null;
    if (localComic case final local? when local.comicType != ComicType.local) {
      return null;
    }
    return ComicUpdateSnapshot.fromDetails(comic);
  }

  bool _needsFavoriteSnapshot = false;

  // 收藏面板可能在缓存阶段打开，新收录的书要用最新目录建立追更基准。
  void _saveFavoriteSnapshot() {
    _needsFavoriteSnapshot = showingCachedDetails;
    final snapshot = _favoriteUpdateSnapshot();
    if (snapshot == null) return;
    final manager = LocalFavoritesManager();
    manager.saveUpdateState(
      comic.id,
      comic.comicType,
      manager.getUpdateState(comic.id, comic.comicType).observe(snapshot).state,
    );
  }

  void resolveFavoriteSnapshot() {
    if (!_needsFavoriteSnapshot) return;
    _needsFavoriteSnapshot = false;
    if (isFavorite ||
        LocalFavoritesManager().isExist(comic.id, comic.comicType)) {
      _saveFavoriteSnapshot();
    }
  }

  void openFavPanel() {
    final pageContext = context;
    final state = networkFavorites;
    final generation = _sourceActionGeneration;
    final allowNetwork = localComic == null;
    final updateSnapshot = _favoriteUpdateSnapshot();
    final item = _toFavoriteItem();
    ComicFavoritePanel panel(ScrollController? controller) =>
        ComicFavoritePanel(
          scrollController: controller,
          cid: state.cid,
          type: state.type,
          allowNetwork: allowNetwork,
          isFavorite: state.isFavorite,
          networkState: state,
          onFavorite: (local, network) {
            if (!pageContext.mounted || generation != _sourceActionGeneration) {
              return;
            }
            if (network != null) {
              if (!state.isCurrent || !identical(_networkFavorites, state)) {
                return;
              }
              isFavorite = network;
              if (network) _saveFavoriteSnapshot();
            }
            if (local != null) {
              isAddToLocalFav = local;
              if (local && allowNetwork && updateSnapshot == null) {
                _saveFavoriteSnapshot();
              }
            }
            update();
          },
          favoriteItem: item,
          updateSnapshot: updateSnapshot,
        );
    if (pageContext.modernTheme != null) {
      showAdaptivePanel<void>(
        App.rootContext,
        builder: (_, controller) => panel(controller),
      );
    } else {
      showSideBar(App.rootContext, panel(null));
    }
  }

  bool _switchingSource = false;

  Future<void> changeSource() async {
    if (_switchingSource) return;
    _switchingSource = true;
    final pageContext = context;
    try {
      final selected = await switchComicSource(
        pageContext,
        id: comic.id,
        sourceKey: comic.sourceKey,
        title: comic.title,
        originalChapters: comic.chapters,
      );
      if (selected != null && pageContext.mounted) {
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
    if (showingCachedDetails) _needsFavoriteSnapshot = true;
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
    // 路由构建前可能收到后台刷新的新目录，阅读定位以点击时的目录为准。
    final comic = this.comic;
    final currentHistory =
        HistoryManager().find(comic.id, comic.comicType) ??
        History.fromModel(model: comic, ep: 0, page: 0);
    final hasExplicitTarget = ep != null || page != null || group != null;
    final updateSnapshot = ComicUpdateSnapshot.fromDetails(comic);
    final pageContext = context;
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
          animationsDisabled: readerMotionPreference(
            comic.id,
            comic.comicType.sourceKey,
          ),
        )
        .then((selected) {
          if (!pageContext.mounted) return;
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
    final task = LocalManager().downloadFor(comic.id, comic.comicType);
    if (isRemoteLibraryComic ||
        task is ImagesDownloadTask && task.canAppendChapters) {
      await downloadComicChapters(App.rootContext, comic);
      if (pageContext.mounted) update();
      return;
    }
    if (task != null) {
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
      var cancelled = false;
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
                onClose: () {
                  cancelled = true;
                  context.pop();
                },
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
                      if (isGettingLink || cancelled) return;
                      final route = ModalRoute.of(context);
                      if (route == null ||
                          !route.isCurrent ||
                          !route.isActive) {
                        return;
                      }
                      if (archives == null ||
                          selected < 0 ||
                          selected >= archives!.length) {
                        context.showMessage(
                          message: "Select an archive option".tl,
                        );
                        return;
                      }
                      setState(() => isGettingLink = true);
                      try {
                        final res = await loadArchiveDownloadLink(
                          archiveDownloader,
                          comic.id,
                          archives![selected].id,
                        );
                        if (cancelled ||
                            !context.mounted ||
                            !pageContext.mounted ||
                            !route.isActive ||
                            !route.isCurrent) {
                          return;
                        }
                        if (res.error) {
                          context.showMessage(
                            message: (res.errorMessage ?? "Error").tl,
                          );
                        } else {
                          if (LocalManager().isDownloading(
                            comic.id,
                            comic.comicType,
                          )) {
                            context.showMessage(
                              message: "The comic is downloading".tl,
                            );
                            return;
                          }
                          LocalManager().addTask(
                            ArchiveDownloadTask(res.data, comic),
                          );
                          context.showMessage(
                            message: LocalManager().downloadAddedMessage,
                          );
                          if (route.isCurrent) context.pop();
                        }
                      } finally {
                        if (context.mounted) {
                          setState(() => isGettingLink = false);
                        }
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
      cancelled = true;
      if (!useNormalDownload || !pageContext.mounted) {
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
    final pageContext = context;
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
                        onPressed: () async {
                          final route = ModalRoute.of(dialogContext);
                          if (isLoading || route == null || !route.isCurrent) {
                            return;
                          }
                          setState(() => isLoading = true);
                          try {
                            final value = await rate(comic.id, rating.round());
                            if (!pageContext.mounted ||
                                !context.mounted ||
                                !route.isActive ||
                                !route.isCurrent) {
                              return;
                            }
                            context.showMessage(
                              message: value.success
                                  ? "Success".tl
                                  : value.errorMessage!,
                            );
                            if (value.success && route.isCurrent) context.pop();
                          } catch (error, stack) {
                            Log.error('Comic rating', error, stack);
                            if (pageContext.mounted &&
                                context.mounted &&
                                route.isActive &&
                                route.isCurrent) {
                              context.showMessage(message: error.toString());
                            }
                          } finally {
                            if (context.mounted) {
                              setState(() => isLoading = false);
                            }
                          }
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
