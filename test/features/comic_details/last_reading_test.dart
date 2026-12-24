import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_details/last_reading.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/appdata.dart';

History _record(int ep, {int? group, int page = 4}) =>
    History.fromMap({
        'id': 'book',
        'type': 0,
        'time': 1,
        'ep': ep,
        'page': page,
        'group': group,
      })
      ..groupTitle = 'Old group'
      ..chapterTitle = 'Old chapter';

void main() {
  setUp(() {
    final previous = appdata.settings['language'];
    appdata.settings['language'] = 'en-US';
    addTearDown(() => appdata.settings['language'] = previous);
  });
  final chapters = ComicChapters.grouped({
    'Series': {for (var i = 1; i <= 100; i++) '$i': 'Entry $i'},
    'Empty': {},
    'Volumes': {for (var i = 1; i <= 10; i++) '$i': 'Volume $i'},
  });

  test('显式组号按当前组显示，跨组同 ID 不混用标题', () {
    expect(
      lastReadingText(_record(100, group: 1), chapters),
      'Last Reading: Series - Chapter 100/100 - Entry 100 - P4',
    );
    expect(
      lastReadingText(_record(4, group: 3), chapters),
      'Last Reading: Volumes - Chapter 4/10 - Volume 4 - P4',
    );
  });

  test('旧全局章号跨空组转换，不写回历史', () {
    final history = _record(101);
    expect(
      lastReadingText(history, chapters),
      'Last Reading: Volumes - Chapter 1/10 - Volume 1 - P4',
    );
    expect(history.group, isNull);
    expect(history.ep, 101);
    expect(history.chapterTitle, 'Old chapter');
    expect(history.groupTitle, 'Old group');
    expect(
      lastReadingText(_record(110), chapters),
      'Last Reading: Volumes - Chapter 10/10 - Volume 10 - P4',
    );
  });

  test('重排和改名按数字坐标取当前标题', () {
    const reordered = ComicChapters.grouped({
      'Volumes': {'same': 'One'},
      'Renamed': {'same': 'Intro', 'b': 'Next'},
    });
    expect(
      lastReadingText(_record(1, group: 2), reordered),
      'Last Reading: Renamed - Chapter 1/2 - Intro - P4',
    );
    expect(
      lastReadingText(_record(2, group: 1), reordered),
      'Last Reading: P4',
    );
  });

  test('空组、组号无效、目录缩短或越界只显示页码，不借用下一组', () {
    for (final history in [
      _record(1, group: 0),
      _record(1, group: 2),
      _record(1, group: 4),
      _record(101, group: 1),
      _record(11, group: 3),
      _record(0),
      _record(111),
    ]) {
      expect(lastReadingText(history, chapters), 'Last Reading: P4');
    }
    expect(
      lastReadingText(
        _record(1, group: 1, page: -1),
        const ComicChapters.grouped({}),
      ),
      'Last Reading: P1',
    );
    expect(
      lastReadingText(_record(1, group: 2), const ComicChapters({'1': 'Flat'})),
      'Last Reading: P4',
    );
  });

  test('平铺、无章节和临时目录保留既有格式', () {
    expect(
      lastReadingText(_record(2), const ComicChapters({'a': 'A', 'b': 'B'})),
      'Last Reading: Chapter 2/2 - B - P4',
    );
    expect(lastReadingText(_record(1, page: 0), null), 'Last Reading: P1');
    expect(
      lastReadingText(_record(1), const ComicChapters({})),
      'Last Reading: P4',
    );
    expect(
      lastReadingText(_record(1), const ComicChapters.pending({})),
      'Last Reading: Old chapter - P4',
    );
  });
}
