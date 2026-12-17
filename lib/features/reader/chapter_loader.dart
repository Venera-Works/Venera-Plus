import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';

class LocalComicFilesUnavailable implements Exception {
  const LocalComicFilesUnavailable(this.path);

  final String path;

  @override
  String toString() {
    final message =
        'Local comic files are unavailable. Check the storage location or restore the files.'
            .tl;
    return '$message\n$path';
  }
}

/// Resolve downloaded chapters by ID, independently of the current source's
/// chapter order. Database download records do not guarantee files still exist.
Future<List<String>> loadReaderChapterImages({
  required String comicId,
  required ComicType type,
  required int chapter,
  required ComicChapters? chapters,
  void Function()? onOnlineFallback,
  void Function()? onOnlineEpub,
  EpubCatalogCallback? onEpubChapters,
  void Function(int chapter, String id, String title)? onLocalEpub,
  bool incompleteEpubCatalog = false,
  String? requestedEpubId,
  bool forceRefresh = false,
  CancelToken? epubToken,
  int target = 1,
  bool toEnd = false,
}) async {
  final pending = chapters?.isPending == true || incompleteEpubCatalog;
  var chapterId =
      chapters?.ids.elementAtOrNull(chapter - 1) ??
      (pending ? epubStartId : null);
  if (chapters != null && chapterId == null) {
    throw RangeError('Invalid chapter');
  }
  final manager = LocalManager();
  var local = manager.find(comicId, type);
  final source = type == ComicType.local
      ? null
      : ComicSource.fromIntKey(type.value);
  var missingLocalFiles = false;
  // 按源章号定位。只有第二章的本地子集不能被当作第一章。
  String? localId = pending && requestedEpubId != null
      ? requestedEpubId
      : chapterId;
  if (pending && localId == epubStartId && local != null) {
    final range = '__epub_range_${chapter - 1}';
    if (local.hasReadableChapter(range)) {
      localId = range;
    } else if (chapter == 1 && local.hasReadableChapter(rootChapterId)) {
      localId = rootChapterId;
    }
  }
  if (pending &&
      chapter == 1 &&
      local != null &&
      local.chapters == null &&
      local.hasReadableChapter(null) &&
      (localId == epubStartId || localId == rootChapterId)) {
    localId = null;
  }

  Future<List<String>?> readLocal(String? id) async {
    final comic = local;
    if (type != ComicType.local && comic?.hasReadableChapter(id) != true) {
      return null;
    }
    try {
      final images = await manager.getImages(comicId, type, id ?? chapter);
      if (images.isEmpty) {
        throw FileSystemException(
          'No local comic images found',
          comic?.baseDir,
        );
      }
      if (pending && comic != null && epubToken?.isCancelled != true) {
        final key = id ?? rootChapterId;
        final titles = comic.chapters?.allChapters ?? const <String, String>{};
        final prefix = <String, String>{};
        for (var i = 0; i < titles.length; i++) {
          final range = '__epub_range_$i';
          if (!titles.containsKey(range)) break;
          prefix[range] = titles[range]!;
        }
        if (key == rootChapterId) {
          onEpubChapters?.call({key: titles[key] ?? comic.title}, true);
        } else if (prefix.isNotEmpty) {
          onEpubChapters?.call(
            prefix,
            comic.cloudOriginal != null && prefix.length == titles.length,
          );
        }
        onLocalEpub?.call(chapter, key, titles[key] ?? comic.title);
      }
      return images;
    } on FileSystemException catch (error, stack) {
      Log.error('Local chapter', {
        'comicId': comicId,
        'comicType': type.value,
        'chapterId': id,
        'storageRoot': manager.path,
        'comicDirectory': local?.baseDir,
        'error': error.toString(),
      }, stack);
      if (comic?.cloudOriginal != null || source?.loadComicPages == null) {
        throw LocalComicFilesUnavailable(error.path ?? comic?.baseDir ?? '');
      }
      missingLocalFiles = true;
      return null;
    }
  }

  final localImages = await readLocal(localId);
  if (localImages != null) return localImages;
  if (source?.loadComicPages == null) {
    throw 'Comic source is unavailable'.tl;
  }
  if (epubToken != null) {
    final engine = RemoteLibraryEngines.forSearch(source!.key);
    final epub = await engine?.openReaderEpub(
      comicId,
      chapterId,
      target: target,
      toEnd: toEnd,
      cancelToken: epubToken,
      forceRefresh: forceRefresh,
      chapterNumber: chapter,
      onChapters: (titles, complete) {
        chapterId = titles.keys.elementAt(chapter - 1);
        if (requestedEpubId != null &&
            chapterId != epubStartId &&
            chapterId != requestedEpubId) {
          throw const FormatException('Comic chapter is unavailable');
        }
        onEpubChapters?.call(titles, complete);
      },
    );
    if (pending && !missingLocalFiles && chapterId != epubStartId) {
      local = manager.find(comicId, type);
      final confirmed = await readLocal(chapterId);
      if (confirmed != null) return confirmed;
    }
    if (engine != null && isRemoteEpubChapter(comicId, chapterId)) {
      onOnlineEpub?.call();
    }
    if (epub != null) {
      if (missingLocalFiles) onOnlineFallback?.call();
      return epub;
    }
  }
  final result = await source!.loadComicPagesForReading(
    comicId,
    chapterId,
    refresh: forceRefresh,
  );
  if (result.error) throw result.errorMessage!;
  if (missingLocalFiles) onOnlineFallback?.call();
  return result.data;
}
