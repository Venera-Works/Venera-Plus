import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io'
    show
        FileSystemException,
        HandshakeException,
        HttpDate,
        HttpException,
        SocketException,
        TlsException;
import 'dart:math' as math;
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';

import 'package:flutter/foundation.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/remote_library/remote_library_repository.dart';
import 'package:venera_plus/features/search/library_search_query.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/foundation/file_system.dart'
    show validateFileNameComponent;
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/throttled_task_runner.dart';
import 'package:venera_plus/network/webdav.dart';
import 'package:venera_plus/network/app_dio.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'remote_archive_comic.dart';
import 'remote_comic_work.dart';
import 'package:webdav_client/webdav_client.dart' hide File;

export 'remote_archive_comic.dart' show RemoteArchiveComic, epubStartId;

part 'remote_library_models.dart';
part 'remote_library_scanner.dart';
part 'remote_library_metadata.dart';
part 'remote_library_source.dart';
part 'remote_archive_transfer.dart';
part 'remote_original_download.dart';
part 'remote_epub_session.dart';

const _metadataFileName = 'metadata.json';
const _metadataChapterPrefix = '__cbz_range_';
const _maxDiscoveryDepth = 8;
const _maxDiscoveryDirectories = 2000;
const _maxMetadataMergeAttempts = 3;
const _maxMetadataRetryAttempts = 4;
const defaultMetadataScraperVersion = '6';
const _metadataPendingKey = 'webdavMetadataPending';
const rootChapterId = '__root__';
const rootChapterTitle = 'Images';
const pageSize = 20;

class _RemoteLibraryEngineState {
  final snapshotCache = <String, _RemoteComicSnapshot>{};
  final snapshotInFlight = <String, Future<_RemoteComicSnapshot>>{};
  final snapshotContexts = <String, RemoteReadContext>{};
  final archiveReaders = <String, RemoteRangeReader>{};
  final reading = <String, _ArchiveReading>{};
  final closingTransfers = <Future<void>>{};
  final archiveTokens = <CancelToken>{};
  final epubSessions = Expando<_EpubSession>();
  final epubReaders = Expando<RemoteRangeReader>();
  final changedEpubs = <String>{};
  final originalReaders = Expando<RemoteRangeReader>();
  final originalBlocks = Expando<_ArchiveBlocks>();
  final missingCovers = <String, DateTime>{};
  final workVolumeLoads =
      <
        (String, RemoteComicWork, String, String),
        ({RemoteReadContext context, Future<RemoteArchiveComic> future})
      >{};
  final contentVersion = ValueNotifier<int>(0);
  final syncStatus = ValueNotifier<RemoteLibrarySyncStatus>(
    const RemoteLibrarySyncStatus(isSyncing: false, lastSuccessfulSync: 0),
  );
  _RemoteLibrarySyncRun? syncRun;
  bool organizing = false;
  int syncGeneration = 0;
  Timer? autoSyncTimer;
  Timer? contentTimer;
  int lastSuccessfulSync = 0;
  Map<String, RemoteRootFailure> failedRoots = {};
  final sortIndexes = <String, int>{};
  final statusLoads = <Future<void>>{};
  final snapshotQueries = <Future<void>>{};
  final snapshotWriteTails = <String, Future<void>>{};
  final coverUpdates = <String, Future<Res<RemoteLibraryCoverUpdateResult>>>{};
  final coversRefreshedDuringScan = <String>{};
  final directoryWriteVersions = <String, int>{};
  CancelToken scanToken = CancelToken();
  final lifetimeToken = CancelToken();
  bool disposed = false;
  Future<void>? statusReady;
}

class RemoteLibraryEngine {
  RemoteLibraryEngine({required this.library, required RemoteFileStore store})
    : _store = store,
      _legacy = false {
    final legacy = library.sourceKey == RemoteLibrarySource.sourceKey
        ? RemoteLibraryConfig.fromSettings()
        : null;
    _configured = RemoteLibraryConfig.forRemoteLibrary(
      library,
      store,
      root: library.directories.first,
      legacyAnchor: legacy?.remotePath,
      legacyCacheKey: legacy?.cacheKey,
    );
  }

  RemoteLibraryEngine._legacy()
    : library = const RemoteLibrary(
        id: 'legacy',
        sourceKey: RemoteLibrarySource.sourceKey,
        accountId: 'legacy',
        directories: ['/'],
        name: 'Remote Library',
      ),
      _store = null,
      _legacy = true;

  final RemoteLibrary library;
  final RemoteFileStore? _store;
  final bool _legacy;
  RemoteLibraryConfig? _configured;
  final _state = _RemoteLibraryEngineState();
  final _cache = RemoteLibraryRepository.instance;
  late final _scanner = _RemoteLibraryScanner(this);
  late final _metadata = _RemoteLibraryMetadataPipeline(this);
  final _directoryCacheWrites =
      <
        String,
        Map<String, ({List<RemoteLibraryEntry> entries, int fetchedAt})>
      >{};
  Future<void>? _directoryCacheFlush;
  Timer? _directoryCacheTimer;
  Timer? _autoRefreshTimer;
  Dio? _imageDio;
  Dio get _storageDio => _imageDio ??=
      RemoteLibrarySource.archiveDioFactory?.call() ??
      AppDio.forRemoteStorage();
  RemoteLibrarySort? _sort;
  RemoteReadScheduler? _cooldownScheduler;
  StreamSubscription<DateTime?>? _cooldownSubscription;

  // 同一账号的目录、元数据和 Range 请求共用一个调度器。
  static final _archiveAccounts =
      <String, ({RemoteReadScheduler scheduler, RemoteRangeCache cache})>{};

  RemoteLibraryConfig get _config =>
      _legacy ? RemoteLibraryConfig.fromSettings() : _configured!;
  RemoteLibraryOps get _activeOps =>
      _legacy ? RemoteLibrarySource._ops : const _RemoteFileStoreLibraryOps();
  String get _activeSourceKey => _config.configuredSourceKey;
  String get libraryId => _config.libraryId;
  RemoteFileStore get organizationStore => _store!;
  RemoteReadScheduler get organizationScheduler =>
      _archiveAccount(_config).scheduler;

  /// 整理时避免扫描发布中间状态，已有阅读、目录写入或后台任务结束后才允许开始。
  Future<T> organize<T>(Future<T> Function() action) async {
    _ensureActive();
    if (_state.organizing ||
        _state.syncRun != null ||
        _state.reading.isNotEmpty ||
        _state.coverUpdates.isNotEmpty ||
        _metadata._metadataWriteTails.isNotEmpty ||
        _metadata._active.isNotEmpty ||
        _metadata._operations.isNotEmpty) {
      throw StateError(
        'The library is busy. Retry after reading or refresh finishes.'.tl,
      );
    }
    _state.organizing = true;
    try {
      return await action();
    } finally {
      _state.organizing = false;
    }
  }

  ValueNotifier<int> get contentVersion => _state.contentVersion;
  ValueNotifier<RemoteLibrarySyncStatus> get syncStatus => _state.syncStatus;
  ValueNotifier<int> get metadataPendingVersion =>
      _metadata.metadataPendingVersion;
  List<RemoteLibraryMetadataPendingStatus> get metadataPendingStatuses =>
      _metadata.metadataPendingStatuses;
  Map<String, String> get failedRoots => Map.unmodifiable({
    for (final entry in _state.failedRoots.entries)
      entry.key: entry.value.message,
  });
  Set<String> get failedPaths => {
    for (final entry in _state.failedRoots.entries)
      if (entry.value.directories.isEmpty)
        entry.key
      else
        ...entry.value.directories.keys,
  };

  /// 大段预读只和实际打开的阅读器同寿命，封面、目录检查不启动正文传输。
  VoidCallback beginArchiveReading(String comicId) {
    _ensureActive();
    final reading = _state.reading.putIfAbsent(comicId, _ArchiveReading.new);
    reading.users++;
    return () {
      if (--reading.users == 0 && identical(_state.reading[comicId], reading)) {
        _state.reading.remove(comicId);
        _stopReading(reading);
      }
    };
  }

  void _stopReading(_ArchiveReading reading) {
    final done = reading.close();
    _state.closingTransfers.add(done);
    unawaited(done.whenComplete(() => _state.closingTransfers.remove(done)));
  }

  Future<RemoteOriginalDownloadPlan> loadOriginalDownloadPlan(
    String comicId, {
    List<String>? chapters,
    CancelToken? cancelToken,
  }) => _loadRemoteOriginalDownloadPlan(this, comicId, chapters, cancelToken);

  Future<Uint8List> readOriginalDownloadRange(
    RemoteOriginalDownloadPlan plan,
    RemoteOriginalDownloadFile file,
    int offset,
    int length, {
    CancelToken? cancelToken,
  }) => _readRemoteOriginalDownloadRange(
    this,
    plan,
    file,
    offset,
    length,
    cancelToken,
  );

  Future<void> validateOriginalDownloadFile(
    RemoteOriginalDownloadPlan plan,
    RemoteOriginalDownloadFile file, {
    CancelToken? cancelToken,
  }) => _validateRemoteOriginalDownloadFile(this, plan, file, cancelToken);

  Future<void> streamOriginalDownloadFile(
    RemoteOriginalDownloadPlan plan,
    RemoteOriginalDownloadFile file,
    Future<void> Function(Uint8List) write, {
    CancelToken? cancelToken,
  }) => _streamRemoteOriginalDownloadFile(this, plan, file, write, cancelToken);

  String get _sortKey => 'remote_library_sort_${library.id}';

  RemoteLibrarySort get sort => _sort ??= RemoteLibrarySort.fromString(
    switch (appdata.implicitData[_sortKey]) {
      String value => value,
      _ => null,
    },
  );

  Future<void> setSort(RemoteLibrarySort value) async {
    if (value == sort) return;
    _sort = value;
    appdata.implicitData[_sortKey] = value.value;
    await appdata.writeImplicitData();
    _notifyContent(immediate: true);
  }

  String? get statusMessage {
    final status = syncStatus.value;
    final scheduler = _cooldownScheduler;
    final until = scheduler == null
        ? status.cooldownUntil
        : scheduler.cooldownUntil;
    final cooldownMessage = until == null
        ? null
        : 'Rate limited until @time'.tlParams({
            'time': until.toLocal().toString().split('.').first,
          });
    if (!status.isSyncing && _state.failedRoots.isNotEmpty) {
      final paths = failedPaths;
      final failures = 'Failed directories: @directories'.tlParams({
        'directories': paths.length > 3
            ? '${paths.take(3).join(', ')}…'
            : paths.join(', '),
      });
      return cooldownMessage == null ? failures : '$failures\n$cooldownMessage';
    }
    if (cooldownMessage != null) return cooldownMessage;
    if (status.isSyncing) {
      return switch (status.phase) {
        RemoteLibrarySyncPhase.listingRoots =>
          'Checking library directories...'.tl,
        RemoteLibrarySyncPhase.scanningPriority =>
          'Scanning new and changed directories (@count new)...'.tlParams({
            'count': status.discoveredNew,
          }),
        _ =>
          'Syncing catalog (@processed processed, @reused directories reused)...'
              .tlParams({
                'processed': status.processed,
                'reused': status.reused,
              }),
      };
    }
    if (status.pendingMetadata > 0) {
      return 'Updating metadata (@count remaining)...'.tlParams({
        'count': status.pendingMetadata,
      });
    }
    return null;
  }

  Map<String, _RemoteComicSnapshot> get _snapshotCache => _state.snapshotCache;
  Map<String, Future<_RemoteComicSnapshot>> get _snapshotInFlight =>
      _state.snapshotInFlight;

  ({RemoteReadScheduler scheduler, RemoteRangeCache cache}) _archiveAccount(
    RemoteLibraryConfig config,
  ) {
    final account = _archiveAccounts.putIfAbsent(
      config.archiveAccountKey,
      () => (
        scheduler:
            RemoteLibrarySource.archiveSchedulerFactory?.call() ??
            _storageScheduler(config) ??
            RemoteReadScheduler(minInterval: Duration.zero),
        cache: RemoteRangeCache(),
      ),
    );
    _watchCooldown(account.scheduler);
    return account;
  }

  RemoteReadScheduler? _storageScheduler(RemoteLibraryConfig config) {
    final storageAccount = config.remoteStore?.account;
    return storageAccount == null
        ? null
        : RemoteStorageAccounts.instance.readSchedulerFor(storageAccount);
  }

  void _watchCooldown(RemoteReadScheduler scheduler) {
    if (_state.disposed || identical(_cooldownScheduler, scheduler)) return;
    unawaited(_cooldownSubscription?.cancel());
    _cooldownScheduler = scheduler;
    _cooldownSubscription = scheduler.cooldownChanges.listen(
      (_) => _updateSyncActivity(),
    );
  }

  RemoteLibraryConfig _configFor(String root) => _legacy
      ? _config
      : RemoteLibraryConfig.forRemoteLibrary(
          library,
          _store!,
          root: root,
          legacyAnchor: _config.legacyAnchor,
          legacyCacheKey: _config.legacyCacheKey,
        );

  void _ensureActive() {
    if (_state.disposed) throw StateError('Remote Library is closed');
  }

  Future<T> _withSnapshotLock<T>(String id, Future<T> Function() action) async {
    final previous = _state.snapshotWriteTails[id];
    final done = Completer<void>();
    _state.snapshotWriteTails[id] = done.future;
    try {
      if (previous != null) await previous;
      _ensureActive();
      return await action();
    } finally {
      done.complete();
      if (identical(_state.snapshotWriteTails[id], done.future)) {
        _state.snapshotWriteTails.remove(id);
      }
    }
  }

