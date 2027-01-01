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
import 'package:venera_plus/network/webdav.dart';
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

  Future<Res<bool>> configureAutomatic(Future<bool?> Function() choose) =>
      DataSync().configure(
        config: const [],
        remoteLocation: const RemoteLocation(
          accountId: 'sync-cloud',
          directory: '/sync/',
        ),
        excludedFields: '',
        syncMode: DataSyncMode.scheduled,
        minutes: 15,
        chooseInitialUpload: choose,
      );

  test('首次配置空目录自动上传，随后修改间隔无需再次选择方向', () async {
    await initializeAccounts(
      _account.copyWith(authorization: {'refresh_token': 'sync'}),
    );
    final result = await configureAutomatic(() async => fail('空目录不应询问方向'));
    expect(result.errorMessage, isNull);
    expect(result.data, isTrue);
    expect(rpc.files.where((path) => path.endsWith('.venera')), hasLength(1));
    expect(DataSync.mode, DataSyncMode.scheduled);
    expect(DataSync.intervalMinutes, 15);
    expect(DataSync().hasPendingChanges, isFalse);
    expect((await configureAutomatic(() async => fail('无需再询问'))).data, isTrue);
    expect(rpc.files.where((path) => path.endsWith('.venera')), hasLength(1));
  });

  for (final choice in <bool?>[true, false, null]) {
    test('首次发现快照时按用户选择执行，上传=$choice', () async {
      await initializeAccounts(
        _account.copyWith(authorization: {'refresh_token': 'sync'}),
      );
      rpc.files.add('/sync/1-11-remote.venera');
      final sync = DataSync();
      var choices = 0;
      final actions = <String>[];
      DataSync.debugUploadOverride = () async {
        actions.add('upload');
        return const Res(true);
      };
      DataSync.debugDownloadOverride = () async {
        actions.add('download');
        return const Res(true);
      };
      final result = await configureAutomatic(() async {
        choices++;
        expect((await sync.uploadData()).error, isTrue);
        expect((await sync.downloadData()).error, isTrue);
        expect(await sync.importLocalBackup(File('unused')), isFalse);
        return choice;
      });
      expect(choices, 1);
      expect(result.errorMessage, isNull);
      expect(result.data, choice != null);
      expect(actions, [if (choice != null) choice ? 'upload' : 'download']);
      expect(
        DataSync.mode,
        choice == null ? DataSyncMode.manual : DataSyncMode.scheduled,
      );
      expect(DataSync.intervalMinutes, choice == null ? 30 : 15);
      expect(sync.hasPendingChanges, isFalse);
    });
  }

  test('首次选择期间远端变化则中止，恢复原配置且不覆盖快照', () async {
    await initializeAccounts(
      _account.copyWith(authorization: {'refresh_token': 'sync'}),
    );
    rpc.files.add('/sync/1-11-remote.venera');
    final result = await configureAutomatic(() async {
      rpc.files.add('/sync/1-12-other.venera');
      return true;
    });
    expect(result.error, isTrue);
    expect(DataSync.mode, DataSyncMode.manual);
    expect(DataSync.intervalMinutes, 30);
    expect(rpc.files, hasLength(2));
    expect(DataSync().hasPendingChanges, isFalse);
  });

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
      expect(rpc.downloaded, rpc.uploaded);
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
    expect(rpc.downloaded, rpc.uploaded);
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

  void useConditionalWebDav() {
    appdata.settings.remove('syncRemoteLocation');
    appdata.settings['webdav'] = ['https://example.com/dav', '', ''];
    DataSync.debugClientFactory = (endpoint) {
      final client = endpoint.createClient();
      client.c.httpClientAdapter = _SyncDavAdapter(rpc);
      return client;
    };
  }

  const accountLocation = RemoteLocation(
    accountId: 'same',
    directory: '/VeneraPlus/',
  );
  void bindWebDav({
    String url = 'https://example.com/dav',
    String user = 'one',
    String password = 'pw',
  }) {
    final account = StorageAccount(
      id: 'same',
      backend: StorageBackend.webdav,
      driver: 'webdav',
      name: 'DAV',
      authorization: {'url': url, 'user': user, 'password': password},
    );
    appdata.settings[remoteStorageAccountsSetting] = [account.toJson()];
    appdata.settings['syncRemoteLocation'] = accountLocation.toJson();
    RemoteStorageAccounts.instance.debugWebDavStoreFactory = (account) {
      final client = WebDavEndpoint(
        url: 'https://example.com/dav',
        user: '',
        password: '',
      ).createClient();
      client.c.httpClientAdapter = _SyncDavAdapter(rpc);
      return WebDavFileStore(account, client: client, optimizeTransfers: true);
    };
    addTearDown(
      () => RemoteStorageAccounts.instance.debugWebDavStoreFactory = null,
    );
  }

  test(
    'account WebDAV forwards both conditional create and conditional delete',
    () async {
      bindWebDav();
      final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
      for (var version = 1; version <= 10; version++) {
        rpc.files.add('/sync/$day-$version.venera');
      }
      final result = await DataSync().uploadData();
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(rpc.createConditions, ['*']);
      expect(rpc.deleteConditions, ['"first"']);
      expect(rpc.deleted, ['/sync/$day-1.venera']);
    },
  );

  test('rebinding the server during export prevents the stale write', () async {
    bindWebDav();
    final sync = DataSync();
    sync.onDataChanged();
    final producer = DataSync.debugSnapshotProducer!;
    DataSync.debugSnapshotProducer = () {
      bindWebDav(url: 'https://other.example.com/dav');
      return producer();
    };
    await sync.uploadData();
    expect(rpc.uploaded, isEmpty);
    expect(sync.hasPendingChanges, isTrue);
    expect(appdata.implicitData['webdavLastBackup'], isNull);
    expect(sync.needsInitialTransfer(accountLocation), isTrue);
  });

  for (final change in ['url', 'user']) {
    test(
      'editing WebDAV $change keeps the old pause and baseline isolated',
      () async {
        bindWebDav();
        final sync = DataSync();
        expect((await sync.uploadData()).success, isTrue);
        final before = appdata.implicitData['webdavLastBackup'];
        bindWebDav(url: 'https://EXAMPLE.com:443/dav/', password: 'rotated');
        expect(sync.needsInitialTransfer(accountLocation), isFalse);
        expect((await sync.downloadData(force: false)).success, isTrue);
        rpc.files.clear();
        expect((await sync.downloadData(force: false)).error, isTrue);
        expect(sync.pauseReason, isNotNull);
        if (change == 'url') {
          bindWebDav(url: 'https://another.example.com/dav');
        } else {
          bindWebDav(user: 'two');
        }
        expect(sync.needsInitialTransfer(accountLocation), isTrue);
        expect(sync.pauseReason, isNull);
        expect(sync.lastError, isNull);
        expect((await sync.downloadData(force: false)).success, isTrue);
        expect(sync.pauseReason, isNull);
        expect(appdata.implicitData['webdavLastBackup'], before);
        bindWebDav();
        expect(sync.pauseReason, isNotNull);
      },
    );
  }

  test(
    'OAuth rotation retains the target but switching drive, subject or driver does not',
    () async {
      const location = RemoteLocation(
        accountId: 'sync-cloud',
        directory: '/sync/',
      );
      void bind(
        String token, {
        String root = 'root',
        String user = 'one',
        String driver = 'GoogleDrive',
      }) {
        appdata.settings[remoteStorageAccountsSetting] = [
          {
            ..._account
                .copyWith(
                  authorization: {
                    'root_folder_id': root,
                    'user_id': user,
                    'access_token': token,
                    'refresh_token': token,
                    'auth_version': token,
                  },
                )
                .toJson(),
            'driver': driver,
          },
        ];
      }

      bind('before');
      final sync = DataSync();
      expect((await sync.uploadData()).success, isTrue);
      bind('after');
      expect(sync.needsInitialTransfer(location), isFalse);
      expect((await sync.downloadData(force: false)).success, isTrue);
      expect(rpc.downloaded, rpc.uploaded);
      bind('after', root: 'other');
      expect(sync.needsInitialTransfer(location), isTrue);
      bind('after', user: 'two');
      expect(sync.needsInitialTransfer(location), isTrue);
      bind('after', driver: 'BaiduNetdisk');
      expect(sync.needsInitialTransfer(location), isTrue);
    },
  );

  test(
    'conditional WebDAV cleanup retains ten snapshots after adding a thirteenth',
    () async {
      useConditionalWebDav();
      for (var day = 1; day <= 12; day++) {
        rpc.files.add('/sync/$day-$day.venera');
      }

      final result = await DataSync().uploadData();

      expect(result.success, isTrue);
      expect(rpc.snapshotPaths, hasLength(10));
      expect(
        rpc.deleted,
        containsAll([
          '/sync/1-1.venera',
          '/sync/2-2.venera',
          '/sync/3-3.venera',
        ]),
      );
    },
  );

  test('清理按版本保留最近十份，同日快照与更早的同版分支不被误删', () async {
    useConditionalWebDav();
    final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
    rpc.files.addAll([
      '/sync/1-1.venera',
      '/sync/2-1-peer.venera',
      for (var version = 2; version <= 12; version++)
        '/sync/$day-$version.venera',
    ]);

    final result = await DataSync().uploadData();

    expect(result.success, isTrue);
    expect(rpc.snapshotPaths, hasLength(12));
    expect(rpc.uploaded.single, startsWith('/sync/$day-13-'));
    expect(rpc.snapshotPaths, contains(rpc.uploaded.single));
    expect(
      rpc.deleted,
      unorderedEquals(['/sync/$day-2.venera', '/sync/$day-3.venera']),
    );
  });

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
    useConditionalWebDav();
    var now = DateTime(2026, 11, 17, 12);
    DataSync.debugNow = () => now;
    final sync = DataSync();
    for (var version = 1; version <= 9; version++) {
      rpc.files.add('/sync/1-$version.venera');
    }
    expect((await sync.uploadData()).success, isTrue);
    expect((await sync.uploadData()).success, isTrue);
    expect(rpc.snapshotPaths, hasLength(11));
    expect(rpc.deleted, isEmpty);
    now = now.add(const Duration(minutes: 15));
    expect((await sync.uploadData()).success, isTrue);
    expect(rpc.snapshotPaths, hasLength(10));
    expect(rpc.deleted, hasLength(2));
    expect(rpc.listed, List.filled(6, '/sync/'));
  });

  test('达到二十份快照时提前清理', () async {
    useConditionalWebDav();
    final now = DateTime(2026, 11, 17, 12);
    DataSync.debugNow = () => now;
    final sync = DataSync();
    final day = now.millisecondsSinceEpoch ~/ 86400000;
    rpc.files.addAll([
      for (var version = 1; version <= 9; version++)
        '/sync/$day-$version.venera',
    ]);
    for (var version = 10; version <= 19; version++) {
      expect((await sync.uploadData()).success, isTrue);
    }
    expect(rpc.snapshotPaths, hasLength(19));
    expect(rpc.deleted, isEmpty);
    expect((await sync.uploadData()).success, isTrue);
    expect(rpc.snapshotPaths, hasLength(10));
    expect(rpc.deleted, hasLength(10));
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
      expect(projection['webdavSyncMode'], 'manual');
      expect(projection['webdavSyncIntervalMinutes'], 30);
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
          expect(rpc.listed, List.filled(3, '/sync/'));
          expect(
            rpc.requestedPaths.any((path) => path.contains('comic_updates')),
            isFalse,
          );
          expect(rpc.files, contains('/sync/comic_updates/old-device.json'));
          expect(rpc.downloaded, rpc.uploaded);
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

            expect((await sync.uploadData()).error, isTrue);
            expect(sync.hasPendingChanges, isTrue);
            expect(sync.pauseReason, isNotNull);
            expect(appdata.implicitData['webdavLastBackup'], isNull);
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

        for (final reason
            in webDav ? ['weak', 'missing', 'failed'] : ['OpenList']) {
          test('verified upload survives skipped cleanup: $reason', () async {
            var now = DateTime(2026, 11, 17, 12);
            DataSync.debugNow = () => now;
            if (reason == 'weak') rpc.eTag = 'W/"old"';
            if (reason == 'missing') rpc.eTag = null;
            rpc.failDelete = reason == 'failed';
            final day = now.millisecondsSinceEpoch ~/ 86400000;
            final old = '/sync/$day-1.venera';
            rpc.files.add(old);
            for (var version = 2; version <= 10; version++) {
              rpc.files.add('/sync/$day-$version.venera');
            }
            expect((await sync.uploadData()).success, isTrue);
            final common = rpc.uploaded.single;
            final before = appdata.implicitData['webdavLastBackup'];
            expect(before['name'], common.split('/').last);
            // Force a cleanup window with an obsolete file distinct from the
            // previous common snapshot protected during automatic uploads.
            now = now.add(const Duration(minutes: 16));
            appdata.implicitData['webdavSyncMode'] = 'realtime';
            sync.onDataChanged();
            await sync.debugWaitForUploadBeforeClose();
            expect(rpc.uploaded, hasLength(2));
            final latest = rpc.uploaded.last;
            final baseline = appdata.implicitData['webdavLastBackup'];
            expect(baseline['name'], latest.split('/').last);
            expect(baseline['target'], before['target']);
            expect(appdata.settings['dataVersion'], 12);
            expect(sync.hasPendingChanges, isFalse);
            expect(sync.pauseReason, isNull);
            expect(sync.lastError, isNull);
            expect(rpc.deleted, isEmpty);
            expect(rpc.files, containsAll([old, common, latest]));
            expect(
              rpc.deleteAttempts,
              reason == 'failed' ? [old, '/sync/$day-2.venera'] : isEmpty,
            );
            final checks = rpc.listed.length;
            expect((await sync.downloadData(force: false)).success, isTrue);
            expect(rpc.listed, hasLength(checks + 1));
            expect(
              rpc.downloaded,
              reason == 'weak' || reason == 'missing'
                  ? [common, common, latest, latest]
                  : rpc.uploaded,
            );
            expect(rpc.uploaded, hasLength(2));
            expect(sync.pauseReason, isNull);
          });
        }

        if (webDav) {
          test(
            'baseline is durable before DELETE and edits during cleanup remain pending',
            () async {
              final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
              for (var version = 1; version <= 10; version++) {
                rpc.files.add('/sync/$day-$version.venera');
              }
              sync.onDataChanged();
              Map? committed;
              rpc.onDelete = () {
                committed =
                    jsonDecode(
                          File(
                            '${directory.path}/implicitData.json',
                          ).readAsStringSync(),
                        )
                        as Map;
                sync.onDataChanged();
              };
              final result = await sync.uploadData();
              expect(result.success, isTrue, reason: result.errorMessage);
              expect(
                committed?['webdavLastBackup']['name'],
                rpc.uploaded.single.split('/').last,
              );
              expect(committed?['webdavSyncPending'], isFalse);
              expect(sync.hasPendingChanges, isTrue);
              expect(sync.pauseReason, isNull);
            },
          );
        }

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

        test('no baseline pauses even with the same local version', () async {
          appdata.settings['dataVersion'] = 7;
          rpc.files.add('/sync/1-7.venera');
          expect((await sync.downloadData(force: false)).error, isTrue);
          expect(sync.pauseReason, contains('No confirmed'));
          expect(sync.hasPendingChanges, isFalse);
          sync.onDataChanged();
          await sync.downloadData(force: false);
          expect(sync.hasPendingChanges, isTrue);
          expect(rpc.downloaded, isEmpty);
          expect(rpc.uploaded, isEmpty);
        });

        for (final kind in ['length', 'etag', 'weak', 'absent']) {
          for (final pending in [true, false]) {
            test(
              'generated snapshot same-name replacement: $kind pending=$pending',
              () async {
                if (kind == 'weak') rpc.eTag = 'W/"weak"';
                if (kind == 'absent') rpc.eTag = null;
                expect((await sync.uploadData()).success, isTrue);
                final name = rpc.uploaded.single;
                final previous = appdata.implicitData['webdavLastBackup'];
                expect(previous['size'], 8);
                expect(previous['digest'], matches(RegExp(r'^[a-f0-9]{64}$')));
                expect(
                  previous['eTag'],
                  kind == 'weak' || kind == 'absent' ? null : '"first"',
                );
                if (kind == 'etag') rpc.eTag = '"second"';
                rpc.contents[name] = kind == 'length'
                    ? 'longer snapshot'
                    : 'Snapshot';
                if (pending) sync.onDataChanged();
                expect((await sync.downloadData(force: false)).error, isTrue);
                expect(sync.pauseReason, contains('missing or changed'));
                expect(sync.hasPendingChanges, pending);
                expect(rpc.uploaded, hasLength(1));
                expect(rpc.downloaded, hasLength(kind == 'length' ? 1 : 2));
                expect(rpc.deleted, isEmpty);
                expect(appdata.implicitData['webdavLastBackup'], previous);
              },
            );
          }
        }

        test(
          'name-only baseline is upgraded and validator churn rechecks identical bytes',
          () async {
            expect((await sync.uploadData()).success, isTrue);
            final record = appdata.implicitData['webdavLastBackup'];
            appdata.implicitData['webdavLastBackup'] = {
              'name': record['name'],
              'target': record['target'],
            };
            expect((await sync.downloadData(force: false)).success, isTrue);
            expect(
              appdata.implicitData['webdavLastBackup']['digest'],
              record['digest'],
            );
            rpc.eTag = '"changed"';
            expect((await sync.downloadData(force: false)).success, isTrue);
            expect((await sync.downloadData(force: false)).success, isTrue);
            expect(rpc.downloaded, hasLength(3));
            expect(sync.pauseReason, isNull);
          },
        );

        test('临时空列表会重新确认，找回共同快照后不暂停或覆盖本地', () async {
          rpc.files.add('/sync/1-7.venera');
          rpc.downloadContent = jsonEncode({
            'dataVersion': 7,
            'cacheSize': 512,
          });
          expect((await sync.downloadData()).success, isTrue);
          final count = rpc.listed.length;
          rpc.emptyNextList = true;
          expect((await sync.downloadData(force: false)).success, isTrue);
          expect(rpc.listed.length, count + 2);
          expect(sync.pauseReason, isNull);
          expect(rpc.downloaded, hasLength(1));
          expect(rpc.uploaded, isEmpty);
        });

        for (final missing in ['empty', 'replaced', 'newer', 'fork']) {
          test('automatic checks pause for a $missing baseline', () async {
            rpc.files.add('/sync/1-7.venera');
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 512,
            });
            expect((await sync.downloadData()).success, isTrue);
            final baseline = appdata.implicitData['webdavLastBackup'];
            expect((await sync.downloadData(force: false)).success, isTrue);
            expect(sync.hasPendingChanges, isFalse);
            if (missing == 'replaced') {
              rpc.eTag = '"second"';
              rpc.downloadContent = jsonEncode({
                'dataVersion': 7,
                'cacheSize': 333,
              });
            } else if (missing == 'fork') {
              rpc.files.add('/sync/2-7-peer.venera');
            } else {
              rpc.files.clear();
              if (missing == 'newer') rpc.files.add('/sync/2-8.venera');
            }
            expect((await sync.downloadData(force: false)).error, isTrue);
            expect(sync.pauseReason, isNotNull);
            expect(rpc.downloaded, hasLength(missing == 'replaced' ? 2 : 1));
            expect(appdata.implicitData['webdavLastBackup'], baseline);
            expect(rpc.deleted, isEmpty);
            expect(rpc.uploaded, isEmpty);
            if (missing == 'fork') {
              expect((await sync.downloadData()).success, isTrue);
              expect(sync.pauseReason, isNull);
              expect((await sync.downloadData(force: false)).success, isTrue);
              expect(rpc.downloaded, hasLength(2));
              rpc.files.add('/sync/3-7-new.venera');
              expect((await sync.downloadData(force: false)).error, isTrue);
            }
          });
        }

        test(
          'legacy metadata-free baseline is checked by digest without re-import',
          () async {
            rpc.files.add('/sync/1-7.venera');
            rpc.eTag = null;
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 512,
            });
            expect((await sync.downloadData()).success, isTrue);
            expect((await sync.downloadData(force: false)).success, isTrue);
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 123,
            });
            expect((await sync.downloadData(force: false)).error, isTrue);
            expect(sync.pauseReason, isNotNull);
            expect(appdata.settings['cacheSize'], 512);
          },
        );

        for (final race in ['none', 'export', 'upload']) {
          test(
            'automatic upload preserves the common snapshot and detects a peer during $race',
            () async {
              final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
              final common = '/sync/$day-10.venera';
              final peer = '/sync/$day-11-peer.venera';
              rpc.files.add(common);
              rpc.downloadContent = jsonEncode({'dataVersion': 10});
              expect((await sync.downloadData()).success, isTrue);
              final baseline = appdata.implicitData['webdavLastBackup'];
              appdata.settings['dataVersion'] = 20;
              sync.onDataChanged();
              if (race == 'export') {
                final producer = DataSync.debugSnapshotProducer!;
                DataSync.debugSnapshotProducer = () {
                  rpc.files.add(peer);
                  return producer();
                };
              } else if (race == 'upload') {
                rpc.onSnapshotUpload = (_) => rpc.files.add(peer);
              }
              appdata.implicitData['webdavSyncMode'] = 'realtime';
              await sync.debugWaitForUploadBeforeClose();
              expect(rpc.files, contains(common));
              expect(rpc.deleted, isEmpty);
              expect(rpc.uploaded, hasLength(race == 'export' ? 0 : 1));
              if (race == 'none') {
                expect(sync.lastError, isNull);
                expect(sync.hasPendingChanges, isFalse);
                expect(appdata.settings['dataVersion'], 21);
              } else {
                expect(sync.pauseReason, isNotNull);
                expect(rpc.files, contains(peer));
                expect(sync.hasPendingChanges, isTrue);
                expect(appdata.implicitData['webdavLastBackup'], baseline);
                expect(appdata.settings['dataVersion'], 20);
              }
            },
          );
        }

        for (final upload in [true, false]) {
          test(
            'offline divergence pauses until manual resolution, upload=$upload',
            () async {
              final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
              rpc.files.add('/sync/$day-10.venera');
              rpc.downloadContent = jsonEncode({
                'dataVersion': 10,
                'cacheSize': 512,
              });
              expect((await sync.downloadData()).success, isTrue);
              final old = appdata.implicitData['webdavLastBackup'];
              appdata.settings['cacheSize'] = 111;
              sync.onDataChanged();
              rpc.files.add('/sync/$day-11-peer.venera');
              rpc.downloadContent = jsonEncode({
                'dataVersion': 11,
                'cacheSize': 222,
              });
              appdata.implicitData['webdavSyncMode'] = 'realtime';
              await sync.debugWaitForUploadBeforeClose();
              expect(sync.pauseReason, contains('Both local'));
              expect(sync.hasPendingChanges, isTrue);
              expect(appdata.implicitData['webdavLastBackup'], old);
              expect(rpc.uploaded, isEmpty);
              expect(rpc.deleted, isEmpty);
              expect(rpc.downloaded, hasLength(1));
              expect(rpc.snapshotPaths, hasLength(2));
              expect(appdata.settings['cacheSize'], 111);
              final listed = rpc.listed.length;
              sync.onDataChanged();
              sync.checkForAutomaticSync(startup: true);
              await sync.debugWaitForUploadBeforeClose();
              await sync.downloadData(force: false);
              expect(rpc.listed, hasLength(listed));
              rpc.failUpload = true;
              expect((await sync.uploadData()).error, isTrue);
              expect(sync.pauseReason, isNotNull);
              rpc.failUpload = false;
              final result = await (upload
                  ? sync.uploadData()
                  : sync.downloadData());
              expect(result.success, isTrue, reason: result.errorMessage);
              expect(sync.pauseReason, isNull);
              expect(sync.hasPendingChanges, isFalse);
              expect(appdata.settings['cacheSize'], upload ? 111 : 222);
              expect(appdata.settings['dataVersion'], upload ? 12 : 11);
              expect(rpc.deleted, isEmpty);
              expect((await sync.downloadData(force: false)).success, isTrue);
              expect(rpc.uploaded, hasLength(upload ? 1 : 0));
            },
          );
        }

        for (final edit in ['favorite', 'settings', 'none']) {
          test(
            'remote-only update checks edits before restore: $edit',
            () async {
              rpc.files.add('/sync/1-10.venera');
              rpc.downloadContent = jsonEncode({
                'dataVersion': 10,
                'cacheSize': 111,
              });
              expect((await sync.downloadData()).success, isTrue);
              final old = appdata.implicitData['webdavLastBackup'];
              rpc.files.add('/sync/1-11.venera');
              rpc.downloadContent = jsonEncode({
                'dataVersion': 11,
                'cacheSize': 222,
              });
              final started = Completer<void>();
              final release = Completer<void>();
              rpc.onDownload = () {
                started.complete();
                return release.future;
              };
              final transfer = sync.downloadData(force: false);
              await started.future.timeout(const Duration(seconds: 5));
              Future<void>? save;
              if (edit == 'favorite') LocalFavoritesManager().notifyChanges();
              if (edit == 'settings') {
                appdata.settings['cacheSize'] = 333;
                save = appdata.saveData();
              }
              release.complete();
              final result = await transfer;
              await save;
              expect(result.error, edit != 'none', reason: result.errorMessage);
              expect(sync.hasPendingChanges, edit != 'none');
              expect(rpc.uploaded, isEmpty);
              if (edit == 'none') {
                expect(appdata.settings['cacheSize'], 222);
                expect(sync.pauseReason, isNull);
              } else {
                expect(sync.pauseReason, contains('during download'));
                expect(appdata.implicitData['webdavLastBackup'], old);
                expect(
                  appdata.settings['cacheSize'],
                  edit == 'settings' ? 333 : 111,
                );
              }
            },
          );
        }

        for (final damage in ['missing', 'short', 'corrupt', 'fork', 'newer']) {
          test(
            'upload verification preserves old files and baseline: $damage',
            () async {
              final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
              final oldPath = '/sync/$day-10.venera';
              rpc.files.add(oldPath);
              rpc.downloadContent = jsonEncode({'dataVersion': 10});
              expect((await sync.downloadData()).success, isTrue);
              final old = appdata.implicitData['webdavLastBackup'];
              sync.onDataChanged();
              rpc.onSnapshotUpload = (path) {
                switch (damage) {
                  case 'missing':
                    rpc.files.remove(path);
                  case 'short':
                    rpc.contents[path] = 'short';
                  case 'corrupt':
                    rpc.contents[path] = 'Snapshot';
                  case 'fork':
                    rpc.files.add('/sync/$day-11-peer.venera');
                  case 'newer':
                    rpc.files.add('/sync/$day-12-peer.venera');
                }
              };
              expect((await sync.uploadData()).error, isTrue);
              expect(appdata.settings['dataVersion'], 10);
              expect(sync.hasPendingChanges, isTrue);
              expect(sync.pauseReason, isNotNull);
              expect(appdata.implicitData['webdavLastBackup'], old);
              expect(rpc.deleted, isEmpty);
              expect(rpc.files, contains(oldPath));
            },
          );
        }

        test(
          'explicit download restores an older snapshot and reapplies a known one',
          () async {
            appdata.settings['dataVersion'] = 20;
            rpc.files.add('/sync/1-7.venera');
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 512,
            });
            expect((await sync.downloadData(force: false)).error, isTrue);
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
            expect((await sync.downloadData()).error, isTrue);
            expect(appdata.implicitData['webdavLastBackup'], isNull);
            rpc.downloadContent = jsonEncode({
              'dataVersion': 7,
              'cacheSize': 512,
            });

            expect((await sync.downloadData()).success, isTrue);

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
  bool emptyNextList = false;
  final requestedPaths = <String>[];
  final files = <String>{};
  final contents = <String, String>{};
  final deleted = <String>[];
  final deleteAttempts = <String>[];
  final createConditions = <Object?>[];
  final deleteConditions = <Object?>[];
  void Function()? onDelete;
  final uploaded = <String>[];
  final downloaded = <String>[];
  final cancelled = <String>[];
  final transferStarted = Completer<void>();
  final _transferGates = <String, Completer<void>>{};
  var failUpload = false;
  var failDelete = false;
  var blockTransfer = false;
  String? eTag = '"first"';
  Future<void> Function()? onDownload;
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
        if (emptyNextList) {
          emptyNextList = false;
          return {
            'data': {'entries': <Object>[]},
          };
        }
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
                  if (contents.containsKey(path))
                    'size': utf8.encode(contents[path]!).length,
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
          contents[path] = await File(
            request['localPath'] as String,
          ).readAsString();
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
        await onDownload?.call();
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
        deleteAttempts.add(request['path'] as String);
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
    final body = await requestStream?.expand((chunk) => chunk).toList();
    final path = options.uri.path;
    final logicalPath = path.replaceFirst('/dav/VeneraPlus/', '/sync/');
    rpc.requestedPaths.add(logicalPath);
    switch (options.method) {
      case 'PROPFIND':
        rpc.listed.add(logicalPath);
        final files = rpc.emptyNextList ? const <String>{} : rpc.files;
        rpc.emptyNextList = false;
        final entries = files.map((file) {
          final name = file.substring(file.lastIndexOf('/') + 1);
          final eTag = rpc.eTag == null
              ? ''
              : '<D:getetag>${rpc.eTag}</D:getetag>';
          final size = rpc.contents[file] == null
              ? ''
              : '<D:getcontentlength>${utf8.encode(rpc.contents[file]!).length}</D:getcontentlength>';
          return '<D:response><D:href>/dav/VeneraPlus/$name</D:href>'
              '<D:propstat><D:prop><D:resourcetype/>$eTag$size</D:prop>'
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
        rpc.createConditions.add(options.headers['If-None-Match']);
        if (rpc.failUpload) return ResponseBody.fromString('', 500);
        rpc.contents[logicalPath] = utf8.decode(body!);
        rpc.uploaded.add(logicalPath);
        rpc.files.add(logicalPath);
        rpc.onSnapshotUpload?.call(logicalPath);
        return ResponseBody.fromString('', 201);
      case 'GET':
        rpc.downloaded.add(logicalPath);
        await rpc.onDownload?.call();
        return ResponseBody.fromString(
          rpc.contents[logicalPath] ?? rpc.downloadContent,
          200,
        );
      case 'DELETE':
        rpc.deleteConditions.add(options.headers['If-Match']);
        rpc.deleteAttempts.add(logicalPath);
        rpc.onDelete?.call();
        if (options.headers['If-Match'] != rpc.eTag) {
          return ResponseBody.fromString('', 412);
        }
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
