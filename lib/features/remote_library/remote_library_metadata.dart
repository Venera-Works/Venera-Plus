part of 'remote_library_engine.dart';

class _RemoteLibraryMetadataPipeline {
  _RemoteLibraryMetadataPipeline(this._engine);
  final RemoteLibraryEngine _engine;
  final metadataPendingVersion = ValueNotifier<int>(0);
  final _metadataWriteTails = <String, Future<void>>{};
  int _metadataPayloadSequence = 0;
  Timer? _metadataRetryTimer;
  final _completions =
      <({int generation, String comicId}), Future<void> Function()>{};
  final _coverPriority = <({int generation, String comicId})>{};
  final _startedCompletions = <String>{};
  final _coverDirectoryReads = <String, Future<List<RemoteLibraryEntry>>>{};
  final _scrapes = <String, Future<void> Function()>{};
  final _scrapeScopes = <String, RequestScope>{};
  final _discoveryPauses = <_RemoteLibrarySyncRun>{};
  final _active = <Future<void>>{};
  final _operations = <Future<void>>{};
  final _pendingSnapshots =
      <
        String,
        ({
          RemoteLibraryConfig config,
          RemoteLibraryCachedComic comic,
          _RemoteLibrarySyncRun run,
        })
      >{};
  Future<void> _snapshotWriteTail = Future<void>.value();
  Timer? _snapshotTimer;
  final _completionWorkers = <int>[];
  Completer<void>? _completionsDrained;
  int _scrapeWorkers = 0;
  int? _snapshotGeneration;

  int get pendingCompletionCount =>
      _completions.length + _completionWorkers.length;

  bool _hasCompletions(int generation) =>
      _completionWorkers.contains(generation) ||
      _completions.keys.any((key) => key.generation == generation);

  void _releaseCompletionWaiters() {
    _completionsDrained?.complete();
    _completionsDrained = null;
  }

  void discardObsoleteTasks(int generation) {
    _completions.removeWhere((key, _) => key.generation != generation);
    _coverPriority.clear();
    _startedCompletions.clear();
    _coverDirectoryReads.clear();
    _discoveryPauses.removeWhere((run) => run.generation != generation);
    _releaseCompletionWaiters();
    final prefix = '$generation:';
    _scrapes.removeWhere((key, _) => !key.startsWith(prefix));
    for (final entry in _scrapeScopes.entries) {
      if (!entry.key.startsWith(prefix)) {
        entry.value.cancel(const _RemoteSynchronizationObsoleteException());
      }
    }
  }

  void pauseDuringDiscovery(_RemoteLibrarySyncRun run) {
    _discoveryPauses.add(run);
  }

  void resumeAfterDiscovery(_RemoteLibrarySyncRun run) {
    _discoveryPauses.remove(run);
    if (_engine._isSynchronizationCurrent(run)) {
      _enqueueCachedCovers(_engine._config);
    }
    _pump();
  }

  void prioritizeCovers(
    RemoteLibraryConfig config,
    List<RemoteLibraryCachedComic> rows,
    int generation,
  ) {
    if (!_engine._captureMetadataContext(config, generation)()) return;
    _coverPriority.clear();
    for (final row in rows) {
      if (row.cover.isNotEmpty ||
          row.isReady ||
          _startedCompletions.contains(row.id)) {
        continue;
      }
      _coverPriority.add((generation: generation, comicId: row.id));
    }
    // 发现期间等待扫描提供目录内容，避免为同一作品重新列目录。
    if (_engine._state.syncRun == null) _enqueueCachedCovers(config);
    _pump();
  }

  void _enqueueCachedCovers(RemoteLibraryConfig config) {
    if (_coverPriority.isEmpty) return;
    // 中断扫描后，磁盘可能只有摘要，当前队列里没有对应任务。
    for (final key in _coverPriority) {
      if (_completions.containsKey(key)) continue;
      final id = key.comicId;
      final isCurrent = _engine._captureMetadataContext(config, key.generation);
      _completions[key] = () async {
        if (!isCurrent()) return;
        final snapshot = await _engine._loadSnapshot(
          config,
          id,
          summaryOnly: true,
          background: true,
        );
        if (!isCurrent()) return;
        _engine._notifyMetadataSubject(config, id, snapshot.bangumiSubjectId);
        if (snapshot.cover.isNotEmpty) _engine._notifyContent();
      };
    }
    _engine._updateSyncActivity();
  }

  Future<List<RemoteLibraryEntry>> readCoverDirectory(
    RemoteLibraryConfig config,
    String directory,
  ) {
    Future<List<RemoteLibraryEntry>> load() async {
      // 根目录刚刚读取失败时，旧摘要只使用本地目录，避免逐本重复访问故障网盘。
      if (_engine._state.failedRoots.keys.any(directory.startsWith)) {
        final cached = await _engine._readCachedDirectories(config, [
          directory,
        ]);
        return cached[directory] ??
            (throw const _RemoteSynchronizationObsoleteException());
      }
      return _engine._readDirectory(config, directory, useCache: true);
    }

    final key = jsonEncode([config.cacheKey, directory]);
    return _coverDirectoryReads.putIfAbsent(key, () {
      late final Future<List<RemoteLibraryEntry>> read;
      read = load().whenComplete(() {
        if (identical(_coverDirectoryReads[key], read)) {
          _coverDirectoryReads.remove(key);
        }
      });
      return read;
    });
  }

  void enqueueCompletion(
    RemoteLibraryConfig config,
    _RemoteDiscoveredDirectory comic,
    RemoteLibraryRemoteDirectory directory,
    _RemoteLibrarySyncRun run,
  ) {
    if (!_engine._isSynchronizationCurrent(run) ||
        _startedCompletions.contains(directory.id)) {
      return;
    }
    final key = (generation: run.generation, comicId: directory.id);
    _completions[key] = () async {
      _engine._throwIfSynchronizationObsolete(run);
      final snapshot = await _engine._loadSnapshot(
        config,
        directory.id,
        forceRefresh: true,
        summaryOnly: comic.archiveFile != null,
        background: true,
        remoteDirectory: directory,
        archiveFile: comic.archiveFile,
        work: comic.work,
        rootEntries: comic.entries,
        childEntries: comic.childEntries,
        syncRun: run,
      );
      _engine._throwIfSynchronizationObsolete(run);
      _engine._notifyMetadataSubject(
        config,
        directory.id,
        snapshot.bangumiSubjectId,
      );
      enqueueScrape(config, directory.id, snapshot: snapshot, run: run);
    };
    _engine._updateSyncActivity();
    _pump();
  }

