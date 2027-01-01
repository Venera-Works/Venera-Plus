import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/sync_records.dart';
import 'package:venera_plus/network/cookie_jar.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'package:venera_plus/foundation/appdata_sync_policy.dart';

FutureOr<void> Function()? _appDataSettingsChangedHandler;
bool _appDataImportInProgress = false;

bool get isAppDataImporting => _appDataImportInProgress;

// Only callbacks originating in the importer are echoes. User events run
// outside this zone, even while the importer awaits a database or a file.
final _importZoneKey = Object();
bool get isAppDataImportNotification =>
    isAppDataImporting && Zone.current[_importZoneKey] == true;

FutureOr<void> Function(File archive, Directory destination)?
_appDataArchiveExtractorForTesting;

@visibleForTesting
void configureAppDataArchiveExtractorForTesting(
  FutureOr<void> Function(File archive, Directory destination)? extractor,
) {
  _appDataArchiveExtractorForTesting = extractor;
}

void registerAppDataSettingsChangedHandler(FutureOr<void> Function()? handler) {
  _appDataSettingsChangedHandler = handler;
}

Future<void> notifyAppDataSettingsChanged() async {
  final handler = _appDataSettingsChangedHandler;
  if (handler != null) {
    await Future.sync(handler);
  }
}

bool get syncStorageAccountsEnabled =>
    appdata.isSettingSyncAllowed(remoteStorageAccountsSetting) &&
    isAppDataSyncDomainEnabled(appdata.implicitData, 'setting');

Future<File> exportAppData([bool sync = true]) => _exportAppData(sync);

Future<File> exportAppDataForInitialUpload() =>
    _exportAppData(true, useDraftExclusions: true);

const _lineageFileName = 'snapshot-lineage.json';

/// 只合并互相独立的偏好。两份快照的数据库、脚本、账号、搜索记录等必须完全一致。
Future<({Object? lineage, Map<String, (Object, Object)> changes})?>
readSnapshotPreferenceChanges(
  String basePath,
  String latestPath,
  int baseVersion,
  int latestVersion,
) => Isolate.run(() {
  ZipFile? base;
  ZipFile? latest;
  try {
    base = ZipFile.openRead(basePath);
    latest = ZipFile.openRead(latestPath);
    Map<String, ZipEntry>? entries(ZipFile zip) {
      final result = <String, ZipEntry>{};
      // 大快照交给用户选择方向，避免自动合并占用过多内存。
      var remaining = 32 * 1024 * 1024;
      for (final entry in zip.getAllEntries()) {
        remaining -= entry.size;
        if (entry.isDir ||
            entry.size < 0 ||
            remaining < 0 ||
            result.containsKey(entry.name)) {
          return null;
        }
        result[entry.name] = entry;
      }
      return result;
    }

    final before = entries(base);
    final after = entries(latest);
    if (before == null || after == null) return null;
    before.remove(_lineageFileName);
    final manifest = after.remove(_lineageFileName);
    final oldData = before.remove('appdata.json');
    final newData = after.remove('appdata.json');
    if (manifest == null ||
        manifest.size == 0 ||
        manifest.size > 128 * 1024 ||
        oldData == null ||
        oldData.size == 0 ||
        newData == null ||
        newData.size == 0 ||
        before.length != after.length ||
        !before.keys.toSet().containsAll([
          'history.db',
          'local_favorite.db',
          'cookie.db',
        ])) {
      return null;
    }
    final original = jsonDecode(utf8.decode(oldData.read()));
    final incoming = jsonDecode(utf8.decode(newData.read()));
    if (original is! Map || incoming is! Map) return null;
    final left = original['settings'];
    final right = incoming['settings'];
    if (left is! Map ||
        right is! Map ||
        left.remove('dataVersion') != baseVersion ||
        right.remove('dataVersion') != latestVersion) {
      return null;
    }
    final changes = <String, (Object, Object)>{};
    for (final key in const [
      'theme_mode',
      'color',
      'language',
      'cacheSize',
      'showFavoriteStatusOnTile',
      'showHistoryStatusOnTile',
      'showDetailedReadingProgress',
      'showUpdateStatusOnTile',
    ]) {
      if (left[key] == right[key]) continue;
      final previous = left.remove(key);
      final next = right.remove(key);
      if (previous == null || next == null) return null;
      Settings.validateValue(key, previous);
      Settings.validateValue(key, next);
      changes[key] = (previous, next);
    }
    if (!syncValuesEqual(original, incoming)) return null;
    for (final entry in before.values) {
      final other = after[entry.name];
      if (other == null ||
          other.size != entry.size ||
          (entry.size > 0 && !listEquals(entry.read(), other.read()))) {
        return null;
      }
    }
    return (
      lineage: jsonDecode(utf8.decode(manifest.read())) as Object?,
      changes: changes,
    );
  } on ZipException {
    return null;
  } on FormatException {
    return null;
  } finally {
    latest?.close();
    base?.close();
  }
});

Future<File> exportSyncSnapshot({
  required bool configuring,
  required VoidCallback authorizationCaptured,
  Map<String, Object>? lineage,
  String? syncMode,
  int? syncIntervalMinutes,
}) => _exportAppData(
  true,
  useDraftExclusions: configuring,
  authorizationCaptured: authorizationCaptured,
  lineage: lineage,
  syncMode: syncMode,
  syncIntervalMinutes: syncIntervalMinutes,
);

