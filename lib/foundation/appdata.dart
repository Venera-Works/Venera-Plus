import 'dart:async';
import 'dart:convert';

import 'package:venera_plus/foundation/sync_records.dart';
import 'package:venera_plus/foundation/appdata_sync_policy.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/comic_layout.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/image_enhancement/engines.dart';
import 'package:venera_plus/foundation/init.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/navigation_settings.dart';
import 'package:venera_plus/foundation/search_history.dart';
import 'package:venera_plus/foundation/keyword_rule.dart';

Map<String, dynamic> _copySettingsMap(Map<Object?, Object?> value) =>
    _copySettingsValue(value) as Map<String, dynamic>;

dynamic _copySettingsValue(Object? value, [Set<Object>? ancestors]) {
  if (value is Map || value is List) {
    final container = value!;
    final path = ancestors ?? Set<Object>.identity();
    if (!path.add(container)) throw JsonCyclicError(container);
    try {
      if (container is Map) {
        return <String, dynamic>{
          for (final entry in container.entries)
            entry.key as String: _copySettingsValue(entry.value, path),
        };
      }
      return <dynamic>[
        for (final item in container as List) _copySettingsValue(item, path),
      ];
    } finally {
      path.remove(container);
    }
  }
  if (value is num && !value.isFinite) throw JsonUnsupportedObjectError(value);
  if (value == null || value is String || value is num || value is bool) {
    return value;
  }
  // 兼容通过 toJson 写入的设置值。
  return jsonDecode(jsonEncode(value));
}

class Appdata with Init {
  Appdata._create();

  final Settings settings = Settings._create();

  var searchHistory = <String>[];
  final _overflowSearchHistory = <String>[];
  final _searchHistoryOrders = <String, num>{};
  int _nextSearchHistoryOrder = -1;
  final searchHistoryEntries = <SearchHistoryEntry>[];

  List<String> get fullSearchHistory => [
    ...searchHistory,
    ..._overflowSearchHistory,
  ];

  void setFullSearchHistory(
    List<String> orderedKeywords, {
    Map<String, num>? orders,
  }) {
    _overflowSearchHistory.clear();
    searchHistory.clear();
    _searchHistoryOrders.clear();
    for (var i = 0; i < orderedKeywords.length; i++) {
      final keyword = orderedKeywords[i];
      if (i < 50) {
        searchHistory.add(keyword);
      } else {
        _overflowSearchHistory.add(keyword);
      }
      final order = orders == null ? i : orders[keyword];
      if (order != null) {
        _searchHistoryOrders[keyword] = order;
        final next = order.floor() - 1;
        if (next < _nextSearchHistoryOrder) {
          _nextSearchHistoryOrder = next;
        }
      }
    }
    _ensureSearchHistoryOrders();
  }

  void _ensureSearchHistoryOrders() {
    final count = searchHistory.length + _overflowSearchHistory.length;
    var changed = _searchHistoryOrders.length != count;
    if (_searchHistoryOrders.isEmpty && _nextSearchHistoryOrder == -1) {
      // Old backups store only a list. Seed it once, never renumber after edits.
      for (var i = 0; i < count; i++) {
        final keyword = i < searchHistory.length
            ? searchHistory[i]
            : _overflowSearchHistory[i - searchHistory.length];
        _searchHistoryOrders[keyword] = i;
      }
      return;
    }
    for (var i = count - 1; i >= 0; i--) {
      final keyword = i < searchHistory.length
          ? searchHistory[i]
          : _overflowSearchHistory[i - searchHistory.length];
      if (!_searchHistoryOrders.containsKey(keyword)) {
        _searchHistoryOrders[keyword] = _nextSearchHistoryOrder--;
        changed = true;
      }
    }
    if (changed) {
      final live = {...searchHistory, ..._overflowSearchHistory};
      _searchHistoryOrders.removeWhere((keyword, _) => !live.contains(keyword));
    }
  }

  SyncRecords exportSearchHistoryRecords() {
    _ensureSearchHistoryOrders();
    return {
      for (final keyword in searchHistory)
        syncRecordKey('search', [keyword]): {
          'order': _searchHistoryOrders[keyword],
        },
      for (final keyword in _overflowSearchHistory)
        syncRecordKey('search', [keyword]): {
          'order': _searchHistoryOrders[keyword],
        },
    };
  }

  /// Shared by live persistence and isolated legacy readers.
  static ({Map<String, num> orders, int nextOrder}) decodeSearchHistoryOrder(
    Map<Object?, Object?> data,
    List<String> keywords,
  ) {
    final rawOrders = data['searchHistoryOrders'];
    final rawNext = data['nextSearchHistoryOrder'];
    if (rawNext != null && rawNext is! int) {
      throw const FormatException(
        'Next search history order must be an integer',
      );
    }
    var next = rawNext is int && rawNext < -1 ? rawNext : -1;
    final orders = <String, num>{};
    if (rawOrders == null) {
      for (var i = 0; i < keywords.length; i++) {
        orders[keywords[i]] = i;
      }
    } else {
      if (rawOrders is! Map) {
        throw const FormatException('Search history orders must be an object');
      }
      for (final entry in rawOrders.entries) {
        if (entry.key is! String ||
            entry.value is! num ||
            !(entry.value as num).isFinite) {
          throw const FormatException('Invalid search history order');
        }
      }
      for (final keyword in keywords) {
        final order = rawOrders[keyword];
        if (order is num) {
          orders[keyword] = order;
          final floor = order.floor() - 1;
          if (floor < next) {
            next = floor;
          }
        }
      }
      for (var i = keywords.length - 1; i >= 0; i--) {
        if (!orders.containsKey(keywords[i])) {
          orders[keywords[i]] = next--;
        }
      }
    }
    return (orders: orders, nextOrder: next);
  }

  Future<void> _writeQueue = Future.value();
  Future<bool> _lastDataSave = Future.value(true);
  int _dataWriteGeneration = 0;

  /// Advances when a settings snapshot is queued, including writes still in flight.
  int get dataWriteGeneration => _dataWriteGeneration;

  /// Waits for the saves already queued and reports whether the latest one
  /// wrote its snapshot successfully.
  Future<bool> waitForQueuedDataSaves() => _lastDataSave;

  ({
    List<String> keys,
    Map<String, dynamic> values,
    Map<String, dynamic> schedule,
  })?
  _preservedSaveSettings;

  Map<String, dynamic> _captureSyncSchedule() => {
    'webdavSyncMode': appdataSyncMode(implicitData),
    'webdavSyncIntervalMinutes': appdataSyncIntervalMinutes(implicitData),
  };

  /// Keeps committed values and absent keys in snapshots while a draft is used
  /// in memory. The returned callback releases the preservation.
  VoidCallback preserveSettingsForSave(
    List<String> keys,
    Map<String, dynamic> committed,
  ) {
    if (_preservedSaveSettings != null) {
      throw StateError('Settings are already being preserved for save');
    }
    final preserved = (
      keys: List<String>.unmodifiable(keys),
      values: _copySettingsMap(committed),
      schedule: _captureSyncSchedule(),
    );
    _preservedSaveSettings = preserved;
    return () {
      if (_preservedSaveSettings == preserved) _preservedSaveSettings = null;
    };
  }

