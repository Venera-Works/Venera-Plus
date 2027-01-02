part of 'remote_library_engine.dart';

enum _ChildReadFailure { missing, transient }

/// 只读模拟的作品边界。保留原始路径供整理后匹配，避免用书名猜测阅读记录归属。
typedef OrganizationBook = ({
  String id,
  String title,
  String metadataPath,
  String? archive,
  List<RemoteComicVolume> volumes,
  List<String> images,
});

extension OrganizationDiscovery on RemoteLibraryEngine {
  /// 整理后只刷新索引和已有资料，不能在确认清单之外补写元数据。
  Future<Res<bool>> refreshAfterOrganization() =>
      _scanner.synchronize(force: true, deep: true, allowMetadataScrape: false);

  Future<List<OrganizationBook>> inspectOrganization(
    List<String> roots,
    Map<String, List<RemoteLibraryEntry>> tree,
  ) async {
    final result = <OrganizationBook>[];
    final ready = Future.value(const Res(true));
    final run = _RemoteLibrarySyncRun(
      configurationIdentity: _configurationIdentity(_config),
      generation: _state.syncGeneration,
      indexReady: ready,
      complete: ready,
      retrying: false,
    );
    for (final root in roots) {
      final parent = _config.directories.firstWhere(root.startsWith);
      final config = _configFor(parent);
      final entries = tree[root]!;
      final discovered = await _scanner._discoverComicDirectories(
        config,
        rootEntries: entries,
        syncRun: run,
        priorityDirectories: _sortedDirectories(entries),
        ordinaryDirectories: const [],
        useCache: false,
        wasIndexed: (_) => false,
        refresh: false,
        failedDirectories: {},
        retryPaths: const {},
        partialRoot: false,
        onDirectoryReused: (_) {},
        onPhaseChanged: (_) {},
        onPriorityDiscovered: () async {},
        onDiscovered: (_) async {},
        preview: tree,
        selectedDirectory: root == parent ? null : root,
      );
      for (final comic in discovered) {
        final id = _stableComicPath(config, comic.id);
        final target = _metadataTarget(config, id);
        final archive = comic.archiveFile;
        final images = <String>[];
        if (archive == null && comic.work == null) {
          void addImages(String directory) {
            for (final image in _imageEntries(tree[directory] ?? const [])) {
              if (!isComicCoverFileName(image.name)) {
                images.add(config.childFilePath(directory, image.name));
              }
            }
          }

          addImages(target.directory);
          for (final child in _sortedDirectories(comic.entries)) {
            addImages(
              config.childDirectoryPathFrom(target.directory, child.name),
            );
          }
          if (images.isEmpty) continue;
        }
        result.add((
          id: id,
          title: comic.work?.title ?? comic.inferredTitle ?? target.title,
          metadataPath: config.childFilePath(target.directory, target.fileName),
          archive: archive == null
              ? null
              : config.childFilePath(target.directory, archive.name),
          volumes: comic.work?.volumes ?? const <RemoteComicVolume>[],
          images: images,
        ));
      }
    }
    return result;
  }
}

class _RemoteLibraryScanner {
  _RemoteLibraryScanner(this._engine);
  final RemoteLibraryEngine _engine;

  Future<Res<bool>> synchronize({
    bool force = false,
    bool automatic = false,
    bool deep = true,
    bool allowMetadataScrape = true,
  }) {
    if (_engine._state.disposed) {
      return Future.value(const Res.error('Remote comic library is closed'));
    }
    if (!_engine._config.isValid) {
      return Future.value(
        const Res.error('Invalid remote comic library configuration'),
      );
    }
    return start(
      force: force,
      automatic: automatic,
      deep: deep,
      allowMetadataScrape: allowMetadataScrape,
    ).complete;
  }

  _RemoteLibrarySyncRun start({
    bool force = false,
    bool automatic = false,
    bool deep = true,
    bool allowMetadataScrape = true,
    List<String>? roots,
  }) {
    final state = _engine._state;
    final config = _engine._config;
    if (state.organizing) {
      final busy = Future.value(
        Res<bool>.error('Library organization in progress.'.tl),
      );
      return _RemoteLibrarySyncRun(
        configurationIdentity: _engine._configurationIdentity(config),
        generation: state.syncGeneration,
        indexReady: busy,
        complete: busy,
        retrying: false,
      );
    }
    final current = state.syncRun;
    if (!force &&
        current != null &&
        _engine._isSynchronizationCurrent(current)) {
      return current;
    }
    // 强刷建立新 generation，旧扫描和补全在提交前失效。
    if (force) state.missingCovers.clear();
    state.syncGeneration++;
    _engine._metadata.discardObsoleteTasks(state.syncGeneration);
    state.coversRefreshedDuringScan.clear();
    state.scanToken.cancel('Remote Library scan superseded');
    state.scanToken = CancelToken();
    final ready = Completer<Res<bool>>();
    late final _RemoteLibrarySyncRun run;
    final complete = Future<Res<bool>>.microtask(
      () => RemoteReadContext(priority: RemoteReadPriority.background).run(
        () => _scanRoots(
          config,
          run,
          ready,
          automatic: automatic,
          roots: roots ?? config.directories,
        ),
      ),
    );
    run = _RemoteLibrarySyncRun(
      configurationIdentity: _engine._configurationIdentity(config),
      generation: state.syncGeneration,
      indexReady: ready.future,
      complete: complete,
      retrying: roots != null,
      refresh: force || roots != null,
      deep: deep,
      allowMetadataScrape: allowMetadataScrape,
    );
    state.syncRun = run;
    unawaited(
      complete.whenComplete(() {
        if (identical(state.syncRun, run)) state.syncRun = null;
      }),
    );
    return run;
  }