Future<File> _exportAppData(
  bool sync, {
  bool useDraftExclusions = false,
  VoidCallback? authorizationCaptured,
  Map<String, Object>? lineage,
  String? syncMode,
  int? syncIntervalMinutes,
}) async {
  final includeAccounts = !sync || syncStorageAccountsEnabled;
  if (includeAccounts) {
    await RemoteStorageAccounts.instance.beforeExportSettings();
  }
  authorizationCaptured?.call();
  final settingsEntry = useDraftExclusions
      ? appdata.exportDraftSyncData()
      : null;
  final mode = syncMode ?? appdataSyncMode(appdata.implicitData);
  final interval =
      syncIntervalMinutes ?? appdataSyncIntervalMinutes(appdata.implicitData);
  final excluded = sync ? appdata.getDisabledSyncFields() : <String>{};
  if (!includeAccounts) {
    excluded.addAll({
      remoteStorageAccountsSetting,
      'syncRemoteLocation',
      'backupRemoteLocation',
    });
  }
  if (sync && !isAppDataSyncDomainEnabled(appdata.implicitData, 'setting')) {
    excluded.addAll({'webdavSyncMode', 'webdavSyncIntervalMinutes'});
  }
  var time = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  var cacheFilePath = FilePath.join(App.cachePath, '$time.venera');
  var cacheFile = File(cacheFilePath);
  var dataPath = App.dataPath;
  if (await cacheFile.exists()) {
    await cacheFile.delete();
  }
  final scriptKeys = {
    for (final source in ComicSourceManager().all())
      if (source.filePath.isNotEmpty && source.scriptDigest != null)
        File(source.filePath).name: (source.key, source.scriptDigest),
  };
  // Drain page turns and reading-time writes after account preparation,
  // immediately before the archive takes its copy of history.db.
  await HistoryManager().flushReadingProgress();
  await Isolate.run(() async {
    final sourceDir = Directory(FilePath.join(dataPath, 'comic_source'));
    final files = sourceDir.listSync().whereType<File>().toList();
    // 仅在备份副本中补齐生效脚本的文件名和内容摘要，不修改本机目录。
    Map<String, Map<String, Object?>>? metadata;
    if (scriptKeys.isNotEmpty) {
      for (final file in files) {
        if (!file.name.endsWith('.js')) continue;
        final active = scriptKeys[file.name];
        if (active == null) continue;
        final digest = SourceFileMetadata.digest(await file.readAsString());
        if (digest != active.$2) continue;
        metadata ??= await SourceFileMetadata.read(sourceDir);
        SourceFileMetadata.selectScript(metadata, active.$1, file.name, digest);
      }
    }
    var historyFile = FilePath.join(dataPath, "history.db");
    var localFavoriteFile = FilePath.join(dataPath, "local_favorite.db");
    // 升级前保存的 syncdata.json 可能缺少目录，按当前策略从完整配置重新投影。
    final settingsPath = FilePath.join(dataPath, 'appdata.json');
    final snapshot =
        jsonDecode(settingsEntry ?? File(settingsPath).readAsStringSync())
            as Map<String, dynamic>;
    final settings = snapshot['settings'] as Map<String, dynamic>;
    if (sync && settingsEntry == null) {
      excluded.addAll(getDisabledAppDataSyncFields(settings));
    }
    settings['webdavSyncMode'] = mode;
    settings['webdavSyncIntervalMinutes'] = interval;
    settings.removeWhere((key, _) => excluded.contains(key));
    var zipFile = ZipFile.open(cacheFilePath);
    var cookies = FilePath.join(dataPath, "cookie.db");
    zipFile.addFile("history.db", historyFile);
    zipFile.addFile("local_favorite.db", localFavoriteFile);
    zipFile.addFileFromBytes('appdata.json', utf8.encode(jsonEncode(snapshot)));
    zipFile.addFile("cookie.db", cookies);
    if (lineage != null) {
      zipFile.addFileFromBytes(
        _lineageFileName,
        utf8.encode(jsonEncode(lineage)),
      );
    }
    for (final file in files) {
      if (metadata != null && file.name == SourceFileMetadata.sidecarFileName) {
        continue;
      }
      zipFile.addFile("comic_source/${file.name}", file.path);
    }
    if (metadata != null) {
      zipFile.addFileFromBytes(
        'comic_source/${SourceFileMetadata.sidecarFileName}',
        utf8.encode(jsonEncode(metadata)),
      );
    }
    zipFile.close();
  });
  return cacheFile;
}

/// 仅读取唯一匹配的授权。无须解包数据库、Cookie 或脚本，也不进入导入流程。
Future<StorageAccount?> readSnapshotAuthorization(
  File archive,
  StorageAccount account,
) async {
  final path = archive.path;
  return Isolate.run(() {
    final zip = ZipFile.openRead(path);
    try {
      final entry = zip.getEntryByName('appdata.json');
      if (entry.isDir || entry.size <= 0 || entry.size > 32 * 1024 * 1024) {
        return null;
      }
      return decodeSnapshotAuthorization(utf8.decode(entry.read()), account);
    } finally {
      zip.close();
    }
  });
}

