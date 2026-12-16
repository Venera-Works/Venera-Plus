import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/storage/token_import.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'package:venera_plus/network/webdav.dart';

void main() {
  test('同名异号的独立授权反复导入不改变原 ID，可信后继仍可迁移', () {
    final local = _account.copyWith(
      id: 'z',
      authorization: {
        'refresh_token': 'A',
        'auth_version': 'a',
        'token_updated_at': 1,
      },
    );
    final other = local.copyWith(
      id: 'a',
      authorization: {
        'refresh_token': 'other',
        'auth_version': 'independent',
        'token_updated_at': 999,
      },
    );
    var current = local;
    for (var i = 0; i < 3; i++) {
      final aliases = <String, String>{};
      current = mergeRemoteStorageAccounts(
        [current],
        [other],
        idAliases: aliases,
        replaceUnmatchedLocal: true,
      ).single;
      expect(current.toJson(), local.toJson());
      expect(aliases['z'], 'z');
      expect(aliases.containsKey('a'), isFalse);
    }
    final child = other.copyWith(
      authorization: {
        'refresh_token': 'B',
        'auth_version': 'b',
        'auth_parents': ['a'],
        'token_updated_at': 2,
      },
    );
    expect(
      mergeRemoteStorageAccounts([current], [child]).single.toJson(),
      child.toJson(),
    );
  });

  test('beta.9 取消前台与排空分离，终态到达前不能释放或宣称已结束', () async {
    final rpc = _WaitingRpc()..delayedTerminal = true;
    final group = OpenListTasks();
    final store = OpenListFileStore(_account, rpc, tasks: group);
    final call = expectLater(
      store.download('/remote', 'local'),
      throwsA(
        isA<RemoteStorageException>().having(
          (e) => e.code,
          'code',
          'cancelled',
        ),
      ),
    );
    await rpc.started.future;
    await store.cancelAll();
    await call;
    expect(await group.drain(Duration.zero), isFalse);
    expect(group.needsConfirmation, isTrue);
    expect(rpc.released.isCompleted, isFalse);
    rpc.terminal.complete();
    expect(await group.drain(const Duration(seconds: 2)), isTrue);
    expect(group.needsConfirmation, isFalse);
    expect(rpc.released.isCompleted, isTrue);
  });

  test('切换 RPC 时旧任务的迟到终态只能由原实例收尾', () async {
    final temp = await Directory.systemTemp.createTemp('venera-rpc-replace-');
    App.dataPath = temp.path;
    addTearDown(() => temp.delete(recursive: true));
    final old = _WaitingRpc()..delayedTerminal = true;
    final next = _WaitingRpc();
    final manager = RemoteStorageAccounts(openListRpc: old);
    addTearDown(manager.dispose);
    final previous = manager.open(_account);
    final cancelled = throwsA(
      isA<RemoteStorageException>().having(
        (error) => error.code,
        'code',
        'cancelled',
      ),
    );
    final call = expectLater(previous.download('/remote', 'local'), cancelled);
    await old.started.future;
    manager.configureOpenList(next);
    await call;
    await expectLater(previous.list('/'), cancelled);
    final fresh = manager.open(_account);
    await expectLater(
      fresh.list('/'),
      throwsA(
        isA<RemoteStorageException>().having(
          (error) => error.code,
          'code',
          'auth_refresh_uncertain',
        ),
      ),
    );
    expect(old.released.isCompleted, isFalse);
    old.terminal.complete();
    await old.released.future.timeout(const Duration(seconds: 2));
    await Future<void>.delayed(Duration.zero);
    expect(await fresh.list('/'), isEmpty);
    expect(next.cancelled, isEmpty);
  });

  test('取消后后台消费异步终态及授权版本才释放任务', () async {
    final rpc = _WaitingRpc()..delayedTerminal = true;
    final results = <(int?, String?)>[];
    final store = OpenListFileStore(
      _account,
      rpc,
      hasAuthProtocol: () => true,
      onAuthResult: (revision, code) async {
        if (revision != null) results.add((revision, code));
      },
    );
    final cancelled = expectLater(
      store.download('/remote', 'local'),
      throwsA(
        isA<RemoteStorageException>().having(
          (e) => e.code,
          'code',
          'cancelled',
        ),
      ),
    );
    await rpc.started.future;
    await store.cancelAll();
    await cancelled;
    expect(rpc.released.isCompleted, isFalse);
    rpc.terminal.complete();
    await rpc.released.future.timeout(const Duration(seconds: 2));
    expect(results, [(7, 'auth_refresh_uncertain')]);
  });

  test('跨端按祖先择新，逆时钟、同版和已分叉历史不会回退或串号', () {
    StorageAccount version(String key, int at, List<String> parents) =>
        _account.copyWith(
          authorization: {
            'refresh_token': key,
            'token_updated_at': at,
            'auth_version': key,
            'auth_parents': parents,
          },
        );
    final local = version('A', 900, ['base']);
    final next = version('B', 10, ['A', 'base']);
    StorageAccount merge(StorageAccount a, StorageAccount b) =>
        mergeRemoteStorageAccounts([a], [b]).single;
    expect(merge(local, next).authorization, next.authorization);
    expect(merge(next, local).authorization, next.authorization);
    for (final rejected in [
      version('sibling', 1000, ['base']),
      version('same', 1000, ['same']),
      version('bad', 1000, ['A', 'A']),
      version('different', 2000, []).copyWith(id: 'other'),
      version('invalid', 1000, [
        'A',
      ]).copyWith(status: StorageAuthorizationStatus.invalid),
      _account.copyWith(authorization: {'refresh_token': 'legacy'}),
    ]) {
      expect(merge(local, rejected).authorization, local.authorization);
    }
    final legacy = _account.copyWith(
      authorization: {'refresh_token': 'legacy', 'token_updated_at': 1},
    );
    expect(merge(legacy, local).authorization, local.authorization);
  });

  test('新协议只按错误码区分拒绝、服务错误、限流与落盘失败', () {
    for (final code in [
      'invalid_grant',
      'invalid_client',
      'auth_refresh_required',
      'rate_limited',
      'auth_refresh_uncertain',
      'auth_service_error',
      'auth_persist_failed',
      'auth_conflict',
      'operation_failed',
    ]) {
      final error = openListRpcError(
        {'code': code, 'message': 'HTTP 429: invalid_grant', 'retryAfter': 20},
        driver: 'BaiduNetdisk',
        structured: true,
      );
      expect(
        error.isAuthorizationFailure,
        ['invalid_client', 'invalid_grant'].contains(code),
      );
      expect(error.isRateLimited, code == 'rate_limited');
      expect(error.retryAfter, '20');
    }
    expect(
      openListRpcError(
        {'code': 'operation_failed', 'message': 'invalid_grant'},
        driver: 'GoogleDrive',
        structured: true,
      ).isAuthorizationFailure,
      isFalse,
    );
  });

  test('快照传输仅列目录、上传和下载，内容保持完整', () async {
    final directory = await Directory.systemTemp.createTemp('snapshot-webdav-');
    final adapter = _SnapshotDavAdapter();
    final client = WebDavEndpoint(
      url: 'https://example.com',
      user: '',
      password: '',
    ).createClient();
    client.c.httpClientAdapter = adapter;
    final store = WebDavFileStore(
      _webdavAccount,
      client: client,
      optimizeTransfers: true,
    );
    try {
      final input = File('${directory.path}/input');
      final output = File('${directory.path}/output');
      final bytes = List<int>.generate(100000, (i) => i % 251);
      await input.writeAsBytes(bytes);
      await store.list('/sync/');
      await store.upload(input.path, '/sync/data.venera');
      final progress = <RemoteTransferProgress>[];
      await store.download(
        '/sync/data.venera',
        output.path,
        onProgress: progress.add,
      );
      expect(await output.readAsBytes(), bytes);
      expect(adapter.methods, ['PROPFIND', 'PUT', 'GET']);
      expect(progress.last.completed, bytes.length);
      expect(progress.last.total, bytes.length);
    } finally {
      store.close();
      await directory.delete(recursive: true);
    }
    expect(adapter.closed, isTrue);
  });

  for (final digest in [false, true]) {
    test('快照上传在 ${digest ? 'Digest' : 'Basic'} 质询后重新发送完整文件流', () async {
      final directory = await Directory.systemTemp.createTemp('snapshot-auth-');
      final adapter = _SnapshotDavAdapter(
        challenge: digest ? 'Digest' : 'Basic',
      );
      final client = WebDavEndpoint(
        url: 'https://example.com',
        user: 'user',
        password: 'pass',
      ).createClient();
      client.c.httpClientAdapter = adapter;
      final store = WebDavFileStore(
        _webdavAccount,
        client: client,
        optimizeTransfers: true,
      );
      try {
        final input = File('${directory.path}/input');
        final bytes = utf8.encode('完整快照内容');
        await input.writeAsBytes(bytes);
        await store.upload(input.path, '/sync/data.venera');
        expect(adapter.methods, ['PUT', 'PUT']);
        expect(adapter.uploadBodies, [bytes, bytes]);
        expect(
          adapter.authorizations.last,
          startsWith(digest ? 'Digest ' : 'Basic '),
        );
      } finally {
        store.close();
        await directory.delete(recursive: true);
      }
    });
  }

  test('normalizes roots without collapsing parent child or case', () {
    expect(normalizeRemoteDirectories(['/A', '/B/C/', '/A/', '/a', '/封面%/']), [
      '/A/',
      '/B/C/',
      '/a/',
      '/封面%/',
    ]);
  });

  test('imports provider token forms into driver fields', () {
    for (final driver in openListSupportedDrivers) {
      if (driver == 'Quark') continue;
      final value = parseOpenListAuthorization(
        '{"access_token":"access","refresh_token":"refresh","client_uid":"id","client_key":"secret","app_id":"app","sign_key":"sign"}',
        driver: driver,
      );
      if (driver == '123 Open') {
        expect(value['AccessToken'], 'access');
        expect(value['RefreshToken'], 'refresh');
        expect(value['driver_txt'], '123cloud_oa');
      } else if (driver != 'BaiduNetdisk') {
        expect(value['client_id'], 'id');
        expect(value['client_secret'], 'secret');
      }
    }
  });

  test('canonicalizes Pascal tokens', () {
    final google = normalizeOpenListAuthorization({
      'AccessToken': 'old',
      'access_token': 'rotated',
      'RefreshToken': 'refresh',
    }, driver: 'GoogleDrive');
    expect(google['access_token'], 'rotated');
    expect(google.containsKey('AccessToken'), isFalse);

    final baidu = normalizeOpenListAuthorization({
      'access_token': 'new',
      'AccessToken': 'old',
      'refresh_token': 'refresh',
    }, driver: 'BaiduNetdisk');
    expect(baidu['AccessToken'], 'new');
    expect(baidu.containsKey('access_token'), isFalse);
  });

  test('official online API accounts only need a refresh token', () {
    for (final driver in ['BaiduNetdisk', '123 Open', 'Onedrive']) {
      final value = buildOpenListAuthorization(
        driver: driver,
        accessToken: '',
        refreshToken: ' refresh ',
      );
      expect(value['use_online_api'], isTrue);
      expect(
        value[driver == '123 Open' ? 'RefreshToken' : 'refresh_token'],
        'refresh',
      );
      expect(value.containsKey('client_id'), isFalse);
      expect(value.containsKey('ClientID'), isFalse);
    }
  });

  test('Google Drive replaces shared authorization with direct OAuth', () {
    final value = buildOpenListAuthorization(
      driver: 'GoogleDrive',
      accessToken: 'old-access',
      refreshToken: ' local-refresh ',
      clientId: ' local-id ',
      clientSecret: ' local-secret ',
      authorization: {
        'root_folder_id': 'comics',
        'use_online_api': true,
        'api_url_address': 'https://api.oplist.org/googleui/renewapi',
        'server_use': true,
        'driver_txt': 'googleui_go',
        'client_uid': 'old-client',
        'client_key': 'old-secret',
        'AccessToken': 'old-access',
        'RefreshToken': 'old-refresh',
      },
    );
    expect(value, {
      'root_folder_id': 'comics',
      'use_online_api': false,
      'api_url_address': '',
      'client_id': 'local-id',
      'client_secret': 'local-secret',
      'refresh_token': 'local-refresh',
    });
  });

  test('Quark uses Cookie authorization and preserves the root folder', () {
    final value = parseOpenListAuthorization(
      '{"Cookie":"__pus=old","root_folder_id":"123"}',
      driver: 'Quark',
    );
    expect(
      buildOpenListAuthorization(
        driver: 'Quark',
        accessToken: '',
        refreshToken: '',
        cookie: ' __pus=new; __puus=secret ',
        authorization: value,
      ),
      {'cookie': '__pus=new; __puus=secret', 'root_folder_id': '123'},
    );
  });

  test('edited tokens replace old aliases and retain account settings', () {
    for (final driver in ['BaiduNetdisk', '123 Open']) {
      final value = buildOpenListAuthorization(
        driver: driver,
        accessToken: '',
        refreshToken: 'new-refresh',
        authorization: const {
          'AccessToken': 'old-access',
          'RefreshToken': 'old-refresh',
          'root_folder_id': 'folder',
          'use_online_api': false,
        },
      );
      expect(value.values, isNot(contains('old-access')));
      expect(value.values, isNot(contains('old-refresh')));
      expect(value['root_folder_id'], 'folder');
      expect(value['use_online_api'], isFalse);
      expect(
        value[driver == '123 Open' ? 'RefreshToken' : 'refresh_token'],
        'new-refresh',
      );
    }
  });

  test('only explicit authentication errors invalidate an authorization', () {
    expect(
      const RemoteStorageException(
        'expired',
        code: '401',
      ).isAuthorizationFailure,
      isTrue,
    );
    expect(
      const RemoteStorageException(
        'denied',
        code: 'invalid_token',
      ).isAuthorizationFailure,
      isTrue,
    );
    expect(
      const RemoteStorageException(
        'directory denied',
        code: '403',
      ).isAuthorizationFailure,
      isFalse,
    );
  });

  test('invalid local account accepts matching imported credentials only', () {
    const local = StorageAccount(
      id: 'same',
      backend: StorageBackend.openlist,
      driver: 'GoogleDrive',
      name: 'old',
      authorization: {'refresh_token': 'expired'},
      status: StorageAuthorizationStatus.invalid,
    );
    const incoming = StorageAccount(
      id: 'same',
      backend: StorageBackend.openlist,
      driver: 'GoogleDrive',
      name: 'new',
      authorization: {'refresh_token': 'fresh'},
      status: StorageAuthorizationStatus.valid,
    );
    const mismatched = StorageAccount(
      id: 'same',
      backend: StorageBackend.openlist,
      driver: 'Onedrive',
      name: 'wrong',
      authorization: {'refresh_token': 'wrong'},
      status: StorageAuthorizationStatus.valid,
    );
    final accepted = mergeRemoteStorageAccounts([local], [incoming]).single;
    expect(accepted.authorization['refresh_token'], 'fresh');
    expect(accepted.driver, 'GoogleDrive');
    final rejected = mergeRemoteStorageAccounts([local], [mismatched]).single;
    expect(rejected.authorization['refresh_token'], 'expired');
    expect(rejected.driver, 'GoogleDrive');
  });

  for (final driver in [
    'webdav',
    'BaiduNetdisk',
    'Quark',
    '115 Open',
    '123 Open',
    'Onedrive',
    'GoogleDrive',
  ]) {
    test('$driver merges same-name accounts with different device ids', () {
      final local = StorageAccount(
        id: 'z-local',
        backend: driver == 'webdav'
            ? StorageBackend.webdav
            : StorageBackend.openlist,
        driver: driver,
        name: 'My Drive',
        authorization: const {'credential': 'local-valid'},
        status: StorageAuthorizationStatus.valid,
      );
      final incoming = local.copyWith(
        id: 'a-remote',
        name: ' my DRIVE ',
        authorization: {'credential': 'remote'},
      );
      final aliases = <String, String>{};
      final merged = mergeRemoteStorageAccounts(
        [local],
        [incoming],
        idAliases: aliases,
      ).single;
      expect(merged.id, incoming.id);
      expect(merged.name, 'my DRIVE');
      expect(merged.authorization, local.authorization);
      expect(aliases, {'z-local': 'a-remote', 'a-remote': 'a-remote'});

      final reverse = mergeRemoteStorageAccounts([incoming], [local]).single;
      expect(reverse.id, merged.id);
      expect(reverse.authorization, incoming.authorization);
      expect(
        mergeRemoteStorageAccounts([merged], [local, incoming]),
        hasLength(1),
      );
    });
  }

  test(
    'merging existing duplicates repairs transitive ids and invalid credentials',
    () {
      final expired = _account.copyWith(
        id: 'z',
        authorization: {'refresh_token': 'expired'},
        status: StorageAuthorizationStatus.invalid,
        statusMessage: 'expired',
      );
      final valid = expired.copyWith(
        id: 'm',
        authorization: {'refresh_token': 'valid'},
        status: StorageAuthorizationStatus.valid,
        clearStatusMessage: true,
      );
      final aliases = <String, String>{};
      final merged = mergeRemoteStorageAccounts(
        [expired, valid],
        [
          valid.copyWith(id: 'a', authorization: {'refresh_token': 'remote'}),
        ],
        idAliases: aliases,
      ).single;
      expect(merged.id, 'a');
      expect(merged.authorization, valid.authorization);
      expect(merged.status, StorageAuthorizationStatus.valid);
      expect(merged.statusMessage, isNull);
      expect(aliases, {'z': 'a', 'm': 'a', 'a': 'a'});
    },
  );

  test('same-name different providers remain separate with unique names', () {
    const other = StorageAccount(
      id: 'other',
      backend: StorageBackend.openlist,
      driver: 'Onedrive',
      name: 'Drive',
      authorization: {},
    );
    final merged = mergeRemoteStorageAccounts(
      [other, _account],
      [_account.copyWith(id: 'duplicate')],
    );
    expect(merged, hasLength(2));
    expect(merged.map((account) => account.name), ['Drive', 'Drive (2)']);
    expect(merged.map((account) => account.driver), [
      'Onedrive',
      'GoogleDrive',
    ]);
    expect(
      mergeRemoteStorageAccounts(merged, [
        other,
        _account,
      ]).map((account) => account.toJson()),
      merged.map((account) => account.toJson()),
    );
  });

  test('renaming a synchronized account matches its existing id', () {
    final local = _account.copyWith(authorization: {'refresh_token': 'local'});
    final incoming = local.copyWith(
      name: 'Renamed',
      authorization: {'refresh_token': 'remote'},
    );
    final result = mergeRemoteStorageAccounts([local], [incoming]).single;
    expect(result.id, local.id);
    expect(result.name, 'Renamed');
    expect(result.authorization, local.authorization);
  });

  test('native rotated credentials clear stale invalid status', () {
    const stale = StorageAccount(
      id: 'same',
      backend: StorageBackend.openlist,
      driver: 'GoogleDrive',
      name: 'Drive',
      authorization: {'refresh_token': 'old'},
      status: StorageAuthorizationStatus.invalid,
    );
    final refreshed = applyNativeAuthorization(stale, {'refresh_token': 'new'});
    expect(refreshed.status, StorageAuthorizationStatus.unknown);
    expect(refreshed.authorization['refresh_token'], 'new');
  });

  test('native default fields do not clear invalid authorization status', () {
    const stale = StorageAccount(
      id: 'same',
      backend: StorageBackend.openlist,
      driver: '123 Open',
      name: 'Drive',
      authorization: {'AccessToken': 'access', 'RefreshToken': 'refresh'},
      status: StorageAuthorizationStatus.invalid,
    );
    final unchanged = applyNativeAuthorization(stale, {
      'AccessToken': 'access',
      'RefreshToken': 'refresh',
      'driver_txt': '123cloud_oa',
      'server_use': true,
    });
    expect(unchanged.status, StorageAuthorizationStatus.invalid);
    expect(unchanged.authorization['driver_txt'], '123cloud_oa');

    final refreshed = applyNativeAuthorization(stale, {
      'AccessToken': 'access',
      'RefreshToken': 'rotated',
      'driver_txt': '123cloud_oa',
    });
    expect(refreshed.status, StorageAuthorizationStatus.unknown);
  });

  for (final driver in [
    'BaiduNetdisk',
    '115 Open',
    'Onedrive',
    'GoogleDrive',
  ]) {
    test('$driver 按版本整组恢复，旧快照仅能修复已失效的旧授权', () {
      StorageAccount grant(String label, [int? version]) => StorageAccount(
        id: 'same',
        backend: StorageBackend.openlist,
        driver: driver,
        name: 'Drive',
        oauthCallbackUrl: 'https://example.invalid/$label',
        authorization: {
          'refresh_token': 'refresh-$label',
          if (driver == '115 Open') 'access_token': 'access-$label',
          if (driver == 'BaiduNetdisk' && label == 'local')
            'AccessToken': 'access-$label',
          'token_updated_at': ?version,
          if (label == 'local') 'root_folder_id': 'local-only',
        },
      );
      StorageAccount merge(StorageAccount local, StorageAccount remote) =>
          mergeRemoteStorageAccounts(
            [local],
            [remote],
            replaceUnmatchedLocal: true,
          ).single;
      final newer = grant('new', 20);
      for (final status in [
        StorageAuthorizationStatus.valid,
        StorageAuthorizationStatus.unknown,
      ]) {
        final local = grant(
          'local',
          10,
        ).copyWith(status: status, statusMessage: 'old status');
        expect(merge(local, newer).toJson(), newer.toJson());
        expect(merge(newer, local).toJson(), newer.toJson());
        expect(merge(local, grant('old')).toJson(), local.toJson());
        expect(
          merge(
            local,
            newer.copyWith(status: StorageAuthorizationStatus.invalid),
          ).toJson(),
          local.toJson(),
        );
        for (final invalid in [
          {'refresh_token': '  '},
          {'refresh_token': 42},
          {'driver_txt': 'wrong-provider'},
          if (driver == '115 Open') {'access_token': ''},
          if (driver == 'GoogleDrive')
            {'use_online_api': false, 'client_id': 'incomplete'},
        ]) {
          expect(
            merge(
              local,
              newer.copyWith(
                authorization: {...newer.authorization, ...invalid},
              ),
            ).toJson(),
            local.toJson(),
          );
        }
      }
      final legacy = grant('local');
      final invalid = legacy.copyWith(
        status: StorageAuthorizationStatus.invalid,
      );
      expect(merge(legacy, grant('other')).toJson(), legacy.toJson());
      expect(merge(legacy, newer).toJson(), newer.toJson());
      expect(merge(invalid, grant('other')).toJson(), grant('other').toJson());
      expect(merge(invalid, legacy).toJson(), invalid.toJson());
      final wrong = StorageAccount(
        id: legacy.id,
        backend: legacy.backend,
        driver: 'Quark',
        name: 'Drive',
        authorization: newer.authorization,
      );
      expect(merge(legacy, wrong).toJson(), legacy.toJson());
    });
  }

  test('Google 自建客户端整组替换，不能从不完整快照或内核旧公共挂载拼接', () {
    StorageAccount client(String label, int version) => _account.copyWith(
      authorization: {
        'client_id': 'id-$label',
        'client_secret': 'secret-$label',
        'refresh_token': 'refresh-$label',
        'use_online_api': false,
        'api_url_address': '',
        'token_updated_at': version,
      },
    );
    final local = client('old', 1);
    final newer = client('new', 2);
    expect(
      mergeRemoteStorageAccounts([local], [newer]).single.toJson(),
      newer.toJson(),
    );
    for (final bad in [
      {...newer.authorization, 'client_secret': ''},
      {...newer.authorization, 'use_online_api': true},
      {'refresh_token': 'public', 'token_updated_at': 3},
    ]) {
      expect(
        mergeRemoteStorageAccounts(
          [local],
          [newer.copyWith(authorization: bad)],
        ).single.toJson(),
        local.toJson(),
      );
    }
    for (final stale in [
      newer.authorization,
      {'refresh_token': 'public'},
      {...local.authorization, 'access_token': 'memory-only'},
    ]) {
      expect(applyNativeAuthorization(local, stale).toJson(), local.toJson());
    }
  });

  test('Google 旧公共方案仅在明确使用官方在线地址时忽略闲置客户端字段', () {
    final legacy = _account.copyWith(
      authorization: {
        'refresh_token': 'old',
        'use_online_api': true,
        'api_url_address': 'https://api.oplist.org/googleui/renewapi',
        'client_uid': 'unused-id',
        'client_key': 'unused-key',
        'token_updated_at': 1,
      },
    );
    final next = legacy.copyWith(
      authorization: {
        ...legacy.authorization,
        'refresh_token': 'new',
        'token_updated_at': 2,
      },
    );
    expect(
      mergeRemoteStorageAccounts([legacy], [next]).single.toJson(),
      next.toJson(),
    );
    final wrong = next.copyWith(
      authorization: {
        ...next.authorization,
        'api_url_address': 'https://example.invalid/renew',
      },
    );
    expect(
      mergeRemoteStorageAccounts([legacy], [wrong]).single.toJson(),
      legacy.toJson(),
    );
    expect(
      applyNativeAuthorization(legacy, {
        'refresh_token': 'old',
        'use_online_api': true,
        'client_id': 'unused-id',
        'client_secret': 'unused-key',
        'api_url_address': 'https://api.oplist.org/googleui/renewapi',
      }).toJson(),
      legacy.toJson(),
    );
  });

  test('同 ID 的 QuarkOpen 只允许升级到带有效 Cookie 的 Quark', () {
    const old = StorageAccount(
      id: 'q',
      backend: StorageBackend.openlist,
      driver: 'QuarkOpen',
      name: 'Quark',
      authorization: {'refresh_token': 'old'},
    );
    const upgraded = StorageAccount(
      id: 'q',
      backend: StorageBackend.openlist,
      driver: 'Quark',
      name: 'Quark',
      authorization: {'cookie': 'session=fake'},
    );
    expect(
      mergeRemoteStorageAccounts([old], [upgraded]).single.toJson(),
      upgraded.toJson(),
    );
    expect(
      mergeRemoteStorageAccounts([upgraded], [old]).single.toJson(),
      upgraded.toJson(),
    );
    for (final bad in [
      upgraded.copyWith(authorization: {'cookie': '  '}),
      upgraded.copyWith(status: StorageAuthorizationStatus.invalid),
    ]) {
      expect(
        mergeRemoteStorageAccounts([old], [bad]).single.toJson(),
        old.toJson(),
      );
    }
  });

  test('仅支持在线刷新且明确报告空令牌的驱动判定为授权失败', () {
    const message =
        'failed init storage: empty token returned from official API, a wrong refresh token may have been used';
    for (final driver in [
      'BaiduNetdisk',
      'Onedrive',
      'GoogleDrive',
      '115 Open',
      '123 Open',
      'Quark',
    ]) {
      final error = openListRpcError({
        'code': 'operation_failed',
        'message': message,
      }, driver: driver);
      expect(
        error.isAuthorizationFailure,
        ['BaiduNetdisk', 'Onedrive', 'GoogleDrive'].contains(driver),
      );
    }
    final cause = message.substring('failed init storage: '.length);
    for (final prefix in [
      'failed to list objs',
      'failed get link',
      'failed to get file: failed get dir: failed to list objs',
    ]) {
      expect(
        openListRpcError({
          'code': 'operation_failed',
          'message': '$prefix: $cause',
        }, driver: 'BaiduNetdisk').isAuthorizationFailure,
        isTrue,
      );
    }
    for (final (code, detail) in [
      ('rate_limited', message),
      ('403', message),
      ('429', message),
      ('operation_failed', 'HTTP 403: $message'),
      ('operation_failed', 'failed get link: HTTP 429: $cause'),
      ('operation_failed', 'failed to list objs: $cause: network timeout'),
      ('operation_failed', 'failed init storage: network timeout'),
      ('operation_failed', 'too many requests'),
    ]) {
      expect(
        openListRpcError({
          'code': code,
          'message': detail,
        }, driver: 'BaiduNetdisk').isAuthorizationFailure,
        isFalse,
      );
    }
    const old = StorageAccount(
      id: 'drive',
      backend: StorageBackend.openlist,
      driver: 'BaiduNetdisk',
      name: 'Drive',
      authorization: {'refresh_token': 'old'},
      statusMessage: message,
    );
    final fresh = old.copyWith(
      authorization: {'refresh_token': 'fresh'},
      clearStatusMessage: true,
    );
    expect(
      mergeRemoteStorageAccounts([old], [fresh]).single.toJson(),
      fresh.toJson(),
    );
    expect(
      mergeRemoteStorageAccounts([fresh], [old]).single.toJson(),
      fresh.toJson(),
    );
  });

  test('123 保留整组过期时间和旧客户端配置，夸克与 WebDAV 不跟随时间戳切换', () {
    const previous = StorageAccount(
      id: 'drive',
      backend: StorageBackend.openlist,
      driver: '123 Open',
      name: 'Drive',
      authorization: {'ClientID': 'old-id', 'ClientSecret': 'old-key'},
    );
    final next = previous.copyWith(
      authorization: {
        ...previous.authorization,
        'AccessToken': 'new',
        'token_updated_at': 10,
        'access_token_expires_at': 50,
      },
    );
    expect(
      mergeRemoteStorageAccounts([previous], [next]).single.toJson(),
      next.toJson(),
    );
    expect(
      mergeRemoteStorageAccounts([next], [previous]).single.toJson(),
      next.toJson(),
    );
    for (final (backend, driver, key) in [
      (StorageBackend.openlist, 'Quark', 'cookie'),
      (StorageBackend.webdav, 'webdav', 'password'),
    ]) {
      final local = StorageAccount(
        id: 'local',
        backend: backend,
        driver: driver,
        name: 'Drive',
        authorization: {key: 'local'},
      );
      final remote = local.copyWith(
        authorization: {key: 'remote', 'token_updated_at': 100},
      );
      expect(
        mergeRemoteStorageAccounts([local], [remote]).single.toJson(),
        local.toJson(),
      );
    }
  });

  test('异步终态保留限流与授权序号，写入不会因授权失败重放', () async {
    for (final code in [
      'rate_limited',
      'invalid_grant',
      'auth_refresh_uncertain',
    ]) {
      final rpc = _Rpc()..terminalCode = code;
      var recoveries = 0;
      int? observed;
      final store = OpenListFileStore(
        _account,
        rpc,
        hasAuthProtocol: () => true,
        onAuthResult: (revision, _) async {
          observed = revision;
        },
        canCheckBaidu: () => true,
        checkBaidu: () async {
          recoveries++;
          return true;
        },
      );
      await expectLater(
        store.upload('local', '/remote'),
        throwsA(
          isA<RemoteStorageException>()
              .having((e) => e.code, 'code', code)
              .having((e) => e.retryAfter, 'retryAfter', '30')
              .having(
                (e) => e.isAuthorizationFailure,
                'invalid',
                code == 'invalid_grant',
              ),
        ),
      );
      expect(observed, 9);
      expect(rpc.uploads, 1);
      expect(recoveries, 0);
      expect(rpc.released, isTrue);
    }
  });

  test('transfer reports native error even when task is marked done', () async {
    final rpc = _Rpc();
    final store = OpenListFileStore(_account, rpc);
    await expectLater(
      store.upload('local', '/remote'),
      throwsA(isA<RemoteStorageException>()),
    );
    expect(rpc.transferTaskId, isNotEmpty);
    expect(rpc.released, isTrue);
  });

  test('cancelAll cancels caller generated task ids', () async {
    final rpc = _WaitingRpc();
    final store = OpenListFileStore(_account, rpc);
    final future = store.download('/remote', 'local');
    await Future<void>.delayed(Duration.zero);
    await store.cancelAll();
    expect(rpc.cancelled, isNotEmpty);
    await expectLater(future, throwsA(isA<RemoteStorageException>()));
  });

  test(
    'cancelAll retains early cancellation for list and text reads',
    () async {
      final rpc = _BlockingOperationRpc();
      final store = OpenListFileStore(_account, rpc);
      final list = store.list('/');
      final text = store.readText('/metadata.json');
      await Future<void>.delayed(Duration.zero);
      await store.cancelAll();
      expect(rpc.cancelled, containsAll(rpc.operationTasks));
      rpc.complete();
      await expectLater(list, throwsA(isA<RemoteStorageException>()));
      await expectLater(text, throwsA(isA<RemoteStorageException>()));
      for (final task in rpc.operationTasks) {
        expect(rpc.cancelled.where((item) => item == task), hasLength(1));
      }
      expect(rpc.released, containsAll(rpc.operationTasks));
    },
  );
}