  Future<List<RemoteLibraryEntry>> _readDirectory(
    RemoteLibraryConfig config,
    String path, {
    bool refresh = false,
    bool useCache = false,
    bool useStaleCache = false,
    Map<String, List<RemoteLibraryEntry>>? previousRootEntries,
    VoidCallback? onCacheHit,
    CancelToken? cancelToken,
  }) async {
    final cachePath = normalizeRemoteDirectory(path);
    final generation = _state.syncGeneration;
    final writeVersion = _state.directoryWriteVersions[cachePath];
    final token =
        cancelToken ??
        (RemoteReadContext.current.priority == RemoteReadPriority.background
            ? _state.scanToken
            : _state.lifetimeToken);
    if (useStaleCache || useCache && !refresh) {
      final cached = await _readCachedDirectories(config, [
        cachePath,
      ], ignoreExpiry: useStaleCache);
      final entries = cached[cachePath];
      if (entries != null &&
          writeVersion == _state.directoryWriteVersions[cachePath]) {
        onCacheHit?.call();
        return entries;
      }
    }
    final entries = await _archiveAccount(config).scheduler.run(() async {
      _ensureActive();
      try {
        return await _activeOps.readDir(config, path, refresh: refresh);
      } on RemoteStorageException catch (error) {
        // 账号级故障影响整轮重试，在释放调度槽前停止尚未发出的目录请求。
        if (identical(token, _state.scanToken) &&
            _state.syncRun?.retrying == true &&
            (error.isAuthorizationFailure ||
                error.isRateLimited ||
                error.code == '403' ||
                error.code == 'network_unavailable')) {
          token.cancel(error);
        }
        rethrow;
      }
    }, cancelToken: token);
    if (!_state.disposed &&
        generation == _state.syncGeneration &&
        config.directories.contains(cachePath)) {
      final previous =
          previousRootEntries ??
          await _readCachedDirectories(config, [cachePath]);
      final oldDirectories = {
        for (final entry in previous[cachePath] ?? const <RemoteLibraryEntry>[])
          if (entry.isDirectory) entry.name: entry,
      };
      final changedPaths = [
        for (final entry in entries)
          if (entry.isDirectory &&
              !_isIgnoredEntry(entry.name) &&
              entry._hasVersion &&
              oldDirectories[entry.name]?._hasSameVersion(entry) != true)
            normalizeRemoteDirectory(
              config.childDirectoryPathFrom(cachePath, entry.name),
            ),
      ];
      if (changedPaths.isNotEmpty) {
        // 先失效旧子树，避免扫描中断后拿新根目录版本匹配到旧缓存。
        await _flushDirectoryCache();
        if (!_state.disposed && generation == _state.syncGeneration) {
          await _cache.invalidateDirectorySubtrees(
            config.cacheKey,
            changedPaths,
          );
        }
      }
    }
    if (!_state.disposed &&
        generation == _state.syncGeneration &&
        writeVersion == _state.directoryWriteVersions[cachePath]) {
      _bufferDirectoryEntries(config.cacheKey, cachePath, entries);
    }
    return entries;
  }

  Future<Map<String, List<RemoteLibraryEntry>>> _readCachedDirectories(
    RemoteLibraryConfig config,
    Iterable<String> paths, {
    bool ignoreExpiry = true,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final maxAge = config.remoteStore?.account.driver == '115 Open'
        ? const Duration(hours: 1)
        : const Duration(minutes: 10);
    final pending = _directoryCacheWrites[config.cacheKey];
    final result = <String, List<RemoteLibraryEntry>>{};
    final missing = <String>[];
    for (final path in paths) {
      final item = pending?[path];
      if (item == null) {
        missing.add(path);
      } else if (ignoreExpiry ||
          item.fetchedAt <= now &&
              item.fetchedAt > now - maxAge.inMilliseconds) {
        result[path] = item.entries;
      }
    }
    if (missing.isNotEmpty) {
      final cached = await _cache.directoryEntriesBatch(
        config.cacheKey,
        missing,
        now: ignoreExpiry ? null : now,
        maxAge: maxAge,
      );
      for (final row in cached.entries) {
        result[row.key] = [
          for (final entry in row.value)
            RemoteLibraryEntry(
              name: entry['name'] as String,
              isDirectory: entry['isDirectory'] as bool,
              size: entry['size'] as int?,
              modifiedAt: entry['modifiedAt'] as int?,
              eTag: entry['eTag'] as String?,
            ),
        ];
      }
    }
    _ensureActive();
    return result;
  }

  void _bufferDirectoryEntries(
    String configKey,
    String path,
    List<RemoteLibraryEntry> entries,
  ) {
    final pending = _directoryCacheWrites.putIfAbsent(configKey, () => {});
    pending[path] = (
      entries: List.of(entries, growable: false),
      fetchedAt: DateTime.now().millisecondsSinceEpoch,
    );
    void flush() {
      unawaited(
        _flushDirectoryCache().catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          Log.error('Remote Library directory cache', error, stackTrace);
        }),
      );
    }