StorageAccount? decodeSnapshotAuthorization(
  String source,
  StorageAccount account,
) {
  final root = jsonDecode(source);
  final settings = root is Map ? root['settings'] : null;
  final rows = settings is Map ? settings[remoteStorageAccountsSetting] : null;
  if (rows is! List) return null;
  final matches = rows.whereType<Map>().where((row) => row['id'] == account.id);
  if (matches.length != 1) return null;
  final row = matches.single;
  if (row['backend'] != account.backend.name ||
      row['driver'] != account.driver ||
      row['authorization'] is! Map) {
    return null;
  }
  final incoming = StorageAccount.fromJson({
    ...row,
    'name': account.name,
    'oauthCallbackUrl': account.oauthCallbackUrl,
  });
  if (incoming.authUnconfirmed) {
    return mergeExchangeEvidence(account, incoming);
  }
  if (row['persisted'] == false ||
      row['disabled'] == true ||
      (!incoming.authExchangeSettled &&
          ((row['auth_state'] != null && row['auth_state'] != 'ready') ||
              openListRefreshErrorCode(row) != null)) ||
      (row['status'] != null &&
          row['status'] != 'valid' &&
          row['status'] != 'unknown')) {
    return null;
  }
  return account.copyWith(
    authorization: Map<String, dynamic>.from(row['authorization'] as Map)
      ..remove('auth_revision'),
    status: StorageAuthorizationStatus.unknown,
    authUnconfirmed: false,
    authExchangeId: incoming.authExchangeId,
    authExchangeSettled: incoming.authExchangeSettled,
    statusMessage: row['statusMessage'] is String
        ? row['statusMessage'] as String
        : null,
    clearStatusMessage: row['statusMessage'] is! String,
  );
}

/// Called only for guarded restores. The last check runs synchronously before
/// taking ownership of the databases, with no asynchronous gap before close.
class SnapshotApplyCancelled implements Exception {
  const SnapshotApplyCancelled();
}

Future<bool> drainSnapshotWrites() async {
  int generation;
  bool saved;
  do {
    generation = appdata.dataWriteGeneration;
    saved = await appdata.waitForQueuedDataSaves();
    await HistoryManager().flushReadingProgress();
  } while (generation != appdata.dataWriteGeneration);
  return saved;
}

@visibleForTesting
Future<void> Function()? debugAfterHistoryClosed;

// Keep the UI-side commit guard out of the isolate's captured context.
Future<void> _extractAppArchive(String archive, String destination) =>
    Isolate.run(() => ZipFile.openAndExtract(archive, destination));

// 旧备份不含清单。清单损坏时仍允许手动恢复，但不能据此确认继承关系。
Object? _readSnapshotLineage(Directory cacheDir) {
  final file = cacheDir.joinFile(_lineageFileName);
  try {
    if (!file.existsSync() || file.lengthSync() > 128 * 1024) return null;
    return jsonDecode(utf8.decode(file.readAsBytesSync()));
  } on FormatException {
    return null;
  } on FileSystemException {
    return null;
  }
}

Future<void> importAppData(
  File file, {
  bool checkVersion = false,
  bool allowSameOrOlderVersion = false,
  bool restoreSyncPreferences = false,
  Future<void> Function()? onSyncPreferencesRestored,
  bool Function()? canApply,
  void Function(Object? manifest, int? version)? onSnapshotLineage,
}) async {
  var cacheDirPath = FilePath.join(App.cachePath, 'temp_data');
  var cacheDir = Directory(cacheDirPath);
  var success = false;
  if (cacheDir.existsSync()) {
    cacheDir.deleteSync(recursive: true);
  }
  cacheDir.createSync();
  try {
    final archiveExtractor = _appDataArchiveExtractorForTesting;
    if (archiveExtractor == null) {
      await _extractAppArchive(file.path, cacheDirPath);
    } else {
      await Future.sync(() => archiveExtractor(file, cacheDir));
    }
    final comicSourceDir = Directory(
      FilePath.join(cacheDirPath, 'comic_source'),
    );
    Future<void> apply(ReloadImportedSources? reload) async {
      success = await runZoned(
        () => _applyExtractedData(
          cacheDir,
          comicSourceDir,
          checkVersion,
          allowSameOrOlderVersion,
          reload,
          canApply,
          onSnapshotLineage,
          restoreSyncPreferences,
          onSyncPreferencesRestored,
        ),
        zoneValues: {_importZoneKey: true},
      );
    }

    if (comicSourceDir.existsSync()) {
      await ComicSourceManager().withSourceImport(apply);
    } else {
      await apply(null);
    }
  } finally {
    await cacheDir.deleteIgnoreError(recursive: true);
  }
  if (success) await notifyAppDataSettingsChanged();
}