const _account = StorageAccount(
  id: 'account',
  backend: StorageBackend.openlist,
  driver: 'GoogleDrive',
  name: 'Drive',
  authorization: {},
);

const _webdavAccount = StorageAccount(
  id: 'webdav',
  backend: StorageBackend.webdav,
  driver: 'webdav',
  name: 'WebDAV',
  authorization: {'url': 'https://example.com'},
);

class _SnapshotDavAdapter implements HttpClientAdapter {
  _SnapshotDavAdapter({this.challenge});
  final String? challenge;
  final methods = <String>[];
  final uploadBodies = <List<int>>[];
  final authorizations = <String>[];
  var closed = false;
  List<int> content = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    methods.add(options.method);
    final bytes = requestStream == null
        ? <int>[]
        : await requestStream.expand((bytes) => bytes).toList();
    if (options.method == 'PUT') {
      uploadBodies.add(bytes);
      authorizations.add(options.headers['authorization'] as String? ?? '');
      if (challenge != null && uploadBodies.length == 1) {
        return ResponseBody.fromString(
          '',
          401,
          headers: {
            'www-authenticate': [
              challenge == 'Digest'
                  ? 'Digest realm="backup", nonce="nonce", qop="auth", algorithm=MD5'
                  : 'Basic realm="backup"',
            ],
          },
        );
      }
      content = bytes;
      return ResponseBody.fromString('', 201);
    }
    if (options.method == 'GET') {
      return ResponseBody(
        Stream.value(Uint8List.fromList(content)),
        200,
        headers: {
          'content-length': ['${content.length}'],
        },
      );
    }
    return ResponseBody.fromString(
      '<D:multistatus xmlns:D="DAV:"><D:response><D:href>/sync/</D:href>'
      '<D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype>'
      '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
      '</D:response></D:multistatus>',
      207,
      headers: {
        'content-type': ['application/xml'],
      },
    );
  }

  @override
  void close({bool force = false}) => closed = true;
}