  Future<Res<bool>> _scanRoots(
    RemoteLibraryConfig config,
    _RemoteLibrarySyncRun run,
    Completer<Res<bool>> ready, {
    required bool automatic,
    required List<String> roots,
  }) async {
    if (!_engine._isSynchronizationCurrent(run)) {
      ready.complete(const Res(true));
      return const Res(true);
    }
    final state = _engine._state;
    final scheduler = _engine._archiveAccount(config).scheduler;
    final rootPhases = {
      for (final root in roots) root: RemoteLibrarySyncPhase.listingRoots,
    };
    final newComics = <String>{};
    final reusedDirectories = <String>{};
    var processed = 0;
    var failed = 0;
    Res<bool>? failure;

    void progress({bool isSyncing = true, String? errorMessage}) {
      if (!_engine._isSynchronizationCurrent(run)) return;
      final pending = _engine._metadata.pendingCompletionCount;
      final RemoteLibrarySyncPhase phase;
      if (!isSyncing) {
        phase = pending > 0
            ? RemoteLibrarySyncPhase.completingMetadata
            : RemoteLibrarySyncPhase.idle;
      } else if (rootPhases.containsValue(
        RemoteLibrarySyncPhase.scanningPriority,
      )) {
        phase = RemoteLibrarySyncPhase.scanningPriority;
      } else if (rootPhases.isEmpty ||
          rootPhases.containsValue(RemoteLibrarySyncPhase.scanningCatalog)) {
        phase = RemoteLibrarySyncPhase.scanningCatalog;
      } else {
        phase = RemoteLibrarySyncPhase.listingRoots;
      }
      _engine.syncStatus.value = RemoteLibrarySyncStatus(
        isSyncing: isSyncing,
        lastSuccessfulSync: state.lastSuccessfulSync,
        processed: processed,
        total: processed,
        failed: failed,
        errorMessage: errorMessage,
        phase: phase,
        reused: reusedDirectories.length,
        discoveredNew: newComics.length,
        pendingMetadata: pending,
        cooldownUntil: scheduler.cooldownUntil,
      );
    }

    void reuseDirectory(String path) {
      if (reusedDirectories.add(normalizeRemoteDirectory(path))) progress();
    }

    try {
      _engine._metadata.pauseDuringDiscovery(run);
      progress();
      final previousLastSync = await _engine._cache.lastSuccessfulSync(
        config.cacheKey,
      );
      final previous = await _engine._cache.versions(config.cacheKey);
      _engine._throwIfSynchronizationObsolete(run);
      state.lastSuccessfulSync = previousLastSync;
      final failures = await _engine._configuredRootFailures(config);
      _engine._throwIfSynchronizationObsolete(run);
      state.failedRoots = failures;
      progress();
      final previousRootEntries = await _engine._readCachedDirectories(
        config,
        roots.map(normalizeRemoteDirectory),
      );
      _engine._throwIfSynchronizationObsolete(run);

      // 各根先独立推进，慢根不会挡住其他根的首批发现。
      await Future.wait(
        roots.map((root) async {
          final rootConfig = _engine._configFor(root);
          final priorFailure = state.failedRoots[root];
          final recovering = priorFailure != null;
          final retryPaths = run.retrying && priorFailure != null
              ? priorFailure.directories.keys.toSet()
              : const <String>{};
          final failedDirectories = <String, String>{};
          final batch = _RemoteLibrarySummaryBatch(
            _engine,
            rootConfig,
            run,
            () {
              if (!ready.isCompleted) ready.complete(const Res(true));
            },
          );
          try {
            final oldEntries =
                previousRootEntries[normalizeRemoteDirectory(root)];
            final entries =
                (retryPaths.isNotEmpty ? oldEntries : null) ??
                await _engine._readDirectory(
                  rootConfig,
                  root,
                  refresh: run.refresh || recovering,
                  useCache: automatic && !run.refresh && !recovering,
                  previousRootEntries: previousRootEntries,
                  onCacheHit: () => reuseDirectory(root),
                );
            _engine._throwIfSynchronizationObsolete(run);
            // 顶层可能聚合为同一作品时，必须保留完整的版本目录参与判定。
            final children = _sortedDirectories(entries);
            final isolateBranches =
                retryPaths.isNotEmpty &&
                !_hasMetadataFile(entries) &&
                !children.every(
                  (child) => isRemoteComicEditionDirectory(
                    child.name,
                    parent: _directoryName(root),
                  ),
                );
            final branches = <String>{
              if (isolateBranches)
                for (final path in retryPaths)
                  if (path.startsWith(root) && path.length > root.length)
                    '$root${path.substring(root.length).split('/').first}/',
            };
            final previousRootDirs = {
              for (final entry in oldEntries ?? const <RemoteLibraryEntry>[])
                if (entry.isDirectory) entry.name: entry,
            };
            final previouslyIndexed = oldEntries == null
                ? _previousRootDirectoryNames(rootConfig, previous.keys)
                : const <String>{};
            final priority = <RemoteLibraryEntry>[];
            final ordinary = <RemoteLibraryEntry>[];
            final reusable = <String>{};
            for (final directory in children) {
              if (branches.isNotEmpty &&
                  !branches.contains('$root${directory.name}/')) {
                continue;
              }
              final old = previousRootDirs[directory.name];
              final sameVersion = old?._hasSameVersion(directory) == true;
              if (sameVersion || previouslyIndexed.contains(directory.name)) {
                ordinary.add(directory);
              } else {
                priority.add(directory);
              }
              if (run.refresh &&
                  !recovering &&
                  !run.deep &&
                  sameVersion &&
                  directory._hasVersion) {
                reusable.add(directory.name);
              }
            }
            run.reusableRootChildren[rootConfig.remotePath] = reusable;
            var sequence = branches.isEmpty ? 0 : previous.length;
            final discovered = await _discoverComicDirectories(
              rootConfig,
              rootEntries: entries,
              syncRun: run,
              priorityDirectories: priority,
              ordinaryDirectories: ordinary,
              useCache: automatic && !recovering,
              wasIndexed: previous.containsKey,
              failedDirectories: failedDirectories,
              retryPaths: retryPaths,
              partialRoot: branches.isNotEmpty,
              refresh: run.refresh || recovering,
              onDirectoryReused: reuseDirectory,
              onPhaseChanged: (phase) {
                if (rootPhases[root] == phase) return;
                rootPhases[root] = phase;
                progress();
              },
              onPriorityDiscovered: () async {
                await batch.flush();
                _engine._throwIfSynchronizationObsolete(run);
                _engine._notifyContent(immediate: true);
              },
              onDiscovered: (comic) async {
                _engine._throwIfSynchronizationObsolete(run);
                final id = _engine._stableComicPath(rootConfig, comic.id);
                final cached = previous[id];
                final directory = RemoteLibraryRemoteDirectory(
                  id: id,
                  sortIndex: cached?.sortIndex ?? sequence++,
                  eTag: comic.eTag,
                  modifiedAt: comic.modifiedAt,
                  sourceModifiedAt: comic.sourceModifiedAt,
                );
                final shouldRefresh =
                    cached == null ||
                    !cached.isReady ||
                    !cached.hasSameRemoteVersion(
                      eTag: comic.eTag,
                      modifiedAt: comic.modifiedAt,
                    ) ||
                    (run.allowMetadataScrape &&
                        RemoteLibrarySource._canScrapeMetadata &&
                        cached.shouldRetryMetadataScrape(
                          scraperVersion:
                              RemoteLibrarySource._metadataScraperVersion,
                          now: RemoteLibrarySource.metadataNowProvider(),
                        ));
                await batch.add(
                  comic,
                  directory,
                  completeMetadata: shouldRefresh,
                );
                if (!shouldRefresh) {
                  _engine._throwIfSynchronizationObsolete(run);
                  _engine._notifyMetadataSubject(
                    rootConfig,
                    id,
                    cached.snapshot?['bangumiSubjectId'] as int?,
                  );
                }
                if (cached == null) newComics.add(id);
                processed++;
                progress();
              },
            );
            await batch.flush();
            _engine._throwIfSynchronizationObsolete(run);
            final index = <RemoteLibraryRemoteDirectory>[];
            for (final (i, comic) in discovered.indexed) {
              final id = _engine._stableComicPath(rootConfig, comic.id);
              index.add(
                RemoteLibraryRemoteDirectory(
                  id: id,
                  sortIndex: branches.isEmpty
                      ? i
                      : previous[id]?.sortIndex ?? previous.length + i,
                  eTag: comic.eTag,
                  modifiedAt: comic.modifiedAt,
                  sourceModifiedAt: comic.sourceModifiedAt,
                ),
              );
            }
            // 在排队最终索引前固定排序，随后提交的后台快照使用同一顺序。
            for (final directory in index) {
              state.sortIndexes[directory.id] = directory.sortIndex;
            }
            final contentChanged =
                index.isNotEmpty ||
                (previous.isNotEmpty &&
                    await _engine._cache.count(
                          config.cacheKey,
                          roots: config.remoteLibrary == null ? null : [root],
                        ) >
                        0);
            _engine._throwIfSynchronizationObsolete(run);
            if (config.remoteLibrary == null) {
              await _engine._cache.replaceDirectoryIndex(
                config.cacheKey,
                index,
              );
            } else {
              await _engine._cache.replaceRootDirectoryIndex(
                config.cacheKey,
                RemoteLibraryRootIndex(
                  rootPath: root,
                  directories: index,
                  failedDirectories: failedDirectories,
                  preserveIds: {
                    if (failedDirectories.isNotEmpty || branches.isNotEmpty)
                      for (final id in previous.keys)
                        if (branches.isNotEmpty &&
                                !_overlaps(rootConfig, id, branches) ||
                            _overlaps(rootConfig, id, failedDirectories.keys))
                          id,
                  },
                ),
              );
            }
            _engine._throwIfSynchronizationObsolete(run);
            if (failedDirectories.isEmpty) {
              state.failedRoots.remove(root);
            } else {
              final message = failedDirectories.values.first;
              state.failedRoots[root] = (
                message: message,
                directories: failedDirectories,
              );
              failed += failedDirectories.length;
              failure ??= Res.error(message);
            }
            if (contentChanged) _engine._notifyContent(immediate: true);
            if (index.isNotEmpty && !ready.isCompleted) {
              ready.complete(const Res(true));
            }
          } on _RemoteSynchronizationObsoleteException {
            rethrow;
          } catch (error, stackTrace) {
            _engine._throwIfSynchronizationObsolete(run);
            await batch.flush();
            _engine._throwIfSynchronizationObsolete(run);
            failed++;
            final reason = error is DioException && CancelToken.isCancel(error)
                ? error.error ?? error
                : error;
            failure ??= Res.error(reason.toString());
            // 整体请求失败时保留原子目录记录，下一次仍能精准重试。
            if (retryPaths.isEmpty) {
              state.failedRoots[root] = (
                message: reason.toString(),
                directories: const {},
              );
            }
            if (config.remoteLibrary != null && retryPaths.isEmpty) {
              await _engine._cache.markRootFailure(
                config.cacheKey,
                root,
                reason.toString(),
              );
            }
            Log.error('Remote Library scan', error, stackTrace);
          } finally {
            rootPhases.remove(root);
            progress();
            batch.cancel();
            await _engine._flushDirectoryCache();
          }
        }),
      );
      _engine._throwIfSynchronizationObsolete(run);
      await _engine._flushDirectoryCache();
      _engine._throwIfSynchronizationObsolete(run);
      if (failure == null && run.retrying) {
        if (previousLastSync == 0) {
          await _engine._cache.initializeRecoveredIndex(
            config.cacheKey,
            config.directories,
          );
          _engine._throwIfSynchronizationObsolete(run);
        }
      } else if (failure == null) {
        final now = DateTime.now().millisecondsSinceEpoch;
        await _engine._cache.setLastSuccessfulSync(config.cacheKey, now);
        _engine._throwIfSynchronizationObsolete(run);
        state.lastSuccessfulSync = now;
      }
      final result = failure ?? const Res<bool>(true);
      if (!ready.isCompleted) ready.complete(result);
      progress(isSyncing: false, errorMessage: failure?.errorMessage);
      // 空库扫描失败只更新状态，避免列表把失败通知当成新的首次加载。
      if (failure == null || run.hasPublished) {
        _engine._notifyContent(immediate: true);
      }
      return result;
    } on _RemoteSynchronizationObsoleteException {
      if (!ready.isCompleted) ready.complete(const Res(true));
      return const Res(true);
    } catch (error, stackTrace) {
      final result = Res<bool>.error(error.toString());
      if (!ready.isCompleted) ready.complete(result);
      if (_engine._isSynchronizationCurrent(run)) {
        Log.error('Remote Library scan', error, stackTrace);
        progress(isSyncing: false, errorMessage: error.toString());
      }
      return result;
    } finally {
      if (run.retrying &&
          _engine._isSynchronizationCurrent(run) &&
          state.scanToken.isCancelled) {
        state.scanToken = CancelToken();
      }
      _engine._metadata.resumeAfterDiscovery(run);
    }
  }