    if (pending.length >= 32) {
      flush();
    } else {
      _directoryCacheTimer ??= Timer(const Duration(milliseconds: 200), flush);
    }
  }

  Future<void> _flushDirectoryCache() async {
    _directoryCacheTimer?.cancel();
    _directoryCacheTimer = null;
    while (_directoryCacheWrites.isNotEmpty) {
      await (_directoryCacheFlush ??= _writeDirectoryCache().whenComplete(() {
        _directoryCacheFlush = null;
      }));
    }
  }

  Future<void> _writeDirectoryCache() async {
    while (_directoryCacheWrites.isNotEmpty) {
      final key = _directoryCacheWrites.keys.first;
      final pending = _directoryCacheWrites[key]!;
      final writing = Map.of(pending);
      await _cache.cacheDirectoryEntriesBatch(key, [
        for (final item in writing.entries)
          (
            path: item.key,
            fetchedAt: item.value.fetchedAt,
            entries: [
              for (final entry in item.value.entries)
                {
                  'name': entry.name,
                  'isDirectory': entry.isDirectory,
                  'size': entry.size,
                  'modifiedAt': entry.modifiedAt,
                  'eTag': entry.eTag,
                },
            ],
          ),
      ]);
      for (final item in writing.entries) {
        if (pending[item.key] == item.value) pending.remove(item.key);
      }
      if (pending.isEmpty) _directoryCacheWrites.remove(key);
    }
  }

  Future<List<RemoteLibraryEntry>> _readSnapshotDirectory(
    RemoteLibraryConfig config,
    String path,
    _RemoteLibrarySyncRun? run,
  ) => _readDirectory(
    config,
    path,
    refresh: run?.refresh ?? false,
    useStaleCache: run?.canReuseDirectory(config, path) ?? false,
  );

  Future<RemoteLibraryTextFile> _readText(
    RemoteLibraryConfig config,
    String path,
  ) => _archiveAccount(config).scheduler.run(
    () {
      _ensureActive();
      return _activeOps.readText(config, path);
    },
    cancelToken:
        RemoteReadContext.current.priority == RemoteReadPriority.background
        ? _state.scanToken
        : _state.lifetimeToken,
  );

  Future<RemoteLibraryWriteResult> _writeText(
    RemoteLibraryConfig config,
    String path,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
    int? expectedGeneration,
  }) async {
    final result = await _archiveAccount(config).scheduler.run(
      () {
        _ensureActive();
        if (_state.organizing) {
          throw StateError('Library organization in progress.'.tl);
        }
        if (expectedGeneration != null &&
            expectedGeneration != _state.syncGeneration) {
          throw const _RemoteSynchronizationObsoleteException();
        }
        return _activeOps.writeText(
          config,
          path,
          content,
          createOnly: createOnly,
          ifMatch: ifMatch,
          ifUnmodifiedSince: ifUnmodifiedSince,
        );
      },
      cancelToken:
          RemoteReadContext.current.priority == RemoteReadPriority.background
          ? _state.scanToken
          : _state.lifetimeToken,
    );
    await _invalidateDirectoryForFile(config, path);
    return result;
  }

  Future<void> _uploadFile(
    RemoteLibraryConfig config,
    String localPath,
    String remotePath,
  ) => _transferFile(
    config,
    remotePath,
    (ops) => ops.uploadFile(config, localPath, remotePath),
  );

  Future<void> _deleteFile(RemoteLibraryConfig config, String remotePath) =>
      _transferFile(
        config,
        remotePath,
        (ops) => ops.deleteFile(config, remotePath),
      );

  Future<void> _transferFile(
    RemoteLibraryConfig config,
    String remotePath,
    Future<void> Function(RemoteLibraryFileTransferOps ops) transfer,
  ) async {
    final ops = _activeOps;
    if (ops is! RemoteLibraryFileTransferOps) {
      throw StateError('当前漫画库不支持文件上传和删除');
    }
    await _archiveAccount(config).scheduler.run(() {
      _ensureActive();
      if (_state.organizing) {
        throw StateError('Library organization in progress.'.tl);
      }
      return transfer(ops as RemoteLibraryFileTransferOps);
    }, cancelToken: _state.lifetimeToken);
    await _invalidateDirectoryForFile(config, remotePath);
  }

  Future<void> _invalidateDirectoryForFile(
    RemoteLibraryConfig config,
    String path,
  ) async {
    final parent = normalizeRemoteDirectory(
      path.substring(0, path.lastIndexOf('/') + 1),
    );
    // 写入前发出的目录读取可能稍后才返回，不再用它回填缓存。
    _state.directoryWriteVersions.update(
      parent,
      (version) => version + 1,
      ifAbsent: () => 1,
    );
    await _flushDirectoryCache();
    final pending = _directoryCacheWrites[config.cacheKey];
    pending?.remove(parent);
    if (pending?.isEmpty == true) _directoryCacheWrites.remove(config.cacheKey);
    await _cache.invalidateDirectoryEntries(config.cacheKey, parent);
  }

  String _configurationIdentity(RemoteLibraryConfig config) =>
      jsonEncode([config.cacheKey, config.connectionKey, config.directories]);

  bool _isSynchronizationCurrent(_RemoteLibrarySyncRun run) =>
      !_state.disposed &&
      run.generation == _state.syncGeneration &&
      run.configurationIdentity == _configurationIdentity(_config);

  bool Function() _captureMetadataContext(
    RemoteLibraryConfig config,
    int generation,
  ) {
    // 注册书库变更会关闭旧引擎，旧单库则在同一引擎上读取动态设置。
    final legacyConnection = _legacy ? config.connectionKey : null;
    return () =>
        !_state.disposed &&
        config.isValid &&
        generation == _state.syncGeneration &&
        (legacyConnection == null || legacyConnection == _config.connectionKey);
  }

  void _throwIfSynchronizationObsolete(
    _RemoteLibrarySyncRun run, {
    String? comicId,
  }) {
    if (!_isSynchronizationCurrent(run) ||
        _state.coversRefreshedDuringScan.contains(comicId)) {
      throw const _RemoteSynchronizationObsoleteException();
    }
  }

  void _notifyContent({bool immediate = false}) {
    if (_state.disposed) return;
    if (immediate) {
      _state.contentTimer?.cancel();
      _state.contentTimer = null;
      contentVersion.value++;
      return;
    }
    _state.contentTimer ??= Timer(const Duration(milliseconds: 200), () {
      _state.contentTimer = null;
      if (!_state.disposed) contentVersion.value++;
    });
  }

  void _clearMemoryCaches() {
    for (final reading in _state.reading.values) {
      _stopReading(reading);
    }
    _state.reading.clear();
    for (final token in _state.archiveTokens.toList()) {
      token.cancel('Remote Library closed');
    }
    _state.archiveTokens.clear();
    _state.archiveReaders.clear();
    _state.changedEpubs.clear();
    _state.missingCovers.clear();
    _snapshotCache.clear();
    _snapshotInFlight.clear();
    _state.snapshotContexts.clear();
    _state.workVolumeLoads.clear();
  }

  void _notifyMetadataSubject(
    RemoteLibraryConfig config,
    String comicId,
    int? subjectId,
  ) {
    final handler = RemoteLibrarySource._metadataSubjectHandler;
    if (handler == null ||
        subjectId == null ||
        subjectId <= 0 ||
        _state.disposed) {
      return;
    }
    final contextIsCurrent = _captureMetadataContext(
      config,
      _state.syncGeneration,
    );
    final memoryKey = jsonEncode([config.cacheKey, comicId]);
    bool isCurrent() {
      if (!contextIsCurrent()) return false;
      final latest = _snapshotCache[memoryKey];
      return latest == null || latest.bangumiSubjectId == subjectId;
    }

    unawaited(
      Future<void>.sync(() async {
        if (!isCurrent()) return;
        final directory = _metadataTarget(config, comicId).directory;
        if (!config.directories
            .map(normalizeRemoteDirectory)
            .any(directory.startsWith)) {
          return;
        }
        await handler(
          scopeId: config.libraryId,
          sourceKey: _activeSourceKey,
          comicId: comicId,
          subjectId: subjectId,
          isComicCurrent: isCurrent,
        );
      }).catchError((Object error, StackTrace stackTrace) {
        if (isCurrent()) {
          Log.error('Remote Library metadata binding', error, stackTrace);
        }
      }),
    );
  }

  Future<void> _loadStatus() {
    if (_state.disposed) return Future<void>.value();
    late final Future<void> task;
    task = _readStatus().whenComplete(() => _state.statusLoads.remove(task));
    _state.statusLoads.add(task);
    return task;
  }

  Future<Map<String, RemoteRootFailure>> _configuredRootFailures(
    RemoteLibraryConfig config,
  ) async {
    final failures = await _cache.rootFailureDetails(config.cacheKey);
    return {for (final root in config.directories) root: ?failures[root]};
  }

  Future<void> _readStatus() async {
    final config = _config;
    if (!config.isValid || _state.disposed) return;
    final scheduler =
        _archiveAccounts[config.archiveAccountKey]?.scheduler ??
        (RemoteLibrarySource.archiveSchedulerFactory == null
            ? _storageScheduler(config)
            : null);
    if (scheduler != null) _watchCooldown(scheduler);
    final generation = _state.syncGeneration;
    final last = await _cache.lastSuccessfulSync(config.cacheKey);
    if (_state.disposed || generation != _state.syncGeneration) return;
    final failures = await _configuredRootFailures(config);
    if (_state.disposed ||
        generation != _state.syncGeneration ||
        _state.syncRun != null) {
      return;
    }
    _state.lastSuccessfulSync = last;
    _state.failedRoots = failures;
    _updateSyncActivity(fromCache: true);
  }

  void _updateSyncActivity({bool fromCache = false}) {
    if (_state.disposed) return;
    final status = syncStatus.value;
    final pending = _metadata.pendingCompletionCount;
    final until = _cooldownScheduler?.cooldownUntil;
    if (!fromCache &&
        status.pendingMetadata == pending &&
        status.cooldownUntil == until) {
      return;
    }
    syncStatus.value = RemoteLibrarySyncStatus(
      isSyncing: status.isSyncing,
      lastSuccessfulSync: _state.lastSuccessfulSync,
      processed: status.processed,
      total: status.total,
      failed: status.failed,
      errorMessage: status.errorMessage,
      phase: status.isSyncing
          ? status.phase
          : pending == 0
          ? RemoteLibrarySyncPhase.idle
          : RemoteLibrarySyncPhase.completingMetadata,
      reused: status.reused,
      discoveredNew: status.discoveredNew,
      pendingMetadata: pending,
      cooldownUntil: until,
    );
  }

  bool matches(RemoteLibrary other, StorageAccount account) =>
      library.id == other.id &&
      library.accountId == other.accountId &&
      library.name == other.name &&
      listEquals(library.directories, other.directories) &&
      library.autoRefresh == other.autoRefresh &&
      library.refreshIntervalMinutes == other.refreshIntervalMinutes &&
      _store?.account.backend == account.backend &&
      _store?.account.driver == account.driver &&
      jsonEncode(_store?.account.authorization) ==
          jsonEncode(account.authorization);

  Future<void>? _closing;

  Future<void> cancel() => _closing ??= _cancel();

  Future<void> _cancel() async {
    _state.disposed = true;
    _state.syncGeneration++;
    _state.scanToken.cancel('Remote Library closed');
    _state.lifetimeToken.cancel('Remote Library closed');
    _state.contentTimer?.cancel();
    _directoryCacheTimer?.cancel();
    _directoryCacheTimer = null;
    _state.autoSyncTimer?.cancel();
    _autoRefreshTimer?.cancel();
    final closingCooldown = _cooldownSubscription?.cancel();
    final scanning = _state.syncRun?.complete;
    final snapshots = _snapshotInFlight.values.toList();
    final volumes = _state.workVolumeLoads.values
        .map((load) => load.future)
        .toList();
    _clearMemoryCaches();
    _imageDio?.close(force: true);
    final closingMetadata = _metadata.cancel();
    final store = _store;
    if (store != null) {
      await store.cancelAll().catchError((Object error, StackTrace stackTrace) {
        Log.warning('Remote Library cancellation', '$error\n$stackTrace');
      });
      RemoteStorageAccounts.instance.release(store);
    }
    await closingMetadata;
    await Future.wait([
      ?closingCooldown,
      ..._state.closingTransfers,
      if (scanning != null) scanning.then<void>((_) {}),
      ..._state.statusLoads,
      ..._state.snapshotQueries,
      for (final update in _state.coverUpdates.values)
        update.then<void>((_) {}),
      for (final snapshot in snapshots)
        snapshot.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      for (final volume in volumes)
        volume.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    ]);
    await Future.wait(_state.snapshotWriteTails.values.toList());
    await _flushDirectoryCache();
  }

  void initializeAutoRefresh() {
    _autoRefreshTimer?.cancel();
    if (!library.autoRefresh || _legacy) return;
    final interval = Duration(
      minutes: library.refreshIntervalMinutes.clamp(5, 24 * 60),
    );
    _autoRefreshTimer = Timer.periodic(
      interval,
      (_) => checkForAutomaticSync(),
    );
  }

  void checkForAutomaticSync() {
    unawaited(_checkForAutomaticSync());
  }

  Future<void> _checkForAutomaticSync() async {
    if (_state.disposed) return;
    await (_state.statusReady ??= _loadStatus());
    if (_state.disposed) return;
    final enabled = _legacy
        ? appdata.settings['webdavComicLibraryAutoSync'] == true
        : library.autoRefresh;
    if (!enabled || !_config.isValid) return;
    final interval = _legacy
        ? (appdata.settings['webdavComicLibrarySyncIntervalMinutes'] as num?)
                  ?.toInt() ??
              360
        : library.refreshIntervalMinutes;
    final elapsed =
        DateTime.now().millisecondsSinceEpoch - _state.lastSuccessfulSync;
    if (_state.lastSuccessfulSync == 0 ||
        elapsed >= Duration(minutes: interval).inMilliseconds) {
      if (_archiveAccount(_config).scheduler.cooldownUntil == null) {
        unawaited(synchronize(automatic: true));
      }
    }
  }

  void initializeMetadataRetry() => _metadata.initializeMetadataRetry();
  Future<void> processCachedMetadata() => _metadata.processCachedMetadata();
  Future<void> retryPendingMetadata({bool force = false}) =>
      _metadata.retryPendingMetadata(force: force);
  Future<void> writeMetadata(
    String id,
    ComicMetaData metadata, {
    String? expectedLibraryId,
    int? expectedSubjectId,
  }) => _metadata.writeMetadata(
    id,
    metadata,
    expectedLibraryId: expectedLibraryId,
    expectedSubjectId: expectedSubjectId,
  );
  Future<Res<RemoteLibraryMetadataScrapeResult>> retryMetadataScrape(
    String id,
  ) => _metadata.retryMetadataScrape(id);
  @visibleForTesting
  Future<void> waitForBackgroundTasks() => _metadata.waitForIdle();

  Future<Res<bool>> synchronize({
    bool force = false,
    bool automatic = false,
    bool deep = true,
  }) => _scanner.synchronize(force: force, automatic: automatic, deep: deep);

  /// 重试仍在配置中的失败目录，包含重启后恢复的故障记录。
  Future<Res<bool>> retryFailedRoots() async {
    if (_state.disposed) {
      return const Res.error('Remote comic library is closed');
    }
    if (_legacy || !_config.isValid) {
      return const Res.error('Invalid remote comic library configuration');
    }
    await (_state.statusReady ??= _loadStatus());
    if (_state.disposed) {
      return const Res.error('Remote comic library is closed');
    }
    final running = _state.syncRun;
    if (running != null && _isSynchronizationCurrent(running)) {
      return running.complete;
    }
    final roots = _config.directories
        .where(_state.failedRoots.containsKey)
        .toList();
    if (roots.isEmpty) return const Res(true);
    return _scanner.start(roots: roots).complete;
  }

  Future<String?> _directoryIndexError(
    RemoteLibraryConfig config, {
    required bool initializeIndex,
  }) async {
    final generation = _state.syncGeneration;
    final current = _state.syncRun;
    final shouldInitialize =
        initializeIndex && !await _cache.hasDirectoryIndex(config.cacheKey);
    _ensureActive();
    if (!shouldInitialize) return null;
    if (current != null &&
        _isSynchronizationCurrent(current) &&
        current.hasPublished) {
      return null;
    }
    final cached = await _cache.count(
      config.cacheKey,
      roots: config.remoteLibrary?.directories,
    );
    _ensureActive();
    if (cached > 0) {
      // 部分摘要可直接浏览。中断的扫描在后台补建索引，已记录的子目录故障留待下次同步恢复。
      if (current == null &&
          generation == _state.syncGeneration &&
          syncStatus.value.errorMessage == null) {
        if (config.remoteLibrary != null) {
          final failures = await _cache.rootFailureDetails(config.cacheKey);
          _ensureActive();
          if (config.directories.any(
            (root) => failures[root]?.directories.isNotEmpty == true,
          )) {
            return null;
          }
        }
        if (generation == _state.syncGeneration) _scanner.start();
      }
      return null;
    }
    if (current != null && _isSynchronizationCurrent(current)) {
      return (await current.indexReady).errorMessage;
    }
    return (await _scanner.start().indexReady).errorMessage;
  }

  Future<Res<List<Comic>>> loadComics(
    int page, {
    String keyword = '',
    Iterable<String> tags = const [],
    bool showAuthor = false,
    bool initializeIndex = true,
    RemoteLibrarySort? sort,
  }) async {
    final config = _config;
    if (!config.isValid) {
      return const Res.error('Invalid remote comic library configuration');
    }
    try {
      if (page < 1) return const Res([], subData: 1);
      final error = await _directoryIndexError(
        config,
        initializeIndex: initializeIndex,
      );
      if (error != null) return Res.error(error);
      final generation = _state.syncGeneration;
      final (count: count, rows: rows) = await _cache.pageWithCount(
        config.cacheKey,
        page: page,
        pageSize: pageSize,
        roots: config.remoteLibrary?.directories,
        keyword: keyword,
        tags: tags,
        sort: sort ?? this.sort,
      );
      if (initializeIndex) _metadata.prioritizeCovers(config, rows, generation);
      final maxPage = count == 0 ? 1 : (count + pageSize - 1) ~/ pageSize;
      return Res([
        for (final comic in rows)
          Comic(
            comic.title,
            comic.cover,
            comic.id,
            showAuthor && comic.author.isNotEmpty ? comic.author : null,
            comic.tags,
            '',
            _activeSourceKey,
            null,
            null,
          ),
      ], subData: maxPage);
    } catch (error) {
      return Res.error(error.toString());
    }
  }

  Future<Res<List<String>>> availableTags({bool initializeIndex = true}) async {
    final config = _config;
    if (!config.isValid) {
      return const Res.error('Invalid remote comic library configuration');
    }
    try {
      final error = await _directoryIndexError(
        config,
        initializeIndex: initializeIndex,
      );
      if (error != null) return Res.error(error);
      return Res(
        await _cache.availableTags(
          config.cacheKey,
          roots: config.remoteLibrary?.directories,
        ),
      );
    } catch (error) {
      return Res.error(error.toString());
    }
  }

  ComicSource create() {
    initializeAutoRefresh();
    unawaited(_state.statusReady ??= _loadStatus());
    return ComicSource(
      _legacy ? 'Remote Library' : library.name,
      _activeSourceKey,
      null,
      null,
      null,
      null,
      [
        ExplorePageData(
          _legacy ? 'Remote Library' : library.name,
          ExplorePageType.multiPageComicList,
          loadComics,
          null,
          null,
          null,
          changeListenable: contentVersion,
          statusListenable: syncStatus,
          statusMessage: () => statusMessage,
          onRefresh: () async {
            await synchronize(force: true, deep: false);
          },
          onDeepRefresh: () async {
            await synchronize(force: true, deep: true);
          },
        ),
      ],
      _config.isValid
          ? SearchPageData(
              null,
              // 全局及聚合搜索使用已有索引，保留书库浏览的首次扫描入口。
              (keyword, page, options) => loadComics(
                page,
                keyword: keyword,
                tags: options,
                showAuthor: true,
                initializeIndex: false,
              ),
              null,
              loadTags: () => availableTags(initializeIndex: false),
              changeListenable: contentVersion,
            )
          : null,
      null,
      loadComicInfo,
      null,
      loadComicPages,
      getImageLoadingConfig,
      getThumbnailLoadingConfig,
      '',
      '',
      '',
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      (namespace, tag) {
        if (isAuthorNamespace(namespace)) {
          return PageJumpTarget(_activeSourceKey, 'remoteLibrarySearch', {
            'keyword': tag,
          });
        }
        final label = libraryTagLabel(tag);
        if (label == null) return null;
        return PageJumpTarget(_activeSourceKey, 'remoteLibrarySearch', {
          'tag': label,
        });
      },
      null,
      null,
      false,
      false,
      null,
      null,
    );
  }

  String _archivePath(RemoteLibraryConfig config, String id) =>
      id.startsWith('/')
      ? id
      : config.childFilePath(config.legacyAnchor ?? config.remotePath, id);

  bool _isArchiveId(String id) => !id.endsWith('/') && isRemoteComicArchive(id);

  ({String directory, String? prefix}) _coverTarget(
    RemoteLibraryConfig config,
    String id,
  ) {
    if (id.startsWith(remoteComicWorkPrefix)) {
      final location = RemoteComicWork.location(id);
      return (
        directory: config.childDirectoryPath(location.directory),
        prefix: location.family,
      );
    }
    if (_isArchiveId(id)) {
      final path = _archivePath(config, id);
      return (
        directory: config.childDirectoryPath(
          path.substring(0, path.lastIndexOf('/') + 1),
        ),
        prefix: _directoryName(path),
      );
    }
    return (directory: config.childDirectoryPath(id), prefix: null);
  }

  bool hasCustomCover(String id, String currentCover) {
    if (currentCover.isEmpty ||
        currentCover.startsWith(remoteArchiveImagePrefix) ||
        currentCover.startsWith(remoteComicWorkImagePrefix) ||
        currentCover.contains(r'\')) {
      return false;
    }
    try {
      final target = _coverTarget(_config, id);
      final slash = currentCover.lastIndexOf('/');
      return currentCover.substring(0, slash + 1) == target.directory &&
          matchesComicCoverFileName(
            currentCover.substring(slash + 1),
            prefix: target.prefix,
          );
    } catch (_) {
      return false;
    }
  }

  Future<Res<RemoteLibraryCoverUpdateResult>> replaceCover(
    String id, {
    required String localPath,
    required String extension,
    void Function(Iterable<String>)? onCoverPaths,
  }) async {
    final normalized = extension.trim().toLowerCase().replaceFirst(
      RegExp(r'^\.'),
      '',
    );
    if (!comicImageExtensions.contains(normalized)) {
      return const Res.error('不支持的封面图片格式');
    }
    return _updateCover(
      id,
      replacement: (localPath: localPath, extension: normalized),
      onCoverPaths: onCoverPaths,
    );
  }

  Future<Res<RemoteLibraryCoverUpdateResult>> restoreDefaultCover(
    String id, {
    void Function(Iterable<String>)? onCoverPaths,
  }) => _updateCover(id, onCoverPaths: onCoverPaths);

  Future<Res<RemoteLibraryCoverUpdateResult>> _updateCover(
    String id, {
    ({String localPath, String extension})? replacement,
    void Function(Iterable<String>)? onCoverPaths,
  }) {
    final previous = _state.coverUpdates[id];
    late final Future<Res<RemoteLibraryCoverUpdateResult>> update;
    update = RemoteReadContext(priority: RemoteReadPriority.foreground)
        .run(() async {
          if (previous != null) await previous;
          return _editCover(
            id,
            replacement: replacement,
            onCoverPaths: onCoverPaths,
          );
        })
        .whenComplete(() {
          if (identical(_state.coverUpdates[id], update)) {
            _state.coverUpdates.remove(id);
          }
        });
    _state.coverUpdates[id] = update;
    return update;
  }

  Future<Res<RemoteLibraryCoverUpdateResult>> _editCover(
    String id, {
    ({String localPath, String extension})? replacement,
    void Function(Iterable<String>)? onCoverPaths,
  }) async {
    var changed = false;
    var remoteWriteAttempted = false;
    String? confirmedUploadedCover;
    String? memoryKey;
    var oldPaths = const <String>[];
    final failedRemovals = <String>[];
    Object? firstRestoreError;
    var allRestoreErrorsUnchanged = true;

    String restoreErrorMessage(Object error) =>
        '未能删除封面文件 ${failedRemovals.join('、')}。\n首个失败原因是 $error';

    try {
      _ensureActive();
      final config = _config;
      if (!config.isValid) {
        return const Res(
          null,
          errorMessage: 'Invalid remote comic library configuration',
          subData: RemoteLibraryCoverUpdateFailure.remoteUnchanged(),
        );
      }
      final target = _coverTarget(config, id);
      final entries = await _readDirectory(
        config,
        target.directory,
        refresh: true,
      );
      _ensureActive();
      final oldCovers = _matchingCoverEntries(entries, target.prefix);
      oldPaths = [
        for (final entry in oldCovers)
          config.childFilePath(target.directory, entry.name),
      ];
      memoryKey = jsonEncode([config.cacheKey, id]);
      final cachedCover =
          _snapshotCache[memoryKey]?.cover ??
          (await _cache.find(config.cacheKey, id))?.cover;
      final previousCover = cachedCover == null || cachedCover.isEmpty
          ? oldPaths.firstOrNull
          : cachedCover;
      final prefix = target.prefix;
      final stem = prefix == null || prefix.isEmpty ? 'cover' : '$prefix.cover';
      final uploadedName = replacement == null
          ? null
          : '$stem.${replacement.extension}';
      final uploadedPath = uploadedName == null
          ? null
          : config.childFilePath(target.directory, uploadedName);
      if (uploadedPath != null || oldPaths.isNotEmpty) {
        onCoverPaths?.call({?previousCover, ...oldPaths, ?uploadedPath});
      }
      if (replacement != null) {
        remoteWriteAttempted = true;
        await _uploadFile(config, replacement.localPath, uploadedPath!);
        confirmedUploadedCover = uploadedPath;
        changed = true;
      }

      for (final entry in oldCovers) {
        if (entry.name.toLowerCase() == uploadedName?.toLowerCase()) continue;
        final path = config.childFilePath(target.directory, entry.name);
        try {
          remoteWriteAttempted = true;
          await _deleteFile(config, path);
          changed = true;
        } catch (error) {
          failedRemovals.add(entry.name);
          if (replacement == null) {
            firstRestoreError ??= error;
            if (!_isConfirmedRemoteUnchangedError(error)) {
              allRestoreErrorsUnchanged = false;
            }
          }
          _ensureActive();
          Log.warning('Remote Library', '删除旧封面失败 $path\n$error');
        }
      }

      // 扫描可能已读取旧目录，前台刷新接管该作品的本轮快照。
      if (_state.syncRun != null) {
        _state.coversRefreshedDuringScan.add(id);
      }
      _snapshotCache.remove(memoryKey);
      final latest = uploadedPath != null || oldCovers.isNotEmpty
          ? await _readDirectory(config, target.directory, refresh: true)
          : entries;
      final snapshot = await _refreshCoverSnapshot(
        config,
        id,
        target,
        latest,
        preferredCover: uploadedPath,
      );
      final invalidatedCoverPaths = {
        ?previousCover,
        ...oldPaths,
        ?uploadedPath,
        if (uploadedPath != null && snapshot.cover.isNotEmpty) snapshot.cover,
      }.toList();
      for (final path in invalidatedCoverPaths) {
        _state.missingCovers.remove(path);
      }
      _state.missingCovers.remove(snapshot.cover);
      if (changed || previousCover != snapshot.cover) {
        onCoverPaths?.call({...invalidatedCoverPaths, snapshot.cover});
        _notifyContent(immediate: true);
      }
      if (firstRestoreError != null) {
        final unchanged =
            !changed &&
            allRestoreErrorsUnchanged &&
            previousCover == snapshot.cover;
        return Res(
          null,
          errorMessage: restoreErrorMessage(firstRestoreError),
          subData: unchanged
              ? const RemoteLibraryCoverUpdateFailure.remoteUnchanged()
              : const RemoteLibraryCoverUpdateFailure.uncertain(),
        );
      }
      return Res(
        RemoteLibraryCoverUpdateResult(
          previousCover: previousCover,
          cover: snapshot.cover,
          changed: changed,
          failedOldCoverRemovals: List.unmodifiable(failedRemovals),
          invalidatedCoverPaths: invalidatedCoverPaths,
        ),
      );
    } catch (error) {
      if (changed) {
        if (memoryKey != null) _snapshotCache.remove(memoryKey);
        _notifyContent(immediate: true);
      }
      if (confirmedUploadedCover != null) {
        _state.missingCovers.remove(confirmedUploadedCover);
        for (final path in oldPaths) {
          _state.missingCovers.remove(path);
        }
        return Res(
          null,
          errorMessage: '远端封面已变更，但刷新漫画索引失败。$error',
          subData: RemoteLibraryCoverUpdateFailure.uploadedButRefreshFailed(
            cover: confirmedUploadedCover,
            failedOldCoverRemovals: List.unmodifiable(failedRemovals),
          ),
        );
      }
      if (firstRestoreError != null) {
        final unchanged = !changed && allRestoreErrorsUnchanged;
        if (!unchanged && memoryKey != null) _snapshotCache.remove(memoryKey);
        return Res(
          null,
          errorMessage:
              '${restoreErrorMessage(firstRestoreError)}\n刷新漫画索引失败。$error',
          subData: unchanged
              ? const RemoteLibraryCoverUpdateFailure.remoteUnchanged()
              : const RemoteLibraryCoverUpdateFailure.uncertain(),
        );
      }
      final unchanged =
          !changed &&
          (!remoteWriteAttempted || _isConfirmedRemoteUnchangedError(error));
      if (!unchanged && memoryKey != null) _snapshotCache.remove(memoryKey);
      return Res(
        null,
        errorMessage: changed ? '远端封面已变更，但刷新漫画索引失败。$error' : error.toString(),
        subData: unchanged
            ? const RemoteLibraryCoverUpdateFailure.remoteUnchanged()
            : const RemoteLibraryCoverUpdateFailure.uncertain(),
      );
    }
  }

  static const _confirmedUnchangedHttpStatuses = <int>{
    401,
    403,
    405,
    412,
    413,
    415,
    422,
    429,
  };

  static const _confirmedUnchangedStorageCodes = <String>{
    'unauthorized',
    'invalid_token',
    'invalid_client',
    'invalid_grant',
    'forbidden',
    'permission_denied',
    'access_denied',
    'unsupported',
    'method_not_allowed',
    'precondition_failed',
    'payload_too_large',
    'unsupported_media_type',
    'unprocessable_entity',
    'rate_limited',
  };

  static bool _isUncertainTransportOrServerError(Object error) {
    if (error is TimeoutException ||
        error is SocketException ||
        error is HttpException ||
        error is HandshakeException ||
        error is TlsException) {
      return true;
    }
    if (error is DioException) {
      if (error.type != DioExceptionType.badResponse) return true;
      final status = error.response?.statusCode;
      return status == null || status >= 500 || status == 408;
    }
    if (error is RemoteLibraryException) {
      final status = error.statusCode;
      if (status != null && (status >= 500 || status == 408)) return true;
      if (error.cause case final cause?) {
        if (_isUncertainTransportOrServerError(cause)) return true;
      }
      return error is RemoteLibraryTransientException && status == null;
    }
    return false;
  }

  static bool _isConfirmedRemoteUnchangedError(Object error) {
    if (_isUncertainTransportOrServerError(error)) return false;
    if (error is DioException) {
      final status = error.response?.statusCode;
      return status != null && _confirmedUnchangedHttpStatuses.contains(status);
    }
    if (error is RemoteLibraryException) {
      final status = error.statusCode;
      if (status != null) {
        return _confirmedUnchangedHttpStatuses.contains(status);
      }
      return error is RemoteLibraryAuthenticationException ||
          error is RemoteLibraryUnsupportedException ||
          error is RemoteLibraryPreconditionFailedException;
    }
    if (error is RemoteStorageException) {
      if (error.cause case final cause?) {
        if (_isUncertainTransportOrServerError(cause)) return false;
      }
      final code = error.code?.trim().toLowerCase();
      if (code != null && code.isNotEmpty) {
        final status = int.tryParse(code);
        if (status != null) {
          if (status >= 500 || status == 408) return false;
          return _confirmedUnchangedHttpStatuses.contains(status);
        }
        return _confirmedUnchangedStorageCodes.contains(code);
      }
      if (error.cause case final cause?) {
        return _isConfirmedRemoteUnchangedError(cause);
      }
      return false;
    }
    return error is ArgumentError ||
        error is UnsupportedError ||
        error is FileSystemException ||
        (error is StateError && error.message.contains('不支持文件上传和删除'));
  }

  Future<_RemoteComicSnapshot> _refreshCoverSnapshot(
    RemoteLibraryConfig config,
    String id,
    ({String directory, String? prefix}) target,
    List<RemoteLibraryEntry> entries, {
    String? preferredCover,
  }) async {
    final ({String? eTag, int? modifiedAt}) version;
    RemoteComicWork? work;
    if (id.startsWith(remoteComicWorkPrefix)) {
      final restored = await _restoreWork(
        config,
        id,
        rootEntries: entries,
        refresh: true,
      );
      work = restored.work;
      version = _scanner._workContentVersion(work, entries);
    } else if (_isArchiveId(id)) {
      final file = entries.firstWhere(
        (entry) => !entry.isDirectory && entry.name == target.prefix,
      );
      version = _scanner._archiveContentVersion(
        file,
        entries,
        _singleArchiveTitle(config, target.directory, file.name, entries),
      );
    } else {
      final directory = target.directory;
      RemoteLibraryEntry? directoryEntry;
      if (directory != '/') {
        final parent = directory.substring(
          0,
          directory.lastIndexOf('/', directory.length - 2) + 1,
        );
        if (config.directories.any(parent.startsWith)) {
          final siblings = await _readDirectory(config, parent, refresh: true);
          directoryEntry = siblings
              .where(
                (entry) =>
                    entry.isDirectory &&
                    entry.name == _directoryName(directory),
              )
              .firstOrNull;
        }
      }
      version = _scanner._directoryContentVersion(directoryEntry, entries);
    }
    return _loadSnapshot(
      config,
      id,
      forceRefresh: true,
      summaryOnly: false,
      rootEntries: entries,
      work: work,
      preferredCover: preferredCover,
      remoteDirectory: RemoteLibraryRemoteDirectory(
        id: id,
        sortIndex: _state.sortIndexes[id] ?? 0,
        eTag: version.eTag,
        modifiedAt: version.modifiedAt,
      ),
    );
  }

  ({String directory, String fileName, String title}) _metadataTarget(
    RemoteLibraryConfig config,
    String id,
  ) {
    if (id.startsWith(remoteComicWorkPrefix)) {
      final location = RemoteComicWork.location(id);
      return (
        directory: location.directory,
        fileName: location.family == null
            ? _metadataFileName
            : '${location.family}.metadata.json',
        title: location.family ?? _directoryName(location.directory),
      );
    }
    if (_isArchiveId(id)) {
      final path = _archivePath(config, id);
      final slash = path.lastIndexOf('/');
      return (
        directory: path.substring(0, slash + 1),
        fileName: '${path.substring(slash + 1)}.metadata.json',
        title: comicFileStem(path),
      );
    }
    return (
      directory: config.childDirectoryPath(id),
      fileName: _metadataFileName,
      title: _directoryName(id),
    );
  }

  String _stableComicPath(RemoteLibraryConfig config, String id) {
    if (id.startsWith(remoteComicWorkPrefix)) return id;
    if (config.remoteLibrary == null) return id;
    final fullPath = _isArchiveId(id)
        ? id.startsWith('/')
              ? id
              : config.childFilePath(config.remotePath, id)
        : id.startsWith('/')
        ? normalizeWebDavDirectoryPath(id, fallback: '/')
        : config._discoveryDirectoryPath(id);
    final anchor = config.legacyAnchor;
    if (anchor == null) return fullPath;
    if (fullPath.startsWith(anchor)) {
      return fullPath.substring(anchor.length).replaceFirst(RegExp(r'/$'), '');
    }
    return fullPath;
  }

  Future<Res<ComicDetails>> loadComicInfo(
    String id, {
    bool forceRefresh = false,
  }) async {
    final config = _config;
    if (!config.isValid) {
      return const Res.error('Invalid remote comic library configuration');
    }
    try {
      var snapshot = await _loadSnapshot(
        config,
        id,
        forceRefresh: forceRefresh,
      );
      snapshot = await _validateEpubRanges(config, id, snapshot, CancelToken());
      final archive = snapshot.archive;
      if (archive?.epubCursor?.hasSmallBufferedTail == true) {
        await _completeEpub(config, id, archive!, null);
        snapshot = _snapshotCache[jsonEncode([config.cacheKey, id])]!;
      }
      _notifyMetadataSubject(config, id, snapshot.bangumiSubjectId);
      return Res(_comicDetailsFromSnapshot(id, snapshot));
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  ({Object snapshot, ComicDetails details})? cachedComicDetails(
    String id, {
    Object? previousSnapshot,
  }) {
    final snapshot = _snapshotCache[jsonEncode([_config.cacheKey, id])];
    if (snapshot == null ||
        identical(snapshot, previousSnapshot) ||
        !snapshot.chaptersInspected) {
      return null;
    }
    return (
      snapshot: snapshot,
      details: _comicDetailsFromSnapshot(id, snapshot),
    );
  }

  ComicDetails _comicDetailsFromSnapshot(
    String id,
    _RemoteComicSnapshot snapshot,
  ) {
    final archive = snapshot.archive;
    final archiveDisplay = archive == null
        ? null
        : _archiveChapterDisplay(archive);
    // 详情会参与历史目录重映射，未完成的导航前缀不能当作全书目录。
    final pendingNav =
        archive?.epubCursor?.mayHaveChapters == true &&
        archive?.metadata?.chapters == null;
    return ComicDetails.fromJson({
      'title': snapshot.title,
      'subtitle': null,
      'cover': snapshot.cover,
      'description': snapshot.description,
      'tags': snapshot.detailTags,
      'chapters': snapshot.archive?.requiresFullDownload == true
          ? null
          : pendingNav
          ? ComicChapters.pending({epubStartId: archive!.title})
          : snapshot.work?.chapters ??
                archiveDisplay?.titles ??
                (snapshot.chapters.length == 1 &&
                        snapshot.chapters.containsKey(rootChapterId)
                    ? null
                    : snapshot.chapters),
      'chapterGroups': archiveDisplay?.groups,
      'chapterPageCounts':
          snapshot.work?.pageCounts ?? snapshot.archive?.chapterPageCounts,
      'sourceKey': _activeSourceKey,
      'comicId': id,
      'externalIds': {
        if (snapshot.bangumiSubjectId != null)
          'bangumi': snapshot.bangumiSubjectId.toString(),
      },
      'thumbnails': null,
      'recommend': null,
      'isFavorite': false,
      'subId': null,
      'likesCount': null,
      'isLiked': null,
      'commentCount': null,
      'uploader': null,
      'uploadTime': null,
      'updateTime': null,
      'url': null,
      'maxPage': snapshot.pageCount,
    });
  }

  ({Map<String, String> titles, Map<String, String> groups})
  _archiveChapterDisplay(RemoteArchiveComic archive) {
    final titles = Map<String, String>.from(archive.chapterTitles);
    if (archive.metadata?.chapters?.isNotEmpty == true) {
      return (titles: titles, groups: const {});
    }
    final rootTitle = titles[rootChapterId];
    if (rootTitle == 'Full book' || rootTitle == 'Images') {
      titles[rootChapterId] = rootTitle!.tl;
    }
    final groups = <String, String>{};
    for (final entry in titles.entries) {
      if (!entry.key.startsWith('dir:')) continue;
      final slash = entry.value.lastIndexOf('/');
      if (slash > 0) groups[entry.key] = entry.value.substring(0, slash);
    }
    if (groups.isEmpty) return (titles: titles, groups: const {});
    for (final id in titles.keys) {
      groups.putIfAbsent(id, () => 'Other chapters'.tl);
    }
    final grouped = <String, List<String>>{};
    for (final id in titles.keys) {
      grouped.putIfAbsent(groups[id]!, () => []).add(id);
    }
    if (!listEquals(
      grouped.values.expand((ids) => ids).toList(),
      titles.keys.toList(),
    )) {
      return (titles: titles, groups: const {});
    }
    return (titles: titles, groups: groups);
  }

  Future<Res<List<String>>> loadComicPages(String id, String? ep) async {
    final config = _config;
    if (!config.isValid) {
      return const Res.error('Invalid remote comic library configuration');
    }
    try {
      if (id.startsWith(remoteComicWorkPrefix)) {
        final snapshot = await _loadSnapshot(config, id);
        final work = snapshot.work!;
        final volume = work.volume(ep ?? work.volumes.first.id);
        if (volume == null) {
          return const Res.error('Comic volume is unavailable');
        }
        final archive = await _completeEpub(
          config,
          id,
          await _loadWorkVolume(config, snapshot, volume.id),
          volume,
        );
        final pages = archive.isPdf
            ? [
                for (var page = 1; page <= archive.pdfPageCount!; page++)
                  'pdf:$page',
              ]
            : archive.epubPages ??
                  archive.chapterImages.values
                      .expand((pages) => pages)
                      .toList();
        if (pages.isEmpty) {
          return const Res.error('No images found in the comic volume');
        }
        return Res([for (final page in pages) work.imageKey(volume, page)]);
      }
      if (_isArchiveId(id)) {
        final snapshot = await _loadSnapshot(config, id);
        final archive = await _completeEpub(
          config,
          id,
          snapshot.archive!,
          null,
        );
        if (archive.requiresFullDownload) {
          throw const RemotePdfFullDownloadRequired();
        }
        final chapter = ep == epubStartId && archive.epubPages != null
            ? archive.chapters.keys.first
            : ep ??
                  (archive.chapters.length == 1
                      ? archive.chapters.keys.single
                      : rootChapterId);
        final images = archive.chapterImages[chapter];
        if (images == null || images.isEmpty) {
          return const Res.error('No images found in the archive chapter');
        }
        return Res(images.map(archive.imageKey).toList());
      }
      final comicPath = config.childDirectoryPath(id);
      if (ep != null &&
          ep != rootChapterId &&
          !ep.startsWith(_metadataChapterPrefix)) {
        final path = config.childDirectoryPathFrom(comicPath, ep);
        final memoryKey = jsonEncode([config.cacheKey, id]);
        var snapshot = _snapshotCache[memoryKey];
        if (snapshot == null) {
          final cached = await _cache.find(config.cacheKey, id);
          if (cached?.isReady == true) {
            snapshot = _RemoteComicSnapshot.fromJson(cached!.snapshot!);
            _snapshotCache[memoryKey] = snapshot;
          }
        }
        final cachedImages = snapshot?.chapterImages[ep];
        if (cachedImages != null && !cachedImages.any(isSidecarComicCover)) {
          return Res([
            for (final name in cachedImages) config.childFilePath(path, name),
          ]);
        }
        final entries = List<RemoteLibraryEntry>.from(
          await _readDirectory(config, path),
        );
        final files = _imageEntries(entries)
            .where((entry) => !isComicCoverFileName(entry.name))
            .map((entry) => config.childFilePath(path, entry.name))
            .toList();
        if (files.isEmpty) {
          return const Res.error('No images found in the remote chapter');
        }
        return Res(files);
      }

      final snapshot = await _loadSnapshot(config, id);
      final metadataChapter = ep == null ? null : snapshot.metadataChapters[ep];
      if (metadataChapter != null) {
        final files = snapshot.rootImages
            .sublist(metadataChapter.start - 1, metadataChapter.end)
            .map((entry) => config.childFilePath(comicPath, entry.name))
            .toList();
        return Res(files);
      }
      if (ep?.startsWith(_metadataChapterPrefix) == true) {
        return const Res.error('Invalid Remote Library metadata chapter');
      }
      if (ep == null || ep == rootChapterId) {
        final files = snapshot.rootImages
            .map((entry) => config.childFilePath(comicPath, entry.name))
            .toList();
        if (files.isEmpty) {
          return const Res.error('No images found in the remote chapter');
        }
        return Res(files);
      }
      return const Res.error('No images found in the remote chapter');
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  Future<_RemoteComicSnapshot> _loadSnapshot(
    RemoteLibraryConfig config,
    String id, {
    bool forceRefresh = false,
    bool summaryOnly = false,
    bool background = false,
    bool forceMetadataScrape = false,
    RemoteLibraryRemoteDirectory? remoteDirectory,
    RemoteLibraryEntry? archiveFile,
    RemoteComicWork? work,
    String? preferredCover,
    CancelToken? cancelToken,
    List<RemoteLibraryEntry>? rootEntries,
    Map<String, List<RemoteLibraryEntry>>? childEntries,
    _RemoteLibrarySyncRun? syncRun,
  }) {
    _ensureActive();
    final query = _loadSnapshotQuery(
      config,
      id,
      forceRefresh: forceRefresh,
      summaryOnly: summaryOnly,
      background: background,
      forceMetadataScrape: forceMetadataScrape,
      remoteDirectory: remoteDirectory,
      archiveFile: archiveFile,
      work: work,
      preferredCover: preferredCover,
      cancelToken: cancelToken,
      rootEntries: rootEntries,
      childEntries: childEntries,
      syncRun: syncRun,
    );
    late final Future<void> tracked;
    tracked = query
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() => _state.snapshotQueries.remove(tracked));
    _state.snapshotQueries.add(tracked);
    return query;
  }

  Future<_RemoteComicSnapshot> _loadSnapshotQuery(
    RemoteLibraryConfig config,
    String id, {
    bool forceRefresh = false,
    bool summaryOnly = false,
    bool background = false,
    bool forceMetadataScrape = false,
    RemoteLibraryRemoteDirectory? remoteDirectory,
    RemoteLibraryEntry? archiveFile,
    RemoteComicWork? work,
    String? preferredCover,
    CancelToken? cancelToken,
    List<RemoteLibraryEntry>? rootEntries,
    Map<String, List<RemoteLibraryEntry>>? childEntries,
    _RemoteLibrarySyncRun? syncRun,
  }) async {
    if (syncRun != null) {
      _throwIfSynchronizationObsolete(syncRun, comicId: id);
    }
    // 仅恢复已落盘的缺封面摘要，没有扫描对象时也要拦截换库或强刷后的旧结果。
    final restoringCover = background && summaryOnly && syncRun == null;
    final isCurrent = restoringCover
        ? _captureMetadataContext(config, _state.syncGeneration)
        : null;
    void checkCoverRequest() {
      if (isCurrent != null &&
          (!isCurrent() || _state.coverUpdates.containsKey(id))) {
        throw const _RemoteSynchronizationObsoleteException();
      }
    }

    _RemoteComicSnapshot enqueueScrapeAndReturn(_RemoteComicSnapshot snapshot) {
      if (!background && !forceMetadataScrape) {
        _metadata.enqueueScrape(config, id, snapshot: snapshot, run: syncRun);
      }
      return snapshot;
    }

    final memoryKey = jsonEncode([config.cacheKey, id]);
    final changed = _state.changedEpubs.contains(memoryKey);
    if (!forceRefresh && !changed) {
      final memoryCached = _snapshotCache[memoryKey];
      if (memoryCached != null &&
          (summaryOnly ||
              memoryCached.chaptersInspected ||
              memoryCached.archive?.epubCursor != null)) {
        return enqueueScrapeAndReturn(memoryCached);
      }
      final diskCached = await _cache.find(config.cacheKey, id);
      _ensureActive();
      checkCoverRequest();
      if (restoringCover && diskCached == null) {
        throw const _RemoteSynchronizationObsoleteException();
      }
      final completedDuringRead = _snapshotCache[memoryKey];
      if (completedDuringRead != null &&
          (summaryOnly ||
              completedDuringRead.chaptersInspected ||
              completedDuringRead.archive?.epubCursor != null)) {
        return enqueueScrapeAndReturn(completedDuringRead);
      }
      if (diskCached?.isReady == true) {
        final snapshot = _RemoteComicSnapshot.fromJson(diskCached!.snapshot!);
        _snapshotCache[memoryKey] = snapshot;
        if (summaryOnly || snapshot.chaptersInspected) {
          return enqueueScrapeAndReturn(snapshot);
        }
      }
    }

    final inFlight = _snapshotInFlight[memoryKey];
    if (inFlight != null) {
      _state.snapshotContexts[memoryKey]?.promote(
        RemoteReadContext.current.priority,
      );
      _RemoteComicSnapshot? snapshot;
      try {
        snapshot = await inFlight;
        _ensureActive();
      } catch (error) {
        final retryArchive =
            !_state.disposed &&
            cancelToken?.isCancelled != true &&
            (error is _RemoteSynchronizationObsoleteException ||
                _isArchiveId(id) &&
                    (forceRefresh ||
                        error is DioException && CancelToken.isCancel(error)));
        if (!retryArchive) rethrow;
      }
      if (!forceRefresh &&
          snapshot != null &&
          (summaryOnly ||
              snapshot.chaptersInspected ||
              snapshot.archive?.epubCursor != null)) {
        return enqueueScrapeAndReturn(snapshot);
      }
      if (identical(_snapshotInFlight[memoryKey], inFlight)) {
        _snapshotInFlight.remove(memoryKey);
        _state.snapshotContexts.remove(memoryKey);
      }
      checkCoverRequest();
      return _loadSnapshot(
        config,
        id,
        forceRefresh: forceRefresh,
        summaryOnly: summaryOnly,
        background: background,
        remoteDirectory: remoteDirectory,
        rootEntries: rootEntries,
        childEntries: childEntries,
        forceMetadataScrape: forceMetadataScrape,
        archiveFile: archiveFile,
        work: work,
        preferredCover: preferredCover,
        cancelToken: cancelToken,
        syncRun: syncRun,
      );
    }
    _ensureActive();
    final context = RemoteReadContext.current;
    _state.snapshotContexts[memoryKey] = context;
    final future = context.run(() async {
      final existing = await _cache.find(config.cacheKey, id);
      _ensureActive();
      checkCoverRequest();
      if (restoringCover && existing == null) {
        throw const _RemoteSynchronizationObsoleteException();
      }
      final previousSnapshot = existing?.snapshot == null
          ? null
          : _RemoteComicSnapshot.fromJson(existing!.snapshot!);
      var aggregate = work ?? previousSnapshot?.work;
      if (work == null &&
          forceRefresh &&
          aggregate != null &&
          aggregate.volumes.any(
            (v) =>
                v.archive.readable &&
                v.archive.eTag?.isNotEmpty != true &&
                v.archive.modifiedAt == null,
          )) {
        aggregate = null;
      }
      if (restoringCover) {
        final target = _coverTarget(config, id);
        final entries = await _metadata.readCoverDirectory(
          config,
          target.directory,
        );
        rootEntries = entries;
        checkCoverRequest();
        if (_isArchiveId(id)) {
          archiveFile = entries.firstWhere(
            (entry) => !entry.isDirectory && entry.name == target.prefix,
          );
        }
      }
      var workEntries = rootEntries;
      if (aggregate == null && id.startsWith(remoteComicWorkPrefix)) {
        final restored = await _restoreWork(
          config,
          id,
          rootEntries: restoringCover ? rootEntries : null,
          refresh: forceRefresh,
          readDirectory: restoringCover
              ? (path) => _metadata.readCoverDirectory(config, path)
              : null,
        );
        aggregate = restored.work;
        workEntries = restored.entries;
      }
      final snapshot = aggregate != null
          ? await _buildWorkSnapshot(
              config,
              aggregate,
              previousSnapshot: previousSnapshot,
              forceMetadataScrape: forceMetadataScrape,
              rootEntries: workEntries,
              preferredCover: preferredCover,
              syncRun: syncRun,
            )
          : _isArchiveId(id)
          ? await _buildArchiveSnapshot(
              config,
              id,
              summaryOnly: summaryOnly,
              forceMetadataScrape: forceMetadataScrape,
              previousSnapshot: previousSnapshot,
              file: archiveFile,
              listVersionChanged:
                  changed ||
                  summaryOnly &&
                      existing != null &&
                      remoteDirectory != null &&
                      (existing.remoteETag?.isNotEmpty == true ||
                          existing.remoteModifiedAt != null) &&
                      !existing.hasSameRemoteVersion(
                        eTag: remoteDirectory.eTag,
                        modifiedAt: remoteDirectory.modifiedAt,
                      ),
              rootEntries: rootEntries,
              preferredCover: preferredCover,
              cancelToken: cancelToken,
              syncRun: syncRun,
            )
          : await _buildSnapshot(
              config,
              id,
              rootEntries: rootEntries,
              childEntries: childEntries,
              previousSnapshot: previousSnapshot,
              summaryOnly: summaryOnly,
              forceMetadataScrape: forceMetadataScrape,
              preferredCover: preferredCover,
              syncRun: syncRun,
            );
      if (syncRun != null) {
        _throwIfSynchronizationObsolete(syncRun, comicId: id);
      }
      if (!background) await _metadata.flushSnapshots();
      return _withSnapshotLock(id, () async {
        _ensureActive();
        checkCoverRequest();
        if (syncRun != null) {
          _throwIfSynchronizationObsolete(syncRun, comicId: id);
        }
        var published = snapshot;
        final current = _snapshotCache[memoryKey];
        final currentWork = current?.work;
        if (snapshot.work != null && currentWork != null) {
          snapshot.work!.retainIndexes(currentWork);
          // retainIndexes 仅复用版本已确认的卷，不能用两个缺失的校验值证明相同。
          final volumes = snapshot.work!.volumes;
          final sameVolumes =
              volumes.length == currentWork.volumes.length &&
              volumes.indexed.every((pair) {
                final old = currentWork.volumes[pair.$1];
                final next = pair.$2;
                return old.id == next.id &&
                    old.archive.matches(
                      size: next.archive.size,
                      eTag: next.archive.eTag,
                      modifiedAt: next.archive.modifiedAt,
                    );
              });
          if (sameVolumes) {
            published = _RemoteComicSnapshot.fromJson(
              snapshot.toJson(),
              retainedWork: currentWork,
            );
          }
        }
        if (changed && !summaryOnly) _state.changedEpubs.remove(memoryKey);
        if (published.archive?.epubCursor != null &&
            previousSnapshot?.archive?.isInspected != true) {
          _snapshotCache[memoryKey] = published;
          return published;
        }
        final cachedComic = RemoteLibraryCachedComic(
          id: id,
          sortIndex:
              _state.sortIndexes[id] ??
              existing?.sortIndex ??
              remoteDirectory?.sortIndex ??
              0,
          title: published.title,
          author: published.author,
          tags: published.tags,
          cover: published.cover,
          snapshot: published.toJson(),
          remoteETag: remoteDirectory == null
              ? existing?.remoteETag
              : remoteDirectory.eTag,
          remoteModifiedAt: remoteDirectory == null
              ? existing?.remoteModifiedAt
              : remoteDirectory.modifiedAt,
        );
        _snapshotCache[memoryKey] = published;
        if (background && syncRun != null) {
          _metadata.bufferSnapshot(config, cachedComic, syncRun);
        } else {
          await _cache.upsertSnapshot(config.cacheKey, cachedComic);
        }
        _ensureActive();
        if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
        return enqueueScrapeAndReturn(published);
      });
    });
    _snapshotInFlight[memoryKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_snapshotInFlight[memoryKey], future)) {
        _snapshotInFlight.remove(memoryKey);
        _state.snapshotContexts.remove(memoryKey);
      }
    }
  }

  RemoteRangeReader _archiveReader(
    RemoteLibraryConfig config,
    RemoteArchiveComic archive,
  ) {
    final key = jsonEncode([config.cacheKey, archive.path, archive.version]);
    final account = _archiveAccount(config);
    if (comicFileExtension(archive.path) == 'epub') {
      // EPUB 的目录、描述和图片共用同一版本的读取器及响应校验值。
      // 重新探测时隔离旧请求，即使文件同名、等长、没有校验值。
      return _state.epubReaders[archive.epubCursor ??
          archive] ??= _fileRangeReader(
        config,
        archive.path,
        size: archive.size,
        cache: account.cache,
        cacheKey: '$key:${_nextEpubReader++}',
      );
    }
    return _state.archiveReaders.putIfAbsent(
      key,
      () => _fileRangeReader(
        config,
        archive.path,
        size: archive.size,
        cache: account.cache,
        cacheKey: jsonEncode([archive.path, archive.version]),
      ),
    );
  }

  static int _nextEpubReader = 0;

  RemoteRangeReader _fileRangeReader(
    RemoteLibraryConfig config,
    String path, {
    required int? size,
    RemoteRangeCache? cache,
    String? cacheKey,
    String? expectedETag,
    int? expectedModifiedAt,
    bool refreshOnFirstLink = false,
  }) {
    final store = config.remoteStore;
    return RemoteRangeReader(
      size: size,
      scheduler: _archiveAccount(config).scheduler,
      cache: cache,
      cacheKey: cacheKey,
      expectedETag: expectedETag,
      expectedModifiedAt: expectedModifiedAt,
      link: () async => store != null
          ? store.link(path, refresh: refreshOnFirstLink)
          : RemoteLink(url: config.fileUrl(path), headers: config.authHeaders),
      refreshLink: store == null ? null : () => store.link(path, refresh: true),
      dio: _storageDio,
    );
  }

  List<RemoteLibraryEntry> _archiveFiles(List<RemoteLibraryEntry> entries) =>
      entries
          .where(
            (entry) =>
                !entry.isDirectory &&
                !isIgnoredComicStorageEntry(entry.name) &&
                isRemoteComicArchive(entry.name),
          )
          .toList()
        ..sort((a, b) => compareComicFileNames(a.name, b.name));

  String? _singleArchiveTitle(
    RemoteLibraryConfig config,
    String directory,
    String fileName,
    List<RemoteLibraryEntry> entries,
  ) {
    if (config.directories.contains(directory)) return null;
    final name = RemoteComicVolumeName.parse(fileName, inferSerial: true);
    if (!name.numbered ||
        name.series.isNotEmpty ||
        entries.any(
          (entry) =>
              !entry.isDirectory &&
              entry.name != fileName &&
              !isIgnoredComicStorageEntry(entry.name) &&
              isRemoteComicArchive(entry.name),
        ) ||
        _sortedDirectories(entries).isNotEmpty ||
        _imageEntries(
          entries,
        ).any((entry) => !isComicCoverFileName(entry.name))) {
      return null;
    }
    return _directoryName(directory);
  }

  RemoteComicVolume _archiveVolume(
    RemoteLibraryConfig config,
    RemoteLibraryEntry file,
    String parent, {
    String edition = '',
  }) {
    final name = RemoteComicVolumeName.parse(file.name, inferSerial: true);
    return RemoteComicVolume(
      archive: RemoteArchiveComic(
        path: config.childFilePath(
          config.childDirectoryPath(parent),
          file.name,
        ),
        size: file.size ?? 0,
        eTag: file.eTag,
        modifiedAt: file.modifiedAt,
      ),
      title: name.title,
      edition: edition,
    );
  }

  Future<({RemoteComicWork work, List<RemoteLibraryEntry> entries})>
  _restoreWork(
    RemoteLibraryConfig config,
    String id, {
    List<RemoteLibraryEntry>? rootEntries,
    bool refresh = false,
    Future<List<RemoteLibraryEntry>> Function(String path)? readDirectory,
  }) async {
    final location = RemoteComicWork.location(id);
    final directory = config.childDirectoryPath(location.directory);
    final entries =
        rootEntries ??
        await _readDirectory(config, directory, refresh: refresh);
    final family = location.family;
    final familyKey = family == null ? null : remoteComicSeriesKey(family);
    final children = family == null
        ? _sortedDirectories(entries)
        : const <RemoteLibraryEntry>[];
    if (family == null && !_hasMetadataFile(entries)) {
      children.removeWhere(
        (child) => !isRemoteComicEditionDirectory(
          child.name,
          parent: _directoryName(directory),
        ),
      );
    }
    final volumes = <RemoteComicVolume>[];
    for (final file in _archiveFiles(entries)) {
      if (familyKey != null) {
        final name = RemoteComicVolumeName.parse(file.name, inferSerial: true);
        if (name.series.isEmpty && name.unit.isEmpty) continue;
        final series = name.series.isEmpty
            ? _directoryName(directory)
            : name.series;
        if (!name.numbered || remoteComicSeriesKey(series) != familyKey) {
          continue;
        }
      }
      volumes.add(
        _archiveVolume(
          config,
          file,
          directory,
          edition: children.isEmpty ? '' : _directoryName(directory),
        ),
      );
    }
    for (final child in children) {
      final childDirectory = config.childDirectoryPathFrom(
        directory,
        child.name,
      );
      final childEntries =
          await (readDirectory?.call(childDirectory) ??
              _readDirectory(config, childDirectory, refresh: refresh));
      for (final file in _archiveFiles(childEntries)) {
        volumes.add(
          _archiveVolume(config, file, childDirectory, edition: child.name),
        );
      }
    }
    if (volumes.isEmpty) {
      throw const FormatException('Comic volumes are unavailable');
    }
    return (
      work: RemoteComicWork(
        directory: directory,
        title: family ?? _directoryName(directory),
        family: family,
        volumes: separateRemoteComicEditions(volumes),
      ),
      entries: entries,
    );
  }

  Future<_RemoteComicSnapshot> _buildWorkSnapshot(
    RemoteLibraryConfig config,
    RemoteComicWork work, {
    _RemoteComicSnapshot? previousSnapshot,
    bool forceMetadataScrape = false,
    List<RemoteLibraryEntry>? rootEntries,
    String? preferredCover,
    _RemoteLibrarySyncRun? syncRun,
  }) async {
    work.retainIndexes(previousSnapshot?.work);
    final entries =
        rootEntries ??
        await _readSnapshotDirectory(config, work.directory, syncRun);
    if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
    final inherited = work.volumes
        .map((volume) => volume.archive.metadata)
        .whereType<ComicMetaData>()
        .firstOrNull;
    var metadata = await _metadata._readMetadata(
      config,
      work.directory,
      entries,
      fileName: work.metadataFileName,
      fallback: ComicMetaData(
        title: work.title,
        author: inherited?.author ?? '',
        tags: inherited?.tags ?? const [],
        description: inherited?.description ?? '',
      ),
    );
    if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
    var metadataPresent = _hasMetadataFile(
      entries,
      fileName: work.metadataFileName,
    );
    var status = metadataPresent
        ? 'notNeeded'
        : previousSnapshot?.metadataScrapeStatus ?? 'pending';
    var scraperVersion = metadataPresent
        ? ''
        : previousSnapshot?.metadataScraperVersion ?? '';
    var attemptedAt = previousSnapshot?.metadataScrapeAttemptedAt;
    var retryAt = previousSnapshot?.metadataScrapeRetryAt;
    var error = previousSnapshot?.metadataScrapeError;
    if (forceMetadataScrape &&
        _metadata._shouldAttemptMetadataScrape(
          previousSnapshot: previousSnapshot,
          metadataFilePresent: metadataPresent,
          scraperVersion: RemoteLibrarySource._metadataScraperVersion,
          now: RemoteLibrarySource.metadataNowProvider(),
          automaticScrapingEnabled: RemoteLibrarySource._canScrapeMetadata,
          forceMetadataScrape: forceMetadataScrape,
        )) {
      final workDirectoryName = _directoryName(work.directory);
      final fileNames = <String>{
        for (final volume in work.volumes)
          ..._archiveMetadataFileNames(volume.archive),
      };
      final authors = _metadata._metadataAuthors([
        inherited?.author,
        for (final volume in work.volumes) ...[
          volume.archive.metadata?.author,
          volume.archive.embeddedMetadata?.author,
        ],
      ]);
      final scraped = await _metadata._scrapeMissingMetadata(
        config,
        work.id,
        work.directory,
        pageCount: null,
        fileName: work.metadataFileName,
        input: RemoteLibraryMetadataInput(
          title: work.title,
          directoryTitle: workDirectoryName.isEmpty ? null : workDirectoryName,
          fileNames: fileNames,
          authors: authors,
        ),
        syncRun: syncRun,
        forceMetadataScrape: forceMetadataScrape,
      );
      metadata = scraped.metadata ?? metadata;
      metadataPresent = scraped.filePresent;
      status = scraped.status;
      scraperVersion = RemoteLibrarySource._metadataScraperVersion;
      attemptedAt = scraped.attemptedAt;
      retryAt = scraped.retryAt;
      error = scraped.error;
    }
    final cover = _findCoverPath(
      config,
      (directory: work.directory, prefix: work.family),
      entries,
      preferredCover: preferredCover ?? previousSnapshot?.cover,
    );
    return _RemoteComicSnapshot(
      work: work,
      title: metadata?.title ?? work.title,
      author: metadata?.author ?? inherited?.author ?? '',
      description: metadata?.description ?? inherited?.description ?? '',
      tags: metadata?.tags ?? inherited?.tags ?? const [],
      cover: cover ?? work.imageKey(work.volumes.first),
      chapters: {for (final volume in work.volumes) volume.id: volume.title},
      chapterImages: const {},
      metadataChapters: const {},
      rootImages: const [],
      bangumiSubjectId: metadata?.bangumiSubjectId,
      metadataFilePresent: metadataPresent,
      metadataScrapeStatus: status,
      metadataScraperVersion: scraperVersion,
      metadataScrapeAttemptedAt: attemptedAt,
      metadataScrapeRetryAt: retryAt,
      metadataScrapeError: error,
    );
  }

  Future<RemoteArchiveComic> _loadWorkVolume(
    RemoteLibraryConfig config,
    _RemoteComicSnapshot snapshot,
    String volumeId, {
    CancelToken? cancelToken,
    bool forceRefresh = false,
  }) async {
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    final work = snapshot.work!;
    final volume = work.volume(volumeId);
    if (volume == null) {
      throw const FormatException('Comic volume is unavailable');
    }
    if (volume.archive.readable && !forceRefresh) return volume.archive;
    final state = _state;
    final key = (config.cacheKey, work, volumeId, volume.archive.version);
    final pending = state.workVolumeLoads[key];
    if (pending != null) {
      pending.context.promote(RemoteReadContext.current.priority);
      try {
        return await (cancelToken == null
            ? pending.future
            : Future.any([
                pending.future,
                cancelToken.whenCancel.then<RemoteArchiveComic>(
                  (error) => throw error,
                ),
              ]));
      } on DioException catch (error) {
        if (!CancelToken.isCancel(error) ||
            cancelToken?.isCancelled == true ||
            state.disposed) {
          rethrow;
        }
        if (state.workVolumeLoads[key]?.future == pending.future) {
          state.workVolumeLoads.remove(key);
        }
        return _loadWorkVolume(
          config,
          snapshot,
          volumeId,
          cancelToken: cancelToken,
          forceRefresh: forceRefresh,
        );
      }
    }
    final context = RemoteReadContext.current;
    final original = volume.archive;
    final future = context.run(() async {
      final member = await _buildArchiveSnapshot(
        config,
        volumeId,
        summaryOnly: false,
        scrapeMetadata: false,
        previousArchive: volume.archive,
        listVersionChanged: forceRefresh && volume.archive.epubCursor != null,
        cancelToken: cancelToken,
      );
      _ensureActive();
      await _metadata.flushSnapshots();
      return _withSnapshotLock(work.id, () async {
        _ensureActive();
        final memoryKey = jsonEncode([config.cacheKey, work.id]);
        final cached = (await _cache.find(config.cacheKey, work.id))!;
        _ensureActive();
        final current = _snapshotCache[memoryKey];
        if (!identical(current?.work, work) ||
            !identical(volume.archive, original)) {
          throw const FormatException(
            'Comic volumes changed. Reopen the comic',
          );
        }
        volume.archive = member.archive!;
        if (volume.archive.epubCursor != null && !original.isInspected) {
          return volume.archive;
        }
        await _cache.upsertSnapshot(
          config.cacheKey,
          RemoteLibraryCachedComic(
            id: work.id,
            sortIndex: _state.sortIndexes[work.id] ?? cached.sortIndex,
            title: current!.title,
            author: current.author,
            tags: current.tags,
            cover: current.cover,
            snapshot: current.toJson(),
            remoteETag: cached.remoteETag,
            remoteModifiedAt: cached.remoteModifiedAt,
          ),
        );
        return volume.archive;
      });
    });
    final load = (context: context, future: future);
    state.workVolumeLoads[key] = load;
    try {
      return await future;
    } finally {
      if (state.workVolumeLoads[key]?.future == future) {
        state.workVolumeLoads.remove(key);
      }
    }
  }

  Future<_RemoteComicSnapshot> _buildArchiveSnapshot(
    RemoteLibraryConfig config,
    String id, {
    required bool summaryOnly,
    bool scrapeMetadata = true,
    bool forceMetadataScrape = false,
    _RemoteComicSnapshot? previousSnapshot,
    RemoteLibraryEntry? file,
    bool listVersionChanged = false,
    RemoteArchiveComic? previousArchive,
    List<RemoteLibraryEntry>? rootEntries,
    String? preferredCover,
    CancelToken? cancelToken,
    _RemoteLibrarySyncRun? syncRun,
  }) async {
    final path = _archivePath(config, id);
    final target = _metadataTarget(config, id);
    final previous = previousArchive ?? previousSnapshot?.archive;
    var siblings = rootEntries;
    if (!summaryOnly) {
      if (config.remoteStore != null) {
        final state = _state;
        _ensureActive();
        final token = cancelToken ?? state.lifetimeToken;
        state.archiveTokens.add(token);
        final RemoteEntry entry;
        try {
          entry = await _archiveAccount(config).scheduler.run(() {
            if (state.disposed) throw StateError('Remote Library is closed');
            return config.remoteStore!.stat(path);
          }, cancelToken: token);
        } finally {
          state.archiveTokens.remove(token);
        }
        final eTag = entry.eTag?.isNotEmpty == true ? entry.eTag : null;
        var listed = file;
        if (listed == null && (eTag == null || entry.modifiedAt == null)) {
          siblings ??= await _readSnapshotDirectory(
            config,
            target.directory,
            syncRun,
          );
          listed = siblings.firstWhereOrNull(
            (item) => !item.isDirectory && item.name == _directoryName(path),
          );
        }
        final listETag = listed?.eTag?.isNotEmpty == true ? listed?.eTag : null;
        final compatibleListing =
            listed != null &&
            entry.size != null &&
            entry.size == listed.size &&
            (eTag == null || listETag == null || eTag == listETag) &&
            (entry.modifiedAt == null ||
                listed.modifiedAt == null ||
                entry.modifiedAt == listed.modifiedAt);
        file = RemoteLibraryEntry(
          name: entry.name,
          isDirectory: false,
          size: entry.size,
          eTag: eTag ?? (compatibleListing ? listETag : null),
          modifiedAt:
              entry.modifiedAt ??
              (compatibleListing ? listed.modifiedAt : null),
        );
      } else {
        siblings ??= await _readSnapshotDirectory(
          config,
          target.directory,
          syncRun,
        );
        file = siblings.firstWhere(
          (entry) => !entry.isDirectory && entry.name == _directoryName(path),
        );
      }
    }
    final size = file?.size ?? previous?.size ?? 0;
    var archive =
        previous != null &&
            !listVersionChanged &&
            (summaryOnly && file == null ||
                previous.matches(
                  size: size,
                  eTag: file?.eTag,
                  modifiedAt: file?.modifiedAt,
                  allowMissingValidators: summaryOnly && previous.isInspected,
                ))
        ? previous
        : RemoteArchiveComic(
            path: path,
            size: size,
            eTag: file?.eTag,
            modifiedAt: file?.modifiedAt,
          );
    archive = archive.withMetadata(null);
    if (!summaryOnly && !archive.isInspected && !archive.requiresFullDownload) {
      if (size <= 0) {
        throw const FormatException('Remote archive file size is unavailable');
      }
      _ensureActive();
      final state = _state;
      final token = cancelToken ?? state.lifetimeToken;
      state.archiveTokens.add(token);
      try {
        if (token.isCancelled) throw token.cancelError!;
        if (state.disposed) throw StateError('Remote Library is closed');
        final reader = _archiveReader(config, archive);
        if (comicFileExtension(path) == 'epub') {
          // 沿用正在等待的封面/详情任务的上下文，以便前台提升优先级。
          // 后续推进使用各自的取消信号，不绑定首次加载者的生命周期。
          archive = await archive.openEpub(
            (offset, length) => reader.read(
              offset,
              length,
              cancelToken: RemoteReadContext.current.cancelToken ?? token,
            ),
          );
          state.epubReaders[archive.epubCursor ?? archive] = reader;
        } else {
          archive = await archive.inspect(
            (offset, length) => reader.read(offset, length, cancelToken: token),
            cancelToken: token,
          );
        }
        if (token.isCancelled) throw token.cancelError!;
      } on RemotePdfFullDownloadRequired {
        archive = RemoteArchiveComic(
          path: archive.path,
          size: archive.size,
          eTag: archive.eTag,
          modifiedAt: archive.modifiedAt,
          pdfReadId: archive.pdfReadId,
          requiresFullDownload: true,
        );
      } finally {
        state.archiveTokens.remove(token);
      }
    }
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    _metadata._ensureMetadataContextActive();
    siblings ??= await _readSnapshotDirectory(
      config,
      target.directory,
      syncRun,
    );
    if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
    final sidecarPresent = _hasMetadataFile(
      siblings,
      fileName: target.fileName,
    );
    final fallbackTitle =
        _singleArchiveTitle(
          config,
          target.directory,
          _directoryName(path),
          siblings,
        ) ??
        target.title;
    final sidecar = await _metadata._readMetadata(
      config,
      target.directory,
      siblings,
      fileName: target.fileName,
      pageCount: archive.pageCount,
      pendingEpub: archive.epubCursor != null,
      fallback:
          archive.embeddedMetadata ??
          ComicMetaData(title: fallbackTitle, author: '', tags: const []),
    );
    if (sidecar != null) {
      final reader = _state.epubReaders[archive.epubCursor ?? archive];
      archive = archive.withMetadata(sidecar);
      if (reader != null) {
        _state.epubReaders[archive.epubCursor ?? archive] = reader;
      }
    }
    var metadataPresent = sidecarPresent || archive.embeddedMetadata != null;
    var status = metadataPresent
        ? 'notNeeded'
        : (previousSnapshot?.metadataScrapeStatus ?? 'pending');
    var scraperVersion = metadataPresent
        ? ''
        : (previousSnapshot?.metadataScraperVersion ?? '');
    int? attemptedAt = previousSnapshot?.metadataScrapeAttemptedAt;
    int? retryAt = previousSnapshot?.metadataScrapeRetryAt;
    String? error = previousSnapshot?.metadataScrapeError;
    if (scrapeMetadata &&
        forceMetadataScrape &&
        !summaryOnly &&
        !archive.requiresFullDownload &&
        _metadata._shouldAttemptMetadataScrape(
          previousSnapshot:
              previousSnapshot?.metadataFilePresent == true && !metadataPresent
              ? null
              : previousSnapshot,
          metadataFilePresent: metadataPresent,
          scraperVersion: RemoteLibrarySource._metadataScraperVersion,
          now: RemoteLibrarySource.metadataNowProvider(),
          automaticScrapingEnabled: RemoteLibrarySource._canScrapeMetadata,
          forceMetadataScrape: forceMetadataScrape,
        )) {
      final archiveDirectoryName = _directoryName(target.directory);
      final authors = _metadata._metadataAuthors([
        archive.embeddedMetadata?.author,
        archive.metadata?.author,
      ]);
      final scraped = await _metadata._scrapeMissingMetadata(
        config,
        id,
        target.directory,
        pageCount: archive.pageCount,
        fileName: target.fileName,
        input: RemoteLibraryMetadataInput(
          title: fallbackTitle,
          directoryTitle: archiveDirectoryName.isEmpty
              ? null
              : archiveDirectoryName,
          fileNames: _archiveMetadataFileNames(archive).toSet(),
          authors: authors,
        ),
        syncRun: syncRun,
        forceMetadataScrape: forceMetadataScrape,
      );
      if (scraped.metadata != null) {
        archive = archive.withMetadata(scraped.metadata);
      }
      metadataPresent = scraped.filePresent;
      status = scraped.status;
      scraperVersion = RemoteLibrarySource._metadataScraperVersion;
      attemptedAt = scraped.attemptedAt;
      retryAt = scraped.retryAt;
      error = scraped.error;
    }
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    _metadata._ensureMetadataContextActive();
    final meta = archive.metadata;
    final cover = _findCoverPath(
      config,
      (directory: target.directory, prefix: _directoryName(path)),
      siblings,
      preferredCover: preferredCover ?? previousSnapshot?.cover,
    );
    return _RemoteComicSnapshot(
      archive: archive,
      title: archive.title == target.title && !sidecarPresent
          ? fallbackTitle
          : archive.title,
      author: meta?.author ?? '',
      description: meta?.description ?? '',
      tags: meta?.tags ?? const [],
      cover: cover ?? (archive.requiresFullDownload ? '' : archive.imageKey()),
      chapters: archive.chapters,
      chaptersInspected: archive.isInspected || archive.requiresFullDownload,
      chapterImages: archive.chapterImages,
      metadataChapters: const {},
      rootImages: const [],
      bangumiSubjectId: meta?.bangumiSubjectId,
      metadataFilePresent: metadataPresent,
      metadataScrapeStatus: status,
      metadataScraperVersion: scraperVersion,
      metadataScrapeAttemptedAt: attemptedAt,
      metadataScrapeRetryAt: retryAt,
      metadataScrapeError: error,
    );
  }

  Future<Uint8List> _loadArchiveImage(String imageKey, CancelToken token) {
    if (RemoteReadContext.current.priority == RemoteReadPriority.cover) {
      return _withMissingCoverCache(
        imageKey,
        () => _readArchiveImage(imageKey, token),
      );
    }
    return _readArchiveImage(imageKey, token);
  }

  Future<Uint8List> _readArchiveImage(
    String imageKey,
    CancelToken token,
  ) async {
    final config = _config;
    late final RemoteArchiveComic archive;
    late final String comicId;
    RemoteComicVolume? volume;
    late final ({String path, String version, String? entry}) key;
    if (imageKey.startsWith(remoteComicWorkImagePrefix)) {
      final workKey = RemoteComicWork.parseImageKey(imageKey);
      final snapshot = await _loadSnapshot(
        config,
        workKey.work,
        cancelToken: token,
      );
      comicId = workKey.work;
      volume = snapshot.work!.volume(workKey.volume);
      archive = await _loadWorkVolume(
        config,
        snapshot,
        workKey.volume,
        cancelToken: token,
      );
      key = RemoteArchiveComic.parseImageKey(
        workKey.image ?? archive.imageKey(),
      )!;
    } else {
      key = RemoteArchiveComic.parseImageKey(imageKey)!;
      final path = key.path;
      final anchor = config.legacyAnchor ?? config.remotePath;
      final id = config.remoteLibrary != null && config.legacyAnchor == null
          ? path
          : path.startsWith(anchor)
          ? path.substring(anchor.length)
          : path;
      comicId = id;
      final snapshot = await _loadSnapshot(config, id, cancelToken: token);
      final indexed = snapshot.archive;
      if (indexed == null) {
        throw const FormatException('Remote archive is unavailable');
      }
      archive = indexed;
    }
    if (token.isCancelled) throw token.cancelError!;
    if (archive.requiresFullDownload) {
      throw const RemotePdfFullDownloadRequired();
    }
    if (!archive.readable ||
        (key.entry != null && key.version != archive.version)) {
      throw const FormatException(
        'Remote archive changed. Refresh the comic library',
      );
    }
    final entryName = key.entry ?? archive.coverEntry;
    final state = _state;
    if (state.disposed) throw StateError('Remote Library is closed');
    state.archiveTokens.add(token);
    try {
      final reader = _archiveReader(config, archive);
      final priority = RemoteReadContext.current.priority;
      final reading =
          priority == RemoteReadPriority.foreground ||
              priority == RemoteReadPriority.preload
          ? state.reading[comicId]?.file(this, config, archive, reader)
          : null;
      // 非阅读器的独立渲染和封面只按需取原范围，不占用连续传输队列。
      Future<Uint8List> read(int offset, int length) => reading == null
          ? reader.read(offset, length, cancelToken: token)
          : reading.read(offset, length, token);
      if (archive.isPdf) {
        final match = RegExp(
          r'^pdf:([1-9][0-9]*)$',
        ).firstMatch(entryName ?? '');
        final page = int.tryParse(match?.group(1) ?? '');
        if (page == null || page > archive.pdfPageCount!) {
          throw const FormatException('PDF page is missing');
        }
        return await RemotePdfReader.renderPage(
          size: archive.size,
          read: read,
          sourceName: 'remote-pdf:${archive.version}',
          pageNumber: page,
          expectedPageCount: archive.pdfPageCount,
          cancelToken: token,
        );
      }
      final entry = archive.index!.entries.firstWhereOrNull(
        (entry) => entry.name == entryName,
      );
      if (entry == null) {
        throw const FormatException('Archive image entry is missing');
      }
      return await archive.index!.readEntry(
        entry,
        read,
        prefetch: reading == null,
      );
    } on RemoteStorageException catch (error) {
      if (error.code == 'remote_file_changed' &&
          comicFileExtension(archive.path) == 'epub') {
        await _invalidateEpub(config, comicId, archive, volume);
      }
      rethrow;
    } finally {
      state.archiveTokens.remove(token);
    }
  }

  Future<_RemoteComicSnapshot> _buildSnapshot(
    RemoteLibraryConfig config,
    String id, {
    List<RemoteLibraryEntry>? rootEntries,
    Map<String, List<RemoteLibraryEntry>>? childEntries,
    _RemoteComicSnapshot? previousSnapshot,
    bool summaryOnly = false,
    bool forceMetadataScrape = false,
    String? preferredCover,
    _RemoteLibrarySyncRun? syncRun,
  }) async {
    final comicPath = config.childDirectoryPath(id);
    final entries = List<RemoteLibraryEntry>.from(
      rootEntries ?? await _readSnapshotDirectory(config, comicPath, syncRun),
    );
    if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
    final rootImages = _imageEntries(
      entries,
    ).where((entry) => !isComicCoverFileName(entry.name)).toList();
    final directories =
        entries
            .where((entry) => entry.isDirectory)
            .where((entry) => !_isIgnoredEntry(entry.name))
            .toList()
          ..sort((a, b) => compareComicFileNames(a.name, b.name));
    var metadataFilePresent = _hasMetadataFile(entries);
    var metadataScrapeStatus = metadataFilePresent
        ? 'notNeeded'
        : (previousSnapshot?.metadataScrapeStatus ?? 'pending');
    var metadataScraperVersion = metadataFilePresent
        ? ''
        : (previousSnapshot?.metadataScraperVersion ?? '');
    int? metadataScrapeAttemptedAt =
        previousSnapshot?.metadataScrapeAttemptedAt;
    int? metadataScrapeRetryAt = previousSnapshot?.metadataScrapeRetryAt;
    String? metadataScrapeError = previousSnapshot?.metadataScrapeError;
    var metadata = await _metadata._readMetadata(
      config,
      comicPath,
      entries,
      pageCount: directories.isEmpty ? rootImages.length : null,
    );
    if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);

    final inspectedChapterEntries = <String, List<RemoteLibraryEntry>>{
      ...?childEntries,
    };

    final metadataChapters = <String, ComicChapter>{};
    final chapterMap = <String, String>{};
    var chaptersInspected = true;
    var coverPath = _findCoverPath(
      config,
      (directory: comicPath, prefix: null),
      entries,
      preferredCover: preferredCover ?? previousSnapshot?.cover,
    );
    if (rootImages.isNotEmpty) {
      coverPath ??= config.childFilePath(comicPath, rootImages.first.name);
    }
    if (directories.isNotEmpty) {
      for (final directory in directories) {
        var chapterEntries = inspectedChapterEntries[directory.name];
        if (chapterEntries == null) {
          if (summaryOnly && coverPath != null) {
            chaptersInspected = false;
            continue;
          }
          final chapterPath = config.childDirectoryPathFrom(
            comicPath,
            directory.name,
          );
          try {
            chapterEntries = List<RemoteLibraryEntry>.from(
              summaryOnly && syncRun == null
                  ? await _metadata.readCoverDirectory(config, chapterPath)
                  : await _readSnapshotDirectory(config, chapterPath, syncRun),
            );
            if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
            inspectedChapterEntries[directory.name] = chapterEntries;
          } on _RemoteSynchronizationObsoleteException {
            rethrow;
          } catch (e) {
            if (syncRun != null) rethrow;
            Log.warning(
              'Remote Library',
              'Failed to inspect chapter directory at $chapterPath: $e',
            );
          }
        }
        final hasReadablePages =
            chapterEntries != null &&
            _imageEntries(
              chapterEntries,
            ).any((entry) => !isComicCoverFileName(entry.name));
        if (hasReadablePages) {
          chapterMap[directory.name] = directory.name;
          if (coverPath == null) {
            final coverEntry =
                _findNamedCover(chapterEntries) ??
                _imageEntries(
                  chapterEntries,
                ).firstWhere((entry) => !isComicCoverFileName(entry.name));
            coverPath = config.childFilePath(
              config.childDirectoryPathFrom(comicPath, directory.name),
              coverEntry.name,
            );
          }
        }
      }
      if (rootImages.isNotEmpty) {
        chapterMap[rootChapterId] = rootChapterTitle;
      }
    }

    final shouldScrape =
        forceMetadataScrape &&
        chaptersInspected &&
        _metadata._shouldAttemptMetadataScrape(
          previousSnapshot: previousSnapshot,
          metadataFilePresent: metadataFilePresent,
          scraperVersion: RemoteLibrarySource._metadataScraperVersion,
          now: RemoteLibrarySource.metadataNowProvider(),
          automaticScrapingEnabled: RemoteLibrarySource._canScrapeMetadata,
          forceMetadataScrape: forceMetadataScrape,
        );
    if (shouldScrape) {
      if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
      final dirName = _directoryName(id);
      final fileNames = <String>{
        for (final entry in entries)
          if (!entry.isDirectory && !_isIgnoredEntry(entry.name)) entry.name,
        for (final dir in directories) dir.name,
        for (final chapterEntries in inspectedChapterEntries.values)
          for (final entry in chapterEntries)
            if (!entry.isDirectory && !_isIgnoredEntry(entry.name)) entry.name,
      }.toList(growable: false);
      final authors = _metadata._metadataAuthors([
        previousSnapshot?.author,
        metadata?.author,
      ]);
      final scraped = await _metadata._scrapeMissingMetadata(
        config,
        id,
        comicPath,
        pageCount: directories.isEmpty ? rootImages.length : null,
        input: RemoteLibraryMetadataInput(
          title: dirName,
          directoryTitle: dirName.isEmpty ? null : dirName,
          fileNames: fileNames,
          authors: authors,
        ),
        syncRun: syncRun,
        forceMetadataScrape: forceMetadataScrape,
      );
      if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
      metadata = scraped.metadata ?? metadata;
      metadataFilePresent = scraped.filePresent;
      metadataScrapeStatus = scraped.status;
      metadataScraperVersion = RemoteLibrarySource._metadataScraperVersion;
      metadataScrapeAttemptedAt = scraped.attemptedAt;
      metadataScrapeRetryAt = scraped.retryAt;
      metadataScrapeError = scraped.error;
    }

    if (directories.isEmpty && metadata?.chapters?.isNotEmpty == true) {
      for (var index = 0; index < metadata!.chapters!.length; index++) {
        final chapter = metadata.chapters![index];
        final chapterId = '$_metadataChapterPrefix$index';
        metadataChapters[chapterId] = chapter;
        chapterMap[chapterId] = chapter.title;
      }
    } else if (directories.isEmpty && rootImages.isNotEmpty) {
      chapterMap[rootChapterId] = rootChapterTitle;
    }
    if (chapterMap.isEmpty && chaptersInspected) {
      throw const FormatException(
        'No images found in the remote comic directory',
      );
    }

    final metadataTitle = metadata?.title.trim() ?? '';
    return _RemoteComicSnapshot(
      title: metadataTitle.isEmpty ? _directoryName(id) : metadataTitle,
      author: metadata?.author ?? '',
      tags: metadata?.tags ?? const [],
      description: metadata?.description ?? '',
      cover: coverPath ?? '',
      chapters: chapterMap,
      chaptersInspected: chaptersInspected,
      chapterImages: {
        for (final entry in inspectedChapterEntries.entries)
          if (chapterMap.containsKey(entry.key))
            entry.key: _imageEntries(entry.value)
                .where((image) => !isComicCoverFileName(image.name))
                .map((image) => image.name)
                .toList(),
      },
      metadataChapters: metadataChapters,
      rootImages: rootImages,
      bangumiSubjectId: metadata?.bangumiSubjectId,
      metadataFilePresent: metadataFilePresent,
      metadataScrapeStatus: metadataScrapeStatus,
      metadataScraperVersion: metadataScraperVersion,
      metadataScrapeAttemptedAt: metadataScrapeAttemptedAt,
      metadataScrapeRetryAt: metadataScrapeRetryAt,
      metadataScrapeError: metadataScrapeError,
    );
  }

  Future<T> _withMissingCoverCache<T>(
    String imageKey,
    Future<T> Function() load,
  ) async {
    final state = _state;
    final missingCovers = state.missingCovers;
    final expiresAt = missingCovers[imageKey];
    if (expiresAt != null) {
      if (expiresAt.isAfter(DateTime.now())) {
        throw const RemoteStorageException(
          'Remote cover not found',
          code: 'not_found',
        );
      }
      missingCovers.remove(imageKey);
    }

    final generation = state.syncGeneration;
    try {
      return await load();
    } on RemoteStorageException catch (error) {
      if (error.isNotFound &&
          !state.disposed &&
          generation == state.syncGeneration) {
        final now = DateTime.now();
        missingCovers.removeWhere((_, expiresAt) => !expiresAt.isAfter(now));
        missingCovers[imageKey] = now.add(const Duration(seconds: 60));
      }
      rethrow;
    }
  }

  Future<RemoteLink> _resolveImageLink(
    RemoteLibraryConfig config,
    String imageKey,
  ) async {
    final scheduler = _archiveAccount(config).scheduler;
    Future<RemoteLink> link() => config.remoteStore!.link(imageKey);

    final lifetimeToken = _state.lifetimeToken;
    final downloadToken = RemoteReadContext.current.cancelToken;
    if (downloadToken == null || lifetimeToken.isCancelled) {
      return scheduler.run(link, cancelToken: lifetimeToken);
    }
    if (downloadToken.isCancelled) throw downloadToken.cancelError!;

    final token = CancelToken();
    final subscription = downloadToken.whenCancel.asStream().listen((error) {
      if (!token.isCancelled) token.cancel(error.error);
    });
    // 复用库关闭时的令牌清理，避免在库的生命周期令牌上逐次注册监听。
    _state.archiveTokens.add(token);
    try {
      return await scheduler.run(link, cancelToken: token);
    } finally {
      _state.archiveTokens.remove(token);
      await subscription.cancel();
    }
  }

  Future<Uint8List> _loadRemoteImage(
    RemoteLibraryConfig config,
    String path,
    RemoteLink link,
    CancelToken token,
  ) async {
    _state.archiveTokens.add(token);
    final scheduler = _archiveAccount(config).scheduler;
    try {
      return await scheduler.run(() async {
        _ensureActive();
        final dio = _storageDio;
        var refreshed = false;
        while (true) {
          try {
            final response = await dio.get<List<int>>(
              link.url,
              cancelToken: token,
              options: Options(
                headers: link.headers,
                responseType: ResponseType.bytes,
                extra: {'allowImageHttp3Fallback': true},
              ),
            );
            final bytes =
                response.data ?? (throw const FormatException('图片响应为空'));
            return Uint8List.fromList(bytes);
          } on DioException catch (error) {
            final status = error.response?.statusCode;
            if (status == 429) {
              final retryAfter = error.response?.headers['retry-after'];
              await scheduler.defer(
                retryAfter: retryAfter?.length == 1 ? retryAfter!.single : null,
              );
            }
            if ((status == 401 || status == 403) && !refreshed) {
              refreshed = true;
              link = await config.remoteStore!.link(path, refresh: true);
              continue;
            }
            rethrow;
          }
        }
      }, cancelToken: token);
    } finally {
      _state.archiveTokens.remove(token);
    }
  }

  Future<Map<String, dynamic>> getImageLoadingConfig(
    String imageKey,
    String comicId,
    String epId, {
    ComicImageLoadTarget? target,
  }) async {
    final config = _config;
    if (imageKey.startsWith(remoteArchiveImagePrefix) ||
        imageKey.startsWith(remoteComicWorkImagePrefix)) {
      Future<Uint8List> loadBytes(CancelToken token) {
        final priority = RemoteReadContext.current;
        return priority.run(() => _loadArchiveImage(imageKey, token));
      }

      return {'loadBytes': loadBytes};
    }
    if (config.remoteStore != null) {
      final link = await _resolveImageLink(config, imageKey);
      return {
        'url': link.url,
        'headers': link.headers,
        'loadBytes': (CancelToken token) =>
            _loadRemoteImage(config, imageKey, link, token),
      };
    }
    return {'url': config.fileUrl(imageKey), 'headers': config.authHeaders};
  }

  Future<Map<String, dynamic>> getThumbnailLoadingConfig(String imageKey) =>
      _withMissingCoverCache(imageKey, () async {
        final config = _config;
        if (imageKey.startsWith(remoteArchiveImagePrefix) ||
            imageKey.startsWith(remoteComicWorkImagePrefix)) {
          Future<Uint8List> loadBytes(CancelToken token) {
            final priority = RemoteReadContext.current;
            return priority.run(() => _loadArchiveImage(imageKey, token));
          }

          return {'loadBytes': loadBytes};
        }
        if (imageKey.startsWith('cover.')) {
          return {'headers': config.authHeaders};
        }
        if (config.remoteStore != null) {
          final link = await _resolveImageLink(config, imageKey);
          return {
            'url': link.url,
            'headers': link.headers,
            'loadBytes': (CancelToken token) => _withMissingCoverCache(
              imageKey,
              () => _loadRemoteImage(config, imageKey, link, token),
            ),
          };
        }
        return {'url': config.fileUrl(imageKey), 'headers': config.authHeaders};
      });
}

