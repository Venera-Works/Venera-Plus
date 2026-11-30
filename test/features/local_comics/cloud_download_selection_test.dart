import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';

import '../../support/sqlite.dart';
import '../../widget_test_io.dart';

void main() {
  testWidgets(
    'cloud picker queues a whole original by default and selected chapters as images',
    (tester) async {
      final root = Directory.systemTemp.createTempSync(
        'cloud-download-picker-',
      );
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
      await tester.pumpWidget(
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

      final asImages = find.widgetWithText(
        CheckboxListTile,
        'Download as images',
      );
      await tester.tap(find.text('Original'));
      await tester.pumpAndSettle();
      expect(tester.widget<CheckboxListTile>(asImages).value, isFalse);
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
      expect(tester.widget<CheckboxListTile>(asImages).value, isFalse);
      await tester.tap(asImages);
      await tester.pumpAndSettle();
      expect(tester.widget<CheckboxListTile>(asImages).value, isTrue);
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
}
