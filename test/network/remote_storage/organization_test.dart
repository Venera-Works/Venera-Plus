import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'package:venera_plus/network/webdav.dart';

const _account = StorageAccount(
  id: 'account',
  backend: StorageBackend.openlist,
  driver: 'BaiduNetdisk',
  name: '百度',
  authorization: {},
);
const _source = RemoteEntry(
  name: 'A.cbz',
  path: '/A.cbz',
  isDirectory: false,
  eTag: '"version-1"',
  organizationVersion: 'native1',
);

const _idDrivers = ['115 Open', '123 Open', 'Quark', 'GoogleDrive'];

class _Rpc implements OpenListRpcClient {
  _Rpc(this.version, {this.idDirectories});
  final int? version;
  final bool? idDirectories;
  final writes = <Map<String, dynamic>>[];
  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    if (method == 'initialize') {
      return {
        'data': {
          'auth_protocol': 1,
          if (version != null) 'organization_protocol': version,
          'organization_drivers': {
            'BaiduNetdisk': {'create': true, 'move': true},
            if (idDirectories != null)
              for (final driver in _idDrivers)
                driver: {
                  'create': true,
                  'move': true,
                  if (idDirectories!) 'idDirectories': true,
                },
          },
        },
      };
    }
    if (method == 'accounts') {
      return {
        'data': {'accounts': []},
      };
    }
    if (method == 'listForOrganization') {
      return {
        'data': {
          'entries': [
            {
              'name': 'A.cbz',
              'path': '/A.cbz',
              'isDirectory': false,
              'organizationVersion': 'source-id',
            },
            {
              'name': 'Shortcut',
              'path': '/Shortcut',
              'isDirectory': false,
              'organizationBlocked': true,
            },
          ],
        },
      };
    }
    if (method == 'mkdirForOrganization') {
      writes.add(request);
      return {
        'data': {'created': true},
      };
    }
    if (method == 'moveForOrganization') {
      writes.add(request);
      if (idDirectories == true) {
        return {
          'error': {
            'code': 'organization_unconfirmed',
            'organizationPath': '/dest/A.cbz',
          },
        };
      }
      return {
        'data': {'moved': true},
      };
    }
    return {'data': {}};
  }
}

class _QuarkRpc implements OpenListRpcClient {
  static const destination = '/作品/metadata.json';
  static const temporary =
      '/作品/venera-organize-ABCDEFGHIJKLMNOPQRSTUVWXYZ.tmp.json';
  static const content = '{"title":"作品"}';
  String returnedPath = temporary;
  String? stage;
  String readback = content;
  bool occupied = false;
  bool renamed = false;
  int missing = 0;
  int uploads = 0;
  int reads = 0;
  int moves = 0;
  final submitted = Completer<void>();

  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    switch (method) {
      case 'createOrganizationText':
        uploads++;
        if (uploads == 1) submitted.complete();
        return {
          'error': {
            'code': 'organization_unconfirmed',
            'organizationPath': returnedPath,
            if (stage != null) 'organizationStage': stage,
          },
        };
      case 'listForOrganization':
        expect(request['path'], '/作品/');
        return {
          'data': {
            'entries': [
              if (missing-- <= 0 && !renamed)
                {
                  'path': temporary,
                  'name': temporary.split('/').last,
                  'size': utf8.encode(content).length,
                  'isDirectory': false,
                  'organizationVersion': 'verified-source',
                },
              if (occupied || renamed)
                {
                  'path': destination,
                  'name': 'metadata.json',
                  'isDirectory': false,
                },
            ],
          },
        };
      case 'readText':
        reads++;
        expect(request['path'], temporary);
        return {
          'data': {'content': readback},
        };
      case 'moveForOrganization':
        moves++;
        expect(request['path'], temporary);
        expect(request['sourceVersion'], 'verified-source');
        expect(request['destination'], destination);
        renamed = true;
        return {
          'data': {'moved': true},
        };
      case 'releaseTask':
      case 'cancel':
        return {'data': {}};
      default:
        fail('意外调用 $method');
    }
  }
}