class RemoteLibraryEngines {
  RemoteLibraryEngines._();

  static final _bySourceKey = <String, RemoteLibraryEngine>{};

  static RemoteLibraryEngine? find(String sourceKey) => _bySourceKey[sourceKey];

  static RemoteLibraryEngine? forSearch(String sourceKey) =>
      find(sourceKey) ??
      (sourceKey == RemoteLibrarySource.sourceKey &&
              RemoteLibrarySource._legacyEngine._config.isValid
          ? RemoteLibrarySource._legacyEngine
          : null);

  static Future<void> refreshAll() async {
    for (final engine in _bySourceKey.values) {
      await engine.synchronize();
    }
  }

  static void checkAllAutomaticSync() {
    for (final engine in _bySourceKey.values) {
      engine.checkForAutomaticSync();
    }
  }

  static void initializeAllMetadataRetry() {
    for (final engine in _bySourceKey.values) {
      engine.initializeMetadataRetry();
    }
  }

  static void processAllCachedMetadata() {
    for (final engine in _bySourceKey.values) {
      unawaited(
        engine.processCachedMetadata().catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          Log.error('Remote Library metadata cache', error, stackTrace);
        }),
      );
    }
  }

  static final _closing = <Future<void>>{};

  static Future<void> cancelAll() async {
    final engines = _bySourceKey.values.toList();
    _bySourceKey.clear();
    await Future.wait([
      for (final engine in engines) engine.cancel(),
      ..._closing,
    ]);
  }

  static Future<void> close() async {
    await cancelAll();
    await RemoteLibrarySource._legacyEngine.cancel();
    await RemoteLibraryRepository.instance.close();
  }

  static void replace(RemoteLibraryEngine engine) {
    final old = _bySourceKey[engine.library.sourceKey];
    if (!identical(old, engine) && old != null) _close(old);
    _bySourceKey[engine.library.sourceKey] = engine;
  }

  static void remove(String sourceKey) {
    final engine = _bySourceKey.remove(sourceKey);
    if (engine != null) _close(engine);
  }

  static void _close(RemoteLibraryEngine engine) {
    final closing = engine.cancel();
    _closing.add(closing);
    unawaited(closing.whenComplete(() => _closing.remove(closing)));
  }
}

