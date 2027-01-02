import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import '../../support/sqlite.dart';

FavoriteItem _favorite(String id, [ComicType type = ComicType.local]) =>
    FavoriteItem(
      id: id,
      name: 'Comic $id',
      coverPath: 'cover-$id.jpg',
      author: 'Author',
      type: type,
      tags: const ['tag'],
    );

void _seedFolder(Database db, String name, {bool translated = false}) {
  db.execute('''
    create table "$name" (
      id text, name text, author text, type int, tags text, cover_path text,
      time text, display_order int, ${translated ? 'translated_tags text,' : ''}
      primary key (id, type)
    );
  ''');
  for (var i = 0; i < 2; i++) {
    db.execute(
      'insert into "$name" (id, name, author, type, tags, cover_path, time, display_order) '
      'values (?, ?, ?, ?, ?, ?, ?, ?);',
      [
        '$name-$i',
        'Comic $i',
        'Author',
        0,
        'tag',
        'cover.jpg',
        '2026-07-01',
        2 - i,
      ],
    );
  }
}

Future<void> _withManager(
  Future<void> Function(LocalFavoritesManager manager) run, {
  void Function(Database db)? seed,
  void Function()? settings,
}) async {
  final data = Directory.systemTemp.createTempSync('venera-favorites-data-');
  final cache = Directory.systemTemp.createTempSync('venera-favorites-cache-');
  String? previousData;
  String? previousCache;
  try {
    previousData = App.dataPath;
  } on Error {
    /* First test may initialize late paths. */
  }
  try {
    previousCache = App.cachePath;
  } on Error {
    /* First test may initialize late paths. */
  }
  final previousSettings = Map<String, dynamic>.from(
    appdata.toJson()['settings'],
  );
  final previousSearchHistory = List<String>.from(appdata.searchHistory);
  final previousManager = LocalFavoritesManager.cache;
  LocalFavoritesManager? manager;
  try {
    App.dataPath = data.path;
    App.cachePath = cache.path;
    LocalFavoritesManager.cache = null;
    appdata.settings.remove('readingFolder');
    appdata.settings.remove('followUpdatesFolder');
    appdata.settings['disableSyncFields'] = '';
    settings?.call();
    if (seed != null) {
      final db = sqlite3.open('${data.path}/local_favorite.db');
      try {
        db.execute(
          'create table folder_order (folder_name text primary key, order_value int);',
        );
        db.execute(
          'create table folder_sync (folder_name text primary key, source_key text, source_folder text);',
        );
        seed(db);
      } finally {
        db.close();
      }
    }
    manager = LocalFavoritesManager();
    await manager.init();
    await run(manager);
  } finally {
    await appdata.saveData(false);
    if (manager != null) {
      await manager.waitForPendingReads();
      manager.close();
    }
    LocalFavoritesManager.cache = previousManager;
    (appdata.toJson()['settings'] as Map)
      ..clear()
      ..addAll(previousSettings);
    appdata.searchHistory = previousSearchHistory;
    App.dataPath = previousData ?? Directory.systemTemp.path;
    App.cachePath = previousCache ?? Directory.systemTemp.path;
    data.deleteSync(recursive: true);
    cache.deleteSync(recursive: true);
  }
}