Future<bool> _applyExtractedData(
  Directory cacheDir,
  Directory comicSourceDir,
  bool checkVersion,
  bool allowSameOrOlderVersion,
  ReloadImportedSources? reloadSources,
  bool Function()? canApply,
  void Function(Object? manifest, int? version)? onSnapshotLineage,
  bool restoreSyncPreferences,
  Future<void> Function()? onSyncPreferencesRestored,
) async {
  final backupDir = Directory(
    FilePath.join(
      App.dataPath,
      '.import_backup_${DateTime.now().microsecondsSinceEpoch}',
    ),
  );
  final replacements = <_ImportReplacement>[];
  var reloadHistory = false;
  var reloadLocalFavorites = false;
  var reloadCookies = false;
  var success = false;
  Map<String, dynamic>? previousAppData;
  Map<String, dynamic>? previousImplicit;
  List<StorageAccount>? previousAccounts;
  var rolledBack = false;
  try {
    var historyFile = cacheDir.joinFile("history.db");
    var localFavoriteFile = cacheDir.joinFile("local_favorite.db");
    var appdataFile = cacheDir.joinFile("appdata.json");
    var cookieFile = cacheDir.joinFile("cookie.db");

    Map<String, dynamic>? importedAppdata;
    if (appdataFile.existsSync()) {
      importedAppdata = _decodeImportAppdata(await appdataFile.readAsString());
    }
    if (onSnapshotLineage != null) {
      final settings = importedAppdata?['settings'];
      final version = settings is Map ? settings['dataVersion'] : null;
      // 旧版与部分备份仍可手动导入，只有完整快照可作为跨设备继承依据。
      final complete =
          historyFile.existsSync() &&
          localFavoriteFile.existsSync() &&
          cookieFile.existsSync();
      onSnapshotLineage(
        complete ? _readSnapshotLineage(cacheDir) : null,
        version is int ? version : null,
      );
    }
    if (checkVersion && !allowSameOrOlderVersion && importedAppdata != null) {
      var importedSettings = importedAppdata["settings"];
      var version = importedSettings is Map
          ? importedSettings["dataVersion"]
          : null;
      if (version is int && version <= appdata.settings["dataVersion"]) {
        if (localFavoriteFile.existsSync() && _shouldMergeComicUpdates) {
          final db = sqlite3.open(localFavoriteFile.path);
          try {
            FavoriteSyncData.ensureComicUpdateSchema(db);
            final archiveStates = FavoriteSyncData.readComicUpdateStates(db);
            if (archiveStates.isNotEmpty) {
              _appDataImportInProgress = true;
              _applyImportedComicUpdates(archiveStates);
            }
          } finally {
            db.close();
          }
        }
        return false;
      }
    }

    await RemoteStorageAccounts.instance.beforeExportSettings(forImport: true);
    final hasHistory = historyFile.existsSync();
    final hasFavorites = localFavoriteFile.existsSync();
    if (hasFavorites) await LocalFavoritesManager.cache?.waitForPendingReads();
    if (hasHistory) await HistoryManager.cache?.waitForPendingReads();
    if (canApply != null) {
      final saved = await drainSnapshotWrites();
      if (!saved || !canApply()) throw const SnapshotApplyCancelled();
    } else if (hasHistory) {
      await HistoryManager.cache?.flushReadingProgress();
    }

    previousAccounts = RemoteStorageAccounts.instance.captureLocalAccounts();
    previousAppData =
        jsonDecode(jsonEncode(appdata.toJson())) as Map<String, dynamic>;
    backupDir.createSync();
    Map<(String, int), int>? preservedCheckTimes;
    Map<(String, int), ComicUpdateState>? preservedUpdateStates;
    if (checkVersion) {
      final manager = LocalFavoritesManager.cache;
      if (manager != null && manager.isCurrentGeneration(manager.generation)) {
        preservedUpdateStates = manager.exportComicUpdateStates();
        preservedCheckTimes = {
          for (final entry in preservedUpdateStates.entries)
            if (manager.getUpdateCheckTime(
                  entry.key.$1,
                  ComicType(entry.key.$2),
                ) !=
                null)
              entry.key: manager.getUpdateCheckTime(
                entry.key.$1,
                ComicType(entry.key.$2),
              )!,
        };
      } else {
        final localDbFile = File(
          FilePath.join(App.dataPath, 'local_favorite.db'),
        );
        if (localDbFile.existsSync()) {
          final localDb = sqlite3.open(localDbFile.path);
          try {
            FavoriteSyncData.ensureComicUpdateSchema(localDb);
            preservedUpdateStates = FavoriteSyncData.readComicUpdateStates(
              localDb,
            );
            final rows = localDb.select(
              'SELECT id, type, last_check_time FROM comic_update_state '
              'WHERE last_check_time IS NOT NULL;',
            );
            preservedCheckTimes = {
              for (final row in rows)
                (row['id'] as String, row['type'] as int):
                    row['last_check_time'] as int,
            };
          } finally {
            localDb.close();
          }
        }
      }
    }

    if (hasFavorites && checkVersion) {
      final db = sqlite3.open(localFavoriteFile.path);
      try {
        FavoriteSyncData.ensureComicUpdateSchema(db);
        db.execute('UPDATE comic_update_state SET last_check_time = NULL;');
        if (_shouldMergeComicUpdates &&
            preservedUpdateStates != null &&
            preservedUpdateStates.isNotEmpty) {
          FavoriteSyncData.mergeComicUpdateStates(db, preservedUpdateStates);
        }
        if (preservedCheckTimes != null && preservedCheckTimes.isNotEmpty) {
          final stmt = db.prepare(
            'UPDATE comic_update_state SET last_check_time = ? WHERE id = ? AND type = ?;',
          );
          try {
            for (final entry in preservedCheckTimes.entries) {
              stmt.execute([entry.value, entry.key.$1, entry.key.$2]);
            }
          } finally {
            stmt.close();
          }
        }
      } finally {
        db.close();
      }
    }

    // Everything above operates on temporary files or reads local state.
    // Close both databases before yielding to another UI event.
    _appDataImportInProgress = true;
    if (hasHistory) {
      final manager = HistoryManager();
      manager.beginDatabaseReplacement();
      reloadHistory = true;
      if (manager.isInitialized) manager.close();
    }
    if (hasFavorites) {
      reloadLocalFavorites = true;
      LocalFavoritesManager.cache?.close();
    }
    if (hasHistory) {
      await debugAfterHistoryClosed?.call();
      await HistoryManager().waitForPendingReads();
      await _replaceFileForImport(
        source: historyFile,
        targetPath: FilePath.join(App.dataPath, "history.db"),
        backupDir: backupDir,
        backupName: "history.db",
        replacements: replacements,
      );
    }
    if (hasFavorites) {
      await LocalFavoritesManager.cache?.waitForPendingReads();
      await _replaceFileForImport(
        source: localFavoriteFile,
        targetPath: FilePath.join(App.dataPath, "local_favorite.db"),
        backupDir: backupDir,
        backupName: "local_favorite.db",
        replacements: replacements,
      );
    }
    if (await cookieFile.exists()) {
      _closeCookieJarForImport();
      reloadCookies = true;
      await _replaceFileForImport(
        source: cookieFile,
        targetPath: FilePath.join(App.dataPath, "cookie.db"),
        backupDir: backupDir,
        backupName: "cookie.db",
        replacements: replacements,
      );
    }
    if (reloadSources != null) {
      await _replaceDirectoryForImport(
        source: comicSourceDir,
        targetPath: FilePath.join(App.dataPath, "comic_source"),
        backupDir: backupDir,
        backupName: "comic_source",
        replacements: replacements,
      );
    }

    if (reloadHistory) {
      await HistoryManager().init();
      HistoryManager().notifyChanges();
      ImageFavoriteManager().notifyChanges();
    }
    if (reloadLocalFavorites) {
      await LocalFavoritesManager().init();
      if (checkVersion &&
          _shouldMergeComicUpdates &&
          preservedUpdateStates != null &&
          preservedUpdateStates.isNotEmpty) {
        LocalFavoritesManager().mergeComicUpdateStates(
          preservedUpdateStates,
          notify: false,
        );
      }
      LocalFavoritesManager().notifyChanges();
    }
    if (reloadCookies) {
      _openCookieJarForImport();
    }
    final previousSettings = previousAppData['settings'] as Map;
    Map<String, dynamic>? schedule;
    Future<void> applySettings() async {
      final incoming = importedAppdata;
      if (incoming == null) return;
      schedule = await _applySnapshotSettings(
        incoming,
        previousSettings[remoteLibrariesSetting],
        restoreSyncPreferences: restoreSyncPreferences,
      );
    }

    if (reloadSources != null) {
      await reloadSources(applySettings);
    } else {
      await applySettings();
    }
    if (restoreSyncPreferences) {
      // 所有漫画源均已成功接管会话，此时再更新本机调度和同步基线。
      previousImplicit =
          jsonDecode(jsonEncode(appdata.implicitData)) as Map<String, dynamic>;
      if (schedule != null) {
        final mode = appdataSyncMode(appdata.implicitData);
        final interval = appdataSyncIntervalMinutes(appdata.implicitData);
        _restoreSyncSchedule(schedule!);
        if (mode != appdataSyncMode(appdata.implicitData) ||
            interval != appdataSyncIntervalMinutes(appdata.implicitData)) {
          // 同步更新投影基线，避免下次普通保存把恢复的调度误报为本机修改。
          await appdata.saveData(false);
        }
      }
      await onSyncPreferencesRestored?.call();
      await appdata.writeImplicitData();
    }
    success = true;
    return true;
  } catch (error, stackTrace) {
    // Preflight did not change app data. A rollback save would rotate its backup.
    if (previousAppData == null || !_appDataImportInProgress) rethrow;
    try {
      if (previousImplicit != null) {
        appdata.implicitData
          ..clear()
          ..addAll(previousImplicit);
      }
      final settings = previousAppData['settings'];
      if (settings is Map) {
        appdata.settings.replaceAll(Map<String, dynamic>.from(settings));
        if (previousAccounts != null) {
          RemoteStorageAccounts.instance.restoreImportedBindings(
            previousAccounts,
          );
        }
      }
      var appDataRestored = true;
      try {
        // 设置已按原值恢复，避免把旧的本机设置再次当作快照迁移。
        await appdata.syncData({...previousAppData}..remove('settings'));
      } catch (restoreError, restoreStackTrace) {
        appDataRestored = false;
        Log.error(
          "Import Data",
          "Failed to restore app data after import failure: $restoreError",
          restoreStackTrace,
        );
      }
      await _rollbackImport(
        replacements: replacements,
        reloadHistory: reloadHistory,
        reloadLocalFavorites: reloadLocalFavorites,
        reloadCookies: reloadCookies,
      );
      if (previousImplicit != null && reloadSources != null) {
        await reloadSources(() async {});
      }
      rolledBack = appDataRestored;
    } catch (rollbackError, rollbackStackTrace) {
      Log.error(
        "Import Data",
        "Failed to rollback app data import: $rollbackError",
        rollbackStackTrace,
      );
    }
    Error.throwWithStackTrace(error, stackTrace);
  } finally {
    final applying = _appDataImportInProgress;
    _appDataImportInProgress = false;
    try {
      if (reloadHistory) await HistoryManager().finishDatabaseReplacement();
    } finally {
      if (!applying || success || rolledBack) {
        await backupDir.deleteIgnoreError(recursive: true);
      }
    }
  }
}

