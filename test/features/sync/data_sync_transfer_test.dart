import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import '../../support/sqlite.dart';

const _account = StorageAccount(
  id: 'sync-cloud',
  backend: StorageBackend.openlist,
  driver: 'GoogleDrive',
  name: 'Sync cloud',
  authorization: {},
);

void main() {
  late Directory fallbackRoot;
  late Directory directory;
  late String previousDataPath;
  late String previousCachePath;
  late Map<String, dynamic> previousSettings;
  late Map<String, dynamic> previousImplicit;
  late _SyncRpc rpc;

  setUpAll(() async {
    // App paths are late until application startup. Keep a suite-owned fallback
    // so each test can snapshot and restore them safely.
    fallbackRoot = await Directory.systemTemp.createTemp(
      'venera-sync-transfer-fallback-',
    );
    App.dataPath = fallbackRoot.path;
    App.cachePath = fallbackRoot.path;
  });

  tearDownAll(() async {
    if (await fallbackRoot.exists()) {
      await fallbackRoot.delete(recursive: true);
    }
  });

  setUp(() {
    directory = Directory.systemTemp.createTempSync('venera-sync-transfer-');
    previousDataPath = App.dataPath;
    previousCachePath = App.cachePath;
    previousSettings = Map<String, dynamic>.from(
      appdata.toJson()['settings'] as Map,
    );
    previousImplicit = Map<String, dynamic>.from(appdata.implicitData);
    App.dataPath = directory.path;
    App.cachePath = directory.path;
    Log.isMuted = true;
    DataSync.resetForTesting();
    DataSync.debugDisableWindowCloseHandler = true;
    rpc = _SyncRpc();
    RemoteStorageAccounts.instance.configureOpenList(rpc);
    appdata.settings.replaceAll({
      'dataVersion': 0,
      'webdav': const <String>[],
      remoteStorageAccountsSetting: [_account.toJson()],
      'syncRemoteLocation': const RemoteLocation(
        accountId: 'sync-cloud',
        directory: '/sync/',
      ).toJson(),
    });
    appdata.implicitData.clear();
    DataSync.debugSnapshotProducer = () async {
      final file = File('${directory.path}${Platform.pathSeparator}snapshot');
      await file.writeAsString('snapshot');
      return file;
    };
  });

  tearDown(() async {
    DataSync.resetForTesting();
    appdata.settings.replaceAll(previousSettings);
    appdata.implicitData
      ..clear()
      ..addAll(previousImplicit);
    // Await the queued write while the per-test paths still exist. This keeps a
    // completed test from writing into a later test's temporary directory.
    await appdata.saveData(false);
    App.dataPath = previousDataPath;
    App.cachePath = previousCachePath;
    Log.clear();
    Log.isMuted = false;
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  const baidu = StorageAccount(
    id: 'baidu',
    backend: StorageBackend.openlist,
    driver: 'BaiduNetdisk',
    name: 'Baidu',
    authorization: {
      'refresh_token': 'A',
      'token_updated_at': 100,
      'auth_version': 'parent',
    },
  );
  final rotated = baidu.copyWith(
    authorization: {
      'refresh_token': 'B',
      'token_updated_at': 10,
      'auth_version': 'child',
      'auth_parents': ['parent'],
    },
  );

  Future<void> initializeAccounts(StorageAccount target) async {
    rpc.protocol = true;
    rpc.mounts[baidu.id] = baidu;
    rpc.mounts[target.id] = target;
    appdata.settings[remoteStorageAccountsSetting] = rpc.mounts.values
        .map((item) => item.toJson())
        .toList();
    appdata.settings['syncRemoteLocation'] = {
      'accountId': target.id,
      'directory': '/sync/',
    };
    final manager = RemoteStorageAccounts.instance;
    manager.configureOpenList(rpc, dataDir: directory.path);
    await manager.ensureInitialized();
  }

  for (final paused in [false, true]) {
    test('切换目标时发生授权轮换后失败，恢复原通道冲突保护，已暂停=$paused', () async {
      await initializeAccounts(baidu);
      appdata.settings['dataVersion'] = 10;
      rpc.files.add('/sync/1-11-remote.venera');
      final sync = DataSync();
      appdata.implicitData['webdavSyncMode'] = 'realtime';
      if (paused) {
        appdata.implicitData['webdavAuthorizationPaused'] = true;
        appdata.implicitData['webdavSyncPending'] = true;
      }
      DataSync.debugUploadOverride = () async {
        rpc.mounts[baidu.id] = rotated;
        rpc.revision = 2;
        await RemoteStorageAccounts.instance.beforeExportSettings();
        return const Res.error('draft failed');
      };
      final result = await sync.configure(
        config: const [],
        remoteLocation: const RemoteLocation(
          accountId: 'baidu',
          directory: '/draft/',
        ),
        excludedFields: '',
        syncMode: DataSyncMode.scheduled,
        minutes: 30,
        initialUpload: true,
      );
      expect(result.error, isTrue);
      DataSync.debugUploadOverride = null;
      expect(appdata.settings['syncRemoteLocation']['directory'], '/sync/');
      expect(sync.hasPendingChanges, isTrue);
      if (!paused) {
        expect(appdata.implicitData['webdavAuthorizationOnly'], isTrue);
      }
      await sync.debugWaitForUploadBeforeClose();
      expect(appdata.implicitData['webdavAuthorizationPaused'], isTrue);
      final listed = rpc.listed.length;
      sync.onDataChanged();
      sync.checkForAutomaticSync(startup: true);
      await sync.debugWaitForUploadBeforeClose();
      expect(rpc.listed, hasLength(listed));
      expect(rpc.files, {'/sync/1-11-remote.venera'});
      expect(rpc.uploaded, isEmpty);
      expect(rpc.deleted, isEmpty);
      expect(sync.hasPendingChanges, isTrue);
    });
  }

  test('百度预检收到同刷新凭据未确认时不重试，旧 ready 不解除，当前兑换结清后恢复', () async {
    await initializeAccounts(
      _account.copyWith(authorization: {'refresh_token': 'sync'}),
    );
    DataSync();
    appdata.implicitData['webdavSyncMode'] = 'scheduled';
    rpc.files.add('/sync/1-10.venera');
    DataSync.debugAuthorizationReader = (file, local) async =>
        decodeSnapshotAuthorization(await file.readAsString(), local);
    void snapshot(StorageAccount value) {
      rpc.downloadContent = jsonEncode({
        'settings': {
          remoteStorageAccountsSetting: [value.toJson()],
        },
      });
    }

    snapshot(baidu.copyWith(authUnconfirmed: true, authExchangeId: 'x'));
    rpc.baiduError = 'auth_refresh_required';
    final manager = RemoteStorageAccounts.instance;
    final store = manager.storeFor(baidu.id);
    addTearDown(() => manager.release(store));
    final blocked = throwsA(
      isA<RemoteStorageException>().having(
        (e) => e.code,
        'code',
        'auth_refresh_uncertain',
      ),
    );
    await expectLater(store.list('/'), blocked);
    expect(manager.account(baidu.id)?.authUnconfirmed, isTrue);
    snapshot(baidu.copyWith(status: StorageAuthorizationStatus.valid));
    await expectLater(store.list('/'), blocked);
    expect(rpc.deferred, [true]);
    expect(rpc.savedVersions, isEmpty);
    snapshot(baidu.copyWith(authExchangeId: 'x', authExchangeSettled: true));
    rpc.baiduError = null;
    await store.list('/');
    expect(manager.account(baidu.id)?.authUnconfirmed, isFalse);
    expect(rpc.deferred, [true, false]);
    expect(rpc.downloaded, hasLength(3));
  });

  for (final remoteVersion in [10, 11]) {
    test('授权单独触发的补传遇到未合并版本 $remoteVersion 时保留本机和远端，重启不循环', () async {
      await initializeAccounts(baidu);
      appdata.settings['dataVersion'] = 9;
      final sync = DataSync();
      rpc.onSnapshotUpload = (_) {
        rpc.mounts[baidu.id] = rotated;
        rpc.revision = 2;
      };
      expect((await sync.uploadData()).success, isTrue);
      expect(sync.hasPendingChanges, isTrue);
      expect(appdata.settings['dataVersion'], 10);
      rpc.files.add('/sync/1-$remoteVersion-other.venera');
      rpc.onSnapshotUpload = null;
      appdata.implicitData['webdavSyncMode'] = 'realtime';
      await sync.debugWaitForUploadBeforeClose();
      expect(sync.hasPendingChanges, isTrue);
      expect(sync.lastError, isNotNull);
      expect(rpc.uploaded, hasLength(1));
      expect(rpc.deleted, isEmpty);
      expect(rpc.downloaded, isEmpty);
      expect(appdata.settings['dataVersion'], 10);
      await appdata.writeImplicitData();
      DataSync.resetForTesting();
      DataSync.debugDisableWindowCloseHandler = true;
      await appdata.loadDataForTesting(directory.path);
      appdata.implicitData =
          jsonDecode(
                await File(
                  '${directory.path}/implicitData.json',
                ).readAsString(),
              )
              as Map<String, dynamic>;
      final listed = rpc.listed.length;
      final restarted = DataSync();
      restarted.onDataChanged();
      await restarted.waitForDownload();
      await restarted.debugWaitForUploadBeforeClose();
      expect(restarted.hasPendingChanges, isTrue);
      expect(rpc.listed, hasLength(listed));
      expect(rpc.uploaded, hasLength(1));
      expect(rpc.deleted, isEmpty);
    });
  }

  for (final pending in [true, false]) {
    test('百度首次读前检查独立快照并只保存后继，待注册=$pending', () async {
      final channel = _account.copyWith(
        authorization: {'refresh_token': 'sync'},
      );
      rpc.protocol = true;
      rpc.mounts[channel.id] = channel;
      if (!pending) {
        rpc.mounts[baidu.id] = baidu.copyWith(
          status: StorageAuthorizationStatus.invalid,
        );
      }
      appdata.settings[remoteStorageAccountsSetting] = [
        baidu.toJson(),
        channel.toJson(),
      ];
      final manager = RemoteStorageAccounts.instance;
      manager.configureOpenList(rpc, dataDir: directory.path);
      await manager.ensureInitialized();
      final sync = DataSync();
      appdata.implicitData['webdavSyncMode'] = 'scheduled';
      rpc.files.add('/sync/1-12.venera');
      rpc.downloadContent = jsonEncode({
        'settings': {
          remoteStorageAccountsSetting: [rotated.toJson()],
          'cacheSize': 777,
        },
      });
      DataSync.debugAuthorizationReader = (file, local) async =>
          decodeSnapshotAuthorization(await file.readAsString(), local);
      final store = manager.storeFor(baidu.id);
      addTearDown(() => manager.release(store));
      await store.list('/');
      expect(rpc.downloaded, ['/sync/1-12.venera']);
      expect(rpc.savedVersions, ['child']);
      expect(rpc.deferred, [false]);
      expect(manager.account(baidu.id)?.authorization['refresh_token'], 'B');
      expect(sync.hasPendingChanges, isFalse);
      expect(appdata.settings['dataVersion'], 0);
    });
  }

  test('上传终态带回轮换时保留一次待同步，下一次相同版本不循环', () async {
    await initializeAccounts(baidu);
    final sync = DataSync();
    rpc.onSnapshotUpload = (_) {
      rpc.mounts[baidu.id] = rotated;
      rpc.revision = 2;
    };
    expect((await sync.uploadData()).success, isTrue);
    expect(sync.hasPendingChanges, isTrue);
    expect(
      RemoteStorageAccounts.instance.account(baidu.id)?.authorization,
      rotated.authorization,
    );
    expect((await sync.uploadData()).success, isTrue);
    expect(sync.hasPendingChanges, isFalse);
    expect(rpc.uploaded, hasLength(2));
    expect(rpc.downloaded, isEmpty);
  });

  for (final failure in ['auth_refresh_required', 'invalid_grant']) {
    test('百度 $failure 仅从独立同步通道恢复最新快照，不整包导入或重复上传', () async {
      await initializeAccounts(
        _account.copyWith(authorization: {'refresh_token': 'sync'}),
      );
      final sync = DataSync();
      appdata.implicitData['webdavSyncMode'] = 'scheduled';
      appdata.settings['cacheSize'] = 77;
      rpc.files.addAll(['/sync/2-9.venera', '/sync/1-10.venera']);
      rpc.contents['/sync/1-10.venera'] = jsonEncode({
        'settings': {
          'cacheSize': 999,
          'dataVersion': 88,
          remoteStorageAccountsSetting: [rotated.toJson()],
        },
      });
      DataSync.debugAuthorizationReader = (file, local) async =>
          decodeSnapshotAuthorization(await file.readAsString(), local);
      rpc.baiduError = failure;
      final manager = RemoteStorageAccounts.instance;
      final store = manager.storeFor(baidu.id);
      addTearDown(() => manager.release(store));
      await store.list('/');
      expect(rpc.downloaded, ['/sync/1-10.venera']);
      expect(rpc.deferred, [true, false]);
      expect(manager.account(baidu.id)?.authorization['refresh_token'], 'B');
      expect(
        manager.account(_account.id)?.authorization['refresh_token'],
        'sync',
      );
      expect(appdata.settings['cacheSize'], 77);
      expect(appdata.settings['dataVersion'], 0);
      expect(sync.hasPendingChanges, isFalse);
      expect(rpc.uploaded, isEmpty);
      expect(appdata.implicitData['webdavLastBackup'], isNull);
    });
  }

  for (final excluded in [false, true]) {
    test('同一失效账号或排除授权时不读取快照，排除=$excluded', () async {
      await initializeAccounts(
        excluded
            ? _account.copyWith(authorization: {'refresh_token': 'sync'})
            : baidu,
      );
      DataSync();
      appdata.implicitData['webdavSyncMode'] = 'scheduled';
      if (excluded) {
        appdata.settings['disableSyncFields'] = remoteStorageAccountsSetting;
      }
      rpc.files.add('/sync/1-1.venera');
      rpc.baiduError = 'invalid_grant';
      final store = RemoteStorageAccounts.instance.storeFor(baidu.id);
      addTearDown(() => RemoteStorageAccounts.instance.release(store));
      await expectLater(
        store.list('/'),
        throwsA(isA<RemoteStorageException>()),
      );
      expect(rpc.deferred, [false]);
      expect(rpc.downloaded, isEmpty);
    });
  }

  test(
    'cloud upload retains ten snapshots after adding a thirteenth',
    () async {
      for (var day = 1; day <= 12; day++) {
        rpc.files.add('/sync/$day-1.venera');
      }

      final result = await DataSync().uploadData();

      expect(result.success, isTrue);
      expect(rpc.snapshotPaths, hasLength(10));
      expect(
        rpc.deleted,
        containsAll([
          '/sync/1-1.venera',
          '/sync/2-1.venera',
          '/sync/3-1.venera',
        ]),
      );
    },
  );

  test(
    'cloud upload removes every prior same-day snapshot before count cleanup',
    () async {
      final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
      // The next upload must have a distinct name so the retention code can
      // protect it while removing all older snapshots from the same day.
      appdata.settings['dataVersion'] = 3;
      rpc.files.addAll([
        '/sync/$day-1.venera',
        '/sync/$day-2.venera',
        '/sync/$day-3.venera',
        for (var oldDay = 1; oldDay <= 9; oldDay++) '/sync/$oldDay-1.venera',
      ]);

      final result = await DataSync().uploadData();

      expect(result.success, isTrue);
      expect(rpc.snapshotPaths, hasLength(10));
      expect(rpc.uploaded.single, startsWith('/sync/$day-4-'));
      expect(rpc.snapshotPaths, contains(rpc.uploaded.single));
      expect(
        rpc.deleted,
        containsAll([
          '/sync/$day-1.venera',
          '/sync/$day-2.venera',
          '/sync/$day-3.venera',
        ]),
      );
    },
  );

  test('failed cloud upload preserves every existing snapshot', () async {
    rpc.files.addAll(['/sync/1-1.venera', '/sync/2-1.venera']);
    rpc.failUpload = true;

    final result = await DataSync().uploadData();

    expect(result.error, isTrue);
    expect(appdata.settings['dataVersion'], 0);
    final saved = jsonDecode(
      await File('${directory.path}/appdata.json').readAsString(),
    );
    expect(saved['settings']['dataVersion'], 0);
    expect(rpc.deleted, isEmpty);
    expect(
      rpc.snapshotPaths,
      containsAll(['/sync/1-1.venera', '/sync/2-1.venera']),
    );
  });

  test('清理在十五分钟内合并执行', () async {
    var now = DateTime(2026, 11, 17, 12);
    DataSync.debugNow = () => now;
    final sync = DataSync();
    expect((await sync.uploadData()).success, isTrue);
    expect((await sync.uploadData()).success, isTrue);
    expect(rpc.snapshotPaths, hasLength(2));
    expect(rpc.deleted, isEmpty);
    now = now.add(const Duration(minutes: 15));
    expect((await sync.uploadData()).success, isTrue);
    expect(rpc.snapshotPaths, hasLength(1));
    expect(rpc.deleted, hasLength(2));
    expect(rpc.listed, ['/sync/', '/sync/', '/sync/']);
  });

  test('达到二十份快照时提前清理', () async {
    final now = DateTime(2026, 11, 17, 12);
    DataSync.debugNow = () => now;
    final sync = DataSync();
    expect((await sync.uploadData()).success, isTrue);
    final day = now.millisecondsSinceEpoch ~/ 86400000;
    rpc.files.addAll([
      for (var version = 2; version <= 19; version++)
        '/sync/$day-$version.venera',
    ]);
    expect((await sync.uploadData()).success, isTrue);
    expect(rpc.snapshotPaths, hasLength(1));
    expect(rpc.deleted, hasLength(19));
  });

  test('cloud download selects version ten after version nine', () async {
    rpc.files.addAll(['/sync/100-9.venera', '/sync/100-10.venera']);

    await DataSync().downloadData();

    expect(rpc.downloaded, ['/sync/100-10.venera']);
  });

  for (final failWrite in [false, true]) {
    test(
      'automatic sync waits for a local projection write (failure: $failWrite)',
      () async {
        var now = DateTime(2026, 11, 17, 12);
        DataSync.debugNow = () => now;
        appdata.implicitData['webdavSyncMode'] = DataSyncMode.scheduled.name;
        appdata.implicitData['webdavSyncLastAttempt'] =
            now.millisecondsSinceEpoch;
        appdata.settings['cacheSize'] = 111;
        await appdata.saveData(false);
        final sync = DataSync();

        var downloads = 0;
        DataSync.debugDownloadOverride = () async {
          downloads++;
          appdata.settings['cacheSize'] = 222;
          return const Res(true);
        };
        Object? exportedCacheSize;
        DataSync.debugSnapshotProducer = () async {
          final projection = File('${directory.path}/syncdata.json');
          exportedCacheSize = jsonDecode(
            await projection.readAsString(),
          )['settings']['cacheSize'];
          return File('${directory.path}/snapshot').writeAsString('snapshot');
        };
        final uploadFinished = Completer<void>();
        sync.addListener(() {
          if (!sync.isSyncing &&
              rpc.uploaded.isNotEmpty &&
              !uploadFinished.isCompleted) {
            uploadFinished.complete();
          }
        });

        appdata.settings['cacheSize'] = 321;
        final gate = _ProjectionWriteGate(fail: failWrite);
        final saved = gate.save();
        final saveFinished = failWrite
            ? expectLater(saved, throwsA(isA<FileSystemException>()))
            : saved;
        try {
          await gate.started.future;
          expect(sync.hasPendingChanges, isFalse);

          now = now.add(const Duration(minutes: 30));
          sync.checkForAutomaticSync();
          await pumpEventQueue();
          expect(downloads, 0);
          expect(rpc.listed, isEmpty);
        } finally {
          gate.release.complete();
          await saveFinished;
        }

        await uploadFinished.future.timeout(const Duration(seconds: 5));
        expect(downloads, 0);
        expect(rpc.uploaded, hasLength(1));
        expect(exportedCacheSize, 321);
        expect(appdata.settings['cacheSize'], 321);
        expect(sync.hasPendingChanges, isFalse);
      },
    );
  }

  for (final (failWrite, finishBeforeStartup) in [
    (false, false),
    (true, false),
    (false, true),
    (true, true),
  ]) {
    test(
      'startup sync uploads a local edit saved before registration '
      '(failure: $failWrite, finished before startup: $finishBeforeStartup)',
      () async {
        appdata.implicitData['webdavSyncMode'] = DataSyncMode.scheduled.name;
        appdata.settings['cacheSize'] = 111;
        await appdata.saveData(false);

        var downloads = 0;
        DataSync.debugDownloadOverride = () async {
          downloads++;
          appdata.settings['cacheSize'] = 222;
          return const Res(true);
        };
        final snapshot = File('${directory.path}/snapshot');
        DataSync.debugSnapshotProducer = () =>
            File('${directory.path}/syncdata.json').copy(snapshot.path);
        Object? uploadedCacheSize;
        rpc.onSnapshotUpload = (_) {
          uploadedCacheSize = jsonDecode(
            snapshot.readAsStringSync(),
          )['settings']['cacheSize'];
        };

        final transferFinished = Completer<void>();
        DataSync startSync() {
          final sync = DataSync();
          sync.addListener(() {
            if (!sync.isSyncing && !transferFinished.isCompleted) {
              transferFinished.complete();
            }
          });
          return sync;
        }

        appdata.settings['cacheSize'] = 321;
        final gate = _ProjectionWriteGate(fail: failWrite);
        final saved = gate.save();
        final saveFinished = failWrite
            ? expectLater(saved, throwsA(isA<FileSystemException>()))
            : saved;
        await gate.started.future;
        DataSync? sync;
        try {
          if (!finishBeforeStartup) {
            sync = startSync();
            await pumpEventQueue();
            expect(downloads, 0);
            expect(rpc.listed, isEmpty);
          }
        } finally {
          gate.release.complete();
          await saveFinished;
        }

        final activeSync = sync ?? startSync();
        await transferFinished.future.timeout(const Duration(seconds: 5));
        expect(downloads, 0);
        expect(rpc.uploaded, hasLength(1));
        expect(uploadedCacheSize, 321);
        expect(appdata.settings['cacheSize'], 321);
        expect(activeSync.hasPendingChanges, isFalse);
      },
    );
  }

  test(
    'waiting for the startup download includes its queued-save check',
    () async {
      appdata.implicitData['webdavSyncMode'] = DataSyncMode.scheduled.name;
      await appdata.saveData(false);
      final downloadStarted = Completer<void>();
      final download = Completer<Res<bool>>();
      DataSync.debugDownloadOverride = () {
        downloadStarted.complete();
        return download.future;
      };

      final gate = _ProjectionWriteGate();
      final saved = gate.save();
      await gate.started.future;
      appdata.settings['cacheSize'] = 321;
      final quietSave = appdata.saveData(false);
      final sync = DataSync();
      var waitingFinished = false;
      final waiting = sync.waitForDownload().then(
        (_) => waitingFinished = true,
      );
      try {
        await pumpEventQueue();
        expect(downloadStarted.isCompleted, isFalse);
        expect(waitingFinished, isFalse);
      } finally {
        gate.release.complete();
        await saved;
        await quietSave;
      }

      await downloadStarted.future.timeout(const Duration(seconds: 5));
      expect(waitingFinished, isFalse);
      download.complete(const Res(true));
      await waiting;
      expect(rpc.uploaded, isEmpty);
    },
  );

  test(
    'a configuration change supersedes an automatic check waiting for a save',
    () async {
      var now = DateTime(2026, 11, 17, 12);
      DataSync.debugNow = () => now;
      appdata.implicitData['webdavSyncMode'] = DataSyncMode.scheduled.name;
      appdata.implicitData['webdavSyncLastAttempt'] =
          now.millisecondsSinceEpoch;
      await appdata.saveData(false);
      final sync = DataSync();
      var downloads = 0;
      DataSync.debugDownloadOverride = () async {
        downloads++;
        return const Res(true);
      };

      appdata.settings['cacheSize'] = 321;
      final gate = _ProjectionWriteGate();
      final saved = gate.save();
      await gate.started.future;
      now = now.add(const Duration(minutes: 30));
      sync.checkForAutomaticSync();
      final replacing = sync.configure(
        config: const [],
        remoteLocation: const RemoteLocation(
          accountId: 'sync-cloud',
          directory: '/new-target/',
        ),
        excludedFields: '',
        syncMode: DataSyncMode.manual,
        minutes: 30,
        initialUpload: false,
      );
      gate.release.complete();
      await saved;
      expect(
        (await replacing.timeout(const Duration(seconds: 5))).success,
        isTrue,
      );
      expect(downloads, 0);
      expect(rpc.uploaded, isEmpty);
      expect(DataSync.mode, DataSyncMode.manual);
    },
  );

  test(
    'switching targets invalidates an active preparation and pending work',
    () async {
      final producer = Completer<File>();
      DataSync.debugSnapshotProducer = () => producer.future;
      final sync = DataSync();
      final active = sync.uploadData();
      final pending = sync.downloadData();
      await Future<void>.delayed(Duration.zero);

      final configure = sync.configure(
        config: const [],
        remoteLocation: const RemoteLocation(
          accountId: 'sync-cloud',
          directory: '/new-target/',
        ),
        excludedFields: '',
        syncMode: DataSyncMode.manual,
        minutes: 30,
        initialUpload: false,
      );
      producer.complete(
        File('${directory.path}${Platform.pathSeparator}prepared')
          ..writeAsStringSync('snapshot'),
      );

      expect((await configure).success, isTrue);
      expect((await active).success, isTrue);
      expect((await pending).success, isTrue);
      expect(rpc.uploaded, isEmpty);
      expect(rpc.downloaded, isEmpty);
    },
  );

  test('switching targets cancels an active cloud transfer', () async {
    rpc.blockTransfer = true;
    final active = DataSync().uploadData();
    await rpc.transferStarted.future;

    final result = await DataSync().configure(
      config: const [],
      remoteLocation: const RemoteLocation(
        accountId: 'sync-cloud',
        directory: '/new-target/',
      ),
      excludedFields: '',
      syncMode: DataSyncMode.manual,
      minutes: 30,
      initialUpload: false,
    );

    expect(result.success, isTrue);
    expect(rpc.cancelled, isNotEmpty);
    expect((await active).error, isTrue);
  });

  for (final filename in ['syncdata.json', 'appdata.json']) {
    test(
      'failed final $filename write preserves both primary and recovery copy',
      () async {
        appdata.settings['disableSyncFields'] = 'blockedWords';
        appdata.settings['cacheSize'] = 111;
        final committedLocation = appdata.settings['syncRemoteLocation'];
        await appdata.saveData(false);
        appdata.settings['cacheSize'] = 222;
        await appdata.saveData(false);

        final primary = File('${directory.path}/appdata.json');
        final backup = File('${primary.path}.bak');
        final syncData = File('${directory.path}/syncdata.json');
        final primaryBefore = await primary.readAsBytes();
        final backupBefore = await backup.readAsBytes();
        final syncBefore = await syncData.readAsBytes();
        expect(primaryBefore, isNot(equals(backupBefore)));

        // Redirect just this temporary file's first write to a directory.
        final blocked = await Directory(
          '${directory.path}/blocked-write',
        ).create();
        final realIo = Zone.current;
        var transferred = false;
        var injectedFailure = false;
        DataSync.debugDownloadOverride = () async {
          transferred = true;
          return const Res(true);
        };
        final result = await IOOverrides.runZoned(
          () => DataSync().configure(
            config: const [],
            remoteLocation: const RemoteLocation(
              accountId: 'sync-cloud',
              directory: '/uncommitted-target/',
            ),
            excludedFields: 'cacheSize',
            syncMode: DataSyncMode.scheduled,
            minutes: 30,
            initialUpload: false,
          ),
          createFile: (path) {
            if (transferred &&
                !injectedFailure &&
                path.endsWith('$filename.tmp')) {
              injectedFailure = true;
              return realIo.run(() => File(blocked.path));
            }
            return realIo.run(() => File(path));
          },
        );

        expect(injectedFailure, isTrue);
        expect(result.errorMessage, contains('blocked-write'));
        expect(appdata.settings['syncRemoteLocation'], committedLocation);
        expect(appdata.settings['disableSyncFields'], 'blockedWords');
        expect(DataSync.mode, DataSyncMode.manual);
        expect(await primary.readAsBytes(), orderedEquals(primaryBefore));
        expect(await backup.readAsBytes(), orderedEquals(backupBefore));
        expect(await syncData.readAsBytes(), orderedEquals(syncBefore));

        await primary.delete();
        await appdata.loadDataForTesting(directory.path);
        expect(appdata.settings['syncRemoteLocation'], committedLocation);
        expect(appdata.settings['disableSyncFields'], 'blockedWords');
        expect(appdata.settings['cacheSize'], 111);
        expect(await primary.readAsBytes(), orderedEquals(backupBefore));
      },
    );
  }

  for (final hasBackup in [true, false]) {
    test(
      'a failed primary rename preserves the original backup (exists: $hasBackup)',
      () async {
        appdata.settings['disableSyncFields'] = 'aggregateSources';
        if (hasBackup) {
          appdata.settings['cacheSize'] = 111;
          await appdata.saveData(false);
        }
        appdata.settings['cacheSize'] = 222;
        await appdata.saveData(false);

        final primary = File('${directory.path}/appdata.json');
        final backup = File('${primary.path}.bak');
        final syncData = File('${directory.path}/syncdata.json');
        final primaryBefore = await primary.readAsBytes();
        final backupBefore = hasBackup ? await backup.readAsBytes() : null;
        final syncBefore = await syncData.readAsBytes();
        final originalLocation = appdata.settings['syncRemoteLocation'];
        if (backupBefore != null) {
          expect(primaryBefore, isNot(equals(backupBefore)));
        }

        final result = await _configureWithFailedPrimaryRename((staged) {
          final stagedSettings =
              jsonDecode(staged.readAsStringSync())['settings'] as Map;
          expect(stagedSettings['cacheSize'], 222);
          expect(stagedSettings['disableSyncFields'], 'cacheSize');
        });

        expect(result.errorMessage, contains('Injected final primary rename'));
        expect(await primary.readAsBytes(), orderedEquals(primaryBefore));
        expect(await syncData.readAsBytes(), orderedEquals(syncBefore));
        expect(File('${backup.path}.tmp').existsSync(), isFalse);
        expect(await backup.exists(), hasBackup);
        if (backupBefore != null) {
          expect(await backup.readAsBytes(), orderedEquals(backupBefore));
          await primary.delete();
          await appdata.loadDataForTesting(directory.path);
          expect(appdata.settings['cacheSize'], 111);
          expect(appdata.settings['syncRemoteLocation'], originalLocation);
          expect(appdata.settings['disableSyncFields'], 'aggregateSources');
          expect(await primary.readAsBytes(), orderedEquals(backupBefore));
        }
      },
    );
  }

  test(
    'a save queued behind a failed commit uses the committed projection and baseline',
    () async {
      appdata.settings['aggregateSearchMode'] = 'subset';
      appdata.settings['aggregateSources'] = ['private-source'];
      appdata.settings['disableSyncFields'] = 'aggregateSources';
      appdata.settings['cacheSize'] = 111;
      await appdata.saveData(false);
      appdata.settings['cacheSize'] = 222;
      await appdata.saveData(false);

      final primary = File('${directory.path}/appdata.json');
      final backup = File('${primary.path}.bak');
      final syncData = File('${directory.path}/syncdata.json');
      final primaryBefore = await primary.readAsBytes();
      final backupBefore = await backup.readAsBytes();
      final originalLocation = appdata.settings['syncRemoteLocation'];
      List<int>? backupAtRename;
      Future<void>? queuedSave;
      final result = await _configureWithFailedPrimaryRename((_) {
        final draftProjection =
            jsonDecode(syncData.readAsStringSync())['settings'] as Map;
        expect(draftProjection['aggregateSources'], ['private-source']);
        expect(draftProjection.containsKey('cacheSize'), isFalse);
        backupAtRename = backup.readAsBytesSync();
        appdata.settings['cacheSize'] = 321;
        queuedSave = appdata.saveData(false);
      });

      expect(result.errorMessage, contains('Injected final primary rename'));
      expect(queuedSave, isNotNull);
      await queuedSave;
      final saved = jsonDecode(await primary.readAsString())['settings'] as Map;
      expect(saved['cacheSize'], 321);
      expect(saved['syncRemoteLocation'], originalLocation);
      expect(saved['disableSyncFields'], 'aggregateSources');
      expect(saved['aggregateSources'], ['private-source']);
      expect(await backup.readAsBytes(), orderedEquals(primaryBefore));
      final projection =
          jsonDecode(await syncData.readAsString())['settings'] as Map;
      expect(projection['cacheSize'], 321);
      expect(projection.containsKey('aggregateSources'), isFalse);
      expect(backupAtRename, orderedEquals(backupBefore));

      final changedDomains = <Set<String>>[];
      appdata.registerSyncDataRequestHandler(({domains}) {
        changedDomains.add(domains!);
      });
      await appdata.saveData();
      appdata.settings['aggregateSources'] = ['still-private'];
      await appdata.saveData();
      expect(changedDomains, isEmpty);
      appdata.settings['cacheSize'] = 432;
      await appdata.saveData();
      expect(changedDomains, [
        <String>{'setting'},
      ]);
    },
  );

  test(
    'a save queued during final commit keeps the accepted target and local edit',
    () async {
      const acceptedLocation = RemoteLocation(
        accountId: 'sync-cloud',
        directory: '/accepted-target/',
      );
      appdata.settings['blockedWords'] = ['uses-accepted-exclusions'];
      await appdata.saveData(false);
      DataSync.debugDownloadOverride = () async => const Res(true);
      final realIo = Zone.current;
      Future<void>? queuedSave;
      final result = await IOOverrides.runZoned(
        () => DataSync().configure(
          config: const [],
          remoteLocation: acceptedLocation,
          excludedFields: 'blockedWords',
          syncMode: DataSyncMode.scheduled,
          minutes: 30,
          initialUpload: false,
        ),
        createFile: (path) {
          if (queuedSave == null && path.endsWith('syncdata.json.tmp')) {
            appdata.settings['cacheSize'] = 321;
            queuedSave = appdata.saveData(false);
          }
          return realIo.run(() => File(path));
        },
      );
      expect(result.success, isTrue);
      expect(queuedSave, isNotNull);
      await queuedSave;
      final primary = File('${directory.path}/appdata.json');
      final saved = jsonDecode(await primary.readAsString())['settings'];
      expect(saved['cacheSize'], 321);
      expect(saved['syncRemoteLocation'], acceptedLocation.toJson());
      expect(saved['disableSyncFields'], 'blockedWords');
      final syncData = File('${directory.path}/syncdata.json');
      final projection =
          jsonDecode(await syncData.readAsString())['settings'] as Map;
      expect(projection['cacheSize'], 321);
      expect(projection.containsKey('blockedWords'), isFalse);
    },
  );

  test(
    'disposal while producing an initial upload cancels the configuration',
    () async {
      final committedLocation = appdata.settings['syncRemoteLocation'];
      final producerStarted = Completer<void>();
      final producerResult = Completer<File>();
      DataSync.debugSnapshotProducer = () {
        producerStarted.complete();
        return producerResult.future;
      };
      final sync = DataSync();
      final pending = sync.configure(
        config: const [],
        remoteLocation: const RemoteLocation(
          accountId: 'sync-cloud',
          directory: '/cancelled-target/',
        ),
        excludedFields: 'cacheSize',
        syncMode: DataSyncMode.scheduled,
        minutes: 30,
        initialUpload: true,
      );

      await producerStarted.future;
      sync.dispose();
      DataSync.instance = null;
      producerResult.complete(
        File('${directory.path}/prepared-snapshot')
          ..writeAsStringSync('snapshot'),
      );
      final result = await pending;
      expect(result.errorMessage, contains('cancelled'));
      expect(rpc.files, isEmpty);
      expect(rpc.uploaded, isEmpty);
      expect(DataSync.mode, DataSyncMode.manual);
      expect(appdata.settings['syncRemoteLocation'], committedLocation);
      expect(appdata.settings.containsKey('disableSyncFields'), isFalse);
      final primary = File('${directory.path}/appdata.json');
      final saved = jsonDecode(await primary.readAsString())['settings'];
      expect(saved['syncRemoteLocation'], committedLocation);
      expect(saved.containsKey('disableSyncFields'), isFalse);

      const nextLocation = RemoteLocation(
        accountId: 'sync-cloud',
        directory: '/after-cancellation/',
      );
      appdata.settings['syncRemoteLocation'] = nextLocation.toJson();
      appdata.settings['disableSyncFields'] = 'blockedWords';
      await appdata.saveData(false);
      final nextSaved = jsonDecode(await primary.readAsString())['settings'];
      expect(nextSaved['syncRemoteLocation'], nextLocation.toJson());
      expect(nextSaved['disableSyncFields'], 'blockedWords');
    },
  );

  for (final webDav in [false, true]) {
    group(
      webDav ? 'WebDAV snapshots' : 'cloud snapshots',
      () {
        late DataSync sync;
        Future<Res<bool>> configureInitialRestore() => sync.configure(
          config: webDav ? ['https://example.com/dav', '', ''] : const [],
          remoteLocation: webDav
              ? null
              : const RemoteLocation(
                  accountId: 'sync-cloud',
                  directory: '/sync/',
                ),
          excludedFields: 'cacheSize',
          syncMode: DataSyncMode.scheduled,
          minutes: 30,
          initialUpload: false,
        );

        setUp(() async {
          await HistoryManager().init();
          await LocalFavoritesManager().init();
          DataSync.debugClientFactory = (endpoint) {
            final client = endpoint.createClient();
            client.c.httpClientAdapter = _SyncDavAdapter(rpc);
            addTearDown(() => client.c.close(force: true));
            return client;
          };
          if (webDav) {
            appdata.settings.remove('syncRemoteLocation');
            appdata.settings['webdav'] = ['https://example.com/dav', '', ''];
          }
          configureAppDataArchiveExtractorForTesting((
            archive,
            destination,
          ) async {
            final settings = jsonDecode(await archive.readAsString());
            await File(
              '${destination.path}/appdata.json',
            ).writeAsString(jsonEncode({'settings': settings}));
          });
          sync = DataSync();
          configureHistoryDataChangedHandler(sync.onDataChanged);
        });

        tearDown(() async {
          DataSync.resetForTesting();
          configureHistoryDataChangedHandler(null);
          configureAppDataArchiveExtractorForTesting(null);
          await HistoryManager().waitForAsyncWrites();
          HistoryManager().close();
          LocalFavoritesManager().close();
          HistoryManager.cache = null;
          LocalFavoritesManager.cache = null;
        });

        test(
          'aggregate settings restore null, empty and selected sources',
          () async {
            rpc.files.add('/sync/1-7.venera');
            for (final sources in <List<String>?>[
              null,
              [],
              ['alpha', 'remote'],
            ]) {
              rpc.downloadContent = jsonEncode({
                'dataVersion': 7,
                'aggregateSearchMode': 'subset',
                'aggregateSources': sources,
              });
              expect((await sync.downloadData()).success, isTrue);
              await appdata.loadDataForTesting(directory.path);
              expect(appdata.settings['aggregateSearchMode'], 'subset');
              expect(appdata.settings['aggregateSources'], sources);
            }
          },
        );

        test(
          'invalid aggregate settings leave the primary and backup intact',
          () async {
            appdata.settings['aggregateSearchMode'] = 'all';
            appdata.settings['aggregateSources'] = null;
            await appdata.saveData(false);
            appdata.settings['aggregateSources'] = ['keep'];
            await appdata.saveData(false);
            final primary = File('${directory.path}/appdata.json');
            final backup = File('${primary.path}.bak');
            final primaryBefore = await primary.readAsString();
            final backupBefore = await backup.readAsString();
            rpc.files.add('/sync/1-7.venera');
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'aggregateSearchMode': 'subset',
              'aggregateSources': 'alpha',
            });
            final result = await sync.downloadData();
            expect(result.error, isTrue);
            expect(result.errorMessage, contains('aggregateSources'));
            expect(await primary.readAsString(), primaryBefore);
            expect(await backup.readAsString(), backupBefore);
            expect(appdata.settings['aggregateSearchMode'], 'all');
            expect(appdata.settings['aggregateSources'], ['keep']);
          },
        );

        test(
          'first-time restore rejects invalid settings without rotating the backup',
          () async {
            appdata.settings.remove('webdav');
            appdata.settings.remove('syncRemoteLocation');
            appdata.settings.remove('disableSyncFields');
            appdata.settings['aggregateSearchMode'] = 'all';
            appdata.settings['aggregateSources'] = null;
            await appdata.saveData(false);
            appdata.settings['aggregateSources'] = ['keep'];
            await appdata.saveData(false);
            final primary = File('${directory.path}/appdata.json');
            final backup = File('${primary.path}.bak');
            final primaryBefore = await primary.readAsBytes();
            final backupBefore = await backup.readAsBytes();
            expect(primaryBefore, isNot(equals(backupBefore)));

            rpc.files.add('/sync/1-7.venera');
            for (final (mode, sources, error) in [
              ('subset', 'alpha', 'aggregateSources'),
              ('invalid', <String>[], 'Invalid aggregate search mode'),
            ]) {
              rpc.downloadContent = jsonEncode({
                'dataVersion': 7,
                'aggregateSearchMode': mode,
                'aggregateSources': sources,
              });
              final result = await configureInitialRestore();
              expect(result.error, isTrue);
              expect(result.errorMessage, contains(error));
              expect(await primary.readAsBytes(), orderedEquals(primaryBefore));
              expect(await backup.readAsBytes(), orderedEquals(backupBefore));
              expect(sync.hasConfiguration, isFalse);
              expect(DataSync.mode, DataSyncMode.manual);
              expect(appdata.settings.containsKey('webdav'), isFalse);
              expect(
                appdata.settings.containsKey('syncRemoteLocation'),
                isFalse,
              );
              expect(
                appdata.settings.containsKey('disableSyncFields'),
                isFalse,
              );
              expect(appdata.settings['aggregateSearchMode'], 'all');
              expect(appdata.settings['aggregateSources'], ['keep']);
            }
            expect(rpc.downloaded, ['/sync/1-7.venera', '/sync/1-7.venera']);
          },
        );

        test(
          'accepted restore commits the draft after the initial transfer',
          () async {
            rpc.files.add('/sync/1-7.venera');
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'aggregateSearchMode': 'subset',
              'aggregateSources': ['accepted'],
            });
            expect((await configureInitialRestore()).success, isTrue);
            final primary = File('${directory.path}/appdata.json');
            final saved = jsonDecode(await primary.readAsString())['settings'];
            expect(saved['disableSyncFields'], 'cacheSize');
            expect(saved['aggregateSources'], ['accepted']);
          },
        );

        test(
          'concurrent saves and backup recovery keep the committed sync target',
          () async {
            appdata.settings['disableSyncFields'] = 'blockedWords';
            if (!webDav) appdata.settings.remove('webdav');
            const configurationKeys = [
              'webdav',
              'syncRemoteLocation',
              'disableSyncFields',
            ];
            Map<String, dynamic> configurationIn(
              Map<String, dynamic> settings,
            ) => {
              for (final key in configurationKeys)
                if (settings.containsKey(key)) key: settings[key],
            };
            final committed = configurationIn(appdata.toJson()['settings']);
            await appdata.saveData(false);

            // Switch backend as well as exclusions. One target key will be
            // temporarily present and the other absent.
            final draftWebDav = webDav
                ? const <String>[]
                : ['https://draft.example.com/dav', '', ''];
            final draftLocation = webDav
                ? const RemoteLocation(
                    accountId: 'sync-cloud',
                    directory: '/candidate-sync/',
                  )
                : null;
            rpc.files.add(
              webDav ? '/candidate-sync/1-7.venera' : '/sync/1-7.venera',
            );

            final primary = File('${directory.path}/appdata.json');
            final backup = File('${primary.path}.bak');
            Future<void> expectCommittedSnapshot(File file) async {
              final saved = jsonDecode(await file.readAsString())['settings'];
              expect(configurationIn(saved), committed);
              expect(saved['cacheSize'], 321);
            }

            configureAppDataArchiveExtractorForTesting((_, destination) async {
              expect(appdata.settings['webdav'], draftWebDav);
              expect(
                appdata.settings['syncRemoteLocation'],
                draftLocation?.toJson(),
              );
              expect(appdata.settings['disableSyncFields'], 'cacheSize');
              appdata.settings['cacheSize'] = 321;
              await appdata.saveData(false);
              await expectCommittedSnapshot(primary);
              await File('${destination.path}/appdata.json').writeAsString(
                jsonEncode({
                  'settings': {
                    'aggregateSearchMode': 'subset',
                    'aggregateSources': 'alpha',
                  },
                }),
              );
            });

            final result = await sync.configure(
              config: draftWebDav,
              remoteLocation: draftLocation,
              excludedFields: 'cacheSize',
              syncMode: DataSyncMode.scheduled,
              minutes: 30,
              initialUpload: false,
            );
            expect(result.error, isTrue);
            expect(result.errorMessage, contains('aggregateSources'));
            await expectCommittedSnapshot(primary);
            await expectCommittedSnapshot(backup);

            await primary.delete();
            await appdata.loadDataForTesting(directory.path);
            expect(configurationIn(appdata.toJson()['settings']), committed);
            expect(appdata.settings['cacheSize'], 321);
            await expectCommittedSnapshot(primary);
          },
        );

        test('完整快照上传和重复检查均不访问独立追更目录', () async {
          rpc.files.add('/sync/comic_updates/old-device.json');
          expect((await sync.uploadData()).success, isTrue);
          expect((await sync.downloadData(force: false)).success, isTrue);
          expect(rpc.listed, ['/sync/', '/sync/']);
          expect(
            rpc.requestedPaths.any((path) => path.contains('comic_updates')),
            isFalse,
          );
          expect(rpc.files, contains('/sync/comic_updates/old-device.json'));
          expect(rpc.downloaded, isEmpty);
        });

        test(
          'upload advances past the remote maximum despite a later local date',
          () async {
            rpc.files.addAll(['/sync/999999-2.venera', '/sync/1-20.venera']);

            expect((await sync.uploadData()).success, isTrue);

            expect(
              rpc.uploaded.single,
              matches(RegExp(r'/\d+-21-\d{20}-[0-9a-f]{32}\.venera$')),
            );
            expect(appdata.settings['dataVersion'], 21);
          },
        );

        test(
          'upload keeps concurrent equal and higher counters beyond ten backups',
          () async {
            rpc.onSnapshotUpload = (path) {
              final prefix = path.substring(0, path.lastIndexOf('-'));
              rpc.files.addAll([
                for (var peer = 0; peer < 11; peer++)
                  '$prefix-${peer.toString().padLeft(32, '0')}.venera',
                '/sync/1-2-peer.venera',
              ]);
            };

            expect((await sync.uploadData()).success, isTrue);

            expect(rpc.snapshotPaths, hasLength(13));
            expect(rpc.deleted, isEmpty);
          },
        );

        test(
          'failed upload restores the durable local counter and keeps pending edits',
          () async {
            appdata.settings['dataVersion'] = 5;
            rpc.files.add('/sync/1-20.venera');
            rpc.failUpload = true;
            sync.onDataChanged();

            expect((await sync.uploadData()).error, isTrue);

            expect(appdata.settings['dataVersion'], 5);
            final saved = jsonDecode(
              await File('${directory.path}/appdata.json').readAsString(),
            );
            expect(saved['settings']['dataVersion'], 5);
            expect(sync.hasPendingChanges, isTrue);
            expect(appdata.implicitData['webdavLastBackup'], isNull);
            expect(rpc.deleted, isEmpty);
          },
        );

        test(
          'failed cleanup retains a successful upload and its counter',
          () async {
            final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
            rpc.files.add('/sync/$day-1.venera');
            rpc.failDelete = true;

            expect((await sync.uploadData()).success, isTrue);

            expect(appdata.settings['dataVersion'], 2);
            expect(rpc.snapshotPaths, contains(rpc.uploaded.single));
          },
        );

        test('failed snapshot export restores the durable version', () async {
          appdata.settings['dataVersion'] = 5;
          rpc.files.add('/sync/1-20.venera');
          DataSync.debugSnapshotProducer = () async =>
              throw StateError('export failed');

          expect((await sync.uploadData()).error, isTrue);

          expect(appdata.settings['dataVersion'], 5);
          final saved = jsonDecode(
            await File('${directory.path}/appdata.json').readAsString(),
          );
          expect(saved['settings']['dataVersion'], 5);
          expect(rpc.uploaded, isEmpty);
        });

        test(
          'changes during snapshot preparation remain pending after upload',
          () async {
            final preparing = Completer<void>();
            final prepared = Completer<File>();
            DataSync.debugSnapshotProducer = () {
              preparing.complete();
              return prepared.future;
            };
            final upload = sync.uploadData();
            await preparing.future;
            sync.onDataChanged();
            prepared.complete(
              File('${directory.path}/prepared')..writeAsStringSync('snapshot'),
            );

            expect((await upload).success, isTrue);
            expect(sync.hasPendingChanges, isTrue);
          },
        );

        test(
          'automatic download imports an unknown equal counter without uploading',
          () async {
            appdata.settings['dataVersion'] = 7;
            appdata.settings['cacheSize'] = 2048;
            appdata.implicitData['webdavSyncMode'] = 'realtime';
            rpc.files.addAll(['/sync/999-6.venera', '/sync/1-7.venera']);
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 512,
            });

            expect((await sync.downloadData(force: false)).success, isTrue);

            expect(rpc.downloaded, ['/sync/1-7.venera']);
            expect(appdata.settings['cacheSize'], 512);
            expect(rpc.uploaded, isEmpty);
            expect(sync.hasPendingChanges, isFalse);
          },
        );

        test(
          'automatic download skips a known identity and imports changed legacy metadata',
          () async {
            rpc.files.add('/sync/1-7.venera');
            rpc.eTag = 'first';
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 512,
            });
            expect((await sync.downloadData(force: false)).success, isTrue);
            expect((await sync.downloadData(force: false)).success, isTrue);
            expect(rpc.downloaded, hasLength(1));

            rpc.eTag = 'second';
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 1024,
            });
            expect((await sync.downloadData(force: false)).success, isTrue);

            expect(rpc.downloaded, hasLength(2));
            expect(appdata.settings['cacheSize'], 1024);
          },
        );

        test(
          'automatic checks re-read legacy backups without trustworthy metadata',
          () async {
            rpc.files.add('/sync/1-7.venera');
            rpc.eTag = null;
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 512,
            });
            expect((await sync.downloadData(force: false)).success, isTrue);
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 1024,
            });

            expect((await sync.downloadData(force: false)).success, isTrue);

            expect(rpc.downloaded, hasLength(2));
            expect(appdata.settings['cacheSize'], 1024);
          },
        );

        test(
          'unique names skip known uploads and recognize a peer with the same counter',
          () async {
            expect((await sync.uploadData()).success, isTrue);
            expect((await sync.downloadData(force: false)).success, isTrue);
            expect(rpc.downloaded, isEmpty);
            const peer =
                '/sync/999999-1-99999999999999999999-ffffffffffffffffffffffffffffffff.venera';
            rpc.files.add(peer);
            rpc.downloadContent = jsonEncode({
              'dataVersion': 1,
              'cacheSize': 512,
            });

            expect((await sync.downloadData(force: false)).success, isTrue);
            expect((await sync.downloadData(force: false)).success, isTrue);

            expect(rpc.downloaded, [peer]);
            expect(appdata.settings['cacheSize'], 512);
          },
        );

        test(
          'explicit download restores an older snapshot and reapplies a known one',
          () async {
            appdata.settings['dataVersion'] = 20;
            rpc.files.add('/sync/1-7.venera');
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 512,
            });
            expect((await sync.downloadData(force: false)).success, isTrue);
            expect(rpc.downloaded, isEmpty);

            expect((await sync.downloadData()).success, isTrue);
            appdata.settings['cacheSize'] = 2048;
            expect((await sync.downloadData()).success, isTrue);

            expect(rpc.downloaded, hasLength(2));
            expect(appdata.settings['dataVersion'], 7);
            expect(appdata.settings['cacheSize'], 512);
          },
        );

        test(
          'failed import keeps the prior identity and can retry the same backup',
          () async {
            rpc.files.add('/sync/1-7.venera');
            rpc.downloadContent = 'invalid archive';
            expect((await sync.downloadData(force: false)).error, isTrue);
            expect(appdata.implicitData['webdavLastBackup'], isNull);
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 512,
            });

            expect((await sync.downloadData(force: false)).success, isTrue);

            expect(rpc.downloaded, hasLength(2));
            expect(appdata.settings['cacheSize'], 512);
          },
        );
      },
      skip: !isSqliteAvailable() ? 'SQLite not available' : false,
    );
  }
}