  FutureOr<void> Function({Set<String>? domains})? _syncDataRequestHandler;
  Set<String> _pendingSyncDomains = {};
  Map<String, dynamic>? _lastSyncDataSnapshot;

  void registerSyncDataRequestHandler(
    FutureOr<void> Function({Set<String>? domains})? handler,
  ) {
    _syncDataRequestHandler = handler;
    _lastSyncDataSnapshot ??= _captureSyncDataSnapshot();
    _notifySyncDataChanges();
  }

  void _notifySyncDataChanges([Set<String> changedDomains = const {}]) {
    _pendingSyncDomains.addAll(changedDomains);
    final handler = _syncDataRequestHandler;
    if (handler == null || _pendingSyncDomains.isEmpty) return;
    final domains = _pendingSyncDomains;
    _pendingSyncDomains = {};
    unawaited(Future.sync(() => handler(domains: domains)));
  }

  void notifySettingsChanged() {
    if (isAppDataSyncDomainEnabled(implicitData, 'setting')) {
      _notifySyncDataChanges({'setting'});
    }
  }

  Map<String, dynamic> _captureAppDataSnapshot() => _copySettingsMap(toJson());

  Map<String, dynamic> _captureSyncDataSnapshot() =>
      _projectSyncData(_captureAppDataSnapshot());

  Map<String, dynamic> _projectSyncData(
    Map<String, dynamic> snapshot, [
    Map<String, dynamic>? schedule,
  ]) {
    final savedSettings = snapshot['settings'] as Map<String, dynamic>;
    return {
      ...snapshot,
      'settings': _projectSyncSettings(savedSettings, schedule),
    };
  }

  Map<String, dynamic> _projectSyncSettings(
    Map<String, dynamic> values, [
    Map<String, dynamic>? schedule,
  ]) {
    final disabled = getDisabledAppDataSyncFields(values);
    return {
      for (final entry in values.entries)
        if (!disabled.contains(entry.key))
          entry.key: Settings.syncValue(entry.key, entry.value),
      for (final entry in (schedule ?? _captureSyncSchedule()).entries)
        if (!disabled.contains(entry.key)) entry.key: entry.value,
    };
  }

  /// Builds the initial upload's settings entry using the draft exclusions.
  String? exportDraftSyncData() => _preservedSaveSettings == null
      ? null
      : jsonEncode(_captureSyncDataSnapshot());

  Set<String> _changedSyncDomains(
    Map<String, dynamic>? previous,
    Map<String, dynamic> current,
  ) {
    if (previous == null) return const {};
    final changed = <String>{};
    if (!syncValuesEqual(previous['settings'], current['settings'])) {
      changed.add('setting');
    }
    for (final entry in previous.entries) {
      if (entry.key == 'settings') continue;
      if (!current.containsKey(entry.key) ||
          !syncValuesEqual(entry.value, current[entry.key])) {
        changed.add('search');
        break;
      }
    }
    if (!changed.contains('search')) {
      for (final entry in current.entries) {
        if (entry.key == 'settings') continue;
        if (!previous.containsKey(entry.key)) {
          changed.add('search');
          break;
        }
      }
    }
    return changed;
  }

  /// Queues a settings snapshot and reports sync changes when the save
  /// finishes, including local changes that still need a retry.
  Future<void> saveData([bool sync = true]) {
    final snapshot = _captureAppDataSnapshot();
    final preserved = _preservedSaveSettings;
    // 排队的保存与配置提交共享已提交的调度，失败时不能把草稿写入同步基线。
    final schedule = preserved?.schedule ?? _captureSyncSchedule();
    _dataWriteGeneration++;
    final write = _enqueueWrite(() async {
      // The queue resolves the draft outcome before any following save uses
      // its three settings. Other values come from this save's own snapshot.
      if (preserved != null) {
        final savedSettings = snapshot['settings'] as Map<String, dynamic>;
        for (final key in preserved.keys) {
          if (preserved.values.containsKey(key)) {
            savedSettings[key] = preserved.values[key];
          } else {
            savedSettings.remove(key);
          }
        }
      }
      final syncJson = _projectSyncData(snapshot, schedule);
      final previous = _lastSyncDataSnapshot;
      final primary = File(FilePath.join(App.dataPath, 'appdata.json'));
      final projection = File(FilePath.join(App.dataPath, 'syncdata.json'));
      try {
        await Future.wait([
          _writeTextAtomically(primary, jsonEncode(snapshot)),
          _writeTextAtomically(projection, jsonEncode(syncJson)).then((_) {
            _lastSyncDataSnapshot = syncJson;
          }),
        ]);
      } finally {
        if (sync) {
          _notifySyncDataChanges(_changedSyncDomains(previous, syncJson));
        }
      }
    });
    _lastDataSave = write.then(
      (_) => true,
      onError: (Object _, StackTrace _) => false,
    );
    return write;
  }

  /// Commits the draft while ordinary saves still use the preserved values.
  /// [ensureCurrent] may throw to abort before replacing either file.
  Future<void> commitPreservedSettings(VoidCallback ensureCurrent) {
    final preserved = _preservedSaveSettings;
    if (preserved == null) throw StateError('No settings draft to commit');
    final snapshot = _captureAppDataSnapshot();
    final schedule = _captureSyncSchedule();
    final savedSettings = snapshot['settings'] as Map<String, dynamic>;
    final committedValues = {
      for (final key in preserved.keys)
        if (savedSettings.containsKey(key)) key: savedSettings[key],
    };
    _dataWriteGeneration++;
    return _enqueueWrite(() async {
      ensureCurrent();
      final syncJson = _projectSyncData(snapshot, schedule);
      await _writeAppDataCommit(
        jsonEncode(snapshot),
        jsonEncode(syncJson),
        ensureCurrent,
      );
      preserved.values
        ..clear()
        ..addAll(committedValues);
      preserved.schedule.addAll(schedule);
      _lastSyncDataSnapshot = syncJson;
    });
  }

  Future<void> recordSearchHistory(
    SearchHistoryEntry entry, {
    bool sync = true,
  }) {
    final index = searchHistoryEntries.indexWhere(
      (value) => value.identity == entry.identity,
    );
    if (index == 0 &&
        searchHistoryEntries.first.page == entry.page &&
        searchHistoryEntries.first.sourceName == entry.sourceName &&
        searchHistory.firstOrNull == entry.keyword) {
      return Future.value();
    }
    if (index >= 0) searchHistoryEntries.removeAt(index);
    searchHistoryEntries.insert(0, entry);
    if (searchHistoryEntries.length > 50) searchHistoryEntries.removeLast();
    if (searchHistory.firstOrNull != entry.keyword) {
      _rememberSearchKeyword(entry.keyword);
    }
    return saveData(sync);
  }

