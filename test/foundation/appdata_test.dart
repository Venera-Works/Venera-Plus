import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';

void main() {
  late Directory fallbackDataDir;

  setUpAll(() {
    fallbackDataDir = Directory.systemTemp.createTempSync(
      'venera-appdata-fallback-',
    );
  });

  setUp(() {
    App.dataPath = fallbackDataDir.path;
  });

  tearDownAll(() {
    if (fallbackDataDir.existsSync()) {
      fallbackDataDir.deleteSync(recursive: true);
    }
  });

  test(
    'enhancement snapshot validation precedes replacement, scopes never export device paths',
    () async {
      final directory = await Directory.systemTemp.createTemp('sr-snapshot-');
      final settings = appdata.settings;
      final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
      final previousSearch = appdata.fullSearchHistory;
      final previousEntries = List.of(appdata.searchHistoryEntries);
      addTearDown(() async {
        settings.replaceAll(previous);
        appdata.setFullSearchHistory(previousSearch);
        appdata.searchHistoryEntries
          ..clear()
          ..addAll(previousEntries);
        App.dataPath = fallbackDataDir.path;
        await directory.delete(recursive: true);
      });
      App.dataPath = directory.path;
      const scope = 'comicSpecificSettings';
      const book = 'book@local';
      const local = [
        'srEngine',
        'srWaifu2xExecutable',
        'srWaifu2xModels',
        'srRealcuganExecutable',
        'srRealcuganModels',
        'srCacheMiB',
      ];
      settings.replaceAll({
        'srEnabled': true,
        'srPreset': 'legacyScan',
        'cacheSize': 777,
      });
      await appdata.saveData(false);
      final file = File(p.join(directory.path, 'appdata.json'));
      final before = await file.readAsString();
      for (final invalid in <String, dynamic>{
        'srEnabled': 1,
        'srPreset': 'invalid',
      }.entries) {
        expect(
          () => settings.setReaderSetting(
            'book',
            'local',
            invalid.key,
            invalid.value,
          ),
          throwsFormatException,
        );
        expect(
          () => settings.setDeviceReaderSetting(invalid.key, invalid.value),
          throwsFormatException,
        );
        expect(
          () => settings.setActiveReaderSetting(
            'book',
            'local',
            invalid.key,
            invalid.value,
          ),
          throwsFormatException,
        );
        expect(
          () => appdata.applySyncSettingLeaf([
            scope,
            book,
            invalid.key,
          ], invalid.value),
          throwsFormatException,
        );
        for (final incoming in <Map<String, dynamic>>[
          {invalid.key: invalid.value},
          {
            scope: {
              book: {invalid.key: invalid.value},
            },
          },
        ]) {
          expect(
            () => appdata.validateSnapshotSettings(incoming),
            throwsFormatException,
          );
          await expectLater(
            appdata.syncData({
              'settings': {'cacheSize': 222, ...incoming},
            }),
            throwsFormatException,
          );
          expect(settings['cacheSize'], 777);
          expect(await file.readAsString(), before);
        }
      }
      await appdata.loadDataForTesting(directory.path);
      expect(settings['srPreset'], 'legacyScan');
      expect(settings['srEnabled'], isTrue);
      for (final field in local) {
        expect(
          () => settings.setReaderSetting('book', 'local', field, 'device'),
          throwsFormatException,
        );
        expect(
          () => settings.setDeviceReaderSetting(field, 'device'),
          throwsFormatException,
        );
        appdata.applySyncSettingLeaf([scope, book, field], 'device');
        expect(settings[scope][book], isNot(contains(field)));
      }
      await appdata.syncData({
        'settings': <String, dynamic>{
          scope: {
            book: {
              'enabled': true,
              'srPreset': 'colorWebtoon',
              'readerMode': 'galleryLeftToRight',
              for (final field in local) field: 'device',
            },
          },
        },
      });
      final row = settings[scope][book] as Map;
      for (final field in local) {
        expect(row.containsKey(field), isFalse);
        row[field] = 'injected';
      }
      await appdata.saveData(false);
      final projected = jsonDecode(
        await File(p.join(directory.path, 'syncdata.json')).readAsString(),
      )['settings'];
      for (final map in [projected, appdata.exportSyncSettings()]) {
        expect(map[scope][book]['srPreset'], 'colorWebtoon');
        expect(map[scope][book]['readerMode'], 'galleryLeftToRight');
        for (final field in local) {
          expect(map[scope][book].containsKey(field), isFalse);
        }
      }
      await appdata.loadDataForTesting(directory.path);
      expect(
        settings.getReaderSetting('book', 'local', 'srPreset'),
        'colorWebtoon',
      );
      expect(settings[scope][book].containsKey('srEngine'), isFalse);
    },
  );

  test(
    'bad override rows are rejected on sync but cleaned selectively on local restart',
    () async {
      final dir = await Directory.systemTemp.createTemp('reader-scopes-');
      final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
      final search = appdata.fullSearchHistory;
      final entries = List.of(appdata.searchHistoryEntries);
      addTearDown(() async {
        appdata.settings.replaceAll(previous);
        appdata.setFullSearchHistory(search);
        appdata.searchHistoryEntries
          ..clear()
          ..addAll(entries);
        await dir.delete(recursive: true);
      });
      final values = <String, dynamic>{'deviceId': 'bad', 'srEnabled': false};
      for (final scope in ['comicSpecificSettings', 'deviceSpecificSettings']) {
        for (final bad in <Object>[
          'text',
          [],
          {'enabled': 'false'},
        ]) {
          expect(
            () => appdata.validateSnapshotSettings({
              scope: {'bad': bad},
            }),
            throwsFormatException,
          );
          expect(
            () => appdata.applySyncSettingLeaf([scope, 'bad'], bad),
            throwsFormatException,
          );
          expect(
            () => appdata.applySyncSettingLeaf([scope, 'bad', 'enabled'], 1),
            throwsFormatException,
          );
        }
        values[scope] = {
          'bad': 'text',
          'bad@local': [],
          'wrong': {'enabled': 3},
          'valid@local': {'enabled': true, 'srEnabled': true},
        };
      }
      await File(
        p.join(dir.path, 'appdata.json'),
      ).writeAsString(jsonEncode({'settings': values}));
      await appdata.loadDataForTesting(dir.path);
      final s = appdata.settings;
      for (final scope in ['comicSpecificSettings', 'deviceSpecificSettings']) {
        expect((s[scope] as Map).keys, ['valid@local']);
      }
      expect(s.isDeviceSpecificSettingsEnabled(), isFalse);
      expect(s.getReaderSetting('bad', 'local', 'srEnabled'), isFalse);
      expect(s.getReaderSetting('valid', 'local', 'srEnabled'), isTrue);
      s['comicSpecificSettings']['bad@local'] = 'legacy';
      s['deviceSpecificSettings']['bad'] = [];
      expect(s.getReaderSetting('bad', 'local', 'srEnabled'), isFalse);
      s.setEnabledDeviceSpecificSettings(true);
      s.setEnabledComicSpecificSettings('bad', 'local', true);
      expect(s.isDeviceSpecificSettingsEnabled(), isTrue);
      expect(s.isComicSpecificSettingsEnabled('bad', 'local'), isTrue);
    },
  );

  test('章节交界提示偏好兼容旧备份并清洗无效值', () async {
    final directory = Directory.systemTemp.createTempSync('venera-display-');
    final previousSettings = Map<String, dynamic>.from(
      appdata.toJson()['settings'],
    );
    final previousSearch = appdata.fullSearchHistory;
    final previousEntries = List.of(appdata.searchHistoryEntries);
    App.dataPath = directory.path;
    addTearDown(() async {
      appdata.settings.replaceAll(previousSettings);
      appdata.setFullSearchHistory(previousSearch);
      appdata.searchHistoryEntries
        ..clear()
        ..addAll(previousEntries);
      App.dataPath = fallbackDataDir.path;
      await directory.delete(recursive: true);
    });
    const divider = 'showChapterDividers';
    final primary = File(p.join(directory.path, 'appdata.json'));
    await File(
      '${primary.path}.bak',
    ).writeAsString(jsonEncode({'settings': {}}));
    await appdata.loadDataForTesting(directory.path);
    expect(appdata.settings[divider], isTrue);
    expect(appdata.settings.containsKey(divider), isFalse);

    await primary.writeAsString(
      jsonEncode({
        'settings': {divider: 'false', 'cacheSize': 768},
      }),
    );
    await appdata.loadDataForTesting(directory.path);
    expect(appdata.settings[divider], isTrue);
    expect(appdata.settings['cacheSize'], 768);

    appdata.applySyncSetting(divider, false);
    await appdata.saveData(false);
    await appdata.loadDataForTesting(directory.path);
    expect(appdata.exportSyncSettings(), containsPair(divider, false));

    appdata.applySyncSetting(divider, 1);
    expect(appdata.settings[divider], isTrue);
  });

  test('章节提示沿用漫画和设备设置优先级', () {
    final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
    final settings = appdata.settings;
    addTearDown(() => settings.replaceAll(previous));
    const key = 'showChapterDividers';
    settings.replaceAll({});
    settings[key] = false;
    settings.setEnabledDeviceSpecificSettings(true);
    settings.setDeviceReaderSetting(key, 'false');
    settings.setEnabledComicSpecificSettings('book', 'source', true);
    settings.setReaderSetting('book', 'source', key, 1);
    expect(settings.getReaderSetting('book', 'source', key), isFalse);
    settings.setDeviceReaderSetting(key, true);
    expect(settings.getReaderSetting('book', 'source', key), isTrue);
    settings.setReaderSetting('book', 'source', key, false);
    expect(settings.getReaderSetting('book', 'source', key), isFalse);
    expect(settings.getReaderSetting('other', 'source', key), isTrue);
    expect(appdata.isSettingSyncAllowed('deviceSpecificSettings'), isFalse);
    expect(appdata.isSettingSyncAllowed('comicSpecificSettings'), isTrue);
  });

  test('入队前拒绝非有限数和循环，并允许跨分支复用同一容器', () async {
    final directory = Directory.systemTemp.createTempSync(
      'venera-invalid-settings-',
    );
    const key = 'snapshotRegression';
    App.dataPath = directory.path;
    addTearDown(() async {
      appdata.settings.remove(key);
      appdata.registerSyncDataRequestHandler(null);
      App.dataPath = fallbackDataDir.path;
      await directory.delete(recursive: true);
    });

    final shared = <String, Object?>{'value': 1};
    appdata.settings[key] = [shared, shared];
    await appdata.saveData(false);
    final primary = File(p.join(directory.path, 'appdata.json'));
    final sync = File(p.join(directory.path, 'syncdata.json'));
    final savedPrimary = await primary.readAsString();
    final savedSync = await sync.readAsString();
    expect(jsonDecode(savedPrimary)['settings'][key], [shared, shared]);
    final generation = appdata.dataWriteGeneration;
    final notifications = <Set<String>?>[];
    appdata.registerSyncDataRequestHandler(
      ({domains}) => notifications.add(domains),
    );
    await Future<void>.delayed(Duration.zero);
    notifications.clear();

    final cyclicList = <Object?>[];
    final cyclicMap = <String, Object?>{'list': cyclicList};
    cyclicList.add(cyclicMap);
    for (final invalid in [
      double.nan,
      double.infinity,
      double.negativeInfinity,
      cyclicMap,
    ]) {
      appdata.settings[key] = [
        {'value': invalid},
      ];
      expect(
        appdata.saveData,
        throwsA(
          invalid == cyclicMap
              ? isA<JsonCyclicError>()
              : isA<JsonUnsupportedObjectError>(),
        ),
      );
      expect(appdata.dataWriteGeneration, generation);
      expect(await appdata.waitForQueuedDataSaves(), isTrue);
      expect(await primary.readAsString(), savedPrimary);
      expect(await sync.readAsString(), savedSync);
      expect(notifications, isEmpty);
    }
  });

  test(
    'sync validates aggregate settings before writing either snapshot',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'venera-aggregate-sync-',
      );
      final settings = Map<String, dynamic>.from(appdata.toJson()['settings']);
      final history = appdata.fullSearchHistory;
      final entries = List.of(appdata.searchHistoryEntries);
      App.dataPath = directory.path;
      addTearDown(() async {
        appdata.settings.replaceAll(settings);
        appdata.setFullSearchHistory(history);
        appdata.searchHistoryEntries
          ..clear()
          ..addAll(entries);
        App.dataPath = fallbackDataDir.path;
        await directory.delete(recursive: true);
      });
      final primary = File(p.join(directory.path, 'appdata.json'));
      final backup = File('${primary.path}.bak');
      for (final sources in <List<String>?>[
        null,
        [],
        ['alpha', 'remote'],
      ]) {
        await appdata.syncData({
          'settings': {
            'aggregateSearchMode': 'subset',
            'aggregateSources': sources,
          },
        });
        await appdata.loadDataForTesting(directory.path);
        expect(appdata.settings['aggregateSearchMode'], 'subset');
        expect(appdata.settings['aggregateSources'], sources);
      }

      final primaryBefore = await primary.readAsString();
      final backupBefore = await backup.readAsString();
      for (final (mode, sources) in [
        ('invalid', <String>[]),
        ('subset', 'alpha'),
        ('subset', ['alpha', 42]),
      ]) {
        await expectLater(
          appdata.syncData({
            'settings': {
              'cacheSize': 123,
              'aggregateSearchMode': mode,
              'aggregateSources': sources,
            },
            'searchHistory': ['should not apply'],
          }),
          throwsFormatException,
        );
        expect(await primary.readAsString(), primaryBefore);
        expect(await backup.readAsString(), backupBefore);
        expect(
          jsonDecode(jsonEncode(appdata.toJson())),
          jsonDecode(primaryBefore),
        );
      }

      appdata.settings['disableSyncFields'] =
          'aggregateSearchMode,aggregateSources';
      await appdata.syncData({
        'settings': {
          'cacheSize': 123,
          'aggregateSearchMode': 'invalid',
          'aggregateSources': 'alpha',
        },
      });
      expect(appdata.settings['cacheSize'], 123);
      expect(appdata.settings['aggregateSearchMode'], 'subset');
      expect(appdata.settings['aggregateSources'], ['alpha', 'remote']);
    },
  );

  test('同步快照默认包含网盘账号、同步位置和调度，并遵守高级排除', () async {
    final previousSettings = Map<String, dynamic>.from(
      appdata.toJson()['settings'] as Map,
    );
    addTearDown(() async {
      appdata.settings.replaceAll(previousSettings);
      await appdata.saveData(false);
    });
    final accounts = [
      {
        'id': 'cloud',
        'backend': 'openlist',
        'driver': 'GoogleDrive',
        'name': 'Unused cloud account',
        'authorization': {'refresh_token': 'cloud-refresh'},
      },
      {
        'id': 'webdav',
        'backend': 'webdav',
        'driver': 'webdav',
        'name': 'WebDAV漫画库',
        'authorization': {
          'url': 'https://example.test/dav',
          'user': 'user',
          'password': 'password',
        },
      },
    ];
    final previousImplicit = Map<String, dynamic>.of(appdata.implicitData);
    addTearDown(() => appdata.implicitData = previousImplicit);
    appdata.implicitData.addAll({
      'webdavSyncMode': 'scheduled',
      'webdavSyncIntervalMinutes': 15,
      'webdavSyncPending': true,
    });
    final syncLocation = {'accountId': 'cloud', 'directory': '/Local sync/'};
    appdata.settings.replaceAll({
      'remoteStorageAccounts': accounts,
      'syncRemoteLocation': syncLocation,
    });
    await appdata.saveData(false);
    final snapshot =
        jsonDecode(
              await File(p.join(App.dataPath, 'syncdata.json')).readAsString(),
            )
            as Map<String, dynamic>;
    final settings = snapshot['settings'] as Map;
    expect(settings['remoteStorageAccounts'], accounts);
    expect(settings['syncRemoteLocation'], syncLocation);
    expect(settings['webdavSyncMode'], 'scheduled');
    expect(settings['webdavSyncIntervalMinutes'], 15);
    expect(settings.containsKey('webdavSyncPending'), isFalse);
    expect(appdata.exportSyncSettings()['remoteStorageAccounts'], accounts);

    appdata.settings['remoteStorageAccounts'] = [];
    await appdata.syncData(snapshot);
    expect(appdata.settings['remoteStorageAccounts'], accounts);
    expect(appdata.settings['syncRemoteLocation'], syncLocation);
    const excluded = [
      'syncRemoteLocation',
      'backupRemoteLocation',
      'remoteStorageAccounts',
      'webdavSyncMode',
      'webdavSyncIntervalMinutes',
    ];
    appdata.settings['backupRemoteLocation'] = syncLocation;
    appdata.settings['disableSyncFields'] = excluded.join(',');
    expect(appdata.exportSyncSettings().keys.where(excluded.contains), isEmpty);
  });

  test('reader settings resolve from global, device, then comic scope', () {
    final previousDeviceId = appdata.settings['deviceId'];
    final previousDeviceSettings = appdata.settings['deviceSpecificSettings'];
    final previousComicSettings = appdata.settings['comicSpecificSettings'];
    final previousPageNumber = appdata.settings['showPageNumberInReader'];
    final previousClockInfo =
        appdata.settings['enableClockAndBatteryInfoInReader'];

    try {
      appdata.settings['deviceId'] = 'reader-settings-test-device';
      appdata.settings['deviceSpecificSettings'] = <String, dynamic>{};
      appdata.settings['comicSpecificSettings'] = <String, dynamic>{};
      appdata.settings['showPageNumberInReader'] = true;
      appdata.settings['enableClockAndBatteryInfoInReader'] = true;

      appdata.settings.setEnabledDeviceSpecificSettings(true);
      appdata.settings.setDeviceReaderSetting('showPageNumberInReader', false);
      appdata.settings.setDeviceReaderSetting(
        'enableClockAndBatteryInfoInReader',
        false,
      );

      expect(
        appdata.settings.getReaderSetting(
          'comic-id',
          'source-key',
          'showPageNumberInReader',
        ),
        isFalse,
      );
      expect(
        appdata.settings.getReaderSetting(
          'comic-id',
          'source-key',
          'enableClockAndBatteryInfoInReader',
        ),
        isFalse,
      );

      appdata.settings.setEnabledComicSpecificSettings(
        'comic-id',
        'source-key',
        true,
      );
      appdata.settings.setReaderSetting(
        'comic-id',
        'source-key',
        'showPageNumberInReader',
        true,
      );

      expect(
        appdata.settings.getReaderSetting(
          'comic-id',
          'source-key',
          'showPageNumberInReader',
        ),
        isTrue,
      );
      expect(
        appdata.settings.getReaderSetting(
          'comic-id',
          'source-key',
          'enableClockAndBatteryInfoInReader',
        ),
        isFalse,
      );
    } finally {
      appdata.settings['deviceId'] = previousDeviceId;
      appdata.settings['deviceSpecificSettings'] = previousDeviceSettings;
      appdata.settings['comicSpecificSettings'] = previousComicSettings;
      appdata.settings['showPageNumberInReader'] = previousPageNumber;
      appdata.settings['enableClockAndBatteryInfoInReader'] = previousClockInfo;
    }
  });

  test('active reader setting writes to the current settings scope', () {
    final previousDeviceId = appdata.settings['deviceId'];
    final previousDeviceSettings = appdata.settings['deviceSpecificSettings'];
    final previousComicSettings = appdata.settings['comicSpecificSettings'];
    final previousBrightness = appdata.settings['readerBrightness'];

    try {
      appdata.settings['deviceId'] = 'reader-brightness-test-device';
      appdata.settings['deviceSpecificSettings'] = <String, dynamic>{};
      appdata.settings['comicSpecificSettings'] = <String, dynamic>{};
      appdata.settings['readerBrightness'] = 50;

      appdata.settings.setActiveReaderSetting(
        'comic-id',
        'source-key',
        'readerBrightness',
        60,
      );
      expect(appdata.settings['readerBrightness'], 60);

      appdata.settings.setEnabledDeviceSpecificSettings(true);
      appdata.settings.setActiveReaderSetting(
        'comic-id',
        'source-key',
        'readerBrightness',
        40,
      );
      expect(appdata.settings['readerBrightness'], 60);
      expect(appdata.settings.getDeviceReaderSetting('readerBrightness'), 40);

      appdata.settings.setEnabledComicSpecificSettings(
        'comic-id',
        'source-key',
        true,
      );
      appdata.settings.setActiveReaderSetting(
        'comic-id',
        'source-key',
        'readerBrightness',
        30,
      );
      expect(
        appdata.settings.getReaderSetting(
          'comic-id',
          'source-key',
          'readerBrightness',
        ),
        30,
      );
      expect(appdata.settings.getDeviceReaderSetting('readerBrightness'), 40);
    } finally {
      appdata.settings['deviceId'] = previousDeviceId;
      appdata.settings['deviceSpecificSettings'] = previousDeviceSettings;
      appdata.settings['comicSpecificSettings'] = previousComicSettings;
      appdata.settings['readerBrightness'] = previousBrightness;
    }
  });

  test(
    'saveData queues concurrent writes and keeps the latest snapshot',
    () async {
      final dataDir = Directory.systemTemp.createTempSync('venera-appdata-');
      addTearDown(() {
        appdata.settings['disableSyncFields'] = '';
        appdata.settings['proxy'] = 'system';
        appdata.searchHistory = [];
        if (dataDir.existsSync()) {
          dataDir.deleteSync(recursive: true);
        }
      });

      App.dataPath = dataDir.path;
      appdata.settings['disableSyncFields'] = 'proxy';
      appdata.settings['proxy'] = 'first';
      appdata.searchHistory = ['first'];

      final firstSave = appdata.saveData(false);
      appdata.settings['proxy'] = 'second';
      appdata.searchHistory = ['second'];
      final secondSave = appdata.saveData(false);

      await Future.wait([firstSave, secondSave]);

      final appDataFile = File('${dataDir.path}/appdata.json');
      final syncDataFile = File('${dataDir.path}/syncdata.json');
      final appData = jsonDecode(appDataFile.readAsStringSync());
      final syncData = jsonDecode(syncDataFile.readAsStringSync());

      expect(appData['settings']['proxy'], 'second');
      expect(appData['searchHistory'], ['second']);
      expect(syncData['settings'].containsKey('proxy'), isFalse);
    },
  );

  test(
    'sync callback reentrant save keeps the latest data version on disk',
    () async {
      final dataDir = Directory.systemTemp.createTempSync(
        'venera-appdata-reentrant-save-',
      );
      final previousDataPath = App.dataPath;
      final previousVersion = appdata.settings['dataVersion'];
      Future<void>? reentrantSave;
      var reentered = false;
      addTearDown(() async {
        appdata.registerSyncDataRequestHandler(null);
        appdata.settings['dataVersion'] = previousVersion;
        App.dataPath = previousDataPath;
        if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
      });

      App.dataPath = dataDir.path;
      appdata.settings['dataVersion'] = 40;
      await appdata.saveData(false);
      appdata.registerSyncDataRequestHandler(({domains}) {
        if (reentered) return;
        reentered = true;
        appdata.settings['dataVersion'] = 42;
        reentrantSave = appdata.saveData(false);
      });

      appdata.settings['dataVersion'] = 41;
      await appdata.saveData();
      expect(reentrantSave, isNotNull);
      await reentrantSave!;

      final appData =
          jsonDecode(File('${dataDir.path}/appdata.json').readAsStringSync())
              as Map<String, dynamic>;
      final syncData =
          jsonDecode(File('${dataDir.path}/syncdata.json').readAsStringSync())
              as Map<String, dynamic>;
      expect(appdata.settings['dataVersion'], 42);
      expect((appData['settings'] as Map)['dataVersion'], 42);
      expect((syncData['settings'] as Map)['dataVersion'], 42);
    },
  );

  test('sync snapshot filters sync and archive WebDAV settings', () async {
    final dataDir = Directory.systemTemp.createTempSync(
      'venera-appdata-sync-policy-',
    );
    addTearDown(() {
      App.dataPath = fallbackDataDir.path;
      appdata.settings['disableSyncFields'] = '';
      appdata.settings['webdav'] = [];
      appdata.settings['backupWebdav'] = [];
      appdata.settings['backupWebdavPath'] = '/venera_backup/';
      appdata.settings['backupWebdavSyncEnabled'] = false;
      appdata.settings.remove('webdavComicLibrarySyncEnabled');
      if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
    });

    App.dataPath = dataDir.path;
    appdata.settings['disableSyncFields'] = '';
    appdata.settings['webdav'] = [
      'https://sync.example/dav',
      'sync-user',
      'main-secret',
    ];
    appdata.settings['backupWebdav'] = [
      'https://backup.example/dav',
      'backup-user',
      'backup-secret',
    ];
    appdata.settings['backupWebdavPath'] = '/backup/';
    appdata.settings['backupWebdavSyncEnabled'] = false;

    await appdata.saveData(false);

    final syncContent = File(
      '${dataDir.path}/syncdata.json',
    ).readAsStringSync();
    final syncSettings =
        (jsonDecode(syncContent) as Map<String, dynamic>)['settings']
            as Map<String, dynamic>;
    expect(syncSettings.containsKey('webdav'), isFalse);
    expect(syncSettings.containsKey('backupWebdav'), isFalse);
    expect(syncSettings.containsKey('backupWebdavPath'), isFalse);
    expect(syncContent, isNot(contains('main-secret')));
    expect(syncContent, isNot(contains('backup-secret')));
  });

  test('sync snapshot keeps the home reading folder binding', () {
    final previous = appdata.settings['readingFolder'];
    try {
      appdata.settings['readingFolder'] = 'folder-id';
      expect(appdata.exportSyncSettings()['readingFolder'], 'folder-id');
      appdata.removeSyncSetting('readingFolder');
      expect(appdata.settings['readingFolder'], isNull);
    } finally {
      if (previous == null) {
        appdata.settings.remove('readingFolder');
      } else {
        appdata.settings['readingFolder'] = previous;
      }
    }
  });

  test(
    'comic library config sync ignores legacy opt-out and custom exclusions',
    () async {
      final dataDir = Directory.systemTemp.createTempSync(
        'venera-appdata-library-sync-',
      );
      addTearDown(() {
        App.dataPath = fallbackDataDir.path;
        appdata.settings['disableSyncFields'] = '';
        appdata.settings['webdavComicLibrary'] = [];
        appdata.settings['webdavComicLibraryPath'] = '/venera_comics/';
        appdata.settings['webdavComicLibraryAutoSync'] = true;
        appdata.settings['webdavComicLibrarySyncIntervalMinutes'] = 360;
        appdata.settings.remove('webdavComicLibrarySyncEnabled');
        if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
      });

      App.dataPath = dataDir.path;
      appdata.settings['disableSyncFields'] = [
        'webdavComicLibrary',
        'webdavComicLibraryPath',
        'webdavComicLibraryAutoSync',
        'webdavComicLibrarySyncIntervalMinutes',
        'webdavComicLibrarySyncEnabled',
      ].join(',');
      appdata.settings['webdavComicLibrary'] = [
        'https://library.example/dav',
        'library-user',
        'comic-secret',
      ];
      appdata.settings['webdavComicLibraryPath'] = '/library/';
      appdata.settings['webdavComicLibraryAutoSync'] = false;
      appdata.settings['webdavComicLibrarySyncIntervalMinutes'] = 15;
      appdata.settings['webdavComicLibrarySyncEnabled'] = false;

      await appdata.saveData(false);

      final syncSettings =
          (jsonDecode(File('${dataDir.path}/syncdata.json').readAsStringSync())
                  as Map<String, dynamic>)['settings']
              as Map<String, dynamic>;
      expect(syncSettings['webdavComicLibrary'], [
        'https://library.example/dav',
        'library-user',
        'comic-secret',
      ]);
      expect(syncSettings['webdavComicLibraryPath'], '/library/');
      expect(syncSettings['webdavComicLibraryAutoSync'], isFalse);
      expect(syncSettings['webdavComicLibrarySyncIntervalMinutes'], 15);
      expect(
        syncSettings.containsKey('webdavComicLibrarySyncEnabled'),
        isFalse,
      );
    },
  );

  test(
    'legacy syncData imports comic library config despite old opt-out and custom exclusions',
    () async {
      final dataDir = Directory.systemTemp.createTempSync(
        'venera-appdata-import-policy-',
      );
      addTearDown(() {
        App.dataPath = fallbackDataDir.path;
        appdata.settings['disableSyncFields'] = '';
        appdata.settings['webdav'] = [];
        appdata.settings['webdavComicLibrary'] = [];
        appdata.settings['webdavComicLibraryPath'] = '/venera_comics/';
        appdata.settings['webdavComicLibraryAutoSync'] = true;
        appdata.settings['webdavComicLibrarySyncIntervalMinutes'] = 360;
        appdata.settings.remove('webdavComicLibrarySyncEnabled');
        appdata.implicitData.remove('webdavAutoSync');
        appdata.implicitData.remove('webdavSyncDirection');
        appdata.implicitData.remove('webdavSyncTiming');
        if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
      });

      App.dataPath = dataDir.path;
      appdata.settings['disableSyncFields'] = [
        'webdavComicLibrary',
        'webdavComicLibraryPath',
        'webdavComicLibraryAutoSync',
        'webdavComicLibrarySyncIntervalMinutes',
        'webdavComicLibrarySyncEnabled',
      ].join(',');
      appdata.settings['webdav'] = [
        'https://local-sync.example/dav',
        'local-user',
        'local-secret',
      ];
      appdata.implicitData['webdavAutoSync'] = false;
      appdata.implicitData['webdavSyncDirection'] = 'uploadOnly';
      appdata.implicitData['webdavSyncTiming'] = 'manual';
      appdata.settings['webdavComicLibrary'] = [
        'https://local-library.example/dav',
        'local-user',
        'local-secret',
      ];
      appdata.settings['webdavComicLibraryPath'] = '/local/';
      appdata.settings['webdavComicLibraryAutoSync'] = true;
      appdata.settings['webdavComicLibrarySyncIntervalMinutes'] = 360;
      appdata.settings['webdavComicLibrarySyncEnabled'] = false;

      final remoteSettings = <String, dynamic>{
        'webdav': [
          'https://remote-sync.example/dav',
          'remote-user',
          'remote-secret',
        ],
        'webdavAutoSync': true,
        'webdavSyncDirection': 'downloadOnly',
        'webdavSyncTiming': 'realtime',
        'webdavComicLibrary': [
          'https://remote-library.example/dav',
          'remote-user',
          'remote-secret',
        ],
        'webdavComicLibraryPath': '/remote/',
        'webdavComicLibraryAutoSync': false,
        'webdavComicLibrarySyncIntervalMinutes': 15,
        'webdavComicLibrarySyncEnabled': true,
      };

      await appdata.syncData({
        'settings': remoteSettings,
        'searchHistory': <String>[],
      });

      expect(appdata.settings['webdav'], [
        'https://local-sync.example/dav',
        'local-user',
        'local-secret',
      ]);
      expect(appdata.implicitData['webdavAutoSync'], isFalse);
      expect(appdata.implicitData['webdavSyncDirection'], 'uploadOnly');
      expect(appdata.implicitData['webdavSyncTiming'], 'manual');
      expect(appdata.settings['webdavComicLibrary'], [
        'https://remote-library.example/dav',
        'remote-user',
        'remote-secret',
      ]);
      expect(appdata.settings['webdavComicLibraryPath'], '/remote/');
      expect(appdata.settings['webdavComicLibraryAutoSync'], isFalse);
      expect(appdata.settings['webdavComicLibrarySyncIntervalMinutes'], 15);
      expect(appdata.settings['webdavComicLibrarySyncEnabled'], isFalse);
    },
  );

  test(
    'Bangumi connection and bindings sync while pending progress stays local',
    () async {
      final dataDir = Directory.systemTemp.createTempSync(
        'venera-appdata-bangumi-',
      );
      addTearDown(() {
        App.dataPath = fallbackDataDir.path;
        appdata.settings['disableSyncFields'] = '';
        appdata.settings['bangumiAccessToken'] = '';
        appdata.settings['bangumiUsername'] = '';
        appdata.settings['bangumiAutoSyncEnabled'] = true;
        appdata.settings['bangumiBindings'] = <String, dynamic>{};
        appdata.implicitData.remove('bangumiPendingProgress');
        if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
      });

      App.dataPath = dataDir.path;
      appdata.settings['disableSyncFields'] = 'proxy';
      appdata.settings['bangumiAccessToken'] = 'token';
      appdata.settings['bangumiUsername'] = 'alice';
      appdata.settings['bangumiAutoSyncEnabled'] = false;
      appdata.settings['bangumiBindings'] = {
        'source@comic': {'subjectId': 42},
      };
      appdata.implicitData['bangumiPendingProgress'] = {
        'source@comic': {
          'ep_status': {'value': 12},
        },
      };

      await appdata.saveData(false);
      await appdata.writeImplicitData();
      await appdata.saveData(false);

      final syncData = jsonDecode(
        File('${dataDir.path}/syncdata.json').readAsStringSync(),
      );
      final implicitData = jsonDecode(
        File('${dataDir.path}/implicitData.json').readAsStringSync(),
      );
      expect(syncData['settings']['bangumiAccessToken'], 'token');
      expect(syncData['settings']['bangumiUsername'], 'alice');
      expect(appdata.exportSyncSettings()['bangumiAccessToken'], 'token');
      expect(appdata.exportSyncSettings()['bangumiUsername'], 'alice');
      expect(syncData['settings']['bangumiAutoSyncEnabled'], isFalse);
      expect(syncData['settings']['bangumiBindings'], isNotEmpty);
      expect(
        syncData['settings'].containsKey('bangumiPendingProgress'),
        isFalse,
      );
      expect(implicitData['bangumiPendingProgress'], isNotEmpty);

      await appdata.syncData({
        'settings': {
          'bangumiAccessToken': 'remote-secret',
          'bangumiUsername': 'remote-user',
          'bangumiAutoSyncEnabled': true,
          'bangumiBindings': {
            'remote@comic': {'subjectId': 99},
          },
        },
        'implicitData': {'bangumiPendingProgress': <String, dynamic>{}},
        'searchHistory': <String>[],
      });
      expect(appdata.settings['bangumiAccessToken'], 'remote-secret');
      expect(appdata.settings['bangumiUsername'], 'remote-user');
      expect(appdata.settings['bangumiAutoSyncEnabled'], isTrue);
      expect(
        appdata.settings['bangumiBindings']['remote@comic']['subjectId'],
        99,
      );
      expect(
        appdata.implicitData['bangumiPendingProgress'],
        implicitData['bangumiPendingProgress'],
      );
      final persisted = jsonDecode(
        File('${dataDir.path}/appdata.json').readAsStringSync(),
      );
      expect(persisted['settings']['bangumiAccessToken'], 'remote-secret');
      expect(persisted['settings']['bangumiUsername'], 'remote-user');
      final reexported = jsonDecode(
        File('${dataDir.path}/syncdata.json').readAsStringSync(),
      );
      expect(reexported['settings']['bangumiAccessToken'], 'remote-secret');
      expect(reexported['settings']['bangumiUsername'], 'remote-user');
    },
  );

  test('saveData keeps the previous appdata snapshot as backup', () async {
    final dataDir = Directory.systemTemp.createTempSync('venera-appdata-');
    addTearDown(() {
      appdata.settings['disableSyncFields'] = '';
      appdata.settings['proxy'] = 'system';
      appdata.searchHistory = [];
      if (dataDir.existsSync()) {
        dataDir.deleteSync(recursive: true);
      }
    });

    App.dataPath = dataDir.path;
    appdata.settings['proxy'] = 'first';
    appdata.searchHistory = ['first'];
    await appdata.saveData(false);

    appdata.settings['proxy'] = 'second';
    appdata.searchHistory = ['second'];
    await appdata.saveData(false);

    final appDataFile = File('${dataDir.path}/appdata.json');
    final appData = jsonDecode(appDataFile.readAsStringSync());
    final backupData = jsonDecode(
      File('${appDataFile.path}.bak').readAsStringSync(),
    );

    expect(appData['settings']['proxy'], 'second');
    expect(appData['searchHistory'], ['second']);
    expect(backupData['settings']['proxy'], 'first');
    expect(backupData['searchHistory'], ['first']);
  });

  test(
    'recovers appdata from backup without deleting the invalid file',
    () async {
      final dataDir = Directory.systemTemp.createTempSync(
        'venera-appdata-load-',
      );
      addTearDown(() {
        appdata.settings['proxy'] = 'system';
        appdata.searchHistory = [];
        if (dataDir.existsSync()) {
          dataDir.deleteSync(recursive: true);
        }
      });

      final appDataFile = File(p.join(dataDir.path, 'appdata.json'))
        ..writeAsStringSync('{invalid');
      File('${appDataFile.path}.bak').writeAsStringSync(
        jsonEncode({
          'settings': {'proxy': 'http://127.0.0.1:7890'},
          'searchHistory': ['restored'],
        }),
      );

      await appdata.loadDataForTesting(dataDir.path);

      expect(appdata.settings['proxy'], 'http://127.0.0.1:7890');
      expect(appdata.searchHistory, ['restored']);
      expect(jsonDecode(appDataFile.readAsStringSync()), isA<Map>());
      expect(
        dataDir.listSync().whereType<File>().any(
          (file) => p.basename(file.path).startsWith('appdata.json.corrupt-'),
        ),
        isTrue,
      );
    },
  );

  for (final hasPrimary in [true, false]) {
    test(
      hasPrimary ? '所有配置副本失效时中止加载并保留原文件' : '主配置缺失且仅剩无效备份时中止加载并保留备份',
      () async {
        final dataDir = Directory.systemTemp.createTempSync(
          'venera-appdata-invalid-',
        );
        addTearDown(() => dataDir.deleteSync(recursive: true));
        final contents = {
          if (hasPrimary) 'appdata.json': '{invalid primary',
          'appdata.json.bak': jsonEncode({
            'settings': {'comicTileScale': 'invalid'},
          }),
          if (hasPrimary) 'syncdata.json': jsonEncode({'settings': []}),
        };
        for (final entry in contents.entries) {
          File(p.join(dataDir.path, entry.key)).writeAsStringSync(entry.value);
        }

        await expectLater(
          appdata.loadDataForTesting(dataDir.path),
          throwsA(isA<FileSystemException>()),
        );

        expect(
          dataDir.listSync().map((file) => p.basename(file.path)),
          unorderedEquals(contents.keys),
        );
        for (final entry in contents.entries) {
          expect(
            await File(p.join(dataDir.path, entry.key)).readAsBytes(),
            orderedEquals(utf8.encode(entry.value)),
          );
        }
      },
    );
  }

  test('首次启动没有配置文件时正常初始化并保存设备标识', () async {
    final dataDir = Directory.systemTemp.createTempSync(
      'venera-appdata-first-start-',
    );
    final previousSettings =
        jsonDecode(jsonEncode(appdata.toJson()['settings']))
            as Map<String, dynamic>;
    final previousDataPath = App.dataPath;
    addTearDown(() {
      appdata.settings.replaceAll(previousSettings);
      App.dataPath = previousDataPath;
      dataDir.deleteSync(recursive: true);
    });
    appdata.settings.replaceAll({});
    App.dataPath = dataDir.path;

    await appdata.init();

    final saved =
        jsonDecode(
              await File(p.join(dataDir.path, 'appdata.json')).readAsString(),
            )
            as Map<String, dynamic>;
    final deviceId = saved['settings']['deviceId'];
    expect(
      deviceId,
      isA<String>().having((value) => value.isEmpty, '为空', false),
    );
    expect(appdata.settings['deviceId'], deviceId);
    final syncData =
        jsonDecode(
              await File(p.join(dataDir.path, 'syncdata.json')).readAsString(),
            )
            as Map<String, dynamic>;
    expect(syncData['settings'].containsKey('deviceId'), isFalse);
  });

  test(
    'drops obsolete settings on load and sync without persisting them',
    () async {
      final dataDir = Directory.systemTemp.createTempSync(
        'venera-appdata-obsolete-',
      );
      final previousProxy = appdata.settings['proxy'];
      final previousQuickFavorite = appdata.settings['quickFavorite'];
      final previousSearchHistory = List<String>.from(appdata.searchHistory);
      final previousDataPath = App.dataPath;

      addTearDown(() async {
        App.dataPath = previousDataPath;
        appdata.settings['proxy'] = previousProxy;
        appdata.settings['quickFavorite'] = previousQuickFavorite;
        appdata.searchHistory = previousSearchHistory;
        if (dataDir.existsSync()) {
          dataDir.deleteSync(recursive: true);
        }
      });

      App.dataPath = dataDir.path;

      final appDataFile = File(p.join(dataDir.path, 'appdata.json'));
      appDataFile.writeAsStringSync(
        jsonEncode({
          'settings': {
            'proxy': 'http://127.0.0.1:9090',
            'quickFavorite': 'Favorites',
            'readLaterFolder': 'Old Later Folder',
          },
          'searchHistory': ['sample'],
        }),
      );

      await appdata.loadDataForTesting(dataDir.path);

      expect(appdata.settings['proxy'], 'http://127.0.0.1:9090');
      expect(appdata.settings['quickFavorite'], 'Favorites');
      expect(appdata.settings['readLaterFolder'], isNull);

      await appdata.saveData(false);

      final savedAppData =
          jsonDecode(appDataFile.readAsStringSync()) as Map<String, dynamic>;
      final savedAppSettings = savedAppData['settings'] as Map<String, dynamic>;
      expect(savedAppSettings.containsKey('readLaterFolder'), isFalse);
      expect(savedAppSettings['proxy'], 'http://127.0.0.1:9090');
      expect(savedAppSettings['quickFavorite'], 'Favorites');

      final syncDataFile = File(p.join(dataDir.path, 'syncdata.json'));
      final savedSyncData =
          jsonDecode(syncDataFile.readAsStringSync()) as Map<String, dynamic>;
      final savedSyncSettings =
          savedSyncData['settings'] as Map<String, dynamic>;
      expect(savedSyncSettings.containsKey('readLaterFolder'), isFalse);
      expect(savedSyncSettings['quickFavorite'], 'Favorites');

      await appdata.syncData({
        'settings': {
          'quickFavorite': 'Updated Favorites',
          'readLaterFolder': 'Synced Obsolete Folder',
        },
        'searchHistory': ['synced-sample'],
      });

      expect(appdata.settings['quickFavorite'], 'Updated Favorites');
      expect(appdata.settings['readLaterFolder'], isNull);

      final afterSyncData =
          jsonDecode(appDataFile.readAsStringSync()) as Map<String, dynamic>;
      final afterSyncSettings =
          afterSyncData['settings'] as Map<String, dynamic>;
      expect(afterSyncSettings.containsKey('readLaterFolder'), isFalse);
      expect(afterSyncSettings['quickFavorite'], 'Updated Favorites');
    },
  );

  test('save requests notify only when sync-visible data changes', () async {
    final previousSearch = appdata.fullSearchHistory;
    final previousCategories = List<dynamic>.from(
      appdata.settings['categories'],
    );
    final previousDeviceSettings = Map<String, dynamic>.from(
      appdata.settings['deviceSpecificSettings'],
    );
    final changes = <Set<String>>[];
    await appdata.saveData(false);
    appdata.registerSyncDataRequestHandler(({domains}) {
      changes.add(Set<String>.of(domains ?? const {}));
    });
    addTearDown(() async {
      appdata.registerSyncDataRequestHandler(null);
      appdata.setFullSearchHistory(previousSearch);
      appdata.settings['categories'] = previousCategories;
      appdata.settings['deviceSpecificSettings'] = previousDeviceSettings;
      await appdata.saveData(false);
    });

    await appdata.saveData();
    expect(changes, isEmpty);

    appdata.settings['deviceSpecificSettings'] = {'device-only': true};
    await appdata.saveData();
    expect(changes, isEmpty);

    (appdata.settings['categories'] as List).add('nested-sync-change');
    await appdata.saveData();
    expect(changes, [
      <String>{'setting'},
    ]);

    appdata.addSearchHistory('saved-search-notification');
    await appdata.saveData(false);
    expect(changes, [
      <String>{'setting'},
      <String>{'search'},
    ]);
    appdata.removeSearchHistory('saved-search-notification');
    await appdata.saveData(false);
    expect(changes, [
      <String>{'setting'},
      <String>{'search'},
      <String>{'search'},
    ]);
  });

  test('invalid known setting types recover a valid backup', () async {
    final directory = Directory.systemTemp.createTempSync(
      'venera-setting-type-',
    );
    final previous = appdata.settings['comicTileScale'];
    addTearDown(() {
      appdata.settings['comicTileScale'] = previous;
      directory.deleteSync(recursive: true);
    });
    File('${directory.path}/appdata.json').writeAsStringSync(
      jsonEncode({
        'settings': {'comicTileScale': 'bad'},
        'searchHistory': [],
      }),
    );
    File('${directory.path}/appdata.json.bak').writeAsStringSync(
      jsonEncode({
        'settings': {'comicTileScale': 1.0},
        'searchHistory': [],
      }),
    );
    await appdata.loadDataForTesting(directory.path);
    expect(appdata.settings['comicTileScale'], 1.0);
    final recovered = jsonDecode(
      File('${directory.path}/appdata.json').readAsStringSync(),
    );
    expect(recovered['settings']['comicTileScale'], 1.0);
  });

  test(
    'removed known settings read defaults without reviving persisted membership',
    () async {
      final previousSettings =
          jsonDecode(jsonEncode(appdata.toJson()['settings']))
              as Map<String, dynamic>;
      final previousSearch = appdata.fullSearchHistory;
      addTearDown(() {
        appdata.settings.replaceAll(previousSettings);
        appdata.setFullSearchHistory(previousSearch);
      });
      for (final root in [
        'comicTileScale',
        'comicSpecificSettings',
        'comicLayoutDetections',
        'blockedWords',
      ]) {
        appdata.removeSyncSetting(root);
      }
      expect(appdata.settings['comicTileScale'], 1.0);
      expect(appdata.settings['comicSpecificSettings'], isEmpty);
      expect(
        appdata.settings.comicReaderModeOverride('comic', 'source'),
        isNull,
      );
      expect(
        appdata.settings.isComicSpecificSettingsEnabled('comic', 'source'),
        isFalse,
      );
      appdata.settings.getReaderSetting('comic', 'source', 'comicTileScale');
      appdata.settings.comicLayout('comic', 'source');
      for (final root in [
        'comicTileScale',
        'comicSpecificSettings',
        'comicLayoutDetections',
        'blockedWords',
      ]) {
        expect(appdata.exportSyncSettings().containsKey(root), isFalse);
      }
      await appdata.saveData(false);
      await appdata.loadDataForTesting(App.dataPath);
      expect(appdata.settings['comicTileScale'], 1.0);
      expect(appdata.settings['comicSpecificSettings'], isEmpty);
      expect(
        appdata.exportSyncSettings().containsKey('comicTileScale'),
        isFalse,
      );
      expect(
        appdata.exportSyncSettings().containsKey('comicSpecificSettings'),
        isFalse,
      );
      appdata.settings.setReaderSetting(
        'comic',
        'source',
        'splitDualPage',
        true,
      );
      appdata.settings['blockedWords'].add('new-user-edit');
      await appdata.saveData(false);
      expect(appdata.exportSyncSettings()['comicSpecificSettings'], {
        'comic@source': {'splitDualPage': true},
      });
      expect(appdata.exportSyncSettings()['blockedWords'], ['new-user-edit']);
    },
  );
}
