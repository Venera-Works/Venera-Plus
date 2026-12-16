import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/appdata_sync_policy.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

void main() {
  late Directory dataDir;
  late RemoteStorageAccounts storage;
  late Map<String, dynamic> previousImplicitData;
  final cancelled = throwsA(
    isA<RemoteStorageException>().having(
      (error) => error.code,
      'code',
      'cancelled',
    ),
  );

  setUp(() {
    dataDir = Directory.systemTemp.createTempSync('venera-remote-accounts-');
    App.dataPath = dataDir.path;
    appdata.settings.replaceAll({});
    previousImplicitData = appdata.implicitData;
    appdata.implicitData = {};
    storage = RemoteStorageAccounts();
  });

  tearDown(() async {
    storage.dispose();
    appdata.implicitData = previousImplicitData;
    await dataDir.delete(recursive: true);
  });

  test('115 新建漫画库默认手动更新，保留已有库明确开启的设置', () {
    const account115 = StorageAccount(
      id: 'account',
      backend: StorageBackend.openlist,
      driver: '115 Open',
      name: '115',
      authorization: {'access_token': 'access', 'refresh_token': 'refresh'},
    );
    appdata.settings[remoteStorageAccountsSetting] = [account115.toJson()];
    final library = RemoteComicLibraryRegistry.create(
      accountId: account115.id,
      directories: ['/Comics'],
      name: '115 漫画',
    );
    expect(library.autoRefresh, isFalse);
    expect(
      RemoteLibrary.fromJson(
        library.copyWith(autoRefresh: true).toJson(),
      ).autoRefresh,
      isTrue,
    );
  });

  test('限流跨用途与重启生效，并写入本机冷却时间', () async {
    final rpc = _RateLimitedRpc();
    storage.configureOpenList(rpc);
    appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
    final browsing = storage.open(_account);
    final sync = storage.open(_account);
    await expectLater(
      browsing.list('/Comics/'),
      throwsA(isA<RemoteStorageException>()),
    );
    await expectLater(
      sync.readText('/sync.json'),
      throwsA(
        isA<RemoteStorageException>().having(
          (error) => error.retryAt,
          '冷却时间',
          isNotNull,
        ),
      ),
    );
    final persisted =
        jsonDecode(
              await File('${dataDir.path}/implicitData.json').readAsString(),
            )
            as Map;
    expect(
      (persisted['remoteStorageCooldowns'] as Map)[_account.id],
      isA<int>(),
    );
    appdata.implicitData = Map<String, dynamic>.from(persisted);
    final restarted = RemoteStorageAccounts(openListRpc: rpc);
    await expectLater(
      restarted.open(_account).link('/cover.jpg'),
      throwsA(isA<RemoteStorageException>()),
    );
    restarted.dispose();
    expect(rpc.operations, 1);
  });

  test('账号存储手动刷新缓存目录后返回新增文件并更新后续列表', () async {
    final rpc = _CachedDirectoryRpc();
    storage.configureOpenList(rpc);
    appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
    final store = storage.storeFor(_account.id);
    addTearDown(() => storage.release(store));

    final initial = await store.list('/Comics');
    expect(initial.map((entry) => entry.name), ['已有.cbz']);

    rpc.files.add('新增.cbz');
    final cached = await store.list('/Comics/');
    expect(cached.map((entry) => entry.name), ['已有.cbz']);

    final refreshed = await store.list('/Comics', refresh: true);
    expect(refreshed.map((entry) => entry.path), [
      '/Comics/已有.cbz',
      '/Comics/新增.cbz',
    ]);
    expect(refreshed.every((entry) => !entry.isDirectory), isTrue);
    final afterRefresh = await store.list('/Comics/');
    expect(afterRefresh.map((entry) => entry.name), ['已有.cbz', '新增.cbz']);
  });

  test('saves the first library when no library setting exists', () async {
    appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
    expect(appdata.settings[remoteLibrariesSetting], isNull);

    final library = await storage.saveLibrary(
      const RemoteLibrary(
        id: '',
        sourceKey: '',
        accountId: 'account',
        directories: ['/Comics'],
        name: 'Comics',
      ),
    );

    expect(library.id, isNotEmpty);
    expect(library.sourceKey, 'remote_library_${library.id}');
    expect(library.directories, ['/Comics/']);
    expect(storage.libraries.single.toJson(), library.toJson());
    final saved =
        jsonDecode(await File('${dataDir.path}/appdata.json').readAsString())
            as Map<String, dynamic>;
    expect(saved['settings'][remoteLibrariesSetting], [library.toJson()]);
  });

  test('saves the first account when no account setting exists', () async {
    expect(appdata.settings[remoteStorageAccountsSetting], isNull);

    await storage.save(_account);

    expect(storage.accounts.single.toJson(), _account.toJson());
    final saved =
        jsonDecode(await File('${dataDir.path}/appdata.json').readAsString())
            as Map<String, dynamic>;
    expect(saved['settings'][remoteStorageAccountsSetting], [
      _account.toJson(),
    ]);
  });

  test('account names are unique when adding and renaming', () async {
    await storage.save(_account);
    await expectLater(
      storage.save(_account.copyWith(id: '', name: ' drive ')),
      throwsArgumentError,
    );
    final other = _account.copyWith(id: 'other', name: 'Other');
    await storage.save(other);
    await expectLater(
      storage.save(other.copyWith(name: 'DRIVE')),
      throwsArgumentError,
    );
    await storage.save(_account.copyWith(name: ' Drive '));
    expect(storage.accounts, hasLength(2));
    expect(storage.account(_account.id)?.name, 'Drive');
    expect(storage.availableName('Drive'), 'Drive (2)');
    expect(storage.account(other.id)?.name, 'Other');
  });

  for (final localWinsId in [false, true]) {
    test(
      'name merge preserves library identities and paths, local id wins=$localWinsId',
      () async {
        final local = _account.copyWith(
          id: localWinsId ? 'a-local' : 'z-local',
        );
        final incoming = local.copyWith(
          id: localWinsId ? 'z-remote' : 'a-remote',
          authorization: {'refresh_token': 'remote'},
        );
        final canonicalId = localWinsId ? local.id : incoming.id;
        appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
        final captured = storage.captureLocalAccounts();
        appdata.settings.replaceAll({
          remoteStorageAccountsSetting: [incoming.toJson()],
          'syncRemoteLocation': {
            'accountId': local.id,
            'directory': '/Local sync/',
          },
          'backupRemoteLocation': {
            'accountId': incoming.id,
            'directory': '/漫画 100%/CBZ/',
          },
          remoteLibrariesSetting: [
            {
              'id': 'local-library',
              'sourceKey': 'local-source',
              'accountId': local.id,
              'directories': ['/Local/'],
              'name': 'Local library',
            },
            {
              'id': 'remote-library',
              'sourceKey': 'remote-source',
              'accountId': incoming.id,
              'directories': ['/Remote/'],
              'name': 'Remote library',
            },
          ],
        });
        await storage.mergeImportedSettings([
          incoming.toJson(),
        ], localBeforeImport: captured);
        final expectedLibraries = [
          for (final library
              in appdata.settings[remoteLibrariesSetting] as List)
            Map<String, dynamic>.from(library as Map),
        ];
        expect(storage.accounts.single.id, canonicalId);
        expect(storage.accounts.single.authorization, local.authorization);
        expect(appdata.settings['syncRemoteLocation'], {
          'accountId': canonicalId,
          'directory': '/Local sync/',
        });
        expect(appdata.settings['backupRemoteLocation'], {
          'accountId': canonicalId,
          'directory': '/漫画 100%/CBZ/',
        });
        expect(storage.libraries.map((library) => library.id), [
          'local-library',
          'remote-library',
        ]);
        expect(storage.libraries.map((library) => library.sourceKey), [
          'local-source',
          'remote-source',
        ]);
        expect(
          storage.libraries.every(
            (library) => library.accountId == canonicalId,
          ),
          isTrue,
        );
        expect(storage.libraries.map((library) => library.directories.single), [
          '/Local/',
          '/Remote/',
        ]);
        await storage.mergeImportedSettings([incoming.toJson()]);
        await appdata.loadDataForTesting(dataDir.path);
        expect(storage.accounts.single.id, canonicalId);
        expect(storage.accounts.single.authorization, local.authorization);
        expect(appdata.settings[remoteLibrariesSetting], expectedLibraries);
      },
    );
  }

  test('恢复快照会移除已删除的账号、连接、备份引用和内核挂载', () async {
    final retained = _account.copyWith(id: 'retained', name: 'Retained');
    final listStarted = Completer<String>();
    final listResponse = Completer<Map<String, dynamic>>();
    final rpc =
        _MergeRpc(
            onList: (request) {
              listStarted.complete(request['taskId'] as String);
              return listResponse.future;
            },
          )
          ..values.addAll({
            _account.id: _account.authorization,
            retained.id: retained.authorization,
          });
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    appdata.settings[remoteStorageAccountsSetting] = [
      _account.toJson(),
      retained.toJson(),
    ];
    await storage.ensureInitialized();
    final scheduler = storage.readSchedulerFor(_account);
    final listing = expectLater(
      storage.storeFor(_account.id).list('/'),
      cancelled,
    );
    final taskId = await listStarted.future;
    try {
      rpc.calls.clear();
      rpc.values.addAll({
        'deleted-alias': _account.authorization,
        'retained-alias': retained.authorization,
      });
      appdata.settings[appdataPendingOpenListAccountsKey] = {
        _account.id: ['deleted-alias', 'retained-alias'],
        retained.id: ['retained-alias'],
      };
      appdata.settings['backupRemoteLocation'] = {
        'accountId': _account.id,
        'directory': '/Backup/',
      };
      final changes = <List<String>>[];
      storage.addListener(() {
        changes.add(storage.accounts.map((item) => item.id).toList());
      });

      await storage.mergeImportedSettings([retained.toJson()]);

      expect(storage.accounts.single.toJson(), retained.toJson());
      expect(storage.readSchedulerFor(_account), isNot(same(scheduler)));
      expect(appdata.settings['backupRemoteLocation'], isNull);
      expect(changes, [
        [retained.id],
      ]);
      expect(rpc.calls.map((call) => [call.$1, call.$2]), [
        [
          'cancel',
          {'accountId': _account.id, 'taskId': taskId},
        ],
        [
          'cancelAccount',
          {'accountId': _account.id},
        ],
        [
          'deleteAccount',
          {'id': _account.id},
        ],
        [
          'cancelAccount',
          {'accountId': 'deleted-alias'},
        ],
        [
          'deleteAccount',
          {'id': 'deleted-alias'},
        ],
      ]);
      expect(rpc.values.keys, unorderedEquals([retained.id, 'retained-alias']));
      expect(appdata.settings[appdataPendingOpenListAccountsKey], {
        retained.id: ['retained-alias'],
      });
      await appdata.loadDataForTesting(dataDir.path);
      expect(storage.accounts.single.toJson(), retained.toJson());
      expect(appdata.settings['backupRemoteLocation'], isNull);
    } finally {
      listResponse.complete(const {'data': {}});
      await listing;
    }
  });

  test('删除账号的快照在内核初始化期间也能导入并取消等待中的操作', () async {
    final initializationGate = Completer<void>();
    final rpc = _MergeRpc(initializationGate: initializationGate.future)
      ..values[_account.id] = _account.authorization;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
    final initialized = storage.ensureInitialized();
    final listing = expectLater(
      storage.storeFor(_account.id).list('/'),
      cancelled,
    );
    const timeout = Duration(seconds: 3);
    try {
      await storage.mergeImportedSettings([]).timeout(timeout);
      await listing.timeout(timeout);
      expect(storage.accounts, isEmpty);
      expect(rpc.calls.map((call) => call.$1), ['initialize']);
    } finally {
      initializationGate.complete();
      await initialized;
    }
    expect(rpc.calls.map((call) => call.$1), [
      'initialize',
      'accounts',
      'deleteAccount',
    ]);
    expect(rpc.values, isEmpty);
  });

  for (final hasIncomingAccount in [false, true]) {
    test('恢复快照时保留本机同步账号，快照有账号=$hasIncomingAccount', () async {
      final localSync = _account.copyWith(id: 'local-sync', name: 'Local sync');
      final remote = _account.copyWith(id: 'remote', name: 'Remote');
      final syncLocation = {'accountId': localSync.id, 'directory': '/Sync/'};
      appdata.settings[remoteStorageAccountsSetting] = [
        localSync.toJson(),
        _account.toJson(),
      ];
      appdata.settings['syncRemoteLocation'] = syncLocation;

      await storage.mergeImportedSettings([
        if (hasIncomingAccount) remote.toJson(),
      ]);

      expect(storage.accounts.map((item) => item.toJson()), [
        localSync.toJson(),
        if (hasIncomingAccount) remote.toJson(),
      ]);
      expect(appdata.settings['syncRemoteLocation'], syncLocation);
    });
  }

  test('快照中的账号改名时按 ID 匹配并移除本机同名旧账号', () async {
    final alpha = _account.copyWith(id: 'x', name: 'Alpha');
    final beta = _account.copyWith(
      id: 'y',
      name: 'Beta',
      authorization: {'refresh_token': 'other'},
    );
    appdata.settings[remoteStorageAccountsSetting] = [
      alpha.toJson(),
      beta.toJson(),
    ];
    appdata.settings['backupRemoteLocation'] = {
      'accountId': beta.id,
      'directory': '/Backup/',
    };
    final renamed = alpha.copyWith(name: 'Beta');

    await storage.mergeImportedSettings([renamed.toJson()]);

    expect(storage.accounts.single.toJson(), renamed.toJson());
    expect(appdata.settings['backupRemoteLocation'], isNull);
  });

  for (final driver in [
    'BaiduNetdisk',
    '115 Open',
    'Onedrive',
    'GoogleDrive',
  ]) {
    test('$driver 仅登录、修改凭据和内核真实轮换产生新版本', () async {
      Map<String, dynamic> grant(String label) => {
        'refresh_token': 'refresh-$label',
        if (driver == 'BaiduNetdisk') 'AccessToken': 'access-$label',
        if (driver == '115 Open') 'access_token': 'access-$label',
      };
      final rpc = _MergeRpc();
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      final saved = await storage.save(
        StorageAccount(
          id: '',
          backend: StorageBackend.openlist,
          driver: driver,
          name: 'Drive',
          authorization: grant('login'),
        ),
      );
      final version = saved.authorization['token_updated_at'] as int;
      expect(version, greaterThan(0));
      expect(rpc.values[saved.id], grant('login'));
      rpc.values[saved.id] = {
        ...grant('login'),
        'root_folder_id': 'root',
        if (driver == 'GoogleDrive' || driver == 'Onedrive')
          'access_token': 'memory-only',
      };
      await storage.beforeExportSettings();
      expect(
        storage.accounts.single.authorization['token_updated_at'],
        version,
      );
      final renamed = await storage.save(saved.copyWith(name: 'Renamed'));
      expect(renamed.authorization['token_updated_at'], version);
      final store = storage.storeFor(saved.id);
      addTearDown(() => storage.release(store));
      rpc.onList = (_) async {
        rpc.values[saved.id] = grant('rotated');
        return const {'data': {}};
      };
      await store.list('/');
      final completedAt = DateTime.now().millisecondsSinceEpoch;
      final snapshot = (await storage.beforeExportSettings()).single;
      final rotated = StorageAccount.fromJson(snapshot);
      final newer = rotated.authorization['token_updated_at'] as int;
      expect(newer, greaterThan(version));
      expect(
        newer,
        lessThanOrEqualTo(completedAt > version ? completedAt : version + 1),
      );
      expect(rotated.authorization, {
        ...grant('rotated'),
        'token_updated_at': newer,
      });
      expect(await storage.beforeExportSettings(), [snapshot]);
      await storage.mergeImportedSettings([saved.toJson()]);
      expect(storage.accounts.single.authorization, rotated.authorization);
      final edited = await storage.save(
        storage.accounts.single.copyWith(authorization: grant('edited')),
      );
      expect(edited.authorization['token_updated_at'], greaterThan(newer));
      expect(rpc.values[saved.id], grant('edited'));
    });
  }

  test('导入百度新授权后重启，首次操作先写回并保留注册时轮换的凭据', () async {
    const old = StorageAccount(
      id: 'z-old',
      backend: StorageBackend.openlist,
      driver: 'BaiduNetdisk',
      name: 'Drive',
      authorization: {
        'refresh_token': 'old',
        'AccessToken': 'old-access',
        'token_updated_at': 1,
      },
    );
    final incoming = old.copyWith(
      id: 'a-current',
      authorization: {'refresh_token': 'new', 'token_updated_at': 2},
    );
    const rotated = {'refresh_token': 'rotated', 'AccessToken': 'fresh-access'};
    late final _MergeRpc rpc;
    final observed = <Map<String, dynamic>?>[];
    rpc =
        _MergeRpc(
            onList: (request) async {
              observed.add(rpc.values[request['accountId']]);
              return const {'data': {}};
            },
          )
          ..values.addAll({
            old.id: {'refresh_token': 'stale-alias'},
            incoming.id: {'refresh_token': 'stale-mount'},
          })
          ..onSave = (id, addition) => rotated;
    appdata.settings[remoteStorageAccountsSetting] = [old.toJson()];
    await storage.mergeImportedSettings([incoming.toJson()]);
    await appdata.loadDataForTesting(dataDir.path);
    storage.dispose();
    storage = RemoteStorageAccounts()
      ..configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    expect(await storage.beforeExportSettings(), [incoming.toJson()]);
    expect(rpc.calls.map((entry) => entry.$1), isNot(contains('saveAccount')));
    final store = storage.storeFor(incoming.id);
    addTearDown(() => storage.release(store));
    await store.list('/');
    final saved = rpc.calls
        .singleWhere((entry) => entry.$1 == 'saveAccount')
        .$2;
    expect(saved['addition'], {'refresh_token': 'new', 'AccessToken': ''});
    expect(rpc.values, {incoming.id: rotated});
    expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
    final actual = storage.accounts.single.authorization;
    expect(actual['token_updated_at'], greaterThan(2));
    expect(actual['refresh_token'], 'rotated');
    expect(actual['AccessToken'], 'fresh-access');
    rpc.calls.clear();
    await store.list('/again');
    expect(observed, [rotated, rotated]);
    expect(rpc.calls.map((entry) => entry.$1), isNot(contains('accounts')));
    await appdata.loadDataForTesting(dataDir.path);
    expect(storage.accounts.single.authorization, actual);
  });

  test('百度旧版授权收到明确空令牌错误后，换用无时间戳的不同授权恢复', () async {
    const local = StorageAccount(
      id: 'legacy',
      backend: StorageBackend.openlist,
      driver: 'BaiduNetdisk',
      name: 'Drive',
      authorization: {'refresh_token': 'expired'},
    );
    final replacement = local.copyWith(
      authorization: {'refresh_token': 'replacement'},
    );
    late final _MergeRpc rpc;
    rpc = _MergeRpc(
      onList: (request) async {
        if (rpc.values[local.id]?['refresh_token'] != 'replacement') {
          return const {
            'error': {
              'code': 'operation_failed',
              'message':
                  'failed init storage: empty token returned from official API, a wrong refresh token may have been used',
            },
          };
        }
        return const {
          'data': {
            'entries': [
              {'name': 'restored'},
            ],
          },
        };
      },
    )..values[local.id] = local.authorization;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    final store = storage.storeFor(local.id);
    addTearDown(() => storage.release(store));
    await expectLater(store.list('/'), throwsA(isA<RemoteStorageException>()));
    expect(storage.accounts.single.status, StorageAuthorizationStatus.invalid);
    expect(storage.accounts.single.authorization, local.authorization);
    await storage.mergeImportedSettings([replacement.toJson()]);
    expect((await store.list('/')).single.name, 'restored');
    expect(storage.accounts.single.toJson(), replacement.toJson());
    expect(rpc.calls.where((call) => call.$1 == 'list'), hasLength(2));
  });

  test('导入前的内核快照和旧操作错误迟到时不覆盖已注册的新授权', () async {
    const old = StorageAccount(
      id: 'same',
      backend: StorageBackend.openlist,
      driver: 'BaiduNetdisk',
      name: 'Drive',
      authorization: {'refresh_token': 'old', 'token_updated_at': 1},
    );
    final newer = old.copyWith(
      authorization: {'refresh_token': 'new', 'token_updated_at': 2},
    );
    final reading = Completer<void>();
    final releaseRead = Completer<void>();
    final listing = Completer<void>();
    final releaseList = Completer<void>();
    final rpc = _MergeRpc(
      onList: (request) async {
        if (request['path'] == '/old/') {
          listing.complete();
          await releaseList.future;
          return const {
            'error': {
              'code': 'operation_failed',
              'message':
                  'failed init storage: empty token returned from official API, a wrong refresh token may have been used',
            },
          };
        }
        return const {'data': {}};
      },
    )..values[old.id] = {'refresh_token': 'old'};
    appdata.settings[remoteStorageAccountsSetting] = [old.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    final store = storage.storeFor(old.id);
    addTearDown(() => storage.release(store));
    final result = expectLater(
      store.list('/old'),
      throwsA(
        isA<RemoteStorageException>().having(
          (error) => error.isAuthorizationFailure,
          '授权失效',
          true,
        ),
      ),
    );
    const timeout = Duration(seconds: 3);
    try {
      await listing.future.timeout(timeout);
      rpc.beforeReturningAccounts = () {
        reading.complete();
        return releaseRead.future;
      };
      final export = storage.beforeExportSettings();
      await reading.future.timeout(timeout);
      await storage.mergeImportedSettings([newer.toJson()]);
      await store.list('/new').timeout(timeout);
      expect(rpc.values[old.id], {'refresh_token': 'new', 'AccessToken': ''});
      releaseList.complete();
      await result;
      releaseRead.complete();
      expect(await export.timeout(timeout), [newer.toJson()]);
      expect(storage.accounts.single.toJson(), newer.toJson());
    } finally {
      if (!releaseRead.isCompleted) releaseRead.complete();
      if (!releaseList.isCompleted) releaseList.complete();
    }
  });

  test('旧挂载读回失败保留待注册状态，下次导入可恢复并实际使用新授权', () async {
    const old = StorageAccount(
      id: 'same',
      backend: StorageBackend.openlist,
      driver: 'Onedrive',
      name: 'Drive',
      authorization: {'refresh_token': 'old'},
    );
    final imported = old.copyWith(
      authorization: {'refresh_token': 'updated', 'token_updated_at': 2},
    );
    final rpc = _MergeRpc()
      ..values[old.id] = old.authorization
      ..onSave = (id, addition) => old.authorization;
    appdata.settings[remoteStorageAccountsSetting] = [old.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.mergeImportedSettings([imported.toJson()]);
    final store = storage.storeFor(old.id);
    addTearDown(() => storage.release(store));
    await expectLater(store.list('/'), throwsA(isA<RemoteStorageException>()));
    expect(rpc.calls.map((call) => call.$1), isNot(contains('list')));
    expect(await storage.beforeExportSettings(), [imported.toJson()]);
    expect(
      appdata.settings[appdataPendingOpenListAccountsKey],
      contains(old.id),
    );
    rpc.onSave = null;
    final fresh = old.copyWith(
      authorization: {'refresh_token': 'fresh', 'token_updated_at': 3},
    );
    await storage.mergeImportedSettings([fresh.toJson()]);
    await store.list('/');
    expect(rpc.values[old.id], {'refresh_token': 'fresh'});
    expect(storage.accounts.single.toJson(), fresh.toJson());
  });

  test('编辑期间发生轮换，旧草稿不能覆盖，按最新授权改名不重新挂载', () async {
    final local = _account.copyWith(
      authorization: {'refresh_token': 'A', 'token_updated_at': 10},
    );
    final rpc = _MergeRpc()..values[local.id] = {'refresh_token': 'A'};
    rpc.onList = (_) async {
      rpc.values[local.id] = {'refresh_token': 'B'};
      return const {'data': {}};
    };
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    final store = storage.storeFor(local.id);
    addTearDown(() => storage.release(store));
    await store.list('/');
    await expectLater(
      storage.save(local.copyWith(authorization: {'refresh_token': 'draft'})),
      throwsA(
        isA<RemoteStorageException>().having(
          (error) => error.code,
          '错误类型',
          'cancelled',
        ),
      ),
    );
    final current = storage.accounts.single;
    expect(current.authorization['refresh_token'], 'B');
    final renamed = await storage.save(current.copyWith(name: 'Renamed'));
    expect(renamed.toJson(), current.copyWith(name: 'Renamed').toJson());
    expect(rpc.calls.map((call) => call.$1), isNot(contains('saveAccount')));
  });

  test('同 ID 的夸克升级只在首次使用时写入新 Cookie', () async {
    const local = StorageAccount(
      id: 'q',
      backend: StorageBackend.openlist,
      driver: 'QuarkOpen',
      name: 'Account',
      authorization: {'refresh_token': 'old'},
    );
    const upgraded = StorageAccount(
      id: 'q',
      backend: StorageBackend.openlist,
      driver: 'Quark',
      name: 'Account',
      authorization: {'cookie': 'session=fake'},
    );
    final rpc = _MergeRpc()..values[local.id] = local.authorization;
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.mergeImportedSettings([upgraded.toJson()]);
    expect(rpc.values[local.id], local.authorization);
    final store = storage.storeFor(local.id);
    addTearDown(() => storage.release(store));
    await store.list('/');
    expect(rpc.values[local.id], upgraded.authorization);
    expect(storage.accounts.single.toJson(), upgraded.toJson());
  });

  test('后续缓存访问不能把早先的轮换提到手机新授权之后', () async {
    final rpc = _MergeRpc()..values[_account.id] = _account.authorization;
    appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    final store = storage.storeFor(_account.id);
    addTearDown(() => storage.release(store));
    rpc.onList = (_) async {
      rpc.values[_account.id] = {'refresh_token': 'B'};
      return const {'data': {}};
    };
    await store.list('/first');
    final phoneTime = DateTime.now().millisecondsSinceEpoch + 1;
    final phone = _account.copyWith(
      authorization: {'refresh_token': 'C', 'token_updated_at': phoneTime},
    );
    // 等到下一次请求的时间严格晚于手机版本，不依赖 RPC 的执行耗时。
    await Future.doWhile(() async {
      await Future<void>.delayed(Duration.zero);
      return DateTime.now().millisecondsSinceEpoch <= phoneTime;
    }).timeout(const Duration(seconds: 3));
    rpc.onList = null;
    await store.list('/cached');
    expect(rpc.calls.where((e) => e.$1 == 'accounts'), hasLength(1));
    await storage.beforeExportSettings();
    expect(
      storage.accounts.single.authorization['token_updated_at'],
      lessThan(phoneTime),
    );
    await storage.mergeImportedSettings([phone.toJson()]);
    expect(storage.accounts.single.toJson(), phone.toJson());
  });

  for (final early in [true, false]) {
    test('并发导出按查询开始时的批次确认轮换，提前读到新令牌=$early', () async {
      final started = Completer<void>();
      final finish = Completer<void>();
      final snapshotTaken = Completer<void>();
      final releaseSnapshot = Completer<void>();
      final rpc = _MergeRpc()..values[_account.id] = _account.authorization;
      appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      final store = storage.storeFor(_account.id);
      addTearDown(() => storage.release(store));
      rpc.onList = (_) async {
        if (early) rpc.values[_account.id] = {'refresh_token': 'B'};
        started.complete();
        await finish.future;
        if (!early) rpc.values[_account.id] = {'refresh_token': 'B'};
        return const {'data': {}};
      };
      const limit = Duration(seconds: 3);
      final listing = store.list('/');
      try {
        await started.future.timeout(limit);
        final upper = DateTime.now().millisecondsSinceEpoch;
        rpc.beforeReturningAccounts = () {
          snapshotTaken.complete();
          return releaseSnapshot.future;
        };
        final query = storage.beforeExportSettings();
        await snapshotTaken.future.timeout(limit);
        if (!early) {
          finish.complete();
          await listing.timeout(limit);
        }
        releaseSnapshot.complete();
        final snapshot = StorageAccount.fromJson(
          (await query.timeout(limit)).single,
        );
        if (early) {
          expect(snapshot.authorization['refresh_token'], 'B');
          expect(
            snapshot.authorization['token_updated_at'],
            inInclusiveRange(1, upper),
          );
          finish.complete();
          await listing.timeout(limit);
        } else {
          expect(snapshot.toJson(), _account.toJson());
        }
        await storage.beforeExportSettings();
        final current = storage.accounts.single;
        expect(current.authorization['refresh_token'], 'B');
        expect(
          current.authorization['token_updated_at'],
          inInclusiveRange(1, upper),
        );
        if (early) expect(current.toJson(), snapshot.toJson());
      } finally {
        if (!finish.isCompleted) finish.complete();
        if (!releaseSnapshot.isCompleted) releaseSnapshot.complete();
        await listing.timeout(limit);
      }
    });
  }

  test('冷启动发现先前轮换时保留旧版本下界，导入较新授权后不回退', () async {
    final local = _account.copyWith(
      authorization: {'refresh_token': 'A', 'token_updated_at': 10},
    );
    final phone = _account.copyWith(
      authorization: {'refresh_token': 'C', 'token_updated_at': 20},
    );
    final rpc = _MergeRpc()..values[local.id] = {'refresh_token': 'B'};
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    await storage.beforeExportSettings();
    expect(storage.accounts.single.authorization, {
      'refresh_token': 'B',
      'token_updated_at': 10,
    });
    await storage.mergeImportedSettings([phone.toJson()]);
    final store = storage.storeFor(local.id);
    addTearDown(() => storage.release(store));
    await store.list('/');
    expect(rpc.values[local.id], {'refresh_token': 'C'});
    expect(await storage.beforeExportSettings(), [phone.toJson()]);
  });

  for (final missing in [false, true]) {
    test('注册已轮换后重启先确认新授权，保留未确认的别名，缺少 ID=$missing', () async {
      final local = _account.copyWith(
        id: 'z',
        authorization: {'refresh_token': 'alias-secret'},
      );
      final restored = _account.copyWith(
        id: 'a',
        authorization: {
          'refresh_token': 'requested-secret',
          'token_updated_at': 10,
        },
      );
      final rpc = _MergeRpc()..values[local.id] = local.authorization;
      rpc.onSave = (_, addition) {
        if (missing) rpc.omitNextRead = true;
        return {'refresh_token': 'rotated-secret'};
      };
      if (!missing) {
        rpc.saveError = {'code': 'operation_failed', 'message': 'uinfo failed'};
      }
      appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      await storage.mergeImportedSettings([restored.toJson()]);
      final first = storage.storeFor(restored.id);
      await expectLater(
        first.list('/'),
        throwsA(
          isA<RemoteStorageException>().having(
            (error) => error.message,
            '原始错误',
            missing ? 'Storage authorization was not updated' : 'uinfo failed',
          ),
        ),
      );
      storage.release(first);
      expect(rpc.values, contains(local.id));
      expect(rpc.calls.map((e) => e.$1), isNot(contains('list')));
      await appdata.loadDataForTesting(dataDir.path);
      final pending =
          appdata.settings[appdataPendingOpenListAccountsKey] as Map;
      expect(pending[restored.id]['aliases'], [local.id]);
      expect(jsonEncode(pending), isNot(contains('-secret')));
      storage.dispose();
      storage = RemoteStorageAccounts()
        ..configureOpenList(rpc, dataDir: dataDir.path);
      final next = storage.storeFor(restored.id);
      addTearDown(() => storage.release(next));
      await next.list('/');
      expect(rpc.calls.where((e) => e.$1 == 'saveAccount'), hasLength(1));
      expect(rpc.values, {
        restored.id: {'refresh_token': 'rotated-secret'},
      });
      expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
      expect(
        storage.accounts.single.authorization['token_updated_at'],
        greaterThan(10),
      );
      expect(
        storage.accounts.single.authorization['refresh_token'],
        'rotated-secret',
      );
    });
  }

  for (final disabled in [false, true]) {
    test('失败挂载已经保存 B，必须使用 B 重新挂载并确认可用，禁用=$disabled', () async {
      final rpc = _MergeRpc();
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      final requests = <String>[];
      rpc.onSave = (id, auth) {
        requests.add(auth['refresh_token'] as String);
        rpc.statuses[id] = disabled ? 'work' : 'uinfo failed';
        if (disabled) rpc.disabled.add(id);
        return {'refresh_token': 'B'};
      };
      rpc.saveError = {
        'code': 'operation_failed',
        'message': 'original failure',
      };
      final failed = await storage.save(
        _account.copyWith(id: '', authorization: {'refresh_token': 'A'}),
      );
      expect(failed.statusMessage, 'original failure');
      final store = storage.storeFor(failed.id);
      addTearDown(() => storage.release(store));
      rpc.saveError = null;
      await expectLater(
        store.list('/'),
        throwsA(isA<RemoteStorageException>()),
      );
      expect(requests, ['A', 'B']);
      expect(storage.openListBinding(failed.id).retry, isTrue);
      expect(
        appdata.settings[appdataPendingOpenListAccountsKey],
        contains(failed.id),
      );
      expect(storage.accounts.single.authorization['refresh_token'], 'B');
      expect(rpc.calls.map((e) => e.$1), isNot(contains('list')));
      rpc.onSave = (id, auth) {
        requests.add(auth['refresh_token'] as String);
        rpc.statuses[id] = 'work';
        rpc.disabled.remove(id);
        return auth;
      };
      await store.list('/');
      expect(requests, ['A', 'B', 'B']);
      expect(storage.openListBinding(failed.id).retry, isFalse);
      expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
      expect(storage.accounts.single.statusMessage, isNull);
      expect(
        storage.accounts.single.authorization.keys,
        unorderedEquals(['refresh_token', 'token_updated_at']),
      );
    });
  }

  for (final replaced in [false, true]) {
    test('旧 ID 已轮换，规范 ID 迁移失败后重启不重放原令牌，已换新授权=$replaced', () async {
      final first = _account.copyWith(
        id: 'z',
        authorization: {'refresh_token': 'A', 'token_updated_at': 20},
      );
      final other = _account.copyWith(
        id: 'a',
        authorization: {
          'refresh_token': replaced ? 'C' : 'older',
          'token_updated_at': replaced ? 30 : 10,
        },
      );
      final rpc = _MergeRpc();
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      final writes = <(String, String)>[];
      rpc.onSave = (id, auth) {
        writes.add((id, auth['refresh_token'] as String));
        rpc.statuses[id] = 'uinfo failed';
        return id == 'z' ? {'refresh_token': 'B'} : auth;
      };
      rpc.saveError = {'code': 'operation_failed', 'message': 'uinfo failed'};
      await storage.mergeImportedSettings([first.toJson()]);
      Future<void> failedList(String id) async {
        final store = storage.storeFor(id);
        try {
          await expectLater(
            store.list('/'),
            throwsA(
              isA<RemoteStorageException>().having(
                (e) => e.message,
                '原始错误',
                'uinfo failed',
              ),
            ),
          );
        } finally {
          storage.release(store);
        }
      }

      await failedList('z');
      await storage.mergeImportedSettings([other.toJson()]);
      Future<void> restart() async {
        await appdata.loadDataForTesting(dataDir.path);
        storage.dispose();
        storage = RemoteStorageAccounts()
          ..configureOpenList(rpc, dataDir: dataDir.path);
      }

      await restart();
      final expected = replaced ? 'C' : 'B';
      await failedList('a');
      expect(writes, [('z', 'A'), ('a', expected)]);
      expect(rpc.values, contains('z'));
      expect(rpc.calls.map((e) => e.$1), isNot(contains('list')));
      expect(storage.accounts.single.authorization['refresh_token'], expected);
      await restart();
      rpc.saveError = null;
      rpc.onSave = (id, auth) {
        writes.add((id, auth['refresh_token'] as String));
        rpc.statuses[id] = 'work';
        return auth;
      };
      final store = storage.storeFor('a');
      addTearDown(() => storage.release(store));
      await store.list('/');
      expect(writes, [('z', 'A'), ('a', expected), ('a', expected)]);
      expect(rpc.values, {
        'a': {'refresh_token': expected},
      });
      expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
      expect(storage.accounts.single.authorization['refresh_token'], expected);
      expect(
        storage.accounts.single.authorization['token_updated_at'],
        replaced ? equals(30) : greaterThan(20),
      );
    });
  }

  test('纯改名保留最新授权，返回结果区分上次失败和本次保存失败', () async {
    const previous = StorageAccount(
      id: 'drive',
      backend: StorageBackend.openlist,
      driver: 'BaiduNetdisk',
      name: 'Drive',
      authorization: {'refresh_token': 'latest', 'token_updated_at': 1},
      statusMessage: 'past error',
    );
    final rpc = _MergeRpc()..values[previous.id] = {'refresh_token': 'latest'};
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    appdata.settings[remoteStorageAccountsSetting] = [previous.toJson()];
    final renamed = await storage.save(
      previous.copyWith(name: 'Renamed', clearStatusMessage: true),
    );
    expect(renamed.statusMessage, isNull);
    expect(renamed.authorization, previous.authorization);
    expect(rpc.calls.map((call) => call.$1), isNot(contains('saveAccount')));
    rpc.saveError = {'code': 'operation_failed', 'message': 'new failure'};
    final failed = await storage.save(
      renamed.copyWith(authorization: {'refresh_token': 'changed'}),
    );
    expect(failed.statusMessage, 'new failure');
  });

  test('百度复用旧驱动时显式清空访问令牌，拒绝旧别名混入写后结果', () async {
    const local = StorageAccount(
      id: 'z',
      backend: StorageBackend.openlist,
      driver: 'BaiduNetdisk',
      name: 'Drive',
      authorization: {'refresh_token': 'old', 'AccessToken': 'alias-access'},
    );
    final restored = local.copyWith(
      id: 'a',
      authorization: {'refresh_token': 'new', 'token_updated_at': 10},
    );
    final rpc = _MergeRpc()
      ..values[local.id] = local.authorization
      ..values[restored.id] = {
        'refresh_token': 'stale',
        'AccessToken': 'stale-access',
      };
    rpc.onSave = (id, addition) => {
      ...?rpc.values[id],
      ...addition,
      'AccessToken': 'alias-access',
    };
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    await storage.mergeImportedSettings([restored.toJson()]);
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    final store = storage.storeFor(restored.id);
    addTearDown(() => storage.release(store));
    await expectLater(store.list('/'), throwsA(isA<RemoteStorageException>()));
    expect(rpc.calls.singleWhere((e) => e.$1 == 'saveAccount').$2['addition'], {
      'refresh_token': 'new',
      'AccessToken': '',
    });
    expect(storage.accounts.single.toJson(), restored.toJson());
    expect(rpc.values, contains(local.id));
    rpc.onSave = (id, addition) => {...?rpc.values[id], ...addition};
    await store.list('/');
    expect(rpc.values, {
      restored.id: {'refresh_token': 'new', 'AccessToken': ''},
    });
    expect(storage.accounts.single.toJson(), restored.toJson());
  });

  test('失败的保存经下次使用确认后清除重试状态并继续导出后续轮换', () async {
    final rpc = _MergeRpc()
      ..saveError = {'code': 'operation_failed', 'message': 'uinfo failed'}
      ..onSave = (_, addition) => {'refresh_token': 'rotated'};
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    final failed = await storage.save(_account.copyWith(id: ''));
    expect(failed.statusMessage, 'uinfo failed');
    expect(storage.openListBinding(failed.id).retry, isTrue);
    final store = storage.storeFor(failed.id);
    addTearDown(() => storage.release(store));
    rpc.onList = (_) async {
      rpc.values[failed.id] = {'refresh_token': 'later'};
      return const {'data': {}};
    };
    await store.list('/');
    expect(storage.openListBinding(failed.id).retry, isFalse);
    expect(storage.accounts.single.authorization['refresh_token'], 'rotated');
    await storage.beforeExportSettings();
    expect(storage.accounts.single.authorization['refresh_token'], 'later');
  });

  for (final reverse in [false, true]) {
    test('原账号改名后新账号复用旧名称，账号和库引用不串，反序=$reverse', () async {
      final a = _account.copyWith(
        id: 'a',
        authorization: {'refresh_token': 'A', 'token_updated_at': 2},
      );
      final renamed = a.copyWith(
        name: 'Personal',
        authorization: {'refresh_token': 'old', 'token_updated_at': 1},
      );
      final b = a.copyWith(
        id: 'b',
        authorization: {'refresh_token': 'B', 'token_updated_at': 3},
      );
      appdata.settings[remoteStorageAccountsSetting] = [a.toJson()];
      appdata.settings['syncRemoteLocation'] = {
        'accountId': 'a',
        'directory': '/sync/',
      };
      appdata.settings[remoteLibrariesSetting] = [
        for (final id in ['a', 'b']) {'id': id, 'accountId': id},
      ];
      await storage.mergeImportedSettings(
        (reverse ? [renamed, b] : [b, renamed])
            .map((item) => item.toJson())
            .toList(),
      );
      expect(storage.accounts, hasLength(2));
      expect(
        storage.account('a')!.toJson(),
        a.copyWith(name: 'Personal').toJson(),
      );
      expect(storage.account('b')!.toJson(), b.toJson());
      expect(storage.libraries.map((item) => item.accountId), ['a', 'b']);
      expect(appdata.settings['syncRemoteLocation']['accountId'], 'a');
    });
  }

  test('恢复后的账号在首次使用时应用最新授权并清理旧挂载', () async {
    const local = StorageAccount(
      id: 'z-local',
      backend: StorageBackend.openlist,
      driver: '123 Open',
      name: '123 Drive',
      authorization: {'refresh_token': 'local', 'token_updated_at': 1},
    );
    final incoming = local.copyWith(
      id: 'a-remote',
      authorization: {'refresh_token': 'remote', 'token_updated_at': 2},
    );
    final rotated = {'refresh_token': 'rotated', 'token_updated_at': 3};
    final rpc = _MergeRpc()..values[local.id] = rotated;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    appdata.settings[remoteStorageAccountsSetting] = [incoming.toJson()];
    await storage.mergeImportedSettings(
      [incoming.toJson()],
      localBeforeImport: [local],
    );
    expect(storage.accounts.single.id, incoming.id);
    expect(storage.accounts.single.authorization, incoming.authorization);
    expect(rpc.values, {local.id: rotated});

    await appdata.loadDataForTesting(dataDir.path);
    expect(await storage.storeFor(incoming.id).list('/'), isEmpty);
    expect(rpc.values, {incoming.id: rotated});
    expect(storage.accounts.single.authorization, rotated);
  });

  test(
    'replacing QuarkOpen keeps account references and requires the same provider',
    () async {
      const previous = StorageAccount(
        id: 'quark',
        backend: StorageBackend.openlist,
        driver: 'QuarkOpen',
        name: 'Quark',
        authorization: {'refresh_token': 'old'},
      );
      await storage.save(previous);
      appdata.settings['syncRemoteLocation'] = {
        'accountId': previous.id,
        'directory': '/Comics/',
      };
      final replacement = StorageAccount(
        id: previous.id,
        backend: previous.backend,
        driver: 'Quark',
        name: previous.name,
        authorization: const {'cookie': '__pus=session; __puus=secret'},
      );
      await storage.save(replacement);
      expect(storage.accounts.single.toJson(), replacement.toJson());
      expect(appdata.settings['syncRemoteLocation']['accountId'], previous.id);
      await expectLater(storage.save(previous), throwsArgumentError);
      expect(storage.accounts.single.driver, 'Quark');
    },
  );

  test(
    'legacy WebDAV locations reuse accounts and preserve remote paths',
    () async {
      const account = StorageAccount(
        id: 'shared-webdav',
        backend: StorageBackend.webdav,
        driver: 'webdav',
        name: 'Shared WebDAV',
        authorization: {
          'url': 'https://example.com/dav',
          'user': 'user',
          'password': 'password',
        },
      );
      await storage.save(account);
      for (final key in ['webdav', 'backupWebdav']) {
        appdata.settings[key] = [
          'https://example.com/dav/',
          ' user ',
          'password',
        ];
      }
      appdata.settings['backupWebdavPath'] = '/漫画 100%/CBZ/';
      await storage.migrateLegacyWebDavLocations();
      expect(storage.accounts.single.toJson(), account.toJson());
      expect(appdata.settings['syncRemoteLocation'], {
        'accountId': account.id,
        'directory': '/VeneraPlus/',
      });
      expect(appdata.settings['backupRemoteLocation'], {
        'accountId': account.id,
        'directory': '/漫画 100%/CBZ/',
      });
      await storage.migrateLegacyWebDavLocations();
      await appdata.loadDataForTesting(dataDir.path);
      expect(storage.accounts.single.toJson(), account.toJson());
      expect(
        appdata.settings['backupRemoteLocation']['directory'],
        '/漫画 100%/CBZ/',
      );
      await storage.remove(account.id);
      await storage.migrateLegacyWebDavLocations();
      expect(storage.accounts, isEmpty);
      expect(appdata.settings['webdav'], isEmpty);
      expect(appdata.settings['backupWebdav'], isEmpty);
    },
  );

  test(
    'legacy migration keeps distinct credentials and explicit destinations',
    () async {
      appdata.settings['webdav'] = ['https://example.com/dav', 'user', 'one'];
      appdata.settings['backupWebdav'] = [
        'https://example.com/dav',
        'user',
        'two',
      ];
      await storage.migrateLegacyWebDavLocations();
      expect(storage.accounts, hasLength(2));
      final syncAccountId = appdata.settings['syncRemoteLocation']['accountId'];
      expect(storage.account(syncAccountId)?.name, 'WebDAV同步');
      final destination = Map<String, dynamic>.from(
        appdata.settings['syncRemoteLocation'],
      );
      appdata.settings['webdav'] = ['https://other.example.com', 'new', 'new'];
      await storage.migrateLegacyWebDavLocations();
      expect(storage.accounts, hasLength(2));
      expect(appdata.settings['syncRemoteLocation'], destination);
    },
  );

  for (final sharedCredentials in [false, true]) {
    test(
      'legacy library and sync get distinct names, shared=$sharedCredentials',
      () async {
        appdata.settings['webdavComicLibrary'] = [
          'https://example.com/dav',
          'user',
          'library-password',
        ];
        appdata.settings['webdavComicLibraryPath'] = '/漫画/';
        appdata.settings['webdav'] = [
          'https://example.com/dav',
          'user',
          sharedCredentials ? 'library-password' : 'sync-password',
        ];

        await RemoteComicLibraryRegistry.migrateLegacyRemoteLibrary();
        await storage.migrateLegacyWebDavLocations();

        final library = storage.libraries.single;
        final sync = RemoteLocation.fromJson(
          appdata.settings['syncRemoteLocation'],
        );
        expect(storage.accounts, hasLength(2));
        expect(storage.account(library.accountId)?.name, 'WebDAV漫画库');
        expect(storage.account(sync.accountId)?.name, 'WebDAV同步');
        expect(sync.accountId, isNot(library.accountId));
        expect(library.directories, ['/漫画/']);
        expect(sync.directory, '/VeneraPlus/');
        final before = storage.accounts.map((a) => a.toJson()).toList();
        await RemoteComicLibraryRegistry.migrateLegacyRemoteLibrary();
        await storage.migrateLegacyWebDavLocations();
        await appdata.loadDataForTesting(dataDir.path);
        expect(storage.accounts.map((a) => a.toJson()).toList(), before);
      },
    );
  }

  test(
    'repairs a missing sync account from retained legacy credentials',
    () async {
      appdata.settings['legacyWebDavAccountNamesMigrated'] = true;
      appdata.settings['webdav'] = ['https://example.com/dav', 'user', 'pass'];
      final location = {
        'accountId': 'lost-sync',
        'directory': '/Existing sync/',
      };
      appdata.settings['syncRemoteLocation'] = location;

      await storage.migrateLegacyWebDavLocations();

      expect(appdata.settings['syncRemoteLocation'], location);
      expect(storage.account('lost-sync')?.authorization, {
        'url': 'https://example.com/dav',
        'user': 'user',
        'password': 'pass',
      });
      expect(storage.account('lost-sync')?.name, 'WebDAV同步');
    },
  );

  test(
    'repairs previously migrated shared account without changing library ids',
    () async {
      const account = StorageAccount(
        id: 'legacy-library-account',
        backend: StorageBackend.webdav,
        driver: 'webdav',
        name: 'WebDAV',
        authorization: {
          'url': 'https://example.com/dav',
          'user': 'user',
          'password': 'pass',
        },
        status: StorageAuthorizationStatus.invalid,
        statusMessage: 'Existing authorization error',
      );
      await storage.save(account);
      final library = await storage.saveLibrary(
        RemoteLibrary(
          id: 'library',
          sourceKey: 'webdav_library',
          accountId: account.id,
          directories: ['/Comics/'],
          name: 'Library',
        ),
      );
      appdata.settings['syncRemoteLocation'] = {
        'accountId': account.id,
        'directory': '/Existing sync/',
      };

      await storage.migrateLegacyWebDavLocations();

      final sync = RemoteLocation.fromJson(
        appdata.settings['syncRemoteLocation'],
      );
      final syncAccount = storage.account(sync.accountId)!;
      expect(storage.libraries.single.toJson(), library.toJson());
      expect(storage.account(account.id)?.name, 'WebDAV漫画库');
      expect(syncAccount.name, 'WebDAV同步');
      expect(syncAccount.authorization, account.authorization);
      expect(syncAccount.status, account.status);
      expect(syncAccount.statusMessage, account.statusMessage);
      expect(sync.directory, '/Existing sync/');
      expect(sync.accountId, isNot(account.id));
      await storage.migrateLegacyWebDavLocations();
      expect(storage.accounts, hasLength(2));
      expect(
        appdata.settings['syncRemoteLocation']['accountId'],
        sync.accountId,
      );
    },
  );

  test(
    'repairs separate default names once and preserves user account names',
    () async {
      for (final (id, name) in [('sync', 'WebDAV'), ('custom', 'My WebDAV')]) {
        await storage.save(
          StorageAccount(
            id: id,
            backend: StorageBackend.webdav,
            driver: 'webdav',
            name: name,
            authorization: const {},
          ),
        );
      }
      appdata.settings['syncRemoteLocation'] = {
        'accountId': 'sync',
        'directory': '/sync/',
      };
      await storage.migrateLegacyWebDavLocations();
      expect(storage.account('sync')?.name, 'WebDAV同步');
      expect(storage.account('custom')?.name, 'My WebDAV');

      await storage.save(storage.account('sync')!.copyWith(name: 'WebDAV'));
      await storage.migrateLegacyWebDavLocations();
      expect(storage.account('sync')?.name, 'WebDAV');
    },
  );
}

const _account = StorageAccount(
  id: 'account',
  backend: StorageBackend.openlist,
  driver: 'GoogleDrive',
  name: 'Drive',
  authorization: {'refresh_token': 'refresh'},
);

class _RateLimitedRpc implements OpenListRpcClient {
  var operations = 0;
  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    if (method == 'list' || method == 'link' || method == 'readText') {
      operations++;
      return const {
        'error': {
          'code': 'operation_failed',
          'message': 'HTTP 429 Too Many Requests',
        },
      };
    }
    return const {'data': {}};
  }
}

class _CachedDirectoryRpc implements OpenListRpcClient {
  final files = ['已有.cbz'];
  final _cache = <String, List<Map<String, dynamic>>>{};

  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    if (method != 'list') return const {'data': {}};
    final directory = request['path'] as String;
    if (request['refresh'] == true || !_cache.containsKey(directory)) {
      _cache[directory] = [
        for (final name in files)
          {'name': name, 'path': '$directory$name', 'isDirectory': false},
      ];
    }
    return {
      'data': {'entries': _cache[directory]},
    };
  }
}