  Future<void> removeSearchHistoryEntry(String identity) {
    searchHistoryEntries.removeWhere((entry) => entry.identity == identity);
    return saveData();
  }

  Future<void> clearSearchHistoryEntries() {
    searchHistoryEntries.clear();
    return saveData();
  }

  static List<SearchHistoryEntry> decodeSearchHistoryEntries(Object? value) {
    if (value == null) return [];
    if (value is! List) {
      throw const FormatException('Detailed search history must be a list');
    }
    final entries = <SearchHistoryEntry>[];
    final identities = <String>{};
    for (final item in value) {
      if (item is! Map || item.keys.any((key) => key is! String)) {
        throw const FormatException('Invalid detailed search history entry');
      }
      final entry = SearchHistoryEntry.fromJson(
        Map<String, dynamic>.from(item),
      );
      if (identities.add(entry.identity) && entries.length < 50) {
        entries.add(entry);
      }
    }
    return entries;
  }

  void _rememberSearchKeyword(String keyword) {
    _ensureSearchHistoryOrders();
    _searchHistoryOrders[keyword] = _nextSearchHistoryOrder--;
    _overflowSearchHistory.remove(keyword);
    if (searchHistory.contains(keyword)) {
      searchHistory.remove(keyword);
    }
    searchHistory.insert(0, keyword);
    if (searchHistory.length > 50) {
      final overflow = searchHistory.removeLast();
      if (!_overflowSearchHistory.contains(overflow)) {
        _overflowSearchHistory.insert(0, overflow);
      }
    }
  }

  void addSearchHistory(String keyword) {
    _rememberSearchKeyword(keyword);
    saveData();
  }

  void removeSearchHistory(String keyword) {
    searchHistory.remove(keyword);
    _overflowSearchHistory.remove(keyword);
    _searchHistoryOrders.remove(keyword);
    saveData();
  }

  void clearSearchHistory() {
    searchHistory.clear();
    _overflowSearchHistory.clear();
    _searchHistoryOrders.clear();
    saveData();
  }

  Map<String, dynamic> toJson() {
    settings._materializeChangedDefaults();
    _ensureSearchHistoryOrders();
    return {
      'settings': settings._data,
      'searchHistory': searchHistory,
      if (_overflowSearchHistory.isNotEmpty)
        'overflowSearchHistory': _overflowSearchHistory,
      if (_searchHistoryOrders.isNotEmpty)
        'searchHistoryOrders': _searchHistoryOrders,
      if (_nextSearchHistoryOrder != -1)
        'nextSearchHistoryOrder': _nextSearchHistoryOrder,
      if (searchHistoryEntries.isNotEmpty)
        'searchHistoryEntries': [
          for (final entry in searchHistoryEntries) entry.toJson(),
        ],
    };
  }

  List<String> splitField(String merged) {
    return merged
        .split(',')
        .map((field) => field.trim())
        .where((field) => field.isNotEmpty)
        .toList();
  }

  /// Returns the effective set of forbidden / device-local setting keys.
  Set<String> getDisabledSyncFields({bool forExport = false}) =>
      getDisabledAppDataSyncFields(settings._data);

  /// Checks if a setting key is allowed to be exported or imported via sync.
  bool isSettingSyncAllowed(String rootKey) {
    return !getDisabledSyncFields().contains(rootKey);
  }

  /// Exports settings that are permitted by sync safety policies.
  Map<String, dynamic> exportSyncSettings() {
    settings._materializeChangedDefaults();
    return _projectSyncSettings(settings._data);
  }

  /// Validates known setting roots against their existing default value types.
  /// Unknown extension settings remain JSON-valued rather than a new allowlist.
  void validateSyncSetting(String key, Object? value) {
    Settings.validateValue(
      key,
      Settings._normalizeDisplayPreference(key, value),
    );
  }

  /// Applies a single root setting if permitted.
  void applySyncSetting(String key, dynamic value) {
    if (!isSettingSyncAllowed(key) || key == appdataObsoleteSyncSetting) return;
    validateSyncSetting(key, value);
    settings[key] = value;
  }

  /// Applies a nested setting leaf along [path] if the root key is permitted.
  void applySyncSettingLeaf(List<String> path, dynamic value) {
    if (path.isEmpty) return;
    final rootKey = path.first;
    if (Settings._scopes.contains(rootKey)) {
      if (path.length == 1) {
        validateSyncSetting(rootKey, value);
      } else if (path.length == 2) {
        Settings.syncValue(rootKey, {path[1]: value}, strict: true);
      } else if (path[2] == 'enabled' ||
          Settings._readerEnhancement.contains(path[2])) {
        if (path.length != 3) {
          throw const FormatException('Invalid reader setting path');
        }
        Settings._validateReaderField(path[2], value);
      }
    }
    if (!isSettingSyncAllowed(rootKey) ||
        rootKey == appdataObsoleteSyncSetting) {
      return;
    }
    if (path.length == 1) {
      applySyncSetting(rootKey, value);
      return;
    }

    final current = settings[rootKey];
    final rootMap = current is Map
        ? Map<String, dynamic>.from(current)
        : <String, dynamic>{};

    Map<String, dynamic> cursor = rootMap;
    for (int i = 1; i < path.length - 1; i++) {
      final key = path[i];
      final next = cursor[key];
      if (next is Map) {
        final childMap = Map<String, dynamic>.from(next);
        cursor[key] = childMap;
        cursor = childMap;
      } else {
        final childMap = <String, dynamic>{};
        cursor[key] = childMap;
        cursor = childMap;
      }
    }
    cursor[path.last] = value;
    validateSyncSetting(rootKey, rootMap);
    settings[rootKey] = rootMap;
  }

  /// Removes a nested setting leaf along [path] if the root key is permitted.
  void removeSyncSettingLeaf(List<String> path) {
    if (path.isEmpty) return;
    final rootKey = path.first;
    if (!isSettingSyncAllowed(rootKey) ||
        rootKey == appdataObsoleteSyncSetting) {
      return;
    }
    if (path.length == 1) {
      settings.remove(rootKey);
      return;
    }
    if (!settings.containsKey(rootKey)) return;

    final current = settings[rootKey];
    if (current is! Map) return;
    final rootMap = Map<String, dynamic>.from(current);
    Map<String, dynamic> cursor = rootMap;
    for (int i = 1; i < path.length - 1; i++) {
      final key = path[i];
      final next = cursor[key];
      if (next is! Map) return;
      final childMap = Map<String, dynamic>.from(next);
      cursor[key] = childMap;
      cursor = childMap;
    }
    cursor.remove(path.last);
    settings[rootKey] = rootMap;
  }

  /// Returns keys currently set that are eligible for sync export/import.
  List<String> get syncAllowedSettingKeys {
    return exportSyncSettings().keys.toList();
  }

  /// Removes an eligible setting by key, strictly observing safety filtering.
  void removeSyncSetting(String key) {
    if (!isSettingSyncAllowed(key) || key == appdataObsoleteSyncSetting) {
      return;
    }
    settings.remove(key);
  }

