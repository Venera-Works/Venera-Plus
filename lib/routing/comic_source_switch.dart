import 'dart:async';

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/setting_tile.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/features/comic_details/comic_details.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/features/search/search.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'comic_source_progress.dart';

Future<ComicDetails?> switchComicSource(
  BuildContext context, {
  required String id,
  required String sourceKey,
  required String title,
  ComicChapters? originalChapters,
}) async {
  final selected = await context.to<ComicDetails>(
    () => _SourceSearchPage(
      title: title,
      currentId: id,
      currentSourceKey: sourceKey,
    ),
  );
  if (selected == null ||
      (selected.id == id && selected.sourceKey == sourceKey) ||
      !context.mounted) {
    return null;
  }
  try {
    final type = ComicType.fromKey(sourceKey);
    final confirmed = await _transferReadingProgress(
      context,
      id,
      type,
      originalChapters,
      selected,
    );
    if (!confirmed || !context.mounted) return null;
    await BangumiService().copyBindingToSource(
      sourceKey: sourceKey,
      comicId: id,
      targetSourceKey: selected.sourceKey,
      targetComicId: selected.id,
    );
    LocalFavoritesManager().replaceComic(
      id,
      type,
      FavoriteItem(
        id: selected.id,
        name: selected.title,
        coverPath: selected.cover,
        author: selected.findAuthor() ?? selected.subTitle ?? '',
        type: selected.comicType,
        tags: [
          for (final entry in selected.tags.entries)
            for (final tag in entry.value) '${entry.key}:$tag',
        ],
      ),
      updateSnapshot: ComicUpdateSnapshot.fromDetails(selected),
    );
    DataSync().onDataChanged();
    return selected;
  } catch (error, stackTrace) {
    Log.error('Switch comic source', error, stackTrace);
    if (context.mounted) {
      context.showMessage(
        message: 'Failed to switch source: @e'.tlParams({'e': '$error'}),
      );
    }
    return null;
  }
}

/// 预览结束后才读取最新进度。用户取消选择时，收藏和绑定也保持原样。
Future<bool> _transferReadingProgress(
  BuildContext context,
  String id,
  ComicType type,
  ComicChapters? originalChapters,
  ComicDetails target,
) async {
  final histories = HistoryManager();
  await histories.flushReadingProgress(id: id, type: type);
  final original = histories.find(id, type);
  if (original == null || !original.hasReadingProgress) return true;
  var mapped = mapComicSourceProgress(
    original: original,
    originalChapters: originalChapters,
    target: target,
  );
  if (!context.mounted) return false;
  if (mapped == null) {
    final chapters = target.chapters;
    if (original.resumePosition == null ||
        originalChapters?.isPending == true ||
        chapters == null ||
        chapters.isPending ||
        chapters.ids.isEmpty) {
      return _confirmSkip(
        context,
        'The reading position or chapter list is unavailable.'.tl,
      );
    }
    final choice = await _chooseChapter(
      context,
      original,
      originalChapters,
      target,
    );
    if (choice == null || !context.mounted) return false;
    final ep = choice.ep;
    if (ep == null) return true;
    mapped = mapComicSourceProgress(
      original: original,
      originalChapters: originalChapters,
      target: target,
      selectedChapter: (ep: ep, group: choice.group),
    );
    if (mapped == null) return false;
  }

  final catalog = mapped.readingProgress!.catalog;
  var position = mapped.resumePosition!;
  if (mapped.maxPage == null && position.page > 1) {
    final count = await _chapterLength(context, target, catalog, position);
    if (count == null || !context.mounted) return false;
    if (count > 0) mapped.maxPage = count;
    if (mapped.maxPage == null) {
      context.showMessage(
        message: 'Page count unavailable. Only the chapter was matched.'.tl,
      );
    }
    mapped.page = position.page.clamp(1, mapped.maxPage ?? 1);
    position = ReadingPosition(
      ep: position.ep,
      group: position.group,
      chapterId: position.chapterId,
      groupId: position.groupId,
      page: mapped.page,
    );
  }
  await histories.flushReadingProgress(id: target.id, type: target.comicType);
  if (!context.mounted) return false;
  final existing = histories.find(target.id, target.comicType);
  var progress = _targetProgress(existing, target.chapters, catalog);
  if (existing != null && existing.hasReadingProgress) {
    final saved = progress?.resumePosition;
    if (saved == null) {
      return _confirmSkip(
        context,
        'The new source’s saved position cannot be located. Its progress will be kept.'
            .tl,
      );
    }
    if (saved != position) {
      final useOriginal = await _chooseProgress(context, mapped, saved, target);
      if (useOriginal == null || !context.mounted) return false;
      if (!useOriginal) return true;
    } else {
      if (existing.readEpisode.containsAll(mapped.readEpisode)) return true;
      // 仅补充已读标记，不改变新来源的历史排序和已知页数。
      mapped.time = existing.time;
      mapped.maxPage ??= existing.maxPage;
    }

    // 确认后再按新目录整理旧记录，预览或取消时不能改写目标历史。
    if (catalog != null) {
      await histories.resolveReadingProgressCatalog(existing, catalog);
    } else {
      await histories.flushReadingProgress(
        id: target.id,
        type: target.comicType,
      );
    }
    if (!context.mounted) return false;
    progress = _targetProgress(
      histories.find(target.id, target.comicType),
      target.chapters,
      catalog,
    );
    if (progress?.resumePosition != saved) {
      context.showMessage(
        message: 'Reading progress changed. Please switch sources again.'.tl,
      );
      return false;
    }
  }
  // 主动选择较早的位置等同于跳转重读，保留目标源的最远进度和已读标记。
  mapped.pageCountPending = mapped.maxPage == null;
  mapped.readingProgress = progress?.resumePosition == position
      ? progress
      : (progress ?? ReadingProgress.fromJson(null)).record(
          position,
          source: ReadingNavigationSource.userSeek,
          newRoundId: const Uuid().v4(),
          catalog: catalog,
          time: DateTime.now().millisecondsSinceEpoch,
        );
  await histories.addHistoryAsync(mapped);
  return true;
}