/// 先合并账号，再按合并结果解析位置。快照里缺少的引用不能借用本机同名 ID。
Future<Map<String, dynamic>?> _applySnapshotSettings(
  Map<String, dynamic> incoming,
  Object? previousLibraries, {
  required bool restoreSyncPreferences,
}) async {
  final settings = incoming['settings'] as Map<String, dynamic>?;
  if (settings == null) {
    await appdata.syncData(incoming);
    return null;
  }
  if (!settings.containsKey(remoteLibrariesSetting) &&
      settings['webdavComicLibrary'] is List) {
    appdata.settings.remove(RemoteComicLibraryRegistry.legacyMigrationKey);
  }

  final storage = RemoteStorageAccounts.instance;
  final includeAccounts = syncStorageAccountsEnabled;
  final accounts = settings[remoteStorageAccountsSetting];
  final restoreBackup =
      includeAccounts && appdata.isSettingSyncAllowed('backupRemoteLocation');
  final restoreSync =
      restoreSyncPreferences &&
      includeAccounts &&
      appdata.isSettingSyncAllowed('syncRemoteLocation');
  final hasBackup = settings.containsKey('backupRemoteLocation');
  final rawBackup = settings['backupRemoteLocation'];
  final backup = parseAppDataRemoteLocation(rawBackup);
  final clearBackup = restoreBackup && hasBackup && rawBackup == null;
  // 合并前保留当前网盘授权，避免后台初始化读取尚未合并的快照账号。
  final values = Map.of(settings)
    ..remove(remoteStorageAccountsSetting)
    ..remove('backupRemoteLocation')
    ..remove('syncRemoteLocation');
  final libraries = values[remoteLibrariesSetting];
  if (libraries is List && libraries.isNotEmpty) {
    final importedIds = {
      if (includeAccounts && accounts is List)
        for (final row in accounts.whereType<Map>())
          if (row['driver'] is String && (row['driver'] as String).isNotEmpty)
            row['id'],
    };
    // 缺少对应账号时保留本机书库，避免将目录套用到碰巧同 ID 的授权上。
    final accepted = libraries.whereType<Map>().where(
      (row) => importedIds.contains(row['accountId']),
    );
    if (accepted.isEmpty) {
      values.remove(remoteLibrariesSetting);
    } else {
      values[remoteLibrariesSetting] = accepted.toList();
    }
  }
  await appdata.syncData({...incoming, 'settings': values});
  final aliases = <String, String>{};
  if (includeAccounts && accounts is List) {
    await storage.mergeImportedSettings(
      accounts,
      librariesBeforeImport: previousLibraries,
      idAliases: aliases,
      preserveSyncAccountId:
          !restoreSync || !settings.containsKey('syncRemoteLocation'),
      preserveBackupAccount: !restoreBackup || (!clearBackup && backup == null),
      importedBackupAccountId: restoreBackup ? backup?.accountId : null,
    );
  }

  var changed = false;
  var migrate = false;
  final custom = appdata.splitField(
    appdata.settings['disableSyncFields'] as String,
  );
  bool restoreLocation(String key, String legacyKey) {
    if (settings.containsKey(key)) {
      final raw = settings[key];
      final location = parseAppDataRemoteLocation(raw);
      final id = aliases[location?.accountId];
      if (raw != null && id == null) return false;
      appdata.settings[legacyKey] = const [];
      appdata.settings[key] = location == null
          ? null
          : RemoteLocation(
              accountId: id!,
              directory: location.directory,
            ).toJson();
      changed = true;
      return true;
    }
    final legacy = settings[legacyKey];
    if (!custom.contains(legacyKey) &&
        legacy is List &&
        legacy.length == 3 &&
        legacy.every((value) => value is String) &&
        (legacy.first as String).trim().isNotEmpty) {
      appdata.settings.remove(key);
      appdata.settings[legacyKey] = legacy;
      if (legacyKey == 'backupWebdav' && !custom.contains('backupWebdavPath')) {
        final path = settings['backupWebdavPath'];
        if (path is String) appdata.settings['backupWebdavPath'] = path;
      }
      migrate = true;
    }
    return true;
  }

  if (restoreBackup) {
    restoreLocation('backupRemoteLocation', 'backupWebdav');
  }
  final restoreSchedule =
      restoreSync && restoreLocation('syncRemoteLocation', 'webdav');
  final localWebDav = appdata.settings['webdav'];
  // 旧版同步连接仍在使用时，归档先沿用旧格式，交给下次启动迁移。
  if (migrate && (restoreSync || localWebDav is! List || localWebDav.isEmpty)) {
    await storage.migrateLegacyWebDavLocations();
  } else if (changed || migrate) {
    await appdata.saveData(false);
  }
  return restoreSchedule ? settings : null;
}

