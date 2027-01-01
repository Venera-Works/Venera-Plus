import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/reader/reader.dart';

/// 先用保存时的目录把旧编号还原为稳定身份，再在当前目录中定位。
ReadingChapter? resolveSourceChapter(
  History saved,
  ComicChapters chapters,
  ReadingCatalog catalog,
) {
  final resume = saved.resumePosition;
  if (resume == null || chapters.isPending) return null;

  ReadingChapter? locate(ReadingCatalog list, ReadingPosition position) {
    final index = list.indexOf(position);
    if (index == null) return null;
    final chapter = list.chapters[index];
    // indexOf 在 ID 唯一时不核对组别，换源不能把同一个 ID 带到别的组。
    final sameGroup = position.groupId != null
        ? chapter.groupId == position.groupId
        : chapter.group == position.group;
    return sameGroup ? chapter : null;
  }

  var position = resume;
  final previous = saved.readingProgress?.catalog;
  if (previous != null) {
    final old = locate(previous, resume);
    if (old == null) return null;
    position = ReadingPosition(
      ep: old.ep,
      group: old.group,
      chapterId: old.id,
      groupId: old.groupId,
      page: resume.page,
    );
  }
  final chapter = locate(catalog, position);
  if (chapter == null) return null;
  if (resume.chapterId == null) {
    final title = saved.chapterTitle;
    if (title != null &&
        _normalize(title) !=
            _normalize(_entries(chapters, chapter)[chapter.id]!)) {
      return null;
    }
    if (saved.groupTitle != null && saved.groupTitle != chapter.groupId) {
      return null;
    }
  }
  return chapter;
}

/// 换源只带走能确认的位置和已读章节，目标源独立记录阅读时长和重读轮次。
History? mapComicSourceProgress({
  required History original,
  required ComicChapters? originalChapters,
  required ComicDetails target,
}) {
  final resume = original.resumePosition;
  final chapters = target.chapters;
  if (resume == null ||
      originalChapters?.isPending == true ||
      chapters?.isPending == true) {
    return null;
  }

  final catalog = readingCatalogFromComicChapters(chapters);
  final read = <String>{};
  ReadingChapter? current;
  int? maxPage;
  if (originalChapters == null && chapters == null) {
    if (resume.ep != 1 ||
        resume.group != null ||
        resume.groupId != null ||
        resume.chapterId != null ||
        original.readingProgress?.catalog != null ||
        original.chapterTitle != null) {
      return null;
    }
    read.add('1');
    maxPage = target.chapterPageCounts[''] ?? target.maxPage;
  } else {
    if (originalChapters == null || chapters == null || catalog == null) {
      return null;
    }
    final source = readingCatalogFromComicChapters(originalChapters)!;
    final chapter = resolveSourceChapter(original, originalChapters, source);
    if (chapter == null) return null;

    final grouped = originalChapters.isGrouped && chapters.isGrouped;
    final from = _uniqueChapters(originalChapters, source, grouped);
    final to = _uniqueChapters(chapters, catalog, grouped);
    final matches = <(String?, String), ReadingChapter>{};
    for (final entry in from.entries) {
      final old = entry.value;
      final next = to[entry.key];
      if (old == null || next == null) continue;
      // 同名优先于话数、卷数。两边的索引均排除了重复键。
      final key = (old.groupId, old.id);
      if (entry.key.$2 is String || !matches.containsKey(key)) {
        matches[key] = next;
      }
    }
    current = matches[(chapter.groupId, chapter.id)];
    if (current == null) return null;
    read.add(_marker(current));

    // 已读编号属于保存时的目录，目录重排后按组和 ID 找回，兼容旧的全局章号。
    final saved = original.readingProgress?.catalog ?? source;
    for (final (i, old) in saved.chapters.indexed) {
      if (original.readEpisode.contains(_marker(old)) ||
          original.readEpisode.contains('${i + 1}')) {
        final next = matches[(old.groupId, old.id)];
        if (next != null) read.add(_marker(next));
      }
    }
    // 不同分组可能复用同一 ID，此时不能用该 ID 断定页数。
    final id = current.id;
    if (!chapters.isGrouped ||
        chapters.ids.where((key) => key == id).length == 1) {
      maxPage = target.chapterPageCounts[id];
    }
  }

  if (maxPage != null && maxPage <= 0) maxPage = null;
  final position = ReadingPosition(
    ep: current?.ep ?? 1,
    group: current?.group,
    chapterId: current?.id,
    groupId: current?.groupId,
    page: maxPage == null ? resume.page : resume.page.clamp(1, maxPage),
  );
  final entries = current == null ? null : _entries(chapters!, current);
  return History.fromModel(
      model: target,
      ep: position.ep,
      group: position.group,
      page: position.page,
      readChapters: read,
      readingProgress: ReadingProgress.seed(position, catalog: catalog),
    )
    ..chapterTitle = entries?[position.chapterId]
    ..groupTitle = position.groupId
    ..maxChapter = entries?.length
    ..maxPage = maxPage;
}

String _marker(ReadingChapter chapter) =>
    chapter.group == null ? '${chapter.ep}' : '${chapter.group}-${chapter.ep}';

Map<String, String> _entries(ComicChapters chapters, ReadingChapter chapter) =>
    chapter.groupId == null
    ? chapters.allChapters
    : chapters.getGroup(chapter.groupId!);

final _fullWidth = RegExp(r'[！-～]');
final _spaces = RegExp(r'\s+');

String _normalize(String title) => title
    .replaceAllMapped(
      _fullWidth,
      (m) => String.fromCharCode(m[0]!.codeUnitAt(0) - 0xfee0),
    )
    .replaceAll(_spaces, '')
    .replaceAll('話', '话')
    .toLowerCase();

// 编号回退只接受开头的单一话、卷标记，避免把范围末端当作单章。
// 限制数字长度，防止异常标题在解析时溢出。
final _numbered = RegExp(r'^第?[0-9零〇一二两兩三四五六七八九十百千万萬]{1,18}[话卷]');
final _special = RegExp(
  r'番外|外[传傳]|特[别別]篇|特典|extra|special|omake|[话卷][上中下]|'
  r'[上中下前后後](?:篇|部|半|$|[)】」\]])|[~至、/—]|\d{19}',
);

Map<(String?, Object), ReadingChapter?> _uniqueChapters(
  ComicChapters chapters,
  ReadingCatalog catalog,
  bool grouped,
) {
  final result = <(String?, Object), ReadingChapter?>{};
  for (final chapter in catalog.chapters) {
    final group = grouped ? _normalize(chapter.groupId!) : null;
    final title = _normalize(_entries(chapters, chapter)[chapter.id]!);
    if (title.isEmpty) continue;
    result.update((group, title), (_) => null, ifAbsent: () => chapter);
    if (!_numbered.hasMatch(title) || _special.hasMatch(title)) continue;
    final number = BangumiTitleProgressParser.parse(
      title,
      BangumiProgressMode.auto,
    ).progress;
    if (number != null) {
      result.update((group, number), (_) => null, ifAbsent: () => chapter);
    }
  }
  return result;
}