  /// Runs before any settings or database replacement from a snapshot.
  void validateSnapshotSettings(Map<String, dynamic> incoming) {
    for (final key in const [
      'blockedWords',
      'blockedWordRules',
      'blockedCommentWords',
      'blockedCommentWordRules',
      'searchHistoryDisplayMode',
      'aggregateSearchMode',
      'aggregateSources',
      ...Settings._readerEnhancement,
      'comicSpecificSettings',
      'deviceSpecificSettings',
    ]) {
      if (incoming.containsKey(key) &&
          (Settings._scopes.contains(key) || isSettingSyncAllowed(key))) {
        validateSyncSetting(key, incoming[key]);
      }
    }
  }

  /// Sync data from another device and persist the accepted settings.
  Future<void> syncData(Map<String, dynamic> data) async {
    final keywords = <String>[
      ...List<String>.from(data['searchHistory'] ?? const <String>[]),
      ...List<String>.from(data['overflowSearchHistory'] ?? const <String>[]),
    ];
    final orderState = decodeSearchHistoryOrder(data, keywords);
    final entries = decodeSearchHistoryEntries(data['searchHistoryEntries']);
    if (data['settings'] is Map) {
      var settings = data['settings'] as Map<String, dynamic>;
      validateSnapshotSettings(settings);
      for (final (wordsKey, rulesKey) in const [
        ('blockedWords', 'blockedWordRules'),
        ('blockedCommentWords', 'blockedCommentWordRules'),
      ]) {
        if (settings.containsKey(wordsKey) &&
            isSettingSyncAllowed(wordsKey) &&
            !settings.containsKey(rulesKey) &&
            isSettingSyncAllowed(rulesKey)) {
          this.settings.remove(rulesKey);
        }
      }

      final disabled = getDisabledSyncFields();

      // A legacy snapshot has no role marker. Do not inherit this device's
      // binding when replacing its favorites database.
      if (!settings.containsKey('readingFolder') &&
          !disabled.contains('readingFolder')) {
        this.settings._data.remove('readingFolder');
      }
      for (var key in settings.keys) {
        // 同步通道和调度由本地导入在账号合并后单独恢复。
        if (key == 'syncRemoteLocation' ||
            key == 'webdavSyncMode' ||
            key == 'webdavSyncIntervalMinutes' ||
            disabled.contains(key)) {
          continue;
        }
        if ((key == 'blockedWordRules' &&
                !settings.containsKey('blockedWords')) ||
            (key == 'blockedCommentWordRules' &&
                !settings.containsKey('blockedCommentWords'))) {
          continue;
        }
        if (key == 'backupRemoteLocation') {
          final location = parseAppDataRemoteLocation(settings[key]);
          if (settings[key] != null && location == null) continue;
          this.settings['backupWebdav'] = const [];
          this.settings[key] = location?.toJson();
        } else {
          this.settings[key] = settings[key];
        }
      }
    }
    _nextSearchHistoryOrder = orderState.nextOrder;
    setFullSearchHistory(keywords, orders: orderState.orders);
    searchHistoryEntries
      ..clear()
      ..addAll(entries);
    await saveData(false);
  }

  var implicitData = <String, dynamic>{};

  Future<void> _enqueueWrite(Future<void> Function() write) {
    var next = _writeQueue.then((_) => write(), onError: (_) => write());
    _writeQueue = next.catchError((Object error, StackTrace stackTrace) {
      Log.error("Appdata", error, stackTrace);
    });
    return next;
  }

  Future<void> _writeAppDataCommit(
    String data,
    String syncData,
    VoidCallback ensureCurrent,
  ) async {
    final primary = File(FilePath.join(App.dataPath, 'appdata.json'));
    final projection = _AtomicAppDataWrite(
      File(FilePath.join(App.dataPath, 'syncdata.json')),
    );
    try {
      await projection.stage(syncData);
      projection.replaceSync(ensureCurrent);
      try {
        await _writeTextAtomically(primary, data, beforeReplace: ensureCurrent);
      } catch (_) {
        // Keep the previous projection staged until the primary commits.
        try {
          await projection.restorePrevious();
        } catch (error, stack) {
          Log.error('Appdata', 'Failed to restore syncdata: $error', stack);
        }
        rethrow;
      }
      await projection.publishBackup();
    } finally {
      await projection.cleanup();
    }
  }

  Future<void> writeImplicitData() => _enqueueWrite(() async {
    var file = File(FilePath.join(App.dataPath, 'implicitData.json'));
    await _writeTextAtomically(file, jsonEncode(implicitData));
  });

  /// Returns the durable local identity shared by synchronization and reading.
  Future<String> getOrCreateSyncDeviceId() async {
    var id = implicitData['syncDeviceId'] as String?;
    if (id == null || id.isEmpty) {
      id = 'device_${const Uuid().v4()}';
      implicitData['syncDeviceId'] = id;
    }
    // Flush an existing in-memory identity too, including after a failed write.
    await writeImplicitData();
    return id;
  }

  @override
  Future<void> doInit() async {
    var dataPath = App.dataPath;
    await _loadImplicitData(dataPath);
    await _loadAppData(dataPath);
    if ((settings["deviceId"] as String).isEmpty) {
      settings._data["deviceId"] = const Uuid().v4();
      await saveData(false);
    }
  }

  @visibleForTesting
  Future<void> loadDataForTesting(String dataPath) => _loadAppData(dataPath);

  Future<void> _loadAppData(String dataPath) async {
    final primary = File(FilePath.join(dataPath, 'appdata.json'));
    final candidates = [
      primary,
      File('${primary.path}.bak'),
      File(FilePath.join(dataPath, 'syncdata.json')),
    ];
    File? loadedFrom;
    var primaryInvalid = false;
    var hasExistingData = false;

    for (final candidate in candidates) {
      if (!await candidate.exists()) {
        continue;
      }
      hasExistingData = true;
      try {
        final decoded = _decodeAppData(await candidate.readAsString());
        // Persisted absence is a setting tombstone. Defaults are read-only
        // fallbacks, not fresh stored values reintroduced at every startup.
        settings.replaceAll(decoded.settings);
        _nextSearchHistoryOrder = decoded.nextSearchHistoryOrder;
        setFullSearchHistory([
          ...decoded.searchHistory,
          ...decoded.overflowSearchHistory,
        ], orders: decoded.searchHistoryOrders);
        searchHistoryEntries
          ..clear()
          ..addAll(decoded.searchHistoryEntries);
        loadedFrom = candidate;
        break;
      } catch (error, stackTrace) {
        Log.error(
          "Appdata",
          "Failed to load ${candidate.path}",
          '$error\n$stackTrace',
        );
        if (candidate.path == primary.path) {
          primaryInvalid = true;
        }
      }
    }

    if (loadedFrom == null) {
      if (hasExistingData) {
        // 保留全部失败副本，阻止后续初始化用默认设置覆盖原配置。
        throw FileSystemException(
          '现有应用配置及备份均无法加载，已停止启动以避免覆盖数据。请保留原文件并查看日志。',
          dataPath,
        );
      }
      _lastSyncDataSnapshot = _captureSyncDataSnapshot();
      return;
    }
    _lastSyncDataSnapshot = _captureSyncDataSnapshot();
    if (loadedFrom.path == primary.path) {
      return;
    }

    if (primaryInvalid) {
      await _preserveCorruptFile(primary);
    }
    await _writeTextAtomically(
      primary,
      await loadedFrom.readAsString(),
      createBackup: false,
    );
    Log.info("Appdata", "Recovered appdata from ${loadedFrom.path}");
  }