void main() {
  group(
    'reading role and favorites persistence',
    () {
      test('主页全部可跨重启保留，不创建实体收藏夹或用作快速收藏目标', () async {
        await _withManager(
          (manager) async {
            expect(manager.readingFolder, localAllFolderLabel);
            expect(manager.readingFolderId, isNull);
            expect(manager.folderNames, isEmpty);
            expect(appdata.settings['quickFavorite'], isNull);
            expect(
              manager.getComicsWithUpdatesInfo(localAllFolderLabel),
              isEmpty,
            );
            manager.createFolder('Main');
            manager.createSubfolder('Child', manager.getFolderId('Main')!);
            manager.addComic('Main', _favorite('one'));
            manager.addComic('Child', _favorite('one'));
            manager.addComic('Child', _favorite('one', const ComicType(99)));
            manager.addComic('Child', _favorite('two'));
            manager.saveUpdateState(
              'one',
              ComicType.local,
              ComicUpdateState.fromLegacy(
                updateTime: '2026-11-01',
                unread: true,
              ),
            );
            await manager.waitForPendingReads();
            manager.close();
            await manager.init();
            expect(manager.readingFolder, localAllFolderLabel);
            expect(appdata.settings['quickFavorite'], isNull);
            expect(manager.folderComics(localAllFolderLabel), 3);
            expect(manager.countUpdates(localAllFolderLabel), 1);
            expect(manager.getUpdates(localAllFolderLabel).single.id, 'one');
            final rows = manager.getComicsWithUpdatesInfo(localAllFolderLabel);
            expect(rows.first.id, 'two');
            expect(
              rows.where((row) => row.id == 'one').map((row) => row.type),
              unorderedEquals([ComicType.local, const ComicType(99)]),
            );
            appdata.settings['moveFavoriteAfterRead'] = 'start';
            manager.onRead('one', ComicType.local);
            final moved = manager.getComicsWithUpdatesInfo(localAllFolderLabel);
            expect(moved.first.id, 'one');
            expect(moved.first.type, ComicType.local);
            expect(moved.first.hasNewUpdate, isTrue);
            expect(
              await manager.getComicsWithUpdatesInfoAsync(localAllFolderLabel),
              moved,
            );
            expect(
              manager.getFolderComics('Child').first.type,
              ComicType.local,
            );
            appdata.settings['moveFavoriteAfterRead'] = 'end';
            manager.onRead('one', ComicType.local);
            expect(
              manager.getComicsWithUpdatesInfo(localAllFolderLabel).last,
              moved.first,
            );
            manager.rename('Child', 'Renamed');
            manager.deleteFolder('Renamed');
            expect(manager.readingFolder, localAllFolderLabel);
            expect(
              manager.getComicsWithUpdatesInfo(localAllFolderLabel).single.id,
              'one',
            );
            await manager.setReadingFolder(null);
            await manager.reconcileReadingFolderBinding();
            expect(manager.readingFolder, isNull);
          },
          settings: () {
            appdata.settings['readingFolder'] = localAllFolderLabel;
            appdata.settings['quickFavorite'] = null;
            appdata.settings['newFavoriteAddTo'] = 'start';
          },
        );
      });

      test(
        'unconfigured database preserves existing folders without binding one',
        () async {
          await _withManager(
            (manager) async {
              expect(manager.readingFolder, isNull);
              expect(appdata.settings.containsKey('readingFolder'), isFalse);
              expect(manager.folderNames, ['custom']);
              expect(manager.getFolderComics('custom'), hasLength(2));
              expect(manager.existsFolder('在读'), isFalse);
              expect(appdata.settings['quickFavorite'], 'custom');
              expect(
                appdata.settings.containsKey('followUpdatesFolder'),
                isFalse,
              );
            },
            seed: (db) => _seedFolder(db, 'custom'),
            settings: () => appdata.settings['quickFavorite'] = 'custom',
          );
        },
      );

      test(
        'legacy follow-up folder and sync mapping are preserved while unbound',
        () async {
          await _withManager(
            (manager) async {
              expect(manager.readingFolder, isNull);
              expect(manager.folderNames, ['other', '追更']);
              expect(manager.getFolderComics('追更').map((c) => c.id), [
                '追更-1',
                '追更-0',
              ]);
              expect(manager.findLinked('追更'), ('source', 'remote-folder'));
              expect(appdata.settings['quickFavorite'], '追更');
              expect(
                appdata.settings.containsKey('followUpdatesFolder'),
                isFalse,
              );
              expect(manager.existsFolder('在读'), isFalse);
              expect(manager.getComicsWithUpdatesInfo('other'), hasLength(2));
              expect(manager.getComicsWithUpdatesInfo('追更'), hasLength(2));
            },
            seed: (db) {
              _seedFolder(db, 'other', translated: true);
              _seedFolder(db, '追更');
              db.execute(
                "insert into folder_order values ('other', 1), ('追更', 7);",
              );
              db.execute(
                "insert into folder_sync values ('追更', 'source', 'remote-folder');",
              );
            },
            settings: () {
              appdata.settings['followUpdatesFolder'] = '追更';
              appdata.settings['quickFavorite'] = '追更';
            },
          );
        },
      );

      test(
        'coexisting folders preserve the explicitly configured reading role',
        () async {
          await _withManager(
            (manager) async {
              expect(manager.readingFolder, '在读');
              expect(manager.getFolderComics('在读').map((c) => c.id), [
                '在读-1',
                '在读-0',
              ]);
              expect(manager.getFolderComics('追更').map((c) => c.id), [
                '追更-1',
                '追更-0',
              ]);
              expect(manager.folderNames, ['追更', '在读']);
              expect(manager.findLinked('追更'), (
                'legacy-source',
                'legacy-folder',
              ));
              expect(manager.findLinked('在读'), (
                'reading-source',
                'reading-folder',
              ));
              expect(appdata.settings['quickFavorite'], '追更');
              await manager.reconcileReadingFolderBinding();
              expect(appdata.settings['quickFavorite'], '追更');
            },
            seed: (db) {
              _seedFolder(db, '在读');
              _seedFolder(db, '追更');
              db.execute(
                "insert into folder_order values ('追更', 1), ('在读', 2);",
              );
              db.execute(
                "insert into folder_sync values ('追更', 'legacy-source', 'legacy-folder'), ('在读', 'reading-source', 'reading-folder');",
              );
            },
            settings: () {
              appdata.settings['followUpdatesFolder'] = '追更';
              appdata.settings['quickFavorite'] = '追更';
              appdata.settings['readingFolder'] = '在读';
            },
          );
        },
      );

      test(
        'custom old tracker is preserved without being adopted as a reading role',
        () async {
          await _withManager(
            (manager) async {
              expect(manager.readingFolder, isNull);
              expect(manager.count('custom'), 2);
              expect(manager.folderNames, ['custom']);
              expect(appdata.settings['quickFavorite'], 'custom');
            },
            seed: (db) => _seedFolder(db, 'custom'),
            settings: () {
              appdata.settings['followUpdatesFolder'] = 'custom';
              appdata.settings['quickFavorite'] = 'custom';
            },
          );
        },
      );
      test(
        'explicit reading binding switches, cancels, follows rename, and stays cleared after recreation',
        () async {
          await _withManager((manager) async {
            manager.createFolder('在读');
            var bindingNotifications = 0;
            void onBindingChanged() => bindingNotifications++;
            manager.addListener(onBindingChanged);
            await manager.setReadingFolder('在读');
            manager.removeListener(onBindingChanged);
            expect(bindingNotifications, 1);
            expect(manager.readingFolder, '在读');
            manager.createFolder('other');
            await manager.setReadingFolder('other');
            expect(manager.readingFolder, 'other');
            await manager.setReadingFolder(null);
            expect(manager.readingFolder, isNull);
            await expectLater(
              manager.setReadingFolder('missing'),
              throwsA(isA<ArgumentError>()),
            );
            await manager.setReadingFolder('在读');
            manager.rename('在读', 'My reading');
            expect(manager.readingFolder, 'My reading');
            appdata.settings['readingFolder'] = manager.getFolderId(
              'My reading',
            );
            await manager.reconcileReadingFolderBinding();
            expect(manager.readingFolder, 'My reading');
            expect(appdata.settings['readingFolder'], 'My reading');
            await manager.waitForPendingReads();
            manager.close();
            await manager.init();
            expect(manager.readingFolder, 'My reading');
            manager.deleteFolder('My reading');
            expect(manager.readingFolder, isNull);
            manager.createFolder('My reading');
            expect(manager.readingFolder, isNull);
            await manager.waitForPendingReads();
            manager.close();
            await manager.init();
            expect(manager.readingFolder, isNull);
          });
        },
      );

      test(
        'database reload preserves missing binding and does not rename folders',
        () async {
          await _withManager((manager) async {
            manager.createFolder('在读');
            await manager.setReadingFolder('在读');
            manager.rename('在读', '追更');
            await manager.waitForPendingReads();
            manager.close();
            final before = Map<String, dynamic>.from(
              appdata.toJson()['settings'],
            );
            await manager.init(reconcileReadingBinding: false);
            expect(appdata.toJson()['settings'], before);
            await appdata.syncData({
              'settings': {'followUpdatesFolder': '追更'},
            });
            expect(appdata.settings.containsKey('readingFolder'), isFalse);
            await manager.reconcileReadingFolderBinding();
            expect(manager.readingFolder, isNull);
            expect(manager.folderNames, ['追更']);
            expect(manager.existsFolder('在读'), isFalse);
            expect(
              appdata.settings.containsKey('followUpdatesFolder'),
              isFalse,
            );
          });
        },
      );

      test(
        'all-folder identity and unread cache are collision safe even without reading role',
        () async {
          await _withManager((manager) async {
            manager.createFolder('other');
            // This test intentionally exercises the unbound state.
            final first = _favorite('a', const ComicType(17));
            final second = _favorite(
              'b',
              ComicType('a'.hashCode ^ 'b'.hashCode ^ 17),
            );
            expect(
              first.id.hashCode ^ first.type.value,
              second.id.hashCode ^ second.type.value,
            );
            manager.addComic('other', first);
            expect(manager.isExist(second.id, second.type), isFalse);
            manager.addComic('other', second);
            await manager.waitForPendingReads();
            expect(manager.totalComics, 2);
            manager.saveUpdateState(
              first.id,
              first.type,
              ComicUpdateState.fromLegacy(
                updateTime: '2026-10-08',
                unread: true,
              ),
            );
            expect(manager.getAllComicsWithUpdatesInfo(), hasLength(2));
            expect(manager.hasNewUpdate(first.id, first.type), isTrue);
            expect(manager.hasNewUpdate(second.id, second.type), isFalse);
            manager.markAsRead(second.id, second.type);
            expect(manager.hasNewUpdate(first.id, first.type), isTrue);
          });
        },
      );

      for (final date in <String?>[null, '2026-11-08']) {
        test(
          'favorite and replacement retain their initial catalog ($date)',
          () async {
            await _withManager((manager) async {
              manager.createFolder('Main');
              final first = _favorite('added', const ComicType(73));
              final target = _favorite('replacement', const ComicType(74));
              final initial = ComicUpdateSnapshot.fromChapters(
                {'one': 'One'},
                updateTime: date,
                chapterPageCounts: {'one': 15},
              );
              final grown = ComicUpdateSnapshot.fromChapters(
                {'one': 'One', 'two': 'Two'},
                updateTime: date,
                chapterPageCounts: {'one': 15},
              );
              manager.addComic('Main', first, null, initial);
              manager.addComic('Main', _favorite('old'));
              manager.replaceComic(
                'old',
                ComicType.local,
                target,
                updateSnapshot: initial,
              );
              await manager.waitForPendingReads();
              manager.close();
              await manager.init();
              for (final item in [first, target]) {
                final observation = manager
                    .getUpdateState(item.id, item.type)
                    .observe(grown);
                expect(observation.status, ComicUpdateCheckStatus.updated);
                expect(observation.newChapterCount, 1);
                expect(observation.state.hasNewUpdate, isTrue);
              }
            });
          },
        );
      }

      test('阅读未收藏漫画不触发同步，已收藏漫画移动后才通知', () async {
        await _withManager((manager) async {
          manager.createFolder('books');
          final first = _favorite('first');
          final second = _favorite('second');
          manager.addComic('books', first);
          manager.addComic('books', second);
          appdata.settings['moveFavoriteAfterRead'] = 'start';
          final last = manager.getFolderComics('books').last;
          var changes = 0;
          manager.addListener(() => changes++);
          manager.onRead('missing', last.type);
          expect(changes, 0);
          manager.onRead(last.id, last.type);
          expect(manager.getFolderComics('books').first.id, last.id);
          expect(changes, 1);
        });
      });

      test(
        'opening an old chapter retains updates until the new chapter completes',
        () async {
          await _withManager((manager) async {
            manager.createFolder('other');
            final comic = _favorite('shared');
            for (final folder in manager.folderNames) {
              manager.addComic(folder, comic);
            }
            final oldCatalog = ComicUpdateSnapshot.fromChapters({'old': 'Old'});
            final newCatalog = ComicUpdateSnapshot.fromChapters({
              'old': 'Old',
              'new': 'New',
            });
            final state = ComicUpdateState.empty()
                .observe(oldCatalog)
                .state
                .observe(newCatalog)
                .state;
            manager.saveUpdateState(comic.id, comic.type, state);
            appdata.settings['moveFavoriteAfterRead'] = 'none';
            manager.onRead(comic.id, comic.type);
            manager.acknowledgeChapter(
              comic.id,
              comic.type,
              oldCatalog,
              chapterId: 'old',
              isLastChapter: true,
            );
            for (final folder in manager.folderNames) {
              expect(
                manager.hasNewUpdate(comic.id, comic.type, folder),
                isTrue,
              );
            }
            manager.acknowledgeChapter(
              comic.id,
              comic.type,
              newCatalog,
              chapterId: 'new',
              isLastChapter: true,
            );
            for (final folder in manager.folderNames) {
              expect(
                manager.hasNewUpdate(comic.id, comic.type, folder),
                isFalse,
              );
            }
          });
        },
      );

      test(
        'deleting memberships preserves shared check history without folder badges',
        () async {
          await _withManager((manager) async {
            manager.createFolder('在读');
            await manager.setReadingFolder('在读');
            for (final id in ['one', 'batch', 'all']) {
              final comic = _favorite(id);
              manager.addComic('在读', comic);
              manager.saveUpdateState(
                id,
                comic.type,
                ComicUpdateState.fromLegacy(
                  updateTime: '2026-10-08',
                  unread: true,
                ),
              );
            }
            manager.deleteComicWithId('在读', 'one', ComicType.local);
            manager.batchDeleteComics('在读', [_favorite('batch')]);
            manager.batchDeleteComicsInAllFolders([
              ComicID(ComicType.local, 'all'),
            ]);
            for (final id in ['one', 'batch', 'all']) {
              expect(manager.hasNewUpdate(id, ComicType.local, '在读'), isFalse);
              expect(
                manager.getUpdateState(id, ComicType.local).hasNewUpdate,
                isTrue,
              );
            }
          });
        },
      );

      test(
        'moving, copying and adding memberships preserve unread metadata',
        () async {
          await _withManager((manager) async {
            manager.createFolder('在读');
            await manager.setReadingFolder('在读');
            manager.createFolder('moved');
            manager.createFolder('copied');
            final comic = _favorite('unread');
            manager.addComic('在读', comic);
            manager.saveUpdateState(
              comic.id,
              comic.type,
              ComicUpdateState.fromLegacy(
                updateTime: '2026-10-08',
                unread: true,
              ),
            );
            manager.moveFavorite('在读', 'moved', comic.id, comic.type);
            manager.batchCopyFavorites('moved', 'copied', [comic]);
            manager.addComic('在读', comic);
            for (final folder in manager.folderNames) {
              final state = manager.getComicWithUpdatesInfo(
                folder,
                comic.id,
                comic.type,
              );
              expect(state.updateTime, '2026-10-08');
              expect(state.hasNewUpdate, isTrue);
            }
            manager.batchMoveFavorites('moved', 'copied', [comic]);
            expect(
              manager.hasNewUpdate(comic.id, comic.type, 'copied'),
              isTrue,
            );
            expect(manager.count('moved'), 0);
          });
        },
      );

      test(
        'batch no-ops do not notify and moves notify with updated counts',
        () async {
          await _withManager((manager) async {
            manager.createFolder('source');
            manager.createFolder('target');
            await manager.waitForPendingReads();
            final first = _favorite('first');
            final second = _favorite('second');
            manager.addComic('source', first);
            manager.addComic('source', second);
            final observed = <(int, int)>[];
            void listener() => observed.add((
              manager.folderComics('source'),
              manager.folderComics('target'),
            ));
            manager.addListener(listener);
            try {
              manager.batchMoveFavorites('source', 'target', []);
              manager.batchCopyFavorites('source', 'target', []);
              manager.batchDeleteComics('source', []);
              manager.batchDeleteComicsInAllFolders([]);
              expect(observed, isEmpty);
              manager.batchMoveFavorites('source', 'target', [first, second]);
              expect(observed, [(0, 2)]);
            } finally {
              manager.removeListener(listener);
            }
          });
        },
      );

      test(
        'reopening keeps custom folder order and unread and reading updates ordering',
        () async {
          await _withManager((manager) async {
            manager.createFolder('Read later');
            final first = _favorite('c1');
            final second = _favorite('c2');
            manager.addComic('Read later', first, 1);
            manager.addComic('Read later', second, 2);
            manager.saveUpdateState(
              second.id,
              second.type,
              ComicUpdateState.fromLegacy(
                updateTime: '2026-10-08',
                unread: true,
              ),
            );
            await manager.waitForPendingReads();
            manager.close();
            await manager.init();
            expect(manager.getFolderComics('Read later').map((c) => c.id), [
              'c1',
              'c2',
            ]);
            expect(manager.hasNewUpdate('c2', ComicType.local), isTrue);
            appdata.settings['moveFavoriteAfterRead'] = 'start';
            manager.onRead('c2', ComicType.local);
            expect(manager.getFolderComics('Read later').map((c) => c.id), [
              'c2',
              'c1',
            ]);
            expect(manager.hasNewUpdate('c2', ComicType.local), isTrue);
            manager.markAsRead('c2', ComicType.local);
            expect(manager.hasNewUpdate('c2', ComicType.local), isFalse);
          });
        },
      );
      test(
        'network-only update state survives reopen without adding favorites',
        () async {
          await _withManager((manager) async {
            const type = ComicType(91);
            final baseline = ComicUpdateSnapshot.fromChapters({'one': 'One'});
            final current = ComicUpdateSnapshot.fromChapters({
              'one': 'One',
              'two': 'Two',
            });
            final state = ComicUpdateState.empty()
                .observe(baseline)
                .state
                .observe(current)
                .state;
            manager.saveUpdateState(
              'network-only',
              type,
              state,
              checkedAt: 123456,
            );
            await manager.waitForPendingReads();
            manager.close();
            await manager.init();
            expect(manager.isExist('network-only', type), isFalse);
            expect(manager.hasNewUpdate('network-only', type), isTrue);
            expect(manager.getUpdateCheckTime('network-only', type), 123456);
            expect(manager.getAllComicsWithUpdatesInfo(), isEmpty);
          });
        },
      );

      test(
        'legacy folder flags merge once and retain dates and local check time',
        () async {
          await _withManager(
            (manager) async {
              const type = ComicType.local;
              expect(
                manager.getUpdateState('shared', type).updateTime,
                '2026-10-08',
              );
              expect(manager.hasNewUpdate('shared', type, 'legacy_a'), isTrue);
              expect(manager.hasNewUpdate('shared', type, 'legacy_b'), isTrue);
              expect(manager.getUpdateCheckTime('shared', type), 200);
              final catalog = ComicUpdateSnapshot.fromChapters({'one': 'One'});
              final observation = manager
                  .getUpdateState('shared', type)
                  .observe(catalog);
              expect(observation.newChapterCount, 0);
              manager.saveUpdateState('shared', type, observation.state);
              expect(manager.hasNewUpdate('shared', type), isTrue);
              manager.markAsRead('shared', type);
              await manager.waitForPendingReads();
              manager.close();
              await manager.init();
              expect(manager.hasNewUpdate('shared', type), isFalse);
              final db = sqlite3.open('${App.dataPath}/local_favorite.db');
              try {
                for (final folder in ['legacy_a', 'legacy_b']) {
                  final columns = db
                      .select('PRAGMA table_info($folder);')
                      .map((row) => row['name'])
                      .toSet();
                  expect(
                    columns.intersection({
                      'last_update_time',
                      'has_new_update',
                      'last_check_time',
                    }),
                    isEmpty,
                  );
                }
              } finally {
                db.close();
              }
            },
            seed: (db) {
              for (final (folder, date, unread, checked) in [
                ('legacy_a', '2026-10-07', 1, 100),
                ('legacy_b', '2026-10-08', 0, 200),
              ]) {
                _seedFolder(db, folder);
                db.execute(
                  'ALTER TABLE $folder ADD COLUMN last_update_time TEXT;',
                );
                db.execute(
                  'ALTER TABLE $folder ADD COLUMN has_new_update INT DEFAULT 0;',
                );
                db.execute(
                  'ALTER TABLE $folder ADD COLUMN last_check_time INT;',
                );
                db.execute(
                  'UPDATE $folder SET id = ?, last_update_time = ?, has_new_update = ?, last_check_time = ? WHERE id = ?;',
                  ['shared', date, unread, checked, '$folder-0'],
                );
              }
            },
          );
        },
      );

      test(
        'a legacy folder named like the new internal table remains accessible',
        () async {
          await _withManager((manager) async {
            expect(manager.folderNames, contains('comic_update_state (2)'));
            expect(
              manager
                  .getFolderComics('comic_update_state (2)')
                  .map((comic) => comic.id),
              containsAll(['comic_update_state-0', 'comic_update_state-1']),
            );
            expect(manager.folderNames, isNot(contains('comic_update_state')));
          }, seed: (db) => _seedFolder(db, 'comic_update_state'));
        },
      );
    },
    skip: isSqliteAvailable() ? false : 'sqlite3 native library is unavailable',
  );
}