List<RemoteLibraryEntry> _sortedDirectories(List<RemoteLibraryEntry> entries) {
  return entries
      .where((entry) => entry.isDirectory)
      .where((entry) => !_isIgnoredEntry(entry.name))
      .toList()
    ..sort((a, b) => compareComicFileNames(a.name, b.name));
}

bool _hasMetadataFile(
  List<RemoteLibraryEntry> entries, {
  String fileName = _metadataFileName,
}) {
  return entries.any(
    (entry) =>
        !entry.isDirectory &&
        entry.name.toLowerCase() == fileName.toLowerCase(),
  );
}

String _joinRelativeDirectoryPath(String parent, String name) {
  return parent.isEmpty ? name : '$parent/$name';
}

String _directoryName(String id) {
  final normalized = id.endsWith('/') ? id.substring(0, id.length - 1) : id;
  final separator = normalized.lastIndexOf('/');
  return separator < 0 ? normalized : normalized.substring(separator + 1);
}

List<RemoteLibraryEntry> _imageEntries(List<RemoteLibraryEntry> entries) {
  return sortedComicImageEntries(
    entries.where((entry) => !entry.isDirectory),
    nameOf: (entry) => entry.name,
  );
}

RemoteLibraryEntry? _findNamedCover(List<RemoteLibraryEntry> entries) {
  return findMatchingComicCover(
    _imageEntries(entries),
    nameOf: (entry) => entry.name,
  );
}