Future<Res<bool>> _configureWithFailedPrimaryRename(
  void Function(File staged) onRename,
) {
  final io = Zone.current;
  var injected = false;
  DataSync.debugDownloadOverride = () async => const Res(true);
  return IOOverrides.runZoned(
    () => DataSync().configure(
      config: const [],
      remoteLocation: const RemoteLocation(
        accountId: 'sync-cloud',
        directory: '/uncommitted-target/',
      ),
      excludedFields: 'cacheSize',
      syncMode: DataSyncMode.scheduled,
      minutes: 30,
      initialUpload: false,
    ),
    createFile: (path) {
      final file = io.run(() => File(path));
      if (injected || !path.endsWith('appdata.json.tmp')) return file;
      return _FailingRenameFile(file, () {
        injected = true;
        onRename(file);
      });
    },
  );
}

class _FailingRenameFile extends Fake implements File {
  _FailingRenameFile(this.delegate, this.beforeFailure);

  final File delegate;
  final void Function() beforeFailure;

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => delegate.writeAsString(
    contents,
    mode: mode,
    encoding: encoding,
    flush: flush,
  );

  @override
  File renameSync(String newPath) {
    beforeFailure();
    throw FileSystemException('Injected final primary rename', newPath);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      delegate.delete(recursive: recursive);
}

class _ProjectionWriteGate {
  _ProjectionWriteGate({this.fail = false});

