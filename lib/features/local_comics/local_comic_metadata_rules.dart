import 'dart:convert';

import 'package:venera_plus/features/comic_storage/comic_storage.dart';

const localComicRangeChapterPrefix = '__local_range_';

Map<String, dynamic> decodeLocalComicMetadata(String content) {
  final decoded = jsonDecode(content);
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('metadata.json must contain an object');
  }
  return decoded;
}

/// 逐字段合并旁车，缺失或无效的值沿用内嵌资料或已有索引。
ComicMetaData mergeLocalComicMetadata(
  ComicMetaData fallback,
  Map<String, dynamic>? sidecar, {
  int? pageCount,
  bool useChapterRanges = true,
}) {
  if (sidecar == null) return fallback;
  final title = sidecar['title'];
  final author = sidecar['author'];
  final tags = sidecar['tags'];
  final description = sidecar['description'];
  final subjectId = sidecar['bangumiSubjectId'];
  final chapters = sidecar['chapters'];
  return ComicMetaData(
    title: title is String && title.trim().isNotEmpty ? title : fallback.title,
    author: author is String ? author : fallback.author,
    tags: tags is List && tags.every((tag) => tag is String)
        ? tags.cast<String>().toList()
        : fallback.tags,
    description: description is String ? description : fallback.description,
    bangumiSubjectId: switch (subjectId) {
      final int id when id > 0 => id,
      null when sidecar.containsKey('bangumiSubjectId') => null,
      _ => fallback.bangumiSubjectId,
    },
    chapters:
        !useChapterRanges || chapters == null && sidecar.containsKey('chapters')
        ? null
        : parseLocalComicChapterRanges(chapters, pageCount: pageCount) ??
              fallback.chapters,
  );
}

List<ComicChapter>? parseLocalComicChapterRanges(
  Object? rawChapters, {
  int? pageCount,
}) {
  if (rawChapters is! List) return null;
  try {
    final metadata = ComicMetaData.fromJson({
      'title': '',
      'author': '',
      'tags': [],
      'chapters': rawChapters,
    });
    metadata.validateChapterRanges(pageCount: pageCount);
    return metadata.chapters;
  } on FormatException {
    return null;
  }
}
