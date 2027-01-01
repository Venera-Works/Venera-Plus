import 'dart:async' show Future;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/network/images.dart';
import 'package:venera_plus/features/history/history_manager.dart';
import 'package:venera_plus/foundation/image_provider/base_image_provider.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'history_image_provider.dart' as image_provider;

class HistoryImageProvider
    extends BaseImageProvider<image_provider.HistoryImageProvider> {
  /// Image provider for normal image.
  ///
  /// [url] is the url of the image. Local file path is also supported.
  HistoryImageProvider(this.history)
    : _localCoverVersion = LocalManager().indexedCoverVersion(
        history.id,
        history.type,
      );

  final History history;
  final int _localCoverVersion;

  static bool _isThumbnailKey(String cover) =>
      cover.contains('/') ||
      cover.startsWith('remote-zip:') ||
      cover.startsWith('remote-work-image:');

  static ImageProvider? forTile(History history) {
    final local = LocalManager().findIndexedCover(history.id, history.type);
    if (local != null) return local;
    final cover = history.cover;
    if (cover.trim().isEmpty) return null;
    if (!_isThumbnailKey(cover) || cover.startsWith('file://')) {
      return HistoryImageProvider(history);
    }
    return CachedImageProvider(
      cover,
      sourceKey: history.type.sourceKey,
      cid: history.id,
    );
  }

  @override
  Future<Uint8List> load(chunkEvents, checkStop) async {
    final local = LocalManager();
    void checkCurrent() {
      checkStop();
      if (_localCoverVersion !=
          local.indexedCoverVersion(history.id, history.type)) {
        throw StateError('History cover changed during loading');
      }
    }

    checkCurrent();
    var url = history.cover;
    String? thumbnailCid = history.id;
    if (!_isThumbnailKey(url)) {
      final cover = local.findIndexedCover(history.id, history.type);
      if (cover != null) return cover.load(chunkEvents, checkStop);
      final comicSource =
          history.type.comicSource ?? (throw "Comic source not found.");
      final comic = await comicSource.loadComicInfoForReading(
        history.id,
        refresh: true,
      );
      checkCurrent();
      url = comic.data.cover;
      if (comicSource.filePath.isNotEmpty && url.startsWith('cover.')) {
        // 详情仍返回占位键时只走源的缩略图配置，不再反查同一份详情。
        thumbnailCid = null;
      } else {
        history.cover = url;
        HistoryManager().addHistory(history);
      }
    }
    await for (var progress in ImageDownloader.loadThumbnail(
      url,
      history.type.sourceKey,
      thumbnailCid,
      BaseImageProvider.cancelSignalOf(checkStop),
    )) {
      checkCurrent();
      chunkEvents.add(
        ImageChunkEvent(
          cumulativeBytesLoaded: progress.currentBytes,
          expectedTotalBytes: progress.totalBytes,
        ),
      );
      if (progress.imageBytes != null) {
        return progress.imageBytes!;
      }
    }
    checkStop();
    throw "Error: Empty response body.";
  }

  @override
  Future<HistoryImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  String get key =>
      'history:${history.type.value}:$_localCoverVersion:${history.id}';
}
