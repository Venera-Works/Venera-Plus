import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/features/local_comics/local_storage_migration.dart';

void main() {
  late Directory root, source, destination;
  late File pathFile;
  late Database db;
  late String published;

  setUp(() {
    root = Directory.systemTemp.createTempSync('local-move-');
    source = Directory('${root.path}/old')..createSync();
    destination = Directory('${root.path}/new')..createSync();
    File('${source.path}/page.png').writeAsStringSync('page');
    pathFile = File('${root.path}/local_path')..writeAsStringSync(source.path);
    published = source.path;
    db = sqlite3.open('${root.path}/local.db');
    db.execute(
      'CREATE TABLE comics (id TEXT, comic_type INTEGER, directory TEXT)',
    );
    db.execute('INSERT INTO comics VALUES (?, 0, ?), (?, 0, ?), (?, 0, ?)', [
      'owned',
      '${source.path}/book',
      'relative',
      'book',
      'external',
      '${root.path}/external',
    ]);
  });
  tearDown(() {
    db.close();
    root.deleteSync(recursive: true);
  });

  LocalStorageMigration migration({
    Future<void> Function(File, File)? copyFile,
    Future<void> Function(Directory)? clear,
    Future<void> Function()? persist,
  }) => LocalStorageMigration(
    db: db,
    pathFile: pathFile,
    publish: (_, path) => published = path,
    copyFile: copyFile,
    clear: clear,
    persistRelated: persist,
  );

  test(
    'retries the same destination after a pre-commit copy failure and reopen',
    () async {
      File(p.join(source.path, 'second.png')).writeAsStringSync('other page');
      final attempted = <String>[];
      await expectLater(
        migration(
          copyFile: (input, temporary) async {
            attempted.add(p.basename(input.path));
            final bytes = await input.readAsBytes();
            if (attempted.length == 2) {
              await temporary.writeAsBytes(bytes.take(2).toList(), flush: true);
              throw FileSystemException('interrupted copy', temporary.path);
            }
            await temporary.writeAsBytes(bytes, flush: true);
          },
        ).move(source, destination),
        throwsA(isA<FileSystemException>()),
      );

      expect(attempted, hasLength(2));
      final completed = attempted.first;
      final interrupted = attempted.last;
      expect(File(p.join(destination.path, completed)).existsSync(), isTrue);
      expect(File(p.join(destination.path, interrupted)).existsSync(), isFalse);
      expect(source.listSync(), hasLength(2));
      expect(pathFile.readAsStringSync(), source.path);
      expect(published, source.path);
      expect(db.select('SELECT * FROM local_storage_move'), isEmpty);
      expect(
        db
            .select("SELECT directory FROM comics WHERE id = 'owned'")
            .single['directory'],
        '${source.path}/book',
      );

      db.close();
      db = sqlite3.open(p.join(root.path, 'local.db'));
      expect(await migration().recover(), isTrue);
      expect(published, source.path);
      expect(pathFile.readAsStringSync(), source.path);
      final completedBytes = File(
        p.join(source.path, completed),
      ).readAsBytesSync();
      File(
        p.join(source.path, interrupted),
      ).writeAsStringSync('changed after interruption');

      final copiedOnRetry = <String>[];
      await migration(
        copyFile: (input, temporary) async {
          copiedOnRetry.add(p.basename(input.path));
          await temporary.writeAsBytes(await input.readAsBytes(), flush: true);
        },
      ).move(source, destination);
      expect(copiedOnRetry, [interrupted]);
      expect(
        File(p.join(destination.path, completed)).readAsBytesSync(),
        completedBytes,
      );
      expect(
        File(p.join(destination.path, interrupted)).readAsStringSync(),
        'changed after interruption',
      );
      expect(destination.listSync(), hasLength(2));
      expect(source.listSync(), isEmpty);
      expect(published, destination.path);
      expect(pathFile.readAsStringSync(), destination.path);
      expect(
        db
            .select("SELECT directory FROM comics WHERE id = 'owned'")
            .single['directory'],
        p.join(destination.path, 'book'),
      );
    },
  );

  for (final name in ['extra.png', 'page.png']) {
    test('preserves a conflicting destination file at $name', () async {
      final conflicting = File(p.join(destination.path, name));
      // 无归属记录的截断页即使与源文件前缀相同，也要保留。
      conflicting.writeAsStringSync('pa');
      await expectLater(
        migration().move(source, destination),
        throwsA(
          isA<FileSystemException>().having(
            (error) => p.equals(error.path ?? '', conflicting.path),
            'conflicting path',
            isTrue,
          ),
        ),
      );
      expect(conflicting.readAsStringSync(), 'pa');
      expect(destination.listSync(), hasLength(1));
      expect(File(p.join(source.path, 'page.png')).readAsStringSync(), 'page');
      expect(pathFile.readAsStringSync(), source.path);
      expect(published, source.path);
      expect(db.select('SELECT * FROM local_storage_move'), isEmpty);
    });
  }

  test(
    'commits the root and owned references before clearing the old copy',
    () async {
      await migration(
        persist: () async {
          expect(published, destination.path);
          expect(pathFile.readAsStringSync(), destination.path);
          expect(File('${source.path}/page.png').existsSync(), isTrue);
        },
      ).move(source, destination);
      expect(File('${destination.path}/page.png').readAsStringSync(), 'page');
      expect(source.listSync(), isEmpty);
      expect(
        db
            .select("SELECT directory FROM comics WHERE id = 'owned'")
            .single['directory'],
        '${destination.path}${Platform.pathSeparator}book',
      );
      expect(
        db
            .select("SELECT directory FROM comics WHERE id = 'relative'")
            .single['directory'],
        'book',
      );
      expect(
        db
            .select("SELECT directory FROM comics WHERE id = 'external'")
            .single['directory'],
        '${root.path}/external',
      );
      expect(db.select('SELECT * FROM local_storage_move'), isEmpty);
    },
  );

  test(
    'cleanup failure keeps the new root and recovers after reopening the database',
    () async {
      await migration(
        clear: (_) async => throw const FileSystemException('locked'),
      ).move(source, destination);
      expect(published, destination.path);
      expect(pathFile.readAsStringSync(), destination.path);
      expect(File('${source.path}/page.png').existsSync(), isTrue);
      expect(db.select('SELECT * FROM local_storage_move'), hasLength(1));
      db.close();
      db = sqlite3.open('${root.path}/local.db');
      expect(await migration().recover(), isTrue);
      expect(source.listSync(), isEmpty);
      expect(File('${destination.path}/page.png').existsSync(), isTrue);
    },
  );

  test(
    'checkpoint failure preserves both copies until related paths can be saved',
    () async {
      await expectLater(
        migration(
          persist: () async => throw const FileSystemException('checkpoint'),
        ).move(source, destination),
        throwsA(isA<FileSystemException>()),
      );
      expect(File('${source.path}/page.png').existsSync(), isTrue);
      expect(File('${destination.path}/page.png').existsSync(), isTrue);
      expect(db.select('SELECT * FROM local_storage_move'), hasLength(1));
      expect(await migration().recover(), isTrue);
      expect(published, destination.path);
    },
  );

  test(
    'overlapping directories are rejected before copying or changing references',
    () async {
      final child = Directory('${source.path}/nested')..createSync();
      await expectLater(
        migration().move(source, child),
        throwsA(isA<FileSystemException>()),
      );
      expect(pathFile.readAsStringSync(), source.path);
      expect(File('${source.path}/page.png').readAsStringSync(), 'page');
      expect(child.listSync(), isEmpty);
    },
  );
}
