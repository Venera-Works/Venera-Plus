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

  const webdav = StorageAccount(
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

  test('仅账号和漫画库的真实编辑标记设置待传，刷新状态和重复保存不触发', () async {
    final events = <Set<String>>[];
    appdata.registerSyncDataRequestHandler(({Set<String>? domains}) {
      events.add(domains!);
    });
    addTearDown(() => appdata.registerSyncDataRequestHandler(null));
    events.clear();
    final saved = await storage.save(webdav);
    expect(events.single, {'setting'});
    events.clear();
    await storage.save(saved);
    await storage.updateStatus(
      saved.copyWith(
        status: StorageAuthorizationStatus.unknown,
        statusMessage: 'testing',
      ),
    );
    expect(events, isEmpty);
    final library = await storage.saveLibrary(
      const RemoteLibrary(
        id: 'lib',
        sourceKey: 'src',
        accountId: 'shared-webdav',
        directories: ['/Books/'],
        name: 'Books',
      ),
    );
    expect(events.single, {'setting'});
    events.clear();
    await storage.saveLibrary(library);
    expect(events, isEmpty);
    await storage.removeLibrary(library.id);
    await storage.removeLibrary(library.id);
    expect(events.single, {'setting'});
    events.clear();
    await storage.remove(saved.id);
    expect(events.single, {'setting'});
    expect(storage.accounts, isEmpty);
    expect(storage.libraries, isEmpty);

    events.clear();
    appdata.implicitData[appdataSyncExcludedDomainsKey] = ['setting'];
    await storage.save(webdav);
    await storage.saveLibrary(library);
    await storage.removeLibrary(library.id);
    await storage.remove(webdav.id);
    expect(events, isEmpty);
  });

  test('跨端合并不把同名异端点的 WebDAV 目录绑定到正在使用的同步账号', () async {
    appdata.settings[remoteStorageAccountsSetting] = [webdav.toJson()];
    final location = const RemoteLocation(
      accountId: 'shared-webdav',
      directory: '/Sync/',
    ).toJson();
    appdata.settings['syncRemoteLocation'] = location;
    final other = webdav.copyWith(
      id: 'remote',
      authorization: {...webdav.authorization, 'url': 'https://other.test/dav'},
    );
    final aliases = <String, String>{};
    await storage.mergeImportedSettings(
      [other.toJson()],
      idAliases: aliases,
      preserveSyncAccountId: true,
    );
    expect(aliases[other.id], isNot(webdav.id));
    expect(storage.account(webdav.id)!.authorization, webdav.authorization);
    expect(appdata.settings['syncRemoteLocation'], location);
  });

  for (final rename in [false, true]) {
    test('账号导入落盘失败撤销退役，仅允许新建连接，改 ID=$rename', () async {
      final local = _account.copyWith(id: 'z');
      appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
      final rpc = _MergeRpc()..values['z'] = local.authorization;
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      await storage.ensureInitialized();
      final old = storage.storeFor('z');
      final inaccessible = Directory('${dataDir.path}/blocked')..createSync();
      final io = Zone.current;
      await expectLater(
        IOOverrides.runZoned(
          () => storage.mergeImportedSettings([
            if (rename) local.copyWith(id: 'a').toJson(),
          ]),
          createFile: (path) => io.run(
            () => File(
              path.endsWith('appdata.json.tmp') ? inaccessible.path : path,
            ),
          ),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(storage.accounts.single.id, 'z');
      await expectLater(old.list('/'), cancelled);
      final fresh = storage.storeFor('z');
      addTearDown(() => storage.release(fresh));
      await fresh.list('/');
      expect(rpc.calls.where((c) => c.$1 == 'list'), hasLength(1));
      expect(rpc.values.keys, ['z']);
    });
  }

  for (final code in ['auth_service_error', 'rate_limited']) {
    test('本机兑换观察与 $code 结清共享 ID，不误阻止后续读取', () async {
      final rpc = _MergeRpc()
        ..protocol = true
        ..revision = 1
        ..values[_account.id] = _account.authorization;
      appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      await storage.ensureInitialized();
      rpc.unconfirmed = true;
      rpc.exchange = 'attempt';
      rpc.refreshFields = {
        'auth_state': 'unknown',
        'refresh_error_code': 'auth_refresh_uncertain',
      };
      final observing = (await storage.beforeExportSettings()).single;
      expect(observing['auth_unconfirmed'], true);
      expect(observing['auth_exchange_id'], 'attempt');
      rpc.unconfirmed = false;
      rpc.refreshFields = {};
      expect(
        (await storage.beforeExportSettings()).single['auth_unconfirmed'],
        true,
      );
      rpc.settled = true;
      rpc.refreshFields = {'auth_state': 'unknown', 'refresh_error_code': code};
      final settled = (await storage.beforeExportSettings()).single;
      expect(settled.containsKey('auth_unconfirmed'), isFalse);
      expect(settled['auth_exchange_settled'], true);
      final store = storage.storeFor(_account.id);
      addTearDown(() => storage.release(store));
      await store.list('/');
      expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), isEmpty);
    });
  }

  test('外部未确认覆盖同凭据的旧 ready，只有相同兑换结清才解除', () async {
    final rpc = _MergeRpc()
      ..protocol = true
      ..revision = 1
      ..values[_account.id] = _account.authorization;
    appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    final store = storage.storeFor(_account.id);
    addTearDown(() => storage.release(store));
    final pending = _account.copyWith(
      authUnconfirmed: true,
      authExchangeId: 'external',
    );
    await storage.mergeImportedSettings([pending.toJson()]);
    await storage.mergeImportedSettings([
      _account.copyWith(status: StorageAuthorizationStatus.valid).toJson(),
    ]);
    await storage.mergeImportedSettings([
      _account
          .copyWith(authExchangeId: 'other', authExchangeSettled: true)
          .toJson(),
    ]);
    await expectLater(store.list('/'), throwsA(isA<RemoteStorageException>()));
    expect(
      rpc.calls.where((c) => c.$1 == 'list' || c.$1 == 'saveAccount'),
      isEmpty,
    );
    expect(
      (await storage.beforeExportSettings()).single['auth_unconfirmed'],
      true,
    );
    await storage.mergeImportedSettings([
      _account
          .copyWith(authExchangeId: 'external', authExchangeSettled: true)
          .toJson(),
    ]);
    await store.list('/');
    expect(storage.accounts.single.authUnconfirmed, isFalse);
    expect(storage.accounts.single.authExchangeSettled, isTrue);
  });

  test('旧版同凭据补齐版本时保留原时间下界，结清不触发注册', () async {
    final local = _account.copyWith(
      authorization: {'refresh_token': 'A', 'token_updated_at': 99},
    );
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    final rpc = _MergeRpc()
      ..protocol = true
      ..revision = 1
      ..values[local.id] = {'refresh_token': 'A', 'auth_version': 'base'}
      ..unconfirmed = true
      ..exchange = 'initial';
    var changes = 0;
    storage.onAuthorizationChanged = () => changes++;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    final observed = storage.accounts.single;
    expect(observed.authUnconfirmed, isTrue);
    expect(observed.authorization['auth_version'], 'base');
    expect(observed.authorization['token_updated_at'], 99);
    expect(changes, 0);
    rpc.unconfirmed = false;
    rpc.settled = true;
    await storage.beforeExportSettings();
    await storage.beforeExportSettings();
    expect(storage.accounts.single.authUnconfirmed, isFalse);
    expect(storage.accounts.single.authorization['token_updated_at'], 99);
    expect(changes, 1);
    expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
    expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), isEmpty);
  });

  const legacyGrant = {
    'refresh_token': 'private-refresh',
    'AccessToken': 'private-access',
    'use_online_api': true,
    'api_url_address': 'https://example.invalid/renew',
  };
  const baidu = StorageAccount(
    id: 'private-id',
    backend: StorageBackend.openlist,
    driver: 'BaiduNetdisk',
    name: 'private-name',
    authorization: {
      ...legacyGrant,
      'auth_version': 'private-version',
      'auth_parents': <String>[],
      'token_updated_at': 12345,
    },
  );
  _MergeRpc legacyBaiduRpc() => _MergeRpc()
    ..protocol = true
    ..driver = baidu.driver
    ..values[baidu.id] = {...legacyGrant};

  for (final imported in [false, true]) {
    test('百度同凭据旧挂载只在首次使用补齐原版本，导入=$imported', () async {
      final target = imported
          ? baidu.copyWith(
              authorization: {
                ...baidu.authorization,
                'auth_parents': ['parent', 'root'],
              },
            )
          : baidu;
      final local = imported
          ? baidu.copyWith(authorization: {...legacyGrant})
          : baidu;
      appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
      final rpc = legacyBaiduRpc();
      var changes = 0;
      Future<void> start() async {
        storage.configureOpenList(rpc, dataDir: dataDir.path);
        storage.onAuthorizationChanged = () => changes++;
        await storage.ensureInitialized();
      }

      Future<void> restart() async {
        storage.dispose();
        await appdata.loadDataForTesting(dataDir.path);
        storage = RemoteStorageAccounts();
        await start();
      }

      Future<void> exportTwice() async {
        for (var i = 0; i < 2; i++) {
          final snapshot = (await storage.beforeExportSettings()).single;
          expect(snapshot['authorization'], target.authorization);
          expect(snapshot.containsKey('auth_unconfirmed'), isFalse);
          expect(changes, 0);
        }
      }

      Future<void> useAccount() async {
        final store = storage.storeFor(baidu.id);
        try {
          await store.list('/');
        } finally {
          storage.release(store);
        }
      }

      await start();
      if (imported) {
        final before = storage.captureLocalAccounts();
        await storage.mergeImportedSettings([
          target.toJson(),
        ], localBeforeImport: before);
      }
      expect(
        appdata.settings[appdataPendingOpenListAccountsKey],
        contains(baidu.id),
      );
      await exportTwice();
      await restart();
      await exportTwice();
      expect(
        rpc.calls.map((call) => call.$1),
        everyElement(isIn(['initialize', 'accounts'])),
      );
      await useAccount();
      expect(rpc.values[baidu.id], target.authorization);
      expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
      await exportTwice();
      await restart();
      await useAccount();
      await exportTwice();
      final write = rpc.calls
          .singleWhere((call) => call.$1 == 'saveAccount')
          .$2;
      expect(write['expected_auth_revision'], 0);
      expect(write['addition'], target.authorization);
    });
  }

  for (final scenario in ['访问令牌', '刷新令牌', '空访问令牌', '接口', '客户端', '分叉', '未保存']) {
    test('百度旧挂载$scenario异常时拦截导出，错误只标明网盘类型', () async {
      final local = baidu.copyWith(
        authorization: {
          ...baidu.authorization,
          'auth_parents': ['root'],
        },
      );
      appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
      final rpc = legacyBaiduRpc()..persisted = scenario != '未保存';
      rpc.values[baidu.id] = {
        ...legacyGrant,
        if (scenario == '访问令牌') 'AccessToken': 'other',
        if (scenario == '刷新令牌') 'refresh_token': 'other',
        if (scenario == '空访问令牌') 'AccessToken': '',
        if (scenario == '接口') 'api_url_address': 'https://other.invalid/renew',
        if (scenario == '客户端') 'client_id': 'different-client',
        if (scenario == '分叉') ...{
          'auth_version': 'fork',
          'auth_parents': ['root'],
          'token_updated_at': 54321,
        },
      };
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      await storage.ensureInitialized();
      await expectLater(
        storage.beforeExportSettings(),
        throwsA(
          isA<RemoteStorageException>()
              .having((e) => e.structured, 'structured', true)
              .having(
                (e) => e.code,
                'code',
                rpc.persisted ? 'auth_conflict' : 'auth_persist_failed',
              )
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains(baidu.driver),
                  contains(
                    rpc.persisted ? 'versions conflict' : 'Could not save',
                  ),
                  isNot(contains('private-')),
                ),
              ),
        ),
      );
      expect(storage.accounts.single.authorization, local.authorization);
      expect(rpc.calls.where((call) => call.$1 == 'saveAccount'), isEmpty);
    });
  }

  test('百度待补版本时凭据变化，即使序号仍为零也不能覆盖', () async {
    appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
    final rpc = legacyBaiduRpc();
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    await storage.beforeExportSettings();
    rpc.values[baidu.id]!['AccessToken'] = 'other';
    final store = storage.storeFor(baidu.id);
    addTearDown(() => storage.release(store));
    final conflict = throwsA(
      isA<RemoteStorageException>().having(
        (e) => e.code,
        'code',
        'auth_conflict',
      ),
    );
    await expectLater(store.list('/'), conflict);
    await expectLater(storage.beforeExportSettings(), conflict);
    expect(rpc.calls.where((call) => call.$1 == 'saveAccount'), isEmpty);
  });

  test('百度补版本写入失败仍阻止导出，重试成功不报告轮换', () async {
    appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
    final rpc = legacyBaiduRpc()..saveError = {'code': 'auth_persist_failed'};
    var changes = 0;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    storage.onAuthorizationChanged = () => changes++;
    final store = storage.storeFor(baidu.id);
    addTearDown(() => storage.release(store));
    final failed = throwsA(
      isA<RemoteStorageException>().having(
        (e) => e.code,
        'code',
        'auth_persist_failed',
      ),
    );
    await expectLater(store.list('/'), failed);
    await expectLater(storage.beforeExportSettings(), failed);
    expect(rpc.calls.where((call) => call.$1 == 'saveAccount'), hasLength(1));
    rpc.saveError = null;
    // 内核为同版回执附带的写入时间不能替换原授权时间。
    rpc.onSave = (_, auth) => {...auth, 'token_updated_at': 99999};
    await store.list('/');
    expect(
      (await storage.beforeExportSettings()).single['authorization'],
      baidu.authorization,
    );
    expect(rpc.calls.where((call) => call.$1 == 'saveAccount'), hasLength(2));
    expect(changes, 0);
  });

  test('百度待补版本时发现内核可信后继，采用后继且不反写', () async {
    appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
    final rpc = legacyBaiduRpc();
    var changes = 0;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    storage.onAuthorizationChanged = () => changes++;
    await storage.ensureInitialized();
    rpc.revision = 1;
    rpc.values[baidu.id] = {
      ...legacyGrant,
      'refresh_token': 'new-refresh',
      'AccessToken': 'new-access',
      'auth_version': 'successor',
      'auth_parents': [baidu.authorization['auth_version']],
      'token_updated_at': 12,
    };
    for (var i = 0; i < 2; i++) {
      expect(
        (await storage.beforeExportSettings()).single['authorization'],
        rpc.values[baidu.id],
      );
    }
    expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
    expect(rpc.calls.where((call) => call.$1 == 'saveAccount'), isEmpty);
    expect(changes, 1);
  });

  final baiduSuccessor = baidu.copyWith(
    authorization: {
      ...legacyGrant,
      'refresh_token': 'next-refresh',
      'AccessToken': 'next-access',
      'auth_version': 'next-version',
      'auth_parents': [baidu.authorization['auth_version']],
      'token_updated_at': 10,
    },
  );
  for (final uncertain in [true, false]) {
    test('百度补版本前先读独立同步目标，未确认=$uncertain', () async {
      appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
      final rpc = legacyBaiduRpc();
      var checks = 0;
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      storage.canCheckAuthorization = (_) => true;
      storage.readLatestAuthorization = (account) async {
        checks++;
        expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), isEmpty);
        return uncertain
            ? account.copyWith(
                authUnconfirmed: true,
                authExchangeId: 'external',
              )
            : baiduSuccessor;
      };
      await storage.ensureInitialized();
      await storage.beforeExportSettings();
      expect(checks, 0);
      final store = storage.storeFor(baidu.id);
      addTearDown(() => storage.release(store));
      if (uncertain) {
        await expectLater(
          store.list('/'),
          throwsA(
            isA<RemoteStorageException>().having(
              (e) => e.code,
              'code',
              'auth_refresh_uncertain',
            ),
          ),
        );
        expect(storage.accounts.single.authUnconfirmed, isTrue);
        expect(
          rpc.calls.where((c) => c.$1 == 'saveAccount' || c.$1 == 'list'),
          isEmpty,
        );
      } else {
        await store.list('/');
        final write = rpc.calls.singleWhere((c) => c.$1 == 'saveAccount').$2;
        expect(write['addition'], baiduSuccessor.authorization);
        expect(rpc.calls.where((c) => c.$1 == 'list'), hasLength(1));
      }
      expect(checks, 1);
    });
  }

  for (final alias in [false, true]) {
    for (final mismatch in [false, true]) {
      test('首次 accounts 返回前导入百度，旧别名=$alias，接口冲突=$mismatch', () async {
        final local = alias
            ? baidu
            : baidu.copyWith(authorization: {...legacyGrant});
        final target = baidu.copyWith(id: alias ? 'a' : baidu.id);
        appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
        final reading = Completer<void>();
        final resume = Completer<void>();
        final rpc = legacyBaiduRpc()
          ..beforeReturningAccounts = () async {
            reading.complete();
            await resume.future;
          };
        if (mismatch) {
          rpc.values[local.id]!['api_url_address'] =
              'https://different.invalid/renew';
        }
        storage.configureOpenList(rpc, dataDir: dataDir.path);
        final initializing = storage.ensureInitialized();
        await reading.future;
        try {
          await storage.mergeImportedSettings([target.toJson()]);
        } finally {
          resume.complete();
        }
        await initializing;
        final store = storage.storeFor(target.id);
        addTearDown(() => storage.release(store));
        if (mismatch) {
          final conflict = throwsA(
            isA<RemoteStorageException>().having(
              (e) => e.code,
              'code',
              'auth_conflict',
            ),
          );
          await expectLater(storage.beforeExportSettings(), conflict);
          await expectLater(store.list('/'), conflict);
          expect(
            rpc.calls.where(
              (c) => c.$1 == 'saveAccount' || c.$1 == 'deleteAccount',
            ),
            isEmpty,
          );
          expect(rpc.values.keys, [local.id]);
        } else {
          await storage.beforeExportSettings();
          await store.list('/');
          expect(rpc.values, {target.id: target.authorization});
          expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), hasLength(1));
          if (alias) {
            expect(
              rpc.calls.map((c) => c.$1),
              containsAllInOrder([
                'quiesceAccount',
                'accounts',
                'saveAccount',
                'deleteAccount',
              ]),
            );
          }
        }
      });
    }
  }

  test('旧别名排空后令牌发生变化，不能创建新挂载或删除旧挂载', () async {
    appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
    final rpc = legacyBaiduRpc();
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    await storage.mergeImportedSettings([baidu.copyWith(id: 'a').toJson()]);
    await storage.beforeExportSettings();
    rpc.quiesce = () async {
      rpc.values[baidu.id]!['AccessToken'] = 'changed';
    };
    final store = storage.storeFor('a');
    addTearDown(() => storage.release(store));
    final conflict = throwsA(
      isA<RemoteStorageException>().having(
        (e) => e.code,
        'code',
        'auth_conflict',
      ),
    );
    await expectLater(store.list('/'), conflict);
    await expectLater(storage.beforeExportSettings(), conflict);
    expect(
      rpc.calls.where((c) => c.$1 == 'saveAccount' || c.$1 == 'deleteAccount'),
      isEmpty,
    );
    expect(rpc.values.keys, [baidu.id]);
  });

  test('百度同凭据导入尚无本机挂载，首次使用允许新建', () async {
    final local = baidu.copyWith(authorization: {...legacyGrant});
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    final rpc = legacyBaiduRpc()..values.clear();
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.mergeImportedSettings([baidu.toJson()]);
    await storage.ensureInitialized();
    await storage.beforeExportSettings();
    final store = storage.storeFor(baidu.id);
    addTearDown(() => storage.release(store));
    await store.list('/');
    expect(rpc.values[baidu.id], baidu.authorization);
    expect(
      rpc.calls
          .singleWhere((c) => c.$1 == 'saveAccount')
          .$2['expected_auth_revision'],
      0,
    );
  });

  test('百度补版规范字段为空时采用唯一有效别名并保留配置', () async {
    final local = baidu.copyWith(
      authorization: {
        ...baidu.authorization,
        'refresh_token': '',
        'RefreshToken': legacyGrant['refresh_token'],
        'AccessToken': '',
        'access_token': legacyGrant['AccessToken'],
        'root_folder_id': 'kept',
      },
    );
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    final rpc = legacyBaiduRpc();
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    final store = storage.storeFor(baidu.id);
    addTearDown(() => storage.release(store));
    await store.list('/');
    expect(rpc.values[baidu.id], {
      ...baidu.authorization,
      'root_folder_id': 'kept',
    });
    await storage.beforeExportSettings();
    expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), hasLength(1));
  });

  for (final status in ['', 'temporary mount failure']) {
    test('百度补版已提交但挂载中断，重启使用已提交序号恢复，status=$status', () async {
      appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
      final rpc = legacyBaiduRpc();
      var changes = 0;
      storage.onAuthorizationChanged = () => changes++;
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      rpc.onSave = (id, auth) {
        rpc.statuses[id] = status;
        return auth;
      };
      final store = storage.storeFor(baidu.id);
      await expectLater(
        store.list('/'),
        throwsA(isA<RemoteStorageException>()),
      );
      storage.release(store);
      expect(rpc.revision, 1);
      expect(changes, 0);
      storage.dispose();
      await appdata.loadDataForTesting(dataDir.path);
      storage = RemoteStorageAccounts()
        ..configureOpenList(rpc, dataDir: dataDir.path);
      storage.onAuthorizationChanged = () => changes++;
      rpc.onSave = (id, auth) {
        rpc.statuses.remove(id);
        return auth;
      };
      await storage.ensureInitialized();
      await storage.beforeExportSettings();
      final reopened = storage.storeFor(baidu.id);
      addTearDown(() => storage.release(reopened));
      await reopened.list('/');
      await storage.beforeExportSettings();
      await reopened.list('/again');
      final writes = rpc.calls.where((c) => c.$1 == 'saveAccount');
      expect(writes.map((c) => c.$2['expected_auth_revision']), [0, 1]);
      expect(rpc.values[baidu.id], baidu.authorization);
      expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
      expect(changes, 0);
    });
  }

  test('百度补版期间轮换报错，立即读回已落盘的后继只通知一次', () async {
    appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
    final rpc = legacyBaiduRpc();
    var changes = 0;
    storage.onAuthorizationChanged = () => changes++;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    rpc.onSave = (_, auth) {
      rpc.persisted = false;
      rpc.beforeReturningAccounts = () async {
        rpc.persisted = true;
      };
      return baiduSuccessor.authorization;
    };
    final store = storage.storeFor(baidu.id);
    addTearDown(() => storage.release(store));
    await expectLater(
      store.list('/'),
      throwsA(
        isA<RemoteStorageException>().having(
          (e) => e.code,
          'code',
          'auth_persist_failed',
        ),
      ),
    );
    expect(storage.accounts.single.authorization, baiduSuccessor.authorization);
    expect(changes, 1);
    await storage.beforeExportSettings();
    await store.list('/again');
    await storage.beforeExportSettings();
    expect(changes, 1);
    expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), hasLength(1));
  });

  for (final uncertain in [true, false]) {
    test('百度仅改名后测试先预检，未确认=$uncertain', () async {
      appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
      final rpc = legacyBaiduRpc();
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      var checks = 0;
      storage.canCheckAuthorization = (_) => true;
      storage.readLatestAuthorization = (local) async {
        checks++;
        expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), isEmpty);
        return uncertain
            ? local.copyWith(authUnconfirmed: true, authExchangeId: 'x')
            : baiduSuccessor;
      };
      final saved = await storage.save(baidu.copyWith(name: 'renamed'));
      expect(saved.name, 'renamed');
      expect(checks, 0);
      expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), isEmpty);
      final store = storage.storeFor(saved.id);
      addTearDown(() => storage.release(store));
      if (uncertain) {
        await expectLater(
          store.test(),
          throwsA(
            isA<RemoteStorageException>().having(
              (e) => e.code,
              'code',
              'auth_refresh_uncertain',
            ),
          ),
        );
        expect(
          rpc.calls.where((c) => c.$1 == 'test' || c.$1 == 'saveAccount'),
          isEmpty,
        );
      } else {
        await store.test();
        expect(
          rpc.calls.singleWhere((c) => c.$1 == 'saveAccount').$2['addition'],
          baiduSuccessor.authorization,
        );
        expect(rpc.calls.where((c) => c.$1 == 'test'), hasLength(1));
      }
      expect(checks, 1);
    });
  }

  test('百度外部未确认后仅同次结清可继续补版，旧 ready 保留待注册意图', () async {
    appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
    final rpc = legacyBaiduRpc();
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    storage.canCheckAuthorization = (_) => true;
    var remote = baidu.copyWith(authUnconfirmed: true, authExchangeId: 'x');
    storage.readLatestAuthorization = (_) async => remote;
    var changes = 0;
    storage.onAuthorizationChanged = () => changes++;
    final store = storage.storeFor(baidu.id);
    addTearDown(() => storage.release(store));
    final uncertain = throwsA(
      isA<RemoteStorageException>().having(
        (e) => e.code,
        'code',
        'auth_refresh_uncertain',
      ),
    );
    await expectLater(store.list('/'), uncertain);
    remote = baidu.copyWith(authExchangeId: 'other', authExchangeSettled: true);
    await expectLater(store.list('/'), uncertain);
    expect(
      appdata.settings[appdataPendingOpenListAccountsKey],
      contains(baidu.id),
    );
    expect(storage.accounts.single.authExchangeId, 'x');
    expect(
      rpc.calls.where((c) => c.$1 == 'saveAccount' || c.$1 == 'list'),
      isEmpty,
    );
    remote = baidu.copyWith(authExchangeId: 'x', authExchangeSettled: true);
    await store.list('/');
    await storage.beforeExportSettings();
    expect(storage.accounts.single.authExchangeId, 'x');
    expect(storage.accounts.single.authExchangeSettled, isTrue);
    expect(
      rpc.calls.singleWhere((c) => c.$1 == 'saveAccount').$2['addition'],
      baidu.authorization,
    );
    expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
    expect(changes, 0);
  });

  test('百度补版预检拒绝时间较晚但没有历史的不同凭据，不重放旧令牌', () async {
    appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
    final rpc = legacyBaiduRpc();
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    storage.canCheckAuthorization = (_) => true;
    storage.readLatestAuthorization = (_) async => baidu.copyWith(
      authorization: {
        ...legacyGrant,
        'refresh_token': 'unlinked',
        'AccessToken': 'unlinked-access',
        'token_updated_at': 99999,
      },
    );
    final store = storage.storeFor(baidu.id);
    addTearDown(() => storage.release(store));
    await expectLater(
      store.list('/'),
      throwsA(
        isA<RemoteStorageException>().having(
          (e) => e.code,
          'code',
          'auth_conflict',
        ),
      ),
    );
    expect(storage.accounts.single.authorization, baidu.authorization);
    expect(
      rpc.calls.where((c) => c.$1 == 'saveAccount' || c.$1 == 'list'),
      isEmpty,
    );
    storage.readLatestAuthorization = (_) async => baiduSuccessor;
    await store.list('/');
    expect(
      rpc.calls.singleWhere((c) => c.$1 == 'saveAccount').$2['addition'],
      baiduSuccessor.authorization,
    );
    await storage.beforeExportSettings();
  });

  test('百度重启后在 initialize 返回前导入可信后继，仍按原凭据复核旧挂载', () async {
    appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
    storage.configureOpenList(legacyBaiduRpc(), dataDir: dataDir.path);
    await storage.ensureInitialized();
    storage.dispose();
    await appdata.loadDataForTesting(dataDir.path);
    final gate = Completer<void>();
    final rpc = _MergeRpc(initializationGate: gate.future)
      ..protocol = true
      ..driver = baidu.driver
      ..values[baidu.id] = {...legacyGrant};
    storage = RemoteStorageAccounts()
      ..configureOpenList(rpc, dataDir: dataDir.path);
    final initializing = storage.ensureInitialized();
    try {
      expect(rpc.calls.single.$1, 'initialize');
      await storage.mergeImportedSettings([baiduSuccessor.toJson()]);
      expect(
        storage.accounts.single.authorization,
        baiduSuccessor.authorization,
      );
    } finally {
      gate.complete();
    }
    await initializing;
    await storage.beforeExportSettings();
    final store = storage.storeFor(baidu.id);
    addTearDown(() => storage.release(store));
    await store.list('/');
    await storage.beforeExportSettings();
    expect(
      rpc.calls.singleWhere((c) => c.$1 == 'saveAccount').$2['addition'],
      baiduSuccessor.authorization,
    );
    expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
  });

  test('百度自建客户端正序号同版同凭据允许同名归并和清理旧 ID', () async {
    final local = baidu.copyWith(
      authorization: {
        ...baidu.authorization,
        'use_online_api': false,
        'api_url_address': '',
        'client_id': 'test-client',
        'client_secret': 'test-secret',
      },
    );
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    final rpc = legacyBaiduRpc()
      ..values[local.id] = local.authorization
      ..aliasRevisions[local.id] = 4;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    var changes = 0;
    storage.onAuthorizationChanged = () => changes++;
    await storage.ensureInitialized();
    await storage.mergeImportedSettings([local.copyWith(id: 'a').toJson()]);
    await storage.beforeExportSettings();
    final store = storage.storeFor('a');
    addTearDown(() => storage.release(store));
    await store.list('/');
    await storage.beforeExportSettings();
    expect(rpc.values, {'a': local.authorization});
    expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), hasLength(1));
    expect(changes, 0);
  });

  test('百度同版已落盘但挂载限流，冷却后按实际序号重试且不通知轮换', () async {
    appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
    final rpc = legacyBaiduRpc();
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    var changes = 0;
    storage.onAuthorizationChanged = () => changes++;
    await storage.ensureInitialized();
    rpc.onSave = (id, auth) {
      rpc.statuses[id] = 'uinfo HTTP 429';
      rpc.refreshFields = {
        'auth_state': 'unknown',
        'refresh_error_code': 'rate_limited',
      };
      return auth;
    };
    final store = storage.storeFor(baidu.id);
    await expectLater(
      store.test(),
      throwsA(
        isA<RemoteStorageException>().having(
          (e) => e.code,
          'code',
          'rate_limited',
        ),
      ),
    );
    storage.release(store);
    await storage.beforeExportSettings();
    storage.dispose();
    await appdata.loadDataForTesting(dataDir.path);
    // 模拟重启时本机冷却已过，内核仍保留上次探测的 429。
    appdata.implicitData['remoteStorageCooldowns'] = {baidu.id: 1};
    storage = RemoteStorageAccounts()
      ..configureOpenList(rpc, dataDir: dataDir.path);
    storage.onAuthorizationChanged = () => changes++;
    await storage.ensureInitialized();
    await storage.beforeExportSettings();
    final reopened = storage.storeFor(baidu.id);
    addTearDown(() => storage.release(reopened));
    rpc.onSave = (id, auth) {
      rpc.statuses.remove(id);
      rpc.refreshFields = {};
      return auth;
    };
    await reopened.test();
    await storage.beforeExportSettings();
    expect(
      rpc.calls
          .where((c) => c.$1 == 'saveAccount')
          .map((c) => c.$2['expected_auth_revision']),
      [0, 1],
    );
    expect(rpc.values[baidu.id], baidu.authorization);
    expect(changes, 0);
  });

  for (final changed in [false, true]) {
    test('百度别名迁移写入报错后读回真实后继，重启复核旧 ID，旧凭据变化=$changed', () async {
      appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
      final rpc = legacyBaiduRpc()..aliasRevisions[baidu.id] = 0;
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      var changes = 0;
      storage.onAuthorizationChanged = () => changes++;
      await storage.ensureInitialized();
      await storage.mergeImportedSettings([baidu.copyWith(id: 'a').toJson()]);
      rpc.onSave = (id, auth) {
        expect(id, 'a');
        expect(auth, baidu.authorization);
        rpc.persisted = false;
        rpc.beforeReturningAccounts = () async {
          rpc.persisted = true;
        };
        return baiduSuccessor.authorization;
      };
      final store = storage.storeFor('a');
      await expectLater(
        store.test(),
        throwsA(
          isA<RemoteStorageException>().having(
            (e) => e.code,
            'code',
            'auth_persist_failed',
          ),
        ),
      );
      storage.release(store);
      expect(
        storage.accounts.single.authorization,
        baiduSuccessor.authorization,
      );
      expect(changes, 1);
      storage.dispose();
      await appdata.loadDataForTesting(dataDir.path);
      storage = RemoteStorageAccounts()
        ..configureOpenList(rpc, dataDir: dataDir.path);
      storage.onAuthorizationChanged = () => changes++;
      if (changed) rpc.values[baidu.id]!['AccessToken'] = 'other';
      await storage.ensureInitialized();
      final reopened = storage.storeFor('a');
      addTearDown(() => storage.release(reopened));
      if (changed) {
        final conflict = throwsA(
          isA<RemoteStorageException>().having(
            (e) => e.code,
            'code',
            'auth_conflict',
          ),
        );
        await expectLater(storage.beforeExportSettings(), conflict);
        await expectLater(reopened.test(), conflict);
        expect(rpc.values, contains(baidu.id));
        expect(rpc.calls.where((c) => c.$1 == 'deleteAccount'), isEmpty);
      } else {
        await storage.beforeExportSettings();
        await reopened.test();
        await storage.beforeExportSettings();
        expect(rpc.values, {'a': baiduSuccessor.authorization});
        expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
      }
      expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), hasLength(1));
      expect(changes, 1);
    });
  }

  for (final readBack in [false, true]) {
    test('百度真实轮换已保存但挂载未就绪，恢复后仅通知一次，异常读回=$readBack', () async {
      appdata.settings[remoteStorageAccountsSetting] = [baidu.toJson()];
      final rpc = legacyBaiduRpc();
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      var changes = 0;
      storage.onAuthorizationChanged = () => changes++;
      rpc.onSave = (id, auth) {
        rpc.statuses[id] = 'mount failed';
        rpc.refreshFields = {
          'auth_state': 'unknown',
          'refresh_error_code': 'operation_failed',
        };
        if (readBack) {
          rpc.persisted = false;
          rpc.beforeReturningAccounts = () async {
            rpc.persisted = true;
          };
        }
        return baiduSuccessor.authorization;
      };
      final store = storage.storeFor(baidu.id);
      addTearDown(() => storage.release(store));
      await expectLater(
        store.test(),
        throwsA(
          isA<RemoteStorageException>().having(
            (e) => e.code,
            'code',
            readBack ? 'auth_persist_failed' : 'operation_failed',
          ),
        ),
      );
      expect(changes, 1);
      expect(
        storage.accounts.single.authorization,
        baiduSuccessor.authorization,
      );
      await storage.beforeExportSettings();
      rpc.onSave = (id, auth) {
        expect(auth, baiduSuccessor.authorization);
        rpc.statuses.remove(id);
        rpc.refreshFields = {};
        return auth;
      };
      await store.test();
      await storage.beforeExportSettings();
      await store.test();
      expect(
        rpc.calls
            .where((c) => c.$1 == 'saveAccount')
            .map((c) => c.$2['expected_auth_revision']),
        [0, 1],
      );
      expect(changes, 1);
    });
  }

  test('旧版无版本 A 首次补齐基线后救回 B，重启只提交已确认的后继', () async {
    const account = StorageAccount(
      id: 'old',
      backend: StorageBackend.openlist,
      driver: 'BaiduNetdisk',
      name: 'Baidu',
      authorization: {'refresh_token': 'A', 'token_updated_at': 999},
    );
    appdata.settings[remoteStorageAccountsSetting] = [account.toJson()];
    final rpc = _MergeRpc()
      ..protocol = true
      ..values['old'] = {'refresh_token': 'A'};
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    rpc.committedVersion = 'base';
    rpc.revision = 2;
    rpc.persisted = false;
    rpc.values['old'] = {
      'refresh_token': 'B',
      'auth_version': 'child',
      'auth_parents': ['base'],
      'token_updated_at': 10,
    };
    await expectLater(
      storage.beforeExportSettings(),
      throwsA(isA<RemoteStorageException>()),
    );
    expect(storage.accounts.single.authorization['token_updated_at'], 10);
    await appdata.loadDataForTesting(dataDir.path);
    storage.dispose();
    rpc.persisted = true;
    rpc.unconfirmed = true;
    rpc.revision = 1;
    rpc.values['old'] = {'refresh_token': 'A', 'auth_version': 'base'};
    rpc.refreshFields = {
      'auth_state': 'unknown',
      'refresh_error_code': 'auth_refresh_uncertain',
    };
    rpc.onSave = (_, next) {
      expect(next['refresh_token'], 'B');
      rpc.unconfirmed = false;
      rpc.refreshFields = {};
      return next;
    };
    storage = RemoteStorageAccounts()
      ..configureOpenList(rpc, dataDir: dataDir.path);
    final store = storage.storeFor('old');
    addTearDown(() => storage.release(store));
    await store.list('/');
    expect(
      rpc.calls
          .singleWhere((c) => c.$1 == 'saveAccount')
          .$2['expected_auth_revision'],
      1,
    );
    expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
  });

  test('beta.9 等旧别名实际请求结束再迁移最后的轮换', () async {
    final old = _account.copyWith(id: 'z');
    final rpc = _MergeRpc()..values['z'] = old.authorization;
    final started = Completer<void>();
    final release = Completer<void>();
    rpc.onList = (request) async {
      if (request['accountId'] == 'z') {
        started.complete();
        await release.future;
        rpc.values['z'] = {'refresh_token': 'B'};
      }
      return {'data': {}};
    };
    appdata.settings[remoteStorageAccountsSetting] = [old.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    final reading = expectLater(storage.storeFor('z').list('/'), cancelled);
    await started.future;
    await storage.mergeImportedSettings([old.copyWith(id: 'a').toJson()]);
    final next = storage.storeFor('a');
    addTearDown(() => storage.release(next));
    final migration = next.list('/');
    await Future<void>.delayed(Duration.zero);
    expect(
      rpc.calls.where((c) => c.$1 == 'saveAccount' || c.$1 == 'deleteAccount'),
      isEmpty,
    );
    release.complete();
    await reading;
    await migration;
    expect(rpc.values.keys, ['a']);
    expect(rpc.values['a']?['refresh_token'], 'B');
  });

  test('排空后允许可信后继替代旧别名的未确认授权', () async {
    final old = _account.copyWith(
      id: 'z',
      authorization: {
        'refresh_token': 'A',
        'auth_version': 'a',
        'token_updated_at': 1,
      },
    );
    final next = old.copyWith(
      id: 'a',
      authorization: {
        'refresh_token': 'B',
        'auth_version': 'b',
        'auth_parents': ['a'],
        'token_updated_at': 2,
      },
    );
    final rpc = _MergeRpc()
      ..protocol = true
      ..values['z'] = old.authorization
      ..unconfirmed = true;
    rpc.onSave = (_, auth) {
      rpc.unconfirmed = false;
      return auth;
    };
    appdata.settings[remoteStorageAccountsSetting] = [old.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    await storage.mergeImportedSettings([next.toJson()]);
    final store = storage.storeFor('a');
    addTearDown(() => storage.release(store));
    await store.list('/');
    expect(rpc.values, {'a': next.authorization});
    expect(
      rpc.calls.map((c) => c.$1),
      containsAllInOrder([
        'quiesceAccount',
        'accounts',
        'saveAccount',
        'deleteAccount',
      ]),
    );
  });

  for (final linked in [true, false]) {
    test('Quark 崩溃后仅接续已证明的手工写入后继，关联=$linked', () async {
      const local = StorageAccount(
        id: 'q',
        backend: StorageBackend.openlist,
        driver: 'Quark',
        name: 'Q',
        authorization: {'cookie': 'C', 'auth_version': 'intent'},
      );
      appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
      appdata.settings[appdataPendingOpenListAccountsKey] = {
        'q': {
          'aliases': [],
          'manual': true,
          'expected': 2,
          'cookieVersion': 'intent',
        },
      };
      final rpc = _MergeRpc()
        ..protocol = true
        ..revision = 4
        ..values['q'] = {
          'cookie': 'C2',
          'auth_version': 'child',
          'auth_parents': [linked ? 'intent' : 'other'],
        };
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      final store = storage.storeFor('q');
      addTearDown(() => storage.release(store));
      if (linked) {
        await store.list('/');
        expect(storage.accounts.single.authorization['cookie'], 'C2');
        expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
      } else {
        await expectLater(
          store.list('/'),
          throwsA(
            isA<RemoteStorageException>().having(
              (e) => e.code,
              'code',
              'auth_conflict',
            ),
          ),
        );
        expect(
          appdata.settings[appdataPendingOpenListAccountsKey],
          contains('q'),
        );
      }
      expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), isEmpty);
    });
  }

  test('升级协议时接续 beta.9 尚未导出的轮换，保留时间下界且不反写', () async {
    final local = _account.copyWith(
      authorization: {'refresh_token': 'A', 'token_updated_at': 123},
    );
    final rpc = _MergeRpc()
      ..protocol = true
      ..values[local.id] = {'refresh_token': 'B'};
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    expect(storage.accounts.single.authorization, {
      'refresh_token': 'B',
      'token_updated_at': 123,
    });
    expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
    final store = storage.storeFor(local.id);
    addTearDown(() => storage.release(store));
    await store.list('/');
    expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), isEmpty);
  });

  test('未确认兑换按当前版本保存，已确认后解除并允许新请求', () async {
    final local = _account.copyWith(
      authorization: {
        'refresh_token': 'A',
        'auth_version': 'a',
        'token_updated_at': 10,
      },
    );
    final rpc = _MergeRpc()
      ..protocol = true
      ..revision = 5
      ..values[local.id] = local.authorization;
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    final store = storage.storeFor(local.id);
    addTearDown(() => storage.release(store));
    rpc.unconfirmed = true;
    rpc.refreshFields = {
      'refresh_error_code': 'auth_service_error',
      'auth_state': 'unknown',
    };
    rpc.onList = (_) async => {
      'error': {'code': 'auth_service_error', 'auth_revision': 5},
    };
    await expectLater(store.list('/'), throwsA(isA<RemoteStorageException>()));
    expect(storage.accounts.single.authUnconfirmed, isTrue);
    expect(storage.accounts.single.authorizationIsKnownInvalid, isFalse);
    expect(
      (await storage.beforeExportSettings()).single['auth_unconfirmed'],
      isTrue,
    );
    await expectLater(
      store.list('/'),
      throwsA(
        isA<RemoteStorageException>().having(
          (e) => e.code,
          'code',
          'auth_refresh_uncertain',
        ),
      ),
    );
    expect(rpc.calls.where((c) => c.$1 == 'list'), hasLength(1));
    rpc.unconfirmed = false;
    rpc.refreshFields = {};
    rpc.onList = null;
    await store.list('/');
    expect(storage.accounts.single.authUnconfirmed, isFalse);
    expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), isEmpty);
  });

  test('115 重启时区分旧内核未确认刷新和可重试的服务故障', () async {
    const local = StorageAccount(
      id: 'drive',
      name: '115',
      backend: StorageBackend.openlist,
      driver: '115 Open',
      authorization: {
        'access_token': 'expired',
        'refresh_token': 'single-use',
        'auth_version': 'v1',
      },
    );
    const unavailable = 'The storage authorization service is unavailable.';
    final rpc = _MergeRpc()
      ..protocol = true
      ..driver = local.driver
      ..revision = 1
      ..values[local.id] = local.authorization
      ..statuses[local.id] = 'mount failed'
      ..refreshFields = {
        'auth_state': 'unknown',
        'refresh_error_code': 'auth_service_error',
      };
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    expect(storage.accounts.single.authUnconfirmed, isFalse);
    expect(storage.accounts.single.statusMessage, unavailable);

    rpc.unconfirmed = true;
    rpc.exchange = 'attempt';
    await storage.beforeExportSettings();
    final observed = storage.accounts.single;
    expect(observed.authUnconfirmed, isTrue);
    storage.dispose();
    // 模拟旧版把暂时不可用的提示和本机未确认记录一起保存。
    appdata.settings[remoteStorageAccountsSetting] = [
      observed.copyWith(statusMessage: unavailable).toJson(),
    ];
    storage = RemoteStorageAccounts();
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    final restored = storage.accounts.single;
    expect(restored.authUnconfirmed, isTrue);
    expect(restored.authExchangeId, 'attempt');
    expect(restored.authorization, local.authorization);
    expect(
      restored.statusMessage,
      'Storage authorization refresh could not be confirmed.',
    );
    final store = storage.storeFor(local.id);
    addTearDown(() => storage.release(store));
    await expectLater(
      store.list('/'),
      throwsA(
        isA<RemoteStorageException>().having(
          (e) => e.code,
          'code',
          'auth_refresh_uncertain',
        ),
      ),
    );
    expect(rpc.calls.map((call) => call.$1), isNot(contains('list')));
    expect(rpc.calls.map((call) => call.$1), isNot(contains('saveAccount')));
  });

  test('115 旧别名在途兑换只更换刷新令牌，排空后再迁移并拒绝旧 store', () async {
    const old = StorageAccount(
      id: 'z',
      name: '115',
      backend: StorageBackend.openlist,
      driver: '115 Open',
      authorization: {
        'access_token': 'access',
        'refresh_token': 'A',
        'auth_version': 'a',
        'token_updated_at': 80,
      },
    );
    final child = {
      ...old.authorization,
      'refresh_token': 'B',
      'auth_version': 'b',
      'auth_parents': ['a'],
      'token_updated_at': 10,
    };
    final start = Completer<void>();
    final finish = Completer<void>();
    final rpc = _MergeRpc()
      ..protocol = true
      ..values[old.id] = old.authorization;
    rpc.onList = (request) async {
      if (request['accountId'] == 'z') {
        start.complete();
        await finish.future;
        rpc.values[old.id] = child;
      }
      return {'data': {}};
    };
    appdata.settings[remoteStorageAccountsSetting] = [old.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    final oldStore = storage.storeFor('z');
    final reading = expectLater(oldStore.list('/'), cancelled);
    await start.future;
    rpc.quiesce = () async {
      finish.complete();
      await reading;
    };
    await storage.mergeImportedSettings([old.copyWith(id: 'a').toJson()]);
    await expectLater(oldStore.list('/later'), cancelled);
    final next = storage.storeFor('a');
    addTearDown(() => storage.release(next));
    await next.list('/');
    final migrated = {...child, 'limit_rate': 2.0};
    expect(storage.accounts.single.authorization, migrated);
    expect(rpc.values, {'a': migrated});
    expect(
      rpc.calls.where((c) => c.$1 == 'saveAccount').single.$2['addition'],
      migrated,
    );
    expect(
      rpc.calls.map((c) => c.$1),
      containsAllInOrder([
        'quiesceAccount',
        'accounts',
        'saveAccount',
        'deleteAccount',
      ]),
    );
  });

  test('同步删除后重新导入相同 ID 从零条件写，旧 store 不复活', () async {
    final rpc = _MergeRpc()
      ..protocol = true
      ..revision = 6
      ..values[_account.id] = _account.authorization;
    appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    final old = storage.storeFor(_account.id);
    await storage.mergeImportedSettings([]);
    rpc.revision = 0;
    await storage.mergeImportedSettings([_account.toJson()]);
    await expectLater(old.list('/'), cancelled);
    final store = storage.storeFor(_account.id);
    addTearDown(() => storage.release(store));
    await store.list('/');
    expect(
      rpc.calls
          .singleWhere((c) => c.$1 == 'saveAccount')
          .$2['expected_auth_revision'],
      0,
    );
    expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
  });

  for (final protocol in [false, true]) {
    test('夸克采纳本机 Cookie 轮换且不导入远端 Cookie，协议=$protocol', () async {
      const local = StorageAccount(
        id: 'q',
        backend: StorageBackend.openlist,
        driver: 'Quark',
        name: 'Quark',
        authorization: {'cookie': 'local'},
      );
      final rpc = _MergeRpc()
        ..protocol = protocol
        ..values[local.id] = {'cookie': 'rotated'};
      appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      await storage.ensureInitialized();
      await storage.mergeImportedSettings([
        local.copyWith(authorization: {'cookie': 'remote'}).toJson(),
      ]);
      expect(storage.accounts.single.authorization['cookie'], 'rotated');
      expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
    });
  }

  for (final scenario in ['可信后继', '同一刷新令牌', '不同版本', '不同序号', '不同客户端']) {
    test('未落盘的后继仅在重启核对已提交中间版本后补写，$scenario', () async {
      const drive = StorageAccount(
        id: '',
        backend: StorageBackend.openlist,
        driver: 'BaiduNetdisk',
        name: 'Baidu',
        authorization: {'refresh_token': 'A', 'AccessToken': 'old-access'},
      );
      final rpc = _MergeRpc()..protocol = true;
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      late Map<String, dynamic> committed;
      rpc.onSave = (id, addition) {
        committed = addition;
        rpc.committedVersion = addition['auth_version'] as String;
        rpc.persisted = false;
        rpc.revision = 1;
        return {
          'refresh_token': 'B',
          'auth_version': 'b',
          'AccessToken': 'next-access',
          'auth_parents': [rpc.committedVersion],
          'token_updated_at': 8,
        };
      };
      final saved = await storage.save(drive);
      expect(saved.authorization['auth_version'], 'b');
      expect(saved.authorizationIsKnownInvalid, isFalse);
      await appdata.loadDataForTesting(dataDir.path);
      storage.dispose();
      rpc.persisted = true;
      rpc.unconfirmed = true;
      rpc.refreshFields = {
        'auth_state': 'unknown',
        'refresh_error_code': 'auth_refresh_uncertain',
      };
      rpc.values[saved.id] = {
        ...committed,
        if (scenario == '同一刷新令牌') 'refresh_token': 'B',
        if (scenario == '不同版本') 'auth_version': 'unexpected',
        if (scenario == '不同客户端') ...{
          'client_id': 'different',
          'client_secret': 'different',
          'use_online_api': false,
        },
      };
      rpc.revision = scenario == '不同序号' ? 3 : 1;
      rpc.onSave = (id, addition) {
        expect(addition['refresh_token'], 'B');
        expect(addition.containsKey('auth_unconfirmed'), isFalse);
        rpc.unconfirmed = false;
        rpc.refreshFields = {'refresh_error_code': ''};
        return addition;
      };
      storage = RemoteStorageAccounts()
        ..configureOpenList(rpc, dataDir: dataDir.path);
      final store = storage.storeFor(saved.id);
      addTearDown(() => storage.release(store));
      if (scenario != '可信后继') {
        await expectLater(
          store.list('/'),
          throwsA(isA<RemoteStorageException>()),
        );
        expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), hasLength(1));
        expect(rpc.calls.where((c) => c.$1 == 'list'), isEmpty);
        return;
      }
      await store.list('/');
      expect(storage.accounts.single.authUnconfirmed, isFalse);
      expect(storage.accounts.single.statusMessage, isNull);
      final writes = rpc.calls.where((c) => c.$1 == 'saveAccount').toList();
      expect(writes.map((e) => e.$2['expected_auth_revision']), [0, 1]);
      expect(writes.last.$2['addition']['auth_version'], 'b');
      expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
    });
  }

  for (final (label, fields) in <(String, Map<String, String?>)>[
    ('Go 空字符串', {'refresh_error_code': ''}),
    ('缺省', {}),
    ('null', {'refresh_error_code': null}),
    ('空白', {'refresh_error_code': ' \t '}),
  ]) {
    test('新协议成功回执为$label 时保存与冷启动确认均不残留待注册', () async {
      final rpc = _MergeRpc()
        ..protocol = true
        ..refreshFields = fields;
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      final saved = await storage.save(_account.copyWith(id: ''));
      expect(saved.statusMessage, isNull);
      expect(saved.authorizationIsKnownInvalid, isFalse);
      expect(storage.openListBinding(saved.id).retry, isFalse);
      expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);

      // 模拟内核已写入、应用尚未清除本机待注册记录时进程退出。
      appdata.settings[appdataPendingOpenListAccountsKey] = {
        saved.id: {'manual': true, 'expected': 0, 'aliases': <String>[]},
      };
      await appdata.saveData(false);
      await appdata.loadDataForTesting(dataDir.path);
      storage.dispose();
      storage = RemoteStorageAccounts()
        ..configureOpenList(rpc, dataDir: dataDir.path);
      await storage.ensureInitialized();
      expect(storage.accounts.single.statusMessage, isNull);
      expect(storage.accounts.single.authorizationIsKnownInvalid, isFalse);
      expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
      expect(await storage.beforeExportSettings(), [saved.toJson()]);
      expect(rpc.calls.where((call) => call.$1 == 'saveAccount'), hasLength(1));
    });
  }

  test('非空刷新错误保留服务故障与明确拒绝的分类', () async {
    appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
    final rpc = _MergeRpc()
      ..protocol = true
      ..revision = 1
      ..values[_account.id] = _account.authorization
      ..refreshFields = {
        'refresh_error_code': 'auth_service_error',
        'auth_state': 'unknown',
      };
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    expect(storage.accounts.single.authorizationIsKnownInvalid, isFalse);
    expect(
      storage.accounts.single.statusMessage,
      'The storage authorization service is unavailable.',
    );
    rpc.refreshFields = {
      'refresh_error_code': ' invalid_grant ',
      'auth_state': 'invalid',
    };
    await storage.beforeExportSettings();
    expect(storage.accounts.single.authorizationIsKnownInvalid, isTrue);
  });

  test('新协议条件保存使用本机序号，读回真实祖先版本并合并并发通知', () async {
    final rpc = _MergeRpc()..protocol = true;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    var changes = 0;
    storage.onAuthorizationChanged = () => changes++;
    final saved = await storage.save(_account.copyWith(id: ''));
    final first = saved.authorization['auth_version'];
    expect(first, isNotEmpty);
    expect(
      rpc.calls
          .singleWhere((call) => call.$1 == 'saveAccount')
          .$2['expected_auth_revision'],
      0,
    );
    expect(changes, 1);
    rpc.values[saved.id] = {
      'refresh_token': 'updated',
      'auth_version': 'child',
      'auth_parents': [first],
      'token_updated_at': 12,
    };
    rpc.revision = 2;
    rpc.onList = (_) async => {
      'data': {'auth_revision': rpc.revision},
    };
    final store = storage.storeFor(saved.id);
    addTearDown(() => storage.release(store));
    rpc.calls.clear();
    await Future.wait([store.list('/'), store.list('/a')]);
    await store.list('/b');
    expect(rpc.calls.where((call) => call.$1 == 'accounts'), hasLength(1));
    expect(storage.accounts.single.authorization, rpc.values[saved.id]);
    expect(changes, 2);
    rpc.saveError = {'code': 'auth_conflict', 'message': 'conflict'};
    await expectLater(
      storage.save(
        storage.accounts.single.copyWith(
          authorization: {'refresh_token': 'draft'},
        ),
      ),
      throwsA(
        isA<RemoteStorageException>().having(
          (e) => e.code,
          'code',
          'auth_conflict',
        ),
      ),
    );
    expect(
      rpc.calls
          .lastWhere((call) => call.$1 == 'saveAccount')
          .$2['expected_auth_revision'],
      2,
    );
    expect(storage.accounts.single.authorization['auth_version'], 'child');
    expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);
  });

  test('冷启动未落盘的轮换拦截旧快照，恢复落盘后只通知一次', () async {
    final local = _account.copyWith(
      authorization: {
        'refresh_token': 'previous',
        'token_updated_at': 900,
        'auth_version': 'root',
      },
    );
    appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
    final rpc = _MergeRpc()
      ..protocol = true
      ..persisted = false
      ..revision = 3;
    rpc.values[local.id] = {
      'refresh_token': 'rotated',
      'token_updated_at': 80,
      'auth_version': 'new',
      'auth_parents': ['root'],
    };
    var changes = 0;
    storage.onAuthorizationChanged = () => changes++;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    expect(storage.accounts.single.authorization['token_updated_at'], 80);
    expect(changes, 0);
    await expectLater(
      storage.beforeExportSettings(),
      throwsA(
        isA<RemoteStorageException>().having(
          (e) => e.code,
          'code',
          'auth_persist_failed',
        ),
      ),
    );
    rpc.persisted = true;
    await storage.beforeExportSettings();
    await storage.beforeExportSettings();
    expect(changes, 1);
    expect(storage.accounts.single.authorization, rpc.values[local.id]);
  });

  for (final protocol in [false, true]) {
    test('123 已挂载只更换刷新令牌时清空残留访问令牌，协议=$protocol', () async {
      const local = StorageAccount(
        id: '123',
        backend: StorageBackend.openlist,
        driver: '123 Open',
        name: 'Drive',
        authorization: {
          'RefreshToken': 'old',
          'AccessToken': 'old-access',
          'token_updated_at': 3,
          'access_token_expires_at': 400,
        },
      );
      appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
      final rpc = _MergeRpc()
        ..protocol = protocol
        ..revision = 4
        ..values[local.id] = local.authorization;
      storage.configureOpenList(rpc, dataDir: dataDir.path);
      await storage.save(
        local.copyWith(
          authorization: {...local.authorization, 'RefreshToken': 'new'},
        ),
      );
      final request = rpc.calls
          .singleWhere((call) => call.$1 == 'saveAccount')
          .$2;
      expect(request.containsKey('expected_auth_revision'), protocol);
      expect(request['addition']['AccessToken'], '');
      expect(request['addition']['access_token_expires_at'], 0);
      expect(storage.accounts.single.authorization['RefreshToken'], 'new');
    });
  }

  test('115 新账号使用每秒两次的驱动限速，扫描与前台共享并发及冷却', () async {
    final rpc = _MergeRpc()..protocol = true;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    final saved = await storage.save(
      const StorageAccount(
        id: '',
        backend: StorageBackend.openlist,
        driver: '115 Open',
        name: '115',
        authorization: {'access_token': 'access', 'refresh_token': 'refresh'},
      ),
    );
    expect(rpc.values[saved.id]!['limit_rate'], 2);
    expect(saved.authorization['limit_rate'], 2);
    final scheduler = storage.readSchedulerFor(saved);
    expect(scheduler.maxConcurrent, 3);
    expect(scheduler.minInterval, const Duration(milliseconds: 250));
    expect(scheduler.backgroundMinInterval, const Duration(milliseconds: 500));
    await scheduler.defer(retryAfter: '120');
    final store = storage.storeFor(saved.id);
    addTearDown(() => storage.release(store));
    await expectLater(
      store.list('/'),
      throwsA(
        isA<RemoteStorageException>().having(
          (error) => error.isRateLimited,
          '共享冷却',
          isTrue,
        ),
      ),
    );
    expect(rpc.calls.where((c) => c.$1 == 'list'), isEmpty);
  });

  test('115 旧默认限速按原版本迁移一次，重启不重复注册或轮换授权', () async {
    const old = StorageAccount(
      id: 'drive',
      backend: StorageBackend.openlist,
      driver: '115 Open',
      name: '115',
      authorization: {
        'access_token': 'access',
        'refresh_token': 'refresh',
        'auth_version': 'version-1',
        'auth_parents': ['version-0'],
        'token_updated_at': 80,
        'limit_rate': 1,
      },
    );
    final mounted = {
      ...old.authorization,
      'page_size': 300,
      'root_folder_id': '123',
    };
    final rpc = _MergeRpc()
      ..protocol = true
      ..revision = 7
      ..values[old.id] = mounted;
    appdata.settings[remoteStorageAccountsSetting] = [old.toJson()];
    var rotations = 0;
    storage.onAuthorizationChanged = () => rotations++;
    storage.configureOpenList(rpc, dataDir: dataDir.path);
    await storage.ensureInitialized();
    expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), isEmpty);
    final store = storage.storeFor(old.id);
    await Future.wait([store.list('/'), store.list('/books/')]);
    storage.release(store);
    final expected = {...old.authorization, 'limit_rate': 2.0};
    final request = rpc.calls.singleWhere((c) => c.$1 == 'saveAccount').$2;
    expect(request['expected_auth_revision'], 7);
    expect(request['addition'], {...mounted, 'limit_rate': 2.0});
    expect(storage.accounts.single.authorization, expected);
    expect(rotations, 0);
    expect(appdata.settings[appdataPendingOpenListAccountsKey], isNull);

    await appdata.loadDataForTesting(dataDir.path);
    storage.dispose();
    storage = RemoteStorageAccounts()
      ..configureOpenList(rpc, dataDir: dataDir.path)
      ..onAuthorizationChanged = () => rotations++;
    final reopened = storage.storeFor(old.id);
    addTearDown(() => storage.release(reopened));
    await reopened.list('/');
    expect(storage.accounts.single.authorization, expected);
    expect(rpc.calls.where((c) => c.$1 == 'saveAccount'), hasLength(1));
    expect(rotations, 0);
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

  test('异常记录不影响其他漫画库显示，编辑和删除同 ID 的有效库时保留原始异常记录', () async {
    const book = RemoteLibrary(
      id: 'one',
      sourceKey: 'source',
      accountId: 'missing',
      directories: ['/Comics/'],
      name: 'Books',
    );
    final other = {
      ...book.toJson(),
      'id': 'two',
      'sourceKey': 'second',
      'futureField': true,
    };
    final residual = <Object?>[
      null,
      'unknown',
      {'id': 'one', 'directories': 42},
      {
        'id': 'one',
        'directories': ['../bad'],
      },
      {'id': 'one', 'accountId': 'legacy-test'},
      {
        'id': 'one',
        'sourceKey': ' ',
        'accountId': 'a',
        'directories': ['/'],
      },
    ];
    appdata.settings[remoteLibrariesSetting] = [
      ...residual,
      book.toJson(),
      other,
    ];
    expect(RemoteComicLibraryRegistry.read().map((x) => x.id), ['one', 'two']);
    expect(storage.libraries.any((x) => x.accountId == 'legacy-test'), isTrue);
    final renamed = book.copyWith(name: 'Renamed');
    await storage.saveLibrary(renamed);
    expect(appdata.settings[remoteLibrariesSetting], [
      ...residual,
      renamed.toJson(),
      other,
    ]);
    await RemoteComicLibraryRegistry.remove(book.id);
    expect(appdata.settings[remoteLibrariesSetting], [...residual, other]);
    await RemoteComicLibraryRegistry.save(book);
    await storage.removeLibrary('two');
    final saved = jsonDecode(
      await File('${dataDir.path}/appdata.json').readAsString(),
    );
    expect(saved['settings'][remoteLibrariesSetting], [
      ...residual,
      book.toJson(),
    ]);
  });

  test('空白或非字符串路径不会挂载整个网盘，显式根路径仍然有效', () async {
    const root = RemoteLibrary(
      id: 'root',
      sourceKey: 'remote',
      accountId: 'account',
      directories: ['/'],
      name: 'Root',
    );
    final invalid = [
      for (final paths in [
        [' '],
        ['', '/Books/'],
        ['/Books/', 17],
      ])
        {...root.toJson(), 'directories': paths},
    ];
    appdata.settings[remoteLibrariesSetting] = invalid;
    expect(storage.mountableLibraries, isEmpty);
    expect(RemoteComicLibraryRegistry.read(), isEmpty);
    await storage.saveLibrary(root);
    expect(storage.mountableLibraries.single.directories, ['/']);
    expect(RemoteComicLibraryRegistry.read().single.directories, ['/']);
    await storage.removeLibrary(root.id);
    expect(appdata.settings[remoteLibrariesSetting], invalid);
  });

  test('编辑时拒绝覆盖无法识别的漫画库配置容器', () async {
    const value = {'newSchema': true};
    appdata.settings[remoteLibrariesSetting] = value;
    expect(RemoteComicLibraryRegistry.read(), isEmpty);
    await expectLater(storage.removeLibrary('one'), throwsFormatException);
    await expectLater(
      storage.saveLibrary(
        const RemoteLibrary(
          id: 'one',
          sourceKey: 'one',
          accountId: 'drive',
          directories: ['/books/'],
          name: '图书',
        ),
      ),
      throwsFormatException,
    );
    expect(appdata.settings[remoteLibrariesSetting], value);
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

  bool protocol = false;
  String? driver;
  final aliasRevisions = <String, int>{};
  int revision = 0;
  bool persisted = true;
  bool unconfirmed = false;
  String exchange = '';
  bool settled = false;
  String? committedVersion;
  Future<void> Function()? quiesce;
  Map<String, String?> refreshFields = const {'refresh_error_code': ''};
  Map<String, dynamic> row(String id) => {
    'id': id,
    if (driver != null) 'driver': driver,
    'addition': values[id],
    'status': statuses[id] ?? 'work',
    'disabled': disabled.contains(id),
    'auth_revision': aliasRevisions[id] ?? revision,
    'persisted': persisted,
    'auth_unconfirmed': unconfirmed,
    if (exchange.isNotEmpty) ...{
      'auth_exchange_id': exchange,
      'auth_exchange_settled': settled,
    },
    if (committedVersion != null) ...{
      'committed_auth_revision': 1,
      'committed_auth_version': committedVersion,
    },
    'auth_state': persisted ? 'ready' : 'pending',
    if (persisted)
      ...refreshFields
    else
      'refresh_error_code': 'auth_persist_failed',
  };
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
    if (method == 'initialize') {
      await initializationGate;
      if (protocol) {
        return {
          'data': {'auth_protocol': 1},
        };
      }
    }
    if (protocol && method == 'accounts') {
      final wait = beforeReturningAccounts;
      beforeReturningAccounts = null;
      if (wait != null) await wait();
      return {
        'data': {'accounts': values.keys.map(row).toList()},
      };
    }
    if (protocol && method == 'quiesceAccount') {
      final drain = quiesce;
      quiesce = null;
      await drain?.call();
      return {
        'data': {'quiesced': true},
      };
    }
    if (protocol && method == 'saveAccount') {
      if (saveError case final error?) return {'error': error};
      final id = request['id'] as String;
      if (request['expected_auth_revision'] != revision) {
        return {
          'error': {'code': 'auth_conflict'},
        };
      }
      final addition = Map<String, dynamic>.from(request['addition'] as Map);
      values[id] = onSave?.call(id, addition) ?? addition;
      revision++;
      if (!persisted) {
        return {
          'error': {'code': 'auth_persist_failed'},
        };
      }
      return {'data': row(id)};
    }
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
