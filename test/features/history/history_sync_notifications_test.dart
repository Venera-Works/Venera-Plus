import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import '../../support/sqlite.dart';

History _history() => History.fromMap({
  'id': 'reading',
  'type': ComicType.local.value,
  'time': DateTime(2020).millisecondsSinceEpoch,
  'title': 'Reading',
  'subtitle': '',
  'cover': '',
  'ep': 1,
  'page': 1,
});

void main() {
  group(
    'durable history synchronization notifications',
    () {
      late Directory directory;
      late HistoryManager manager;
      late DataSync sync;
      late Map<String, dynamic> previousSettings;
      late Map<String, dynamic> previousImplicit;

      setUp(() async {
        directory = Directory.systemTemp.createTempSync('history-sync-events-');
        App.dataPath = directory.path;
        App.cachePath = directory.path;
        previousSettings = Map<String, dynamic>.from(
          appdata.toJson()['settings'],
        );
        previousImplicit = Map<String, dynamic>.from(appdata.implicitData);
        appdata.settings['webdav'] = ['https://example.com/dav', '', ''];
        appdata.settings.remove('syncRemoteLocation');
        appdata.implicitData.clear();
        DataSync.resetForTesting();
        DataSync.debugDisableWindowCloseHandler = true;
        HistoryManager.cache = null;
        LocalFavoritesManager.cache = null;
        manager = HistoryManager();
        await manager.init();
        await LocalFavoritesManager().init();
        sync = DataSync();
        configureHistoryDataChangedHandler(sync.onDataChanged);
      });

      tearDown(() async {
        configureHistoryDataChangedHandler(null);
        await manager.flushReadingProgress();
        await manager.waitForAsyncWrites();
        DataSync.resetForTesting();
        manager.close();
        LocalFavoritesManager().close();
        HistoryManager.cache = null;
        LocalFavoritesManager.cache = null;
        appdata.settings.replaceAll(previousSettings);
        appdata.implicitData
          ..clear()
          ..addAll(previousImplicit);
        await appdata.saveData(false);
        await directory.delete(recursive: true);
      });

      test(
        'sync sees edits immediately while durable listeners wait for SQLite',
        () async {
          final item = _history();
          manager.addHistory(item);
          appdata.implicitData['webdavSyncPending'] = false;
          final persistedPages = <int>[];
          final persistedDurations = <int>[];
          configureHistoryDataChangedHandler(() {
            persistedPages.add(
              manager.imageFavoritesDatabase
                      .select('SELECT page FROM history;')
                      .single['page']
                  as int,
            );
            persistedDurations.add(manager.getTotalReadDurationMs());
            sync.onDataChanged();
          });

          manager.recordReadingProgress(
            item,
            position: const ReadingPosition(ep: 1, page: 2),
            source: ReadingNavigationSource.userForward,
          );
          expect(persistedPages, isEmpty);
          expect(sync.hasPendingChanges, isTrue);
          await manager.flushReadingProgress();
          expect(persistedPages, [2]);
          expect(sync.hasPendingChanges, isTrue);

          appdata.implicitData['webdavSyncPending'] = false;
          await manager.addReadDuration(item, Duration.zero);
          expect(sync.hasPendingChanges, isFalse);
          final writing = manager.addReadDuration(
            item,
            const Duration(seconds: 3),
          );
          expect(sync.hasPendingChanges, isTrue);
          expect(persistedDurations.last, 0);
          await writing;
          expect(persistedDurations.last, 3000);
        },
      );

      final deletions = <String, void Function(HistoryManager, History)>{
        'single deletion': (manager, item) =>
            manager.remove(item.id, item.type),
        'batch deletion': (manager, item) =>
            manager.batchDeleteHistories([ComicID(item.type, item.id)]),
        'clear history': (manager, item) => manager.clearHistory(),
        'expiration cleanup': (manager, item) =>
            manager.clearExpiredHistory(30),
        'unfavorited cleanup': (manager, item) =>
            manager.clearUnfavoritedHistory(),
      };
      for (final deletion in deletions.entries) {
        test(
          '${deletion.key} marks sync pending and preserves statistics',
          () async {
            final item = _history();
            manager.addHistory(item);
            await manager.addReadDuration(item, const Duration(seconds: 3));
            appdata.implicitData['webdavSyncPending'] = false;
            final counts = <int>[];
            configureHistoryDataChangedHandler(() {
              counts.add(manager.count());
              expect(manager.getTotalReadDurationMs(), 3000);
              expect(manager.countWithReadDuration(), 1);
              sync.onDataChanged();
            });

            deletion.value(manager, item);
            await manager.waitForAsyncWrites();

            expect(counts, [0]);
            expect(sync.hasPendingChanges, isTrue);
          },
        );
      }

      test('单独清空统计持久化后触发同步，保留阅读进度', () async {
        final item = _history();
        manager.addHistory(item);
        await manager.addReadDuration(item, const Duration(seconds: 3));
        appdata.implicitData['webdavSyncPending'] = false;
        final durations = <int>[];
        configureHistoryDataChangedHandler(() {
          durations.add(manager.getTotalReadDurationMs());
          expect(manager.find(item.id, item.type)!.page, item.page);
          sync.onDataChanged();
        });

        await manager.clearReadingStatistics();
        expect(durations, [0]);
        expect(sync.hasPendingChanges, isTrue);
        expect(manager.count(), 1);

        appdata.implicitData['webdavSyncPending'] = false;
        await manager.clearReadingStatistics();
        expect(durations, [0]);
        expect(sync.hasPendingChanges, isFalse);
      });

      test(
        'image-favorite insertions and deletion notify after committing the shared database',
        () {
          final image = ImageFavorite(
            1,
            'page.jpg',
            false,
            'chapter',
            'reading',
            1,
            'source',
            'Chapter',
          );
          final comic = ImageFavoritesComic(
            'reading',
            [
              ImageFavoritesEp('chapter', 1, [image], 'Chapter', 1),
            ],
            'Reading',
            'source',
            [],
            [],
            DateTime(2020),
            '',
            {},
            '',
            1,
          );
          final counts = <int>[];
          configureHistoryDataChangedHandler(() {
            counts.add(ImageFavoriteManager().length);
            sync.onDataChanged();
          });

          ImageFavoriteManager().addOrUpdateOrDelete(comic);
          appdata.implicitData['webdavSyncPending'] = false;
          ImageFavoriteManager().deleteImageFavorite([image]);

          expect(counts, [1, 0]);
          expect(sync.hasPendingChanges, isTrue);
        },
      );

      test(
        'empty cleanup and view refreshes do not schedule synchronization',
        () async {
          manager.clearHistory();
          manager.clearExpiredHistory(30);
          manager.clearUnfavoritedHistory();
          manager.notifyChanges();
          ImageFavoriteManager().notifyChanges();
          appdata.settings['moveFavoriteAfterRead'] = 'start';
          LocalFavoritesManager().onRead('missing', ComicType.local);
          ComicSourceManager().updateAvailableUpdates({'sample': '2.0'});
          ComicSourceManager().clearSourceUpdate('sample');
          await ComicSourceManager().refreshRuntimeSources();
          await manager.waitForAsyncWrites();

          expect(sync.hasPendingChanges, isFalse);
          manager.addHistory(_history());
          await manager.waitForAsyncWrites();
          expect(sync.hasPendingChanges, isTrue);
        },
      );
    },
    skip: !isSqliteAvailable() ? 'SQLite not available' : false,
  );
}