  ({
    Map<String, dynamic> settings,
    List<String> searchHistory,
    List<String> overflowSearchHistory,
    Map<String, num> searchHistoryOrders,
    int nextSearchHistoryOrder,
    List<SearchHistoryEntry> searchHistoryEntries,
  })
  _decodeAppData(String content) {
    final decoded = jsonDecode(content);
    if (decoded is! Map) {
      throw const FormatException('Appdata root must be an object');
    }
    final rawSettings = decoded['settings'];
    if (rawSettings is! Map) {
      throw const FormatException('Appdata settings must be an object');
    }
    final normalizedSettings = <String, dynamic>{};
    for (final entry in rawSettings.entries) {
      if (entry.key is String &&
          entry.key != appdataObsoleteSyncSetting &&
          entry.key != appdataObsoleteComicLibrarySyncSetting &&
          entry.key != 'webdavSyncMode' &&
          entry.key != 'webdavSyncIntervalMinutes' &&
          entry.key != appdataObsoleteArchiveSyncSetting) {
        final value = entry.key == 'initialPage'
            ? normalizeStartupPage(entry.value)
            : Settings._normalizeDisplayPreference(
                entry.key as String,
                entry.value,
              );
        final key = entry.key as String;
        final local = Settings.syncValue(key, value);
        Settings.validateValue(key, local);
        normalizedSettings[key] = local;
      }
    }

    final rawSearchHistory = decoded['searchHistory'];
    if (rawSearchHistory != null && rawSearchHistory is! List) {
      throw const FormatException('Appdata searchHistory must be a list');
    }
    final rawOverflow = decoded['overflowSearchHistory'];
    if (rawOverflow != null && rawOverflow is! List) {
      throw const FormatException(
        'Appdata overflowSearchHistory must be a list',
      );
    }
    final searchHistory = rawSearchHistory == null
        ? <String>[]
        : rawSearchHistory.whereType<String>().toList();
    final overflow = rawOverflow == null
        ? <String>[]
        : rawOverflow.whereType<String>().toList();
    final orderState = decodeSearchHistoryOrder(decoded, [
      ...searchHistory,
      ...overflow,
    ]);
    return (
      settings: normalizedSettings,
      searchHistory: searchHistory,
      overflowSearchHistory: overflow,
      searchHistoryOrders: orderState.orders,
      nextSearchHistoryOrder: orderState.nextOrder,
      searchHistoryEntries: decodeSearchHistoryEntries(
        decoded['searchHistoryEntries'],
      ),
    );
  }

  Future<void> _loadImplicitData(String dataPath) async {
    final primary = File(FilePath.join(dataPath, 'implicitData.json'));
    final candidates = [primary, File('${primary.path}.bak')];
    for (final candidate in candidates) {
      if (!await candidate.exists()) {
        continue;
      }
      try {
        final decoded = jsonDecode(await candidate.readAsString());
        if (decoded is! Map) {
          throw const FormatException('Implicit data root must be an object');
        }
        implicitData = Map<String, dynamic>.from(decoded);
        if (candidate.path != primary.path) {
          await _preserveCorruptFile(primary);
          await _writeTextAtomically(
            primary,
            await candidate.readAsString(),
            createBackup: false,
          );
          Log.info("Appdata", "Recovered implicit data from ${candidate.path}");
        }
        return;
      } catch (error, stackTrace) {
        Log.error(
          "Appdata",
          "Failed to load ${candidate.path}",
          '$error\n$stackTrace',
        );
      }
    }
    if (await primary.exists()) {
      await _preserveCorruptFile(primary);
    }
  }

  Future<void> _writeTextAtomically(
    File target,
    String content, {
    bool createBackup = true,
    VoidCallback? beforeReplace,
  }) async {
    final write = _AtomicAppDataWrite(target);
    try {
      await write.stage(content, createBackup: createBackup);
      if (beforeReplace == null) {
        await write.replace();
      } else {
        write.replaceSync(beforeReplace);
      }
      await write.publishBackup();
    } finally {
      await write.cleanup();
    }
  }

  Future<void> _preserveCorruptFile(File file) async {
    if (!await file.exists()) {
      return;
    }
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final destination = '${file.path}.corrupt-$timestamp';
    try {
      await file.rename(destination);
      Log.warning("Appdata", "Preserved invalid data as $destination");
    } catch (error, stackTrace) {
      Log.error("Appdata", "Failed to preserve ${file.path}", stackTrace);
    }
  }
}

class _AtomicAppDataWrite {
  _AtomicAppDataWrite(this.target)
    : _temporary = File('${target.path}.tmp'),
      _stagedBackup = File('${target.path}.bak.tmp');

  final File target;
  final File _temporary;
  final File _stagedBackup;
  bool _hasBackup = false;

  Future<void> stage(String content, {bool createBackup = true}) async {
    await target.parent.create(recursive: true);
    await _temporary.writeAsString(content, flush: true);
    if (createBackup && await target.exists()) {
      await target.copy(_stagedBackup.path);
      _hasBackup = true;
    }
  }

  Future<File> replace() => _temporary.rename(target.path);

  void replaceSync(VoidCallback ensureCurrent) {
    ensureCurrent();
    _temporary.renameSync(target.path);
  }

  Future<void> restorePrevious() async {
    if (_hasBackup) {
      await _stagedBackup.rename(target.path);
    } else {
      await target.delete();
    }
  }

  Future<void> publishBackup() async {
    if (!_hasBackup) return;
    try {
      await _stagedBackup.rename('${target.path}.bak');
    } catch (error, stack) {
      // Replacement already succeeded. The original backup remains usable.
      Log.error(
        'Appdata',
        'Failed to publish backup for ${target.path}: $error',
        stack,
      );
    }
  }

  Future<void> cleanup() async {
    await _temporary.deleteIgnoreError();
    await _stagedBackup.deleteIgnoreError();
  }
}

final appdata = Appdata._create();

class Settings with ChangeNotifier {
  Settings._create();

  final _data = _createDefaults();
  final _readDefaults = <String, dynamic>{};

  static final _defaults = _createDefaults();