  static bool _validSegment(String name) =>
      name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.contains('/') &&
      !name.contains('\\');

  bool _overlaps(
    RemoteLibraryConfig config,
    String id,
    Iterable<String> paths,
  ) {
    // 失败子树内的作品都需保留。父级的平铺分卷和单个压缩包不依赖子目录。
    final work = id.startsWith(remoteComicWorkPrefix)
        ? RemoteComicWork.location(id)
        : null;
    final path = work?.directory ?? config.childDirectoryPath(id);
    final aggregate = work?.family == null && !_engine._isArchiveId(id);
    return paths.any(
      (other) => path.startsWith(other) || aggregate && other.startsWith(path),
    );
  }

  Set<String> _previousRootDirectoryNames(
    RemoteLibraryConfig config,
    Iterable<String> ids,
  ) {
    final names = <String>{};
    final root = config.remotePath;
    for (final id in ids) {
      final path = id.startsWith(remoteComicWorkPrefix)
          ? RemoteComicWork.location(id).directory
          : config.childDirectoryPath(id);
      if (!path.startsWith(root)) continue;
      final end = path.indexOf('/', root.length);
      if (end != -1) names.add(path.substring(root.length, end));
    }
    return names;
  }

  Future<List<_RemoteDiscoveredDirectory>> _discoverComicDirectories(
    RemoteLibraryConfig config, {
    required List<RemoteLibraryEntry> rootEntries,
    required _RemoteLibrarySyncRun syncRun,
    required List<RemoteLibraryEntry> priorityDirectories,
    required List<RemoteLibraryEntry> ordinaryDirectories,
    required bool useCache,
    required bool Function(String id) wasIndexed,
    required bool refresh,
    required Map<String, String> failedDirectories,
    required Set<String> retryPaths,
    required bool partialRoot,
    required void Function(String path) onDirectoryReused,
    required void Function(RemoteLibrarySyncPhase phase) onPhaseChanged,
    required Future<void> Function() onPriorityDiscovered,
    required Future<void> Function(_RemoteDiscoveredDirectory) onDiscovered,
    Map<String, List<RemoteLibraryEntry>>? preview,
    String? selectedDirectory,
  }) async {
    final result = <_RemoteDiscoveredDirectory>[];
    final concurrency = preview != null
        ? 1
        : _engine._archiveAccount(config).scheduler.maxConcurrent.clamp(1, 8);
    final seenArchives = <String>{};
    var inspectedDirectories = 0;
    final maxDirectories =
        RemoteLibrarySource.discoveryDirectoryLimitOverride ??
        _maxDiscoveryDirectories;
    final publishedWorks = <String, _RemoteDiscoveredDirectory>{};
    final directoryReads = <String, FutureOr<List<RemoteLibraryEntry>>>{};
    Future<Map<String, List<RemoteLibraryEntry>>>? cachedRootChildren;

    Future<List<RemoteLibraryEntry>> fetchDirectory(
      String path,
      int depth,
    ) async {
      // 整理模拟只能读取调用方提供的目录，不能回源或污染正式索引。
      if (preview != null) {
        final entries = preview[path];
        if (entries == null) {
          throw FormatException('Incomplete directory: $path');
        }
        directoryReads[path] = entries;
        return entries;
      }
      final reuseCache = syncRun.canReuseDirectory(config, path);
      List<RemoteLibraryEntry>? prefetched;
      if (reuseCache && depth == 0) {
        final paths = syncRun.reusableRootChildren[config.remotePath]!.map(
          config._discoveryDirectoryPath,
        );
        prefetched = (await (cachedRootChildren ??= _engine
            ._readCachedDirectories(config, paths)))[path];
        _engine._throwIfSynchronizationObsolete(syncRun);
        if (prefetched != null) onDirectoryReused(path);
      }
      final entries = List<RemoteLibraryEntry>.from(
        prefetched ??
            await _engine._readDirectory(
              config,
              path,
              refresh: refresh,
              useCache: useCache && !refresh,
              // 重用父目录和健康兄弟的列表，失败子树始终访问远端。
              useStaleCache:
                  reuseCache && depth > 0 ||
                  retryPaths.isNotEmpty && !retryPaths.any(path.startsWith),
              onCacheHit: () => onDirectoryReused(path),
            ),
      );
      _engine._throwIfSynchronizationObsolete(syncRun);
      directoryReads[path] = entries;
      return entries;
    }

    Future<List<RemoteLibraryEntry>> readDirectory(String id, int depth) async {
      _engine._throwIfSynchronizationObsolete(syncRun);
      final path = config._discoveryDirectoryPath(id);
      final reading = directoryReads[path];
      if (reading != null) return reading;
      if (depth > _maxDiscoveryDepth ||
          inspectedDirectories >= maxDirectories) {
        throw FormatException('Remote Library discovery limit reached at $id');
      }
      inspectedDirectories++;
      return directoryReads[path] = fetchDirectory(path, depth);
    }

    // 同一父目录只强制刷新一次，确认子目录确实消失后才移除旧成员。
    final vanished = <String>{};
    final refreshedParents = <String, Future<List<RemoteLibraryEntry>?>>{};

    _ChildReadFailure? httpFailure(int status) => switch (status) {
      404 => _ChildReadFailure.missing,
      408 || >= 500 && < 600 => _ChildReadFailure.transient,
      _ => null,
    };

    _ChildReadFailure? failureKind(Object error) {
      if (error is TimeoutException) return _ChildReadFailure.transient;
      if (error is RemoteStorageException) {
        if (error.isAuthorizationFailure || error.isRateLimited) return null;
        final code = error.code;
        if (code == 'timeout') return _ChildReadFailure.transient;
        if (code == 'not_found') return _ChildReadFailure.missing;
        final status = int.tryParse(code ?? '');
        if (status != null) return httpFailure(status);
        // WebDAV 无响应时状态码被转成字符串 "null"，实际超时类型在 cause 中。
        if (code != null && code != 'null' && code != 'operation_failed') {
          return null;
        }
        if (error.cause case final DioException cause) {
          return failureKind(cause);
        }
        if (error.cause is TimeoutException) return _ChildReadFailure.transient;
        final message = error.message.trim().toLowerCase();
        if (error.isNotFound || message == 'not found') {
          return _ChildReadFailure.missing;
        }
        if (config.remoteStore?.account.backend == StorageBackend.openlist &&
            message == 'operation failed') {
          return _ChildReadFailure.transient;
        }
      }
      if (error is DioException && !CancelToken.isCancel(error)) {
        final status = error.response?.statusCode;
        if (status != null) return httpFailure(status);
        if (error.type == DioExceptionType.connectionTimeout ||
            error.type == DioExceptionType.sendTimeout ||
            error.type == DioExceptionType.receiveTimeout ||
            error.error is TimeoutException) {
          return _ChildReadFailure.transient;
        }
      }
      return null;
    }

    Future<List<RemoteLibraryEntry>?> refreshParent(String path) async {
      try {
        return await _engine._readDirectory(config, path, refresh: true);
      } catch (error) {
        // 无法核实删除时仍重试子目录，鉴权、限流及取消等错误继续向上抛出。
        if (failureKind(error) == null) rethrow;
        return null;
      }
    }

    Future<List<RemoteLibraryEntry>?> readChild(
      String parentId,
      String name,
      int depth,
    ) async {
      final id = _joinRelativeDirectoryPath(parentId, name);
      final parent = config._discoveryDirectoryPath(parentId);
      final path = '$parent$name/';
      if (vanished.contains(id) || failedDirectories.containsKey(path)) {
        return null;
      }
      if (!_validSegment(name)) {
        if (config.remoteLibrary == null) {
          throw const FormatException('Invalid remote directory name');
        }
        failedDirectories[path] = 'Invalid remote directory name';
        return null;
      }
      var retry = false;
      while (true) {
        try {
          if (!retry) return await readDirectory(id, depth);
          final entries = await _engine._readDirectory(
            config,
            path,
            refresh: true,
          );
          _engine._throwIfSynchronizationObsolete(syncRun);
          return directoryReads[path] = List<RemoteLibraryEntry>.of(entries);
        } catch (error) {
          _engine._throwIfSynchronizationObsolete(syncRun);
          final kind = failureKind(error);
          if (config.remoteLibrary == null || kind == null) rethrow;
          if (kind == _ChildReadFailure.missing) {
            final siblings = await refreshedParents.putIfAbsent(
              parent,
              () => refreshParent(parent),
            );
            _engine._throwIfSynchronizationObsolete(syncRun);
            bool matches(RemoteLibraryEntry item) =>
                item.isDirectory && item.name == name;
            if (siblings != null && !siblings.any(matches)) {
              vanished.add(id);
              final local = directoryReads[parent];
              if (local is List<RemoteLibraryEntry>) local.removeWhere(matches);
              return null;
            }
          }
          if (retry) {
            failedDirectories[path] = error.toString();
            return null;
          }
          retry = true;
        }
      }
    }

    Future<_RemoteDiscoveredDirectory> publishWork(
      RemoteComicWork work,
      List<RemoteLibraryEntry> entries,
    ) async {
      final published = publishedWorks[work.id];
      if (published != null) return published;
      for (final volume in work.volumes) {
        seenArchives.add(volume.id);
      }
      final comic = _RemoteDiscoveredDirectory(
        id: work.id,
        entries: entries,
        work: work,
        sourceModifiedAt: _latestModifiedAt(
          work.volumes.map((volume) => volume.archive.modifiedAt),
        ),
        eTag: _workContentVersion(work, entries).eTag,
      );
      await onDiscovered(comic);
      publishedWorks[work.id] = comic;
      return comic;
    }

    bool homogeneous(List<RemoteLibraryEntry> files, String title) {
      String? series;
      var numbered = false;
      for (final file in files) {
        final name = RemoteComicVolumeName.parse(file.name, inferSerial: true);
        if (!name.numbered && !name.special) return false;
        numbered |= name.numbered;
        if (name.series.isEmpty && (name.special || name.unit.isNotEmpty)) {
          continue;
        }
        final key = remoteComicSeriesKey(
          name.series.isEmpty ? title : name.series,
        );
        series ??= key;
        if (key != series) return false;
      }
      return numbered;
    }

    Future<List<_RemoteDiscoveredDirectory>?> directoryWork(
      String id,
      List<RemoteLibraryEntry> entries,
      int depth,
    ) async {
      if (_imageEntries(
        entries,
      ).any((entry) => !isComicCoverFileName(entry.name))) {
        return null;
      }
      final marked = _hasMetadataFile(entries);
      final children = _sortedDirectories(entries);
      final path = config._discoveryDirectoryPath(id);
      final title = _directoryName(path);
      if (children.isEmpty ||
          !marked &&
              !children.every(
                (child) =>
                    isRemoteComicEditionDirectory(child.name, parent: title),
              )) {
        return null;
      }
      final direct = _engine._archiveFiles(entries);
      if (direct.isNotEmpty && !marked && !homogeneous(direct, title)) {
        return null;
      }
      final volumes = [
        for (final file in direct)
          _engine._archiveVolume(config, file, path, edition: title),
      ];
      final childVolumes = <String, List<RemoteComicVolume>>{};
      final orderedChildren = id.isEmpty
          ? [...priorityDirectories, ...ordinaryDirectories]
          : children;

      var incomplete = false;
      Future<bool> probeChild(RemoteLibraryEntry child) async {
        final childId = _joinRelativeDirectoryPath(id, child.name);
        final childEntries = await readChild(id, child.name, depth + 1);
        if (childEntries == null) {
          if (!vanished.contains(childId)) incomplete = true;
          return true;
        }
        final files = _engine._archiveFiles(childEntries);
        if (_sortedDirectories(childEntries).isNotEmpty ||
            _imageEntries(
              childEntries,
            ).any((entry) => !isComicCoverFileName(entry.name)) ||
            !marked && files.isNotEmpty && !homogeneous(files, title)) {
          return false;
        }
        if (files.isEmpty) return true;
        final childPath = config._discoveryDirectoryPath(childId);
        childVolumes[child.name] = [
          for (final file in files)
            _engine._archiveVolume(
              config,
              file,
              childPath,
              edition: child.name,
            ),
        ];
        return true;
      }

      // 遇到空目录时继续顺序探测，读到压缩包后才并发检查余下目录。
      var nextChild = 0;
      while (nextChild < orderedChildren.length && childVolumes.isEmpty) {
        if (!await probeChild(orderedChildren[nextChild])) return null;
        nextChild++;
      }
      var rejected = false;
      await runThrottledTasks(
        orderedChildren.skip(nextChild).toList(growable: false),
        concurrency: concurrency,
        throttleEvery: 0,
        run: (child) async {
          if (rejected) return;
          if (!await probeChild(child)) rejected = true;
        },
      );
      if (rejected) return null;

      volumes.addAll([
        for (final child in children) ...?childVolumes[child.name],
      ]);
      if (!incomplete && volumes.length < 2) return null;
      final work = RemoteComicWork(
        directory: path,
        title: title,
        volumes: separateRemoteComicEditions(volumes),
      );
      // 已聚合的作品缺少版本时由旧索引保留，不再把其余版本拆成独立作品。
      if (incomplete) return wasIndexed(work.id) ? const [] : null;
      return [await publishWork(work, entries)];
    }

    Future<List<_RemoteDiscoveredDirectory>> archives(
      List<RemoteLibraryEntry> entries,
      String parent,
    ) async {
      final files = _engine._archiveFiles(entries);
      final path = config._discoveryDirectoryPath(parent);
      if (files.length >= 2 &&
          (_hasMetadataFile(entries) ||
              !config.directories.contains(path) &&
                  homogeneous(files, _directoryName(path))) &&
          _sortedDirectories(entries).isEmpty &&
          !_imageEntries(
            entries,
          ).any((entry) => !isComicCoverFileName(entry.name))) {
        final work = RemoteComicWork(
          directory: path,
          title: _directoryName(path),
          volumes: separateRemoteComicEditions([
            for (final file in files)
              _engine._archiveVolume(config, file, path),
          ]),
        );
        return [await publishWork(work, entries)];
      }
      final comics = <_RemoteDiscoveredDirectory>[];
      final families = <String, List<RemoteLibraryEntry>>{};
      final titles = <String, String>{};
      for (final file in files) {
        final name = RemoteComicVolumeName.parse(file.name, inferSerial: true);
        if (!name.numbered) continue;
        // 混放目录中不能把无书名的数字文件拼成同一本书。
        if (name.series.isEmpty && name.unit.isEmpty) continue;
        final family = remoteComicSeriesKey(name.series);
        (families[family] ??= []).add(file);
        titles.putIfAbsent(family, () => name.series);
      }
      final consumed = <String>{};
      for (final family in families.entries) {
        if (family.value.length < 2) continue;
        final title = titles[family.key]!.isEmpty
            ? _directoryName(path)
            : titles[family.key]!;
        final work = RemoteComicWork(
          directory: path,
          title: title,
          family: title,
          volumes: separateRemoteComicEditions([
            for (final file in family.value)
              _engine._archiveVolume(config, file, path),
          ]),
        );
        comics.add(await publishWork(work, entries));
        consumed.addAll(family.value.map((file) => file.name));
      }
      for (final file in files) {
        if (consumed.contains(file.name)) continue;
        _engine._throwIfSynchronizationObsolete(syncRun);
        final archiveId = _joinRelativeDirectoryPath(parent, file.name);
        if (!seenArchives.add(config.childFilePath(path, file.name))) {
          continue;
        }
        final inferredTitle = files.length == 1
            ? _engine._singleArchiveTitle(config, path, file.name, entries)
            : null;
        final comic = _RemoteDiscoveredDirectory(
          id: archiveId,
          entries: entries,
          eTag: _archiveContentVersion(file, entries, inferredTitle).eTag,
          inferredTitle: inferredTitle,
          archiveFile: file,
          sourceModifiedAt: file.modifiedAt,
        );
        await onDiscovered(comic);
        comics.add(comic);
      }
      return comics;
    }

    onPhaseChanged(
      priorityDirectories.isEmpty
          ? RemoteLibrarySyncPhase.scanningCatalog
          : RemoteLibrarySyncPhase.scanningPriority,
    );
    if (!partialRoot && selectedDirectory == null) {
      final rootWork = await directoryWork('', rootEntries, -1);
      if (rootWork != null) return rootWork;
      result.addAll(await archives(rootEntries, ''));
    }

    Future<List<_RemoteDiscoveredDirectory>> scan({
      required RemoteLibraryEntry directory,
      required String id,
      required List<RemoteLibraryEntry> entries,
      required int depth,
      required bool preserveFallback,
      List<_RemoteDiscoveredDirectory>? knownArchives,
    }) async {
      _engine._throwIfSynchronizationObsolete(syncRun);
      final work = await directoryWork(id, entries, depth);
      if (work != null) return [...?knownArchives, ...work];
      final archiveComics = knownArchives ?? await archives(entries, id);
      if (archiveComics.length == 1) {
        final archiveWork = archiveComics.single.work;
        if (archiveWork != null && archiveWork.family == null) {
          return archiveComics;
        }
      }

      final chapterArchives = <_RemoteDiscoveredDirectory>[];
      final version = _directoryContentVersion(directory, entries);
      Future<List<_RemoteDiscoveredDirectory>> current({
        Map<String, List<RemoteLibraryEntry>> childEntries = const {},
      }) async {
        // 章节列表不完整时保留原作品，避免用残缺或空白的目录摘要覆盖快照。
        final currentPath = config._discoveryDirectoryPath(id);
        if (failedDirectories.keys.any(
          (path) => path.startsWith(currentPath),
        )) {
          return [...archiveComics, ...chapterArchives];
        }
        final listedChildren = entries
            .where((entry) => entry.isDirectory && !_isIgnoredEntry(entry.name))
            .expand((child) {
              final path = config._discoveryDirectoryPath(
                _joinRelativeDirectoryPath(id, child.name),
              );
              final listing = directoryReads[path];
              return listing is List<RemoteLibraryEntry>
                  ? listing
                  : const <RemoteLibraryEntry>[];
            });
        final comic = _RemoteDiscoveredDirectory(
          id: id,
          entries: entries,
          childEntries: childEntries,
          eTag: version.eTag,
          modifiedAt: version.modifiedAt,
          sourceModifiedAt: _latestModifiedAt([
            directory.modifiedAt,
            for (final entry in entries.followedBy(listedChildren))
              if (!_isIgnoredEntry(entry.name)) entry.modifiedAt,
          ]),
        );
        await onDiscovered(comic);
        return [comic, ...archiveComics, ...chapterArchives];
      }

      if (_hasMetadataFile(entries) ||
          _imageEntries(
            entries,
          ).any((entry) => !isComicCoverFileName(entry.name))) {
        return current();
      }
      final childDirectories = _sortedDirectories(entries);
      if (childDirectories.isEmpty) {
        return archiveComics.isNotEmpty
            ? archiveComics
            : preserveFallback
            ? current()
            : const [];
      }

      if (depth >= _maxDiscoveryDepth) {
        Log.warning(
          'Remote Library',
          'Discovery depth limit reached while inspecting $id',
        );
        throw FormatException(
          'Remote Library discovery depth limit reached at $id',
        );
      }

      if (inspectedDirectories >= maxDirectories) {
        Log.warning(
          'Remote Library',
          'Discovery inspection limit reached while inspecting $id',
        );
        throw FormatException(
          'Remote Library discovery directory limit reached at $id',
        );
      }
      final pendingChildren =
          <
            String,
            ({
              RemoteLibraryEntry directory,
              String id,
              List<RemoteLibraryEntry> entries,
              Future<List<_RemoteDiscoveredDirectory>>? archiveComics,
            })
          >{};
      final nestedByChild = <String, List<_RemoteDiscoveredDirectory>>{};
      var isCategory = false;

      await runThrottledTasks(
        childDirectories,
        concurrency: concurrency,
        throttleEvery: 0,
        run: (child) async {
          final childId = _joinRelativeDirectoryPath(id, child.name);
          final childEntries = await readChild(id, child.name, depth + 1);
          if (childEntries == null) return;
          _engine._throwIfSynchronizationObsolete(syncRun);
          final pages = _imageEntries(
            childEntries,
          ).where((entry) => !isComicCoverFileName(entry.name));
          isCategory =
              isCategory ||
              _hasMetadataFile(childEntries) ||
              (pages.isEmpty &&
                  childEntries.any(
                    (entry) =>
                        !entry.isDirectory && isRemoteComicArchive(entry.name),
                  )) ||
              _sortedDirectories(childEntries).isNotEmpty ||
              (!isRemoteComicChapterName(child.name) && pages.isNotEmpty);
          final probed = (
            directory: child,
            id: childId,
            entries: childEntries,
            // 分类下的作品先判断版本目录，避免提前发布尚未归组的分卷。
            archiveComics: isCategory ? null : archives(childEntries, childId),
          );
          if (!isCategory) {
            pendingChildren[child.name] = probed;
            await probed.archiveComics;
            return;
          }

          // 确认为分类时立即接管已读完的子目录，不等其他读取结束。
          final ready = [...pendingChildren.values, probed];
          pendingChildren.clear();
          await Future.wait(
            ready.map((pending) async {
              nestedByChild[pending.directory.name] = await scan(
                directory: pending.directory,
                id: pending.id,
                entries: pending.entries,
                depth: depth + 1,
                preserveFallback: false,
                knownArchives: await pending.archiveComics,
              );
            }),
          );
        },
      );

      if (!isCategory) {
        final children = [
          for (final child in childDirectories) ?pendingChildren[child.name],
        ];
        final childEntriesMap = {
          for (final child in children) child.directory.name: child.entries,
        };
        for (final child in children) {
          chapterArchives.addAll(await child.archiveComics!);
        }
        final childrenWithImages = children.where(
          (child) => _imageEntries(
            child.entries,
          ).any((entry) => !isComicCoverFileName(entry.name)),
        );

        if (childrenWithImages.isNotEmpty) {
          final allImagesLookLikeChapters = childrenWithImages.every(
            (child) => isRemoteComicChapterName(child.directory.name),
          );
          if (allImagesLookLikeChapters) {
            Log.info(
              'Remote Library',
              'Treating "$id" as comic root because all image child directories match chapter naming',
            );
            return current(childEntries: childEntriesMap);
          }
        } else if (children.isNotEmpty &&
            children.every(
              (child) => isRemoteComicChapterName(child.directory.name),
            )) {
          Log.info(
            'Remote Library',
            'Treating "$id" as comic root because all child directory names match chapter naming',
          );
          return current(childEntries: childEntriesMap);
        }
      }

      final nested = [
        ...archiveComics,
        ...chapterArchives,
        for (final child in childDirectories) ...?nestedByChild[child.name],
      ];
      if (nested.isNotEmpty) return nested;
      return preserveFallback ? current() : const [];
    }

    Future<void> scanRootDirectories(List<RemoteLibraryEntry> directories) =>
        runThrottledTasks(
          directories,
          concurrency: concurrency,
          throttleEvery: 0,
          run: (directory) async {
            final id = directory.name;
            final entries = await readChild('', id, 0);
            if (entries == null) return;
            _engine._throwIfSynchronizationObsolete(syncRun);
            result.addAll(
              await scan(
                directory: directory,
                id: id,
                entries: entries,
                depth: 0,
                preserveFallback: true,
              ),
            );
            _engine._throwIfSynchronizationObsolete(syncRun);
          },
        );

    // 用户选择了库内目录时，从该目录本身开始识别，保留它的作品边界。
    if (selectedDirectory != null) {
      final id = selectedDirectory.substring(
        config.remotePath.length,
        selectedDirectory.length - 1,
      );
      return scan(
        directory: RemoteLibraryEntry(
          name: _directoryName(selectedDirectory),
          isDirectory: true,
        ),
        id: id,
        entries: rootEntries,
        depth: id.split('/').length - 1,
        preserveFallback: false,
      );
    }
    final initialCount = result.length;
    await scanRootDirectories(priorityDirectories);
    if (result.length > initialCount) await onPriorityDiscovered();
    if (ordinaryDirectories.isNotEmpty) {
      onPhaseChanged(RemoteLibrarySyncPhase.scanningCatalog);
      await scanRootDirectories(ordinaryDirectories);
    }

    final unique = {
      for (final comic in result) comic.id: comic,
    }.values.toList();
    unique.sort((a, b) {
      final comparison = compareComicFileNames(
        a.work?.title ?? a.inferredTitle ?? a.id,
        b.work?.title ?? b.inferredTitle ?? b.id,
      );
      return comparison != 0 ? comparison : a.id.compareTo(b.id);
    });
    return unique;
  }