class _Dav implements HttpClientAdapter {
  bool occupied = false;
  final writes = <RequestOptions>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.method == 'PROPFIND') {
      if (!occupied && options.uri.path != '/dav/A.cbz') {
        return ResponseBody.fromString('', 404);
      }
      return ResponseBody.fromString(
        '<D:multistatus xmlns:D="DAV:"><D:response><D:href>${options.uri.path}</D:href>'
        '<D:propstat><D:prop><D:resourcetype/><D:getetag>"version-1"</D:getetag>'
        '<D:getcontentlength>42</D:getcontentlength>'
        '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
        '</D:response></D:multistatus>',
        207,
        headers: {
          'content-type': ['application/xml'],
        },
      );
    }
    writes.add(options);
    await requestStream?.drain<void>();
    return ResponseBody.fromString('', 201);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  group('夸克元数据上传确认', () {
    late _QuarkRpc rpc;
    late OpenListFileStore store;
    Future<void> create() =>
        store.createOrganizationText(_QuarkRpc.destination, _QuarkRpc.content);

    setUp(() {
      rpc = _QuarkRpc();
      store = OpenListFileStore(
        const StorageAccount(
          id: 'quark',
          backend: StorageBackend.openlist,
          driver: 'Quark',
          name: '夸克',
          authorization: {},
        ),
        rpc,
        organizationSupport: () async => (create: true, move: true),
      );
    });

    test('旧内核目录晚到时只复查本次临时文件，核对内容并按版本完成一次改名', () async {
      rpc.missing = 1;
      await create();
      expect(rpc.uploads, 1);
      expect(rpc.reads, 1);
      expect(rpc.moves, 1);
      expect(rpc.renamed, isTrue);
    });
    test('文件内容不同不会改名，保留失败阶段和临时路径', () async {
      rpc.readback = '{"title":"别书"}';
      await expectLater(
        create(),
        throwsA(
          isA<RemoteStorageException>()
              .having(
                (error) => error.metadataStage,
                'stage',
                MetadataWriteStage.readBack,
              )
              .having(
                (error) => error.organizationPath,
                'path',
                _QuarkRpc.temporary,
              ),
        ),
      );
      expect(rpc.uploads, 1);
      expect(rpc.moves, 0);
    });
    test('同名目标出现时停止，不覆盖目标', () async {
      rpc.occupied = true;
      await expectLater(
        create(),
        throwsA(
          isA<RemoteStorageException>().having(
            (e) => e.code,
            'code',
            'conflict',
          ),
        ),
      );
      expect(rpc.moves, 0);
      expect(rpc.reads, 0);
    });
    test('不接续来自其他目录的同名临时文件', () async {
      rpc.returnedPath = _QuarkRpc.temporary.replaceFirst('/作品/', '/其他/');
      await expectLater(create(), throwsA(isA<RemoteStorageException>()));
      expect(rpc.reads, 0);
      expect(rpc.moves, 0);
    });
    test('内核返回失败阶段时不再发起写入，无法识别的阶段也不按旧协议接续', () async {
      for (final (code, stage) in [
        ('verify_rename', MetadataWriteStage.verifyRename),
        ('new_stage', MetadataWriteStage.unknown),
      ]) {
        rpc.stage = code;
        await expectLater(
          create(),
          throwsA(
            isA<RemoteStorageException>().having(
              (error) => error.metadataStage,
              'stage',
              stage,
            ),
          ),
        );
      }
      expect(rpc.uploads, 2);
      expect(rpc.moves, 0);
      expect(rpc.reads, 0);
    });
    test('取消后不继续核对或改名', () async {
      final done = expectLater(
        create(),
        throwsA(
          isA<RemoteStorageException>().having(
            (e) => e.code,
            'code',
            'cancelled',
          ),
        ),
      );
      await rpc.submitted.future;
      await store.cancelAll();
      await done;
      expect(rpc.reads, 0);
      expect(rpc.moves, 0);
    });
  });

  test('WebDAV 只允许有源版本的移动，拒绝已有目标并排他新建', () async {
    const account = StorageAccount(
      id: 'dav',
      backend: StorageBackend.webdav,
      driver: 'webdav',
      name: 'DAV',
      authorization: {'url': 'https://example.org/dav'},
    );
    final client = WebDavEndpoint(
      url: 'https://example.org/dav',
      user: '',
      password: '',
    ).createClient();
    final dav = _Dav();
    client.c.httpClientAdapter = dav;
    final store = WebDavFileStore(account, client: client);
    addTearDown(store.close);
    expect(
      store.canMoveForOrganization(
        const RemoteEntry(
          name: 'A.cbz',
          path: '/A.cbz',
          isDirectory: false,
          eTag: 'W/"1"',
        ),
      ),
      isFalse,
    );
    await store.moveForOrganization(_source, '/新 卷.cbz');
    final headers = dav.writes.single.headers;
    expect(dav.writes.single.method, 'MOVE');
    expect(headers['If-Match'], '"version-1"');
    expect(headers['Overwrite'], 'F');
    expect(
      headers['Destination'],
      'https://example.org/dav/%E6%96%B0%20%E5%8D%B7.cbz',
    );
    await store.createOrganizationText('/metadata.json', '{}');
    expect(dav.writes.last.headers['If-None-Match'], '*');
    dav.occupied = true;
    await expectLater(
      store.moveForOrganization(_source, '/Other.cbz'),
      throwsA(
        isA<RemoteStorageException>().having((e) => e.code, 'code', 'conflict'),
      ),
    );
    expect(dav.writes.length, 2);
  });

  test('旧内核及未知协议禁止整理写入，新内核按驱动声明能力', () async {
    final dir = await Directory.systemTemp.createTemp('organization-core-');
    App.dataPath = dir.path;
    addTearDown(() => dir.delete(recursive: true));
    for (final version in [null, 2, 1]) {
      final rpc = _Rpc(version);
      final manager = RemoteStorageAccounts(openListRpc: rpc);
      await manager.initialize(dataDir: dir.path);
      final store = manager.open(_account);
      expect(await store.organizationCapabilities(), (
        create: version == 1,
        move: version == 1,
      ));
      final other = manager.open(
        const StorageAccount(
          id: 'quark',
          backend: StorageBackend.openlist,
          driver: 'Quark',
          name: '夸克',
          authorization: {},
        ),
      );
      expect(
        await other.organizationCapabilities(),
        noOrganizationCapabilities,
      );
      if (version != 1) {
        await expectLater(
          store.moveForOrganization(_source, '/B.cbz'),
          throwsA(isA<RemoteStorageException>()),
        );
        expect(rpc.writes, isEmpty);
      }
      manager.release(store);
      manager.release(other);
      await manager.close();
    }
  });

  test('四种 ID 网盘仅在内核声明专用目录能力后才可写入，中断保留路径且不重放', () async {
    final dir = await Directory.systemTemp.createTemp('organization-id-');
    App.dataPath = dir.path;
    addTearDown(() => dir.delete(recursive: true));
    for (final enabled in [false, true]) {
      final rpc = _Rpc(1, idDirectories: enabled);
      final manager = RemoteStorageAccounts(openListRpc: rpc);
      await manager.initialize(dataDir: dir.path);
      for (final driver in _idDrivers) {
        final store = manager.open(
          StorageAccount(
            id: driver,
            backend: StorageBackend.openlist,
            driver: driver,
            name: driver,
            authorization: const {},
          ),
        );
        expect(await store.organizationCapabilities(), (
          create: enabled,
          move: enabled,
        ));
        if (!enabled) {
          await expectLater(
            store.mkdirForOrganization('/dest/'),
            throwsA(isA<RemoteStorageException>()),
          );
          await expectLater(
            store.moveForOrganization(_source, '/dest/B.cbz'),
            throwsA(isA<RemoteStorageException>()),
          );
          expect(rpc.writes, isEmpty);
        } else {
          final entries = await store.listForOrganization('/');
          expect(entries.first.organizationVersion, 'source-id');
          expect(entries.last.organizationBlocked, isTrue);
          expect(store.canMoveForOrganization(entries.last), isFalse);
          await store.mkdirForOrganization('/dest/');
          expect(rpc.writes.single['path'], '/dest');
          await expectLater(
            store.moveForOrganization(entries.first, '/dest/B.cbz'),
            throwsA(
              isA<RemoteStorageException>()
                  .having((e) => e.code, 'code', 'organization_unconfirmed')
                  .having((e) => e.organizationPath, 'path', '/dest/A.cbz'),
            ),
          );
          expect(rpc.writes, hasLength(2));
          expect(rpc.writes.last['sourceVersion'], 'source-id');
          rpc.writes.clear();
        }
        manager.release(store);
      }
      await manager.close();
    }
  });

  test('整理协议向新内核传递源版本和目标，不能使用普通上传替代', () async {
    final rpc = _Rpc(1);
    final store = OpenListFileStore(
      _account,
      rpc,
      organizationSupport: () async => (move: true, create: true),
    );
    await store.moveForOrganization(_source, '/B.cbz');
    expect(rpc.writes.single, containsPair('organization_protocol', 1));
    expect(rpc.writes.single, containsPair('sourceVersion', 'native1'));
    expect(rpc.writes.single, containsPair('destination', '/B.cbz'));
    await expectLater(
      store.moveForOrganization(_source, '/../unrelated'),
      throwsA(isA<RemoteStorageException>()),
    );
    expect(rpc.writes.length, 1);
  });
}