  final bool fail;
  final started = Completer<void>();
  final release = Completer<void>();

  Future<void> save() {
    final io = Zone.current;
    var intercepted = false;
    return IOOverrides.runZoned(
      () => appdata.saveData(),
      createFile: (path) {
        final file = io.run(() => File(path));
        if (intercepted || !path.endsWith('syncdata.json.tmp')) return file;
        intercepted = true;
        return _GatedProjectionFile(file, this);
      },
    );
  }
}

class _GatedProjectionFile extends Fake implements File {
  _GatedProjectionFile(this.delegate, this.gate);

  final File delegate;
  final _ProjectionWriteGate gate;

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    gate.started.complete();
    await gate.release.future;
    if (gate.fail) {
      throw FileSystemException(
        'Injected local projection write failure',
        delegate.path,
      );
    }
    return delegate.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  Future<File> rename(String newPath) => delegate.rename(newPath);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      delegate.delete(recursive: recursive);
}

class _SyncRpc implements OpenListRpcClient {
  bool protocol = false;
  int revision = 1;
  final mounts = <String, StorageAccount>{};
  final deferred = <bool>[];
  final savedVersions = <String?>[];
  String? baiduError;
  Map<String, dynamic> row(StorageAccount item) => {
    'id': item.id,
    'driver': item.driver,
    'addition': item.authorization,
    'auth_revision': revision,
    'persisted': true,
    'auth_state': item.authorizationIsKnownInvalid ? 'invalid' : 'ready',
    'refresh_error_code': item.authorizationIsKnownInvalid
        ? 'invalid_grant'
        : '',
    'auth_unconfirmed': item.authUnconfirmed,
    'status': 'work',
    'disabled': false,
  };
  final listed = <String>[];
  final requestedPaths = <String>[];
  final files = <String>{};
  final contents = <String, String>{};
  final deleted = <String>[];
  final uploaded = <String>[];
  final downloaded = <String>[];
  final cancelled = <String>[];
  final transferStarted = Completer<void>();
  final _transferGates = <String, Completer<void>>{};
  var failUpload = false;
  var failDelete = false;
  var blockTransfer = false;
  String? eTag = 'first';
  String downloadContent = 'not an archive';
  void Function(String path)? onSnapshotUpload;

