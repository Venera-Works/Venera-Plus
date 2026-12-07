import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import '../support/sqlite.dart';

void main() {
  group(
    'cache file and database operations',
    () {
      late Directory directory;

      setUp(() async {
        directory = await Directory.systemTemp.createTemp('venera-cache-');
        App.dataPath = (await Directory(
          '${directory.path}/data',
        ).create()).path;
        App.cachePath = (await Directory(
          '${directory.path}/files',
        ).create()).path;
        CacheManager.debugDisableInitialScan = true;
      });

      tearDown(() async {
        await CacheManager.resetForTesting();
        await directory.delete(recursive: true);
      });

      test('checkCache resets checking flag after failure', () async {
        final manager = CacheManager();
        var checkCount = 0;
        CacheManager.debugOnCheckCacheStart = () {
          if (++checkCount == 1) {
            throw StateError('forced cache check failure');
          }
        };
        await expectLater(manager.checkCache(), throwsStateError);
        await manager.checkCache();
        expect(checkCount, 2);
      });

      test('failed initial scan keeps sizes tracked during the scan', () async {
        CacheManager.debugDisableInitialScan = false;
        final started = Completer<void>();
        final release = Completer<void>();
        CacheManager.debugScanDirOverride = (dbPath, root) async {
          if (!started.isCompleted) started.complete();
          await release.future;
          throw StateError('forced cache check failure');
        };
        final manager = CacheManager();
        await started.future;
        await manager.writeCache('key', [1, 2, 3]);
        release.complete();
        await manager.debugInitialScanTask;
        expect(manager.currentSize, 3);
        expect(await (await manager.findCache('key'))!.readAsBytes(), [
          1,
          2,
          3,
        ]);
      });

      test(
        'replacement keeps only the new file and updates tracked size',
        () async {
          final manager = CacheManager();
          await manager.writeCache('same-key', [1, 2, 3]);
          final oldFile = (await manager.findCache('same-key'))!;
          await manager.writeCache('same-key', [4, 5]);
          final replacement = (await manager.findCache('same-key'))!;
          expect(await replacement.readAsBytes(), [4, 5]);
          expect(await oldFile.exists(), isFalse);
          expect(manager.currentSize, 2);
          await manager.delete('same-key');
          expect(await manager.findCache('same-key'), isNull);
          expect(manager.currentSize, 0);
        },
      );

      test('queued writes delete and clear follow invocation order', () async {
        final manager = CacheManager();
        final first = manager.writeCache('same', [1]);
        final second = manager.writeCache('same', [2, 2]);
        final removed = manager.delete('same');
        final third = manager.writeCache('same', [3, 3, 3]);
        await Future.wait([first, second, removed, third]);
        expect(await (await manager.findCache('same'))!.readAsBytes(), [
          3,
          3,
          3,
        ]);
        expect(manager.currentSize, 3);

        final beforeClear = manager.writeCache('before-clear', [4, 4]);
        final clear = manager.clear();
        final afterClear = manager.writeCache('after-clear', [5]);
        await Future.wait([beforeClear, clear, afterClear]);
        expect(await manager.findCache('same'), isNull);
        expect(await manager.findCache('before-clear'), isNull);
        expect(await (await manager.findCache('after-clear'))!.readAsBytes(), [
          5,
        ]);
        expect(manager.currentSize, 1);
      });

      test('lookup removes expired files and renews valid entries', () async {
        final manager = CacheManager();
        await manager.writeCache('expired', [1, 2], -1);
        expect(await manager.findCache('expired'), isNull);
        expect(manager.currentSize, 0);

        await manager.writeCache('valid', [3], 1000);
        final beforeLookup = DateTime.now().millisecondsSinceEpoch;
        expect(await manager.findCache('valid'), isNotNull);
        final db = sqlite3.open('${App.dataPath}/cache.db');
        try {
          final expires =
              db.select('SELECT expires FROM cache WHERE key = ?;', [
                    'valid',
                  ]).single['expires']
                  as int;
          expect(
            expires,
            greaterThanOrEqualTo(beforeLookup + 7 * 24 * 60 * 60 * 1000),
          );
        } finally {
          db.dispose();
        }
      });

      test('a missing file invalidates its database entry', () async {
        final manager = CacheManager();
        await manager.writeCache('missing', [1, 2, 3]);
        final file = (await manager.findCache('missing'))!;
        await file.delete();
        expect(await manager.findCache('missing'), isNull);
        final db = sqlite3.open('${App.dataPath}/cache.db');
        try {
          expect(
            db.select('SELECT * FROM cache WHERE key = ?;', ['missing']),
            isEmpty,
          );
        } finally {
          db.dispose();
        }
      });

      test('非空查询只清除指定的空缓存，默认查询仍接受空值', () async {
        final manager = CacheManager();
        await manager.writeCache('empty-cover', []);
        await manager.writeCache('empty-data', []);
        await manager.writeCache('valid-cover', [1, 2, 3]);
        final emptyFile = (await manager.findCache('empty-cover'))!;
        expect(await emptyFile.length(), 0);

        expect(
          await manager.findCache('empty-cover', requireNonEmpty: true),
          isNull,
        );
        expect(await emptyFile.exists(), isFalse);
        final db = sqlite3.open('${App.dataPath}/cache.db');
        try {
          expect(
            db
                .select('SELECT key FROM cache ORDER BY key;')
                .map((row) => row['key']),
            ['empty-data', 'valid-cover'],
          );
        } finally {
          db.close();
        }

        expect(await (await manager.findCache('empty-data'))!.length(), 0);
        final valid = await manager.findCache(
          'valid-cover',
          requireNonEmpty: true,
        );
        expect(await valid!.readAsBytes(), [1, 2, 3]);
        expect(manager.currentSize, 3);
      });

      test('清理空缓存与同键写入按入队顺序保留新的有效数据', () async {
        final manager = CacheManager();
        const key = 'rewritten-cover';
        await manager.writeCache(key, []);
        final emptyFile = (await manager.findCache(key))!;

        final staleLookup = manager.findCache(key, requireNonEmpty: true);
        final replacement = manager.writeCache(key, [4, 5]);
        final nextLookup = manager.findCache(key, requireNonEmpty: true);

        expect(await staleLookup, isNull);
        await replacement;
        expect(await emptyFile.exists(), isFalse);
        expect(await (await nextLookup)!.readAsBytes(), [4, 5]);
        expect(manager.currentSize, 2);
      });

      test(
        'startup scan does not block lookups and discards stale totals',
        () async {
          CacheManager.debugDisableInitialScan = false;
          final started = Completer<void>();
          final release = Completer<int>();
          var scanCount = 0;
          CacheManager.debugScanDirOverride = (dbPath, root) async {
            if (++scanCount == 1) {
              started.complete();
              return release.future;
            }
            return 3;
          };
          final manager = CacheManager();
          await started.future;
          await manager.writeCache('new', [1, 2, 3]);
          expect(await manager.findCache('new'), isNotNull);
          release.complete(999);
          await manager.debugInitialScanTask;
          expect(scanCount, 2);
          expect(manager.currentSize, 3);
          expect(await (await manager.findCache('new'))!.readAsBytes(), [
            1,
            2,
            3,
          ]);
        },
      );

      test('a scan started before clear cannot restore old totals', () async {
        CacheManager.debugDisableInitialScan = false;
        final started = Completer<void>();
        final release = Completer<int>();
        var scanCount = 0;
        CacheManager.debugScanDirOverride = (dbPath, root) async {
          if (++scanCount == 1) {
            started.complete();
            return release.future;
          }
          return 0;
        };
        final manager = CacheManager();
        await started.future;
        await manager.writeCache('old', [1, 2, 3]);
        await manager.clear();
        release.complete(500);
        await manager.debugInitialScanTask;
        expect(scanCount, 2);
        expect(manager.currentSize, 0);
        expect(await manager.findCache('old'), isNull);
      });

      test(
        'reopened scan keeps managed files and removes orphaned files',
        () async {
          final first = CacheManager();
          await first.writeCache('persisted', [1, 2, 3]);
          await CacheManager.resetForTesting();
          final orphan = File('${CacheManager.cachePath}/orphan');
          await orphan.writeAsBytes([9, 9]);
          final reopened = CacheManager();
          await reopened.debugInitialScanTask;
          expect(reopened.currentSize, 3);
          expect(await orphan.exists(), isFalse);
          expect(await (await reopened.findCache('persisted'))!.readAsBytes(), [
            1,
            2,
            3,
          ]);
        },
      );

      test(
        'database lock wait leaves the foreground event loop available',
        () async {
          final manager = CacheManager();
          await manager.writeCache('locked', [1, 2, 3]);
          final locker = sqlite3.open('${App.dataPath}/cache.db');
          final started = ReceivePort();
          CacheManager.debugBeforeLookup = started.sendPort;
          var locked = false;
          try {
            locker.execute('BEGIN EXCLUSIVE;');
            locked = true;
            final lookup = manager.findCache('locked');
            // The message is sent by the worker before attempting the locked DB.
            // Its receipt requires the foreground isolate to remain responsive.
            await started.first;
            locker.execute('COMMIT;');
            locked = false;
            expect(await (await lookup)!.readAsBytes(), [1, 2, 3]);
          } finally {
            if (locked) locker.execute('ROLLBACK;');
            locker.dispose();
            started.close();
            CacheManager.debugBeforeLookup = null;
          }
        },
      );

      test('image lookups interleave between cleanup batches', () async {
        final manager = CacheManager();
        for (var index = 0; index < 21; index++) {
          await manager.writeCache('expired-$index', [index], -1);
        }
        await manager.writeCache('live', [9, 9]);
        var completed = false;
        final cleanup = manager.checkCache().then((_) => completed = true);
        expect(await manager.findCache('live'), isNotNull);
        expect(completed, isFalse);
        await cleanup;
        expect(manager.currentSize, 2);
      });

      test(
        'scan IO failure after a mutation retries the persisted total',
        () async {
          await CacheManager().writeCache('existing', [7, 8]);
          await CacheManager.resetForTesting();
          final started = Completer<void>();
          final release = Completer<void>();
          var scans = 0;
          CacheManager.debugScanDirOverride = (dbPath, root) async {
            if (++scans == 1) {
              started.complete();
              await release.future;
              throw const FileSystemException('File disappeared during scan');
            }
            return 5;
          };
          final manager = CacheManager();
          await started.future;
          await manager.writeCache('new', [1, 2, 3]);
          release.complete();
          await manager.debugInitialScanTask;
          expect(scans, 2);
          expect(manager.currentSize, 5);
          expect(await (await manager.findCache('existing'))!.readAsBytes(), [
            7,
            8,
          ]);
        },
      );

      test('failed cleanup still drains queued writes during reset', () async {
        final manager = CacheManager();
        await manager.writeCache('expired', [1, 2, 3], -1);
        final db = sqlite3.open('${App.dataPath}/cache.db');
        try {
          db.execute('''
            CREATE TRIGGER fail_cache_delete BEFORE DELETE ON cache
            BEGIN SELECT RAISE(ABORT, 'forced cleanup failure'); END;
          ''');
        } finally {
          db.close();
        }
        final cleanup = expectLater(
          manager.checkCache(),
          throwsA(isA<SqliteException>()),
        );
        final write = manager.writeCache('new', [4, 4]);
        final reset = CacheManager.resetForTesting();
        await Future.wait([cleanup, write, reset]);
        final restoredDb = sqlite3.open('${App.dataPath}/cache.db');
        try {
          restoredDb.execute('DROP TRIGGER fail_cache_delete;');
        } finally {
          restoredDb.close();
        }
        final reopened = CacheManager();
        await reopened.debugInitialScanTask;
        expect(reopened.currentSize, 2);
        expect(await (await reopened.findCache('new'))!.readAsBytes(), [4, 4]);
        expect(await reopened.findCache('expired'), isNull);
      });

      test('automatic cleanup respects the configured size limit', () async {
        final manager = CacheManager()..setLimitSize(0);
        await manager.writeCache('over-limit', [1, 2, 3]);
        await manager.checkCache();
        expect(manager.currentSize, 0);
        expect(await manager.findCache('over-limit'), isNull);
      });

      for (final clearDuringFallback in [false, true]) {
        test(
          'repeated mutations converge and enforce the old baseline (clear: $clearDuringFallback)',
          () async {
            await CacheManager().writeCache('existing', Uint8List(1 << 20));
            await CacheManager.resetForTesting();
            final started = List.generate(3, (_) => Completer<void>());
            final release = List.generate(3, (_) => Completer<void>());
            addTearDown(() {
              for (final gate in release) {
                if (!gate.isCompleted) gate.complete();
              }
            });
            var scans = 0;
            CacheManager.debugScanDirOverride = (dbPath, root) async {
              final attempt = scans++;
              if (attempt < release.length) {
                started[attempt].complete();
                await release[attempt].future;
              }
              return Directory(root)
                  .listSync(recursive: true)
                  .whereType<File>()
                  .fold<int>(0, (sum, file) => sum + file.lengthSync());
            };
            final manager = CacheManager()..setLimitSize(1);
            for (var attempt = 0; attempt < 2; attempt++) {
              await started[attempt].future;
              await manager.writeCache('new-$attempt', [1, 2]);
              release[attempt].complete();
            }
            await started[2].future;
            final queuedMutation = clearDuringFallback
                ? manager.clear()
                : manager.writeCache('late', [3, 4]);
            expect(manager.currentSize, 4);
            release[2].complete();
            await queuedMutation;
            await manager.debugInitialScanTask;
            await manager.checkCache();
            expect(scans, 3);
            expect(manager.currentSize, clearDuringFallback ? 0 : 6);
            expect(await manager.findCache('existing'), isNull);
            for (final key in ['new-0', 'new-1', 'late']) {
              expect(
                await manager.findCache(key),
                clearDuringFallback ? isNull : isNotNull,
              );
            }
          },
        );
      }

      test(
        'a later write recovers the existing baseline after an initial IO failure',
        () async {
          await CacheManager().writeCache('existing', [7, 8]);
          await CacheManager.resetForTesting();
          var scans = 0;
          CacheManager.debugScanDirOverride = (dbPath, root) async {
            if (++scans == 1) {
              throw const FileSystemException('temporary scan failure');
            }
            return Directory(root)
                .listSync(recursive: true)
                .whereType<File>()
                .fold<int>(0, (sum, file) => sum + file.lengthSync());
          };
          final manager = CacheManager();
          await manager.debugInitialScanTask;
          expect(manager.currentSize, 0);
          await manager.writeCache('new', [1, 2, 3]);
          await manager.debugCurrentScanTask;
          expect(scans, 2);
          expect(manager.currentSize, 5);
          expect(await (await manager.findCache('existing'))!.readAsBytes(), [
            7,
            8,
          ]);
        },
      );

      test(
        'lowering the size limit schedules cleanup before later lookups',
        () async {
          final manager = CacheManager();
          await manager.writeCache('existing', [1, 2, 3]);
          manager.setLimitSize(0);
          expect(await manager.findCache('existing'), isNull);
          await manager.checkCache();
          expect(manager.currentSize, 0);
        },
      );

      test(
        'reset waits for queued writes before releasing the instance',
        () async {
          final manager = CacheManager();
          final write = manager.writeCache('queued', [1, 2, 3]);
          final reset = CacheManager.resetForTesting();
          await Future.wait([write, reset]);
          final reopened = CacheManager();
          await reopened.debugInitialScanTask;
          expect(await (await reopened.findCache('queued'))!.readAsBytes(), [
            1,
            2,
            3,
          ]);
        },
      );
    },
    skip: isSqliteAvailable() ? false : 'sqlite3 native library is unavailable',
  );
}
