part of 'remote_library_engine.dart';

enum RemoteOriginalDownloadKind { archive, work, images }

enum RemoteOriginalDownloadFileKind { archive, image, cover, metadata }

/// 作品清单可随下载任务持久化，只保存源内身份和文件信息。
class RemoteOriginalDownloadPlan {
  RemoteOriginalDownloadPlan._({
    required this.comicId,
    required this.sourceKey,
    required this.libraryId,
    required String accountKey,
    required this.sourceDirectory,
    required this.workName,
    required this.kind,
    required List<RemoteOriginalDownloadFile> files,
    required Map<String, dynamic> chapters,
    required Map<String, List<String>> chapterFiles,
    this.metadata,
  }) : _accountKey = accountKey,
       files = List.unmodifiable(files),
       chapters = Map.unmodifiable({
         for (final entry in chapters.entries)
           entry.key: entry.value is Map
               ? Map<String, String>.unmodifiable(entry.value as Map)
               : entry.value,
       }),
       chapterFiles = Map.unmodifiable(
         chapterFiles.map(
           (id, paths) => MapEntry(id, List<String>.unmodifiable(paths)),
         ),
       ) {
    if (normalizeRemoteDirectory(sourceDirectory) != sourceDirectory ||
        files.any(
          (file) => file.sourcePath != '$sourceDirectory${file.relativePath}',
        ) ||
        files.map((file) => file.relativePath).toSet().length != files.length) {
      throw const FormatException('Invalid remote original download paths');
    }
  }

  final String comicId;
  final String sourceKey;
  final String libraryId;
  final String _accountKey;
  final String sourceDirectory;
  final String workName;
  final RemoteOriginalDownloadKind kind;
  final List<RemoteOriginalDownloadFile> files;
  final ComicMetaData? metadata;

  /// 与在线源一致的章节或分卷标题，保留版本分组。
  final Map<String, dynamic> chapters;

  /// 从在线章节 ID 到原件相对路径。图片目录的列表保持正文阅读顺序。
  /// 无章节的图片也使用 rootChapterId 作为键，文件路径仍在实际根目录。
  final Map<String, List<String>> chapterFiles;

  Map<String, dynamic> toJson() => {
    'comicId': comicId,
    'sourceKey': sourceKey,
    'libraryId': libraryId,
    'accountKey': _accountKey,
    'sourceDirectory': sourceDirectory,
    'workName': workName,
    'kind': kind.name,
    'files': files.map((file) => file.toJson()).toList(),
    'chapters': chapters,
    'chapterFiles': chapterFiles,
    if (metadata != null) 'metadata': metadata!.toJson(),
  };

  factory RemoteOriginalDownloadPlan.fromJson(Map<String, dynamic> json) =>
      RemoteOriginalDownloadPlan._(
        comicId: json['comicId'] as String,
        sourceKey: json['sourceKey'] as String,
        libraryId: json['libraryId'] as String,
        accountKey: json['accountKey'] as String,
        sourceDirectory: json['sourceDirectory'] as String,
        workName: json['workName'] as String,
        kind: RemoteOriginalDownloadKind.values.byName(json['kind'] as String),
        files: [
          for (final file in json['files'] as List)
            RemoteOriginalDownloadFile.fromJson(
              Map<String, dynamic>.from(file as Map),
            ),
        ],
        chapters: Map<String, dynamic>.from(json['chapters'] as Map),
        chapterFiles: {
          for (final entry in (json['chapterFiles'] as Map).entries)
            entry.key as String: List<String>.from(entry.value as List),
        },
        metadata: json['metadata'] == null
            ? null
            : ComicMetaData.fromJson(
                Map<String, dynamic>.from(json['metadata'] as Map),
              ),
      );
}

