part of 'download.dart';

const _downloadFormatConflict = 'Existing download uses a different format';

String _originalDownloadWorkspace(String sourceKey, String comicId) =>
    'cloud-original-downloads/${_originalDownloadKey([sourceKey, comicId])}';

/// 迁库只移动用户可见原件，删除作品时按来源身份清理独占的管理区。
Directory cloudOriginalDownloadDirectory(String sourceKey, String comicId) =>
    Directory(
      p.joinAll([
        App.dataPath,
        ..._originalDownloadWorkspace(sourceKey, comicId).split('/'),
      ]),
    );

/// 云端原件保留来源 ID，通过独立的区段记录和离线页索引恢复。
class CloudOriginalDownloadTask extends DownloadTask with _TransferSpeedMixin {
  CloudOriginalDownloadTask({
    required this.sourceKey,
    required this.comicId,
    this.comic,
    this.comicTitle,
    this.chapters,
  });

  final String sourceKey;
  final String comicId;
  ComicDetails? comic;
  final String? comicTitle;
  final List<String>? chapters;

  RemoteOriginalDownloadPlan? _plan;
  CancelToken? _token;
  DownloadRetry? _retry;
  Future<void>? _running;
  Future<void>? _cancellation;
  bool _cancelled = false;
  String _message = 'Paused'.tl;
  bool _finalizing = false;
  bool get isFinalizing => _finalizing && !isPaused && !isWaitingToRetry;

  void _setFinalizing(bool value) {
    if (_finalizing == value) return;
    _finalizing = value;
    _message = value ? 'Finalizing original file...'.tl : 'Downloading...'.tl;
    notifyListeners();
  }

  String? _managedCover;
  String? _originalCover;
  String? _pendingSafFile;
  ComicChapters? _inspectedCatalog;
  ReadingPosition? _readingPosition;
  int _downloadedBytes = 0;
  int _totalBytes = 0;
  final _fileBytes = <String, int>{};
  final _stages = <String>{};
  final _chaptersOnDisk = <String, CloudOriginalLocalChapter>{};
  final _createdAt = DateTime.now();

  String? _accountKey;

  String get _workspace => _originalDownloadWorkspace(sourceKey, id);

  bool _isStagePath(String path) {
    if (!path.startsWith('$_workspace/') ||
        !DownloadTask._isOutputEntry(path)) {
      return false;
    }
    final pieces = path.substring(_workspace.length + 1).split('/');
    return pieces.length == 2 &&
        RegExp(r'^[0-9a-f]{64}$').hasMatch(pieces.first) &&
        (pieces.last == 'stage' ||
            RegExp(r'^[1-9][0-9]*$').hasMatch(pieces.last));
  }

  @override
  String get id => comicId;
  @override
  ComicType get comicType => ComicType(sourceKey.hashCode);
  @override
  String get title => comic?.title ?? comicTitle ?? _plan?.workName ?? id;
  @override
  double get progress => _totalBytes == 0 ? 0 : _downloadedBytes / _totalBytes;
  @override
  int get speed => currentSpeed;
  @override
  bool get isPaused => _token == null;
  @override
  bool get isWaitingToRetry => _retry?.isWaiting == true;
  @override
  Future<void> get pendingCleanup =>
      _cancellation ?? _running ?? Future.value();
  @override
  String get message => isWaitingToRetry
      ? 'Connection interrupted. Waiting to retry...'.tl
      : _errorMessage ?? _message;
  @override
  String? get cover {
    if (_originalCover case final String relative when path != null) {
      return 'file://${p.joinAll([path!, ...relative.split('/')])}';
    }
    if (_managedCover case final String relative) {
      return 'file://${cloudOriginalDataFile(relative).path}';
    }
    return comic?.cover;
  }

  @override
  bool get _keepsOutput {
    if (super._keepsOutput) return true;
    final local = LocalManager().find(id, comicType);
    return local?.cloudOriginal != null &&
        path != null &&
        p.equals(path!, local!.baseDir);
  }

  @override
  void retryNow() => _retry?.wake();

  bool _isActive(CancelToken token) =>
      identical(_token, token) && !token.isCancelled && !_cancelled;

  void _checkActive(CancelToken token) {
    if (!_isActive(token)) throw const DownloadCancelled();
  }

  @override
  void resume() {
    if (!isPaused ||
        _cancelled ||
        LocalComicStorageGuard.instance.isExclusive) {
      return;
    }
    final previous = _running;
    final transition = LocalManager().downloadTransition;
    final token = _token = CancelToken();
    final retry = _retry = DownloadRetry(
      isActive: () => _isActive(token),
      onWaitingChanged: notifyListeners,
    );
    _errorMessage = null;
    _finalizing = false;
    _message = 'Resuming...'.tl;
    _running = () async {
      try {
        await previous;
        await transition;
        _checkActive(token);
        if (!LocalManager().mayRunDownloadTask(this)) return;
        runRecorder();
        await _download(token, retry);
      } catch (error, stack) {
        if (_isActive(token)) {
          Log.error('Cloud original download', error, stack);
          _errorMessage = 'Error: $error';
        }
      } finally {
        retry.cancel();
        if (identical(_token, token)) {
          _token = null;
          _retry = null;
          stopRecorder();
          notifyListeners();
          if (isError) LocalManager().downloadTaskFailed(this);
        }
      }
    }();
    notifyListeners();
  }

  @override
  void pause() {
    final token = _token;
    _token = null;
    token?.cancel();
    _retry?.cancel();
    _retry = null;
    stopRecorder();
    if (token != null) _message = 'Paused'.tl;
    notifyListeners();
    if (!_cancelled) {
      unawaited(
        LocalManager().saveCurrentDownloadingTasks().catchError((
          Object error,
          StackTrace stack,
        ) {
          Log.error('Download checkpoint', error, stack);
        }),
      );
    }
  }

  @override
  void cancel() {
    if (_cancelled) return;
    final manager = LocalManager();
    final wasActive = identical(manager.activeDownloadTask, this);
    _cancelled = true;
    pause();
    _cancellation = manager.cancelTask(
      this,
      wasActive: wasActive,
      stopped: _running,
      cleanOutput: (output) async {
        await _removePendingSafFile();
        await _cleanOutput(output);
        await _pruneUnreferencedStages();
        await _removeManagedCover();
      },
    );
  }

  @override
  void onNextSecond(Timer t) {
    super.onNextSecond(t);
    notifyListeners();
  }

  Future<void> _download(CancelToken token, DownloadRetry retry) async {
    for (var attempt = 0; ; attempt++) {
      try {
        await _downloadPlan(token, retry);
        return;
      } on RemoteStorageException catch (error) {
        if (error.code != 'remote_file_changed') rethrow;
        _checkActive(token);
        _plan = null;
        _inspectedCatalog = null;
        await _pruneUnreferencedStages();
        await LocalManager().saveCurrentDownloadingTasks();
        if (attempt > 0) throw 'Remote original file changed'.tl;
      }
    }
  }