  Future<void> processCachedMetadata() => _track(_processCachedMetadata());

  Future<void> _processCachedMetadata() async {
    final config = _engine._config;
    final generation = _engine._state.syncGeneration;
    final isCurrent = _engine._captureMetadataContext(config, generation);
    final canBind = RemoteLibrarySource._metadataSubjectHandler != null;
    if (!isCurrent() || (!canBind && !RemoteLibrarySource._canScrapeMetadata)) {
      return;
    }
    // 等当前扫描发布根目录成员，并把补全后的快照写入数据库。
    if (_engine._state.syncRun case final run?) {
      await run.complete;
      if (!isCurrent()) return;
    }
    if (_hasCompletions(generation)) {
      await (_completionsDrained ??= Completer<void>()).future;
      if (!isCurrent()) return;
    }
    await flushSnapshots();
    if (!isCurrent()) return;
    final cachedVersions = await _engine._cache.versions(
      config.cacheKey,
      roots: config.remoteLibrary?.directories,
    );
    if (!isCurrent()) return;
    final now = RemoteLibrarySource.metadataNowProvider();
    for (final entry in cachedVersions.values) {
      if (!isCurrent()) return;
      if (!entry.isReady) continue;
      final id = entry.id;
      final subjectId = switch (entry.snapshot?['bangumiSubjectId']) {
        final int value when canBind && value > 0 => value,
        _ => null,
      };
      final shouldScrape =
          RemoteLibrarySource._canScrapeMetadata &&
          entry.shouldRetryMetadataScrape(
            scraperVersion: RemoteLibrarySource._metadataScraperVersion,
            now: now,
          );
      if (subjectId != null) {
        _engine._notifyMetadataSubject(config, id, subjectId);
      }
      if (shouldScrape && isCurrent()) enqueueScrape(config, id);
    }
  }

  bool _canScrapeSnapshot(_RemoteComicSnapshot snapshot) =>
      snapshot.archive?.requiresFullDownload != true &&
      _shouldAttemptMetadataScrape(
        previousSnapshot: snapshot,
        metadataFilePresent: snapshot.metadataFilePresent,
        scraperVersion: RemoteLibrarySource._metadataScraperVersion,
        now: RemoteLibrarySource.metadataNowProvider(),
        automaticScrapingEnabled: RemoteLibrarySource._canScrapeMetadata,
      );

  void enqueueScrape(
    RemoteLibraryConfig config,
    String id, {
    _RemoteComicSnapshot? snapshot,
    _RemoteLibrarySyncRun? run,
  }) {
    // 补全快照时扫描可能已经结束，按任务所属的扫描批次判断。
    if (run?.allowMetadataScrape == false) return;
    final generation = run?.generation ?? _engine._state.syncGeneration;
    final contextIsCurrent = _engine._captureMetadataContext(
      config,
      generation,
    );
    if (!contextIsCurrent() ||
        !RemoteLibrarySource._canScrapeMetadata ||
        (snapshot != null && !_canScrapeSnapshot(snapshot))) {
      return;
    }
    final key = '$generation:$id';
    if (_scrapes.containsKey(key) || _scrapeScopes.containsKey(key)) return;
    _scrapes[key] = () async {
      final scope = RequestScope();
      _scrapeScopes[key] = scope;
      bool isCurrent() => !scope.isCancelled && contextIsCurrent();
      try {
        if (!isCurrent() || !RemoteLibrarySource._canScrapeMetadata) return;
        if (run != null) _engine._throwIfSynchronizationObsolete(run);
        final memoryKey = jsonEncode([config.cacheKey, id]);
        RemoteLibraryCachedComic? cached;
        if (!_engine._snapshotCache.containsKey(memoryKey)) {
          cached = await _engine._cache.find(config.cacheKey, id);
          if (!isCurrent()) return;
        }
        var snapshot =
            _engine._snapshotCache[memoryKey] ??
            (cached?.isReady == true
                ? _RemoteComicSnapshot.fromJson(cached!.snapshot!)
                : null);
        if (snapshot == null || !_canScrapeSnapshot(snapshot)) return;
        if (snapshot.work == null && snapshot.archive?.isInspected == false) {
          // 先写入扫描发布的摘要，再检查单本归档中的索引与元数据。
          await flushSnapshots();
          if (!isCurrent() || !RemoteLibrarySource._canScrapeMetadata) return;
          snapshot = await _engine._loadSnapshot(config, id, background: true);
          if (!isCurrent()) return;
          _engine._notifyMetadataSubject(config, id, snapshot.bangumiSubjectId);
          _engine._notifyContent();
          if (!_canScrapeSnapshot(snapshot)) return;
        }
        final target = _engine._metadataTarget(config, id);
        final work = snapshot.work;
        final archive = snapshot.archive;
        final result = await _scrapeMissingMetadata(
          config,
          id,
          target.directory,
          scope: scope,
          fileName: target.fileName,
          pageCount: snapshot.pageCount,
          input: RemoteLibraryMetadataInput(
            title: target.title,
            directoryTitle: _directoryName(target.directory),
            fileNames: {
              if (work != null)
                for (final volume in work.volumes)
                  ..._archiveMetadataFileNames(volume.archive)
              else if (archive != null)
                ..._archiveMetadataFileNames(archive)
              else ...[
                ...snapshot.chapterImages.keys,
                for (final image in snapshot.rootImages) image.name,
                for (final images in snapshot.chapterImages.values) ...images,
              ],
            },
            authors: _metadataAuthors([
              snapshot.author,
              archive?.embeddedMetadata?.author,
            ]),
          ),
          syncRun: run,
          expectedGeneration: generation,
        );
        if (!isCurrent()) return;
        // 刮削独立于章节加载，合并到此刻最新的快照，保住期间取得的卷索引。
        await flushSnapshots();
        if (!isCurrent()) return;
        await _engine._withSnapshotLock(id, () async {
          if (!isCurrent()) return;
          final cached = await _engine._cache.find(config.cacheKey, id);
          if (!isCurrent() || cached == null || !cached.isReady) return;
          final latest =
              _engine._snapshotCache[memoryKey] ??
              _RemoteComicSnapshot.fromJson(cached.snapshot!);
          if (latest.metadataFilePresent &&
              result.metadata == null &&
              !result.filePresent) {
            return;
          }
          final json = latest.toJson();
          json.addAll({
            'metadataFilePresent': result.filePresent,
            'metadataScrapeStatus': result.status,
            'metadataScraperVersion':
                RemoteLibrarySource._metadataScraperVersion,
            'metadataScrapeAttemptedAt': result.attemptedAt,
            'metadataScrapeRetryAt': result.retryAt,
            'metadataScrapeError': result.error,
          });
          if (result.metadata != null) {
            final metadata = result.metadata!;
            json.addAll({
              'title': metadata.title,
              'author': metadata.author,
              'tags': metadata.tags,
              'description': metadata.description,
              'bangumiSubjectId': metadata.bangumiSubjectId,
            });
            if (json['archive'] is Map) {
              json['archive'] = RemoteArchiveComic.fromJson(
                Map<String, dynamic>.from(json['archive'] as Map),
              ).withMetadata(metadata).toJson();
            }
            if (latest.rootImages.isNotEmpty &&
                latest.chapterImages.isEmpty &&
                metadata.chapters?.isNotEmpty == true) {
              json['chapters'] = {
                for (var i = 0; i < metadata.chapters!.length; i++)
                  '$_metadataChapterPrefix$i': metadata.chapters![i].title,
              };
              json['metadataChapters'] = {
                for (var i = 0; i < metadata.chapters!.length; i++)
                  '$_metadataChapterPrefix$i': metadata.chapters![i].toJson(),
              };
            }
          }
          final updated = _RemoteComicSnapshot.fromJson(
            json,
            retainedWork: latest.work,
            retainedArchive: latest.archive?.withMetadata(
              result.metadata ?? latest.archive?.metadata,
            ),
          );
          await _engine._cache.upsertSnapshots(config.cacheKey, [
            RemoteLibraryCachedComic(
              id: id,
              sortIndex: _engine._state.sortIndexes[id] ?? cached.sortIndex,
              title: updated.title,
              author: updated.author,
              tags: updated.tags,
              cover: updated.cover,
              snapshot: updated.toJson(),
              remoteETag: cached.remoteETag,
              remoteModifiedAt: cached.remoteModifiedAt,
            ),
          ]);
          if (!isCurrent()) return;
          _engine._snapshotCache[memoryKey] = updated;
          _engine._notifyMetadataSubject(config, id, updated.bangumiSubjectId);
          _engine._notifyContent();
        });
      } on RequestCancelled {
        // 手动刮削已接管同一作品。
      } finally {
        if (identical(_scrapeScopes[key], scope)) _scrapeScopes.remove(key);
        scope.dispose();
      }
    };
    _pump();
  }