/// 单个远端原件或源已存在的旁车。
class RemoteOriginalDownloadFile {
  RemoteOriginalDownloadFile._({
    required this.sourcePath,
    required this.relativePath,
    required this.size,
    required this.kind,
    required bool supportsRanges,
    required String? eTag,
    required int? modifiedAt,
    required String? generation,
    required List<_OriginalRangeCheck> checks,
    this.archive,
    this.volumeId,
    this.chapterId,
    this.requiresCompleteFile = false,
  }) : _supportsRanges = supportsRanges,
       _eTag = eTag,
       _modifiedAt = modifiedAt,
       _generation = generation,
       _checks = List.unmodifiable(checks) {
    for (final segment in relativePath.split('/')) {
      validateFileNameComponent(segment);
    }
    if (size < 0 ||
        _checks.any(
          (check) =>
              check.offset < 0 ||
              check.length <= 0 ||
              check.length > size - check.offset,
        )) {
      throw const FormatException(
        'Invalid original file size or validation range',
      );
    }
  }

  final String sourcePath;
  final String relativePath;
  final int size;
  final RemoteOriginalDownloadFileKind kind;
  final bool _supportsRanges;
  final String? _eTag;
  final int? _modifiedAt;
  final String? _generation;
  final List<_OriginalRangeCheck> _checks;

  /// 可按已完成偏移继续，恢复前必须复核下载版本。
  bool get canResume =>
      _supportsRanges &&
      (_eTag != null || _modifiedAt != null && _checks.isNotEmpty);

  late final String version = sha256
      .convert(
        utf8.encode(
          jsonEncode([
            sourcePath,
            size,
            _eTag,
            _modifiedAt,
            _generation,
            for (final check in _checks) check.toJson(),
          ]),
        ),
      )
      .toString();

  final RemoteArchiveComic? archive;

  /// 分卷正文或该卷专属旁车的在线卷 ID。
  final String? volumeId;

  /// 图片章节正文或章节专属旁车所属的实际目录 ID。
  final String? chapterId;

  /// 需要完整文件后才能修复索引的 PDF。
  final bool requiresCompleteFile;

  Map<String, dynamic> toJson() => {
    'sourcePath': sourcePath,
    'relativePath': relativePath,
    'size': size,
    'kind': kind.name,
    'version': version,
    'supportsRanges': _supportsRanges,
    if (_eTag != null) 'eTag': _eTag,
    if (_modifiedAt != null) 'modifiedAt': _modifiedAt,
    if (_generation != null) 'generation': _generation,
    if (_checks.isNotEmpty)
      'checks': _checks.map((check) => check.toJson()).toList(),
    if (archive != null) 'archive': archive!.toJson(),
    if (volumeId != null) 'volumeId': volumeId,
    if (chapterId != null) 'chapterId': chapterId,
    if (requiresCompleteFile) 'requiresCompleteFile': true,
  };

  factory RemoteOriginalDownloadFile.fromJson(Map<String, dynamic> json) =>
      RemoteOriginalDownloadFile._(
        sourcePath: json['sourcePath'] as String,
        relativePath: json['relativePath'] as String,
        size: json['size'] as int,
        kind: RemoteOriginalDownloadFileKind.values.byName(
          json['kind'] as String,
        ),
        supportsRanges: json['supportsRanges'] as bool,
        eTag: json['eTag'] as String?,
        modifiedAt: json['modifiedAt'] as int?,
        generation: json['generation'] as String?,
        checks: [
          for (final check in (json['checks'] as List? ?? const []))
            _OriginalRangeCheck.fromJson(check as List),
        ],
        archive: json['archive'] == null
            ? null
            : RemoteArchiveComic.fromJson(
                Map<String, dynamic>.from(json['archive'] as Map),
              ),
        volumeId: json['volumeId'] as String?,
        chapterId: json['chapterId'] as String?,
        requiresCompleteFile: json['requiresCompleteFile'] == true,
      );
}

class _OriginalRangeCheck {
  const _OriginalRangeCheck(this.offset, this.length, this.digest);

  final int offset;
  final int length;
  final String digest;