  Iterable<String> get snapshotPaths => files.where(_isSnapshotPath);

  bool _isSnapshotPath(String path) =>
      path.startsWith('/sync/') &&
      !path.substring('/sync/'.length).contains('/') &&
      path.endsWith('.venera');

  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    if (protocol) {
      if (method == 'initialize') {
        return {
          'data': {'auth_protocol': 1},
        };
      }
      if (method == 'accounts') {
        return {
          'data': {'accounts': mounts.values.map(row).toList()},
        };
      }
      if (method == 'saveAccount') {
        final id = request['id'] as String;
        if (request['expected_auth_revision'] !=
            (mounts.containsKey(id) ? revision : 0)) {
          return {
            'error': {'code': 'auth_conflict'},
          };
        }
        final addition = Map<String, dynamic>.from(request['addition'] as Map);
        savedVersions.add(addition['auth_version'] as String?);
        mounts[id] = StorageAccount(
          id: id,
          name: request['name'] as String,
          driver: request['driver'] as String,
          backend: StorageBackend.openlist,
          authorization: addition,
        );
        revision++;
        return {'data': row(mounts[id]!)};
      }
      if (method == 'list' && request['accountId'] == 'baidu') {
        deferred.add(request['defer_baidu_refresh'] == true);
        if (baiduError != null && revision == 1) {
          return {
            'error': {
              'code': baiduError,
              'message': 'failed',
              'auth_revision': revision,
            },
          };
        }
      }
    }
    if (request['path'] case final String path) requestedPaths.add(path);
    switch (method) {
      case 'list':
        final directory = request['path'] as String;
        listed.add(directory);
        return {
          'data': {
            'entries': [
              for (final path in files.where(
                (path) =>
                    path.startsWith(directory) &&
                    !path.substring(directory.length).contains('/'),
              ))
                {
                  'name': path.substring(path.lastIndexOf('/') + 1),
                  'path': path,
                  'isDirectory': false,
                  if (eTag != null) 'eTag': eTag,
                },
            ],
          },
        };
      case 'upload':
        if (failUpload) {
          return const {
            'error': {'code': 'failed', 'message': 'upload failed'},
          };
        }
        final path = request['path'] as String;
        files.add(path);
        if (_isSnapshotPath(path)) {
          uploaded.add(path);
          onSnapshotUpload?.call(path);
        } else {
          contents[path] = await File(
            request['localPath'] as String,
          ).readAsString();
        }
        if (blockTransfer && !transferStarted.isCompleted) {
          transferStarted.complete();
        }
        return const {'data': {}};
      case 'download':
        final path = request['path'] as String;
        if (_isSnapshotPath(path)) downloaded.add(path);
        await File(
          request['localPath'] as String,
        ).writeAsString(contents[path] ?? downloadContent);
        return const {'data': {}};
      case 'taskStatus':
        final taskId = request['taskId'] as String;
        if (!protocol && blockTransfer) {
          await _transferGates.putIfAbsent(taskId, Completer<void>.new).future;
        }
        return {
          'data': {
            'done': true,
            if (protocol) 'auth_revision': revision,
            if (_transferGates[taskId]?.isCompleted == true)
              'error': {'code': 'cancelled', 'message': 'Transfer cancelled'},
          },
        };
      case 'delete':
        if (failDelete) {
          return const {
            'error': {'code': 'failed', 'message': 'delete failed'},
          };
        }
        final path = request['path'] as String;
        deleted.add(path);
        files.remove(path);
        return const {'data': {}};
      case 'cancel':
        final taskId = request['taskId'] as String;
        cancelled.add(taskId);
        final gate = _transferGates.putIfAbsent(taskId, Completer<void>.new);
        if (!gate.isCompleted) gate.complete();
        return const {'data': {}};
      case 'releaseTask':
        _transferGates.remove(request['taskId']);
        return const {'data': {}};
      case 'mkdir':
        return const {'data': {}};
      default:
        return const {'data': {}};
    }
  }
}