void _restoreSyncSchedule(Map<String, dynamic> settings) {
  final mode = settings['webdavSyncMode'];
  if (appdata.isSettingSyncAllowed('webdavSyncMode') &&
      appdataSyncModes.contains(mode)) {
    appdata.implicitData['webdavSyncMode'] = mode;
    appdata.implicitData['webdavAutoSync'] = mode != 'manual';
  }
  final minutes = settings['webdavSyncIntervalMinutes'];
  if (appdata.isSettingSyncAllowed('webdavSyncIntervalMinutes') &&
      minutes is int &&
      appdataSyncIntervalOptions.contains(minutes)) {
    appdata.implicitData['webdavSyncIntervalMinutes'] = minutes;
  }
}

bool get _shouldMergeComicUpdates =>
    isAppDataSyncDomainEnabled(appdata.implicitData, 'comicUpdate');

void _applyImportedComicUpdates(Map<(String, int), ComicUpdateState> states) {
  final manager = LocalFavoritesManager.cache;
  if (manager != null && manager.isCurrentGeneration(manager.generation)) {
    manager.mergeComicUpdateStates(states, notify: true);
    return;
  }
  final file = File(FilePath.join(App.dataPath, 'local_favorite.db'));
  if (!file.existsSync()) return;
  final db = sqlite3.open(file.path);
  try {
    FavoriteSyncData.ensureComicUpdateSchema(db);
    FavoriteSyncData.mergeComicUpdateStates(db, states);
  } finally {
    db.close();
  }
}