  void verify(Digest actual) {
    if (actual.toString() != digest) _originalFileChanged();
  }

  List<Object> toJson() => [offset, length, digest];

  factory _OriginalRangeCheck.fromJson(List<dynamic> json) =>
      _OriginalRangeCheck(json[0] as int, json[1] as int, json[2] as String);
}

Future<RemoteOriginalDownloadPlan> _loadRemoteOriginalDownloadPlan(
  RemoteLibraryEngine engine,
  String comicId,
  List<String>? chapters,
  CancelToken? cancelToken,
) => _runOriginalDownloadOperation(engine, cancelToken, (token) {
  final config = engine._config;
  if (!config.isValid) {
    throw const FormatException('Invalid remote comic library configuration');
  }
  return _OriginalDownloadPlanner(
    engine,
    config,
    token,
    chapters?.toSet(),
  ).load(comicId);
});

Future<Uint8List> _readRemoteOriginalDownloadRange(
  RemoteLibraryEngine engine,
  RemoteOriginalDownloadPlan plan,
  RemoteOriginalDownloadFile file,
  int offset,
  int length,
  CancelToken? cancelToken,
) => _runOriginalDownloadOperation(engine, cancelToken, (token) async {
  final config = _originalDownloadConfig(engine, plan, file);
  if (!file.canResume) _originalVersionUnavailable();
  final reader =
      engine._state.originalReaders[file] ??
      await _verifyOriginalDownloadFile(engine, config, file, token);
  try {
    final bytes = file.kind == RemoteOriginalDownloadFileKind.archive
        ? await engine._readArchiveDownloadRange(
            config,
            file,
            reader,
            offset,
            length,
            token,
          )
        : await reader.read(offset, length, cancelToken: token);
    for (final check in file._checks) {
      final start = check.offset - offset;
      final end = start + check.length;
      if (start >= 0 && end <= length) {
        check.verify(sha256.convert(Uint8List.sublistView(bytes, start, end)));
      }
    }
    return bytes;
  } on RemoteStorageException catch (error) {
    if (error.code == 'remote_file_changed') {
      engine._state.originalReaders[file] = null;
    }
    rethrow;
  }
});

Future<void> _validateRemoteOriginalDownloadFile(
  RemoteLibraryEngine engine,
  RemoteOriginalDownloadPlan plan,
  RemoteOriginalDownloadFile file,
  CancelToken? cancelToken,
) => _runOriginalDownloadOperation(engine, cancelToken, (token) async {
  final config = _originalDownloadConfig(engine, plan, file);
  if (!file.canResume) _originalVersionUnavailable();
  await _verifyOriginalDownloadFile(engine, config, file, token);
});

Future<RemoteRangeReader> _verifyOriginalDownloadFile(
  RemoteLibraryEngine engine,
  RemoteLibraryConfig config,
  RemoteOriginalDownloadFile file,
  CancelToken token,
) async {
  // 恢复时重新解析链接，避免创建清单时的旧直链仍能下载上一个版本。
  engine._state.originalReaders[file] = null;
  final reader = engine._fileRangeReader(
    config,
    file.sourcePath,
    size: file.size,
    expectedETag: file._eTag,
    expectedModifiedAt: file._modifiedAt,
    refreshOnFirstLink: true,
  );
  await reader.probe(cancelToken: token);
  for (final check in file._checks) {
    final bytes = await reader.read(
      check.offset,
      check.length,
      cancelToken: token,
    );
    check.verify(sha256.convert(bytes));
  }
  engine._state.originalReaders[file] = reader;
  return reader;
}