  int? _latestModifiedAt(Iterable<int?> timestamps) {
    int? latest;
    for (final timestamp in timestamps) {
      if (timestamp != null && (latest == null || timestamp > latest)) {
        latest = timestamp;
      }
    }
    return latest;
  }

  ({String? eTag, int? modifiedAt}) _workContentVersion(
    RemoteComicWork work,
    List<RemoteLibraryEntry> entries,
  ) => _contentVersion([
    for (final volume in work.volumes)
      RemoteLibraryEntry(
        name: volume.id,
        isDirectory: false,
        size: volume.archive.size,
        eTag: volume.archive.eTag,
        modifiedAt: volume.archive.modifiedAt,
      ),
    ...entries.where(
      (entry) =>
          !entry.isDirectory &&
          (entry.name.toLowerCase() == work.metadataFileName.toLowerCase() ||
              matchesComicCoverFileName(entry.name, prefix: work.family)),
    ),
  ]);

  ({String? eTag, int? modifiedAt}) _archiveContentVersion(
    RemoteLibraryEntry file,
    List<RemoteLibraryEntry> entries,
    String? inferredTitle,
  ) => _contentVersion([
    file,
    ...entries.where(
      (entry) =>
          !entry.isDirectory &&
          (entry.name.toLowerCase() ==
                  '${file.name.toLowerCase()}.metadata.json' ||
              matchesComicCoverFileName(entry.name, prefix: file.name)),
    ),
  ], inferredTitle: inferredTitle);

