import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/routing/comic_source_progress.dart';

ComicDetails _comic(
  ComicChapters? chapters, {
  String key = 'target',
  Map<String, int>? counts,
  int? maxPage,
}) => ComicDetails.fromJson({
  'sourceKey': key,
  'comicId': '$key-id',
  'title': '$key-title',
  'cover': '$key-cover',
  'tags': <String, List<String>>{},
  'chapters': chapters,
  'chapterPageCounts': counts,
  'maxPage': maxPage,
});

void main() {
  test('目录重排后按稳定身份映射重读位置和已读标记，页码限制在目标章内', () {
    const saved = ComicChapters({'a': '序章', 'b': '第 ２ 話', 'c': '第3话'});
    const source = ComicChapters({'c': '第3话', 'a': '序章', 'b': '第 ２ 話'});
    final target = _comic(
      const ComicChapters({'x': '第2话', 'y': '第3话', 'z': '序章'}),
      counts: {'x': 8},
    );
    final progress =
        ReadingProgress.seed(
          const ReadingPosition(ep: 3, chapterId: 'c', page: 1),
          catalog: readingCatalogFromComicChapters(saved),
        ).record(
          const ReadingPosition(ep: 2, chapterId: 'b', page: 13),
          source: ReadingNavigationSource.userBackward,
          newRoundId: 'original-round',
        );
    final original = History.fromModel(
      model: _comic(source, key: 'old'),
      ep: 2,
      page: 13,
      readDurationMs: 900,
      readChapters: {'1'},
      readingProgress: progress,
    );

    final mapped = mapComicSourceProgress(
      original: original,
      originalChapters: source,
      target: target,
    )!;

    expect(mapped.id, target.id);
    expect(mapped.type, target.historyType);
    expect(mapped.cover, target.cover);
    expect(mapped.title, target.title);
    expect(mapped.ep, 1);
    expect(mapped.page, 8);
    expect(mapped.maxPage, 8);
    expect(mapped.maxChapter, 3);
    expect(mapped.chapterTitle, '第2话');
    expect(mapped.readEpisode, {'1', '3'});
    expect(mapped.readDurationMs, 0);
    expect(mapped.activeRereadId, isNull);
    expect(
      mapped.resumePosition,
      const ReadingPosition(ep: 1, page: 8, chapterId: 'x'),
    );
    expect(mapped.readingProgress!.catalog!.chapters.map((c) => c.id), [
      'x',
      'y',
      'z',
    ]);
    expect(original.readEpisode, {'1'});
    expect(original.page, 13);
    expect(original.ep, 2);
    expect(original.readDurationMs, 900);
    expect(original.activeRereadId, 'original-round');
  });

  test('同名章节按组名区分，已读使用目标组内编号，未知页数保留原图页', () {
    const source = ComicChapters.grouped({
      '甲': {'a': '第1话', 'b': '第2话'},
      '乙': {'a': '第1话'},
    });
    final original = History.fromModel(
      model: _comic(source),
      ep: 1,
      group: 2,
      page: 17,
      readChapters: {'1-2'},
      readingProgress: ReadingProgress.seed(
        const ReadingPosition(
          ep: 1,
          group: 2,
          page: 17,
          groupId: '乙',
          chapterId: 'a',
        ),
      ),
    );
    final mapped = mapComicSourceProgress(
      original: original,
      originalChapters: source,
      target: _comic(
        const ComicChapters.grouped({
          '乙': {'x': '序章', 'y': '第1话'},
          '甲': {'z': '第2话', 'y': '第1话'},
        }),
        counts: {'y': 5},
      ),
    )!;

    expect(
      mapped.resumePosition,
      const ReadingPosition(
        ep: 2,
        group: 1,
        page: 17,
        chapterId: 'y',
        groupId: '乙',
      ),
    );
    expect(mapped.groupTitle, '乙');
    expect(mapped.maxChapter, 2);
    expect(mapped.maxPage, isNull);
    expect(mapped.readEpisode, {'1-2', '2-1'});
    const reordered = ComicChapters.grouped({
      '乙': {'c': '序章', 'a': '第1话'},
      '甲': {'b': '第2话'},
    });
    final catalog = readingCatalogFromComicChapters(reordered)!;
    final saved = History.fromModel(
      model: _comic(source),
      ep: 1,
      group: 2,
      page: 17,
      readingProgress: ReadingProgress.seed(
        const ReadingPosition(ep: 1, group: 2, page: 17),
        catalog: readingCatalogFromComicChapters(source),
      ),
    );
    final resolved = resolveSourceChapter(saved, reordered, catalog)!;
    expect((resolved.group, resolved.ep, resolved.id), (1, 2, 'a'));
    const moved = ComicChapters.grouped({
      '甲': {'a': '第1话'},
    });
    expect(
      resolveSourceChapter(
        saved,
        moved,
        readingCatalogFromComicChapters(moved)!,
      ),
      isNull,
    );
    final legacy = History.fromModel(
      model: _comic(source),
      ep: 1,
      group: 2,
      page: 17,
    )..chapterTitle = '第 １ 話';
    expect(resolveSourceChapter(legacy, reordered, catalog), isNull);
    expect(
      resolveSourceChapter(
        legacy,
        source,
        readingCatalogFromComicChapters(source)!,
      )?.id,
      'a',
    );
    expect(
      mapComicSourceProgress(
        original: original,
        originalChapters: source,
        target: _comic(const ComicChapters({'x': '第1话'})),
      ),
      isNull,
    );
  });

  test('仅匹配同单位且唯一的编号，同名优先，跳过重复、番外及分篇', () {
    const source = ComicChapters({
      'a': '第二卷 旧译',
      'b': '第1话',
      'c': '第3话',
      'd': '第4话',
      'e': '第5话（上）',
      'f': '第6话 旧译',
      'g': '终章',
      'h': '第7话 特定标题',
    });
    final target = _comic(
      const ComicChapters({
        'x': '第2话',
        'y': '第2卷 新译',
        'z': '第1卷',
        'm': '第3话 A',
        'n': '第3话 B',
        'o': '番外 第4话',
        'p': '第5话（下）',
        'q': '第六話 新译',
        'r': '终章',
        's': '终章',
        't': '第7话 其他标题',
        'u': '第7话 特定标题',
      }),
    );
    History? map(int ep) => mapComicSourceProgress(
      original: History.fromModel(
        model: _comic(source),
        ep: ep,
        page: 4,
        readChapters: {'2', '3', '4', '5', '6', '7', '8'},
      ),
      originalChapters: source,
      target: target,
    );
    final mapped = map(1)!;
    expect(mapped.ep, 2);
    expect(mapped.readEpisode, {'2', '8', '12'});
    for (final ep in [2, 3, 4, 5, 7]) {
      expect(map(ep), isNull, reason: '原目录第 $ep 项不能唯一匹配');
    }
    for (final title in [
      '第1—2话',
      '第1、2话',
      '第1/2话',
      '第一至二话',
      '第一、二话',
      '第2话上篇',
      '第2话（中）',
      '第2话下：结局',
      '第2话 番外',
      '第9999999999999999999999999话',
    ]) {
      final chapters = ComicChapters({'a': title});
      expect(
        mapComicSourceProgress(
          original: History.fromModel(model: _comic(chapters), ep: 1, page: 3),
          originalChapters: chapters,
          target: _comic(const ComicChapters({'x': '第2话'})),
        ),
        isNull,
        reason: '$title 不能按编号匹配普通单话',
      );
    }
  });

  test('纯数字和小数话数双向匹配不同顺序的目录，保留已读并限制页码', () {
    const flat = ComicChapters({
      'volume': '卷01',
      'half': '45.5',
      'prev': '046',
      'last': '47',
    });
    const grouped = ComicChapters.grouped({
      '默認': {
        'a': '第45话',
        'b': '第45.05话',
        'c': '第０４５．５０話',
        'd': '第46话',
        'e': '第47話',
      },
      '单行本': {'v': '第01卷'},
    });
    final original = History.fromModel(
      model: _comic(flat, key: 'old'),
      ep: 4,
      page: 33,
      readChapters: {'1', '2', '3', '4'},
    );
    final mapped = mapComicSourceProgress(
      original: original,
      originalChapters: flat,
      target: _comic(grouped, counts: {'e': 34}),
    )!;
    expect(
      mapped.resumePosition,
      const ReadingPosition(
        group: 1,
        groupId: '默認',
        ep: 5,
        chapterId: 'e',
        page: 33,
      ),
    );
    expect(mapped.readEpisode, {'1-3', '1-4', '1-5', '2-1'});
    final restored = mapComicSourceProgress(
      original: mapped,
      originalChapters: grouped,
      target: _comic(flat, key: 'old', counts: {'last': 28}),
    )!;
    expect(
      restored.resumePosition,
      const ReadingPosition(ep: 4, chapterId: 'last', page: 28),
    );
    expect(restored.readEpisode, original.readEpisode);

    final half = mapComicSourceProgress(
      original: History.fromModel(
        model: _comic(grouped),
        ep: 3,
        group: 1,
        page: 9,
      ),
      originalChapters: grouped,
      target: _comic(flat),
    )!;
    expect(half.resumePosition?.chapterId, 'half');
    expect(half.page, 9);
  });

  test('无单位编号遇到同号卷、重复候选或分篇时不猜测，明确分组可区分话卷', () {
    const bare = ComicChapters({'a': '047'});
    History? match(ComicChapters from, ComicChapters to) =>
        mapComicSourceProgress(
          original: History.fromModel(
            model: _comic(from),
            ep: 1,
            group: from.isGrouped ? 1 : null,
            page: 2,
          ),
          originalChapters: from,
          target: _comic(to),
        );
    expect(match(bare, const ComicChapters({'b': '47'}))?.chapterTitle, '47');
    expect(
      match(bare, const ComicChapters({'b': '第47话'}))?.chapterTitle,
      '第47话',
    );
    for (final other in [
      const ComicChapters({'x': '第47卷'}),
      const ComicChapters({'x': '第47话', 'y': '第47卷'}),
      const ComicChapters({'x': '47', 'y': '第047话'}),
      const ComicChapters({'x': '第47话（上）', 'y': '第47话（下）'}),
      const ComicChapters({'x': '第47.5话'}),
      const ComicChapters({'x': '第47-48话'}),
      const ComicChapters.grouped({
        '单行本': {'x': '047'},
      }),
    ]) {
      expect(match(bare, other), isNull, reason: '${other.toJson()}');
      expect(match(other, bare), isNull, reason: '${other.toJson()}');
    }
    const mixed = ComicChapters({'ep': '第47话', 'vol': '第47卷'});
    const volume = ComicChapters.grouped({
      '單行本': {'a': '047'},
    });
    const episodes = ComicChapters.grouped({
      '连载': {'a': '47'},
    });
    expect(match(volume, mixed)?.resumePosition?.chapterId, 'vol');
    expect(match(episodes, mixed)?.resumePosition?.chapterId, 'ep');
  });

  test('手选按原始组号和组内序号定位，仅带入确认的已读章节', () {
    const source = ComicChapters({'a': '46', 'b': '47'});
    final target = _comic(
      const ComicChapters.grouped({
        '甲': {'same': '第47话'},
        '乙': {'prev': '第46话', 'same': '第47话'},
      }),
      counts: {'same': 2},
    );
    final original = History.fromModel(
      model: _comic(source),
      ep: 2,
      page: 12,
      readChapters: {'1', '2'},
    );
    History? select(({int ep, int? group})? chapter) => mapComicSourceProgress(
      original: original,
      originalChapters: source,
      target: target,
      selectedChapter: chapter,
    );
    expect(select(null), isNull);
    expect(select((ep: 2, group: 1)), isNull);
    final result = select((ep: 2, group: 2))!;
    expect(
      result.resumePosition,
      const ReadingPosition(
        group: 2,
        groupId: '乙',
        ep: 2,
        chapterId: 'same',
        page: 12,
      ),
    );
    expect(result.maxPage, isNull);
    expect(result.readEpisode, {'2-1', '2-2'});
    expect(original.readEpisode, {'1', '2'});
  });

  test('双方均是无分章整本时按目标总页数限制进度', () {
    final original = History.fromModel(model: _comic(null), ep: 1, page: 26);
    final mapped = mapComicSourceProgress(
      original: original,
      originalChapters: null,
      target: _comic(null, maxPage: 20),
    )!;
    expect(mapped.resumePosition, const ReadingPosition(ep: 1, page: 20));
    expect(mapped.maxPage, 20);
    expect(mapped.readEpisode, {'1'});
    expect(original.page, 26);
  });
}