class _SyncDavAdapter implements HttpClientAdapter {
  _SyncDavAdapter(this.rpc);

  final _SyncRpc rpc;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (requestStream != null) await requestStream.drain<void>();
    final path = options.uri.path;
    final logicalPath = path.replaceFirst('/dav/VeneraPlus/', '/sync/');
    rpc.requestedPaths.add(logicalPath);
    switch (options.method) {
      case 'PROPFIND':
        rpc.listed.add(logicalPath);
        final entries = rpc.files.map((file) {
          final name = file.substring(file.lastIndexOf('/') + 1);
          final eTag = rpc.eTag == null
              ? ''
              : '<D:getetag>${rpc.eTag}</D:getetag>';
          return '<D:response><D:href>/dav/VeneraPlus/$name</D:href>'
              '<D:propstat><D:prop><D:resourcetype/>$eTag</D:prop>'
              '<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>';
        }).join();
        return ResponseBody.fromString(
          '<?xml version="1.0"?><D:multistatus xmlns:D="DAV:">'
          '<D:response><D:href>/dav/VeneraPlus/</D:href><D:propstat><D:prop>'
          '<D:resourcetype><D:collection/></D:resourcetype></D:prop>'
          '<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>'
          '$entries</D:multistatus>',
          207,
          headers: {
            'content-type': ['application/xml'],
          },
        );
      case 'PUT':
        if (rpc.failUpload) return ResponseBody.fromString('', 500);
        rpc.uploaded.add(logicalPath);
        rpc.files.add(logicalPath);
        rpc.onSnapshotUpload?.call(logicalPath);
        return ResponseBody.fromString('', 201);
      case 'GET':
        rpc.downloaded.add(logicalPath);
        return ResponseBody.fromString(rpc.downloadContent, 200);
      case 'DELETE':
        if (rpc.failDelete) return ResponseBody.fromString('', 500);
        rpc.deleted.add(logicalPath);
        rpc.files.remove(logicalPath);
        return ResponseBody.fromString('', 204);
      default:
        return ResponseBody.fromString('', 200);
    }
  }

  @override
  void close({bool force = false}) {}
}