  ({String? eTag, int? modifiedAt}) _directoryContentVersion(
    RemoteLibraryEntry? directory,
    List<RemoteLibraryEntry> entries,
  ) {
    final trackedEntries = entries
        .where(
          (entry) =>
              !_isIgnoredEntry(entry.name) &&
              (entry.isDirectory || !isSidecarComicCover(entry.name)),
        )
        .toList();
    return _contentVersion(trackedEntries, parent: directory);
  }

  ({String? eTag, int? modifiedAt}) _contentVersion(
    List<RemoteLibraryEntry> trackedEntries, {
    RemoteLibraryEntry? parent,
    String? inferredTitle,
  }) {
    final hasReliableValidators =
        trackedEntries.isNotEmpty &&
        trackedEntries.every(
          (entry) => entry.eTag?.isNotEmpty == true || entry.modifiedAt != null,
        );
    if (!hasReliableValidators) return (eTag: null, modifiedAt: null);
    final sorted = List<RemoteLibraryEntry>.from(trackedEntries)
      ..sort((a, b) => compareComicFileNames(a.name, b.name));
    final identity = jsonEncode([
      ?inferredTitle,
      parent?.eTag,
      parent?.modifiedAt,
      for (final entry in sorted)
        [
          entry.name,
          entry.isDirectory,
          entry.size,
          entry.eTag,
          entry.modifiedAt,
        ],
    ]);
    return (
      eTag: 'venera:${sha256.convert(utf8.encode(identity))}',
      modifiedAt: null,
    );
  }
}