class _MergeRpc implements OpenListRpcClient {
  _MergeRpc({this.initializationGate, this.onList});

  final Future<void>? initializationGate;
  Future<Map<String, dynamic>> Function(Map<String, dynamic>)? onList;
  final values = <String, Map<String, dynamic>>{};
  final statuses = <String, String>{};
  final disabled = <String>{};
  Future<void> Function()? beforeReturningAccounts;
  Map<String, dynamic>? saveError;
  bool omitNextRead = false;
  Map<String, dynamic> Function(String, Map<String, dynamic>)? onSave;
  final calls = <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    calls.add((method, request));
    if (method == 'initialize') await initializationGate;
    final list = onList;
    if (method == 'list' && list != null) return list(request);
    if (method == 'accounts') {
      final snapshot = [
        if (!omitNextRead)
          for (final entry in values.entries)
            {
              'id': entry.key,
              'addition': entry.value,
              'status': ?statuses[entry.key],
              if (disabled.contains(entry.key)) 'disabled': true,
            },
      ];
      omitNextRead = false;
      final wait = beforeReturningAccounts;
      beforeReturningAccounts = null;
      if (wait != null) await wait();
      return {
        'data': {'accounts': snapshot},
      };
    }
    if (method == 'saveAccount') {
      final id = request['id'] as String;
      final addition = Map<String, dynamic>.from(request['addition'] as Map);
      values[id] = onSave?.call(id, addition) ?? addition;
      if (saveError case final error?) return {'error': error};
    } else if (method == 'deleteAccount') {
      values.remove(request['id']);
      statuses.remove(request['id']);
      disabled.remove(request['id']);
    }
    return const {'data': {}};
  }
}