class _Rpc implements OpenListRpcClient {
  String? terminalCode;
  int uploads = 0;
  String? transferTaskId;
  var released = false;
  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    if (method == 'upload') {
      uploads++;
      transferTaskId = request['taskId'] as String;
      return const {'data': {}};
    }
    if (method == 'taskStatus') {
      return {
        'data': {
          'done': true,
          if (terminalCode != null) 'auth_revision': 9,
          'error': {
            'code': terminalCode ?? 'failed',
            'message': 'failed',
            if (terminalCode != null) 'retryAfter': '30',
          },
        },
      };
    }
    if (method == 'releaseTask') {
      released = true;
      return const {'data': {}};
    }
    return const {'data': {}};
  }
}

class _WaitingRpc implements OpenListRpcClient {
  bool delayedTerminal = false;
  final started = Completer<void>();
  final released = Completer<void>();
  final terminal = Completer<void>();
  final cancelled = <String>[];
  var _done = false;
  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    if (method == 'download') return const {'data': {}};
    if (delayedTerminal && method == 'taskStatus') {
      if (!started.isCompleted) started.complete();
      await terminal.future;
      return {
        'data': {
          'done': true,
          'auth_revision': 7,
          'error': {'code': 'auth_refresh_uncertain'},
        },
      };
    }
    if (delayedTerminal && method == 'releaseTask') released.complete();
    if (method == 'cancel') {
      cancelled.add(request['taskId'] as String);
      _done = true;
      return const {'data': {}};
    }
    if (method == 'taskStatus') {
      return {
        'data': {'done': _done},
      };
    }
    return const {'data': {}};
  }
}

class _BlockingOperationRpc implements OpenListRpcClient {
  final gate = Completer<void>();
  final operationTasks = <String>[];
  final cancelled = <String>[];
  final released = <String>[];

  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    if (method == 'list' || method == 'readText') {
      operationTasks.add(request['taskId'] as String);
      await gate.future;
      return method == 'list'
          ? const {
              'data': {'entries': []},
            }
          : const {
              'data': {'content': '{}'},
            };
    }
    if (method == 'cancel') {
      cancelled.add(request['taskId'] as String);
      return const {'data': {}};
    }
    if (method == 'releaseTask') {
      released.add(request['taskId'] as String);
      return const {'data': {}};
    }
    return const {'data': {}};
  }

  void complete() => gate.complete();
}