  Future<void> _downloadPlan(CancelToken token, DownloadRetry retry) async {
    final manager = LocalManager();
    final existing = manager.find(id, comicType);
    if (existing != null && existing.cloudOriginal == null) {
      throw _downloadFormatConflict.tl;
    }
    final engine = RemoteLibraryEngines.forSearch(sourceKey);
    if (engine == null) throw 'Comic source is unavailable'.tl;

    // 固定计划，续传只复用原版本的区段和已发布的文件。
    final RemoteOriginalDownloadPlan plan =
        _plan ??
        await retry.run<RemoteOriginalDownloadPlan>(
          () => engine.loadOriginalDownloadPlan(
            comicId,
            chapters: chapters,
            cancelToken: token,
          ),
        );
    _checkActive(token);
    if (_plan == null || _accountKey == null) {
      final account = plan.toJson()['accountKey'] as String;
      if (_accountKey != null && _accountKey != account) {
        throw 'Remote original file changed'.tl;
      }
      _accountKey = account;
    }
    if (plan.sourceKey != sourceKey || plan.comicId != id) {
      throw const FormatException('Invalid original download identity');
    }
    _plan = plan;
    _checkPlanPaths(plan);
    final history = HistoryManager();
    _readingPosition = history.isInitialized
        ? history.find(id, comicType)?.resumePosition
        : null;
    final latest = manager.find(id, comicType);
    if (latest != null && latest.cloudOriginal == null) {
      throw _downloadFormatConflict.tl;
    }
    if (latest != null) {
      if ((path != null && !p.equals(path!, latest.baseDir)) ||
          latest.isVolumeWork !=
              (plan.kind == RemoteOriginalDownloadKind.work) ||
          (latest.originalRelativePath != null) !=
              (plan.kind == RemoteOriginalDownloadKind.archive)) {
        throw _downloadFormatConflict.tl;
      }
      path = latest.baseDir;
      _originalCover ??= latest.cover.isEmpty ? null : latest.cover;
      _chaptersOnDisk
        ..clear()
        ..addAll(latest.cloudOriginal!.chapters);
      keepDownloadedOutput();
    }
    if (path == null) {
      final output = manager.findValidDirectory(
        id,
        comicType,
        plan.workName,
        preserveOriginalName: true,
      );
      path = output.directory.path;
      _createdOutputDirectory = output.local == null;
    }
    _ensureOutputDirectory(Directory(path!));
    _totalBytes = plan.files.fold(0, (total, file) => total + file.size);
    _fileBytes.clear();
    _downloadedBytes = 0;
    await manager.saveCurrentDownloadingTasks();
    _checkActive(token);
    _finalizing = false;
    _message = 'Downloading...'.tl;
    notifyListeners();

    if (plan.kind == RemoteOriginalDownloadKind.images) {
      await _downloadImages(engine, plan, token, retry);
    } else {
      final sidecars = plan.files
          .where((file) => file.kind != RemoteOriginalDownloadFileKind.archive)
          .toList();
      for (final file in plan.files) {
        if (file.kind != RemoteOriginalDownloadFileKind.archive) continue;
        await _withOriginalFile(
          engine,
          plan,
          file,
          token,
          retry,
          (asset) => _downloadArchive(
            engine,
            plan,
            asset,
            sidecars.where(
              (sidecar) =>
                  sidecar.volumeId == null || sidecar.volumeId == file.volumeId,
            ),
            token,
            retry,
          ),
        );
      }
    }
    _checkActive(token);
    if (_chaptersOnDisk.isEmpty) {
      throw const FormatException('No readable original comic pages');
    }
    await _pruneUnreferencedStages();
    await _completeDownload(() => _isActive(token));
    if (_isActive(token)) await _removeManagedCover();
  }

  static void _checkPlanPaths(RemoteOriginalDownloadPlan plan) {
    if (plan.files.isEmpty) {
      throw const FormatException('No original comic files');
    }
    final paths = <String>{};
    for (final file in plan.files) {
      if (!DownloadTask._isOutputEntry(file.relativePath) ||
          !paths.add(
            Platform.isWindows
                ? file.relativePath.toLowerCase()
                : file.relativePath,
          ) ||
          file.size < 0) {
        throw FormatException('Invalid original file path', file.relativePath);
      }
      for (final component in file.relativePath.split('/')) {
        validateFileNameComponent(component);
      }
    }
  }

  String _assetDirectory(
    RemoteOriginalDownloadPlan plan,
    RemoteOriginalDownloadFile file,
  ) =>
      '$_workspace/${_originalDownloadKey([_accountKey, plan.libraryId, file.sourcePath, file.relativePath, file.version, file.size])}';

  Future<void> _withOriginalFile(
    RemoteLibraryEngine engine,
    RemoteOriginalDownloadPlan plan,
    RemoteOriginalDownloadFile file,
    CancelToken token,
    DownloadRetry retry,
    Future<void> Function(_CloudOriginalAsset) action,
  ) async {
    Future<void> process() async {
      _checkActive(token);
      _message = 'Downloading...'.tl;
      _setFinalizing(false);
      final root = _assetDirectory(plan, file);
      final receipt = cloudOriginalDataFile('$root/published.json');
      final target = _outputFile(file.relativePath);
      final publishedStage = await _findPublishedStage(
        receipt,
        target,
        root,
        file,
      );
      _checkActive(token);
      if (publishedStage == null && !file.canResume) {
        // 重连仅保留仍被书架读取的上一份响应。
        await _pruneUnreferencedStages(assetRoot: root);
        _checkActive(token);
      }
      final stage =
          publishedStage ??
          (file.canResume
              ? '$root/stage'
              : '$root/${DateTime.now().microsecondsSinceEpoch}');
      if (publishedStage == null &&
          _stages.add(stage) &&
          (file.kind == RemoteOriginalDownloadFileKind.archive ||
              !_keepsOutput)) {
        await LocalManager().saveCurrentDownloadingTasks();
      }
      _checkActive(token);
      final transfer = _CloudOriginalTransfer(
        directory: stage,
        size: file.size,
        chunkSize: file.canResume && file.archive?.isPdf == false
            ? 16 * 1024 * 1024
            : 2 * 1024 * 1024,
        fetch: (offset, length) => retry.run(() async {
          final bytes = await engine.readOriginalDownloadRange(
            plan,
            file,
            offset,
            length,
            cancelToken: token,
          );
          _checkActive(token);
          onData(bytes.length);
          return bytes;
        }),
        checkActive: () => _checkActive(token),
        onSaved: (bytes) {
          if (!_isActive(token)) return;
          _reportFileBytes(file.relativePath, bytes);
          if (_isActive(token) &&
              comicFileExtension(file.relativePath) == 'pdf') {
            _setFinalizing(bytes == file.size);
          }
        },
      );
      if (publishedStage != null) {
        _reportFileBytes(file.relativePath, file.size);
      } else {
        await transfer.restore();
        _checkActive(token);
        if (file.canResume && transfer.savedBytes > 0) {
          await retry.run(
            () => engine.validateOriginalDownloadFile(
              plan,
              file,
              cancelToken: token,
            ),
          );
        }
      }
      _checkActive(token);
      try {
        await action(
          _CloudOriginalAsset(
            file: file,
            transfer: transfer,
            receipt: receipt,
            target: target,
            published: publishedStage != null,
          ),
        );
      } finally {
        // PDF 预览取消可早于区段写盘结束。暂停重启、重试或清理都须等本轮停写。
        await transfer.pendingReads;
      }
    }

    if (file.canResume) {
      await process();
    } else {
      // 连接重试必须另起同一代的完整响应。
      await retry.run(process);
    }
  }

