import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

LocalComic _comic(String title) => LocalComic(
  id: title,
  title: title,
  subtitle: '',
  tags: const [],
  directory: title,
  chapters: null,
  cover: 'cover.png',
  comicType: ComicType.local,
  downloadedChapters: const [],
  createdAt: DateTime(2026),
);

class _Ops implements ComicBackupWebDavOps {
  final directories = <String>{};
  final remote = <String, List<int>>{};
  int uploads = 0, downloads = 0;
  String? loseAcknowledgementFor = '.metadata.json';
  @override
  Future<void> test(BackupConfig config) async {}
  @override
  Future<List<RemoteEntry>> list(BackupConfig config, String directory) async {
    bool isChild(String path) =>
        path.startsWith(directory) &&
        path.length > directory.length &&
        !path.substring(directory.length).contains('/');
    return [
      for (final path in directories)
        if (isChild(path.substring(0, path.length - 1)))
          RemoteEntry(
            name: path.split('/').reversed.skip(1).first,
            path: path,
            isDirectory: true,
          ),
      for (final path in remote.keys)
        if (isChild(path))
          RemoteEntry(
            name: path.split('/').last,
            path: path,
            isDirectory: false,
            size: remote[path]!.length,
            modifiedAt: DateTime(2026).millisecondsSinceEpoch,
          ),
    ];
  }

  @override
  Future<void> ensureDirectory(BackupConfig config, String directory) async {
    directories.add(directory);
  }

  @override
  Future<void> uploadFile(
    BackupConfig config,
    String local,
    String path,
  ) async {
    uploads++;
    remote[path] = await File(local).readAsBytes();
    final suffix = loseAcknowledgementFor;
    if (suffix != null && path.endsWith(suffix)) {
      loseAcknowledgementFor = null;
      throw const SocketException('response lost');
    }
  }

  @override
  Future<void> downloadFile(
    BackupConfig config,
    String path,
    String local,
  ) async {
    downloads++;
    await File(local).writeAsBytes(remote[path]!);
  }

  @override
  Future<void> deleteFile(BackupConfig config, String path) async =>
      remote.remove(path);
}

void main() {
  late Directory root;
  late _Ops operations;
  setUp(() {
    root = Directory.systemTemp.createTempSync('archive-batch-');
    App.cachePath = App.dataPath = root.path;
    appdata.settings['backupWebdav'] = [
      'https://example.invalid/dav',
      'user',
      'secret-password',
    ];
    appdata.settings['backupWebdavPath'] = '/archive/';
    appdata.settings['backupRemoteLocation'] = null;
    operations = _Ops();
    ComicBackupManager.ops = operations;
    ComicBackupManager.exportComic = (comic, path) async {
      await File(path).writeAsString(comic.title);
      await File('$path.metadata.json').writeAsString('{}');
      await File('$path.cover.png').writeAsBytes([1]);
    };
  });
  tearDown(() {
    ComicBackupManager.resetOps();
    ComicBackupManager.exportComic = null;
    ComicBackupManager.importComic = null;
    ComicBackupManager.registerImportedComic = null;
    root.deleteSync(recursive: true);
  });

  test(
    'a lost sidecar response only retries missing files and unfinished comics',
    () async {
      final batch = ComicBackupManager.createBackupBatch([
        _comic('One'),
        _comic('Two'),
      ]);
      addTearDown(batch.dispose);
      await batch.run();
      expect(batch.items.map((item) => item.state), [
        ArchiveItemState.failed,
        ArchiveItemState.success,
      ]);
      expect(operations.uploads, 4);
      final listed = await ComicBackupManager.listBackups();
      expect(listed.data.single.name, batch.items[1].fileName);
      await batch.run(retryFailed: true);
      expect(batch.count(ArchiveItemState.success), 2);
      expect(operations.uploads, 6);
      expect(operations.remote, hasLength(6));
      expect(operations.downloads, 1);
    },
  );

  test(
    'a lost CBZ response is verified without uploading the group again',
    () async {
      operations.loseAcknowledgementFor = '.cbz';
      final batch = ComicBackupManager.createBackupBatch([_comic('One')]);
      addTearDown(batch.dispose);
      await batch.run();
      expect(batch.items.single.state, ArchiveItemState.failed);
      expect(operations.uploads, 3);
      await batch.run(retryFailed: true);
      expect(batch.items.single.state, ArchiveItemState.success);
      expect(operations.uploads, 3);
      expect(operations.downloads, 1);
    },
  );

  test(
    'a same-name conflict is preserved when the retry digest differs',
    () async {
      operations.loseAcknowledgementFor = '.cbz';
      final batch = ComicBackupManager.createBackupBatch([_comic('One')]);
      addTearDown(batch.dispose);
      await batch.run();
      final path = operations.remote.keys.singleWhere(
        (path) => path.endsWith('.cbz'),
      );
      operations.remote[path] = [9, 8, 7];
      await batch.run(retryFailed: true);
      expect(batch.items.single.state, ArchiveItemState.failed);
      expect(operations.remote[path], [9, 8, 7]);
      expect(operations.uploads, 3);
    },
  );

  test(
    'an uncertain registration cannot be repeated by retrying the batch',
    () async {
      final file = BackupFile(
        name: 'book.cbz',
        size: 1,
        modified: DateTime(2026),
      );
      operations.remote['/archive/book.cbz'] = [1];
      var registrations = 0;
      ComicBackupManager.importComic = (_) async => _comic('Imported');
      ComicBackupManager.registerImportedComic = (_) async {
        registrations++;
        throw StateError('acknowledgement lost');
      };
      final batch = ComicBackupManager.createRestoreBatch([file]);
      addTearDown(batch.dispose);
      await batch.run();
      expect(batch.items.single.canRetry, isFalse);
      await batch.run(retryFailed: true);
      expect(registrations, 1);
    },
  );

  testWidgets('result dialog stays open and retries only the failed item', (
    tester,
  ) async {
    final calls = [0, 0];
    final batch = ComicArchiveBatch(
      items: [
        ArchiveItem(title: 'One', fileName: 'one.cbz'),
        ArchiveItem(title: 'Two', fileName: 'two.cbz'),
      ],
      errorText: (error) => error.toString(),
      action: (index, retry, cancelled) async {
        calls[index]++;
        if (index == 0 && !retry) throw StateError('temporary failure');
        return ArchiveItemState.success;
      },
    );
    addTearDown(batch.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ComicArchiveTransferDialog(title: 'Archive', batch: batch),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Retry this item'), findsOneWidget);
    expect(find.textContaining('temporary failure'), findsOneWidget);
    await tester.tap(find.text('Retry this item'));
    await tester.pumpAndSettle();
    expect(calls, [2, 1]);
    expect(find.text('Retry this item'), findsNothing);
    expect(find.text('Close'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
