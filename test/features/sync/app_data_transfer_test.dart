import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart'
    show ComicSourceManager, ComicSourceParseException, SourceFileMetadata;
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/js_engine.dart';
import 'package:venera_plus/foundation/keyword_rule.dart';
import 'package:venera_plus/foundation/search_history.dart';
import 'package:venera_plus/network/cookie_jar.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'package:webdav_client/webdav_client.dart' as dav;
import 'package:zip_flutter/zip_flutter.dart';

import '../comic_source/source_lifecycle_test.dart' show script;

const bool _ciRequireNativeZip = bool.fromEnvironment(
  'CI_REQUIRE_NATIVE_ZIP',
  defaultValue: false,
);

String? _loadNativeZipFailure() {
  final libraryPath = Platform.isWindows
      ? 'zip_flutter.dll'
      : Platform.isLinux
      ? 'libzip_flutter.so'
      : 'zip_flutter.framework/zip_flutter';
  try {
    if (Platform.isWindows) {
      for (final buildDir in [
        'build/windows/x64/runner/Debug',
        'build/windows/x64/runner/Release',
      ]) {
        final build = Directory(buildDir).absolute.path;
        if (File('$build/zip_flutter.dll').existsSync()) {
          DynamicLibrary.open('$build/zip_flutter.dll');
          break;
        }
      }
    } else if (Platform.isLinux) {
      for (final buildDir in [
        'build/linux/x64/debug/bundle/lib',
        'build/linux/x64/release/bundle/lib',
      ]) {
        final build = Directory(buildDir).absolute.path;
        if (File('$build/libzip_flutter.so').existsSync()) {
          DynamicLibrary.open('$build/libzip_flutter.so');
          break;
        }
      }
    }
    DynamicLibrary.open(libraryPath);
    return null;
  } catch (error) {
    return '$libraryPath: $error';
  }
}

final String? _nativeZipFailure = _loadNativeZipFailure();
var _nextArchiveId = 0;

Future<File> _createArchive(
  Directory root, {
  Map<String, String> textEntries = const {},
  Map<String, File> fileEntries = const {},
}) async {
  final archiveId = _nextArchiveId++;
  final inputDir = Directory(p.join(root.path, 'archive-input-$archiveId'))
    ..createSync(recursive: true);
  final archiveFile = File(p.join(root.path, 'archive-$archiveId.venera'));
  final entries = <List<String>>[];
  for (final entry in textEntries.entries) {
    final source = File(p.join(inputDir.path, entry.key));
    await source.parent.create(recursive: true);
    await source.writeAsString(entry.value);
    entries.add([entry.key, source.path]);
  }
  for (final entry in fileEntries.entries) {
    entries.add([entry.key, entry.value.path]);
  }
  final archivePath = archiveFile.path;
  await Isolate.run(() {
    final zipFile = ZipFile.open(archivePath);
    for (final entry in entries) {
      zipFile.addFile(entry[0], entry[1]);
    }
    zipFile.close();
  });
  return archiveFile;
}

Future<void> _extractInto(String path, String destination) =>
    Isolate.run(() => ZipFile.openAndExtract(path, destination));

Future<Directory> _extractArchive(File archive, Directory root) async {
  final extracted = Directory(
    p.join(root.path, 'extracted-${_nextArchiveId++}'),
  )..createSync(recursive: true);
  final archivePath = archive.path;
  final destinationPath = extracted.path;
  await _extractInto(archivePath, destinationPath);
  return extracted;
}

void _addHistory(String id, String title) {
  HistoryManager().addHistory(
    History.fromMap({
      'type': ComicType.local.value,
      'id': id,
      'title': title,
      'subtitle': '',
      'cover': '',
      'time': DateTime.now().millisecondsSinceEpoch,
      'ep': 1,
      'page': 1,
      'max_page': 1,
      'readEpisode': <String>[],
      'read_duration_ms': 0,
    }),
  );
}

String? _historyTitle(String id) {
  final database = sqlite3.open(p.join(App.dataPath, 'history.db'));
  try {
    final rows = database.select(
      'SELECT title FROM history WHERE id = ? AND type = ?',
      [id, ComicType.local.value],
    );
    return rows.isEmpty ? null : rows.first['title'] as String?;
  } finally {
    database.close();
  }
}

class _RollbackRpc implements OpenListRpcClient {
  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async => {'data': {}};
}