List<RemoteLibraryEntry> _matchingCoverEntries(
  List<RemoteLibraryEntry> entries,
  String? prefix,
) => findMatchingComicCovers(
  entries.where(
    (entry) =>
        !entry.isDirectory &&
        !entry.name.contains('/') &&
        !entry.name.contains(r'\'),
  ),
  nameOf: (entry) => entry.name,
  prefix: prefix,
)..sort((a, b) => compareComicFileNames(a.name, b.name));

String? _findCoverPath(
  RemoteLibraryConfig config,
  ({String directory, String? prefix}) target,
  List<RemoteLibraryEntry> entries, {
  String? preferredCover,
}) {
  final covers = _matchingCoverEntries(entries, target.prefix);
  if (covers.isEmpty) return null;
  var cover = covers.first;
  if (preferredCover != null && preferredCover.startsWith(target.directory)) {
    final name = preferredCover.substring(target.directory.length);
    cover =
        covers.where((entry) => entry.name == name).firstOrNull ??
        covers
            .where((entry) => entry.name.toLowerCase() == name.toLowerCase())
            .firstOrNull ??
        cover;
  }
  return config.childFilePath(target.directory, cover.name);
}

bool _isIgnoredEntry(String name) {
  return isIgnoredComicStorageEntry(name) || isComicArchiveFileName(name);
}

Iterable<String> _archiveMetadataFileNames(RemoteArchiveComic archive) sync* {
  yield _directoryName(archive.path);
  for (final entry in archive.index?.entries ?? const <RemoteZipEntry>[]) {
    if (!entry.isDirectory && !entry.name.split('/').any(_isIgnoredEntry)) {
      yield _directoryName(entry.name);
    }
  }
  for (final page in archive.epubPages ?? const <String>[]) {
    if (!page.split('/').any(_isIgnoredEntry)) yield _directoryName(page);
  }
}