Future<void> _streamRemoteOriginalDownloadFile(
  RemoteLibraryEngine engine,
  RemoteOriginalDownloadPlan plan,
  RemoteOriginalDownloadFile file,
  Future<void> Function(Uint8List) write,
  CancelToken? cancelToken,
) => _runOriginalDownloadOperation(engine, cancelToken, (token) async {
  final config = _originalDownloadConfig(engine, plan, file);
  final reader = engine._fileRangeReader(
    config,
    file.sourcePath,
    size: file.size,
    expectedETag: file._eTag,
    expectedModifiedAt: file._modifiedAt,
    refreshOnFirstLink: true,
  );
  final checks = file._checks.map(_OriginalStreamCheck.new).toList();
  var offset = 0;
  Future<void>? writing;
  final isArchive = file.kind == RemoteOriginalDownloadFileKind.archive;
  Future<void> stream() => reader.readWholeFile(
    (chunk) async {
      if (token.isCancelled) throw token.cancelError!;
      final end = offset + chunk.length;
      for (final check in checks) {
        check.include(chunk, offset, end);
      }
      offset = end;
      await (writing = write(chunk));
    },
    allowWholeFile: !isArchive,
    cancelToken: token,
  );
  try {
    if (isArchive) {
      await engine._serializeArchiveBody(
        config,
        file.sourcePath,
        token,
        stream,
      );
    } else {
      await stream();
    }
  } finally {
    // 请求取消可能早于正在处理的磁盘写入，退出前等这一次写入结束。
    if (token.isCancelled) await writing?.catchError((Object _) {});
  }
});

class _OriginalStreamCheck implements Sink<Digest> {
  _OriginalStreamCheck(this._check);

  final _OriginalRangeCheck _check;
  late final _sink = sha256.startChunkedConversion(this);

  void include(Uint8List bytes, int offset, int end) {
    final start = math.max(offset, _check.offset);
    final checkEnd = _check.offset + _check.length;
    final stop = math.min(end, checkEnd);
    if (start >= stop) return;
    _sink.add(Uint8List.sublistView(bytes, start - offset, stop - offset));
    if (stop == checkEnd) _sink.close();
  }

  @override
  void close() {}

  @override
  void add(Digest data) => _check.verify(data);
}

Future<T> _runOriginalDownloadOperation<T>(
  RemoteLibraryEngine engine,
  CancelToken? cancelToken,
  Future<T> Function(CancelToken) action,
) async {
  engine._ensureActive();
  final caller = cancelToken ?? RemoteReadContext.current.cancelToken;
  if (caller?.isCancelled == true) throw caller!.cancelError!;
  final token = CancelToken();
  final subscription = caller?.whenCancel.asStream().listen((error) {
    if (!token.isCancelled) token.cancel(error.error);
  });
  engine._state.archiveTokens.add(token);
  try {
    final result = await RemoteReadContext(
      priority: RemoteReadPriority.preload,
      cancelToken: token,
    ).run(() => action(token));
    if (caller?.isCancelled == true) throw caller!.cancelError!;
    if (token.isCancelled) throw token.cancelError!;
    return result;
  } finally {
    engine._state.archiveTokens.remove(token);
    await subscription?.cancel();
  }
}

RemoteLibraryConfig _originalDownloadConfig(
  RemoteLibraryEngine engine,
  RemoteOriginalDownloadPlan plan,
  RemoteOriginalDownloadFile file,
) {
  final config = engine._config;
  if (!config.isValid ||
      plan.libraryId != config.libraryId ||
      plan.sourceKey != config.configuredSourceKey ||
      plan._accountKey != _originalAccountKey(config) ||
      !plan.files.contains(file)) {
    _originalFileChanged();
  }
  _checkOriginalDirectory(config, plan.sourceDirectory);
  return config;
}

String _originalAccountKey(RemoteLibraryConfig config) {
  final account = config.remoteStore?.account;
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([
            config.archiveAccountKey,
            if (account?.backend == StorageBackend.webdav) ...[
              account!.authorization['url'],
              account.authorization['user'],
            ],
          ]),
        ),
      )
      .toString();
}

