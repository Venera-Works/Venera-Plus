import 'package:flutter/material.dart';
import 'package:venera_plus/features/comic_details/comic_details.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';

Future<void> openComic(
  BuildContext context,
  Comic comic, {
  required bool read,
  int? heroID,
}) async {
  final type = switch (comic) {
    FavoriteItem() => comic.type,
    History() => comic.type,
    LocalComic() => comic.comicType,
    _ => ComicType.fromKey(comic.sourceKey),
  };
  if (read) {
    final source = ComicSource.find(comic.sourceKey);
    if (comic is LocalComic || source == null) {
      final local = LocalManager().find(comic.id, type);
      if (local != null) {
        if (source == null || local.cloudOriginal != null) {
          await openLocalComicReader(local);
        } else {
          local.read();
        }
        return;
      }
    }
    await context.to(
      () => ReaderWithLoading(id: comic.id, sourceKey: comic.sourceKey),
      animationsDisabled: readerMotionPreference(comic.id, comic.sourceKey),
    );
  } else {
    await context.to(
      () => ComicPage(
        id: comic.id,
        sourceKey: comic.sourceKey,
        comicType: type,
        cover: comic is LocalComic ? null : comic.cover,
        loadingCover: comicTileImageProvider(comic),
        preferListCover:
            comic is! LocalComic && comic is! History && comic is! FavoriteItem,
        title: comic.title,
        heroID: heroID,
      ),
    );
  }
}

Future<void> openLocalComicReader(
  LocalComic comic, {
  int? chapter,
  int? page,
  int? group,
}) async {
  final explicitTarget = chapter != null || page != null || group != null;
  final history = HistoryManager().find(comic.id, comic.comicType);
  if (!explicitTarget) {
    final resume = history?.resumePosition;
    final catalog = comic.comicType == ComicType.local
        ? null
        : readingCatalogFromComicChapters(comic.chapters);
    if (resume == null || catalog == null) {
      comic.read();
      return;
    }

    // 离线时优先续读已有的章节。若上次读到未下载的章节，从可读章开始。
    final resumeIndex = catalog.indexOf(resume);
    if (resumeIndex != null &&
        comic.hasReadableChapter(catalog.chapters[resumeIndex].id)) {
      comic.read();
      return;
    }
    final first = catalog.chapters
        .where((entry) => comic.hasReadableChapter(entry.id))
        .firstOrNull;
    if (first == null) {
      comic.read();
      return;
    }
    chapter = first.ep;
    page = 1;
    group = first.group;
  }

  await App.rootContext.to<void>(
    () => Reader(
      type: comic.comicType,
      sourceKey: comic.cloudOriginal?.sourceKey,
      cid: comic.id,
      name: comic.title,
      chapters: comic.chapters,
      history: history ?? History.fromModel(model: comic, ep: 0, page: 0),
      initialChapter: chapter,
      initialPage: page,
      initialChapterGroup: group,
      initialNavigationSource: explicitTarget
          ? ReadingNavigationSource.userSeek
          : ReadingNavigationSource.restore,
      author: comic.subtitle,
      tags: comic.tags,
    ),
    animationsDisabled: readerMotionPreference(comic.id, comic.sourceKey),
  );
}
