import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/translations.dart';

import '../../support/sqlite.dart';
import '../../widget_test_io.dart';

void main() {
  testWidgets(
    'cloud picker queues a whole original by default and selected chapters as images',
    (tester) async {
      final (:manager, :source) = await _preparePicker(tester);
      final comics = [
        for (final title in ['Original', 'Images'])
          ComicDetails.fromJson({
            'comicId': '/comics/$title.cbz',
            'sourceKey': source.key,
            'title': title,
            'cover': '',
            'tags': <String, List<String>>{},
            'chapters': {'one': 'Chapter one', 'two': 'Chapter two'},
          }),
      ];
      await _pumpPickerHost(tester, comics);

      await tester.tap(find.text('Original'));
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(_formatCheckbox).value, isFalse);
      expect(find.text('Chapter one'), findsNothing);
      await tester.tap(
        find.widgetWithText(FilledButton, 'Download original file'),
      );
      await tester.pumpAndSettle();
      expect(manager.downloadingTasks, hasLength(2));
      expect(
        manager.downloadingTasks.last,
        isA<CloudOriginalDownloadTask>()
            .having((task) => task.id, 'comic ID', comics.first.id)
            .having((task) => task.chapters, 'selected chapters', isNull),
      );

      await tester.tap(find.text('Images'));
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(_formatCheckbox).value, isFalse);
      await tester.tap(_formatCheckbox);
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(_formatCheckbox).value, isTrue);
      await tester.tap(find.widgetWithText(CheckboxListTile, 'Chapter two'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Download Selected'));
      await tester.pumpAndSettle();
      expect(manager.downloadingTasks, hasLength(3));
      expect(
        manager.downloadingTasks.last,
        isA<ImagesDownloadTask>()
            .having((task) => task.id, 'comic ID', comics.last.id)
            .having((task) => task.chapters, 'selected chapters', ['two']),
      );
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'single-volume archives show the volume and download status in both formats',
    (tester) async {
      final (:manager, :source) = await _preparePicker(tester);
      final previousLanguage = appdata.settings['language'];
      final previousTranslations = AppTranslation.translations;
      addTearDown(() {
        appdata.settings['language'] = previousLanguage;
        AppTranslation.translations = previousTranslations;
      });
      appdata.settings['language'] = 'zh-CN';
      await AppTranslation.init();

      ComicDetails singleVolume(String title, String volumeTitle) =>
          ComicDetails.fromJson({
            'comicId': '/comics/$title.cbz',
            'sourceKey': source.key,
            'title': title,
            'cover': '',
            'tags': <String, List<String>>{},
            'chapters': {'__root__': volumeTitle},
          });
      final fresh = singleVolume('未下载作品', '第02卷');
      final saved = singleVolume('已下载作品', 'Full book'.tl);
      await runWidgetIo(tester, () async {
        await manager.add(
          LocalComic(
            id: saved.id,
            title: saved.title,
            subtitle: '',
            tags: const [],
            directory: 'saved-images',
            chapters: saved.chapters,
            cover: '',
            comicType: saved.comicType,
            downloadedChapters: const ['__root__'],
            createdAt: DateTime(2026),
          ),
        );
      });
      await _pumpPickerHost(tester, [fresh, saved]);

      const help = '勾选则只以图片形式保存漫画，否则下载漫画源文件（如jpg/zip/pdf等）';
      final helpButton = find.byTooltip('帮助');
      await tester.tap(find.text(fresh.title));
      await tester.pumpAndSettle();
      expect(find.text('第02卷'), findsOneWidget);
      expect(find.text('已下载'), findsNothing);
      expect(find.widgetWithText(CheckboxListTile, '第02卷'), findsNothing);
      expect(tester.widget<Checkbox>(_formatCheckbox).value, isFalse);
      expect(find.text(help), findsNothing);
      await tester.tap(helpButton);
      await tester.pumpAndSettle();
      expect(find.text(help), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '确定'));
      await tester.pumpAndSettle();
      expect(find.text(help), findsNothing);
      expect(tester.widget<Checkbox>(_formatCheckbox).value, isFalse);

      await tester.tap(_formatCheckbox);
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(_formatCheckbox).value, isTrue);
      expect(find.widgetWithText(CheckboxListTile, '第02卷'), findsOneWidget);
      await tester.tap(helpButton);
      await tester.pumpAndSettle();
      expect(find.text(help), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '确定'));
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(_formatCheckbox).value, isTrue);

      final originalButton = find.widgetWithText(FilledButton, '下载原文件');
      await tester.tap(_formatCheckbox);
      await tester.pumpAndSettle();
      await tester.tap(originalButton);
      await tester.pumpAndSettle();
      expect(manager.downloadingTasks, hasLength(2));
      expect(
        manager.downloadingTasks.last,
        isA<CloudOriginalDownloadTask>()
            .having((task) => task.id, 'comic ID', fresh.id)
            .having((task) => task.chapters, 'selected chapters', isNull),
      );

      await tester.tap(find.text(saved.title));
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(_formatCheckbox).value, isFalse);
      expect(find.text('全1卷'), findsOneWidget);
      expect(find.text('已下载'), findsOneWidget);
      expect(find.text(help), findsNothing);
      expect(find.text('这部漫画已按图片保存。要追加内容，请勾选「以图片形式下载」。'), findsNothing);
      expect(tester.widget<FilledButton>(originalButton).onPressed, isNull);
      await tester.tap(_formatCheckbox);
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(_formatCheckbox).value, isTrue);
      expect(find.text('已下载'), findsOneWidget);
      final savedChapter = tester.widget<CheckboxListTile>(
        find.widgetWithText(CheckboxListTile, '全1卷'),
      );
      expect(savedChapter.value, isTrue);
      expect(savedChapter.onChanged, isNull);
      expect(manager.downloadingTasks, hasLength(2));
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'chapter drag, inversion, clear and download all respect download eligibility',
    (tester) async {
      final (:manager, :source) = await _preparePicker(tester);
      final comic = _chapterComic(source, 6);
      await runWidgetIo(tester, () async {
        await manager.add(
          LocalComic(
            id: comic.id,
            title: comic.title,
            subtitle: '',
            tags: const [],
            directory: 'saved-images',
            chapters: comic.chapters,
            cover: '',
            comicType: comic.comicType,
            downloadedChapters: const ['2'],
            createdAt: DateTime(2026),
          ),
        );
      });
      await _pumpPickerHost(tester, [comic]);
      await tester.tap(find.text(comic.title));
      await tester.pumpAndSettle();

      bool checked(int number) =>
          tester.widget<CheckboxListTile>(_chapter(number)).value == true;
      final invert = find.widgetWithText(TextButton, 'Invert Selection');
      final clear = find.widgetWithText(TextButton, 'Clear selection');
      final downloadAll = find.widgetWithText(TextButton, 'Download All');
      final conflict = find.descendant(
        of: find.byType(DownloadAsImagesTile),
        matching: find.text(
          'This comic is already saved as images. Enable Download as images to add more.',
        ),
      );

      expect(tester.widget<TextButton>(invert).onPressed, isNull);
      expect(tester.widget<TextButton>(downloadAll).onPressed, isNull);
      expect(conflict, findsOneWidget);
      expect(tester.widget<CheckboxListTile>(_chapter(1)).onChanged, isNull);
      await _dragBetweenChapters(tester, 1, 4);
      expect(find.text('Selected 0 chapters'), findsOneWidget);
      expect(checked(1), isFalse);
      expect(checked(2), isTrue);

      await tester.tap(_formatCheckbox);
      await tester.pumpAndSettle();
      expect(find.text('Volume 1'), findsWidgets);
      expect(find.text('Volume 2'), findsWidgets);
      expect(find.text('Repeated chapter 3'), findsNothing);
      await _dragBetweenChapters(tester, 2, 4);
      expect(find.text('Selected 0 chapters'), findsOneWidget);
      await _dragBetweenChapters(tester, 1, 4);
      expect(find.text('Selected 3 chapters'), findsOneWidget);
      expect(checked(1), isTrue);
      expect(checked(3), isTrue);
      expect(checked(4), isTrue);
      await _dragBetweenChapters(tester, 4, 1);
      expect(find.text('Selected 0 chapters'), findsOneWidget);
      expect(checked(1), isFalse);
      expect(checked(2), isTrue);
      expect(checked(3), isFalse);
      expect(checked(4), isFalse);

      await tester.tap(_chapter(1));
      await tester.pumpAndSettle();
      expect(find.text('Selected 1 chapters'), findsOneWidget);
      await tester.tap(_formatCheckbox);
      await tester.pumpAndSettle();
      final downloadSelected = find.widgetWithText(
        FilledButton,
        'Download Selected',
      );
      expect(find.text('Selected 0 chapters'), findsOneWidget);
      expect(tester.widget<TextButton>(invert).onPressed, isNull);
      expect(tester.widget<FilledButton>(downloadSelected).onPressed, isNull);
      expect(tester.widget<TextButton>(downloadAll).onPressed, isNull);
      expect(conflict, findsOneWidget);
      expect(checked(1), isFalse);
      expect(checked(2), isTrue);
      await tester.tap(_formatCheckbox);
      await tester.pumpAndSettle();
      expect(checked(1), isFalse);
      expect(find.text('Selected 0 chapters'), findsOneWidget);
      expect(tester.widget<TextButton>(downloadAll).onPressed, isNotNull);
      expect(conflict, findsNothing);

      await tester.tap(_chapter(1));
      await tester.tap(invert);
      await tester.pumpAndSettle();
      expect(find.text('Selected 4 chapters'), findsOneWidget);
      expect(checked(1), isFalse);
      expect(checked(3), isTrue);
      expect(checked(4), isTrue);
      await tester.tap(clear);
      await tester.pumpAndSettle();
      expect(find.text('Selected 0 chapters'), findsOneWidget);
      expect(checked(2), isTrue);
      expect(checked(3), isFalse);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Download Selected'),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(downloadAll);
      await tester.pumpAndSettle();
      expect(
        manager.downloadingTasks.last,
        isA<ImagesDownloadTask>().having(
          (task) => task.chapters,
          'downloadable chapters',
          ['1', '3', '4', '5', '6'],
        ),
      );
    },
  );

  testWidgets(
    'chapter drag continues selecting and cancelling at scrolling edges',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final (:source, manager: _) = await _preparePicker(tester);
      final comic = _chapterComic(source, 30);
      await _pumpPickerHost(tester, [comic]);
      await tester.tap(find.text(comic.title));
      await tester.pumpAndSettle();

      final list = find.byType(ListView);
      final position = tester.widget<ListView>(list).controller!.position;
      final viewport = tester.getRect(list);
      final drag = await tester.startGesture(tester.getCenter(_chapter(1)));
      await tester.pump(const Duration(milliseconds: 600));
      await drag.moveTo(Offset(viewport.center.dx, viewport.bottom - 2));
      await _advanceDrag(tester);
      expect(position.pixels, greaterThan(200));
      final selected = find
          .byWidgetPredicate(
            (widget) =>
                widget is CheckboxListTile &&
                widget.value == true &&
                widget.onChanged != null,
          )
          .hitTestable();
      expect(selected, findsWidgets);
      final fartherChapter = tester.widget<CheckboxListTile>(selected.last);
      expect(
        int.parse((fartherChapter.title as Text).data!.split(' ').last),
        greaterThan(6),
      );
      await drag.up();
      await tester.pumpAndSettle();
      final scrolled = position.pixels;
      await tester.pump(const Duration(milliseconds: 300));
      expect(position.pixels, scrolled);

      final cancel = await tester.startGesture(tester.getCenter(selected.last));
      await tester.pump(const Duration(milliseconds: 600));
      await cancel.moveTo(Offset(viewport.center.dx, viewport.top + 2));
      await _advanceDrag(tester);
      await cancel.up();
      await tester.pumpAndSettle();
      expect(position.pixels, lessThan(scrolled - 200));
      expect(selected, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cancelling and disposing a drag stop edge scrolling', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(400, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final (:manager, :source) = await _preparePicker(tester);
    final comic = _chapterComic(source, 30);
    await _pumpPickerHost(tester, [comic]);
    await tester.tap(find.text(comic.title));
    await tester.pumpAndSettle();

    final list = find.byType(ListView);
    final controller = tester.widget<ListView>(list).controller!;
    final position = controller.position;
    final viewport = tester.getRect(list);
    final edge = Offset(viewport.center.dx, viewport.bottom - 2);
    final drag = await tester.startGesture(tester.getCenter(_chapter(1)));
    await tester.pump(const Duration(milliseconds: 600));
    await drag.moveTo(edge);
    await _advanceDrag(tester);
    expect(position.pixels, greaterThan(200));
    await drag.cancel();
    await tester.pump();
    final stoppedAt = position.pixels;
    final countFinder = find.textContaining(RegExp(r'^Selected \d+ chapters$'));
    final countAfterCancel = tester.widget<Text>(countFinder).data;
    expect(countAfterCancel, isNot('Selected 0 chapters'));
    await _advanceDrag(tester);
    expect(position.pixels, stoppedAt);
    expect(tester.widget<Text>(countFinder).data, countAfterCancel);

    final middleChapter = find.byType(CheckboxListTile).hitTestable().first;
    final activeDrag = await tester.startGesture(
      tester.getCenter(middleChapter),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await activeDrag.moveTo(edge);
    await _advanceDrag(tester);
    expect(position.pixels, greaterThan(stoppedAt));
    await tester.pumpWidget(const SizedBox.shrink());
    final afterDispose = position.pixels;
    await activeDrag.cancel();
    await _advanceDrag(tester);
    expect(controller.hasClients, isFalse);
    expect(position.pixels, afterDispose);
    expect(manager.downloadingTasks, hasLength(1));
    expect(tester.takeException(), isNull);

    await _pumpPickerHost(tester, [comic]);
    await tester.tap(find.text(comic.title));
    await tester.pumpAndSettle();
    expect(find.text('Selected 0 chapters'), findsOneWidget);
    expect(tester.widget<ListView>(list).controller!.offset, 0);
  });
}