void _checkOriginalDirectory(RemoteLibraryConfig config, String directory) {
  if (normalizeRemoteDirectory(directory) != directory ||
      !config.directories.any(
        (root) => directory.startsWith(normalizeRemoteDirectory(root)),
      )) {
    throw const FormatException('The original is outside the remote library');
  }
}

Never _originalFileChanged() => throw const RemoteStorageException(
  'The remote file changed; reopen the archive',
  code: 'remote_file_changed',
);

Never _originalVersionUnavailable() => throw const RemoteStorageException(
  'The remote version does not support resuming this file',
  code: 'remote_version_unavailable',
);

class _OriginalDownloadPlanner {
  _OriginalDownloadPlanner(this.engine, this.config, this.token, this.selected);

  final RemoteLibraryEngine engine;
  final RemoteLibraryConfig config;
  final CancelToken token;
  final Set<String>? selected;
  final _entries = <String, List<RemoteLibraryEntry>>{};
  final _files = <String, RemoteOriginalDownloadFile>{};
  final _metadataDocuments = <String, Map<String, dynamic>>{};
  late final String _directory;
  late final String _comicId;

  Future<RemoteOriginalDownloadPlan> load(String id) async {
    _comicId = id;
    if (id.startsWith(remoteComicWorkPrefix)) {
      final location = RemoteComicWork.location(id);
      _directory = config.childDirectoryPath(location.directory);
      return _loadWork();
    }
    if (engine._isArchiveId(id)) {
      final path = engine._archivePath(config, id);
      _directory = _originalParent(path);
      return _loadArchive(_directoryName(path));
    }
    _directory = config.childDirectoryPath(id);
    return _loadImages();
  }

  Future<List<RemoteLibraryEntry>> _list(String directory) async {
    if (token.isCancelled) throw token.cancelError!;
    _checkOriginalDirectory(config, directory);
    return _entries[directory] ??= await engine._readDirectory(
      config,
      directory,
      refresh: true,
      cancelToken: token,
    );
  }

  Future<RemoteOriginalDownloadPlan> _loadArchive(String name) async {
    final entries = await _list(_directory);
    final archives = engine._archiveFiles(entries);
    final file = archives.firstWhereOrNull((entry) => entry.name == name);
    if (file == null) _originalFileChanged();
    final dedicated =
        !config.directories.any(
          (root) => normalizeRemoteDirectory(root) == _directory,
        ) &&
        archives.length == 1 &&
        _sortedDirectories(entries).isEmpty &&
        _originalImages(entries).isEmpty;
    final sidecar = await _addSidecars(
      _directory,
      prefix: name,
      inspectMetadata: true,
    );
    if (dedicated) await _addSidecars(_directory);
    final body = await _addFile(
      _directory,
      file,
      RemoteOriginalDownloadFileKind.archive,
      archiveMetadata: sidecar,
    );
    final archive = body.archive!;
    final display = engine._archiveChapterDisplay(archive);
    final titles = archive.isInspected
        ? display.titles
        : {rootChapterId: rootChapterTitle};
    final chapterGroups = <String, Map<String, String>>{};
    for (final chapter in titles.entries) {
      final group = display.groups[chapter.key];
      if (group != null) {
        (chapterGroups[group] ??= {})[chapter.key] = chapter.value;
      }
    }
    return _plan(
      RemoteOriginalDownloadKind.archive,
      dedicated ? _directoryName(_directory) : comicFileStem(name),
      chapterGroups.isEmpty ? titles : chapterGroups,
      {
        for (final id in titles.keys) id: [body.relativePath],
      },
      archive.metadata,
    );
  }

