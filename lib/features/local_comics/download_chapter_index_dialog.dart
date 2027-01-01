import 'package:flutter/material.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'local.dart';
import 'local_comic_metadata.dart';

Future<void> showChapterIndexRebuild(
  BuildContext context, [
  List<LocalComic>? selected,
]) async {
  final comics = selected ?? LocalManager().getComics(LocalSortType.name);
  final title = 'Rebuild missing chapter indexes'.tl;
  var confirmed = false;
  await showConfirmDialog(
    context: context,
    title: title,
    content:
        (selected == null
                ? 'Check all @count local comics? Only missing indexes for chapter image downloads will be created. Existing files will be kept.'
                : 'Check @count selected comics? Only missing indexes for chapter image downloads will be created. Existing files will be kept.')
            .tlParams({'count': comics.length}),
    onConfirm: () => confirmed = true,
  );
  if (!confirmed || !context.mounted) return;

  var cancelled = false;
  bool shouldStop() => cancelled || !context.mounted;
  final loading = showLoadingDialog(
    context,
    message: '$title 0/${comics.length}',
    withProgress: true,
    closeOnCancel: false,
    onCancel: () => cancelled = true,
  );
  final counts = <ChapterIndexResult, int>{};
  final issues = <String>[];
  var processed = 0;
  try {
    for (final comic in comics) {
      if (shouldStop()) break;
      final result = await LocalComicMetadata.rebuildDownloadedChapters(
        comic,
        isCancelled: shouldStop,
      );
      if (result == ChapterIndexResult.cancelled) break;
      counts[result] = (counts[result] ?? 0) + 1;
      if (result != ChapterIndexResult.created &&
          result != ChapterIndexResult.existing &&
          result != ChapterIndexResult.unsupported) {
        issues.add('${comic.title} · ${_label(result)}');
      }
      processed++;
      loading.setMessage('$title $processed/${comics.length}');
      loading.setProgress(processed / comics.length);
      // 连续跳过本地导入项时也要让出事件循环以响应取消。
      if (processed % 32 == 0) await Future<void>.delayed(Duration.zero);
    }
  } finally {
    loading.close();
  }
  if (!context.mounted) return;
  if (processed < comics.length) {
    counts[ChapterIndexResult.cancelled] = comics.length - processed;
  }
  showDialogMessage(
    context,
    title,
    [
      for (final result in ChapterIndexResult.values)
        if (counts.containsKey(result) || result == ChapterIndexResult.created)
          '${_label(result)}  ${counts[result] ?? 0}',
      if (issues.isNotEmpty) '',
      ...issues,
    ].join('\n'),
  );
}

String _label(ChapterIndexResult result) => switch (result) {
  ChapterIndexResult.created => 'Indexes created'.tl,
  ChapterIndexResult.existing => 'Index already exists'.tl,
  ChapterIndexResult.unsupported => 'Not a chapter image download'.tl,
  ChapterIndexResult.unknown => 'Unrecognized index or chapter mapping'.tl,
  ChapterIndexResult.missing => 'Missing comic or chapter folder'.tl,
  ChapterIndexResult.inaccessible => 'Storage access denied'.tl,
  ChapterIndexResult.busy => 'Busy or library entry changed'.tl,
  ChapterIndexResult.failed => 'Failed'.tl,
  ChapterIndexResult.cancelled => 'Cancelled before processing'.tl,
};