void main() {
  group('manual aggregate settings import', () {
    late Directory root;
    late File primary;
    late File archive;

    setUp(() async {
      root = Directory.systemTemp.createTempSync('venera-aggregate-import-');
      String? previousDataPath;
      String? previousCachePath;
      try {
        previousDataPath = App.dataPath;
        previousCachePath = App.cachePath;
      } on Error {
        // App paths may not be initialized yet.
      }
      final previousSettings = Map<String, dynamic>.from(
        appdata.toJson()['settings'],
      );
      final previousHistory = appdata.fullSearchHistory;
      final previousEntries = List.of(appdata.searchHistoryEntries);
      App.dataPath = App.cachePath = root.path;
      primary = File(p.join(root.path, 'appdata.json'));
      archive = File(p.join(root.path, 'snapshot.venera'));
      addTearDown(() async {
        configureAppDataArchiveExtractorForTesting(null);
        appdata.settings.replaceAll(previousSettings);
        appdata.setFullSearchHistory(previousHistory);
        appdata.searchHistoryEntries
          ..clear()
          ..addAll(previousEntries);
        App.dataPath = previousDataPath ?? Directory.systemTemp.path;
        App.cachePath = previousCachePath ?? Directory.systemTemp.path;
        await root.delete(recursive: true);
      });
      appdata.settings.replaceAll({
        'aggregateSearchMode': 'all',
        'aggregateSources': null,
      });
      await appdata.saveData(false);
      appdata.settings['aggregateSources'] = ['local-choice'];
      await appdata.saveData(false);
      configureAppDataArchiveExtractorForTesting((file, destination) async {
        final payload =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        await File(
          p.join(destination.path, 'appdata.json'),
        ).writeAsString(jsonEncode({'settings': payload['settings']}));
        if (payload['history'] case final String history) {
          await File(
            p.join(destination.path, 'history.db'),
          ).writeAsString(history);
        }
      });
    });

    test('本地换机恢复同步与归档位置和调度，清理旧通道基线，旧档缺字段不覆盖', () async {
      final previousImplicit = appdata.implicitData;
      DataSync.resetForTesting();
      DataSync.debugDisableWindowCloseHandler = true;
      addTearDown(() {
        DataSync.resetForTesting();
        appdata.implicitData = previousImplicit;
      });
      appdata.implicitData = {
        'webdavSyncMode': 'manual',
        'webdavSyncIntervalMinutes': 30,
        'webdavLastBackup': {'target': 'old', 'name': '1-10.venera'},
        'webdavSyncTarget': 'old',
      };
      const account = StorageAccount(
        id: 'drive',
        backend: StorageBackend.webdav,
        driver: 'webdav',
        name: 'My WebDAV',
        authorization: {
          'url': 'https://drive.test/dav',
          'user': 'local',
          'password': 'test',
        },
      );
      const location = RemoteLocation(accountId: 'drive', directory: '/Sync/');
      const backup = RemoteLocation(accountId: 'drive', directory: '/Archive/');
      await archive.writeAsString(
        jsonEncode({
          'settings': {
            remoteStorageAccountsSetting: [account.toJson()],
            'syncRemoteLocation': location.toJson(),
            'backupRemoteLocation': backup.toJson(),
            'webdavSyncMode': 'realtime',
            'webdavSyncIntervalMinutes': 15,
            'webdavSyncPending': false,
            'deviceId': 'from-other-device',
          },
        }),
      );
      final sync = DataSync();
      expect(await sync.importLocalBackup(archive), isTrue);
      expect(appdata.settings['syncRemoteLocation'], location.toJson());
      expect(appdata.settings['backupRemoteLocation'], backup.toJson());
      expect(appdata.settings['deviceId'], isNot('from-other-device'));
      expect(DataSync.mode, DataSyncMode.realtime);
      expect(DataSync.intervalMinutes, 15);
      expect(sync.needsInitialTransfer(location), isTrue);
      expect(sync.pauseReason, isNotNull);
      expect((await sync.downloadData(force: false)).data, isTrue);
      expect(sync.hasPendingChanges, isTrue);
      expect(appdata.implicitData, isNot(contains('webdavLastBackup')));
      expect(appdata.settings['lastSyncTime'], 0);
      await archive.writeAsString(
        jsonEncode({
          'settings': {'cacheSize': 789},
        }),
      );
      expect(await sync.importLocalBackup(archive), isTrue);
      expect(appdata.settings['syncRemoteLocation'], location.toJson());
      expect(appdata.settings['backupRemoteLocation'], backup.toJson());
      expect(DataSync.mode, DataSyncMode.realtime);
      expect(DataSync.intervalMinutes, 15);
    });

    test('本地恢复写入调度失败时回滚配置和运行状态', () async {
      final previousImplicit = appdata.implicitData;
      appdata.implicitData = {
        'webdavSyncMode': 'manual',
        'webdavSyncIntervalMinutes': 60,
      };
      addTearDown(() => appdata.implicitData = previousImplicit);
      final before = appdata.settings['cacheSize'];
      await archive.writeAsString(
        jsonEncode({
          'settings': {
            'cacheSize': 789,
            'webdavSyncMode': 'realtime',
            'webdavSyncIntervalMinutes': 15,
          },
        }),
      );
      await expectLater(
        importAppData(
          archive,
          restoreSyncPreferences: true,
          onSyncPreferencesRestored: () async {
            expect(DataSync.mode, DataSyncMode.realtime);
            appdata.implicitData['webdavSyncTarget'] = 'draft';
            throw StateError('write failed');
          },
        ),
        throwsStateError,
      );
      expect(appdata.settings['cacheSize'], before);
      expect(
        (jsonDecode(await primary.readAsString())['settings']
            as Map)['cacheSize'],
        isNot(789),
      );
      expect(DataSync.mode, DataSyncMode.manual);
      expect(DataSync.intervalMinutes, 60);
      expect(appdata.implicitData, isNot(contains('webdavSyncTarget')));
    });

    test('整包导入同刷新凭据的兑换保护，旧 valid 不清除，后继可恢复', () async {
      const local = StorageAccount(
        id: 'same-id',
        name: '本机',
        backend: StorageBackend.openlist,
        driver: 'BaiduNetdisk',
        authorization: {
          'refresh_token': 'A',
          'auth_version': 'a',
          'token_updated_at': 10,
        },
      );
      appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
      final manager = RemoteStorageAccounts.instance;
      Future<void> restore(StorageAccount item) async {
        await archive.writeAsString(
          jsonEncode({
            'settings': {
              remoteStorageAccountsSetting: [item.toJson()],
            },
          }),
        );
        await importAppData(archive);
        await appdata.loadDataForTesting(root.path);
      }

      await restore(
        local.copyWith(authUnconfirmed: true, authExchangeId: 'one'),
      );
      expect(manager.accounts.single.authUnconfirmed, isTrue);
      await restore(local.copyWith(status: StorageAuthorizationStatus.valid));
      expect(manager.accounts.single.authUnconfirmed, isTrue);
      await restore(
        local.copyWith(
          authorization: {
            'refresh_token': 'B',
            'auth_version': 'b',
            'auth_parents': ['a'],
            'token_updated_at': 3,
          },
        ),
      );
      expect(manager.accounts.single.authUnconfirmed, isFalse);
      expect(manager.accounts.single.authorization['refresh_token'], 'B');
    });

    for (final rename in [false, true]) {
      test('整包导入账号变更写盘失败后新连接可用，旧连接保持取消，改 ID=$rename', () async {
        const local = StorageAccount(
          id: 'z',
          name: '本机',
          backend: StorageBackend.openlist,
          driver: 'BaiduNetdisk',
          authorization: {'refresh_token': 'A'},
        );
        final manager = RemoteStorageAccounts.instance;
        manager.configureOpenList(_RollbackRpc());
        appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
        await appdata.saveData(false);
        final old = manager.storeFor('z');
        addTearDown(() => manager.release(old));
        await archive.writeAsString(
          jsonEncode({
            'settings': {
              remoteStorageAccountsSetting: [
                if (rename) local.copyWith(id: 'a').toJson(),
              ],
            },
          }),
        );
        final blocked = Directory(p.join(root.path, 'blocked'))..createSync();
        final io = Zone.current;
        var failed = false;
        await expectLater(
          IOOverrides.runZoned(
            () => importAppData(archive),
            createFile: (path) {
              if (!failed &&
                  path.endsWith('appdata.json.tmp') &&
                  manager.account('z') == null) {
                failed = true;
                return io.run(() => File(blocked.path));
              }
              return io.run(() => File(path));
            },
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(failed, isTrue);
        expect(manager.accounts.single.id, 'z');
        await expectLater(
          old.list('/'),
          throwsA(
            isA<RemoteStorageException>().having(
              (e) => e.code,
              'code',
              'cancelled',
            ),
          ),
        );
        final fresh = manager.storeFor('z');
        addTearDown(() => manager.release(fresh));
        expect(await fresh.list('/'), isEmpty);
      });
    }

    test('未确认授权不会替换本机可用授权，首次整包导入保留账号与书库引用并阻止重放', () async {
      const local = StorageAccount(
        id: 'existing',
        backend: StorageBackend.openlist,
        driver: 'BaiduNetdisk',
        name: '本机',
        authorization: {
          'refresh_token': 'working',
          'auth_version': 'a',
          'token_updated_at': 1,
        },
      );
      final uncertain = local.copyWith(
        authorization: {
          'refresh_token': 'temporary',
          'auth_version': 'b',
          'auth_parents': ['a'],
          'token_updated_at': 2,
        },
        authUnconfirmed: true,
      );
      final first = uncertain.copyWith(id: 'first', name: '首次');
      appdata.settings[remoteStorageAccountsSetting] = [local.toJson()];
      final data = jsonEncode({
        'settings': {
          remoteStorageAccountsSetting: [uncertain.toJson(), first.toJson()],
          remoteLibrariesSetting: [
            {
              'id': 'lib',
              'accountId': 'first',
              'name': '书库',
              'directories': ['/'],
            },
          ],
        },
      });
      expect(decodeSnapshotAuthorization(data, local), isNull);
      await archive.writeAsString(data);
      await importAppData(archive);
      await appdata.loadDataForTesting(root.path);
      final accounts = RemoteStorageAccounts.instance;
      expect(accounts.account(local.id)?.authorization, local.authorization);
      expect(accounts.account(first.id)?.authUnconfirmed, isTrue);
      expect(accounts.libraries.single.accountId, first.id);
      final store = accounts.storeFor(first.id);
      addTearDown(() => accounts.release(store));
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
    });

    test(
      'invalid settings fail preflight without replacing files or saving rollback',
      () async {
        final backup = File('${primary.path}.bak');
        final history = File(p.join(root.path, 'history.db'));
        await history.writeAsString('local history');
        final primaryBefore = await primary.readAsString();
        final backupBefore = await backup.readAsString();
        for (final settings in [
          {'aggregateSearchMode': 'subset', 'aggregateSources': 'alpha'},
          {'aggregateSearchMode': 'invalid', 'aggregateSources': <String>[]},
        ]) {
          await archive.writeAsString(
            jsonEncode({
              'settings': settings,
              'history': 'untrusted replacement',
            }),
          );
          await expectLater(importAppData(archive), throwsFormatException);
          expect(await primary.readAsString(), primaryBefore);
          expect(await backup.readAsString(), backupBefore);
          expect(await history.readAsString(), 'local history');
          expect(appdata.settings['aggregateSearchMode'], 'all');
          expect(appdata.settings['aggregateSources'], ['local-choice']);
        }
      },
    );

    test(
      'locally excluded aggregate settings do not participate in preflight',
      () async {
        appdata.settings['disableSyncFields'] =
            'aggregateSearchMode,aggregateSources';
        await archive.writeAsString(
          jsonEncode({
            'settings': {
              'cacheSize': 123,
              'aggregateSearchMode': 'invalid',
              'aggregateSources': 'alpha',
            },
          }),
        );
        await importAppData(archive);
        await appdata.loadDataForTesting(root.path);
        expect(appdata.settings['cacheSize'], 123);
        expect(appdata.settings['aggregateSearchMode'], 'all');
        expect(appdata.settings['aggregateSources'], ['local-choice']);
      },
    );
  });

  test('云端恢复归并账号并保留本机同步通道、调度及授权', () async {
    final root = Directory.systemTemp.createTempSync('venera-account-import-');
    String? previousDataPath;
    String? previousCachePath;
    try {
      previousDataPath = App.dataPath;
    } catch (_) {}
    try {
      previousCachePath = App.cachePath;
    } catch (_) {}
    final previousSettings = Map<String, dynamic>.from(
      appdata.toJson()['settings'] as Map,
    );
    App.dataPath = Directory(p.join(root.path, 'data')).path;
    App.cachePath = Directory(p.join(root.path, 'cache')).path;
    await Directory(App.dataPath).create();
    await Directory(App.cachePath).create();
    addTearDown(() async {
      configureAppDataArchiveExtractorForTesting(null);
      registerAppDataSettingsChangedHandler(null);
      appdata.settings.replaceAll(previousSettings);
      await appdata.saveData(false);
      App.dataPath = previousDataPath ?? Directory.systemTemp.path;
      App.cachePath = previousCachePath ?? Directory.systemTemp.path;
      await root.delete(recursive: true);
    });
    const local = StorageAccount(
      id: 'z-local-sync',
      backend: StorageBackend.openlist,
      driver: 'GoogleDrive',
      name: 'Local sync',
      authorization: {'refresh_token': 'local-valid-token'},
    );
    const incoming = StorageAccount(
      id: 'unused-cloud',
      backend: StorageBackend.openlist,
      driver: 'BaiduNetdisk',
      name: 'Unused cloud',
      authorization: {'refresh_token': 'incoming-token'},
    );
    final remote = local.copyWith(
      id: 'a-remote-sync',
      authorization: {...local.authorization, 'access_token': 'different'},
    );
    const library = RemoteLibrary(
      id: 'existing-library',
      sourceKey: 'existing-source',
      accountId: 'a-remote-sync',
      directories: ['/Comics/'],
      name: 'Library',
    );
    final previousImplicit = Map<String, dynamic>.of(appdata.implicitData);
    addTearDown(() => appdata.implicitData = previousImplicit);
    appdata.implicitData.addAll({
      'webdavSyncMode': 'manual',
      'webdavSyncIntervalMinutes': 60,
    });
    final syncLocation = {'accountId': local.id, 'directory': '/Local sync/'};
    appdata.settings.replaceAll({
      remoteStorageAccountsSetting: [local.toJson()],
      'syncRemoteLocation': syncLocation,
    });
    await appdata.saveData(false);
    var refreshed = false;
    registerAppDataSettingsChangedHandler(() => refreshed = true);
    configureAppDataArchiveExtractorForTesting((archive, destination) async {
      await File(p.join(destination.path, 'appdata.json')).writeAsString(
        jsonEncode({
          'settings': {
            'dataVersion': 1,
            remoteStorageAccountsSetting: [remote.toJson(), incoming.toJson()],
            remoteLibrariesSetting: [library.toJson()],
            'syncRemoteLocation': {
              'accountId': incoming.id,
              'directory': '/Other/',
            },
            'backupRemoteLocation': {
              'accountId': remote.id,
              'directory': '/Archives/',
            },
            'webdavSyncMode': 'scheduled',
            'webdavSyncIntervalMinutes': 5,
          },
        }),
      );
    });

    await importAppData(File(p.join(root.path, 'snapshot.venera')));

    final storage = RemoteStorageAccounts.instance;
    expect(storage.accounts, hasLength(2));
    expect(storage.account(local.id)?.authorization, local.authorization);
    expect(storage.account(incoming.id)?.toJson(), incoming.toJson());
    expect(appdata.settings['syncRemoteLocation'], syncLocation);
    expect(appdata.settings['backupRemoteLocation'], {
      'accountId': local.id,
      'directory': '/Archives/',
    });
    expect(DataSync.mode, DataSyncMode.manual);
    expect(DataSync.intervalMinutes, 60);
    expect(storage.libraries.single.toJson(), {
      ...library.toJson(),
      'accountId': local.id,
    });
    expect(refreshed, isTrue);
    await appdata.loadDataForTesting(App.dataPath);
    expect(storage.accounts, hasLength(2));
    expect(storage.account(local.id)?.authorization, local.authorization);
    expect(storage.libraries.single.toJson(), {
      ...library.toJson(),
      'accountId': local.id,
    });
    expect(storage.account(incoming.id)?.toJson(), incoming.toJson());
  });

  group(
    'App data transfer with native ZIP',
    () {
      late Directory root;
      late String previousDataPath;
      late String previousCachePath;
      late Directory fallbackRoot;
      late Map<String, dynamic> previousSettings;
      late Map<String, dynamic> previousImplicit;
      late Map<String, dynamic> previousAppData;
      late HistoryManager? previousHistory;
      late LocalFavoritesManager? previousFavorites;
      late SingleInstanceCookieJar? previousCookieJar;
      var initialDataPath = Directory.systemTemp.path;
      var initialCachePath = Directory.systemTemp.path;

      setUpAll(() {
        if (_ciRequireNativeZip && _nativeZipFailure != null) {
          fail(
            'CI_REQUIRE_NATIVE_ZIP=true requires zip_flutter native library, '
            'but it failed to load: $_nativeZipFailure',
          );
        }
        try {
          initialDataPath = App.dataPath;
        } catch (_) {}
        try {
          initialCachePath = App.cachePath;
        } catch (_) {}
        fallbackRoot = Directory.systemTemp.createTempSync(
          'venera-app-data-transfer-fallback-',
        );
        App.dataPath = (Directory(
          p.join(fallbackRoot.path, 'data'),
        )..createSync()).path;
        App.cachePath = (Directory(
          p.join(fallbackRoot.path, 'cache'),
        )..createSync()).path;
      });

      tearDownAll(() {
        App.dataPath = initialDataPath;
        App.cachePath = initialCachePath;
        if (fallbackRoot.existsSync()) {
          fallbackRoot.deleteSync(recursive: true);
        }
      });

      setUp(() async {
        previousSettings = Map<String, dynamic>.from(
          appdata.toJson()['settings'],
        );
        previousAppData =
            jsonDecode(jsonEncode(appdata.toJson())) as Map<String, dynamic>;
        previousImplicit = Map<String, dynamic>.from(appdata.implicitData);
        previousDataPath = App.dataPath;
        previousCachePath = App.cachePath;
        previousHistory = HistoryManager.cache;
        previousFavorites = LocalFavoritesManager.cache;
        previousCookieJar = SingleInstanceCookieJar.instance;

        root = Directory.systemTemp.createTempSync('venera-app-data-transfer-');
        final dataDir = Directory(p.join(root.path, 'data'))..createSync();
        final cacheDir = Directory(p.join(root.path, 'cache'))..createSync();
        App.dataPath = dataDir.path;
        App.cachePath = cacheDir.path;
        HistoryManager.cache = null;
        LocalFavoritesManager.cache = null;
        SingleInstanceCookieJar.instance = null;

        await HistoryManager().init();
        await LocalFavoritesManager().init();
        SingleInstanceCookieJar.instance = SingleInstanceCookieJar(
          p.join(App.dataPath, 'cookie.db'),
        );
        Directory(p.join(App.dataPath, 'comic_source')).createSync();
        appdata.settings['disableSyncFields'] = '';
        appdata.settings['dataVersion'] = 0;
        appdata.setFullSearchHistory([]);
        await appdata.saveData(false);
        DataSync.resetForTesting();
        DataSync.debugDisableWindowCloseHandler = true;
        registerAppDataSettingsChangedHandler(null);
      });

      tearDown(() async {
        DataSync.resetForTesting();
        registerAppDataSettingsChangedHandler(null);
        final history = HistoryManager.cache;
        if (history != null) {
          await history.waitForAsyncWrites();
          if (history.isInitialized) history.close();
          await history.waitForPendingReads();
        }
        HistoryManager.cache = previousHistory;

        final favorites = LocalFavoritesManager.cache;
        if (favorites != null) {
          await favorites.waitForPendingReads();
          favorites.close();
        }
        LocalFavoritesManager.cache = previousFavorites;

        final cookieJar = SingleInstanceCookieJar.instance;
        if (cookieJar != null && !identical(cookieJar, previousCookieJar)) {
          cookieJar.dispose();
        }
        SingleInstanceCookieJar.instance = previousCookieJar;

        await appdata.writeImplicitData();
        appdata.settings.replaceAll(
          Map<String, dynamic>.from(previousAppData['settings'] as Map),
        );
        await appdata.syncData(previousAppData);
        appdata.settings.replaceAll(previousSettings);
        appdata.implicitData
          ..clear()
          ..addAll(previousImplicit);
        App.dataPath = previousDataPath;
        App.cachePath = previousCachePath;
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      Future<bool> prepareSourceRuntime() async {
        try {
          if (Platform.isWindows) {
            final build = Directory(
              'build/windows/x64/runner/Release',
            ).absolute.path;
            if (File('$build/flutter_windows.dll').existsSync()) {
              DynamicLibrary.open('$build/flutter_windows.dll');
              DynamicLibrary.open('$build/flutter_qjs_plugin.dll');
            }
          }
          DynamicLibrary.open(
            Platform.isWindows
                ? 'flutter_qjs_plugin.dll'
                : Platform.isLinux
                ? 'libflutter_qjs_plugin.so'
                : 'flutter_qjs.framework/flutter_qjs',
          );
        } catch (error) {
          if (const bool.fromEnvironment('CI_REQUIRE_QUICKJS')) rethrow;
          markTestSkipped('QuickJS unavailable: $error');
          return false;
        }
        final previousVersion = App.version;
        addTearDown(() => App.version = previousVersion);
        App.version = '9.0.0';
        await appdata.init();
        appdata.settings['comicSourceOriginsMigrated'] = true;
        JsEngine.cacheJsInit(await File('assets/init.js').readAsBytes());
        await JsEngine().init();
        final manager = ComicSourceManager();
        const key = 'transaction_a';
        const other = 'transaction_b';
        addTearDown(() async {
          manager.remove(key);
          manager.remove(other);
          await JsEngine().dispose();
        });
        return true;
      }

      test('更新尚在初始化时导入排队，双方失败后下一次变更只看到原脚本', () async {
        if (!await prepareSourceRuntime()) return;
        const key = 'transaction_a';
        final manager = ComicSourceManager();
        final dir = Directory(p.join(App.dataPath, 'comic_source'));
        final target = File(p.join(dir.path, 'z.js'));
        await target.writeAsString(script(key));
        await File(
          p.join(dir.path, '$key.data'),
        ).writeAsString('{"token":"before"}');
        await manager.reload();
        final original = manager.find(key)!;
        final engine = JsEngine();
        final started =
            engine.runCode(
                  'new Promise(resolve => { globalThis.started = resolve; })',
                )
                as Future;
        final update = expectLater(
          manager.replaceScript(
            original,
            script(
              key,
              version: '2.0.0',
              init: '''
            return new Promise((resolve, reject) => {
              globalThis.failUpdate = () => reject(new Error("update rejected"));
              globalThis.started(true);
            });
          ''',
            ),
            validate: () {},
          ),
          throwsA(anything),
        );
        await started.timeout(const Duration(seconds: 5));
        expect(manager.find(key)!.version, '2.0.0');
        final extracted = Completer<void>();
        configureAppDataArchiveExtractorForTesting((_, destination) {
          final incoming = Directory(p.join(destination.path, 'comic_source'))
            ..createSync();
          File(
            p.join(incoming.path, 'm.js'),
          ).writeAsStringSync(script(key, version: '3.0.0'));
          File(
            p.join(destination.path, 'appdata.json'),
          ).writeAsStringSync('{"settings":{},"overflowSearchHistory":[1]}');
          extracted.complete();
        });
        addTearDown(() => configureAppDataArchiveExtractorForTesting(null));
        final imported = expectLater(
          importAppData(File(p.join(root.path, 'pending.venera'))),
          throwsA(isA<TypeError>()),
        );
        await extracted.future;
        await Future<void>.delayed(Duration.zero);
        final next = manager.withSourceImport((_) async {
          expect(manager.find(key), same(original));
          expect(original.data['token'], 'before');
          expect(await target.readAsString(), script(key));
          expect(await File(p.join(dir.path, 'm.js')).exists(), isFalse);
          expect(
            engine.runCode('ComicSource.sources.transaction_a.version'),
            '1.0.0',
          );
        });
        engine.runCode('globalThis.failUpdate()');
        await Future.wait([update, imported, next]);
        expect(manager.find(key), same(original));
      });

      test('真实备份保留源选择，设置失败撤回脚本和会话，同名路径可由新源复用', () async {
        if (!await prepareSourceRuntime()) return;
        const key = 'transaction_a';
        const other = 'transaction_b';
        final manager = ComicSourceManager();
        final dir = Directory(p.join(App.dataPath, 'comic_source'));
        File sourceFile(String name) => File(p.join(dir.path, name));
        final active = script(key);
        final spare = script(key, version: '2.0.0').replaceFirst(
          'name = "Test Source";',
          'name = "Test Source"; constructor() { super(); globalThis.spareConstructed = true; }',
        );
        await sourceFile('z.js').writeAsString(active);
        await sourceFile('a.js').writeAsString(script(other));
        await sourceFile('$key.data').writeAsString('{"token":"original"}');
        await manager.reload();
        await sourceFile('a.js').writeAsString(spare);
        await appdata.saveData(false);
        final archive = await exportAppData(false);
        final exported = await _extractArchive(archive, root);
        final hints = await SourceFileMetadata.read(
          Directory(p.join(exported.path, 'comic_source')),
        );
        expect(hints.containsKey(other), isFalse);
        expect(hints[key]?['activeFile'], 'z.js');
        // 备份端没有现成的元数据。清空注册表后模拟首次导入的设备。
        expect(
          await sourceFile(SourceFileMetadata.sidecarFileName).exists(),
          isFalse,
        );
        manager.remove(key);
        manager.remove(other);
        await JsEngine.reset();
        await importAppData(archive);
        final original = manager.find(key)!;
        expect(p.basename(original.filePath), 'z.js');
        final selection = await sourceFile(
          SourceFileMetadata.sidecarFileName,
        ).readAsString();
        JsEngine().runCode('ComicSource.sources.transaction_a.marker = 42');
        for (final failure in ['metadata', 'settings', 'reused-name']) {
          final broken = failure == 'metadata';
          final incoming = await _createArchive(
            root,
            textEntries: {
              'comic_source/m.js': script(key, version: '3.0.0'),
              'comic_source/$key.data': '{"token":"incoming"}',
              if (failure == 'reused-name') 'comic_source/z.js': script(other),
              if (broken)
                'comic_source/n.js': spare.replaceFirst(
                  'name = "Test Source";',
                  '',
                ),
              if (!broken)
                'appdata.json': '{"settings":{},"overflowSearchHistory":[1]}',
            },
          );
          await expectLater(
            importAppData(incoming),
            throwsA(
              broken ? isA<ComicSourceParseException>() : isA<TypeError>(),
            ),
          );
          expect(manager.find(key), same(original));
          expect(manager.find(other), isNull);
          expect(
            JsEngine().runCode('typeof ComicSource.sources.transaction_b'),
            'undefined',
          );
          expect(original.data['token'], 'original');
          expect(
            jsonDecode(await sourceFile('$key.data').readAsString())['token'],
            'original',
          );
          expect(
            JsEngine().runCode('ComicSource.sources.transaction_a.marker'),
            42,
          );
          expect(await sourceFile('a.js').readAsString(), spare);
          expect(await sourceFile('z.js').readAsString(), active);
          expect(await sourceFile('m.js').exists(), isFalse);
          expect(
            await sourceFile(SourceFileMetadata.sidecarFileName).readAsString(),
            selection,
          );
        }
        // 即便备份中遗留了错误 key 的同名同摘要证据，也不能让副本抢占正式注册。
        await sourceFile(SourceFileMetadata.sidecarFileName).writeAsString(
          jsonEncode({
            other: {
              'filename': 'a.js',
              'revisions': {},
              'files': {'a.js': SourceFileMetadata.digest(spare)},
              'activeFile': 'a.js',
            },
            ...jsonDecode(selection) as Map,
          }),
        );
        manager.remove(key);
        await JsEngine.reset();
        await manager.init();
        final restarted = manager.find(key)!;
        expect(p.basename(restarted.filePath), 'z.js');
        expect(restarted.data['token'], 'original');
        expect(
          JsEngine().runCode('typeof globalThis.spareConstructed'),
          'undefined',
        );
        final dynamicScript =
            script(
              key,
              version: '4.0.0',
              init: '''
          this.saveData("initialized", this.loadSetting("folders"));
        ''',
            ).replaceFirst('comic = {', '''
          settings = { folders: {type: "switch", default: false} };
          get favorites() {
            return { multiFolder: this.isLogged && this.loadSetting("folders") };
          }
          comic = {''');
        final renamed = await _createArchive(
          root,
          textEntries: {
            'comic_source/y.js': dynamicScript,
            'comic_source/z.js': script(other),
            'comic_source/$key.data':
                '{"token":"renamed","account":"ok","settings":{"folders":true}}',
            'comic_source/$other.data': '{"token":"other"}',
          },
        );
        restarted.data['settings'] = {'folders': false};
        await expectLater(
          importAppData(renamed, checkVersion: true),
          throwsStateError,
        );
        expect(manager.find(key), same(restarted));
        expect(restarted.data['settings'], {'folders': false});
        expect(await sourceFile('z.js').readAsString(), active);
        restarted.data['settings'] = <String, dynamic>{};
        await importAppData(renamed, checkVersion: true);
        expect(p.basename(manager.find(key)!.filePath), 'y.js');
        expect(manager.find(key)!.data, same(restarted.data));
        expect(restarted.data['token'], 'renamed');
        expect(manager.find(key)!.favoriteData!.multiFolder, isTrue);
        expect(restarted.data['initialized'], isTrue);
        expect(
          JsEngine().runCode(
            'ComicSource.sources.transaction_a.loadSetting("folders")',
          ),
          isTrue,
        );
        expect(
          jsonDecode(await sourceFile('$key.data').readAsString()),
          restarted.data,
        );
        expect(manager.find(other)!.data['token'], 'other');
        expect(
          JsEngine().runCode('ComicSource.sources.transaction_a.version'),
          '4.0.0',
        );
      });

      test('从快照只读取匹配账号的授权，不恢复设置、历史或其他账号', () async {
        const account = StorageAccount(
          id: 'local',
          name: '本机',
          backend: StorageBackend.openlist,
          driver: 'BaiduNetdisk',
          authorization: {'refresh_token': 'prior'},
        );
        appdata.settings[remoteStorageAccountsSetting] = [account.toJson()];
        appdata.settings['cacheSize'] = 42;
        final next = account.copyWith(
          name: '远端',
          authorization: {
            'refresh_token': 'updated',
            'auth_version': 'next',
            'token_updated_at': 10,
          },
        );
        final archive = await _createArchive(
          root,
          textEntries: {
            'appdata.json': jsonEncode({
              'settings': {
                'cacheSize': 300,
                'dataVersion': 99,
                remoteStorageAccountsSetting: [
                  next.copyWith(id: 'other').toJson(),
                  next.toJson(),
                ],
              },
            }),
            'history.db': 'invalid',
          },
        );
        final value = await readSnapshotAuthorization(archive, account);
        expect(value?.authorization, next.authorization);
        expect(value?.name, account.name);
        expect(appdata.settings['cacheSize'], 42);
        expect(appdata.settings['dataVersion'], 0);
        expect(
          RemoteStorageAccounts.instance.accounts.single.authorization,
          account.authorization,
        );
        expect(
          await readSnapshotAuthorization(
            archive,
            account.copyWith(id: 'missing'),
          ),
          isNull,
        );
      });

      test(
        'round-trips all aggregate selection states in a native ZIP',
        () async {
          for (final sources in <List<String>?>[
            null,
            [],
            ['alpha', 'elsewhere'],
          ]) {
            appdata.settings['aggregateSearchMode'] = 'subset';
            appdata.settings['aggregateSources'] = sources;
            await appdata.saveData(false);
            final archive = await exportAppData();
            appdata.settings['aggregateSearchMode'] = 'all';
            appdata.settings['aggregateSources'] = ['local-choice'];

            await importAppData(archive);
            await appdata.loadDataForTesting(App.dataPath);
            expect(appdata.settings['aggregateSearchMode'], 'subset');
            expect(appdata.settings['aggregateSources'], sources);
          }
        },
      );

      test(
        'exports original ZIP entries and restores the exported data',
        () async {
          _addHistory('export-history', 'Exported history');
          final favorites = LocalFavoritesManager();
          favorites.createFolder('exported-folder');
          favorites.addComic(
            'exported-folder',
            FavoriteItem(
              id: 'export-favorite',
              name: 'Exported favorite',
              coverPath: 'cover.jpg',
              author: 'author',
              type: ComicType.local,
              tags: const ['exported'],
            ),
          );
          appdata.settings['cacheSize'] = 512;
          appdata.searchHistory = ['exported search'];
          await appdata.saveData(false);
          File(
            p.join(App.dataPath, 'comic_source', 'readme.txt'),
          ).writeAsStringSync('exported source file');
          SingleInstanceCookieJar.instance!.saveFromResponse(
            Uri.parse('https://example.com/'),
            [Cookie('session', 'exported-cookie')..path = '/'],
          );

          final archive = await exportAppData(false);
          expect(archive.existsSync(), isTrue);
          expect(archive.path.endsWith('.venera'), isTrue);
          final extracted = await _extractArchive(archive, root);
          final entries = Directory(extracted.path)
              .listSync(recursive: true)
              .whereType<File>()
              .map(
                (file) => p
                    .relative(file.path, from: extracted.path)
                    .replaceAll(Platform.pathSeparator, '/'),
              )
              .toSet();
          expect(
            entries,
            unorderedEquals({
              'appdata.json',
              'history.db',
              'local_favorite.db',
              'cookie.db',
              'comic_source/readme.txt',
            }),
          );
          expect(
            File(
              p.join(extracted.path, 'comic_source', 'readme.txt'),
            ).readAsStringSync(),
            'exported source file',
          );
          expect(
            (jsonDecode(
                  File(
                    p.join(extracted.path, 'appdata.json'),
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>)['settings']['cacheSize'],
            512,
          );

          _addHistory('later-history', 'Later history');
          favorites.createFolder('later-folder');
          appdata.settings['cacheSize'] = 2048;
          appdata.searchHistory = ['later search'];
          await appdata.saveData(false);
          File(
            p.join(App.dataPath, 'comic_source', 'readme.txt'),
          ).writeAsStringSync('later source file');
          SingleInstanceCookieJar.instance!.saveFromResponse(
            Uri.parse('https://example.com/'),
            [Cookie('later', 'later-cookie')..path = '/'],
          );

          await importAppData(archive);

          expect(_historyTitle('export-history'), 'Exported history');
          expect(_historyTitle('later-history'), isNull);
          expect(
            LocalFavoritesManager().folderNames,
            contains('exported-folder'),
          );
          expect(
            LocalFavoritesManager().folderNames,
            isNot(contains('later-folder')),
          );
          expect(
            LocalFavoritesManager()
                .getFolderComics('exported-folder')
                .single
                .id,
            'export-favorite',
          );
          expect(appdata.settings['cacheSize'], 512);
          expect(appdata.searchHistory, ['exported search']);
          expect(
            File(
              p.join(App.dataPath, 'comic_source', 'readme.txt'),
            ).readAsStringSync(),
            'exported source file',
          );
          final cookies = SingleInstanceCookieJar.instance!.loadForRequest(
            Uri.parse('https://example.com/'),
          );
          expect(cookies.map((cookie) => cookie.name), contains('session'));
          expect(
            cookies.map((cookie) => cookie.name),
            isNot(contains('later')),
          );
        },
      );

      test(
        'restores history backup cleanly while background batch reading progress queries are active',
        () async {
          final manager = HistoryManager();
          final db = manager.imageFavoritesDatabase;
          db.execute('BEGIN;');
          try {
            db.execute(
              '''
              INSERT INTO history (id, title, type, ep, page, max_page, time)
              VALUES (?, ?, ?, 1, ?, ?, 2000);
              ''',
              [
                'export-history',
                'Exported history',
                ComicType.local.value,
                5,
                5,
              ],
            );
            for (var i = 0; i < 1200; i++) {
              db.execute(
                '''
                INSERT INTO history (id, title, type, ep, page, max_page, time)
                VALUES (?, ?, ?, 1, ?, ?, 1000);
                ''',
                ['bulk-$i', 'Bulk $i', ComicType.local.value, 1, 10],
              );
            }
            db.execute('COMMIT;');
          } catch (_) {
            db.execute('ROLLBACK;');
            rethrow;
          }
          manager.notifyChanges();

          final archive = await exportAppData(false);
          final extracted = await _extractArchive(archive, root);
          _addHistory('later-history', 'Later history');

          final targets = [
            (id: 'export-history', type: ComicType.local),
            for (var i = 0; i < 1200; i++)
              (id: 'bulk-$i', type: ComicType.local),
          ];
          final pendingReads = <Future<Object?>>[];
          addTearDown(() => configureAppDataArchiveExtractorForTesting(null));
          configureAppDataArchiveExtractorForTesting((_, destination) {
            for (final entity in extracted.listSync(
              recursive: true,
              followLinks: false,
            )) {
              final rel = p.relative(entity.path, from: extracted.path);
              final targetPath = p.join(destination.path, rel);
              if (entity is Directory) {
                Directory(targetPath).createSync(recursive: true);
              } else if (entity is File) {
                File(targetPath).parent.createSync(recursive: true);
                entity.copySync(targetPath);
              }
            }
            for (var i = 0; i < 4; i++) {
              pendingReads.add(
                HistoryManager()
                    .findReadingProgressBatchAsync(targets)
                    .then<Object?>(
                      (value) => value,
                      onError: (Object error) => error,
                    ),
              );
            }
          });

          try {
            await importAppData(archive);
          } finally {
            configureAppDataArchiveExtractorForTesting(null);
          }

          expect(pendingReads, hasLength(4));
          final outcomes = await Future.wait(pendingReads);
          for (final outcome in outcomes) {
            expect(
              outcome is Map<String, HistoryPageProgress> ||
                  outcome is StateError,
              isTrue,
              reason: 'Unexpected concurrent batch read outcome: $outcome',
            );
          }
          expect(HistoryManager().isInitialized, isTrue);
          expect(_historyTitle('export-history'), 'Exported history');
          expect(_historyTitle('later-history'), isNull);
          final restoredProgress = await HistoryManager()
              .findReadingProgressBatchAsync([
                (id: 'export-history', type: ComicType.local),
              ]);
          expect(
            restoredProgress[HistoryManager.historyKey(
              'export-history',
              ComicType.local,
            )],
            (page: 5, maxPage: 5),
          );
        },
      );

      test('已删除历史的统计随完整备份恢复，覆盖备份后的统计变更', () async {
        _addHistory('deleted-history', '保留统计的漫画');
        final manager = HistoryManager();
        final item = manager.find('deleted-history', ComicType.local)!;
        await manager.addReadDuration(item, const Duration(minutes: 20));
        manager.remove(item.id, item.type);
        await manager.waitForAsyncWrites();
        final archive = await exportAppData(false);

        await manager.clearReadingStatistics();
        _addHistory('later-history', '之后阅读的漫画');
        await manager.addReadDuration(
          manager.find('later-history', ComicType.local)!,
          const Duration(minutes: 2),
        );
        await importAppData(archive);

        final restored = HistoryManager();
        expect(restored.getAll(), isEmpty);
        expect(restored.getTotalReadDurationMs(), 1200000);
        expect(restored.countWithReadDuration(), 1);
        expect(restored.getAllByReadDuration().single.id, item.id);
        expect(restored.getAllByReadDuration().single.title, item.title);
      });

      test(
        'restores detailed search history and keyword options from a native backup',
        () async {
          final entry = SearchHistoryEntry(
            keyword: 'saved search',
            sourceKey: 'example',
            sourceName: 'Example',
            options: ['recent'],
            page: 7,
          );
          appdata.settings['searchHistoryDisplayMode'] = 'keywords';
          appdata.settings.setKeywordSettings(
            'blockedWords',
            ['bl'],
            'blockedWordRules',
            {
              'bl': {'mode': 'word', 'caseSensitive': false},
            },
          );
          appdata.settings.setKeywordSettings(
            'blockedCommentWords',
            ['spoiler'],
            'blockedCommentWordRules',
            {},
          );
          await appdata.recordSearchHistory(entry);
          final backup = await exportAppData(false);

          appdata.searchHistoryEntries.clear();
          appdata.clearSearchHistory();
          appdata.settings.setKeywordSettings(
            'blockedWords',
            [],
            'blockedWordRules',
            {},
          );
          appdata.settings['searchHistoryDisplayMode'] = 'detailed';
          await appdata.saveData(false);
          await importAppData(backup);

          expect(appdata.searchHistoryEntries.single.toJson(), entry.toJson());
          expect(appdata.fullSearchHistory, ['saved search']);
          expect(appdata.settings['searchHistoryDisplayMode'], 'keywords');
          final rule = KeywordRule.read(
            'bl',
            (appdata.settings['blockedWordRules'] as Map)['bl'],
          );
          expect(rule.mode, KeywordMatchMode.word);
          expect(rule.caseSensitive, isFalse);
          expect(
            KeywordRule.read(
              'spoiler',
              (appdata.settings['blockedCommentWordRules'] as Map)['spoiler'],
              comments: true,
            ).isLegacy,
            isTrue,
          );
        },
      );

      test(
        'imports original settings while preserving six device fields and user exclusions',
        () async {
          appdata.settings['proxy'] = 'local-proxy';
          appdata.settings['authorizationRequired'] = true;
          appdata.settings['customImageProcessing'] = {'local': true};
          appdata.settings['webdav'] = ['local-webdav'];
          appdata.settings['disableSyncFields'] = 'cacheSize, localOnly';
          appdata.settings['deviceId'] = 'local-device';
          appdata.settings['localOnly'] = 'local-value';
          appdata.settings['cacheSize'] = 2048;
          final searchHistory = List.generate(60, (index) => 'search-$index');
          final archive = await _createArchive(
            root,
            textEntries: {
              'appdata.json': jsonEncode({
                'settings': {
                  'proxy': 'remote-proxy',
                  'authorizationRequired': false,
                  'customImageProcessing': {'remote': true},
                  'webdav': ['remote-webdav'],
                  'disableSyncFields': 'remote-exclusions',
                  'deviceId': 'remote-device',
                  'cacheSize': 512,
                  'localOnly': 'remote-value',
                  'dataVersion': 42,
                  'extensionSetting': {'accepted': true},
                },
                'searchHistory': searchHistory,
              }),
            },
          );
          var notificationCount = 0;
          registerAppDataSettingsChangedHandler(() async {
            notificationCount++;
            final persisted =
                jsonDecode(
                      await File(
                        p.join(App.dataPath, 'appdata.json'),
                      ).readAsString(),
                    )
                    as Map<String, dynamic>;
            expect(persisted['settings']['cacheSize'], 2048);
            expect(persisted['settings']['extensionSetting'], {
              'accepted': true,
            });
          });

          await importAppData(archive);

          expect(notificationCount, 1);
          expect(appdata.settings['proxy'], 'local-proxy');
          expect(appdata.settings['authorizationRequired'], isTrue);
          expect(appdata.settings['customImageProcessing'], {'local': true});
          expect(appdata.settings['webdav'], ['local-webdav']);
          expect(appdata.settings['disableSyncFields'], 'cacheSize, localOnly');
          expect(appdata.settings['deviceId'], 'local-device');
          expect(appdata.settings['cacheSize'], 2048);
          expect(appdata.settings['localOnly'], 'local-value');
          expect(appdata.settings['dataVersion'], 42);
          expect(appdata.settings['extensionSetting'], {'accepted': true});
          expect(appdata.fullSearchHistory, searchHistory);
          expect(appdata.searchHistory, searchHistory.take(50).toList());
          expect(
            Directory(p.join(App.cachePath, 'temp_data')).existsSync(),
            isFalse,
          );
        },
      );

      test('本地备份文件在新设备恢复账号、同步计划和两个目录，不带入原设备的运行状态', () async {
        const account = StorageAccount(
          id: 'backup-drive',
          backend: StorageBackend.webdav,
          driver: 'webdav',
          name: 'WebDAV',
          authorization: {
            'url': 'https://example.com/dav/',
            'user': 'reader',
            'password': 'example',
          },
        );
        final syncLocation = {'accountId': account.id, 'directory': '/Sync/'};
        final backupLocation = {
          'accountId': account.id,
          'directory': '/Archive/',
        };
        appdata.settings[remoteStorageAccountsSetting] = [account.toJson()];
        appdata.settings['syncRemoteLocation'] = syncLocation;
        appdata.settings['backupRemoteLocation'] = backupLocation;
        appdata.settings['deviceId'] = 'source-device';
        appdata.implicitData = {
          'webdavSyncMode': 'scheduled',
          'webdavSyncIntervalMinutes': 60,
          'webdavSyncTarget': 'source-target',
          'webdavLastBackup': {'name': 'old.venera'},
        };
        await appdata.saveData(false);
        final backup = await exportAppData(false);

        appdata.settings[remoteStorageAccountsSetting] = [];
        appdata.settings.remove('syncRemoteLocation');
        appdata.settings.remove('backupRemoteLocation');
        appdata.settings['deviceId'] = 'new-device';
        appdata.implicitData = {};
        await appdata.saveData(false);
        final sync = DataSync();
        expect(await sync.importLocalBackup(backup), isTrue);
        final restored = RemoteStorageAccounts.instance.account(account.id);
        expect(restored?.authorization, account.authorization);
        expect(appdata.settings['syncRemoteLocation'], syncLocation);
        expect(appdata.settings['backupRemoteLocation'], backupLocation);
        expect(appdata.settings['deviceId'], 'new-device');
        expect(DataSync.mode, DataSyncMode.scheduled);
        expect(DataSync.intervalMinutes, 60);
        expect(appdata.implicitData['webdavSyncTarget'], '');
        expect(appdata.implicitData, isNot(contains('webdavLastBackup')));
        expect(sync.pauseReason, isNotNull);
      });

      test(
        'a deleted cloud account stays deleted through a two-device snapshot round trip',
        () async {
          const syncA = StorageAccount(
            id: 'sync-a',
            backend: StorageBackend.webdav,
            driver: 'webdav',
            name: 'Sync A',
            authorization: {'url': 'https://example.com/dav/'},
          );
          final syncB = syncA.copyWith(id: 'sync-b', name: 'Sync B');
          final deleted = syncA.copyWith(id: 'deleted', name: 'Deleted');
          final locationA = {'accountId': syncA.id, 'directory': '/Device A/'};
          final locationB = {'accountId': syncB.id, 'directory': '/Device B/'};
          final storage = RemoteStorageAccounts.instance;
          appdata.settings['syncRemoteLocation'] = locationA;
          appdata.settings[remoteStorageAccountsSetting] = [
            syncA.toJson(),
            deleted.toJson(),
          ];

          await storage.remove(deleted.id);
          final snapshotA = await exportAppData();

          appdata.settings['syncRemoteLocation'] = locationB;
          appdata.settings[remoteStorageAccountsSetting] = [
            syncB.toJson(),
            deleted.toJson(),
          ];
          await appdata.saveData(false);
          await importAppData(snapshotA);

          expect(storage.accounts.map((item) => item.id), [syncB.id, syncA.id]);
          expect(storage.account(syncB.id)?.toJson(), syncB.toJson());
          expect(appdata.settings['syncRemoteLocation'], locationB);
          final snapshotB = await exportAppData();

          appdata.settings['syncRemoteLocation'] = locationA;
          appdata.settings[remoteStorageAccountsSetting] = [syncA.toJson()];
          await appdata.saveData(false);
          await importAppData(snapshotB);

          expect(
            storage.accounts.map((item) => item.id),
            unorderedEquals([syncA.id, syncB.id]),
          );
          expect(appdata.settings['syncRemoteLocation'], locationA);
          expect(storage.account(deleted.id), isNull);
        },
      );

      test(
        'excluding cloud accounts from sync preserves local accounts and credentials',
        () async {
          const local = StorageAccount(
            id: 'local',
            backend: StorageBackend.openlist,
            driver: 'GoogleDrive',
            name: 'Local drive',
            authorization: {'refresh_token': 'local-token'},
            status: StorageAuthorizationStatus.invalid,
          );
          final localOnly = local.copyWith(
            id: 'local-only',
            name: 'Local only',
          );
          final incoming = local.copyWith(
            name: 'Remote name',
            authorization: {'refresh_token': 'remote-token'},
            status: StorageAuthorizationStatus.valid,
          );
          final localAccounts = [local.toJson(), localOnly.toJson()];
          appdata.settings['disableSyncFields'] = remoteStorageAccountsSetting;
          appdata.settings[remoteStorageAccountsSetting] = localAccounts;
          await appdata.saveData(false);
          final archive = await _createArchive(
            root,
            textEntries: {
              'appdata.json': jsonEncode({
                'settings': {
                  remoteStorageAccountsSetting: [incoming.toJson()],
                },
              }),
            },
          );

          await importAppData(archive);

          expect(
            RemoteStorageAccounts.instance.accounts.map(
              (item) => item.toJson(),
            ),
            localAccounts,
          );
        },
      );

      test(
        'checkVersion skips backups no newer than the installed data version',
        () async {
          appdata.settings['dataVersion'] = 7;
          appdata.settings['cacheSize'] = 1024;
          _addHistory('current-history', 'Current history');
          await HistoryManager().waitForAsyncWrites();
          final archive = await _createArchive(
            root,
            textEntries: {
              'appdata.json': jsonEncode({
                'settings': {'dataVersion': 7, 'cacheSize': 512},
                'searchHistory': ['old backup'],
              }),
            },
            fileEntries: {
              'history.db': File(p.join(App.dataPath, 'history.db')),
            },
          );
          _addHistory('after-backup', 'Added after backup');
          appdata.settings['cacheSize'] = 2048;
          appdata.searchHistory = ['current search'];
          var notificationCount = 0;
          registerAppDataSettingsChangedHandler(() => notificationCount++);

          await importAppData(archive, checkVersion: true);

          expect(notificationCount, 0);
          expect(appdata.settings['cacheSize'], 2048);
          expect(appdata.searchHistory, ['current search']);
          expect(_historyTitle('current-history'), isNotNull);
          expect(_historyTitle('after-backup'), isNotNull);
          expect(
            Directory(p.join(App.cachePath, 'temp_data')).existsSync(),
            isFalse,
          );
        },
      );

      test(
        'initial upload applies the draft exclusions to the archive',
        () async {
          final server = await _SyncWebDav.start();
          addTearDown(server.close);
          final clients = <dav.Client>[];
          DataSync.debugClientFactory = (endpoint) {
            final client = endpoint.createClient();
            client.c.httpClientAdapter = IOHttpClientAdapter();
            clients.add(client);
            return client;
          };
          addTearDown(() {
            for (final client in clients) {
              client.c.close(force: true);
            }
          });
          appdata.settings['aggregateSearchMode'] = 'subset';
          appdata.settings['aggregateSources'] = ['allowed-by-draft'];
          appdata.settings['disableSyncFields'] = 'aggregateSources';
          appdata.settings['cacheSize'] = 321;
          await appdata.saveData(false);

          final result = await DataSync().configure(
            config: [server.url, '', ''],
            excludedFields: 'cacheSize',
            syncMode: DataSyncMode.scheduled,
            minutes: 30,
            initialUpload: true,
          );
          expect(result.success, isTrue, reason: result.errorMessage);
          final extracted = await _extractServerSnapshot(
            server,
            server.snapshotNames.single,
            root,
          );
          final archived =
              jsonDecode(
                    await File(
                      p.join(extracted.path, 'appdata.json'),
                    ).readAsString(),
                  )['settings']
                  as Map;
          expect(archived.containsKey('cacheSize'), isFalse);
          expect(archived['aggregateSources'], ['allowed-by-draft']);
          expect(archived['dataVersion'], 1);
        },
      );

      test(
        'WebDAV writes VeneraPlus snapshots, creates the directory and retains ten',
        () async {
          var now = DateTime.now();
          DataSync.debugNow = () => now;
          final server = await _SyncWebDav.start();
          addTearDown(server.close);
          final clients = <dav.Client>[];
          DataSync.debugClientFactory = (endpoint) {
            final client = endpoint.createClient();
            client.c.httpClientAdapter = IOHttpClientAdapter();
            clients.add(client);
            return client;
          };
          addTearDown(() {
            for (final client in clients) {
              client.c.close(force: true);
            }
          });
          appdata.settings['webdav'] = [server.url, '', ''];
          appdata.settings['cacheSize'] = 2048;
          appdata.settings['webdavComicLibrary'] = ['fixed-library'];
          appdata.settings['disableSyncFields'] =
              'cacheSize, webdavComicLibrary';
          await appdata.saveData(false);
          final day = (now.millisecondsSinceEpoch ~/ 86400000).toString();
          server.rootFiles['$day-0.venera'] = Uint8List(1);
          server.rootFiles['999999-999.venera'] = Uint8List(1);

          final sync = DataSync();
          expect((await sync.uploadData()).success, isTrue);
          expect(server.syncDirectoryExists, isTrue);
          expect(
            server.requests.where(
              (request) => request == 'MKCOL /dav/VeneraPlus/',
            ),
            hasLength(1),
          );
          expect(server.requests, contains('PROPFIND /dav/VeneraPlus/'));
          final firstName = server.snapshotNames.single;
          expect(
            firstName,
            matches(RegExp(r'^\d+-1-\d{20}-[0-9a-f]{32}\.venera$')),
          );
          final extracted = await _extractServerSnapshot(
            server,
            firstName,
            root,
          );
          final syncSettings =
              jsonDecode(
                    File(
                      p.join(extracted.path, 'appdata.json'),
                    ).readAsStringSync(),
                  )
                  as Map<String, dynamic>;
          expect(syncSettings['settings'].containsKey('cacheSize'), isFalse);
          expect(syncSettings['settings']['dataVersion'], 1);
          expect(appdata.settings['dataVersion'], 1);
          expect(syncSettings['settings']['webdavComicLibrary'], [
            'fixed-library',
          ]);

          expect((await sync.uploadData()).success, isTrue);
          expect(server.snapshotNames, hasLength(2));
          expect(
            server.snapshotNames.firstWhere((name) => name != firstName),
            matches(RegExp(r'^\d+-2-\d{20}-[0-9a-f]{32}\.venera$')),
          );
          expect(
            server.requests.where(
              (request) => request == 'MKCOL /dav/VeneraPlus/',
            ),
            hasLength(1),
          );
          expect(
            server.requests.where((request) => request.startsWith('DELETE ')),
            isEmpty,
          );

          now = now.add(const Duration(minutes: 15));
          expect((await sync.uploadData()).success, isTrue);
          expect(server.snapshotNames, hasLength(3));
          expect(server.snapshotNames, contains(firstName));
          for (var version = 4; version <= 10; version++) {
            expect((await sync.uploadData()).success, isTrue);
          }
          server.files['keep.txt'] = Uint8List(1);
          now = now.add(const Duration(minutes: 15));
          expect((await sync.uploadData()).success, isTrue);
          expect(server.snapshotNames, hasLength(10));
          expect(server.files.containsKey(firstName), isFalse);
          expect(server.files.containsKey('keep.txt'), isTrue);
          expect(server.rootFiles.containsKey('$day-0.venera'), isTrue);
          expect(server.rootFiles.containsKey('999999-999.venera'), isTrue);
          expect(
            server.requests.where((request) => request.startsWith('DELETE ')),
            everyElement(startsWith('DELETE /dav/VeneraPlus/')),
          );
        },
      );

      Future<_SyncWebDav> readingSyncServer() async {
        final server = await _SyncWebDav.start();
        addTearDown(server.close);
        server.syncDirectoryExists = true;
        DataSync.debugClientFactory = (endpoint) {
          final client = endpoint.createClient();
          client.c.httpClientAdapter = IOHttpClientAdapter();
          return client;
        };
        appdata.settings.remove('syncRemoteLocation');
        appdata.settings['webdav'] = [server.url, '', ''];
        appdata.implicitData.clear();
        await appdata.saveData(false);
        configureHistoryDataChangedHandler(DataSync().onDataChanged);
        addTearDown(() => configureHistoryDataChangedHandler(null));
        return server;
      }

      test('换设备时旧快照已轮转，可信继承链允许恢复，刷新漫画源不会反向上传', () async {
        final server = await readingSyncServer();
        final sync = DataSync();
        var now = DateTime(2026, 11, 17, 12);
        DataSync.debugNow = () => now;
        appdata.settings['cacheSize'] = 512;
        expect((await sync.uploadData()).success, isTrue);
        final first = appdata.implicitData['webdavLastBackup'] as Map;
        appdata.implicitData['webdavSyncMode'] = 'realtime';
        for (var version = 2; version <= 11; version++) {
          now = now.add(const Duration(minutes: 16));
          appdata.settings['cacheSize'] = 512 + version;
          sync.onDataChanged();
          await sync.flushRealtimeUpload();
          expect(sync.lastError, isNull);
          if (version == 6) {
            // 换到另一台设备下载后继续上传，也必须继承更早的记录。
            appdata.implicitData.remove('webdavLastBackup');
            expect((await sync.downloadData()).success, isTrue);
            expect(sync.hasPendingChanges, isFalse);
          }
        }
        expect(server.snapshotNames, hasLength(10));
        expect(server.files.containsKey(first['name']), isFalse);

        // 模拟另一端停留在首份快照，未产生任何本机编辑。
        appdata.implicitData['webdavLastBackup'] = first;
        appdata.settings['dataVersion'] = 1;
        appdata.settings['cacheSize'] = 512;
        await appdata.saveData(false);
        registerAppDataSettingsChangedHandler(
          ComicSourceManager().refreshRuntimeSources,
        );
        server.requests.clear();
        final result = await sync.downloadData(force: false);
        expect(result.success, isTrue, reason: result.errorMessage);
        expect(appdata.settings['cacheSize'], 523);
        expect(appdata.settings['dataVersion'], 11);
        expect(sync.hasPendingChanges, isFalse);
        expect(sync.pauseReason, isNull);
        await sync.flushRealtimeUpload();
        expect(server.requests.where((r) => r.startsWith('PUT ')), isEmpty);
      });

      for (final conflict in ['无', '同一偏好', '云端历史']) {
        test('两端同时修改时只合并能证明安全的独立偏好，冲突类型为$conflict', () async {
          final server = await readingSyncServer();
          final sync = DataSync();
          appdata.settings['cacheSize'] = 512;
          appdata.settings['theme_mode'] = 'system';
          expect((await sync.uploadData()).success, isTrue);
          final first = appdata.implicitData['webdavLastBackup'] as Map;
          appdata.settings['cacheSize'] = 1024;
          if (conflict == '云端历史') _addHistory('remote', 'Remote');
          expect((await sync.uploadData()).success, isTrue);
          final second = appdata.implicitData['webdavLastBackup'] as Map;

          appdata.implicitData['webdavLastBackup'] = first;
          appdata.settings['dataVersion'] = 1;
          appdata.settings['cacheSize'] = conflict == '同一偏好' ? 2048 : 512;
          appdata.settings['theme_mode'] = 'dark';
          _addHistory('local', 'Local');
          await appdata.saveData();
          expect(sync.hasPendingChanges, isTrue);
          server.requests.clear();
          final result = await sync.downloadData(force: false);
          final writes = server.requests.where((r) => r.startsWith('PUT '));
          expect(_historyTitle('local'), 'Local');
          expect(appdata.settings['theme_mode'], 'dark');
          if (conflict == '无') {
            expect(result.success, isTrue, reason: result.errorMessage);
            expect(writes, hasLength(1));
            expect(appdata.settings['cacheSize'], 1024);
            expect(appdata.settings['dataVersion'], 3);
            expect(sync.hasPendingChanges, isFalse);
            final backup = appdata.implicitData['webdavLastBackup'];
            expect(backup['ancestors'].first['digest'], second['digest']);
            final extracted = await _extractServerSnapshot(
              server,
              backup['name'],
              root,
            );
            final merged = jsonDecode(
              await File(p.join(extracted.path, 'appdata.json')).readAsString(),
            );
            expect(merged['settings']['cacheSize'], 1024);
            expect(merged['settings']['theme_mode'], 'dark');
          } else {
            expect(result.error, isTrue);
            expect(sync.pauseReason, isNotNull);
            expect(writes, isEmpty);
            expect(
              appdata.settings['cacheSize'],
              conflict == '同一偏好' ? 2048 : 512,
            );
            expect(appdata.implicitData['webdavLastBackup'], first);
            expect(sync.hasPendingChanges, isTrue);
          }
        });
      }

      for (final problem in ['摘要不符', '本机有修改', '存在同版本分支', '手动覆盖未继承']) {
        test('基线缺失且$problem时保留本机数据并暂停', () async {
          final server = await readingSyncServer();
          final sync = DataSync();
          appdata.settings['cacheSize'] = 512;
          expect((await sync.uploadData()).success, isTrue);
          final first = appdata.implicitData['webdavLastBackup'] as Map;
          if (problem == '手动覆盖未继承') {
            appdata.implicitData.remove('webdavLastBackup');
          }
          appdata.settings['cacheSize'] = 1024;
          expect((await sync.uploadData()).success, isTrue);
          server.files.remove(first['name']);
          if (problem == '存在同版本分支') {
            server.files['2-2-peer.venera'] = server.files.values.single;
          }
          appdata.implicitData['webdavLastBackup'] = {
            ...first,
            if (problem == '摘要不符') 'digest': '0' * 64,
          };
          appdata.settings['dataVersion'] = 1;
          appdata.settings['cacheSize'] = 512;
          await appdata.saveData(false);
          if (problem == '本机有修改') sync.onDataChanged();
          server.requests.clear();
          expect((await sync.downloadData(force: false)).error, isTrue);
          expect(appdata.settings['cacheSize'], 512);
          expect(appdata.settings['dataVersion'], 1);
          expect(sync.pauseReason, isNotNull);
          expect(sync.hasPendingChanges, problem == '本机有修改');
          expect(server.requests.where((r) => r.startsWith('PUT ')), isEmpty);
        });
      }

      for (final edit in ['page', 'duration', 'favorite']) {
        test(
          'a real $edit edit during extraction stops restore before close',
          () async {
            final server = await readingSyncServer();
            final sync = DataSync();
            final history = HistoryManager();
            final favorites = LocalFavoritesManager();
            _addHistory('reading', 'Local');
            favorites.createFolder('local');
            final item = history.find('reading', ComicType.local)!
              ..maxPage = 30;
            expect((await sync.uploadData()).success, isTrue);
            final baseline = appdata.implicitData['webdavLastBackup'];
            server.files['2-2-peer.venera'] =
                server.files[server.snapshotNames.single]!;
            final started = Completer<void>();
            final resume = Completer<void>();
            var closed = false;
            debugAfterHistoryClosed = () async {
              closed = true;
            };
            addTearDown(() {
              debugAfterHistoryClosed = null;
              configureAppDataArchiveExtractorForTesting(null);
            });
            configureAppDataArchiveExtractorForTesting((
              file,
              destination,
            ) async {
              await _extractInto(file.path, destination.path);
              started.complete();
              await resume.future;
            });
            final download = sync.downloadData(force: false);
            await started.future.timeout(const Duration(seconds: 5));
            Future<void>? duration;
            late int generation;
            try {
              expect(isAppDataImporting, isFalse);
              switch (edit) {
                case 'page':
                  history.recordReadingProgress(
                    item,
                    position: const ReadingPosition(ep: 1, page: 13),
                    source: ReadingNavigationSource.userForward,
                  );
                case 'duration':
                  duration = history.addReadDuration(
                    item,
                    const Duration(seconds: 8),
                  );
                case 'favorite':
                  favorites.addComic(
                    'local',
                    FavoriteItem(
                      id: 'new',
                      name: 'New',
                      coverPath: 'cover.jpg',
                      author: 'author',
                      type: ComicType.local,
                      tags: const [],
                    ),
                  );
              }
              generation = favorites.generation;
              expect(sync.hasPendingChanges, isTrue);
            } finally {
              resume.complete();
            }
            final result = await download;
            await duration;
            expect(result.error, isTrue);
            expect(sync.pauseReason, contains('during download'));
            expect(sync.hasPendingChanges, isTrue);
            expect(closed, isFalse);
            expect(favorites.generation, generation);
            expect(appdata.implicitData['webdavLastBackup'], baseline);
            expect(
              Directory(p.join(App.cachePath, 'temp_data')).existsSync(),
              isFalse,
            );
            final row = history.imageFavoritesDatabase
                .select('SELECT page,read_duration_ms FROM history')
                .single;
            expect(row['page'], edit == 'page' ? 13 : 1);
            expect(row['read_duration_ms'], edit == 'duration' ? 8000 : 0);
            expect(
              favorites.getFolderComics('local').map((comic) => comic.id),
              edit == 'favorite' ? ['new'] : isEmpty,
            );
          },
        );
      }

      for (final fail in [false, true]) {
        test(
          'reading writes while history is closed replay on the final database rollback=$fail',
          () async {
            await readingSyncServer();
            final sync = DataSync();
            final history = HistoryManager();
            _addHistory('reading', 'Cloud');
            final item = history.find('reading', ComicType.local)!
              ..maxPage = 30;
            await history.addReadDuration(item, const Duration(seconds: 2));
            expect((await sync.uploadData()).success, isTrue);
            await history.addReadDuration(item, const Duration(seconds: 9));
            item.readEpisode.add('old-only');
            item.title = 'Stale';
            history.addHistory(item);
            appdata.implicitData['webdavSyncPending'] = false;
            Future<void>? duration;
            debugAfterHistoryClosed = () async {
              expect(history.isInitialized, isFalse);
              history.recordReadingProgress(
                item,
                position: const ReadingPosition(ep: 1, page: 14),
                source: ReadingNavigationSource.userForward,
              );
              duration = history.addReadDuration(
                item,
                const Duration(seconds: 3),
              );
              if (fail) throw StateError('abort after close');
            };
            addTearDown(() => debugAfterHistoryClosed = null);
            final result = await sync.downloadData();
            await duration?.timeout(const Duration(seconds: 5));
            expect(result.error, fail, reason: result.errorMessage);
            expect(duration, isNotNull);
            expect(history.isInitialized, isTrue);
            expect(sync.hasPendingChanges, isTrue);
            final restored = history.find('reading', ComicType.local)!;
            expect(restored.page, 14);
            expect(restored.readDurationMs, fail ? 14000 : 5000);
            expect(history.getTotalReadDurationMs(), fail ? 14000 : 5000);
            if (!fail) {
              expect(restored.title, 'Cloud');
              expect(restored.readEpisode, isNot(contains('old-only')));
            }
          },
        );
      }

      for (final edit in ['page', 'duration']) {
        test(
          'download waits for a real $edit write before deciding to restore',
          () async {
            final server = await readingSyncServer();
            final sync = DataSync();
            final history = HistoryManager();
            _addHistory('reading', 'Local');
            final item = history.find('reading', ComicType.local)!
              ..maxPage = 30;
            expect((await sync.uploadData()).success, isTrue);
            final baseline = appdata.implicitData['webdavLastBackup'];
            expect(sync.hasPendingChanges, isFalse);
            // This archive contains the old page and no reading duration.
            server.files['2-2-peer.venera'] =
                server.files[server.snapshotNames.single]!;
            final started = Completer<void>();
            final release = Completer<void>();
            server.beforeGet = () {
              started.complete();
              return release.future;
            };
            final download = sync.downloadData(force: false);
            await started.future.timeout(const Duration(seconds: 5));
            final writing = Completer<void>();
            final resume = Completer<void>();
            history.debugBeforeAsyncHistoryResultApplied = () {
              if (!writing.isCompleted) writing.complete();
              return resume.future;
            };
            Future<void>? duration;
            var finished = false;
            final result = download.whenComplete(() => finished = true);
            try {
              if (edit == 'page') {
                history.recordReadingProgress(
                  item,
                  position: const ReadingPosition(ep: 1, page: 12),
                  source: ReadingNavigationSource.userForward,
                );
                expect(
                  history.imageFavoritesDatabase
                      .select('SELECT page FROM history')
                      .single['page'],
                  1,
                );
              } else {
                duration = history.addReadDuration(
                  item,
                  const Duration(seconds: 7),
                );
              }
              release.complete();
              expect(sync.hasPendingChanges, isTrue);
              await writing.future.timeout(const Duration(seconds: 5));
              expect(finished, isFalse);
              expect(sync.isDownloading, isTrue);
            } finally {
              if (!release.isCompleted) release.complete();
              history.debugBeforeAsyncHistoryResultApplied = null;
              resume.complete();
            }
            expect((await result).error, isTrue);
            await duration;
            expect(sync.hasPendingChanges, isTrue);
            expect(sync.pauseReason, contains('during download'));
            expect(appdata.implicitData['webdavLastBackup'], baseline);
            expect(HistoryManager(), same(history));
            final db = sqlite3.open(
              p.join(App.dataPath, 'history.db'),
              mode: OpenMode.readOnly,
            );
            try {
              final row = db
                  .select('SELECT page, read_duration_ms FROM history')
                  .single;
              expect(row['page'], edit == 'page' ? 12 : 1);
              expect(row['read_duration_ms'], edit == 'duration' ? 7000 : 0);
            } finally {
              db.close();
            }
          },
        );
      }

      test(
        'realtime upload packs pending page turns and reading time once',
        () async {
          final server = await readingSyncServer();
          final sync = DataSync();
          final history = HistoryManager();
          _addHistory('reading', 'Local');
          final item = history.find('reading', ComicType.local)!..maxPage = 30;
          appdata.implicitData['webdavSyncPending'] = false;
          appdata.implicitData['webdavSyncMode'] = 'realtime';
          history.recordReadingProgress(
            item,
            position: const ReadingPosition(ep: 1, page: 12),
            source: ReadingNavigationSource.userForward,
          );
          expect(sync.hasPendingChanges, isTrue);
          final duration = history.addReadDuration(
            item,
            const Duration(seconds: 7),
          );
          await sync.debugWaitForUploadBeforeClose();
          await duration;
          expect(sync.lastError, isNull);
          expect(sync.hasPendingChanges, isFalse);
          expect(
            server.requests.where((request) => request.startsWith('PUT ')),
            hasLength(1),
          );
          final extracted = await _extractServerSnapshot(
            server,
            server.snapshotNames.single,
            root,
          );
          final db = sqlite3.open(
            p.join(extracted.path, 'history.db'),
            mode: OpenMode.readOnly,
          );
          try {
            final row = db
                .select('SELECT page, read_duration_ms FROM history')
                .single;
            expect(row['page'], 12);
            expect(row['read_duration_ms'], 7000);
          } finally {
            db.close();
          }
        },
      );

      test(
        'WebDAV pauses without a baseline and restores manually without upload loop',
        () async {
          final server = await _SyncWebDav.start();
          addTearDown(server.close);
          final clients = <dav.Client>[];
          DataSync.debugClientFactory = (endpoint) {
            final client = endpoint.createClient();
            client.c.httpClientAdapter = IOHttpClientAdapter();
            clients.add(client);
            return client;
          };
          addTearDown(() {
            for (final client in clients) {
              client.c.close(force: true);
            }
          });
          appdata.settings['webdav'] = [server.url, '', ''];
          appdata.settings['dataVersion'] = 7;
          await appdata.saveData(false);
          server.syncDirectoryExists = true;
          server.files['999-6.venera'] = Uint8List(1);
          server.rootFiles['999999-999.venera'] = Uint8List(1);

          final sync = DataSync();
          appdata.implicitData['webdavSyncMode'] = DataSyncMode.realtime.name;
          expect((await sync.downloadData(force: false)).error, isTrue);
          expect(sync.pauseReason, isNotNull);
          expect(
            server.requests.where((request) => request.startsWith('GET ')),
            isEmpty,
          );

          appdata.settings['dataVersion'] = 8;
          appdata.settings['cacheSize'] = 512;
          await appdata.saveData(false);
          final incoming = await exportAppData();
          appdata.settings['dataVersion'] = 7;
          appdata.settings['cacheSize'] = 2048;
          await appdata.saveData(false);
          _addHistory('local-only', 'Must be replaced');
          await HistoryManager().waitForAsyncWrites();
          server.files['999-8.venera'] = Uint8List.fromList(
            await incoming.readAsBytes(),
          );
          await incoming.delete();
          server.requests.clear();
          expect((await sync.downloadData()).success, isTrue);
          expect(
            server.requests.where((request) => request.startsWith('GET ')),
            hasLength(1),
          );
          expect(
            server.requests.where((request) => request.startsWith('GET ')),
            contains('GET /dav/VeneraPlus/999-8.venera'),
          );
          expect(
            server.requests.where((request) => request.startsWith('PUT ')),
            isEmpty,
          );
          expect(appdata.settings['dataVersion'], 8);
          expect(appdata.settings['cacheSize'], 512);
          expect(_historyTitle('local-only'), isNull);
          expect(sync.hasPendingChanges, isFalse);
          expect(server.rootFiles.containsKey('999999-999.venera'), isTrue);
        },
      );

      test(
        'imports original picadata history without replacing existing history',
        () async {
          _addHistory('existing-history', 'Keep existing history');
          await HistoryManager().waitForAsyncWrites();
          final originalDatabase = File(p.join(root.path, 'pica-history.db'));
          final database = sqlite3.open(originalDatabase.path);
          try {
            database.execute(
              'CREATE TABLE history(type INTEGER,target TEXT,max_page INTEGER,'
              'ep INTEGER,page INTEGER,time INTEGER,title TEXT,subtitle TEXT,cover TEXT)',
            );
            database.execute(
              "INSERT INTO history VALUES (0, 'pica-book', 10, 2, 3, "
              "1700000000000, 'Original PICA history', '', '')",
            );
            database.execute(
              'CREATE TABLE image_favorites(id TEXT,page INTEGER,ep INTEGER,title TEXT)',
            );
          } finally {
            database.close();
          }
          final archive = await _createArchive(
            root,
            fileEntries: {'history.db': originalDatabase},
          );
          final picaArchive = await archive.rename(
            p.join(root.path, 'original.picadata'),
          );

          await importPicaData(picaArchive);
          await HistoryManager().waitForAsyncWrites();

          final imported = HistoryManager().find(
            'pica-book',
            ComicType('picacg'.hashCode),
          );
          expect(imported?.title, 'Original PICA history');
          expect(imported?.ep, 2);
          expect(imported?.page, 3);
          expect(imported?.readEpisode, {'2'});
          expect(_historyTitle('existing-history'), 'Keep existing history');
        },
      );

      test(
        'rolls back an earlier history replacement after a later appdata failure',
        () async {
          appdata.settings['cacheSize'] = 1024;
          await appdata.syncData({
            'settings': <String, dynamic>{},
            'searchHistory': ['before-backup'],
            'nextSearchHistoryOrder': -42,
          });
          _addHistory('from-backup', 'Backup history');
          await HistoryManager().waitForAsyncWrites();
          final archive = await _createArchive(
            root,
            textEntries: {
              'appdata.json': jsonEncode({
                'settings': {'cacheSize': 512, 'rollbackExtension': true},
                'searchHistory': ['from-backup'],
                'nextSearchHistoryOrder': 'invalid',
              }),
            },
            fileEntries: {
              'history.db': File(p.join(App.dataPath, 'history.db')),
            },
          );
          _addHistory('after-backup', 'Local history');
          var replacedHistoryObserved = false;
          void historyListener() {
            replacedHistoryObserved |=
                HistoryManager().find('after-backup', ComicType.local) == null;
          }

          HistoryManager().addListener(historyListener);
          addTearDown(() => HistoryManager().removeListener(historyListener));
          var notificationCount = 0;
          registerAppDataSettingsChangedHandler(() {
            notificationCount++;
            throw StateError('observer failed');
          });

          await expectLater(importAppData(archive), throwsFormatException);

          expect(notificationCount, 0);
          expect(replacedHistoryObserved, isTrue);
          expect(_historyTitle('from-backup'), 'Backup history');
          expect(_historyTitle('after-backup'), 'Local history');
          expect(appdata.settings['cacheSize'], 1024);
          expect(appdata.settings['rollbackExtension'], isNull);
          expect(appdata.fullSearchHistory, ['before-backup']);
          expect(appdata.toJson()['nextSearchHistoryOrder'], -42);
          expect(
            Directory(p.join(App.cachePath, 'temp_data')).existsSync(),
            isFalse,
          );
        },
      );
    },
    skip: _nativeZipFailure != null && !_ciRequireNativeZip
        ? 'zip_flutter native library unavailable: $_nativeZipFailure'
        : null,
  );
}

Future<Directory> _extractServerSnapshot(
  _SyncWebDav server,
  String name,
  Directory root,
) async {
  final archive = File(p.join(root.path, name))
    ..writeAsBytesSync(server.files[name]!);
  return _extractArchive(archive, root);
}

class _SyncWebDav {
  _SyncWebDav(this.server);

  final HttpServer server;
  final files = <String, Uint8List>{};
  final rootFiles = <String, Uint8List>{};
  final comicUpdateFiles = <String, Uint8List>{};
  final requests = <String>[];
  Future<void> Function()? beforeGet;
  var syncDirectoryExists = false;
  var comicUpdateDirectoryExists = false;

  String get url => 'http://127.0.0.1:${server.port}/dav';

  Iterable<String> get snapshotNames =>
      files.keys.where((name) => name.endsWith('.venera'));

  static Future<_SyncWebDav> start() async {
    final fixture = _SyncWebDav(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    fixture.server.listen(fixture._handle);
    return fixture;
  }

  Future<void> close() => server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    requests.add('${request.method} $path');
    final body = await request.fold<BytesBuilder>(
      BytesBuilder(),
      (buffer, chunk) => buffer..add(chunk),
    );
    const root = '/dav/';
    const syncDirectory = '/dav/VeneraPlus/';
    const updateDirectory = '/dav/VeneraPlus/comic_updates/';
    if (path == updateDirectory || path == '/dav/VeneraPlus/comic_updates') {
      if (request.method == 'MKCOL') {
        request.response.statusCode = comicUpdateDirectoryExists
            ? HttpStatus.methodNotAllowed
            : HttpStatus.created;
        comicUpdateDirectoryExists = true;
      } else if (request.method == 'PROPFIND') {
        if (!comicUpdateDirectoryExists) {
          request.response.statusCode = HttpStatus.notFound;
        } else {
          _writeDirectoryResponse(
            request.response,
            comicUpdateFiles,
            updateDirectory,
          );
        }
      } else {
        request.response.statusCode = HttpStatus.ok;
      }
    } else if (path.startsWith(updateDirectory)) {
      _handleFile(
        request,
        body.toBytes(),
        path,
        updateDirectory,
        comicUpdateFiles,
      );
    } else if (path == syncDirectory || path == '/dav/VeneraPlus') {
      if (request.method == 'MKCOL') {
        request.response.statusCode = syncDirectoryExists
            ? HttpStatus.methodNotAllowed
            : HttpStatus.created;
        syncDirectoryExists = true;
      } else if (request.method == 'PROPFIND') {
        if (!syncDirectoryExists) {
          request.response.statusCode = HttpStatus.notFound;
        } else {
          _writeDirectoryResponse(request.response, files, syncDirectory);
        }
      } else {
        request.response.statusCode = HttpStatus.ok;
      }
    } else if (path.startsWith(syncDirectory)) {
      if (request.method == 'GET') await beforeGet?.call();
      _handleFile(request, body.toBytes(), path, syncDirectory, files);
    } else if (path == root || path == '/dav') {
      if (request.method == 'PROPFIND') {
        _writeDirectoryResponse(request.response, rootFiles, root);
      } else {
        request.response.statusCode = HttpStatus.ok;
      }
    } else if (path.startsWith(root)) {
      _handleFile(request, body.toBytes(), path, root, rootFiles);
    } else {
      request.response.statusCode = HttpStatus.notFound;
    }
    await request.response.close();
  }

  void _handleFile(
    HttpRequest request,
    Uint8List body,
    String path,
    String directory,
    Map<String, Uint8List> directoryFiles,
  ) {
    final name = Uri.decodeComponent(path.substring(directory.length));
    switch (request.method) {
      case 'OPTIONS':
        request.response.statusCode = HttpStatus.ok;
        break;
      case 'PUT':
        directoryFiles[name] = body;
        request.response.statusCode = HttpStatus.created;
        break;
      case 'GET':
        final bytes = directoryFiles[name];
        if (bytes == null) {
          request.response.statusCode = HttpStatus.notFound;
        } else {
          request.response.add(bytes);
        }
        break;
      case 'DELETE':
        if (request.headers.value('if-match') != '"$name"') {
          request.response.statusCode = HttpStatus.preconditionFailed;
          break;
        }
        directoryFiles.remove(name);
        request.response.statusCode = HttpStatus.noContent;
        break;
      default:
        request.response.statusCode = HttpStatus.methodNotAllowed;
    }
  }

  void _writeDirectoryResponse(
    HttpResponse response,
    Map<String, Uint8List> directoryFiles,
    String directory,
  ) {
    response.statusCode = HttpStatus.multiStatus;
    response.headers.contentType = ContentType('application', 'xml');
    response.write(_directoryResponse(directoryFiles, directory));
  }

  String _directoryResponse(
    Map<String, Uint8List> directoryFiles,
    String directory,
  ) {
    final entries = directoryFiles.keys
        .map(
          (name) =>
              '''
<D:response><D:href>$directory${Uri.encodeComponent(name)}</D:href>
<D:propstat><D:prop><D:resourcetype/><D:getetag>"$name"</D:getetag></D:prop>
<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>''',
        )
        .join();
    return '''<?xml version="1.0"?>
<D:multistatus xmlns:D="DAV:"><D:response>
<D:href>$directory</D:href>
<D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
$entries</D:multistatus>''';
  }
}