  Future<RemoteOriginalDownloadPlan> _loadWork() async {
    final entries = await _list(_directory);
    final restored = await engine._restoreWork(
      config,
      _comicId,
      rootEntries: entries,
      readDirectory: _list,
    );
    final work = restored.work;
    _checkSelection(work.volumes.map((volume) => volume.id));
    final volumes = work.volumes
        .where((volume) => selected?.contains(volume.id) ?? true)
        .toList();
    final workSidecar = await _addSidecars(
      _directory,
      prefix: work.family,
      inspectMetadata: true,
    );
    final chapterFiles = <String, List<String>>{};
    for (final volume in volumes) {
      final directory = _originalParent(volume.id);
      final name = _directoryName(volume.id);
      final files = await _list(directory);
      final file = files.firstWhereOrNull(
        (entry) => !entry.isDirectory && entry.name == name,
      );
      if (file == null) _originalFileChanged();
      final sidecar = await _addSidecars(
        directory,
        prefix: name,
        volumeId: volume.id,
        inspectMetadata: true,
      );
      final body = await _addFile(
        directory,
        file,
        RemoteOriginalDownloadFileKind.archive,
        volumeId: volume.id,
        archiveMetadata: sidecar,
      );
      chapterFiles[volume.id] = [body.relativePath];
    }
    return _plan(
      RemoteOriginalDownloadKind.work,
      work.title,
      work.chapters,
      chapterFiles,
      _parseOriginalMetadata(
        workSidecar,
        fallback: _originalMetadataFallback(work.title),
      ),
    );
  }

  Future<RemoteOriginalDownloadPlan> _loadImages() async {
    final entries = await _list(_directory);
    final directories = _sortedDirectories(entries);
    final roots = _originalImages(entries);
    final document = await _addSidecars(_directory, inspectMetadata: true);
    final metadata = _parseOriginalMetadata(
      document,
      pageCount: directories.isEmpty ? roots.length : null,
    );
    final titles = <String, String>{};
    final chapterFiles = <String, List<String>>{};
    if (directories.isEmpty && roots.isNotEmpty) {
      final layout = ComicChapterLayout.flat(
        pageCount: roots.length,
        rangePrefix: _metadataChapterPrefix,
        metadata: metadata,
      );
      _checkSelection(layout.titles.keys);
      titles.addAll(layout.titles);
      for (final chapter in layout.titles.entries) {
        if (!(selected?.contains(chapter.key) ?? true)) continue;
        chapterFiles[chapter.key] = [
          for (final position in layout.positions[chapter.key]!)
            roots[position].name,
        ];
      }
      final wanted = chapterFiles.values.expand((paths) => paths).toSet();
      for (final image in roots) {
        if (selected == null || wanted.contains(image.name)) {
          await _addFile(
            _directory,
            image,
            RemoteOriginalDownloadFileKind.image,
          );
        }
      }
    } else {
      final children = <String, List<RemoteLibraryEntry>>{};
      for (final directory in directories) {
        validateFileNameComponent(directory.name);
        final path = config.childDirectoryPathFrom(_directory, directory.name);
        final files = _originalImages(await _list(path));
        if (files.isNotEmpty) children[directory.name] = files;
      }
      _checkSelection([...children.keys, if (roots.isNotEmpty) rootChapterId]);
      titles.addAll({
        for (final id in children.keys) id: id,
        if (roots.isNotEmpty) rootChapterId: rootChapterTitle,
      });
      for (final chapter in children.entries) {
        if (!(selected?.contains(chapter.key) ?? true)) continue;
        final path = config.childDirectoryPathFrom(_directory, chapter.key);
        await _addSidecars(path, chapterId: chapter.key);
        chapterFiles[chapter.key] = [
          for (final image in chapter.value)
            (await _addFile(
              path,
              image,
              RemoteOriginalDownloadFileKind.image,
              chapterId: chapter.key,
            )).relativePath,
        ];
      }
      if (roots.isNotEmpty && (selected?.contains(rootChapterId) ?? true)) {
        chapterFiles[rootChapterId] = [
          for (final image in roots)
            (await _addFile(
              _directory,
              image,
              RemoteOriginalDownloadFileKind.image,
            )).relativePath,
        ];
      }
    }
    if (chapterFiles.isEmpty) {
      throw const FormatException(
        'No images found in the remote comic directory',
      );
    }
    final name = _directoryName(_directory);
    return _plan(
      RemoteOriginalDownloadKind.images,
      name.isEmpty ? config.remoteLibrary?.name ?? 'Remote Library' : name,
      titles,
      chapterFiles,
      metadata,
    );
  }

