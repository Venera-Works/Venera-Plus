import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/local_comics/local_storage_migration.dart';
import 'package:venera_plus/foundation/app.dart';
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

      expect(result, LocalStorageMigrationResult.cancelled);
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
        LocalStorageMigrationResult.completed,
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
  void pause() {}

  @override
  Future<void> get pendingCleanup => Future.value();

  @override
  void keepDownloadedOutput() {}

  @override
  Map<String, dynamic> toJson() => {'path': path};

  @override
  LocalComic toLocalComic() => _comic('unfinished');
}
