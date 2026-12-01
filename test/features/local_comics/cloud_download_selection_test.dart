import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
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
    manager.addTask(
      ImagesDownloadTask(source: source, comicId: '/paused/')
        ..isPausedByUser = true,
    );
    await manager.pendingDownloadTaskWrites;
  });
  return (manager: manager, source: source);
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