  static Map<String, dynamic> _createDefaults() => <String, dynamic>{
    'comicDisplayMode': 'detailed', // detailed, brief
    'comicTileScale': 1.00, // 0.75-1.25
    'favoritesDisplayMode': 'list', // list, gallery
    'favoritesGalleryColumns': 0, // 0 means automatic, 2-6 are fixed
    'historyDisplayMode': 'list',
    'historyGalleryColumns': 0, // 自动或固定 2～6 列
    'color': 'system', // red, pink, purple, green, orange, blue
    'interfaceStyle': 'classic',
    'modernHomeResume': false,
    'navigationVisibility': <String, bool>{},
    'settingsNavigationPosition': 'normal',
    'showHistoryNavigationEntry': false,
    'theme_mode': 'system', // light, dark, system
    'newFavoriteAddTo': 'start', // start, end
    'moveFavoriteAfterRead': 'none', // none, end, start
    'proxy': 'system', // direct, system, proxy string
    'explore_pages': [],
    'categories': [],
    'favorites': [],
    'searchSources': null,
    'aggregateSearchMode': 'all',
    'aggregateSources': null,
    'disabledLibrarySearchSources': <String>[],
    'searchShortcuts': [],
    'showFavoriteStatusOnTile': true,
    'showHistoryStatusOnTile': false,
    'showDetailedReadingProgress': false,
    'showUpdateStatusOnTile': true,
    'blockedWords': [],
    'blockedCommentWords': [],
    'blockedWordRules': <String, dynamic>{},
    'blockedCommentWordRules': <String, dynamic>{},
    'searchHistoryDisplayMode': 'detailed',
    'defaultSearchTarget': null,
    'autoPageTurningInterval': 5, // in seconds
    'autoReadingSkipUnavailableImages': false,
    'autoReadingImageWaitSeconds': 10,
    'autoReadingKeepScreenOn': true,
    'showImagePixelDimensions': false,
    'srEnabled': false,
    'srOnDemand': true,
    'srPreset': 'mangaLine',
    'srQuality': 'balanced',
    'srSharpness': 30,
    'srModelFamily': 'auto',
    'srWaifu2xFamily': 'auto',
    'srEngine': SrEngines.defaultEngine,
    'srWaifu2xExecutable': '',
    'srWaifu2xModels': '',
    'srRealcuganExecutable': '',
    'srRealcuganModels': '',
    // App reads appdata during construction, so defaults must not read App.
    'srCacheMiB': Platform.isWindows || Platform.isMacOS || Platform.isLinux
        ? 512
        : 256,
    'showChapterDividers': true,
    'readerMode': 'waterfallTopToBottom', // values of [ReaderMode]
    'autoReaderMode': false,
    'pagedReaderMode': 'galleryRightToLeft',
    'longStripReaderMode': 'continuousTopToBottom',
    'comicLayoutDetections': <String, dynamic>{},
    'readerScreenPicNumberForLandscape': 1, // 1 - 5
    'readerScreenPicNumberForPortrait': 1, // 1 - 5
    'enableTapToTurnPages': true,
    'reverseTapToTurnPages': false,
    'oneHandedMode': false,
    'directOpenComic': false,
    'enablePageAnimation': true,
    'readerBrightnessEnabled': false,
    'readerBrightness': 50.0, // 20 - 100，兼容旧整数和当前小数亮度。
    'eInkRefreshEnabled': false,
    'eInkRefreshDuration': 100, // milliseconds
    'eInkRefreshInterval': 1, // page changes
    'eInkRefreshStyle': 'black', // black, white, whiteThenBlack
    'language': 'system', // system, zh-CN, zh-TW, en-US
    'cacheSize': 2048, // in MB
    'historyRetentionDays': 0, // 0 means disabled
    'downloadThreads': 5,
    'skipUnavailableDownloadImages': false,
    'checkUpdateOnStart': true,
    'appUpdateChannel': null,
    'appDownloadChannel': 'github',
    'limitImageWidth': true,
    'readerSideMargin': 0, // Percent on each side of the limited flow width.
    'webdav': [], // empty means not configured
    'webdavProxyEnabled': true,
    'backupWebdav': [], // empty means not configured
    'backupWebdavPath': '/venera_backup/',
    'webdavComicLibrary': [], // empty means not configured
    'webdavComicLibraryPath': '/venera_comics/',
    'webdavComicLibraryAutoSync': true,
    'webdavComicLibrarySyncIntervalMinutes': 360,
    "disableSyncFields": "", // "field1, field2, ..."
    'dataVersion': 0,
    'quickFavorite': null,
    'enableTurnPageByVolumeKey': true,
    'interfaceVolumeKeys': false,
    'volumeUpLongPressBack': false,
    'enableClockAndBatteryInfoInReader': true,
    'quickCollectImage': 'No', // No, DoubleTap, Swipe
    'authorizationRequired': false,
    'onClickFavorite': 'viewDetail', // viewDetail, read
    'enableDnsOverrides': false,
    'dnsOverrides': {},
    'enableCustomImageProcessing': false,
    'customImageProcessing': defaultCustomImageProcessing,
    'sni': true,
    'autoAddLanguageFilter': 'none', // none, chinese, english, japanese
    'comicSourceListUrl': "",
    'preloadImageCount': 4,
    'initialPage': StartupPage.home.id,
    'comicListDisplayMode': 'paging', // paging, continuous
    'showPageNumberInReader': true,
    'showSingleImageOnFirstPage': false,
    'enableDoubleTapToZoom': true,
    'reverseChapterOrder': false,
    'sortChaptersByNumber': false,
    'showSystemStatusBar': false,
    'comicSpecificSettings': <String, Map<String, dynamic>>{},
    'deviceSpecificSettings': <String, Map<String, dynamic>>{},
    'deviceId': '',
    'ignoreBadCertificate': false,
    'readerScrollSpeed': 1.0, // 0.5 - 3.0
    'localFavoritesFirst': true,
    'autoCloseFavoritePanel': false,
    'showChapterComments': true, // show chapter comments in reader
    'showChapterCommentsAtEnd':
        false, // show chapter comments at end of chapter
    'splitDualPage': false,
    'splitDualPageInvert': false,
    'bangumiAccessToken': '',
    'bangumiServer': 'https://api.bgm.tv',
    'bangumiCustomServers': <Map<String, String>>[],
    'bangumiUsername': '',
    'bangumiAutoSyncEnabled': true,
    'bangumiAutoMetadataScrapeEnabled': false,
    'bangumiBindings': <String, Map<String, dynamic>>{},
  };

  static dynamic _normalizeDisplayPreference(String key, dynamic value) =>
      switch (key) {
        'interfaceStyle' => value == 'modern' ? 'modern' : 'classic',
        'showChapterDividers' when value is! bool => true,
        _ => value,
      };

  static const _scopes = {'deviceSpecificSettings', 'comicSpecificSettings'};
  static const _readerEnhancement = {
    'srEnabled',
    'srOnDemand',
    'srPreset',
    'srQuality',
    'srSharpness',
  };
  static const _localEnhancement = {
    'srModelFamily',
    'srWaifu2xFamily',
    'srEngine',
  };
  static final _enhancementKey = RegExp(r'^sr[A-Z]');