  bool _stageInOtherTask(String stage) => LocalManager()
      .downloadsWithUnfinishedOutput
      .whereType<CloudOriginalDownloadTask>()
      .any(
        (task) =>
            !identical(task, this) &&
            (task._stages.contains(stage) ||
                task._chaptersOnDisk.values.any(
                  (chapter) =>
                      chapter.indexPath != null &&
                      p.posix.dirname(chapter.indexPath!) == stage,
                )),
      );

  String? _managedPdfStage(String oldIndex) {
    final stage = p.posix.dirname(oldIndex);
    final name = p.posix.basename(oldIndex);
    if (!_isStagePath(stage) ||
        oldIndex != '$stage/$name' ||
        (name != 'reading.json' &&
            !RegExp(r'^complete(?:-[0-9a-f]{64})?\.json$').hasMatch(name))) {
      return null;
    }
    return stage;
  }

  Future<void> _retirePdfIndex(String oldIndex, String original) async {
    final stage = _managedPdfStage(oldIndex);
    if (stage == null || p.posix.basename(oldIndex) == 'reading.json') return;
    final local = LocalManager().find(id, comicType);
    final state = local?.cloudOriginal;
    if (state == null ||
        state.sourceKey != sourceKey ||
        !state.chapters.values.any(
          (chapter) => chapter.originalPath == original,
        ) ||
        _stageInOtherTask(stage)) {
      return;
    }
    final indexes = {
      for (final chapter in state.chapters.values.followedBy(
        _chaptersOnDisk.values,
      ))
        ?chapter.indexPath,
    };
    // 同代换分章只回收不再使用的完整索引。跨代目录交给已持久化的 _stages 清理。
    if (!indexes.contains(oldIndex) &&
        indexes.any((index) => p.posix.dirname(index) == stage)) {
      await cloudOriginalDataFile(oldIndex).deleteIfExists();
    }
  }

