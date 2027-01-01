import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/import_export/import_export.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/comic_type.dart';

import '../../../widget_test_io.dart';

LocalComic _comic(String id, String title) => LocalComic(
  id: id,
  title: title,
  subtitle: '',
  tags: const [],
  directory: title,
  chapters: null,
  cover: 'cover.jpg',
  comicType: ComicType.local,
  downloadedChapters: const [],
  createdAt: DateTime(2026, 1, 1),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late LocalManager manager;
  late String favoritesPath;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('venera-import-identity-');
    App.dataPath = root.path;
    App.cachePath = (Directory('${root.path}/cache')..createSync()).path;
    LocalManager.resetForTesting();
    LocalManager.debugSkipComicSourceInit = true;
    manager = LocalManager();
    await manager.init();
    favoritesPath = '${root.path}/local_favorite.db';
  });

  tearDown(() async {
    await manager.pendingDownloadTaskWrites;
    LocalManager.resetForTesting();
    root.deleteSync(recursive: true);
  });

  void storeFavorite(Database database, String folder, String id, int type) {
    final table = quoteSqlIdentifier(folder);
    database.execute(
      'CREATE TABLE IF NOT EXISTS $table (id TEXT, type INTEGER, name TEXT);',
    );
    database.execute('INSERT INTO $table VALUES (?, ?, ?);', [
      id,
      type,
      'Original $id',
    ]);
  }

  test(
    'imports avoid persisted identities in every folder without a UI index',
    () async {
      final favorites = sqlite3.open(favoritesPath);
      try {
        storeFavorite(favorites, 'Migrated', '1', ComicType.local.value);
        storeFavorite(favorites, 'Other "folder"', '80', ComicType.local.value);
        storeFavorite(favorites, 'Other "folder"', '900', 17);
        favorites.execute('CREATE TABLE folder_metadata (folder_id TEXT);');
      } finally {
        favorites.close();
      }
      final originalFavorites = File(favoritesPath).readAsBytesSync();
      await manager.add(_comic('7', 'Existing'));

      await const ImportComic().registerComic(_comic('0', 'Fresh A'));
      await const ImportComic().registerComic(_comic('0', 'Fresh B'));

      expect(manager.find('81', ComicType.local)?.title, 'Fresh A');
      expect(manager.find('82', ComicType.local)?.title, 'Fresh B');
      expect(manager.find('7', ComicType.local)?.title, 'Existing');
      expect(manager.find('1', ComicType.local), isNull);
      expect(manager.find('80', ComicType.local), isNull);
      expect(File(favoritesPath).readAsBytesSync(), originalFavorites);

      LocalManager.resetForTesting();
      LocalManager.debugSkipComicSourceInit = true;
      manager = LocalManager();
      await manager.init();
      expect(manager.find('81', ComicType.local)?.title, 'Fresh A');
      expect(manager.find('82', ComicType.local)?.title, 'Fresh B');
    },
  );

  test('单本和批量导入避开仅保留在阅读历史中的 ID', () async {
    final history = sqlite3.open('${root.path}/history.db');
    try {
      HistorySyncData.ensureSchema(history);
      void retainHistory(String id) {
        history.execute(
          'INSERT INTO history (id, type, title, page) VALUES (?, ?, ?, ?)',
          [id, ComicType.local.value, 'Original $id', 50],
        );
      }

      retainHistory('1');
      final single = _comic('0', 'Single');
      Directory(single.baseDir).createSync();
      File('${single.baseDir}/1.png').writeAsBytesSync(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==',
        ),
      );
      await const ImportComic().registerComic(single);
      expect(manager.find('2', ComicType.local)?.title, 'Single');

      final allocated = <ComicType, BigInt>{};
      retainHistory('3');
      expect(
        manager.addBatchImportedComic(_comic('0', 'Batch A'), allocated),
        '4',
      );
      // 批次已缓存最大 ID 后，下一候选 ID 又被历史记录占用。
      retainHistory('5');
      expect(
        manager.addBatchImportedComic(_comic('0', 'Batch B'), allocated),
        '6',
      );

      for (final id in ['1', '3', '5']) {
        expect(manager.find(id, ComicType.local), isNull);
        final row = history.select(
          'SELECT title, page FROM history WHERE id = ? AND type = ?',
          [id, ComicType.local.value],
        ).single;
        expect(row['title'], 'Original $id');
        expect(row['page'], 50);
      }
    } finally {
      history.close();
    }
  });

  test(
    'allocation reads the favorites beside its own open local database',
    () async {
      final favorites = sqlite3.open(favoritesPath);
      try {
        storeFavorite(favorites, 'Migrated', '12', ComicType.local.value);
      } finally {
        favorites.close();
      }
      final replacement = Directory('${root.path}/replacement')..createSync();
      App.dataPath = replacement.path;

      expect(manager.findValidId(ComicType.local), '13');
      expect(replacement.listSync(), isEmpty);
    },
  );

  test('large migrated IDs cannot overflow and reuse an existing identity', () {
    final favorites = sqlite3.open(favoritesPath);
    try {
      storeFavorite(
        favorites,
        'Migrated',
        '9223372036854775808',
        ComicType.local.value,
      );
      storeFavorite(
        favorites,
        'Migrated',
        'not-a-number',
        ComicType.local.value,
      );
    } finally {
      favorites.close();
    }

    expect(manager.findValidId(ComicType.local), '9223372036854775809');
  });

  testWidgets(
    'batch registration skips large favorite IDs and concurrent reservations',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(navigatorKey: App.rootNavigatorKey, home: const SizedBox()),
      );
      final high = BigInt.parse('9223372036854775808');
      String id(int offset) => (high + BigInt.from(offset)).toString();
      final comics = [
        _comic('0', 'Fresh A'),
        _comic('0', 'Fresh B'),
        _comic('0', 'Fresh C'),
        _comic('0', 'Fresh D'),
      ];
      final page = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==',
      );
      for (final comic in comics) {
        final directory = Directory(comic.baseDir)..createSync();
        File('${directory.path}/1.png').writeAsBytesSync(page);
      }
      final favorites = sqlite3.open(favoritesPath);
      final otherLocal = sqlite3.open('${root.path}/local.db');
      const folder = 'Migrated "favorites"';
      final table = quoteSqlIdentifier(folder);
      var wroteLocal = false;
      var wroteFavorite = false;

      void occupyNextId() {
        if (!wroteLocal && manager.find(id(1), ComicType.local) != null) {
          otherLocal.execute(
            '''
            INSERT INTO comics (
              id, title, subtitle, tags, directory, chapters, cover,
              comic_type, downloadedChapters, created_at
            )
            SELECT ?, ?, subtitle, tags, ?, chapters, cover,
                   comic_type, downloadedChapters, created_at
            FROM comics WHERE id = ? AND comic_type = ?
            ''',
            [
              id(2),
              'Concurrent local',
              'Concurrent local',
              id(1),
              ComicType.local.value,
            ],
          );
          wroteLocal = true;
        }
        if (!wroteFavorite && manager.find(id(3), ComicType.local) != null) {
          storeFavorite(favorites, folder, id(4), ComicType.local.value);
          wroteFavorite = true;
        }
      }

      try {
        storeFavorite(favorites, folder, id(0), ComicType.local.value);
        storeFavorite(favorites, folder, 'draft', ComicType.local.value);
        manager.addListener(occupyNextId);
        await runWidgetIo(tester, () async {
          expect(
            await const ImportComic().registerComics({null: comics}, false),
            isTrue,
          );
        });
        expect(wroteLocal && wroteFavorite, isTrue);
        expect(manager.find(id(1), ComicType.local)?.title, 'Fresh A');
        expect(manager.find(id(2), ComicType.local)?.title, 'Concurrent local');
        expect(manager.find(id(3), ComicType.local)?.title, 'Fresh B');
        expect(manager.find(id(5), ComicType.local)?.title, 'Fresh C');
        expect(manager.find(id(6), ComicType.local)?.title, 'Fresh D');
        expect(manager.find(id(0), ComicType.local), isNull);
        expect(manager.find(id(4), ComicType.local), isNull);
        expect(
          {
            for (final row in favorites.select('SELECT id, name FROM $table'))
              row['id']: row['name'],
          },
          {
            id(0): 'Original ${id(0)}',
            id(4): 'Original ${id(4)}',
            'draft': 'Original draft',
          },
        );
      } finally {
        manager.removeListener(occupyNextId);
        otherLocal.close();
        favorites.close();
      }
    },
  );

  test(
    'unreadable favorites stop registration before the local record is written',
    () async {
      final brokenBytes = [0, 1, 2, 3, 4];
      File(favoritesPath).writeAsBytesSync(brokenBytes);
      await manager.add(_comic('5', 'Existing'));

      await expectLater(
        const ImportComic().registerComic(_comic('0', 'Fresh')),
        throwsA(isA<SqliteException>()),
      );

      expect(manager.findByName('Fresh'), isNull);
      expect(manager.find('5', ComicType.local)?.title, 'Existing');
      expect(File(favoritesPath).readAsBytesSync(), brokenBytes);
    },
  );

  test(
    'a directory at the favorites path cannot be treated as an empty store',
    () async {
      Directory(favoritesPath).createSync();

      await expectLater(
        const ImportComic().registerComic(_comic('0', 'Fresh')),
        throwsA(isA<FileSystemException>()),
      );

      expect(manager.findByName('Fresh'), isNull);
      expect(Directory(favoritesPath).listSync(), isEmpty);
    },
  );
}
