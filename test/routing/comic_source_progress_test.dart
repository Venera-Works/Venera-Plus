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