  void _pump() {
    if (_engine._state.disposed) return;
    final discovering = _discoveryPauses.isNotEmpty;
    // 扫描期间仅给当前页缺封面的作品留一个后台任务，刮削仍等扫描结束。
    while (_completionWorkers.length < (discovering ? 1 : 2) &&
        _completions.isNotEmpty) {
      final priority = _coverPriority
          .where(_completions.containsKey)
          .firstOrNull;
      if (discovering && priority == null) return;
      final key = priority ?? _completions.keys.first;
      _coverPriority.remove(key);
      _startedCompletions.add(key.comicId);
      final action = _completions.remove(key)!;
      _completionWorkers.add(key.generation);
      _startWorker(action, completionGeneration: key.generation);
    }
    if (discovering) return;
    while (_scrapeWorkers < 2 && _scrapes.isNotEmpty) {
      final key = _scrapes.keys.first;
      final action = _scrapes.remove(key)!;
      _scrapeWorkers++;
      _startWorker(action);
    }
  }

  void _startWorker(
    Future<void> Function() action, {
    int? completionGeneration,
  }) {
    late final Future<void> task;
    task = RemoteReadContext(priority: RemoteReadPriority.background).run(
      () async {
        try {
          await action();
        } on _RemoteSynchronizationObsoleteException {
          // 新 generation 已接管这个作品。
        } on RemoteLibraryMetadataWriteRejectedException {
          // 引擎关闭后停止补全与写回。
        } catch (error, stackTrace) {
          if (!_engine._state.disposed) {
            Log.error('Remote Library metadata', error, stackTrace);
          }
        } finally {
          if (completionGeneration == null) {
            _scrapeWorkers--;
          } else {
            _completionWorkers.remove(completionGeneration);
            if (_completionsDrained != null &&
                !_hasCompletions(_engine._state.syncGeneration)) {
              _releaseCompletionWaiters();
            }
            _engine._updateSyncActivity();
          }
          _active.remove(task);
          _pump();
        }
      },
    );
    _active.add(task);
  }

  void bufferSnapshot(
    RemoteLibraryConfig config,
    RemoteLibraryCachedComic comic,
    _RemoteLibrarySyncRun run,
  ) {
    _engine._throwIfSynchronizationObsolete(run);
    _pendingSnapshots[comic.id] = (config: config, comic: comic, run: run);
    if (_snapshotGeneration != run.generation) {
      _snapshotGeneration = run.generation;
      unawaited(
        flushSnapshots().catchError((Object error, StackTrace stackTrace) {
          Log.error('Remote Library snapshot batch', error, stackTrace);
        }),
      );
    } else if (_pendingSnapshots.length >= 64) {
      unawaited(
        flushSnapshots().catchError((Object error, StackTrace stackTrace) {
          Log.error('Remote Library snapshot batch', error, stackTrace);
        }),
      );
    } else {
      _snapshotTimer ??= Timer(const Duration(milliseconds: 200), () {
        _snapshotTimer = null;
        unawaited(
          flushSnapshots().catchError((Object error, StackTrace stackTrace) {
            Log.error('Remote Library snapshot batch', error, stackTrace);
          }),
        );
      });
    }
  }