  static void _validateReaderField(String key, dynamic value) {
    if (key == 'enabled' && value is! bool) {
      throw const FormatException('Invalid reader scope switch');
    }
    if (_readerEnhancement.contains(key)) {
      validateValue(key, value);
    } else if (appdataDefaultDisabledSyncFields.contains(key) ||
        _enhancementKey.hasMatch(key)) {
      throw FormatException('Not a reader override: $key');
    }
  }

  // Preserve unrelated legacy fields and never mutate a live override map
  // when projecting a sync snapshot.
  static dynamic syncValue(String key, dynamic value, {bool strict = false}) {
    if (!_scopes.contains(key)) return value;
    if (value is! Map) {
      if (strict) throw FormatException('Invalid reader settings: $key');
      return <String, dynamic>{};
    }
    final result = <String, dynamic>{};
    for (final row in value.entries) {
      final fields = row.value;
      if (row.key is! String ||
          fields is! Map ||
          (fields.containsKey('enabled') && fields['enabled'] is! bool) ||
          fields.keys.any((field) => field is! String)) {
        if (strict) {
          throw FormatException('Invalid reader settings row in $key');
        }
        continue;
      }
      final clean = <String, dynamic>{};
      for (final entry in fields.entries) {
        final field = entry.key as String;
        if (appdataDefaultDisabledSyncFields.contains(field) ||
            (_enhancementKey.hasMatch(field) &&
                !_readerEnhancement.contains(field))) {
          continue;
        }
        if (_readerEnhancement.contains(field)) {
          try {
            validateValue(field, entry.value);
          } on FormatException {
            if (strict) rethrow;
            continue;
          }
        }
        clean[field] = entry.value;
      }
      result[row.key as String] = clean;
    }
    return result;
  }

  static void validateValue(String key, Object? value) {
    if (_scopes.contains(key)) syncValue(key, value, strict: true);
    if (!_defaults.containsKey(key)) {
      jsonEncode(value);
      return;
    }
    final defaultValue = _defaults[key];
    final bool valid;
    if (defaultValue == null) {
      valid = switch (key) {
        'appUpdateChannel' =>
          value == null || value == 'stable' || value == 'beta',
        'searchSources' => value == null || value is List,
        'aggregateSources' =>
          value == null ||
              (value is List && value.every((key) => key is String)),
        'defaultSearchTarget' ||
        'quickFavorite' => value == null || value is String,
        _ => value == null,
      };
    } else {
      valid = switch (defaultValue) {
        bool() => value is bool,
        int() => value is int,
        num() => value is num,
        String() => value is String,
        List() => value is List,
        Map() => value is Map,
        _ => false,
      };
    }
    if (!valid) {
      throw FormatException('Invalid value type for setting "$key"');
    }
    if ((key == 'blockedWords' || key == 'blockedCommentWords') &&
        (value is! List || value.any((word) => word is! String))) {
      throw FormatException('Invalid keyword list for setting "$key"');
    }
    if (key == 'blockedWordRules' || key == 'blockedCommentWordRules') {
      validateKeywordRuleOptions(
        value,
        comments: key == 'blockedCommentWordRules',
      );
    }
    if ((key == 'srEngine' && !SrEngines.names.containsKey(value)) ||
        (key == 'srWaifu2xFamily' &&
            value != 'auto' &&
            !SrEngines.waifuFamilies.contains(value)) ||
        (key == 'srModelFamily' &&
            !const {
              'auto',
              'models-se',
              'models-pro',
              'models-nose',
            }.contains(value)) ||
        (key == 'srQuality' &&
            !const {
              'original',
              'balanced',
              'clear',
              'restore',
              'custom',
            }.contains(value)) ||
        (key == 'srSharpness' && (value is! int || value < 0 || value > 100)) ||
        (key == 'srPreset' &&
            !const {
              'mangaLine',
              'colorWebtoon',
              'legacyScan',
            }.contains(value)) ||
        (key == 'srCacheMiB' &&
            (value is! int || value < 1 || value > 16384))) {
      throw FormatException('Invalid enhancement setting "$key"');
    }
    if (key == 'searchHistoryDisplayMode' &&
        value != 'keywords' &&
        value != 'detailed') {
      throw const FormatException('Invalid search history display mode');
    }
    if (key == 'aggregateSearchMode' && value != 'all' && value != 'subset') {
      throw const FormatException('Invalid aggregate search mode');
    }
    if (key == 'appDownloadChannel' && value != 'github' && value != 'gitee') {
      throw const FormatException('Invalid app download channel');
    }
    jsonEncode(value);
  }

  dynamic operator [](String key) {
    if (_data.containsKey(key)) return _data[key];
    final value = _defaults[key];
    if (value is! Map && value is! List) return value;
    return _readDefaults.putIfAbsent(key, () => _copySettingsValue(value));
  }

  // Existing callers mutate lists returned by [] and then saveData. Promote
  // only an actual mutation, never a default merely read after a tombstone.
  void _materializeChangedDefaults() {
    for (final entry in _readDefaults.entries) {
      if (!_data.containsKey(entry.key) &&
          !syncValuesEqual(entry.value, _defaults[entry.key])) {
        _data[entry.key] = entry.value;
      }
    }
  }

  void setKeywordSettings(
    String wordsKey,
    List<String> words,
    String rulesKey,
    Map<String, dynamic> rules,
  ) {
    validateValue(wordsKey, words);
    validateValue(rulesKey, rules);
    _data[wordsKey] = words;
    _data[rulesKey] = rules;
    _readDefaults.remove(wordsKey);
    _readDefaults.remove(rulesKey);
    notifyListeners();
  }

  void operator []=(String key, dynamic value) {
    if (_readerEnhancement.contains(key) || _localEnhancement.contains(key)) {
      validateValue(key, value);
    }
    if (_scopes.contains(key)) value = syncValue(key, value);
    _data[key] = key == 'initialPage'
        ? normalizeStartupPage(value)
        : _normalizeDisplayPreference(key, value);
    _readDefaults.remove(key);
    if (key != "dataVersion") {
      notifyListeners();
    }
  }

  bool containsKey(String key) => _data.containsKey(key);

  dynamic remove(String key) {
    _readDefaults.remove(key);
    if (!_data.containsKey(key)) return null;
    final value = _data.remove(key);
    notifyListeners();
    return value;
  }

  void replaceAll(Map<String, dynamic> values) {
    final normalized = <String, dynamic>{
      for (final entry in values.entries)
        entry.key: syncValue(entry.key, entry.value),
    };
    for (final key in const {..._readerEnhancement, ..._localEnhancement}) {
      if (normalized.containsKey(key)) validateValue(key, normalized[key]);
    }
    _readDefaults.clear();
    _data
      ..clear()
      ..addAll(normalized);
    if (_data.containsKey('initialPage')) {
      _data['initialPage'] = normalizeStartupPage(_data['initialPage']);
    }
    for (final key in const ['showChapterDividers', 'interfaceStyle']) {
      if (_data.containsKey(key)) {
        _data[key] = _normalizeDisplayPreference(key, _data[key]);
      }
    }
    notifyListeners();
  }