Map<String, dynamic> _decodeImportAppdata(String content) {
  var data = jsonDecode(content);
  if (data is! Map) {
    throw const FormatException("Invalid appdata.json root");
  }
  var result = Map<String, dynamic>.from(data);
  var settings = result["settings"];
  if (settings != null) {
    if (settings is! Map) {
      throw const FormatException("Invalid appdata.json settings");
    }
    final incoming = Map<String, dynamic>.from(settings);
    appdata.validateSnapshotSettings(incoming);
    result["settings"] = incoming;
  }
  var searchHistory = result["searchHistory"];
  if (searchHistory != null) {
    if (searchHistory is! List ||
        searchHistory.any((element) => element is! String)) {
      throw const FormatException("Invalid appdata.json searchHistory");
    }
    result["searchHistory"] = List<String>.from(searchHistory);
  }
  Appdata.decodeSearchHistoryEntries(result['searchHistoryEntries']);
  return result;
}

class _ImportReplacement {
  const _ImportReplacement._({
    required this.targetPath,
    required this.backupPath,
    required this.wasExisting,
    required this.isDirectory,
  });

  factory _ImportReplacement.file(
    String targetPath,
    Directory backupDir,
    String backupName,
  ) {
    return _ImportReplacement._(
      targetPath: targetPath,
      backupPath: FilePath.join(backupDir.path, backupName),
      wasExisting: File(targetPath).existsSync(),
      isDirectory: false,
    );
  }

  factory _ImportReplacement.directory(
    String targetPath,
    Directory backupDir,
    String backupName,
  ) {
    return _ImportReplacement._(
      targetPath: targetPath,
      backupPath: FilePath.join(backupDir.path, backupName),
      wasExisting: Directory(targetPath).existsSync(),
      isDirectory: true,
    );
  }

  final String targetPath;
  final String backupPath;
  final bool wasExisting;
  final bool isDirectory;

  void backup() {
    if (!wasExisting) return;
    if (isDirectory) {
      Directory(targetPath).renameSync(backupPath);
    } else {
      File(targetPath).renameSync(backupPath);
    }
  }

  void restore() {
    if (isDirectory) {
      Directory(targetPath).deleteIfExistsSync(recursive: true);
      if (wasExisting && Directory(backupPath).existsSync()) {
        Directory(backupPath).renameSync(targetPath);
      }
    } else {
      File(targetPath).deleteIfExistsSync();
      if (wasExisting && File(backupPath).existsSync()) {
        File(backupPath).renameSync(targetPath);
      }
    }
  }
}

Future<void> _replaceFileForImport({
  required File source,
  required String targetPath,
  required Directory backupDir,
  required String backupName,
  required List<_ImportReplacement> replacements,
}) async {
  var replacement = _ImportReplacement.file(targetPath, backupDir, backupName);
  replacement.backup();
  replacements.add(replacement);
  await source.copy(targetPath);
}

Future<void> _replaceDirectoryForImport({
  required Directory source,
  required String targetPath,
  required Directory backupDir,
  required String backupName,
  required List<_ImportReplacement> replacements,
}) async {
  var replacement = _ImportReplacement.directory(
    targetPath,
    backupDir,
    backupName,
  );
  replacement.backup();
  replacements.add(replacement);
  await copyDirectory(source, Directory(targetPath));
}

Future<void> _rollbackImport({
  required List<_ImportReplacement> replacements,
  required bool reloadHistory,
  required bool reloadLocalFavorites,
  required bool reloadCookies,
}) async {
  if (reloadHistory) {
    await _closeHistoryManagerForImport();
  }
  if (reloadLocalFavorites) {
    await _closeLocalFavoritesManagerForImport();
  }
  if (reloadCookies) {
    _closeCookieJarForImport();
  }
  for (var replacement in replacements.reversed) {
    replacement.restore();
  }

  if (reloadHistory) {
    await HistoryManager().init();
    HistoryManager().notifyChanges();
    ImageFavoriteManager().notifyChanges();
  }
  if (reloadLocalFavorites) {
    await LocalFavoritesManager().init();
    LocalFavoritesManager().notifyChanges();
  }
  if (reloadCookies) {
    _openCookieJarForImport();
  }
}

Future<void> _closeHistoryManagerForImport() async {
  final manager = HistoryManager.cache;
  if (manager == null) return;
  await manager.flushReadingProgress();
  await manager.waitForAsyncWrites();
  try {
    manager.close();
  } catch (_) {
    // ignore partially initialized managers
  } finally {
    await manager.waitForPendingReads();
  }
}

Future<void> _closeLocalFavoritesManagerForImport() async {
  final manager = LocalFavoritesManager.cache;
  if (manager == null) return;
  await manager.waitForPendingReads();
  try {
    manager.close();
  } catch (_) {
    // ignore partially initialized managers
  }
}

void _closeCookieJarForImport() {
  try {
    SingleInstanceCookieJar.instance?.dispose();
  } catch (_) {
    // ignore partially initialized cookie jars
  } finally {
    SingleInstanceCookieJar.instance = null;
  }
}

void _openCookieJarForImport() {
  SingleInstanceCookieJar.instance = SingleInstanceCookieJar(
    FilePath.join(App.dataPath, "cookie.db"),
  );
}