  void _checkSelection(Iterable<String> available) {
    final requested = selected;
    if (requested != null &&
        (requested.isEmpty || !available.toSet().containsAll(requested))) {
      throw const FormatException('Selected remote chapters are unavailable');
    }
  }

  RemoteOriginalDownloadPlan _plan(
    RemoteOriginalDownloadKind kind,
    String name,
    Map<String, dynamic> chapters,
    Map<String, List<String>> chapterFiles,
    ComicMetaData? metadata,
  ) => RemoteOriginalDownloadPlan._(
    comicId: _comicId,
    sourceKey: config.configuredSourceKey,
    libraryId: config.libraryId,
    accountKey: _originalAccountKey(config),
    sourceDirectory: _directory,
    workName: name,
    kind: kind,
    files: _files.values.toList(),
    chapters: chapters,
    chapterFiles: chapterFiles,
    metadata: metadata,
  );

  Future<Map<String, dynamic>?> _addSidecars(
    String directory, {
    String? prefix,
    String? volumeId,
    String? chapterId,
    bool inspectMetadata = false,
  }) async {
    final entries = await _list(directory);
    final name = prefix == null
        ? _metadataFileName
        : '$prefix.$_metadataFileName';
    Map<String, dynamic>? document;
    for (final entry in entries) {
      if (entry.isDirectory || entry.name.toLowerCase() != name.toLowerCase()) {
        continue;
      }
      final file = await _addFile(
        directory,
        entry,
        RemoteOriginalDownloadFileKind.metadata,
        volumeId: volumeId,
        chapterId: chapterId,
        inspectMetadata: inspectMetadata,
      );
      document ??= _metadataDocuments[file.sourcePath];
    }
    for (final cover in _matchingCoverEntries(entries, prefix)) {
      await _addFile(
        directory,
        cover,
        RemoteOriginalDownloadFileKind.cover,
        volumeId: volumeId,
        chapterId: chapterId,
      );
    }
    return document;
  }