ComicDetails _chapterComic(ComicSource source, int count) =>
    ComicDetails.fromJson({
      'comicId': '/comics/grouped/',
      'sourceKey': source.key,
      'title': 'Grouped comic',
      'cover': '',
      'tags': <String, List<String>>{},
      'chapters': {
        'Volume 1': {for (var n = 1; n <= 3; n++) '$n': 'Chapter $n'},
        'Volume 2': {
          '3': 'Repeated chapter 3',
          for (var n = 4; n <= count; n++) '$n': 'Chapter $n',
        },
      },
    });

Finder _chapter(int number) =>
    find.widgetWithText(CheckboxListTile, 'Chapter $number');

Future<void> _dragBetweenChapters(WidgetTester tester, int from, int to) async {
  final drag = await tester.startGesture(tester.getCenter(_chapter(from)));
  await tester.pump(const Duration(milliseconds: 600));
  await drag.moveTo(tester.getCenter(_chapter(to)));
  await tester.pump();
  await drag.up();
  await tester.pumpAndSettle();
}

Future<void> _advanceDrag(WidgetTester tester) async {
  for (var frame = 0; frame < 30; frame++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

Finder get _formatCheckbox => find.descendant(
  of: find.byType(DownloadAsImagesTile),
  matching: find.byType(Checkbox),
);

Future<({LocalManager manager, ComicSource source})> _preparePicker(
  WidgetTester tester,
) async {
  final root = Directory.systemTemp.createTempSync('cloud-download-picker-');
  App.dataPath = App.cachePath = root.path;
  File('${root.path}/local_path').writeAsStringSync(root.path);
  final manager = LocalManager();
  LocalManager.debugSkipComicSourceInit = true;
  final source = RemoteLibrarySource.create();
  ComicSourceManager().add(source);
  addTearDown(() async {
    await runWidgetIo(tester, () async {
      await manager.pendingDownloadTaskWrites;
      LocalManager.resetForTesting();
      ComicSourceManager().remove(source.key);
      await RemoteLibrarySource.resetCacheForTesting();
      await root.delete(recursive: true);
    });
  });
  await runWidgetIo(tester, () async {
    await manager.init();
    // 保持队列繁忙，让选章测试只验证入队。
    manager.addTask(_PickerQueueSentinel());
    await manager.pendingDownloadTaskWrites;
  });
  return (manager: manager, source: source);
}

final class _PickerQueueSentinel extends Fake implements DownloadTask {
  @override
  String get id => '/picker-sentinel/';

  @override
  ComicType get comicType => ComicType.local;

  @override
  bool get isPaused => false;

  @override
  Map<String, dynamic> toJson() => {'id': id};
}

Future<void> _pumpPickerHost(WidgetTester tester, List<ComicDetails> comics) =>
    tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                for (final comic in comics)
                  FilledButton(
                    onPressed: () => downloadComicChapters(context, comic),
                    child: Text(comic.title),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
