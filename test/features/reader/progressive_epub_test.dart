import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/features/reader/reader_page.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';

void main() {
  testWidgets('渐进 EPUB 保留跳页目标，临时末页不读完也不换卷', (tester) async {
    final settings = Map<String, dynamic>.from(
      jsonDecode(jsonEncode(appdata.toJson()['settings'])),
    );
    final history = HistoryManager.cache;
    final favorites = LocalFavoritesManager.cache;
    final events = <ReaderChapterCompletedEvent>[];
    final records = _History();
    final oldImageCacheSize =
        PaintingBinding.instance.imageCache.maximumSizeBytes;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      configureReaderChapterCompletedHandler(null);
      HistoryManager.cache = history;
      LocalFavoritesManager.cache = favorites;
      appdata.settings.replaceAll(settings);
      PaintingBinding.instance.imageCache.maximumSizeBytes = oldImageCacheSize;
    });
    configureReaderChapterCompletedHandler(events.add);
    HistoryManager.cache = records;
    LocalFavoritesManager.cache = _Favorites();
    appdata.settings['comicSpecificSettings'] = <String, dynamic>{};
    appdata.settings['deviceSpecificSettings'] = <String, dynamic>{};
    appdata.settings['readerMode'] = 'galleryLeftToRight';
    appdata.settings['readerScreenPicNumberForLandscape'] = 1;
    appdata.settings['readerScreenPicNumberForPortrait'] = 1;
    appdata.settings['enablePageAnimation'] = false;
    appdata.settings['enableTurnPageByVolumeKey'] = false;
    appdata.settings['showSingleImageOnFirstPage'] = false;
    appdata.settings['splitDualPage'] = false;
    appdata.settings['preloadImageCount'] = 0;

    final key = GlobalKey<_ReaderState>();
    await tester.pumpWidget(MaterialApp(home: _Reader(key: key)));
    await tester.pump(const Duration(milliseconds: 250));
    final reader = key.currentState!;
    final pages = _Pages();
    final controller = _Controller(reader);
    var demands = 0;
    reader.images = pages;
    reader.imageViewController = controller;
    reader.onIndexDemand = () => demands++;
    reader.onReaderContentReady();
    reader.updateHistory();
    await tester.pump();
    expect(reader.hasMoreImages, isTrue);
    expect(reader.maxPage, 1);
    expect(records.positions, [(1, null)]);
    expect(events, isEmpty);

    // 使用音量键的实际翻页入口，若翻页没有被消费会直接进入下一卷。
    reader.onDown();
    expect(reader.chapter, 1);
    expect(reader.pendingNavigationPage, 2);
    expect(demands, greaterThan(0));
    expect(controller.destinations, isEmpty);

    // 跳页取代尚未完成的翻页。中间的布局回调不能提交临时末页。
    expect(reader.toPage(4, animated: false), isTrue);
    final command = reader.pendingNavigationCommandId;
    expect(command, isNotNull);
    for (final page in [2, 3]) {
      pages.append();
      reader.resumeIndexedNavigation();
      reader.setPage(
        page,
        source: ReadingNavigationSource.layout,
        navigationCompleted: true,
      );
      await tester.pump();
      expect(reader.waitingForIndex, isTrue);
      expect(reader.pendingNavigationCommandId, command);
      expect(reader.pendingNavigationPage, 4);
      expect(controller.destinations, isEmpty);
      expect(records.positions, [(1, null)]);
      expect(reader.chapter, 1);
      expect(events, isEmpty);
    }
    pages.append();
    reader.resumeIndexedNavigation();
    await tester.pump();
    expect(controller.destinations, [4]);
    expect(reader.page, 4);
    expect(reader.pendingNavigationCommandId, isNull);
    expect(records.positions, [(1, null), (4, null)]);
    expect(events, isEmpty);

    // 最后一个描述不再产生新图，同一位置现在才是真正的章末。
    pages.complete = true;
    reader.updateHistory();
    reader.notifyChapterCompletedIfNeeded();
    await tester.pump();
    expect(reader.hasMoreImages, isFalse);
    expect(records.positions.last, (4, 4));
    expect(events.single.chapterKey, '01.epub');
    expect(events.single.isLastChapter, isFalse);
    reader.onDown();
    await tester.pump();
    expect(reader.chapter, 2);
    expect(reader.page, 1);
    expect(events, hasLength(1));
    expect(tester.takeException(), isNull);
  });
}

// 只模拟逐步到达的图片和完成标志，分页、命令处理和章末通知走 ReaderState。
class _Pages extends Fake implements RemoteEpubChapter {
  final _keys = ['page-1'];
  void append() => _keys.add('page-${length + 1}');
  @override
  bool complete = false;
  @override
  int get length => _keys.length;
  @override
  bool get isEmpty => _keys.isEmpty;
  @override
  bool get isNotEmpty => _keys.isNotEmpty;
  @override
  String operator [](int index) => _keys[index];
}

class _Controller extends Fake implements ReaderImageViewController {
  _Controller(this.reader);
  final ReaderState reader;
  final destinations = <int>[];
  @override
  bool toNextPage() => false;
  @override
  bool toChapter(int chapter, {bool toLastPage = false}) => false;
  @override
  bool isAtLastVisualPartOfSource() => true;
  @override
  void toPage(int page) {
    destinations.add(page);
    reader.setPage(page);
  }
}

class _Reader extends Reader {
  _Reader({super.key})
    : super(
        type: ComicType.local,
        cid: 'progressive',
        name: 'EPUB',
        author: '',
        tags: const [],
        chapters: const ComicChapters({'01.epub': '第一卷', '02.epub': '第二卷'}),
        initialPage: 1,
        history: History.fromMap({
          'id': 'progressive',
          'type': ComicType.local.value,
          'time': 0,
          'ep': 1,
          'page': 1,
          'maxPage': 1,
        }),
      );
  @override
  ReaderState createState() => _ReaderState();
}

class _ReaderState extends ReaderState {
  @override
  void setImageCacheSize() {}
  @override
  void initReaderWindow() {}
  @override
  void disposeReaderWindow() {}
  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

class _History extends HistoryManager {
  _History() : super.create();
  final positions = <(int, int?)>[];
  @override
  Future<History> resolveReadingProgressCatalog(
    History fallback,
    ReadingCatalog catalog,
  ) async => fallback;
  @override
  ReadingProgress recordReadingProgress(
    History item, {
    required ReadingPosition position,
    required ReadingNavigationSource source,
    String? sessionRoundId,
    String? commandId,
    ReadingCatalog? catalog,
    ReadingProgress? observedProgress,
    void Function(String commandId, ReadingProgress progress)?
    onLocalProgressRecorded,
  }) {
    positions.add((position.page, item.maxPage));
    return ReadingProgress.seed(position, catalog: catalog);
  }

  @override
  Future<void> addReadDuration(History history, Duration duration) async {}
  @override
  Future<void> flushReadingProgress({String? id, ComicType? type}) async {}
}

class _Favorites extends Fake implements LocalFavoritesManager {
  @override
  void onRead(String id, ComicType type) {}
}