class _RemoteDiscoveredDirectory {
  const _RemoteDiscoveredDirectory({
    required this.id,
    required this.entries,
    this.childEntries = const {},
    this.eTag,
    this.modifiedAt,
    this.sourceModifiedAt,
    this.archiveFile,
    this.inferredTitle,
    this.work,
  });

  final String id;
  final List<RemoteLibraryEntry> entries;
  final Map<String, List<RemoteLibraryEntry>> childEntries;
  final String? eTag;
  final int? modifiedAt;
  final int? sourceModifiedAt;
  final RemoteLibraryEntry? archiveFile;
  final String? inferredTitle;
  final RemoteComicWork? work;
}

/// 首项立即提交，后续摘要和根成员在一个事务中合并。
class _RemoteLibrarySummaryBatch {
  _RemoteLibrarySummaryBatch(
    this._engine,
    this._config,
    this._run,
    this._onReady,
  );

  final RemoteLibraryEngine _engine;
  final RemoteLibraryConfig _config;
  final _RemoteLibrarySyncRun _run;
  final void Function() _onReady;
  final _pending =
      <
        ({
          _RemoteDiscoveredDirectory comic,
          RemoteLibraryRemoteDirectory directory,
          bool completeMetadata,
        })
      >[];
  Future<void> _tail = Future<void>.value();
  Timer? _timer;
  bool _first = true;
  Object? _error;
  StackTrace? _stackTrace;

