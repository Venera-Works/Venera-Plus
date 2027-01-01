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
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';

/// Ordinary cards follow the reading preference; explicit Details actions keep
/// using [openComic] with read: false.
Future<void> openComicFromEntry(
  BuildContext context,
  Comic comic, {
  bool read = false,
  int? heroID,
}) {
  final direct = appdata.settings['directOpenComic'] == true;
  if (direct) {
    final local = LocalManager().find(comic.id, _comicType(comic));
    if (local != null && _completeLocalCopy(local)) {
      local.read();
      return Future.value();
    }
  }
  return openComic(
    context,
    comic,
    read: read || direct,
    heroID: heroID,
    fallbackToDetails: direct,
  );
}

bool _completeLocalCopy(LocalComic local) {
  final chapters = local.chapters;
  if (local.isIncomplete || chapters?.isPending == true) return false;
  if (local.comicType == ComicType.local) return true;
  if (chapters == null) return local.hasReadableChapter(null);
  final available =
      local.cloudOriginal?.chapters.keys.toSet() ??
      local.downloadedChapters.toSet();
  return chapters.ids.isNotEmpty && chapters.ids.every(available.contains);
}

Future<void> openComic(
  BuildContext context,
  Comic comic, {
  required bool read,
  int? heroID,
  bool fallbackToDetails = false,
}) async {
  final type = _comicType(comic);
  final source = read ? ComicSource.find(comic.sourceKey) : null;
  final fromList =
      comic is! LocalComic && comic is! History && comic is! FavoriteItem;
  Widget details(BuildContext _) => ComicPage(
    id: comic.id,
    sourceKey: comic.sourceKey,
    comicType: type,
    cover: comic is LocalComic ? null : comic.cover,
    loadingCover: comicTileImageProvider(comic),
    preferListCover: fromList,
    listPreview: fromList ? comic : null,
    title: comic.title,
    heroID: heroID,
  );
  if (read && (comic is LocalComic || source == null)) {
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
  final supported =
      !fallbackToDetails ||
      (source?.loadComicInfo != null && source?.loadComicPages != null);
  if (read && supported) {
    final navigator = fallbackToDetails ? App.rootContext : context;
    await navigator.to(
      () => ReaderWithLoading(
        id: comic.id,
        sourceKey: comic.sourceKey,
        detailsBuilder: fallbackToDetails ? details : null,
      ),
      animationsDisabled: readerMotionPreference(comic.id, comic.sourceKey),
    );
  } else {
    await context.to(() => details(context));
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

ComicType _comicType(Comic comic) => switch (comic) {
  FavoriteItem() => comic.type,
  History() => comic.type,
  LocalComic() => comic.comicType,
  _ => ComicType.fromKey(comic.sourceKey),
};