  void setEnabledComicSpecificSettings(
    String comicId,
    String sourceKey,
    bool enabled,
  ) {
    final values = this['comicSpecificSettings']["$comicId@$sourceKey"];
    if (values is Map &&
        values.containsKey('readerMode') &&
        !values.containsKey('readerModeOverride')) {
      setComicReaderModeOverride(
        comicId,
        sourceKey,
        comicReaderModeOverride(comicId, sourceKey),
      );
    }
    setReaderSetting(comicId, sourceKey, "enabled", enabled);
  }

  bool isComicSpecificSettingsEnabled(String? comicId, String? sourceKey) {
    if (comicId == null || sourceKey == null) {
      return false;
    }
    final row = this['comicSpecificSettings']["$comicId@$sourceKey"];
    return row is Map && row['enabled'] == true;
  }

  dynamic getReaderSetting(String comicId, String sourceKey, String key) {
    if (key == 'readerMode') return resolveReaderMode(comicId, sourceKey);
    if (isComicSpecificSettingsEnabled(comicId, sourceKey)) {
      var comicValue =
          this['comicSpecificSettings']["$comicId@$sourceKey"]?[key];
      if (comicValue != null &&
          (key != 'showChapterDividers' || comicValue is bool)) {
        return comicValue;
      }
    }
    return getDeviceReaderSetting(key);
  }

  String? comicReaderModeOverride(String comicId, String sourceKey) {
    final values = this['comicSpecificSettings']["$comicId@$sourceKey"];
    if (values is! Map) return null;
    if (values.containsKey('readerModeOverride')) {
      final mode = values['readerModeOverride'];
      return mode is String && mode != 'default' ? mode : null;
    }
    if (isComicSpecificSettingsEnabled(comicId, sourceKey)) {
      final mode = values['readerMode'];
      return mode is String ? mode : null;
    }
    return null;
  }

  void setComicReaderModeOverride(
    String comicId,
    String sourceKey,
    String? mode,
  ) {
    setReaderSetting(
      comicId,
      sourceKey,
      'readerModeOverride',
      mode ?? 'default',
    );
  }

  ComicLayout comicLayout(String comicId, String sourceKey) {
    final record = this['comicLayoutDetections']["$comicId@$sourceKey"];
    if (record is! Map || record['version'] != ComicLayoutDetection.version) {
      return ComicLayout.unknown;
    }
    return ComicLayout.fromKey(record['layout']);
  }

  void setComicLayout(
    String comicId,
    String sourceKey,
    ComicLayoutDetection detection,
  ) {
    final records =
        _data.putIfAbsent(
              'comicLayoutDetections',
              () => this['comicLayoutDetections'],
            )
            as Map;
    records["$comicId@$sourceKey"] = {
      'layout': detection.layout.name,
      'samples': detection.sampleCount,
      'version': ComicLayoutDetection.version,
    };
    notifyListeners();
  }

  String resolveReaderMode(String comicId, String sourceKey) {
    final override = comicReaderModeOverride(comicId, sourceKey);
    if (override != null) return override;
    if (getDeviceReaderSetting('autoReaderMode') == true) {
      final key = switch (comicLayout(comicId, sourceKey)) {
        ComicLayout.paged => 'pagedReaderMode',
        ComicLayout.longStrip => 'longStripReaderMode',
        ComicLayout.unknown => 'readerMode',
      };
      return getDeviceReaderSetting(key) as String;
    }
    return getDeviceReaderSetting('readerMode') as String;
  }

  void setActiveReaderSetting(
    String? comicId,
    String? sourceKey,
    String key,
    dynamic value,
  ) {
    _validateReaderField(key, value);
    if (isComicSpecificSettingsEnabled(comicId, sourceKey)) {
      setReaderSetting(comicId!, sourceKey!, key, value);
    } else if (isDeviceSpecificSettingsEnabled()) {
      setDeviceReaderSetting(key, value);
    } else {
      this[key] = value;
    }
  }

  void setReaderSetting(
    String comicId,
    String sourceKey,
    String key,
    dynamic value,
  ) {
    _validateReaderField(key, value);
    final records =
        _data.putIfAbsent(
              'comicSpecificSettings',
              () => this['comicSpecificSettings'],
            )
            as Map<String, dynamic>;
    final scope = "$comicId@$sourceKey";
    if (records[scope] is! Map) records[scope] = <String, dynamic>{};
    records[scope][key] = value;
    notifyListeners();
  }

  void resetComicReaderSettings(String key) {
    (this['comicSpecificSettings'] as Map).remove(key);
    notifyListeners();
  }

  void setEnabledDeviceSpecificSettings(bool enabled) {
    setDeviceReaderSetting("enabled", enabled);
  }

  bool isDeviceSpecificSettingsEnabled() {
    var deviceId = this['deviceId'] as String;
    if (deviceId.isEmpty) {
      return false;
    }
    final row = this['deviceSpecificSettings'][deviceId];
    return row is Map && row['enabled'] == true;
  }

  dynamic getDeviceReaderSetting(String key) {
    if (!isDeviceSpecificSettingsEnabled()) {
      return this[key];
    }
    var deviceId = this['deviceId'] as String;
    final value = this['deviceSpecificSettings'][deviceId]?[key];
    return key == 'showChapterDividers' && value is! bool
        ? this[key]
        : value ?? this[key];
  }

  void setDeviceReaderSetting(String key, dynamic value) {
    _validateReaderField(key, value);
    var deviceId = _getOrCreateDeviceId();
    final records =
        _data.putIfAbsent(
              'deviceSpecificSettings',
              () => this['deviceSpecificSettings'],
            )
            as Map<String, dynamic>;
    if (records[deviceId] is! Map) records[deviceId] = <String, dynamic>{};
    records[deviceId][key] = value;
    notifyListeners();
  }

  void resetDeviceReaderSettings() {
    var deviceId = this['deviceId'] as String;
    if (deviceId.isEmpty) {
      return;
    }
    (this['deviceSpecificSettings'] as Map).remove(deviceId);
    notifyListeners();
  }

  String _getOrCreateDeviceId() {
    var deviceId = this['deviceId'] as String;
    if (deviceId.isNotEmpty) {
      return deviceId;
    }
    var id = const Uuid().v4();
    _data['deviceId'] = id;
    return id;
  }

  @override
  String toString() {
    return _data.toString();
  }
}

const defaultCustomImageProcessing = '''
/**
 * Process an image
 * @param image {ArrayBuffer} - The image to process
 * @param cid {string} - The comic ID
 * @param eid {string} - The episode ID
 * @param page {number} - The page number
 * @param sourceKey {string} - The source key
 * @returns {Promise<ArrayBuffer> | {image: Promise<ArrayBuffer>, onCancel: () => void}} - The processed image
 */
async function processImage(image, cid, eid, page, sourceKey) {
    let futureImage = new Promise((resolve, reject) => {
        resolve(image);
    });
    return futureImage;
}
''';
