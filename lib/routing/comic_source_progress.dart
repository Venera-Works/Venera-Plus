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
  ({int ep, int? group})? selectedChapter,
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
  if (originalChapters == null && chapters == null && selectedChapter == null) {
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
    if (chapters == null || catalog == null) return null;
    if (selectedChapter != null) {
      current = catalog.chapters
          .where(
            (c) =>
                c.ep == selectedChapter.ep && c.group == selectedChapter.group,
          )
          .firstOrNull;
      if (current == null) return null;
    }
    if (originalChapters != null) {
      final source = readingCatalogFromComicChapters(originalChapters)!;
      final chapter = resolveSourceChapter(original, originalChapters, source);
      if (chapter != null) {
        final matches = _matchChapters(
          originalChapters,
          source,
          chapters,
          catalog,
        );
        current ??= matches[(chapter.groupId, chapter.id)];
        if (current == null) return null;

        // 手选只指定续读章节，其他已读标记仍须有唯一对应关系。
        final saved = original.readingProgress?.catalog ?? source;
        for (final (i, old) in saved.chapters.indexed) {
          if (original.readEpisode.contains(_marker(old)) ||
              original.readEpisode.contains('${i + 1}')) {
            final next = matches[(old.groupId, old.id)];
            if (next != null) read.add(_marker(next));
          }
        }
      }
    }
    if (current == null) return null;
    read.add(_marker(current));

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

Map<(String?, String), ReadingChapter> _matchChapters(
  ComicChapters original,
  ReadingCatalog source,
  ComicChapters target,
  ReadingCatalog catalog,
) {
  final grouped = original.isGrouped && target.isGrouped;
  final from = _uniqueChapters(original, source, grouped);
  final to = _uniqueChapters(target, catalog, grouped);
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
  return matches;
}

final _bareNumber = RegExp(r'^(\d{1,18})(?:\.(\d{1,18}))?$');
final _numbered = RegExp(
  r'^第?[0-9零〇一二两兩三四五六七八九十百千万萬]{1,18}(?:\.(\d{1,18}))?[话卷]|^卷\d{1,18}$',
);
final _trailingZeros = RegExp(r'0+$');
final _volumeGroup = RegExp(r'^(?:[单單]行本|合[订訂]本|分?卷|卷[数數]|vol\.?|volumes?)$');
final _episodeGroup = RegExp(
  r'^(?:[连連][载載]|[单單]话|话|话[数數]|chapters?|episodes?)$',
);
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
    final groupName = _normalize(chapter.groupId ?? '');
    final group = grouped ? groupName : null;
    final title = _normalize(_entries(chapters, chapter)[chapter.id]!);
    if (title.isEmpty) continue;
    void add(Object key) {
      result.update((group, key), (_) => null, ifAbsent: () => chapter);
    }

    final bare = _bareNumber.firstMatch(title);
    BangumiProgressField? unit;
    final int whole;
    final String fraction;
    if (bare != null) {
      // 纯数字也要按单位和规范化后的编号判重，不能靠字面相同跨话、卷匹配。
      if (_volumeGroup.hasMatch(groupName)) {
        unit = BangumiProgressField.volume;
      } else if (_episodeGroup.hasMatch(groupName)) {
        unit = BangumiProgressField.episode;
      }
      whole = int.parse(bare[1]!);
      fraction = bare[2] ?? '';
    } else {
      add(title);
      final marked = _numbered.firstMatch(title);
      if (marked == null || _special.hasMatch(title)) continue;
      // Bangumi 只接受整数，换源单独保留小数部分，避免舍入或截断话数。
      fraction = marked[1] ?? '';
      final number = BangumiTitleProgressParser.parse(
        fraction.isEmpty ? title : title.replaceFirst('.$fraction', ''),
        BangumiProgressMode.auto,
      ).progress;
      if (number == null) continue;
      unit = number.field;
      whole = number.value;
    }
    final number = (whole, fraction.replaceFirst(_trailingZeros, ''));
    if (unit != null) add((unit, number));
    // 只有两边都没有同号卷、没有重复候选时，才允许无单位的数字与话数互认。
    if (unit == BangumiProgressField.volume) {
      result[(group, number)] = null;
    } else {
      add(number);
    }
  }
  return result;
}