  // 只移除受管的直接子文件，保留其他内容及链接。
  Future<void> _deleteUnusedStage(String stage) async {
    if (!_isStagePath(stage)) return;
    final directory = cloudOriginalDataFile('$stage/original.part').parent;
    if (!await directory.exists()) return;
    final managed = RegExp(
      r'^(?:original\.part|page-[1-9][0-9]*\.jpg|(?:reading|available|ranges|complete(?:-[0-9a-f]{64})?)\.json(?:\.new)?)$',
    );
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is File && managed.hasMatch(p.basename(entry.path))) {
        await entry.deleteIfExists();
      }
    }
    if (await directory.list(followLinks: false).isEmpty) {
      await directory.delete();
    }
  }

  Future<void> _pruneUnreferencedStages({String? assetRoot}) async {
    final local = LocalManager().find(id, comicType);
    if (local == null && super._keepsOutput) return;
    final owner = local?.cloudOriginal?.sourceKey;
    if (owner != null && owner != sourceKey) return;
    final retained = {
      for (final chapter
          in local?.cloudOriginal?.chapters.values ??
              const <CloudOriginalLocalChapter>[])
        if (chapter.indexPath case final String indexPath)
          p.posix.dirname(indexPath),
      for (final chapter in _chaptersOnDisk.values)
        if (chapter.indexPath case final String indexPath)
          p.posix.dirname(indexPath),
    };
    for (final stage in _stages.toList()) {
      if (!_isStagePath(stage) ||
          retained.contains(stage) ||
          _stageInOtherTask(stage) ||
          assetRoot != null && !stage.startsWith('$assetRoot/')) {
        continue;
      }
      await _deleteUnusedStage(stage);
      _stages.remove(stage);
    }
  }

  void _reportFileBytes(String relative, int bytes) {
    _downloadedBytes += bytes - (_fileBytes[relative] ?? 0);
    _fileBytes[relative] = bytes;
    if (!isPaused &&
        _totalBytes > 0 &&
        _downloadedBytes == _totalBytes &&
        _plan!.files.any(
          (file) => comicFileExtension(file.relativePath) == 'pdf',
        )) {
      _setFinalizing(true);
    }
  }

  File _outputFile(String relative) {
    final segments = relative.split('/');
    var directory = Directory(path!);
    for (final segment in segments.take(segments.length - 1)) {
      directory = Directory(p.join(directory.path, segment));
      _ensureOutputDirectory(directory);
    }
    return File(p.join(directory.path, segments.last));
  }

  Future<String?> _findPublishedStage(
    File receipt,
    File target,
    String root,
    RemoteOriginalDownloadFile file,
  ) async {
    if (!await receipt.exists() ||
        DownloadTask._entryType(target.path) != FileSystemEntityType.file) {
      return null;
    }
    final record = jsonDecode(await receipt.readAsString()) as Map;
    final stage = record['stage'];
    if (record['directory'] != Directory(path!).name ||
        stage is! String ||
        !stage.startsWith('$root/') ||
        !_isStagePath(stage) ||
        await _originalFileLength(target) != file.size) {
      return null;
    }
    return stage;
  }

  Future<int> _originalFileLength(File file) async {
    final length = await file.length();
    if (length > 0 || file is! AndroidFile) return length;
    final input = await file.open();
    try {
      var total = 0;
      final buffer = Uint8List(1024 * 1024);
      for (
        var count = await input.readInto(buffer);
        count > 0;
        count = await input.readInto(buffer)
      ) {
        total += count;
      }
      return total;
    } finally {
      await input.close();
    }
  }

  Future<void> _streamOriginal(
    RemoteLibraryEngine engine,
    RemoteOriginalDownloadPlan plan,
    _CloudOriginalAsset asset,
    CancelToken token, {
    Future<void> Function()? onSaved,
    int? Function()? nextProbe,
  }) async {
    final buffer = BytesBuilder(copy: false);
    Future<void> flush() async {
      if (buffer.isEmpty) return;
      await asset.transfer.appendStreamed(buffer.takeBytes());
      _checkActive(token);
      await onSaved?.call();
    }

    await engine.streamOriginalDownloadFile(plan, asset.file, (bytes) async {
      _checkActive(token);
      onData(bytes.length);
      buffer.add(bytes);
      final probe = nextProbe?.call();
      if (buffer.length >= 512 * 1024 ||
          probe != null && asset.transfer.savedBytes + buffer.length >= probe) {
        await flush();
      }
    }, cancelToken: token);
    await flush();
    if (!asset.transfer.isComplete) {
      throw const FormatException('Incomplete original file response');
    }
    await asset.transfer.fill();
  }

  Future<void> _downloadArchive(
    RemoteLibraryEngine engine,
    RemoteOriginalDownloadPlan plan,
    _CloudOriginalAsset asset,
    Iterable<RemoteOriginalDownloadFile> sidecars,
    CancelToken token,
    DownloadRetry retry,
  ) async {
    final file = asset.file;
    final transfer = asset.transfer;
    final relativeIndex = '${transfer.directory}/reading.json';
    final relativeReady = '${transfer.directory}/available.json';
    final indexFile = cloudOriginalDataFile(relativeIndex);
    final isPdf = comicFileExtension(file.relativePath) == 'pdf';
    final saved = await indexFile.exists()
        ? await CloudOriginalLocalIndex.load(relativeIndex)
        : null;
    final hadPages = isPdf || transfer.savedBytes > 0 || asset.published;
    final available = <String>{if (hadPages) ...?saved?.availablePages};
    final extensions = <String, String>{...?saved?.imageExtensions};
    final pdfImages = <String, String>{...?saved?.pdfImages};
    if (isPdf && !asset.published) {
      available.removeWhere(
        (page) =>
            pdfImages[page] == null ||
            !cloudOriginalDataFile(pdfImages[page]!).existsSync(),
      );
    }
    var archive =
        file.archive ??
        RemoteArchiveComic(path: file.sourcePath, size: file.size);
    var pages = saved?.pages ?? _archivePages(file, archive);
    // 旁车已换版时不把旧预览按新的目录发布，也不提前覆盖旧入口。
    final changedLayout =
        isPdf &&
        saved != null &&
        archive.pdfPageCount != null &&
        _originalDownloadKey(saved.pages) !=
            _originalDownloadKey(_archivePages(file, archive));
    // 同一份原件可搭配不同的旁车分章，完整索引不能覆盖书架正在使用的页序。
    late final String completeIndex;
    var zip = saved?.zip ?? archive.index;
    var indexWritten = saved != null;

    Map<String, RemoteZipEntry> zipEntries() => {
      for (final entry in zip?.entries ?? const <RemoteZipEntry>[])
        if (!entry.isDirectory) entry.name: entry,
    };
    if (!isPdf && !asset.published && available.isNotEmpty) {
      final entries = zipEntries();
      available.removeWhere((page) {
        final entry = entries[page];
        return entry == null ||
            !transfer.hasSaved(
              entry.localHeaderOffset,
              30 + entry.compressedSize,
            );
      });
    }

    Future<void> savePages({bool complete = false}) async {
      _checkActive(token);
      final updates = <String, CloudOriginalLocalChapter>{
        for (final chapter in pages.entries)
          if (complete || chapter.value.any(available.contains))
            chapter.key: CloudOriginalLocalChapter(
              pageCount: chapter.value.length,
              originalPath: file.relativePath,
              indexPath: isPdf && complete ? completeIndex : relativeIndex,
              complete: complete,
            ),
      };
      if (updates.isEmpty) return;
      if (complete && isPdf) {
        // 旧索引仍指向可读的 JPEG。先单独落盘完整页序，再由书架一次切换。
        await _writeOriginalCheckpoint(
          cloudOriginalDataFile(completeIndex),
          CloudOriginalLocalIndex(
            pages: pages,
            availablePages: pages.values.expand((refs) => refs).toSet(),
          ).toJson(),
        );
      }
      if (complete && (isPdf || indexWritten)) {
        // 先把阅读入口切换到完整原件，期间旧入口仍能读取暂存。
        await _publishChapters(
          updates,
          token,
          replacingOriginalPath: file.relativePath,
        );
        return;
      }
      await _writeOriginalCheckpoint(cloudOriginalDataFile(relativeReady), {
        'availablePages': available.toList(),
        if (extensions.isNotEmpty) 'imageExtensions': extensions,
        if (!complete && pdfImages.isNotEmpty) 'pdfImages': pdfImages,
      });
      if (!indexWritten) {
        await _writeOriginalCheckpoint(
          indexFile,
          CloudOriginalLocalIndex(
            pages: pages,
            availablePages: const {},
            availabilityPath: relativeReady,
            zip: zip,
            partialPath: !complete && !isPdf ? transfer.relativePath : null,
          ).toJson(),
        );
        indexWritten = true;
      }
      if (!complete) {
        await _preservePreviousPages(
          updates,
          relativeIndex,
          pages,
          available,
          originalPath: file.relativePath,
        );
      }
      if (updates.isNotEmpty) {
        await _publishChapters(
          updates,
          token,
          replacingOriginalPath: complete ? file.relativePath : null,
        );
      }
    }

    Future<void> verifyPage(
      String page,
      ZipRangeRead read,
      Map<String, RemoteZipEntry> entries,
    ) async {
      _checkActive(token);
      final Uint8List data;
      if (isPdf) {
        data = await RemotePdfReader.renderPage(
          size: file.size,
          read: read,
          sourceName: file.sourcePath,
          pageNumber: int.parse(page.substring('pdf:'.length)),
          expectedPageCount: archive.pdfPageCount,
          cancelToken: token,
          // 预览只使用正常的分段路径，页提示失效后优先补齐原件。
          allowRandomAccess: false,
        );
      } else {
        final entry = entries[page];
        if (entry == null) {
          throw FormatException('Original ZIP page is unavailable', page);
        }
        data = await zip!.readEntry(entry, read, prefetch: false);
      }
      _checkActive(token);
      final ext = _imageExtension(data);
      if (isPdf && transfer.isComplete) return;
      if (isPdf) {
        final relative = '${transfer.directory}/page-${page.substring(4)}.$ext';
        final image = cloudOriginalDataFile(relative);
        await image.parent.create(recursive: true);
        await image.writeAsBytes(data, flush: true);
        pdfImages[page] = relative;
      }
      extensions[page] = ext;
      await _saveManagedCover(data, ext);
      available.add(page);
      await savePages();
      if (isPdf &&
          _isActive(token) &&
          _chaptersOnDisk.values.any(
            (chapter) => chapter.indexPath == relativeIndex,
          )) {
        _message = 'Downloading PDF, @count pages available'.tlParams({
          'count': available.length,
        });
        notifyListeners();
      }
    }

    Future<void> inspectPdf(ZipRangeRead read, {String? localPath}) async {
      if (localPath == null && archive.pdfPageCount != null) return;
      final inspected = await RemotePdfReader.inspect(
        size: file.size,
        read: read,
        sourceName: file.sourcePath,
        fallbackTitle: comicFileStem(file.relativePath),
        localPath: localPath,
        cancelToken: token,
      );
      if (archive.pdfPageCount != null &&
          archive.pdfPageCount != inspected.pageCount) {
        throw const FormatException('PDF page count changed');
      }
      // 旧检查点的 pages 只用于预览。按本次清单的有效元数据重新校验页码并分章。
      archive = RemoteArchiveComic.fromJson({
        ...archive.toJson(),
        'pdfPageCount': inspected.pageCount,
      }).withMetadata(archive.metadata ?? inspected.metadata);
      if (file.volumeId == null) _inspectedCatalog = null;
      pages = _archivePages(file, archive);
    }

    if (!asset.published) {
      if (!file.canResume) {
        final entries = zipEntries();
        final pendingZip = SplayTreeMap<int, List<String>>();
        void scheduleZip(int end, String page) =>
            (pendingZip[end] ??= []).add(page);
        for (final page in _orderedArchivePages(pages)) {
          final entry = entries[page];
          if (entry != null) {
            scheduleZip(
              entry.localHeaderOffset + 30 + entry.compressedSize,
              page,
            );
          }
        }
        var pdfOffset = math.min(file.size, 256 * 1024);
        Iterator<String>? pdfPages;
        String? pdfPage;
        var needsCompletePdf = file.requiresCompleteFile;

        Future<void> visitAvailablePages() async {
          if (isPdf) {
            if (transfer.isComplete ||
                needsCompletePdf ||
                transfer.savedBytes < pdfOffset) {
              return;
            }
            try {
              await inspectPdf(transfer.readSaved);
              if (pdfPages == null) {
                pdfPages = _orderedArchivePages(pages).iterator;
                if (pdfPages!.moveNext()) pdfPage = pdfPages!.current;
              }
              while (pdfPage != null) {
                final page = pdfPage!;
                await verifyPage(page, transfer.readSaved, entries);
                pdfPage = pdfPages!.moveNext() ? pdfPages!.current : null;
              }
            } on _OriginalBytesPending catch (pending) {
              pdfOffset = pending.end;
            } on RemotePdfFullDownloadRequired {
              needsCompletePdf = true;
            }
            return;
          }

          while (pendingZip.isNotEmpty) {
            final end = pendingZip.firstKey()!;
            if (end > transfer.savedBytes) break;
            for (final page in pendingZip.remove(end)!) {
              try {
                await verifyPage(page, transfer.readSaved, entries);
              } on _OriginalBytesPending catch (pending) {
                scheduleZip(pending.end, page);
              } on FormatException {
                throw const RemoteStorageException(
                  'The remote file changed',
                  code: 'remote_file_changed',
                );
              }
            }
          }
        }

        await _streamOriginal(
          engine,
          plan,
          asset,
          token,
          nextProbe: () => isPdf
              ? (needsCompletePdf || pdfPages != null && pdfPage == null
                    ? null
                    : pdfOffset)
              : pendingZip.firstKey(),
          onSaved: visitAvailablePages,
        );
      } else if (file.requiresCompleteFile || changedLayout) {
        await transfer.fill();
      }
      final read = file.canResume ? transfer.read : transfer.readSaved;
      if (!isPdf && zip == null) {
        archive = await archive.inspect(read, cancelToken: token);
        zip = archive.index;
        pages = _archivePages(file, archive);
      }
      final entries = zipEntries();
      if (isPdf) {
        if (!transfer.isComplete) {
          try {
            await inspectPdf(read);
            for (final page in _orderedArchivePages(pages)) {
              if (transfer.isComplete) break;
              if (!available.contains(page)) {
                await verifyPage(page, read, entries);
              }
            }
          } on RemotePdfFullDownloadRequired {
            // 文档修复或页面提示无法推进时，下面统一补齐并校验本地文件。
          }
        }
      } else {
        final pending = _orderedArchivePages(
          pages,
        ).where((page) => !available.contains(page));
        final prefetchEnds = file.canResume
            ? _zipPrefetchEnds([
                for (final page in pending) ?entries[page],
              ], file.size)
            : const <String, int>{};
        for (final page in pending) {
          final end = prefetchEnds[page];
          await verifyPage(
            page,
            end == null
                ? read
                : (offset, length) =>
                      transfer.read(offset, length, prefetchEnd: end),
            entries,
          );
        }
        if (pages.isEmpty ||
            pages.values
                .expand((entries) => entries)
                .any((page) => !available.contains(page))) {
          throw const FormatException('Original comic pages are incomplete');
        }
      }
      await transfer.fill();
      if (zip case final expected?) {
        final actualIndex = await RemoteZipIndex.read(
          fileSize: file.size,
          read: transfer.readSaved,
        );
        if (_originalDownloadKey(expected.toJson()) !=
            _originalDownloadKey(actualIndex.toJson())) {
          throw const RemoteStorageException(
            'The remote file changed',
            code: 'remote_file_changed',
          );
        }
      }
    }

    if (isPdf) {
      _checkActive(token);
      _setFinalizing(true);
      // 发布回执可能早于书架写入，恢复时也必须重新打开实际文件。
      final original = asset.published ? asset.target : transfer.file;
      await inspectPdf(
        asset.published ? localPdfRangeReader(original) : transfer.readSaved,
        localPath: original.path,
      );
      completeIndex =
          '${transfer.directory}/complete-${_originalDownloadKey(pages)}.json';
      if (pages.isEmpty || pages.values.any((refs) => refs.isEmpty)) {
        throw const FormatException('Original comic pages are incomplete');
      }
    }
    for (final sidecar in sidecars) {
      await _copyStandalone(engine, plan, sidecar, token, retry);
    }
    _checkActive(token);
    if (isPdf) _setFinalizing(true);
    await _publishFile(asset, token);
    await savePages(complete: true);
    if (isPdf && _stageInOtherTask(transfer.directory)) return;
    await transfer.removeStagedBytes();
    if (isPdf &&
        !_chaptersOnDisk.values.any(
          (chapter) => chapter.indexPath == relativeIndex,
        )) {
      // 只清理这一代的预览文件，保留完整索引和仍由其他章节引用的目录。
      for (final pdfImage in pdfImages.values) {
        if (p.posix.dirname(pdfImage) == transfer.directory &&
            RegExp(
              r'^page-[1-9][0-9]*\.jpg$',
            ).hasMatch(p.posix.basename(pdfImage))) {
          await cloudOriginalDataFile(pdfImage).deleteIfExists();
        }
      }
      await indexFile.deleteIfExists();
      await cloudOriginalDataFile(relativeReady).deleteIfExists();
    }
    // 后续卷可能已收齐但尚未发布，整项成功后再统一回收其他代。
    await _pruneUnreferencedStages(assetRoot: _assetDirectory(plan, file));
  }

  Map<String, List<String>> _archivePages(
    RemoteOriginalDownloadFile file,
    RemoteArchiveComic archive,
  ) {
    if (file.volumeId case final String volume) {
      final pages = archive.isPdf
          ? List.generate(
              archive.pdfPageCount ?? 0,
              (index) => 'pdf:${index + 1}',
            )
          : archive.epubPages ??
                archive.chapterImages.values.expand((pages) => pages).toList();
      return pages.isEmpty ? {} : {volume: pages};
    }
    if (archive.chapterTitles.isNotEmpty &&
        (archive.chapterTitles.length > 1 ||
            !archive.chapterTitles.containsKey(rootChapterId))) {
      _inspectedCatalog = ComicChapters(archive.chapterTitles);
    }
    return {
      for (final chapter in archive.chapterImages.entries)
        _localChapterId(chapter.key): chapter.value,
    };
  }

  Iterable<String> _orderedArchivePages(Map<String, List<String>> pages) {
    final selected = chapters?.map(_localChapterId).toSet();
    final preferred = _preferredChapter();
    final chapter = pages[preferred];
    return <String>{
      if (chapter != null && (selected?.contains(preferred) ?? true))
        ..._preferredPages(chapter),
      if (selected != null)
        for (final chapter in pages.entries)
          if (selected.contains(chapter.key)) ...chapter.value,
      ...pages.values.expand((entries) => entries),
    };
  }

  // 仅按物理位置合并相邻页，不改变历史页优先的校验和发布顺序。
  Map<String, int> _zipPrefetchEnds(List<RemoteZipEntry> entries, int size) {
    if (entries.isEmpty) return const {};
    final first = entries.first;
    entries.sort((a, b) => a.localHeaderOffset.compareTo(b.localHeaderOffset));
    final ends = <String, int>{};
    var nextHeader = size;
    var runEnd = size;
    for (final entry in entries.reversed) {
      // 文件名、扩展字段及描述符预留 4 KiB。更大的间隔留到最后补齐，
      // 实际数据边界仍由 readEntry 解析本地头，超出预留时按需续读。
      final limit = entry.localHeaderOffset + 30 + entry.compressedSize + 4096;
      if (limit < nextHeader) runEnd = limit;
      ends[entry.name] = entry == first ? math.min(limit, nextHeader) : runEnd;
      nextHeader = entry.localHeaderOffset;
    }
    return ends;
  }

  String _localChapterId(String chapter) =>
      _catalog == null && chapter == rootChapterId ? '' : chapter;

  String? _preferredChapter() {
    final position = _readingPosition;
    if (position == null) return null;
    final catalog = _catalog;
    if (catalog == null) return '';
    return position.chapterId ??
        readingCatalogFromComicChapters(
          catalog,
        )?.rebasePosition(position).chapterId;
  }

  Iterable<String> _preferredPages(List<String> pages) {
    final index = _readingPosition!.page - 1;
    return index < 0 || index >= pages.length
        ? const []
        : pages.skip(index).take(3);
  }

  Future<void> _preservePreviousPages(
    Map<String, CloudOriginalLocalChapter> updates,
    String newIndex,
    Map<String, List<String>> pages,
    Set<String> available, {
    String? originalPath,
  }) async {
    for (final entry in _chaptersOnDisk.entries) {
      final chapter = entry.key;
      final old = entry.value;
      if (!(pages.containsKey(chapter) ||
          originalPath != null && old.originalPath == originalPath)) {
        continue;
      }
      final oldIndex = old.indexPath;
      if (oldIndex == newIndex) continue;
      if (old.complete || oldIndex == null || pages[chapter] == null) {
        updates.clear();
        return;
      }
      final previous = await CloudOriginalLocalIndex.load(oldIndex);
      final oldPages = previous.pages[chapter] ?? const [];
      final newPages = pages[chapter]!;
      // 等到新代拥有同样的可用页，或整件完成，才替换旧代的读入口。
      if (oldPages.length != newPages.length ||
          oldPages.indexed.any(
            (item) =>
                previous.availablePages.contains(item.$2) &&
                (newPages[item.$1] != item.$2 || !available.contains(item.$2)),
          )) {
        updates.clear();
        return;
      }
    }
  }

  Future<void> _downloadImages(
    RemoteLibraryEngine engine,
    RemoteOriginalDownloadPlan plan,
    CancelToken token,
    DownloadRetry retry,
  ) async {
    final files = {for (final file in plan.files) file.relativePath: file};
    final copied = <String>{};
    Future<void> copyOnce(RemoteOriginalDownloadFile file) async {
      if (copied.add(file.relativePath)) {
        await _copyStandalone(engine, plan, file, token, retry);
      }
    }

    final sidecars = plan.files.where(
      (file) =>
          file.kind == RemoteOriginalDownloadFileKind.cover ||
          file.kind == RemoteOriginalDownloadFileKind.metadata,
    );
    final preferred = _preferredChapter();
    final chapterOrder = <String>{
      if (preferred != null) preferred.isEmpty ? rootChapterId : preferred,
      ...plan.chapterFiles.keys,
    };
    for (final chapterId in chapterOrder) {
      final chapterPages = plan.chapterFiles[chapterId];
      if (chapterPages == null) continue;
      final chapter = MapEntry(chapterId, chapterPages);
      final key = _localChapterId(chapter.key);
      final pages = {key: chapter.value};
      final chapterWorkspace =
          '$_workspace/images-${_originalDownloadKey([
            key,
            for (final image in chapter.value) [image, files[image]!.version],
          ])}';
      final relative = '$chapterWorkspace.json';
      final readiness = '$chapterWorkspace.available.json';
      final index = cloudOriginalDataFile(relative);
      var indexWritten = await index.exists();
      final available = indexWritten
          ? (await CloudOriginalLocalIndex.load(
              relative,
            )).availablePages.toSet()
          : <String>{};

      Future<void> publish({bool complete = false}) async {
        if (available.isEmpty) return;
        _checkActive(token);
        await _writeOriginalCheckpoint(cloudOriginalDataFile(readiness), {
          'availablePages': available.toList(),
        });
        if (!indexWritten) {
          await _writeOriginalCheckpoint(
            index,
            CloudOriginalLocalIndex(
              pages: pages,
              availablePages: const {},
              availabilityPath: readiness,
            ).toJson(),
          );
          indexWritten = true;
        }
        final updates = {
          key: CloudOriginalLocalChapter(
            pageCount: chapter.value.length,
            indexPath: relative,
            complete: complete,
          ),
        };
        if (!complete) {
          await _preservePreviousPages(updates, relative, pages, available);
        }
        if (updates.isNotEmpty) await _publishChapters(updates, token);
      }

      for (final image in <String>{
        if (preferred == key) ..._preferredPages(chapter.value),
        ...chapter.value,
      }) {
        await copyOnce(files[image]!);
        _checkActive(token);
        _originalCover ??= image;
        if (available.add(image) || !_chaptersOnDisk.containsKey(key)) {
          await publish();
        }
      }
      for (final sidecar in sidecars) {
        if (sidecar.chapterId == null || sidecar.chapterId == chapter.key) {
          await copyOnce(sidecar);
        }
      }
      await publish(complete: true);
    }
    for (final file in plan.files) {
      await copyOnce(file);
    }
  }

  Future<void> _copyStandalone(
    RemoteLibraryEngine engine,
    RemoteOriginalDownloadPlan plan,
    RemoteOriginalDownloadFile file,
    CancelToken token,
    DownloadRetry retry,
  ) => _withOriginalFile(engine, plan, file, token, retry, (asset) async {
    if (!asset.published) {
      final transfer = asset.transfer;
      if (file.canResume) {
        await transfer.fill();
      } else {
        await _streamOriginal(engine, plan, asset, token);
      }
      if (file.kind == RemoteOriginalDownloadFileKind.image ||
          file.kind == RemoteOriginalDownloadFileKind.cover) {
        _imageExtension(await transfer.readSaved(0, math.min(512, file.size)));
      }
    }
    await _publishFile(asset, token);
    if (!asset.published) {
      final stage = asset.transfer.directory;
      await asset.transfer.removeStagedBytes();
      _stages.remove(stage);
    }
    _checkActive(token);
    if (file.kind == RemoteOriginalDownloadFileKind.cover &&
        (file.volumeId == null || _originalCover == null)) {
      _originalCover = file.relativePath;
    }
  });

  String _imageExtension(Uint8List bytes) {
    final type = detectFileType(bytes);
    final ext = type.ext.substring(1);
    if (!comicImageExtensions.contains(ext)) {
      throw UnsupportedDownloadImage(type.mime);
    }
    return ext;
  }

  Future<void> _saveManagedCover(Uint8List bytes, String extension) async {
    if (_managedCover != null || _originalCover != null) return;
    final relative = '$_workspace/cover.$extension';
    final target = cloudOriginalDataFile(relative);
    await target.parent.create(recursive: true);
    await target.writeAsBytes(bytes, flush: true);
    _managedCover = relative;
  }

  Future<void> _removeManagedCover() async {
    final relative = _managedCover;
    if (relative == null) return;
    await cloudOriginalDataFile(relative).deleteIgnoreError();
    _managedCover = null;
  }

  Future<void> _publishFile(
    _CloudOriginalAsset asset,
    CancelToken token,
  ) async {
    _checkActive(token);
    if (asset.published) {
      if (_pendingSafFile == asset.file.relativePath) {
        _pendingSafFile = null;
        await LocalManager().saveCurrentDownloadingTasks();
      }
      return;
    }
    final relative = asset.file.relativePath;
    final target = asset.target;
    final source = asset.transfer.file;
    var type = DownloadTask._entryType(target.path);
    final ownsPending =
        _pendingSafFile == relative && _createdOutputFiles.contains(relative);
    if (ownsPending &&
        target is! AndroidFile &&
        type == FileSystemEntityType.file) {
      // SAF 写到一半迁库时，原生目标仍由这次发布持有。
      await target.delete();
      type = FileSystemEntityType.notFound;
    }
    if (type == FileSystemEntityType.file && !ownsPending) {
      // 崩溃可能发生在完整文件落地与登记之间。只有逐字节一致才能接纳。
      if (await _originalFileLength(target) != asset.file.size ||
          await _digestOriginal(target, token) !=
              await _digestOriginal(source, token)) {
        throw FileSystemException(
          'Existing original file differs',
          target.path,
        );
      }
    } else if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw FileSystemException('Invalid original output file', target.path);
    } else if (target is AndroidFile) {
      _pendingSafFile = relative;
      await LocalManager().saveCurrentDownloadingTasks();
      await _writeOutputFile(
        target,
        () => copyFileBytesChecked(
          source,
          target,
          checkStop: () => _checkActive(token),
        ),
        () => _isActive(token),
      );
    } else {
      final temporaryDirectory = Directory(
        p.join(Directory(path!).parent.path, '.cloud-original-publish'),
      );
      if (DownloadTask._entryType(temporaryDirectory.path) ==
          FileSystemEntityType.notFound) {
        await temporaryDirectory.create();
      }
      if (DownloadTask._entryType(temporaryDirectory.path) !=
          FileSystemEntityType.directory) {
        throw FileSystemException(
          'Invalid original publication directory',
          temporaryDirectory.path,
        );
      }
      final copy = File(
        p.join(
          temporaryDirectory.path,
          _originalDownloadKey(asset.transfer.relativePath),
        ),
      );
      try {
        await copyFileBytesChecked(
          source,
          copy,
          checkStop: () => _checkActive(token),
        );
        _checkActive(token);
        if (DownloadTask._entryType(target.path) !=
            FileSystemEntityType.notFound) {
          throw FileSystemException(
            'Original filename is already in use',
            target.path,
          );
        }
        copy.renameSync(target.path);
        _createdOutputFiles.add(relative);
      } finally {
        await copy.deleteIfExists();
      }
    }
    await _writeOriginalCheckpoint(asset.receipt, {
      'directory': Directory(path!).name,
      'stage': asset.transfer.directory,
    });
    if (_pendingSafFile == relative) {
      _pendingSafFile = null;
      await LocalManager().saveCurrentDownloadingTasks();
    }
  }

  Future<Digest> _digestOriginal(File file, CancelToken token) async {
    final input = await file.open();
    final buffer = Uint8List(1024 * 1024);
    Stream<List<int>> chunks() async* {
      final length = await _originalFileLength(file);
      var read = 0;
      while (read < length) {
        _checkActive(token);
        final count = await input.readInto(
          buffer,
          0,
          math.min(buffer.length, length - read),
        );
        if (count <= 0) {
          throw FileSystemException('Incomplete original file read', file.path);
        }
        read += count;
        yield Uint8List.sublistView(buffer, 0, count);
      }
    }

    try {
      return await sha256.bind(chunks()).single;
    } finally {
      await input.close();
    }
  }

  Future<void> _removePendingSafFile() async {
    final relative = _pendingSafFile;
    if (relative == null ||
        path == null ||
        !_createdOutputFiles.contains(relative)) {
      return;
    }
    final target = DownloadTask._findOutputEntry(path!, relative);
    if (target != null &&
        DownloadTask._entryType(target) == FileSystemEntityType.file) {
      final output = File(target);
      final plan = _plan;
      final file = plan?.files
          .where((file) => file.relativePath == relative)
          .firstOrNull;
      if (plan != null && file != null) {
        final root = _assetDirectory(plan, file);
        final published = await _findPublishedStage(
          cloudOriginalDataFile('$root/published.json'),
          output,
          root,
          file,
        );
        if (published != null) return;
      }
      await output.delete();
    }
  }

  Future<void> _publishChapters(
    Map<String, CloudOriginalLocalChapter> chapters,
    CancelToken token, {
    String? replacingOriginalPath,
  }) async {
    _checkActive(token);
    final removesChapter =
        replacingOriginalPath != null &&
        _chaptersOnDisk.entries.any(
          (entry) =>
              entry.value.originalPath == replacingOriginalPath &&
              !chapters.containsKey(entry.key),
        );
    if (!removesChapter &&
        chapters.entries.every((entry) {
          final previous = _chaptersOnDisk[entry.key];
          final chapter = entry.value;
          return previous?.indexPath == chapter.indexPath &&
              previous?.pageCount == chapter.pageCount &&
              previous?.originalPath == chapter.originalPath &&
              previous?.complete == chapter.complete;
        })) {
      notifyListeners();
      return;
    }
    final next = <String, CloudOriginalLocalChapter>{
      for (final entry in _chaptersOnDisk.entries)
        if (replacingOriginalPath == null ||
            entry.value.originalPath != replacingOriginalPath)
          entry.key: entry.value,
      ...chapters,
    };
    // 新建任务不会继承取消任务的 _stages，切换前只记录即将被同一原件替换的索引。
    final replaced = <String, String>{};
    for (final entry in _chaptersOnDisk.entries) {
      final old = entry.value;
      final path = old.originalPath;
      final index = old.indexPath;
      if (path == null || index == null || comicFileExtension(path) != 'pdf') {
        continue;
      }
      final replacement = chapters[entry.key];
      if ((replacingOriginalPath == path ||
              replacement?.originalPath == path) &&
          replacement?.indexPath != index) {
        replaced[index] = path;
      }
    }
    final manager = LocalManager();
    var addedStage = false;
    if (replaced.isNotEmpty) {
      final current = manager.find(id, comicType)?.cloudOriginal;
      if (current != null && current.sourceKey == sourceKey) {
        for (final entry in replaced.entries) {
          final stage = _managedPdfStage(entry.key);
          if (stage == null || _stages.contains(stage)) continue;
          final original = entry.value;
          if (!current.chapters.values.any(
            (old) => old.originalPath == original && old.indexPath == entry.key,
          )) {
            continue;
          }
          // 同一原件的新代确实接替旧代，且其他章节也不再沿用旧目录。
          if (next.values.any(
            (chapter) =>
                chapter.indexPath != null &&
                p.posix.dirname(chapter.indexPath!) == stage,
          )) {
            continue;
          }
          if (chapters.values.any(
            (chapter) =>
                chapter.originalPath == original &&
                chapter.indexPath != null &&
                _managedPdfStage(chapter.indexPath!) != null,
          )) {
            _stages.add(stage);
            addedStage = true;
          }
        }
      }
    }

    Future<void> publish() {
      _checkActive(token);
      final comic = _localComic(next);
      return replacingOriginalPath == null
          ? manager.add(comic)
          : manager.replaceCloudOriginalChapters(comic, replacingOriginalPath);
    }

    if (!super._keepsOutput) {
      _publishingOutput = true;
      try {
        await manager.saveCurrentDownloadingTasks();
        await publish();
        keepDownloadedOutput();
      } finally {
        _publishingOutput = false;
      }
    } else {
      // 切库后旧路径不再能从书架取得。先记入任务，删除失败时重启仍可重试。
      if (addedStage) await manager.saveCurrentDownloadingTasks();
      await publish();
    }
    _chaptersOnDisk
      ..clear()
      ..addAll(next);
    notifyListeners();
    for (final entry in replaced.entries) {
      await _retirePdfIndex(entry.key, entry.value);
    }
  }

  ComicChapters? get _catalog {
    final plan = _plan;
    if (plan == null) return comic?.chapters;
    if (_inspectedCatalog case final inspected?
        when plan.kind == RemoteOriginalDownloadKind.archive &&
            plan.chapters.keys.singleOrNull == rootChapterId) {
      return inspected;
    }
    if (plan.kind == RemoteOriginalDownloadKind.images &&
        plan.chapters.keys.singleOrNull == rootChapterId) {
      return null;
    }
    if (plan.chapters.isEmpty) return _inspectedCatalog ?? comic?.chapters;
    return ComicChapters.fromJson(plan.chapters);
  }

  @override
  LocalComic toLocalComic() => _localComic(_chaptersOnDisk);

  LocalComic _localComic(Map<String, CloudOriginalLocalChapter> chapters) {
    final plan = _plan!;
    final existing = LocalManager().find(id, comicType);
    return LocalComic(
      id: id,
      title: title,
      subtitle:
          comic?.subTitle ?? plan.metadata?.author ?? existing?.subtitle ?? '',
      tags:
          comic?.plainTags ?? plan.metadata?.tags ?? existing?.tags ?? const [],
      description:
          comic?.description ??
          plan.metadata?.description ??
          existing?.description ??
          '',
      bangumiSubjectId:
          int.tryParse(comic?.externalIds['bangumi'] ?? '') ??
          plan.metadata?.bangumiSubjectId ??
          existing?.bangumiSubjectId,
      directory: existing?.directory ?? Directory(path!).name,
      chapters: _catalog ?? existing?.chapters,
      cover: _originalCover ?? existing?.cover ?? '',
      comicType: comicType,
      createdAt: existing?.createdAt ?? _createdAt,
      downloadedChapters: [
        for (final chapter in chapters.entries)
          if (chapter.value.complete) chapter.key,
      ],
      originalFileName: plan.kind == RemoteOriginalDownloadKind.archive
          ? plan.files
                .firstWhere(
                  (file) => file.kind == RemoteOriginalDownloadFileKind.archive,
                )
                .relativePath
          : null,
      isVolumeWork: plan.kind == RemoteOriginalDownloadKind.work,
      chapterPageCounts: comic?.chapterPageCounts ?? const {},
      cloudOriginal: CloudOriginalLocalState(chapters, sourceKey: sourceKey),
    );
  }

  @override
  Map<String, dynamic> toJson() => {
    'type': 'CloudOriginalDownloadTask',
    'source': sourceKey,
    'comicId': id,
    'comicTitle': comicTitle,
    if (comic case final details?)
      'comic': {
        ...details.toJson(),
        'subtitle': details.subTitle,
        'maxPage': details.maxPage,
      },
    'chapters': chapters,
    'path': path,
    'plan': _plan?.toJson(),
    'inspectedCatalog': _inspectedCatalog?.toJson(),
    'accountKey': _accountKey,
    'managedCover': _managedCover,
    'originalCover': _originalCover,
    'pendingSafFile': _pendingSafFile,
    'downloadedBytes': _downloadedBytes,
    'totalBytes': _totalBytes,
    'stages': _stages.toList(),
    ..._checkpointToJson(),
  };

  static CloudOriginalDownloadTask fromJson(Map<String, dynamic> json) {
    final task =
        CloudOriginalDownloadTask(
            sourceKey: json['source'] as String,
            comicId: json['comicId'] as String,
            comicTitle: json['comicTitle'] as String?,
            comic: json['comic'] == null
                ? null
                : ComicDetails.fromJson(json['comic'] as Map<String, dynamic>),
            chapters: ListOrNull.from(json['chapters']),
          )
          ..path = json['path'] as String?
          .._plan = json['plan'] == null
              ? null
              : RemoteOriginalDownloadPlan.fromJson(
                  json['plan'] as Map<String, dynamic>,
                )
          .._accountKey = json['accountKey'] as String?
          .._inspectedCatalog = ComicChapters.fromJsonOrNull(
            json['inspectedCatalog'],
          )
          .._managedCover = json['managedCover'] as String?
          .._originalCover = json['originalCover'] as String?
          .._pendingSafFile = json['pendingSafFile'] as String?
          .._downloadedBytes = json['downloadedBytes'] as int? ?? 0
          .._totalBytes = json['totalBytes'] as int? ?? 0
          .._restoreCheckpoint(json);
    task._stages.addAll(
      DownloadTask._readOutputEntries(json['stages']).where(task._isStagePath),
    );
    if (task._managedCover case final String cover
        when p.posix.dirname(cover) != task._workspace ||
            comicFileStem(cover) != 'cover' ||
            !isComicImageFileName(cover)) {
      task._managedCover = null;
    }
    if (task._originalCover case final String cover
        when !DownloadTask._isOutputEntry(cover)) {
      task._originalCover = null;
    }
    return task;
  }
}

class _CloudOriginalAsset {
  const _CloudOriginalAsset({
    required this.file,
    required this.transfer,
    required this.receipt,
    required this.target,
    required this.published,
  });

  final RemoteOriginalDownloadFile file;
  final _CloudOriginalTransfer transfer;
  final File receipt;
  final File target;
  final bool published;
}