Future<void> importPicaData(File file) async {
  var cacheDirPath = FilePath.join(App.cachePath, 'temp_data');
  var cacheDir = Directory(cacheDirPath);
  if (cacheDir.existsSync()) {
    cacheDir.deleteSync(recursive: true);
  }
  cacheDir.createSync();
  try {
    await Isolate.run(() {
      ZipFile.openAndExtract(file.path, cacheDirPath);
    });
    var localFavoriteFile = cacheDir.joinFile("local_favorite.db");
    if (localFavoriteFile.existsSync()) {
      var db = sqlite3.open(localFavoriteFile.path);
      try {
        var folderNames = db
            .select("SELECT name FROM sqlite_master WHERE type='table';")
            .map((e) => e["name"] as String)
            .toList();
        folderNames.removeWhere(
          (e) => e == "folder_order" || e == "folder_sync",
        );
        for (var folderSyncValue in db.select("SELECT * FROM folder_sync;")) {
          var folderName = folderSyncValue["folder_name"];
          String sourceKey = folderSyncValue["key"];
          sourceKey = sourceKey.toLowerCase() == "htmanga"
              ? "wnacg"
              : sourceKey;
          // 有值就跳过
          if (LocalFavoritesManager().findLinked(folderName).$1 != null) {
            continue;
          }
          try {
            LocalFavoritesManager().linkFolderToNetwork(
              folderName,
              sourceKey,
              jsonDecode(folderSyncValue["sync_data"])["folderId"],
            );
          } catch (e, stack) {
            Log.error(e.toString(), stack);
          }
        }
        for (var folderName in folderNames) {
          if (!LocalFavoritesManager().existsFolder(folderName)) {
            LocalFavoritesManager().createFolder(folderName);
          }
          for (var comic in db.select("SELECT * FROM \"$folderName\";")) {
            LocalFavoritesManager().addComic(
              folderName,
              FavoriteItem(
                id: comic['target'],
                name: comic['name'],
                coverPath: comic['cover_path'],
                author: comic['author'],
                type: ComicType(switch (comic['type']) {
                  0 => 'picacg'.hashCode,
                  1 => 'ehentai'.hashCode,
                  2 => 'jm'.hashCode,
                  3 => 'hitomi'.hashCode,
                  4 => 'wnacg'.hashCode,
                  6 => 'nhentai'.hashCode,
                  _ => comic['type'],
                }),
                tags: comic['tags'].split(','),
              ),
            );
          }
        }
      } catch (e) {
        Log.error("Import Data", "Failed to import local favorite: $e");
      } finally {
        db.close();
      }
    }
    var historyFile = cacheDir.joinFile("history.db");
    if (historyFile.existsSync()) {
      var db = sqlite3.open(historyFile.path);
      try {
        for (var comic in db.select("SELECT * FROM history;")) {
          HistoryManager().addHistory(
            History.fromMap({
              "type": switch (comic['type']) {
                0 => 'picacg'.hashCode,
                1 => 'ehentai'.hashCode,
                2 => 'jm'.hashCode,
                3 => 'hitomi'.hashCode,
                4 => 'wnacg'.hashCode,
                5 => 'nhentai'.hashCode,
                _ => comic['type'],
              },
              "id": comic['target'],
              "max_page": comic["max_page"],
              "ep": comic["ep"],
              "page": comic["page"],
              "time": comic["time"],
              "title": comic["title"],
              "subtitle": comic["subtitle"],
              "cover": comic["cover"],
              "readEpisode": [comic["ep"]],
            }),
          );
        }
        List<ImageFavoritesComic> imageFavoritesComicList =
            ImageFavoriteManager().comics;
        for (var comic in db.select("SELECT * FROM image_favorites;")) {
          String sourceKey = comic["id"].split("-")[0];
          // 换名字了, 绅士漫画
          if (sourceKey.toLowerCase() == "htmanga") {
            sourceKey = "wnacg";
          }
          if (ComicSource.find(sourceKey) == null) {
            continue;
          }
          String id = comic["id"].split("-")[1];
          int page = comic["page"];
          // 章节和page是从1开始的, pica 可能有从 0 开始的, 得转一下
          int ep = comic["ep"] == 0 ? 1 : comic["ep"];
          String title = comic["title"];
          String epName = "";
          ImageFavoritesComic? tempComic = imageFavoritesComicList
              .firstWhereOrNull((e) => e.id == id && e.sourceKey == sourceKey);
          ImageFavorite curImageFavorite = ImageFavorite(
            page,
            "",
            null,
            "",
            id,
            ep,
            sourceKey,
            epName,
          );
          if (tempComic == null) {
            tempComic = ImageFavoritesComic(
              id,
              [],
              title,
              sourceKey,
              [],
              [],
              DateTime.now(),
              "",
              {},
              "",
              1,
            );
            tempComic.imageFavoritesEp = [
              ImageFavoritesEp("", ep, [curImageFavorite], epName, 1),
            ];
            imageFavoritesComicList.add(tempComic);
          } else {
            ImageFavoritesEp? tempEp = tempComic.imageFavoritesEp
                .firstWhereOrNull((e) => e.ep == ep);
            if (tempEp == null) {
              tempComic.imageFavoritesEp.add(
                ImageFavoritesEp("", ep, [curImageFavorite], epName, 1),
              );
            } else {
              // 如果已经有这个page了, 就不添加了
              if (tempEp.imageFavorites.firstWhereOrNull(
                    (e) => e.page == page,
                  ) ==
                  null) {
                tempEp.imageFavorites.add(curImageFavorite);
              }
            }
          }
        }
        for (var temp in imageFavoritesComicList) {
          ImageFavoriteManager().addOrUpdateOrDelete(
            temp,
            temp == imageFavoritesComicList.last,
          );
        }
      } catch (e, stack) {
        Log.error("Import Data", "Failed to import history: $e", stack);
      } finally {
        db.close();
      }
    }
  } finally {
    await cacheDir.deleteIgnoreError(recursive: true);
  }
}