Future<bool> _confirmSkip(BuildContext context, String reason) async {
  var confirmed = false;
  await showConfirmDialog(
    context: context,
    title: 'Switch source'.tl,
    content: reason,
    confirmText: 'Switch without copying progress',
    onConfirm: () => confirmed = true,
  );
  return confirmed;
}

// 关闭弹窗取消换源，明确跳过时才返回空章号。
Future<({int? ep, int? group})?> _chooseChapter(
  BuildContext context,
  History original,
  ComicChapters? originalChapters,
  ComicDetails target,
) {
  final navigator = Navigator.of(context, rootNavigator: true);
  void choose(int? ep, int? group) => navigator.pop((ep: ep, group: group));

  // 旧记录可能只有目录序号。能定位到原章节时展示实际标题，避免按序号选错话。
  var description = original.progressDescription();
  if (originalChapters != null &&
      original.chapterTitle?.trim().isNotEmpty != true) {
    final catalog = readingCatalogFromComicChapters(originalChapters)!;
    final chapter = resolveSourceChapter(original, originalChapters, catalog);
    if (chapter != null) {
      final group = chapter.groupId;
      final entries = group == null
          ? originalChapters.allChapters
          : originalChapters.getGroup(group);
      final title = entries[chapter.id]!.trim();
      if (title.isNotEmpty) description = '$title · $description';
    }
  }

  return showPopUpWidget<({int? ep, int? group})?>(
    context,
    PopUpWidgetScaffold(
      title: 'Choose a matching chapter'.tl,
      body: Column(
        children: [
          Expanded(
            child: SmoothCustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: ModernPanel(
                    child: ListTile(
                      title: Text('Original reading position'.tl),
                      subtitle: Text(description),
                    ),
                  ),
                ),
                ComicChaptersView(
                  chapters: target.chapters!,
                  chapterGroups: target.chapterGroups,
                  pageCounts: target.chapterPageCounts,
                  readChapter: choose,
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: OverflowBar(
              alignment: MainAxisAlignment.end,
              spacing: 8,
              children: [
                TextButton(onPressed: navigator.pop, child: Text('Cancel'.tl)),
                TextButton(
                  onPressed: () => choose(null, null),
                  child: Text('Switch without copying progress'.tl),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

// 有些漫画源只在返回图片列表时提供页数。只查询当前章节，不请求图片内容。
// null 表示取消，0 表示无法核实页数。
Future<int?> _chapterLength(
  BuildContext context,
  ComicDetails target,
  ReadingCatalog? catalog,
  ReadingPosition position,
) async {
  final chapters = target.chapters;
  if (chapters != null &&
      chapters.isGrouped &&
      chapters.ids.where((id) => id == position.chapterId).length > 1) {
    // 图片列表按章节 ID 缓存，无法区分两个分组下的同名 ID。
    return 0;
  }
  final cancelled = Completer<List<String>?>();
  final loading = showLoadingDialog(
    context,
    message: 'Checking chapter length…'.tl,
    onCancel: () => cancelled.complete(null),
  );
  try {
    final images = await Future.any([
      loadReaderChapterImages(
        comicId: target.id,
        type: target.comicType,
        chapters: chapters,
        chapter: catalog == null ? 1 : catalog.indexOf(position)! + 1,
      ),
      cancelled.future,
    ]);
    return images?.length;
  } catch (error, stackTrace) {
    Log.warning(
      'Switch comic source',
      'Failed to load chapter length: $error\n$stackTrace',
    );
    return 0;
  } finally {
    loading.close();
  }
}

ReadingProgress? _targetProgress(
  History? saved,
  ComicChapters? chapters,
  ReadingCatalog? catalog,
) {
  if (saved == null || !saved.hasReadingProgress) return null;
  final progress =
      saved.readingProgress ?? ReadingProgress.seed(saved.resumePosition!);
  if (catalog != null) {
    if (resolveSourceChapter(saved, chapters!, catalog) == null) return null;
    return progress.normalizeForCatalog(catalog);
  }
  final position = progress.resumePosition;
  return position?.ep == 1 &&
          position?.group == null &&
          position?.chapterId == null &&
          position?.groupId == null &&
          saved.chapterTitle == null &&
          progress.catalog == null
      ? progress
      : null;
}

Future<bool?> _chooseProgress(
  BuildContext context,
  History mapped,
  ReadingPosition saved,
  ComicDetails target,
) {
  final titles = saved.groupId == null
      ? target.chapters?.allChapters
      : target.chapters?.getGroup(saved.groupId!);
  final existingPosition =
      History.fromModel(
          model: target,
          ep: saved.ep,
          group: saved.group,
          page: saved.page,
        )
        ..groupTitle = saved.groupId
        ..chapterTitle = titles?[saved.chapterId];
  return showDialog<bool>(
    context: context,
    builder: (context) => ContentDialog(
      title: 'Choose where to continue'.tl,
      content: SettingsRows(
        children: [
          ListTile(
            key: const Key('source-progress-original'),
            leading: const Icon(Icons.swap_horiz),
            title: Text('Use the original source’s progress'.tl),
            subtitle: Text(mapped.progressDescription()),
            onTap: () => context.pop(true),
          ),
          ListTile(
            key: const Key('source-progress-target'),
            leading: const Icon(Icons.history),
            title: Text('Keep the new source’s progress'.tl),
            subtitle: Text(existingPosition.progressDescription()),
            onTap: () => context.pop(false),
          ),
        ],
      ),
      actions: [TextButton(onPressed: context.pop, child: Text('Cancel'.tl))],
    ),
  );
}

class _SourceSearchPage extends StatefulWidget {
  const _SourceSearchPage({
    required this.title,
    required this.currentId,
    required this.currentSourceKey,
  });

  final String title;
  final String currentId;
  final String currentSourceKey;

  @override
  State<_SourceSearchPage> createState() => _SourceSearchPageState();
}

class _SourceSearchPageState extends State<_SourceSearchPage> {
  Future<void> _preview(Comic comic) async {
    final selected = await context.to<ComicDetails>(
      () => ComicPage(
        id: comic.id,
        sourceKey: comic.sourceKey,
        title: comic.title,
        cover: comic.cover,
        selectSource: true,
        isCurrentSource:
            comic.id == widget.currentId &&
            comic.sourceKey == widget.currentSourceKey,
      ),
    );
    if (selected != null && mounted) {
      final navigator = Navigator.of(context);
      final route = ModalRoute.of(context);
      navigator.popUntil((candidate) => identical(candidate, route));
      navigator.pop(selected);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: AggregatedSearchPage(keyword: widget.title, onComicTap: _preview),
  );
}