  Future<void> flushSnapshots() {
    _snapshotTimer?.cancel();
    _snapshotTimer = null;
    final rows = List.of(_pendingSnapshots.values);
    _pendingSnapshots.clear();
    final write = _snapshotWriteTail.then((_) async {
      if (rows.isEmpty || _engine._state.disposed) return;
      final current = rows
          .where(
            (row) =>
                _engine._isSynchronizationCurrent(row.run) &&
                !_engine._state.coversRefreshedDuringScan.contains(
                  row.comic.id,
                ),
          )
          .toList();
      if (current.isEmpty) return;
      final ids = current.map((row) => row.comic.id).toList()..sort();
      Future<void> writeLocked(int index) async {
        if (index < ids.length) {
          await _engine._withSnapshotLock(
            ids[index],
            () => writeLocked(index + 1),
          );
          return;
        }
        await _engine._cache.upsertSnapshots(current.first.config.cacheKey, [
          for (final row in current)
            RemoteLibraryCachedComic(
              id: row.comic.id,
              sortIndex:
                  _engine._state.sortIndexes[row.comic.id] ??
                  row.comic.sortIndex,
              title:
                  _engine
                      ._snapshotCache[jsonEncode([
                        row.config.cacheKey,
                        row.comic.id,
                      ])]
                      ?.title ??
                  row.comic.title,
              author:
                  _engine
                      ._snapshotCache[jsonEncode([
                        row.config.cacheKey,
                        row.comic.id,
                      ])]
                      ?.author ??
                  row.comic.author,
              tags:
                  _engine
                      ._snapshotCache[jsonEncode([
                        row.config.cacheKey,
                        row.comic.id,
                      ])]
                      ?.tags ??
                  row.comic.tags,
              cover:
                  _engine
                      ._snapshotCache[jsonEncode([
                        row.config.cacheKey,
                        row.comic.id,
                      ])]
                      ?.cover ??
                  row.comic.cover,
              snapshot:
                  _engine
                      ._snapshotCache[jsonEncode([
                        row.config.cacheKey,
                        row.comic.id,
                      ])]
                      ?.toJson() ??
                  row.comic.snapshot,
              remoteETag: row.comic.remoteETag,
              remoteModifiedAt: row.comic.remoteModifiedAt,
            ),
        ]);
      }

      await writeLocked(0);
      if (!_engine._state.disposed) _engine._notifyContent();
    });
    _snapshotWriteTail = write.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return write;
  }