  Future<RemoteOriginalDownloadFile> _addFile(
    String directory,
    RemoteLibraryEntry entry,
    RemoteOriginalDownloadFileKind kind, {
    String? volumeId,
    String? chapterId,
    bool inspectMetadata = false,
    Map<String, dynamic>? archiveMetadata,
  }) async {
    if (token.isCancelled) throw token.cancelError!;
    validateFileNameComponent(entry.name);
    final path = config.childFilePath(directory, entry.name);
    final existing = _files[path];
    if (existing != null) return existing;
    final isArchive = kind == RemoteOriginalDownloadFileKind.archive;
    final probe = await engine
        ._fileRangeReader(
          config,
          path,
          size: (entry.size ?? 0) > 0 ? entry.size : null,
        )
        .probe(allowWholeFile: !isArchive, cancelToken: token);
    final size = probe.size;
    final eTag = _originalStrongETag(probe.eTag, size);
    final modifiedAt = eTag == null ? probe.modifiedAt : null;
    final reader = engine._fileRangeReader(
      config,
      path,
      size: size,
      expectedETag: eTag,
      expectedModifiedAt: modifiedAt,
    );
    final checks = <(int, int), _OriginalRangeCheck>{};
    void saveCheck(int offset, Uint8List bytes) {
      if (eTag == null && bytes.isNotEmpty) {
        checks[(offset, bytes.length)] = _OriginalRangeCheck(
          offset,
          bytes.length,
          sha256.convert(bytes).toString(),
        );
      }
    }

    Future<Uint8List> read(int offset, int length) async {
      final bytes = await reader.read(offset, length, cancelToken: token);
      saveCheck(offset, bytes);
      return bytes;
    }

    RemoteArchiveComic? archive;
    var requiresCompleteFile = false;
    if (isArchive) {
      var indexed = RemoteArchiveComic(
        path: path,
        size: size,
        eTag: eTag,
        modifiedAt: modifiedAt == null ? null : modifiedAt * 1000,
      );
      if (eTag == null && indexed.isPdf && size > 0) {
        await read(0, math.min(4096, size));
      }
      try {
        indexed = await indexed.inspect(read, cancelToken: token);
      } on RemotePdfFullDownloadRequired {
        requiresCompleteFile = true;
      }
      final metadata = _parseOriginalMetadata(
        archiveMetadata,
        pageCount: indexed.pageCount,
        fallback:
            indexed.embeddedMetadata ??
            _originalMetadataFallback(comicFileStem(path)),
      );
      archive = metadata == null ? indexed : indexed.withMetadata(metadata);
    } else if (inspectMetadata) {
      final builder = BytesBuilder(copy: false);
      await reader.readWholeFile(
        (bytes) async => builder.add(bytes),
        allowWholeFile: true,
        cancelToken: token,
      );
      final bytes = builder.takeBytes();
      saveCheck(0, bytes);
      try {
        _metadataDocuments[path] = engine._metadata._decodeMetadataDocument(
          utf8.decode(bytes),
        );
      } on FormatException {
        // 保留源端旁车原字节，无效 JSON 不参与分章。
      }
    }
    final file = RemoteOriginalDownloadFile._(
      sourcePath: path,
      relativePath: path.substring(_directory.length),
      size: size,
      kind: kind,
      supportsRanges: probe.supportsRanges,
      eTag: eTag,
      modifiedAt: modifiedAt,
      generation: eTag == null && modifiedAt == null
          ? '${DateTime.now().microsecondsSinceEpoch}-${_nextOriginalGeneration++}'
          : null,
      checks: checks.values.toList()
        ..sort((a, b) {
          final byOffset = a.offset.compareTo(b.offset);
          return byOffset != 0 ? byOffset : a.length.compareTo(b.length);
        }),
      archive: archive,
      volumeId: volumeId,
      chapterId: chapterId,
      requiresCompleteFile: requiresCompleteFile,
    );
    if (file.canResume) engine._state.originalReaders[file] = reader;
    return _files[path] = file;
  }
}

int _nextOriginalGeneration = 0;

String _originalParent(String path) =>
    path.substring(0, path.lastIndexOf('/') + 1);

List<RemoteLibraryEntry> _originalImages(List<RemoteLibraryEntry> entries) =>
    _imageEntries(
      entries,
    ).where((entry) => !isComicCoverFileName(entry.name)).toList();

String? _originalStrongETag(String? tag, int size) {
  if (tag == null) return null;
  // OpenList 和部分 HTTP 服务会把时间戳和长度拼成 ETag。
  final match = RegExp(
    r'^"([a-f0-9]+)-([a-f0-9]+)"$',
    caseSensitive: false,
  ).firstMatch(tag);
  if (match != null &&
      (match[1]!.length >= 6 && int.tryParse(match[2]!, radix: 16) == size ||
          match[2]!.length >= 6 &&
              int.tryParse(match[1]!, radix: 16) == size)) {
    return null;
  }
  return tag;
}

ComicMetaData _originalMetadataFallback(String title) =>
    ComicMetaData(title: title, author: '', tags: const []);

ComicMetaData? _parseOriginalMetadata(
  Map<String, dynamic>? document, {
  ComicMetaData? fallback,
  int? pageCount,
}) {
  if (document == null) return null;
  try {
    final metadata = ComicMetaData.fromJson({
      ...?fallback?.toJson(),
      ...document,
    });
    metadata.validateChapterRanges(pageCount: pageCount);
    return metadata;
  } on FormatException {
    return null;
  } on TypeError {
    return null;
  }
}
