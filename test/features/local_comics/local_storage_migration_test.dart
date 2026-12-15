import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/local_comics/local_storage_guard.dart';
import 'package:venera_plus/features/local_comics/local_storage_migration.dart';
import 'package:venera_plus/features/settings/storage.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/comic_type.dart';

const _oldPath = 'android://primary:Old Comics';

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
    void Function(FileSystemEntity)? deleteEntry,
    Future<void> Function()? persist,
    Iterable<String> Function()? outputs,
  }) => LocalStorageMigration(
    db: db,
    pathFile: pathFile,
    publish: (_, path) => published = path,
    copyFile: copyFile,
    deleteEntry: deleteEntry,
    persistRelated: persist,
    downloadReferences: outputs,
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
      expect(await migration().recover(), isNull);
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

  for (final background in [false, true]) {
    final mode = background ? 'background' : 'inline';
    test('cancels $mode copying and resumes at the same destination', () async {
      const files = {'page.png': 'page', 'second.png': 'other page'};
      File(p.join(source.path, 'second.png')).writeAsStringSync('other page');
      final mover = background
          ? migration()
          : migration(
              copyFile: (input, temporary) async {
                await temporary.writeAsBytes(
                  await input.readAsBytes(),
                  flush: true,
                );
              },
            );
      final cancellation = LocalStorageMigrationCancellation();
      final progress = <LocalStorageMigrationProgress>[];
      final result = await mover.move(
        source,
        destination,
        cancellation: cancellation,
        onProgress: (update) {
          progress.add(update);
          if (update.phase == LocalStorageMigrationPhase.copying &&
              update.processedFiles == 1) {
            cancellation.cancel();
          }
        },
      );

      expect(result.cancelled, isTrue);
      expect(result.activePath, source.path);
      expect(result.cleanup, isNull);
      expect(mover.hasPendingCleanup, isFalse);
      expect(progress.first.phase, LocalStorageMigrationPhase.planning);
      expect(progress.first.totalFiles, isNull);
      final copying = progress.skip(1);
      expect(
        copying.map((update) => update.phase),
        everyElement(LocalStorageMigrationPhase.copying),
      );
      expect(
        copying.map((update) => update.totalFiles),
        everyElement(files.length),
      );
      expect(copying.take(2).map((update) => update.processedFiles), [0, 1]);
      final completed = destination.listSync();
      expect(completed, isNotEmpty);
      if (!background) expect(completed, hasLength(1));
      for (final output in completed) {
        expect(
          File(output.path).readAsStringSync(),
          files[p.basename(output.path)],
        );
      }
      for (final entry in files.entries) {
        expect(
          File(p.join(source.path, entry.key)).readAsStringSync(),
          entry.value,
        );
      }
      expect(pathFile.readAsStringSync(), source.path);
      expect(published, source.path);
      expect(db.select('SELECT * FROM local_storage_move'), isEmpty);
      expect(db.select('SELECT * FROM local_storage_copy'), hasLength(1));
      expect(
        db
            .select("SELECT directory FROM comics WHERE id = 'owned'")
            .single['directory'],
        '${source.path}/book',
      );
      expect(
        db
            .select("SELECT directory FROM comics WHERE id = 'relative'")
            .single['directory'],
        'book',
      );

      final retryCancellation = LocalStorageMigrationCancellation();
      final retryProgress = <LocalStorageMigrationProgress>[];
      expect(
        await mover.move(
          source,
          destination,
          cancellation: retryCancellation,
          onProgress: (update) {
            retryProgress.add(update);
            if (update.phase == LocalStorageMigrationPhase.committing) {
              expect(retryCancellation.canCancel, isFalse);
              retryCancellation.cancel();
              expect(retryCancellation.isCancelled, isFalse);
            }
          },
        ),
        (
          cancelled: false,
          activePath: destination.path,
          oldPath: source.path,
          cleanup: null,
        ),
      );
      expect(retryProgress[retryProgress.length - 2], (
        phase: LocalStorageMigrationPhase.copying,
        processedFiles: files.length,
        totalFiles: files.length,
      ));
      expect(retryProgress.last.phase, LocalStorageMigrationPhase.committing);
      expect(pathFile.readAsStringSync(), destination.path);
      expect(published, destination.path);
      expect(source.listSync(), isEmpty);
      expect(destination.listSync(), hasLength(files.length));
      for (final entry in files.entries) {
        expect(
          File(p.join(destination.path, entry.key)).readAsStringSync(),
          entry.value,
        );
      }
      expect(db.select('SELECT * FROM local_storage_copy'), isEmpty);
      expect(
        db
            .select("SELECT directory FROM comics WHERE id = 'owned'")
            .single['directory'],
        p.join(destination.path, 'book'),
      );
    });
  }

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
      final nested = Directory(p.join(source.path, 'book', 'vol1'))
        ..createSync(recursive: true);
      File(p.join(nested.path, 'cover.png')).writeAsStringSync('cover');
      final result = await migration(
        persist: () async {
          expect(published, destination.path);
          expect(pathFile.readAsStringSync(), destination.path);
          expect(File('${source.path}/page.png').existsSync(), isTrue);
          final header = db
              .select('SELECT * FROM local_storage_cleanup')
              .single;
          expect(header['version'], 2);
          expect(header['source'], source.path);
          expect(header['destination'], destination.path);
          final files = db.select(
            'SELECT * FROM local_storage_cleanup_entry ORDER BY relative',
          );
          expect(files.map((row) => row['relative']), [
            'book/vol1/cover.png',
            'page.png',
          ]);
          expect(files.last['length'], 4);
          expect(
            files.last['sha256'],
            sha256.convert('page'.codeUnits).toString(),
          );
        },
      ).move(source, destination);
      expect(result.cleanup, isNull);
      expect(result.activePath, destination.path);
      expect(migration().hasPendingCleanup, isFalse);
      expect(source.existsSync(), isTrue);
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
      final result = await migration(
        deleteEntry: (_) => throw const FileSystemException('locked'),
      ).move(source, destination);
      expect(result.cancelled, isFalse);
      expect(result.activePath, destination.path);
      expect(result.oldPath, source.path);
      expect(result.cleanup!.pendingFiles, 1);
      expect(result.cleanup!.issues, {
        LocalStorageCleanupIssue.fileDeleteFailed: 1,
      });
      expect(published, destination.path);
      expect(pathFile.readAsStringSync(), destination.path);
      expect(File('${source.path}/page.png').existsSync(), isTrue);
      expect(db.select('SELECT * FROM local_storage_cleanup'), hasLength(1));
      db.close();
      db = sqlite3.open('${root.path}/local.db');
      expect(await migration().recover(), isNull);
      expect(migration().hasPendingCleanup, isFalse);
      expect(source.listSync(), isEmpty);
      expect(File('${destination.path}/page.png').existsSync(), isTrue);
    },
  );

  test(
    'checkpoint failure preserves both copies until related paths can be saved',
    () async {
      final result = await migration(
        persist: () async => throw const FileSystemException('checkpoint'),
      ).move(source, destination);
      expect(result.cleanup!.issues, {
        LocalStorageCleanupIssue.publicationFailed: 1,
      });
      expect(File('${source.path}/page.png').existsSync(), isTrue);
      expect(File('${destination.path}/page.png').existsSync(), isTrue);
      expect(db.select('SELECT * FROM local_storage_cleanup'), hasLength(1));
      expect(await migration().recover(), isNull);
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

  Future<void> interruptCleanup() async {
    final result = await migration(
      deleteEntry: (_) => throw const FileSystemException('locked'),
    ).move(source, destination);
    expect(result.cleanup!.pendingFiles, 1);
    db.close();
    db = sqlite3.open(p.join(root.path, 'local.db'));
  }

  test('清理保留解析根大小写，任一端目录身份无法证明时不删除', () async {
    source = source.renameSync(p.join(root.path, 'MixedCaseSource'));
    pathFile.writeAsStringSync(source.path);
    await interruptCleanup();
    final header = db.select('SELECT * FROM local_storage_cleanup').single;
    expect(header['source_root'], source.resolveSymbolicLinksSync());
    expect(header['destination_root'], destination.resolveSymbolicLinksSync());
    for (final folder in [source, destination]) {
      final configured = folder.path;
      final actual = folder.resolveSymbolicLinksSync();
      final status = await IOOverrides.runZoned(
        () => migration(deleteEntry: (_) => fail('身份不匹配时禁止删除')).recover(),
        fseIdenticalSync: (a, b) =>
            !(a == configured && b == actual) && p.equals(a, b),
      );
      expect(status!.issues, {LocalStorageCleanupIssue.unsafePath: 1});
      expect(File(p.join(source.path, 'page.png')).readAsStringSync(), 'page');
    }
    db.execute('UPDATE local_storage_cleanup SET version = 1');
    expect((await migration().recover())!.issues, {
      LocalStorageCleanupIssue.legacy: 1,
    });
    expect(File(p.join(source.path, 'page.png')).existsSync(), isTrue);
  });

  test('文件已删但销账中断，重启和手动重试均保留同内容重建文件', () async {
    expect(migration().hasPendingCleanup, isFalse);
    db.execute(
      '''CREATE TRIGGER fail_delete BEFORE DELETE ON local_storage_cleanup_entry
      BEGIN SELECT RAISE(ABORT, 'crash before retirement'); END''',
    );
    final old = File(p.join(source.path, 'page.png'));
    final first = await migration(
      deleteEntry: (file) {
        expect(
          db
              .select('SELECT deleting FROM local_storage_cleanup_entry')
              .single['deleting'],
          1,
        );
        file.deleteSync();
      },
    ).move(source, destination);
    expect(first.cleanup!.issues[LocalStorageCleanupIssue.cleanupFailed], 1);
    expect(old.existsSync(), isFalse);
    db.close();
    old.writeAsStringSync('page');
    db = sqlite3.open(p.join(root.path, 'local.db'));
    db.execute('DROP TRIGGER fail_delete');
    for (var i = 0; i < 2; i++) {
      expect((await migration().recover())!.issues, {
        LocalStorageCleanupIssue.interruptedDeletion: 1,
      });
      expect(old.readAsStringSync(), 'page');
    }
    await migration().ignoreCleanup();
    expect(old.readAsStringSync(), 'page');
  });

  test('根目录本身作为单本漫画迁移，恢复时重新核对新增绝对引用与下载引用', () async {
    db.execute('INSERT INTO comics VALUES (?, 0, ?)', ['single', source.path]);
    await interruptCleanup();
    expect(
      db
          .select("SELECT directory FROM comics WHERE id = 'single'")
          .single['directory'],
      destination.path,
    );
    final file = File(p.join(source.path, 'page.png'));
    db.execute('INSERT INTO comics VALUES (?, 0, ?)', ['again', source.path]);
    expect((await migration().recover())!.issues, {
      LocalStorageCleanupIssue.referenced: 1,
    });
    db.execute("DELETE FROM comics WHERE id = 'again'");
    expect((await migration(outputs: () => [file.path]).recover())!.issues, {
      LocalStorageCleanupIssue.referenced: 1,
    });
    expect(file.readAsStringSync(), 'page');
    expect(await migration().recover(), isNull);
    expect(file.existsSync(), isFalse);
  });

  test('目标离线且配置被改成第三路径时可回退，回退检查点失败后继续原方向', () async {
    Directory(p.join(source.path, 'book')).createSync();
    db.execute('INSERT INTO comics VALUES (?, 0, ?)', ['single', source.path]);
    final failed = migration(
      persist: () async => throw const FileSystemException('checkpoint'),
    );
    final result = await failed.move(source, destination);
    expect(result.cleanup!.pendingPublish, isTrue);
    expect(result.cleanup!.published, isFalse);
    final offline = destination.renameSync(p.join(root.path, 'offline'));
    pathFile.writeAsStringSync(root.path);
    await expectLater(
      migration().ignoreCleanup(),
      throwsA(isA<FileSystemException>()),
    );
    expect(migration().hasPendingCleanup, isTrue);
    final status = await failed.rollback();
    expect(status!.rollingBack, isTrue);
    expect(status.pendingPublish, isTrue);
    db.close();
    db = sqlite3.open(p.join(root.path, 'local.db'));
    expect(await migration().recover(), isNull);
    expect(published, source.path);
    expect(pathFile.readAsStringSync(), source.path);
    expect(
      db
          .select("SELECT directory FROM comics WHERE id = 'single'")
          .single['directory'],
      source.path,
    );
    expect(
      db
          .select("SELECT directory FROM comics WHERE id = 'owned'")
          .single['directory'],
      '${source.path}/book',
    );
    expect(migration().hasPendingCleanup, isFalse);
    for (final dir in [source, offline]) {
      expect(File(p.join(dir.path, 'page.png')).readAsStringSync(), 'page');
    }
  });

  test('忽略旧版未发布记录必须先保存路径和下载队列，失败则可恢复', () async {
    db.execute(
      'CREATE TABLE local_storage_move(id INTEGER PRIMARY KEY, source TEXT, destination TEXT)',
    );
    db.execute('INSERT INTO local_storage_move VALUES (1, ?, ?)', [
      source.path,
      destination.path,
    ]);
    final failed = migration(
      persist: () async => throw const FileSystemException('checkpoint'),
    );
    await expectLater(
      failed.ignoreCleanup(),
      throwsA(isA<FileSystemException>()),
    );
    expect(failed.hasPendingCleanup, isTrue);
    final offline = destination.renameSync(p.join(root.path, 'offline'));
    await expectLater(
      migration().ignoreCleanup(),
      throwsA(isA<FileSystemException>()),
    );
    expect(migration().hasPendingCleanup, isTrue);
    offline.renameSync(destination.path);
    var persisted = false;
    await migration(
      persist: () async {
        persisted = true;
      },
    ).ignoreCleanup();
    expect(persisted, isTrue);
    expect(pathFile.readAsStringSync(), destination.path);
    expect(migration().hasPendingCleanup, isFalse);
    expect(File(p.join(source.path, 'page.png')).readAsStringSync(), 'page');
  });

  test('启动仅重试清单内剩余文件，保留新增内容及已清理后重建的同名文件', () async {
    final book = Directory(p.join(source.path, 'book'))..createSync();
    final page = File(p.join(book.path, 'two.png'))
      ..writeAsStringSync('second');
    final old = File(p.join(source.path, 'page.png'));
    final result = await migration(
      deleteEntry: (entry) {
        if (p.basename(entry.path) == 'two.png') {
          throw const FileSystemException('locked');
        }
        entry.deleteSync();
      },
    ).move(source, destination);
    expect(result.cleanup!.pendingFiles, 1);
    expect(old.existsSync(), isFalse);
    expect(
      db
          .select('SELECT relative FROM local_storage_cleanup_entry')
          .single['relative'],
      'book/two.png',
    );
    db.close();
    old.writeAsStringSync('page');
    final added = File(p.join(book.path, 'mine.txt'))..writeAsStringSync('new');
    db = sqlite3.open(p.join(root.path, 'local.db'));
    final status = await migration().recover();
    expect(status!.pendingFiles, 0);
    expect(status.issues, {LocalStorageCleanupIssue.unlistedEntry: 2});
    expect(page.existsSync(), isFalse);
    expect(added.readAsStringSync(), 'new');
    expect(old.readAsStringSync(), 'page');
    await expectLater(
      migration().move(destination, source),
      throwsA(isA<LocalStorageMigrationConflict>()),
    );
    await migration().ignoreCleanup();
    expect(await migration().recover(), isNull);
    expect(migration().hasPendingCleanup, isFalse);
    expect(added.readAsStringSync(), 'new');
    expect(old.readAsStringSync(), 'page');
  });

  for (final (change, issue) in [
    ('目标缺失', LocalStorageCleanupIssue.targetUnavailable),
    ('目标同长度改写', LocalStorageCleanupIssue.targetChanged),
    ('源同长度改写', LocalStorageCleanupIssue.sourceChanged),
    ('源长度改变', LocalStorageCleanupIssue.sourceChanged),
  ]) {
    test('重试时$change，保留原件，恢复匹配后才可清理', () async {
      await interruptCleanup();
      final input = File(p.join(source.path, 'page.png'));
      final output = File(p.join(destination.path, 'page.png'));
      switch (change) {
        case '目标缺失':
          output.renameSync(p.join(root.path, 'moved.png'));
        case '目标同长度改写':
          output.writeAsStringSync('edit');
        case '源同长度改写':
          input.writeAsStringSync('user');
        case '源长度改变':
          input.writeAsStringSync('longer');
      }
      final kept = input.readAsBytesSync();
      final status = await migration().recover();
      expect(status!.issues, {issue: 1});
      expect(status.pendingFiles, 1);
      expect(input.readAsBytesSync(), kept);
      input.writeAsStringSync('page');
      output.writeAsStringSync('page');
      expect(await migration().recover(), isNull);
      expect(input.existsSync(), isFalse);
      expect(migration().hasPendingCleanup, isFalse);
    });
  }

  test('切换后配置指回源目录时，不覆盖配置也不删除当前书库', () async {
    await interruptCleanup();
    pathFile.writeAsStringSync(source.path);
    final status = await migration().recover();
    expect(status!.issues, {LocalStorageCleanupIssue.publicationFailed: 1});
    expect(status.published, isFalse);
    expect(status.pendingPublish, isTrue);
    expect(status.canRollback, isFalse);
    await expectLater(
      migration().ignoreCleanup(),
      throwsA(isA<FileSystemException>()),
    );
    expect(migration().hasPendingCleanup, isTrue);
    expect(pathFile.readAsStringSync(), source.path);
    expect(File(p.join(source.path, 'page.png')).readAsStringSync(), 'page');
  });

  test('清单包含越界路径时保留旧文件和库外文件', () async {
    await interruptCleanup();
    final outside = File(p.join(root.path, 'outside'))
      ..writeAsStringSync('page');
    db.execute(
      "UPDATE local_storage_cleanup_entry SET relative = '../outside'",
    );
    final status = await migration().recover();
    expect(status!.issues[LocalStorageCleanupIssue.invalidRecord], 1);
    expect(outside.readAsStringSync(), 'page');
    expect(File(p.join(source.path, 'page.png')).readAsStringSync(), 'page');
  });

  test('无清单的旧记录仅恢复路径，重试和忽略均保留旧文件', () async {
    db.execute(
      'CREATE TABLE local_storage_move (id INTEGER PRIMARY KEY, source TEXT, destination TEXT)',
    );
    db.execute('INSERT INTO local_storage_move VALUES (1, ?, ?)', [
      source.path,
      destination.path,
    ]);
    final old = File(p.join(source.path, 'page.png'));
    old.copySync(p.join(destination.path, 'page.png'));
    for (var attempt = 0; attempt < 2; attempt++) {
      final status = await migration().recover();
      expect(status!.issues, {LocalStorageCleanupIssue.legacy: 1});
      expect(status.pendingFiles, isNull);
      expect(published, destination.path);
      expect(old.readAsStringSync(), 'page');
    }
    await migration().ignoreCleanup();
    expect(migration().hasPendingCleanup, isFalse);
    expect(old.readAsStringSync(), 'page');
  });

  test('清单写入失败时路径与漫画引用一起回滚', () async {
    expect(migration().hasPendingCleanup, isFalse);
    db.execute(
      '''CREATE TRIGGER fail_manifest BEFORE INSERT ON local_storage_cleanup_entry
      BEGIN SELECT RAISE(ABORT, 'write failed'); END''',
    );
    await expectLater(
      migration().move(source, destination),
      throwsA(isA<SqliteException>()),
    );
    expect(published, source.path);
    expect(pathFile.readAsStringSync(), source.path);
    expect(File(p.join(source.path, 'page.png')).readAsStringSync(), 'page');
    expect(
      db
          .select("SELECT directory FROM comics WHERE id = 'owned'")
          .single['directory'],
      '${source.path}/book',
    );
    expect(migration().hasPendingCleanup, isFalse);
    expect(db.select('SELECT * FROM local_storage_copy'), hasLength(1));
  });

  test('空子目录删除失败时保留记录，不递归删除之后放入的内容', () async {
    final book = Directory(p.join(source.path, 'book'))..createSync();
    final file = File(p.join(book.path, 'file'))..writeAsStringSync('content');
    final result = await migration(
      deleteEntry: (entry) {
        if (entry is Directory) throw const FileSystemException('locked');
        entry.deleteSync();
      },
    ).move(source, destination);
    expect(result.cleanup!.issues, {
      LocalStorageCleanupIssue.directoryDeleteFailed: 1,
    });
    expect(file.existsSync(), isFalse);
    file.writeAsStringSync('new');
    expect(await migration().recover(), isNotNull);
    expect(file.readAsStringSync(), 'new');
    await migration().ignoreCleanup();
    expect(file.readAsStringSync(), 'new');
  });

  test('书库管理器在迁移和重启后保留提示，重试与忽略只处理待清理内容', () async {
    final data = Directory(p.join(root.path, 'app'))..createSync();
    App.dataPath = App.cachePath = data.path;
    File(p.join(data.path, 'local_path')).writeAsStringSync(source.path);
    addTearDown(LocalManager.resetForTesting);
    Future<LocalManager> reopen() async {
      LocalManager.resetForTesting();
      LocalManager.debugSkipComicSourceInit = true;
      final manager = LocalManager();
      await manager.init();
      return manager;
    }

    final original = File(p.join(source.path, 'page.png'));
    final target = File(p.join(destination.path, 'page.png'));
    var manager = await reopen();
    final error = await manager.setNewPath(
      destination.path,
      onMigrationProgress: (progress) {
        if (progress.phase == LocalStorageMigrationPhase.committing) {
          target.writeAsStringSync('edit');
        }
      },
    );
    expect(error, isNull);
    expect(manager.path, destination.path);
    expect(manager.storageCleanup!.issues, {
      LocalStorageCleanupIssue.targetChanged: 1,
    });
    final extra = File(p.join(source.path, 'user.txt'))
      ..writeAsStringSync('mine');
    manager = await reopen();
    expect(manager.path, destination.path);
    expect(manager.storageCleanup!.issues, {
      LocalStorageCleanupIssue.targetChanged: 1,
      LocalStorageCleanupIssue.unlistedEntry: 1,
    });
    expect(original.readAsStringSync(), 'page');
    target.writeAsStringSync('page');
    await manager.resolveStorageCleanup(ignore: false);
    expect(original.existsSync(), isFalse);
    expect(manager.storageCleanup!.issues, {
      LocalStorageCleanupIssue.unlistedEntry: 1,
    });
    await manager.resolveStorageCleanup(ignore: true);
    expect(manager.storageCleanup, isNull);
    manager = await reopen();
    expect(manager.storageCleanup, isNull);
    expect(manager.path, destination.path);
    expect(extra.readAsStringSync(), 'mine');
  });

  for (final linkOnSource in [true, false]) {
    test('拒绝穿过中间目录链接清理同内容文件，链接位于源端=$linkOnSource', () async {
      final folder = Directory(p.join(source.path, 'Books'))..createSync();
      File(
        p.join(source.path, 'page.png'),
      ).renameSync(p.join(folder.path, 'page.png'));
      await interruptCleanup();
      final changed = Directory(
        p.join(linkOnSource ? source.path : destination.path, 'Books'),
      );
      final outside = changed.renameSync(p.join(root.path, 'books'));
      final link = Link(changed.path)..createSync(outside.path);
      try {
        final status = await migration().recover();
        expect(
          status!.issues[LocalStorageCleanupIssue.unsafePath],
          greaterThan(0),
        );
        expect(
          File(p.join(outside.path, 'page.png')).readAsStringSync(),
          'page',
        );
        expect(
          File(p.join(folder.path, 'page.png')).readAsStringSync(),
          'page',
        );
      } finally {
        link.deleteSync();
      }
    });
  }

  test('大小写折叠匹配但根目录身份不同，不改写独立书目', () async {
    final other = p.join(root.path, 'OLD');
    final independent = p.join(other, 'book');
    db.execute('INSERT INTO comics VALUES (?,0,?)', [
      'case-sensitive',
      independent,
    ]);
    await IOOverrides.runZoned(
      () => migration().move(source, destination),
      fseIdenticalSync: (left, right) =>
          right != other && p.equals(left, right),
    );
    expect(
      db
          .select("SELECT directory FROM comics WHERE id='case-sensitive'")
          .single['directory'],
      independent,
    );
    expect(
      db
          .select("SELECT directory FROM comics WHERE id='owned'")
          .single['directory'],
      p.join(destination.path, 'book'),
    );
  });

  for (final firstUse in [true, false]) {
    test('路径发布失败仍返回原生效目录且不二次读取，首次使用=$firstUse', () async {
      final locked = _LockedPath(pathFile.path);
      if (firstUse) {
        pathFile.deleteSync();
        Directory('${pathFile.path}.new').createSync();
      } else {
        pathFile = locked;
      }
      final result = await migration().move(source, destination);
      expect(locked.reads, firstUse ? 0 : 1);
      expect(result.activePath, source.path);
      expect(result.cleanup!.blocksWrites, isTrue);
      expect(migration().hasPendingCleanup, isTrue);
      expect(File(p.join(source.path, 'page.png')).readAsStringSync(), 'page');
    });
  }

  for (final reason in ['缺页', '同长度改写', '相对书目缺失', '队列目录缺失', '清单缺项']) {
    test('待发布回退拒绝不完整旧库：$reason', () async {
      final book = Directory(p.join(source.path, 'book'))..createSync();
      final failed = migration(
        persist: () async => throw const FileSystemException('checkpoint'),
      );
      await failed.move(source, destination);
      final original = File(p.join(source.path, 'page.png'));
      switch (reason) {
        case '缺页':
          original.deleteSync();
        case '同长度改写':
          original.writeAsStringSync('edit');
        case '相对书目缺失':
          book.deleteSync();
        case '清单缺项':
          db.execute('DELETE FROM local_storage_cleanup_entry');
      }
      final status = await migration(
        outputs: () => [
          if (reason == '队列目录缺失') p.join(destination.path, 'missing'),
        ],
      ).rollback();
      expect(status!.issues, {LocalStorageCleanupIssue.rollbackUnsafe: 1});
      expect(status.blocksWrites, isTrue);
      expect(pathFile.readAsStringSync(), destination.path);
      expect(
        db
            .select('SELECT checkpointed FROM local_storage_cleanup')
            .single['checkpointed'],
        0,
      );
      expect(
        File(p.join(destination.path, 'page.png')).readAsStringSync(),
        'page',
      );
    });
  }

  test('旧版发布转存仅人工核对，离线重启不再回退到空旧根', () async {
    db.execute(
      'CREATE TABLE local_storage_move(id INTEGER PRIMARY KEY, source TEXT, destination TEXT)',
    );
    db.execute('INSERT INTO local_storage_move VALUES(1,?,?)', [
      source.path,
      destination.path,
    ]);
    File(p.join(source.path, 'page.png')).deleteSync();
    final offline = destination.renameSync(p.join(root.path, 'offline'));
    final pending = await migration().rollback();
    expect(pending!.pendingPublish, isTrue);
    expect(pending.canRollback, isFalse);
    expect(db.select('SELECT * FROM local_storage_move'), hasLength(1));
    offline.renameSync(destination.path);
    expect((await migration().recover())!.published, isTrue);
    expect(db.select('SELECT * FROM local_storage_move'), isEmpty);
    expect(
      db
          .select('SELECT checkpointed FROM local_storage_cleanup')
          .single['checkpointed'],
      1,
    );
    destination.renameSync(offline.path);
    db.close();
    db = sqlite3.open(p.join(root.path, 'local.db'));
    final status = await migration().recover();
    expect(status!.issues, {LocalStorageCleanupIssue.legacy: 1});
    expect(status.pendingPublish, isFalse);
    expect(status.canRollback, isFalse);
    expect(pathFile.readAsStringSync(), destination.path);
  });

  group('手动清理与待发布保护', () {
    late LocalManager manager;
    late File configured;
    late File target;

    Future<void> reopen({bool readOnly = false}) async {
      LocalManager.resetForTesting();
      LocalManager.debugSkipComicSourceInit = true;
      manager = LocalManager();
      if (readOnly) {
        await IOOverrides.runWithIOOverrides(manager.init, _ReadOnlyProbe());
      } else {
        await manager.init();
      }
    }

    Future<void> leavePendingCleanup() async {
      final error = await manager.setNewPath(
        destination.path,
        onMigrationProgress: (progress) {
          if (progress.phase == LocalStorageMigrationPhase.committing) {
            target.writeAsStringSync('edit');
          }
        },
      );
      expect(error, isNull);
      expect(manager.storageCleanup!.published, isTrue);
      target.writeAsStringSync('page');
    }

    setUp(() async {
      final data = Directory(p.join(root.path, 'app'))..createSync();
      App.dataPath = App.cachePath = data.path;
      configured = File(p.join(data.path, 'local_path'))
        ..writeAsStringSync(source.path);
      target = File(p.join(destination.path, 'page.png'));
      addTearDown(LocalManager.resetForTesting);
      await reopen();
    });

    for (final missing in [true, false]) {
      test('检查点与配置冲突时阻止相对书目写入，修复后先同步内存再清理，配置丢失=$missing', () async {
        await manager.add(_comic('existing'));
        await leavePendingCleanup();
        if (missing) {
          configured.deleteSync();
        } else {
          configured.writeAsStringSync(source.path);
        }
        await reopen();
        expect(manager.storageCleanup!.blocksWrites, isTrue);
        expect(manager.storageCleanup!.canRollback, isFalse);
        await expectLater(
          manager.add(_comic('blocked')),
          throwsA(isA<LocalComicStorageBusy>()),
        );
        await manager.resolveStorageCleanup(ignore: false);
        expect(File(p.join(source.path, 'page.png')).existsSync(), isTrue);
        final oldBook = manager.find('existing', ComicType.local)!;
        final waiting = _PendingDownload(p.join(source.path, 'unfinished'));
        manager.addTask(waiting);
        await manager.pendingDownloadTaskWrites;
        expect(waiting.resumes, 0);
        configured.writeAsStringSync(destination.path);
        await manager.resolveStorageCleanup(ignore: false);
        expect(manager.path, destination.path);
        expect(oldBook.baseDir, p.join(destination.path, 'existing'));
        expect(waiting.path, p.join(destination.path, 'unfinished'));
        expect(manager.storageCleanup, isNull);
        expect(waiting.resumes, 1);
        expect(target.readAsStringSync(), 'page');
      });
    }

    test('队列中缺失漫画源时不覆盖 JSON、不清理原件、不置检查点', () async {
      final obstruction = Directory('${configured.path}.new')..createSync();
      await manager.setNewPath(destination.path);
      obstruction.deleteSync();
      final queue = File(p.join(App.dataPath, 'downloading_tasks.json'));
      final raw = jsonEncode([
        {
          'type': 'CancelledDownloadOutput',
          'path': p.join(source.path, 'other'),
        },
        {
          'type': 'ImagesDownloadTask',
          'source': 'missing-source-959',
          'comicId': 'id',
          'path': source.path,
        },
      ]);
      queue.writeAsStringSync(raw);
      await reopen();
      expect(
        manager.storageCleanup!.issues[LocalStorageCleanupIssue
            .queueIncomplete],
        1,
      );
      expect(manager.storageCleanup!.blocksWrites, isTrue);
      await manager.saveCurrentDownloadingTasks();
      await manager.resolveStorageCleanup(ignore: false);
      expect(queue.readAsStringSync(), raw);
      expect(configured.readAsStringSync(), source.path);
      expect(File(p.join(source.path, 'page.png')).readAsStringSync(), 'page');
      final connection = sqlite3.open(p.join(App.dataPath, 'local.db'));
      try {
        expect(
          connection
              .select('SELECT checkpointed FROM local_storage_cleanup')
              .single['checkpointed'],
          0,
        );
      } finally {
        connection.close();
      }
    });

    for (final multiple in [false, true]) {
      test('损坏记录可人工解除且不删文件，多表头=$multiple', () async {
        await leavePendingCleanup();
        final connection = sqlite3.open(p.join(App.dataPath, 'local.db'));
        try {
          if (multiple) {
            connection.execute(
              'INSERT INTO local_storage_move VALUES (1,?,?)',
              [source.path, destination.path],
            );
          } else {
            connection.execute('DELETE FROM local_storage_cleanup');
          }
        } finally {
          connection.close();
        }
        await reopen();
        expect(manager.storageCleanup!.damaged, isTrue);
        expect(manager.storageCleanup!.pendingPublish, isFalse);
        expect(manager.storageCleanup!.canRollback, isFalse);
        expect(LocalComicStorageGuard.instance.publicationPending, isTrue);
        await manager.resolveStorageCleanup(ignore: true);
        expect(manager.storageCleanup, isNull);
        expect(LocalComicStorageGuard.instance.publicationPending, isFalse);
        expect(
          File(p.join(source.path, 'page.png')).readAsStringSync(),
          'page',
        );
        expect(target.readAsStringSync(), 'page');
        await manager.add(_comic('ok'));
      });
    }

    test('普通目录丢失时先确认，再将旧书固定到旧目录并绑定空目录', () async {
      await manager.add(_comic('book'));
      source.renameSync(p.join(root.path, 'offline'));
      await reopen();
      expect(manager.path, source.path);
      var asks = 0;
      for (final confirm in [false, true]) {
        final result = await manager.setNewPath(
          destination.path,
          confirmRebind: () async {
            asks++;
            return confirm;
          },
        );
        expect(result, isNull);
        expect(manager.path, confirm ? destination.path : source.path);
        expect(
          manager.find('book', ComicType.local)!.directory,
          confirm ? '${source.path}/book' : 'book',
        );
      }
      expect(asks, 2);
      expect(configured.readAsStringSync(), destination.path);
    });

    test('原生目录仍可读取但写探针失败时走迁移，不要求重绑', () async {
      await reopen(readOnly: true);
      expect(manager.storageNotWritable, isTrue);
      var asked = false;
      expect(
        await manager.setNewPath(
          destination.path,
          confirmRebind: () async {
            asked = true;
            return true;
          },
        ),
        isNull,
      );
      expect(asked, isFalse);
      expect(target.readAsStringSync(), 'page');
    });

    for (final repair in [true, false]) {
      test('独占期间显式重试优先于普通续传，待补页=$repair', () async {
        await leavePendingCleanup();
        final normal = _PendingDownload(null)
          ..isPaused = false
          ..stopping = Completer<void>();
        final requested = _PendingDownload(null)
          ..isError = !repair
          ..isAwaitingMissingPages = repair;
        manager.downloadingTasks.addAll([normal, requested]);
        final resolving = manager.resolveStorageCleanup(ignore: false);
        await Future<void>.delayed(Duration.zero);
        await manager.resumeTask(requested);
        expect(requested.resumes, 0);
        normal.stopping!.complete();
        await resolving;
        expect(requested.resumes, 1);
        expect(normal.resumes, 0);
      });
    }

    test('路径写入失败后目标离线，重启阻止相对写入与下载，回退后恢复', () async {
      final obstruction = Directory('${configured.path}.new')..createSync();
      expect(await manager.setNewPath(destination.path), isNull);
      expect(manager.storageCleanup!.pendingPublish, isTrue);
      expect(manager.path, source.path);
      final offline = destination.renameSync(p.join(root.path, 'offline'));
      obstruction.deleteSync();
      await reopen();
      expect(manager.storageCleanup!.pendingPublish, isTrue);
      await expectLater(
        manager.add(_comic('blocked')),
        throwsA(isA<LocalComicStorageBusy>()),
      );
      await expectLater(
        LocalComicStorageGuard.instance.runImport(() async => fail('不能开始写入')),
        throwsA(isA<LocalComicStorageBusy>()),
      );
      Directory(p.join(source.path, 'unfinished')).createSync();
      final queued = _PendingDownload(p.join(source.path, 'unfinished'));
      manager.addTask(queued);
      await manager.pendingDownloadTaskWrites;
      expect(queued.resumes, 0);
      await manager.resolveStorageCleanup(ignore: false, rollback: true);
      expect(manager.storageCleanup, isNull);
      expect(manager.path, source.path);
      expect(queued.resumes, 1);
      expect(queued.path, p.join(source.path, 'unfinished'));
      await manager.add(_comic('allowed'));
      expect(manager.find('allowed', ComicType.local), isNotNull);
      expect(File(p.join(offline.path, 'page.png')).readAsStringSync(), 'page');
      expect(File(p.join(source.path, 'page.png')).readAsStringSync(), 'page');
    });

    for (final ignore in [true, false]) {
      test('重新发布前等待活跃写盘与取消屏障，保存下载路径后再释放，忽略=$ignore', () async {
        final obstruction = Directory('${configured.path}.new')..createSync();
        expect(await manager.setNewPath(destination.path), isNull);
        obstruction.deleteSync();
        final active = _PendingDownload(p.join(source.path, 'active'))
          ..isPaused = false
          ..stopping = Completer<void>();
        final cancelling = _PendingDownload(p.join(source.path, 'cancelling'));
        manager.downloadingTasks.addAll([active, cancelling]);
        final resolving = manager.resolveStorageCleanup(ignore: ignore);
        await Future<void>.delayed(Duration.zero);
        expect(active.isPaused, isTrue);
        expect(active.path, p.join(source.path, 'active'));
        expect(configured.readAsStringSync(), source.path);
        String? cleaned;
        final removal = manager.cancelTask(
          cancelling,
          wasActive: false,
          stopped: null,
          cleanOutput: (output) async {
            cleaned = output;
          },
        );
        await manager.pendingDownloadTaskWrites;
        expect(cleaned, isNull);
        active.stopping!.complete();
        await Future.wait([resolving, removal]);
        expect(cleaned, p.join(destination.path, 'cancelling'));
        expect(active.path, p.join(destination.path, 'active'));
        expect(active.resumes, 1);
        final queue =
            jsonDecode(
                  File(
                    p.join(App.dataPath, 'downloading_tasks.json'),
                  ).readAsStringSync(),
                )
                as List;
        expect(queue.single['path'], active.path);
        expect(manager.storageCleanup, isNull);
        expect(File(p.join(source.path, 'page.png')).existsSync(), ignore);
      });
    }

    test('已发布重启清理最后文件后写探针失败仍保留配置目录', () async {
      await leavePendingCleanup();
      await reopen(readOnly: true);
      expect(manager.storageNotWritable, isTrue);
      expect(manager.storageCleanup, isNull);
      expect(manager.path, destination.path);
      expect(configured.readAsStringSync(), destination.path);
      expect(target.readAsStringSync(), 'page');
      expect(source.listSync(), isEmpty);
    });

    for (final manualPause in [false, true]) {
      test('清理独占期间新增的队列请求在释放后补调度，手动暂停=$manualPause', () async {
        await leavePendingCleanup();
        final barrier = _PendingDownload(null)
          ..stopping = Completer<void>()
          ..isError = true;
        final missing = _PendingDownload(null)..isAwaitingMissingPages = true;
        manager.downloadingTasks.addAll([barrier, missing]);
        final cleaning = manager.resolveStorageCleanup(ignore: false);
        await Future<void>.delayed(Duration.zero);
        final queued = _PendingDownload(null);
        manager.addTask(queued);
        expect(queued.resumes, 0);
        if (manualPause) await manager.pauseTask(queued);
        barrier.stopping!.complete();
        await cleaning;
        await manager.pendingDownloadTaskWrites;
        expect(queued.resumes, manualPause ? 0 : 1);
        expect(barrier.resumes, 0);
        expect(missing.resumes, 0);
      });
    }

    testWidgets('重进存储页后后台重试结束，清理状态自动恢复为换路径入口', (tester) async {
      await tester.runAsync(leavePendingCleanup);
      final barrier = _PendingDownload(null)..stopping = Completer<void>();
      manager.downloadingTasks.add(barrier);
      await tester.runAsync(() async {
        CacheManager.debugDisableInitialScan = true;
        CacheManager();
      });
      addTearDown(CacheManager.resetForTesting);
      const page = MaterialApp(home: Scaffold(body: StorageSettings()));
      await tester.pumpWidget(page);
      expect(find.text('Retry safe cleanup'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      late Future<void> resolving;
      await tester.runAsync(() async {
        resolving = manager.resolveStorageCleanup(ignore: false);
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pumpWidget(page);
      expect(find.text('Retry safe cleanup'), findsOneWidget);
      await tester.runAsync(() async {
        barrier.stopping!.complete();
        await resolving;
      });
      await tester.pumpAndSettle();
      expect(find.text('Change Storage Path'), findsOneWidget);
      expect(find.text('Retry safe cleanup'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('unavailable SAF library', () {
    late LocalManager manager;
    late _UnavailableSafIO io;
    late File configuredPath;

    setUp(() async {
      final appData = Directory(p.join(root.path, 'app'))..createSync();
      App.dataPath = App.cachePath = appData.path;
      configuredPath = File(p.join(appData.path, 'local_path'))
        ..writeAsStringSync(_oldPath);
      io = _UnavailableSafIO(source);
      LocalManager.resetForTesting();
      LocalManager.debugSkipComicSourceInit = true;
      addTearDown(LocalManager.resetForTesting);
      manager = LocalManager();
      await IOOverrides.runWithIOOverrides(manager.init, io);
      await manager.add(_comic('owned'));
    });

    test('cancelling the rebind keeps the old path and references', () async {
      expect(
        await IOOverrides.runWithIOOverrides(
          () => manager.setNewPath(destination.path),
          io,
        ),
        isNotNull,
      );
      var asked = false;
      await IOOverrides.runWithIOOverrides(
        () => manager.setNewPath(
          destination.path,
          confirmRebind: () async {
            asked = true;
            return false;
          },
        ),
        io,
      );

      expect(asked, isTrue);
      expect(configuredPath.readAsStringSync(), _oldPath);
      expect(manager.path, _oldPath);
      expect(manager.find('owned', ComicType.local)?.directory, 'owned');
      expect(destination.listSync(), isEmpty);
    });

    test(
      'failed destination checks and persistence leave the old path',
      () async {
        final existing = File(p.join(destination.path, 'existing.png'))
          ..writeAsStringSync('existing');
        Future<String?> attempt() => IOOverrides.runWithIOOverrides(
          () => manager.setNewPath(
            destination.path,
            confirmRebind: () async => true,
          ),
          io,
        );

        expect(await attempt(), isNotNull);
        expect(existing.readAsStringSync(), 'existing');
        existing.deleteSync();
        Directory('${configuredPath.path}.new').createSync();

        expect(await attempt(), isNotNull);
        expect(configuredPath.readAsStringSync(), _oldPath);
        expect(manager.path, _oldPath);
        expect(manager.find('owned', ComicType.local)?.directory, 'owned');
        expect(destination.listSync(), isEmpty);
      },
    );

    test(
      'confirmation keeps old files, comic references and download output',
      () async {
        io.canStat = true; // Provider 能查询根目录的属性，但拒绝列出内容。
        final output = '$_oldPath/unfinished';
        final task = _PendingDownload(output);
        manager.downloadingTasks.add(task);
        await manager.saveCurrentDownloadingTasks();
        final checkpoint = File(p.join(App.dataPath, 'downloading_tasks.json'));
        final snapshot = checkpoint.readAsStringSync();
        final loaded = manager.find('owned', ComicType.local)!;
        var asked = false;

        expect(
          await IOOverrides.runWithIOOverrides(
            () => manager.setNewPath(
              destination.path,
              confirmRebind: () async {
                asked = true;
                return true;
              },
            ),
            io,
          ),
          isNull,
        );

        expect(asked, isTrue);
        expect(configuredPath.readAsStringSync(), destination.path);
        expect(manager.path, destination.path);
        expect(
          manager.find('owned', ComicType.local)?.directory,
          '$_oldPath/owned',
        );
        expect(loaded.baseDir, p.join(_oldPath, 'owned'));
        expect(
          File(p.join(source.path, 'page.png')).readAsStringSync(),
          'page',
        );
        expect(destination.listSync(), isEmpty);
        expect(checkpoint.readAsStringSync(), snapshot);
        expect(task.path, output);

        await manager.completeTask(task);
        expect(manager.find('unfinished', ComicType.local)?.baseDir, output);

        LocalManager.resetForTesting();
        LocalManager.debugSkipComicSourceInit = true;
        manager = LocalManager();
        await manager.init();
        expect(manager.path, destination.path);
        expect(
          manager.find('owned', ComicType.local)?.baseDir,
          '$_oldPath/owned',
        );
        expect(manager.find('unfinished', ComicType.local)?.baseDir, output);
      },
    );
  });
}

LocalComic _comic(String id) => LocalComic(
  id: id,
  title: id,
  subtitle: '',
  tags: const [],
  directory: id,
  chapters: null,
  cover: 'page.png',
  comicType: ComicType.local,
  downloadedChapters: const [],
  createdAt: DateTime(2026),
);

class _LockedPath extends Fake implements File {
  _LockedPath(this.path);
  @override
  final String path;
  int reads = 0;
  @override
  bool existsSync() => true;
  @override
  String readAsStringSync({Encoding encoding = utf8}) {
    reads++;
    throw FileSystemException('locked', path);
  }
}

final class _ReadOnlyProbe extends IOOverrides {
  @override
  File createFile(String path) => p.basename(path).startsWith('venera-test-')
      ? _UnavailableSafFile()
      : super.createFile(path);
}

final class _UnavailableSafIO extends IOOverrides {
  _UnavailableSafIO(this.backing);

  final Directory backing;
  bool canStat = false;

  @override
  Directory createDirectory(String path) => path == _oldPath
      ? _UnavailableSafDirectory(backing, canStat)
      : super.createDirectory(path);

  @override
  File createFile(String path) => path.startsWith(_oldPath)
      ? _UnavailableSafFile()
      : super.createFile(path);
}

class _UnavailableSafDirectory extends Fake implements Directory {
  _UnavailableSafDirectory(this.backing, this.canStat);

  final Directory backing;
  final bool canStat;

  @override
  String get path => _oldPath;

  @override
  Future<bool> exists() async => canStat;

  @override
  Future<FileStat> stat() => backing.stat();

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => Stream.error(FileSystemException('Provider is offline', path));
}

class _UnavailableSafFile extends Fake implements File {
  @override
  void createSync({bool recursive = false, bool exclusive = false}) {
    throw const FileSystemException('Provider is offline');
  }
}

class _PendingDownload extends Fake implements DownloadTask {
  _PendingDownload(this.path);

  @override
  String? path;

  @override
  bool isPaused = true;
  @override
  bool isPausedByUser = false;
  @override
  bool isError = false;
  @override
  bool isAwaitingMissingPages = false;
  int resumes = 0;
  Completer<void>? stopping;
  @override
  void pause() => isPaused = true;
  @override
  void resume() {
    isPaused = false;
    resumes++;
  }

  @override
  void relocateOutput(String source, String destination) {
    if (path != null && p.isWithin(source, path!)) {
      path = p.join(destination, p.relative(path!, from: source));
    }
  }

  @override
  Future<void> get pendingCleanup => stopping?.future ?? Future.value();

  @override
  void keepDownloadedOutput() {}

  @override
  Map<String, dynamic> toJson() => {'path': path};

  @override
  LocalComic toLocalComic() => _comic('unfinished');
}