  Future<T> _track<T>(Future<T> operation) {
    late final Future<void> done;
    done = operation
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() => _operations.remove(done));
    _operations.add(done);
    return operation;
  }

  Future<void> waitForIdle() async {
    while (_active.isNotEmpty || _operations.isNotEmpty) {
      await Future.wait([..._active, ..._operations]);
    }
    await flushSnapshots();
    await Future.wait(_metadataWriteTails.values.toList());
  }

  Future<void> cancel() async {
    _metadataRetryTimer?.cancel();
    _snapshotTimer?.cancel();
    _completions.clear();
    _coverPriority.clear();
    _startedCompletions.clear();
    _releaseCompletionWaiters();
    _scrapes.clear();
    _pendingSnapshots.clear();
    for (final scope in _scrapeScopes.values) {
      scope.cancel(const RemoteLibraryMetadataWriteRejectedException());
    }
    await waitForIdle();
  }

  String get _metadataPendingStorageKey =>
      _engine._config.configuredSourceKey == RemoteLibrarySource.sourceKey
      ? _metadataPendingKey
      : '$_metadataPendingKey:${_engine.libraryId}';
  List<RemoteLibraryMetadataPendingStatus> get metadataPendingStatuses =>
      _pendingMetadataWrites()
          .map((pending) => pending.status)
          .toList(growable: false);
  Future<Res<RemoteLibraryMetadataScrapeResult>> retryMetadataScrape(
    String id,
  ) => _track(_retryMetadataScrape(id));

  Future<Res<RemoteLibraryMetadataScrapeResult>> _retryMetadataScrape(
    String id,
  ) async {
    final config = _engine._config;
    if (!config.isValid) {
      return const Res.error('Invalid remote comic library configuration');
    }
    if (RemoteLibrarySource._metadataScraper == null) {
      return const Res.error('Metadata scraping is unavailable');
    }
    // 手动重试接管同一本书的后台查询，避免排队两次或取消后仍被旧结果写回。
    final key = '${_engine._state.syncGeneration}:$id';
    _scrapes.remove(key);
    _scrapeScopes[key]?.cancel();
    final scope = RequestScope(parent: RequestScope.current);
    _scrapeScopes[key] = scope;
    try {
      final snapshot = await _engine._loadSnapshot(
        config,
        id,
        forceRefresh: true,
        manualScrape: scope,
        cancelToken: scope.cancelToken,
      );
      scope.check();
      _engine._notifyMetadataSubject(config, id, snapshot.bangumiSubjectId);
      _engine._notifyContent();
      return switch (snapshot.metadataScrapeStatus) {
        'matched' => const Res(RemoteLibraryMetadataScrapeResult.matched),
        'noMatch' => const Res(RemoteLibraryMetadataScrapeResult.noMatch),
        'notNeeded' => const Res(RemoteLibraryMetadataScrapeResult.notNeeded),
        _ => Res.error(
          snapshot.metadataScrapeError ?? 'Metadata scraping is unavailable',
        ),
      };
    } catch (error) {
      return Res.error(error.toString());
    } finally {
      if (identical(_scrapeScopes[key], scope)) _scrapeScopes.remove(key);
      scope.dispose();
    }
  }

  int _nextMetadataPayloadSequence() {
    for (final pending in _pendingMetadataWrites()) {
      if (pending.sequence > _metadataPayloadSequence) {
        _metadataPayloadSequence = pending.sequence;
      }
    }
    return ++_metadataPayloadSequence;
  }

  Future<void> writeMetadata(
    String id,
    ComicMetaData metadata, {
    String? expectedLibraryId,
    int? expectedSubjectId,
  }) => _track(
    _writeMetadata(
      id,
      metadata,
      expectedLibraryId: expectedLibraryId,
      expectedSubjectId: expectedSubjectId,
    ),
  );

  Future<void> _writeMetadata(
    String id,
    ComicMetaData metadata, {
    String? expectedLibraryId,
    int? expectedSubjectId,
  }) async {
    final config = _engine._config;
    if (!config.isValid) {
      throw StateError('Invalid remote comic library configuration');
    }
    final pending = _RemotePendingMetadataWrite(
      libraryId: expectedLibraryId ?? config.libraryId,
      comicId: id,
      subjectId: expectedSubjectId ?? metadata.bangumiSubjectId,
      metadata: metadata,
      sequence: _nextMetadataPayloadSequence(),
    );
    try {
      await _writeMetadataNow(config, pending);
    } on RemoteLibraryMetadataWriteRejectedException {
      if (!_engine._state.disposed) {
        await _removePendingMetadataWrite(pending);
      }
      rethrow;
    } catch (error, stackTrace) {
      await _recordPendingMetadataWrite(pending, error);
      Error.throwWithStackTrace(error, stackTrace);
    }
    await _removePendingMetadataWrite(pending);
    await _refreshSnapshotAfterMetadataWrite(config, id);
  }

  Future<void> _writeMetadataNow(
    RemoteLibraryConfig config,
    _RemotePendingMetadataWrite pending,
  ) async {
    await _ensureMetadataWriteCurrent(config, pending);
    final target = _engine._metadataTarget(config, pending.comicId);
    final memoryKey = jsonEncode([config.cacheKey, pending.comicId]);
    final cached = await _engine._cache.find(config.cacheKey, pending.comicId);
    final archive = _engine._isArchiveId(pending.comicId)
        ? (_engine._snapshotCache[memoryKey]?.archive ??
              (cached?.isReady == true
                  ? _RemoteComicSnapshot.fromJson(cached!.snapshot!).archive
                  : null))
        : null;
    final pendingEpub =
        comicFileExtension(pending.comicId) == 'epub' &&
        archive?.isInspected != true;
    final embedded = archive?.embeddedMetadata?.toJson() ?? <String, dynamic>{};
    if (pendingEpub) embedded.remove('chapters');
    await _runMetadataWrite(config, pending.comicId, () async {
      for (var attempt = 0; attempt < _maxMetadataMergeAttempts; attempt++) {
        await _ensureMetadataWriteCurrent(config, pending);
        final entries = List<RemoteLibraryEntry>.from(
          await _engine._readDirectory(config, target.directory, refresh: true),
        );
        final pageCount = pending.comicId.startsWith(remoteComicWorkPrefix)
            ? null
            : _engine._isArchiveId(pending.comicId)
            ? archive?.pageCount
            : _metadataPageCount(entries);
        final metadataEntry = entries.firstWhereOrNull(
          (entry) =>
              !entry.isDirectory &&
              entry.name.toLowerCase() == target.fileName.toLowerCase(),
        );
        final metadataPath = config.childFilePath(
          target.directory,
          metadataEntry?.name ?? target.fileName,
        );
        try {
          if (metadataEntry == null) {
            final document = _mergeMetadataDocument(
              embedded,
              pending.metadata,
              pendingEpub: pendingEpub,
              fallbackTitle: target.title,
              pageCount: pageCount,
            );
            await _ensureMetadataWriteCurrent(config, pending);
            await _engine._writeText(
              config,
              metadataPath,
              _encodeMetadataDocument(document),
              createOnly: true,
            );
          } else {
            final current = await _engine._readText(config, metadataPath);
            final document = _mergeMetadataDocument(
              {...embedded, ..._decodeMetadataDocument(current.content)},
              pending.metadata,
              pendingEpub: pendingEpub,
              fallbackTitle: target.title,
              pageCount: pageCount,
            );
            final strongETag = _strongETag(current.eTag);
            if (strongETag == null && current.modifiedAt == null) {
              throw RemoteLibraryUnsupportedException(
                metadataPath,
                message:
                    'The WebDAV server returned no strong ETag or '
                    'Last-Modified validator for $metadataPath',
              );
            }
            await _ensureMetadataWriteCurrent(config, pending);
            await _engine._writeText(
              config,
              metadataPath,
              _encodeMetadataDocument(document),
              ifMatch: strongETag,
              ifUnmodifiedSince: strongETag == null ? current.modifiedAt : null,
            );
          }
          return;
        } on RemoteLibraryPreconditionFailedException {
          if (attempt + 1 >= _maxMetadataMergeAttempts) rethrow;
        }
      }
    });
  }

  String? _strongETag(String? eTag) {
    final candidate = eTag?.trim();
    if (candidate == null ||
        candidate.isEmpty ||
        candidate.toLowerCase().startsWith('w/')) {
      return null;
    }
    return candidate;
  }

  Future<void> _ensureMetadataWriteCurrent(
    RemoteLibraryConfig config,
    _RemotePendingMetadataWrite pending,
  ) async {
    _ensureMetadataContextActive();
    if (config.libraryId != pending.libraryId ||
        _engine._config.libraryId != pending.libraryId) {
      throw const RemoteLibraryMetadataWriteRejectedException();
    }
    final guard = RemoteLibrarySource._metadataWriteGuard;
    if (guard != null &&
        !await Future.sync(
          () => guard(pending.libraryId, pending.comicId, pending.subjectId),
        )) {
      throw const RemoteLibraryMetadataWriteRejectedException();
    }
  }

  void _ensureMetadataContextActive() {
    if (_engine._state.disposed) {
      throw const RemoteLibraryMetadataWriteRejectedException();
    }
  }

  Map<String, dynamic> _decodeMetadataDocument(String content) {
    final decoded = jsonDecode(content);
    if (decoded is! Map) {
      throw const FormatException('metadata.json must contain an object');
    }
    return Map<String, dynamic>.from(decoded);
  }

  Map<String, dynamic> _mergeMetadataDocument(
    Map<String, dynamic> current,
    ComicMetaData metadata, {
    required String fallbackTitle,
    required int? pageCount,
    required bool pendingEpub,
  }) {
    List<ComicChapter>? chapters = metadata.chapters;
    final currentChapters = current['chapters'];
    if (currentChapters == null) {
      if (current.containsKey('chapters')) chapters = null;
    } else if (currentChapters is List) {
      try {
        final parsed = currentChapters.map((chapter) {
          if (chapter is! Map) {
            throw const FormatException(
              'metadata.chapters entries must be objects',
            );
          }
          return ComicChapter.fromJson(Map<String, dynamic>.from(chapter));
        }).toList();
        final candidate = ComicMetaData(
          title: metadata.title,
          author: metadata.author,
          tags: metadata.tags,
          description: metadata.description,
          chapters: parsed,
          bangumiSubjectId: metadata.bangumiSubjectId,
        );
        candidate.validateChapterRanges(pageCount: pageCount);
        chapters = parsed;
      } on FormatException {
        // Preserve only a structurally valid chapter list. Other corrupt
        // metadata fields must not make valid ranges disappear on update.
      }
    }
    final currentSubjectId = current['bangumiSubjectId'];
    final merged = ComicMetaData(
      title: metadata.title.trim().isEmpty ? fallbackTitle : metadata.title,
      author: metadata.author,
      tags: metadata.tags,
      description: metadata.description,
      chapters: chapters,
      bangumiSubjectId:
          metadata.bangumiSubjectId ??
          (currentSubjectId is int && currentSubjectId > 0
              ? currentSubjectId
              : null),
    );
    merged.validateChapterRanges(pageCount: pageCount);
    final result = <String, dynamic>{...current, ...merged.toJson()};
    if (pendingEpub && !current.containsKey('chapters')) {
      result.remove('chapters');
    }
    if (merged.bangumiSubjectId == null) {
      result.remove('bangumiSubjectId');
    }
    return result;
  }

  Future<void> _refreshSnapshotAfterMetadataWrite(
    RemoteLibraryConfig config,
    String id,
  ) async {
    if (_engine._state.disposed) return;
    final memoryKey = jsonEncode([config.cacheKey, id]);
    final inFlight = _engine._snapshotInFlight[memoryKey];
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {}
    }
    _engine._snapshotCache.remove(memoryKey);
    try {
      if (_engine._state.disposed) return;
      await _engine._loadSnapshot(
        config,
        id,
        forceRefresh: true,
        summaryOnly: _engine._isArchiveId(id),
      );
      _engine._notifyContent();
    } catch (error, stackTrace) {
      Log.error('Remote Library metadata cache refresh', error, stackTrace);
    }
  }

  Future<
    ({
      ComicMetaData? metadata,
      bool filePresent,
      String status,
      int? attemptedAt,
      int? retryAt,
      String? error,
    })
  >
  _scrapeMissingMetadata(
    RemoteLibraryConfig config,
    String id,
    String comicPath, {
    required int? pageCount,
    String fileName = _metadataFileName,
    required RemoteLibraryMetadataInput input,
    required RequestScope scope,
    _RemoteLibrarySyncRun? syncRun,
    int? expectedGeneration,
  }) async {
    final generation = expectedGeneration ?? _engine._state.syncGeneration;
    final scanToken = _engine._state.scanToken;
    final isCurrent = _engine._captureMetadataContext(config, generation);
    void ensureCurrent() {
      scope.check();
      _ensureMetadataContextActive();
      if (!isCurrent()) {
        throw const _RemoteSynchronizationObsoleteException();
      }
      if (syncRun != null) _engine._throwIfSynchronizationObsolete(syncRun);
    }

    final scraper = RemoteLibrarySource._metadataScraper;
    if (scraper == null ||
        (!input.manual && !RemoteLibrarySource._canScrapeMetadata)) {
      return (
        metadata: null,
        filePresent: false,
        status: 'pending',
        attemptedAt: null,
        retryAt: null,
        error: null,
      );
    }
    final attemptedAt = RemoteLibrarySource.metadataNowProvider();
    var writing = false;
    try {
      ensureCurrent();
      final scraped = await Future.any([
        scope.run(() => scraper(input)),
        scanToken.whenCancel.then<ComicMetaData?>(
          (_) => throw const _RemoteSynchronizationObsoleteException(),
        ),
      ]);
      ensureCurrent();
      if (scraped == null) {
        return (
          metadata: null,
          filePresent: false,
          status: 'noMatch',
          attemptedAt: attemptedAt,
          retryAt: null,
          error: null,
        );
      }
      scraped.validateChapterRanges(pageCount: pageCount);
      return await _runMetadataWrite(config, id, () async {
        ensureCurrent();
        final latestEntries = List<RemoteLibraryEntry>.from(
          await _engine._readDirectory(
            config,
            comicPath,
            refresh: true,
            cancelToken: scope.cancelToken,
          ),
        );
        ensureCurrent();
        if (_hasMetadataFile(latestEntries, fileName: fileName)) {
          return (
            metadata: await _readMetadata(
              config,
              comicPath,
              latestEntries,
              fileName: fileName,
              cancelToken: scope.cancelToken,
              pageCount:
                  _engine._isArchiveId(id) ||
                      id.startsWith(remoteComicWorkPrefix)
                  ? pageCount
                  : _metadataPageCount(latestEntries),
            ),
            filePresent: true,
            status: 'notNeeded',
            attemptedAt: attemptedAt,
            retryAt: null,
            error: null,
          );
        }
        try {
          ensureCurrent();
          writing = true;
          await _engine._writeText(
            config,
            config.childFilePath(comicPath, fileName),
            _encodeMetadata(scraped),
            createOnly: true,
            expectedGeneration: generation,
            scrapeScope: scope,
          );
          ensureCurrent();
          return (
            metadata: scraped,
            filePresent: true,
            status: 'matched',
            attemptedAt: attemptedAt,
            retryAt: null,
            error: null,
          );
        } on RemoteLibraryPreconditionFailedException {
          writing = false;
          final refreshedEntries = List<RemoteLibraryEntry>.from(
            await _engine._readDirectory(
              config,
              comicPath,
              refresh: true,
              cancelToken: scope.cancelToken,
            ),
          );
          ensureCurrent();
          if (!_hasMetadataFile(refreshedEntries, fileName: fileName)) rethrow;
          return (
            metadata: await _readMetadata(
              config,
              comicPath,
              refreshedEntries,
              fileName: fileName,
              cancelToken: scope.cancelToken,
              pageCount:
                  _engine._isArchiveId(id) ||
                      id.startsWith(remoteComicWorkPrefix)
                  ? pageCount
                  : _metadataPageCount(refreshedEntries),
            ),
            filePresent: true,
            status: 'notNeeded',
            attemptedAt: attemptedAt,
            retryAt: null,
            error: null,
          );
        }
      });
    } on RequestCancelled {
      rethrow;
    } on _RemoteSynchronizationObsoleteException {
      rethrow;
    } on RemoteLibraryMetadataWriteRejectedException {
      rethrow;
    } catch (error) {
      scope.check();
      // 网盘返回中间文件路径时，先让用户核对结果，避免自动重试反复上传临时文件。
      final unconfirmed =
          error is RemoteLibraryException &&
          error.kind == RemoteLibraryFailureKind.unconfirmed;
      final message =
          error is RemoteStorageException && error.message == 'operation failed'
          ? writing
                ? 'Bangumi matched, but saving metadata failed. Check the cloud folder and write permissions.'
                : 'Bangumi matched, but the cloud folder could not be checked for existing metadata.'
          : error.toString();
      Log.warning(
        'Remote Library',
        'Failed to scrape metadata for $id: $message',
      );
      return (
        metadata: null,
        filePresent: false,
        status: unconfirmed ? 'unconfirmed' : 'failed',
        attemptedAt: attemptedAt,
        retryAt: unconfirmed
            ? null
            : attemptedAt + const Duration(minutes: 15).inMilliseconds,
        error: message,
      );
    }
  }

  Future<T> _runMetadataWrite<T>(
    RemoteLibraryConfig config,
    String id,
    Future<T> Function() action,
  ) async {
    final key = jsonEncode([config.cacheKey, id]);
    final previous = _metadataWriteTails[key];
    final done = Completer<void>();
    _metadataWriteTails[key] = done.future;
    try {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {}
      }
      _ensureMetadataContextActive();
      return await action();
    } finally {
      done.complete();
      if (identical(_metadataWriteTails[key], done.future)) {
        _metadataWriteTails.remove(key);
      }
    }
  }

  int? _metadataPageCount(List<RemoteLibraryEntry> entries) {
    if (entries.any(
      (entry) => entry.isDirectory && !_isIgnoredEntry(entry.name),
    )) {
      return null;
    }
    return _imageEntries(
      entries,
    ).where((entry) => !isComicCoverFileName(entry.name)).length;
  }

  List<String> _metadataAuthors(Iterable<String?> rawAuthors) {
    final result = <String>{};
    for (final raw in rawAuthors) {
      if (raw == null || raw.trim().isEmpty) continue;
      for (final part in raw.split(RegExp(r'[,，;；/、]'))) {
        final trimmed = part.trim();
        if (trimmed.isNotEmpty) {
          result.add(trimmed);
        }
      }
    }
    return result.toList(growable: false);
  }

  String _encodeMetadata(ComicMetaData metadata) =>
      _encodeMetadataDocument(metadata.toJson());

  String _encodeMetadataDocument(Map<String, dynamic> metadata) =>
      '${const JsonEncoder.withIndent('  ').convert(metadata)}\n';

  Future<ComicMetaData?> _readMetadata(
    RemoteLibraryConfig config,
    String comicPath,
    List<RemoteLibraryEntry> entries, {
    int? pageCount,
    String fileName = _metadataFileName,
    bool pendingEpub = false,
    ComicMetaData? fallback,
    CancelToken? cancelToken,
  }) async {
    final metadataEntry = entries.firstWhereOrNull(
      (entry) =>
          !entry.isDirectory &&
          entry.name.toLowerCase() == fileName.toLowerCase(),
    );
    if (metadataEntry == null) return null;

    final metadataPath = config.childFilePath(comicPath, metadataEntry.name);
    try {
      final file = await _engine._readText(
        config,
        metadataPath,
        cancelToken: cancelToken,
      );
      final fields = _decodeMetadataDocument(file.content);
      final metadata = ComicMetaData.fromJson({
        ...?fallback?.toJson(),
        ...fields,
        // 区分缺省（索引完成后继承导航章节）和旁车显式清空章节。
        if (pendingEpub &&
            fields.containsKey('chapters') &&
            fields['chapters'] == null)
          'chapters': const [],
      });
      metadata.validateChapterRanges(pageCount: pageCount);
      return metadata;
    } catch (error) {
      if (cancelToken?.isCancelled == true) rethrow;
      Log.warning(
        'Remote Library',
        'Ignoring invalid metadata at $metadataPath: $error',
      );
      return null;
    }
  }

  void initializeMetadataRetry() {
    unawaited(retryPendingMetadata());
  }

  Future<void> retryPendingMetadata({bool force = false}) => _track(
    RemoteReadContext(
      priority: RemoteReadPriority.background,
    ).run(() => _retryPendingMetadata(force: force)),
  );

  Future<void> _retryPendingMetadata({bool force = false}) async {
    if (_engine._state.disposed) return;
    _metadataRetryTimer?.cancel();
    _metadataRetryTimer = null;
    final config = _engine._config;
    if (!config.isValid) return;
    if (_engine._archiveAccount(config).scheduler.cooldownUntil != null) {
      _scheduleMetadataRetry();
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final pending in _pendingMetadataWrites()) {
      if (_engine._state.disposed) return;
      if (pending.libraryId != config.libraryId ||
          (!force &&
              (pending.attempts >= _maxMetadataRetryAttempts ||
                  pending.nextRetryAt == null ||
                  pending.nextRetryAt! > now))) {
        continue;
      }
      try {
        await _writeMetadataNow(config, pending);
        await _removePendingMetadataWrite(pending);
        await _refreshSnapshotAfterMetadataWrite(config, pending.comicId);
      } on RemoteLibraryMetadataWriteRejectedException {
        // 关闭时保留未写回记录，活动引擎的绑定失效仍需删除。
        if (_engine._state.disposed) return;
        await _removePendingMetadataWrite(pending);
      } catch (error) {
        if (_engine._state.disposed) return;
        await _recordPendingMetadataWrite(pending, error);
      }
    }
    if (!_engine._state.disposed) _scheduleMetadataRetry();
  }

  List<_RemotePendingMetadataWrite> _pendingMetadataWrites() {
    final raw = appdata.implicitData[_metadataPendingStorageKey];
    if (raw is! Map) return const [];
    final result = <_RemotePendingMetadataWrite>[];
    for (final value in raw.values) {
      if (value is! Map) continue;
      try {
        result.add(
          _RemotePendingMetadataWrite.fromJson(
            Map<String, dynamic>.from(value),
          ),
        );
      } catch (_) {
        continue;
      }
    }
    return result;
  }

  Future<void> _recordPendingMetadataWrite(
    _RemotePendingMetadataWrite pending,
    Object error,
  ) async {
    final failure = _metadataPendingFailure(error);
    final key = _pendingMetadataKey(pending.libraryId, pending.comicId);
    final raw = appdata.implicitData[_metadataPendingStorageKey];
    final entries = <String, dynamic>{
      if (raw is Map)
        for (final entry in raw.entries)
          if (entry.key is String) entry.key as String: entry.value,
    };
    final existingRaw = entries[key];
    _RemotePendingMetadataWrite? existing;
    if (existingRaw is Map) {
      try {
        existing = _RemotePendingMetadataWrite.fromJson(
          Map<String, dynamic>.from(existingRaw),
        );
      } catch (_) {}
    }
    if (existing != null && existing.sequence > pending.sequence) return;
    final attempts =
        (existing != null &&
            existing.sequence == pending.sequence &&
            existing.subjectId == pending.subjectId)
        ? existing.attempts + 1
        : pending.attempts + 1;
    final now = DateTime.now().millisecondsSinceEpoch;
    final shouldRetry =
        attempts < _maxMetadataRetryAttempts &&
        (failure == RemoteLibraryMetadataPendingFailure.transient ||
            failure == RemoteLibraryMetadataPendingFailure.conflict ||
            failure == RemoteLibraryMetadataPendingFailure.other);
    final retryDelay = Duration(minutes: 1 << (attempts - 1).clamp(0, 3));
    final updated = pending.copyWith(
      attempts: attempts,
      lastAttemptAt: now,
      nextRetryAt: shouldRetry ? now + retryDelay.inMilliseconds : null,
      failure: failure,
      errorMessage: error.toString(),
    );
    entries[key] = updated.toJson();
    appdata.implicitData[_metadataPendingStorageKey] = entries;
    await appdata.writeImplicitData();
    metadataPendingVersion.value++;
    _scheduleMetadataRetry();
  }

  Future<void> _removePendingMetadataWrite(
    _RemotePendingMetadataWrite pending,
  ) async {
    final raw = appdata.implicitData[_metadataPendingStorageKey];
    if (raw is! Map) return;
    final key = _pendingMetadataKey(pending.libraryId, pending.comicId);
    final current = raw[key];
    if (current is Map) {
      try {
        final stored = _RemotePendingMetadataWrite.fromJson(
          Map<String, dynamic>.from(current),
        );
        if (stored.sequence > pending.sequence) return;
      } catch (_) {}
    }
    final entries = <String, dynamic>{
      for (final entry in raw.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
    if (entries.remove(key) == null) return;
    appdata.implicitData[_metadataPendingStorageKey] = entries;
    await appdata.writeImplicitData();
    metadataPendingVersion.value++;
    _scheduleMetadataRetry();
  }

  RemoteLibraryMetadataPendingFailure _metadataPendingFailure(Object error) {
    if (error is RemoteLibraryException &&
        error.kind == RemoteLibraryFailureKind.unconfirmed) {
      return RemoteLibraryMetadataPendingFailure.unconfirmed;
    }
    if (error is RemoteLibraryAuthenticationException) {
      return RemoteLibraryMetadataPendingFailure.authentication;
    }
    if (error is RemoteLibraryTransientException) {
      return RemoteLibraryMetadataPendingFailure.transient;
    }
    if (error is RemoteLibraryUnsupportedException) {
      return RemoteLibraryMetadataPendingFailure.unsupported;
    }
    if (error is RemoteLibraryPreconditionFailedException) {
      return RemoteLibraryMetadataPendingFailure.conflict;
    }
    if (error is FormatException) {
      return RemoteLibraryMetadataPendingFailure.invalidMetadata;
    }
    return RemoteLibraryMetadataPendingFailure.other;
  }

  String _pendingMetadataKey(String libraryId, String comicId) =>
      jsonEncode([libraryId, comicId]);

  void _scheduleMetadataRetry() {
    _metadataRetryTimer?.cancel();
    _metadataRetryTimer = null;
    final libraryId = _engine._config.libraryId;
    final due = _pendingMetadataWrites()
        .where(
          (pending) =>
              pending.libraryId == libraryId &&
              pending.attempts < _maxMetadataRetryAttempts &&
              pending.nextRetryAt != null,
        )
        .map((pending) => pending.nextRetryAt!)
        .fold<int?>(null, (earliest, value) {
          return earliest == null || value < earliest ? value : earliest;
        });
    if (due == null) return;
    final cooldown = _engine
        ._archiveAccount(_engine._config)
        .scheduler
        .cooldownUntil;
    final retryAt = cooldown == null || cooldown.millisecondsSinceEpoch < due
        ? due
        : cooldown.millisecondsSinceEpoch;
    final delay = Duration(
      milliseconds: (retryAt - DateTime.now().millisecondsSinceEpoch).clamp(
        0,
        const Duration(days: 1).inMilliseconds,
      ),
    );
    _metadataRetryTimer = Timer(delay, () {
      _metadataRetryTimer = null;
      unawaited(retryPendingMetadata());
    });
  }

  bool _shouldAttemptMetadataScrape({
    required _RemoteComicSnapshot? previousSnapshot,
    required bool metadataFilePresent,
    required String scraperVersion,
    required int now,
    required bool automaticScrapingEnabled,
  }) {
    if (metadataFilePresent || !automaticScrapingEnabled) return false;
    if (previousSnapshot == null) return true;
    if (previousSnapshot.metadataScrapeStatus == 'unconfirmed') return false;
    if (previousSnapshot.metadataScraperVersion != scraperVersion) return true;

    switch (previousSnapshot.metadataScrapeStatus) {
      case 'pending':
        return true;
      case 'noMatch':
      case 'matched':
      case 'notNeeded':
        return false;
      case 'failed':
        final retryAt = previousSnapshot.metadataScrapeRetryAt;
        return retryAt == null || retryAt <= now;
      default:
        return true;
    }
  }
}