  Future<void> add(
    _RemoteDiscoveredDirectory comic,
    RemoteLibraryRemoteDirectory directory, {
    required bool completeMetadata,
  }) async {
    _pending.add((
      comic: comic,
      directory: directory,
      completeMetadata: completeMetadata,
    ));
    if (_first || _pending.length >= 64) {
      _first = false;
      await flush();
    } else {
      _timer ??= Timer(const Duration(milliseconds: 200), () {
        _timer = null;
        unawaited(
          flush().catchError((Object error, StackTrace stackTrace) {
            _error = error;
            _stackTrace = stackTrace;
          }),
        );
      });
    }
  }

  Future<void> flush() async {
    _timer?.cancel();
    _timer = null;
    if (_error != null) Error.throwWithStackTrace(_error!, _stackTrace!);
    final rows = List.of(_pending);
    _pending.clear();
    final previous = _tail;
    final write = () async {
      await previous;
      if (rows.isEmpty) return;
      _engine._throwIfSynchronizationObsolete(_run);
      await _engine._cache.upsertSummaries(
        _config.cacheKey,
        [
          for (final row in rows)
            RemoteLibraryCachedComic(
              id: row.directory.id,
              sortIndex: row.directory.sortIndex,
              title:
                  row.comic.work?.title ??
                  row.comic.inferredTitle ??
                  (row.comic.archiveFile == null
                      ? _directoryName(row.directory.id)
                      : comicFileStem(row.comic.archiveFile!.name)),
              author: '',
              tags: const [],
              cover: _previewCover(row.comic, row.directory.id),
              snapshot: null,
              remoteETag: row.directory.eTag,
              remoteModifiedAt: row.directory.modifiedAt,
              sourceModifiedAt: row.directory.sourceModifiedAt,
            ),
        ],
        rootPath: _config.remoteLibrary == null ? null : _config.remotePath,
      );
      _engine._throwIfSynchronizationObsolete(_run);
      _onReady();
      _engine._notifyContent(immediate: !_run.hasPublished);
      _run.hasPublished = true;
      for (final row in rows) {
        if (row.completeMetadata) {
          _engine._metadata.enqueueCompletion(
            _config,
            row.comic,
            row.directory,
            _run,
          );
        }
      }
    }();
    _tail = write;
    await write;
  }

  String _previewCover(_RemoteDiscoveredDirectory comic, String id) {
    final target = _engine._coverTarget(_config, id);
    final cover = _findCoverPath(_config, target, comic.entries);
    if (cover != null) return cover;
    if (comic.archiveFile != null || comic.work != null) return '';
    final images = _imageEntries(
      comic.entries,
    ).where((entry) => !isComicCoverFileName(entry.name));
    if (images.isNotEmpty) {
      return _config.childFilePath(target.directory, images.first.name);
    }
    for (final child in comic.childEntries.entries) {
      final pages = _imageEntries(
        child.value,
      ).where((entry) => !isComicCoverFileName(entry.name));
      if (pages.isNotEmpty) {
        return _config.childFilePath(
          _config.childDirectoryPathFrom(target.directory, child.key),
          pages.first.name,
        );
      }
    }
    return '';
  }

  void cancel() {
    _timer?.cancel();
    _pending.clear();
  }
}
