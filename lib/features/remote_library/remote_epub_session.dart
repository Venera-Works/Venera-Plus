part of 'remote_library_engine.dart';

bool isRemoteEpubChapter(String id, String? chapter) =>
    comicFileExtension(
      id.startsWith(remoteComicWorkPrefix) ? chapter ?? '' : id,
    ) ==
    'epub';

typedef EpubCatalogCallback =
    void Function(Map<String, String> titles, bool complete);

/// 同一份已核对版本的 ZIP 只推进一次。各调用方按页等待，不共享整卷完成的 Future。
class _EpubSession {
  _EpubSession(
    this.cursor,
    this.currentArchive,
    this.publish,
    this.state,
    this.invalidate,
  );
  final Future<void> Function() invalidate;
  final RemoteArchiveComic? Function() currentArchive;

  void _ensureCurrent() {
    if (currentArchive() == null) {
      throw const FormatException(
        'Remote archive changed. Refresh the comic library',
      );
    }
  }

  final RemoteEpubCursor cursor;
  final Future<RemoteArchiveComic> Function() publish;
  final _RemoteLibraryEngineState state;
  RemoteArchiveComic? finished;
  Future<void>? _pending;
  RemoteReadContext? _context;

  void promote(RemoteReadPriority priority) => _context?.promote(priority);

  Future<void> advance(RemoteReadPriority priority, CancelToken token) async {
    while (finished == null) {
      if (token.isCancelled) throw token.cancelError!;
      if (state.disposed) throw StateError('Remote Library is closed');
      final pending = _pending;
      if (pending != null) {
        promote(priority);
        try {
          await Future.any<void>([
            pending,
            token.whenCancel.then<void>((error) => throw error),
          ]);
          return;
        } on DioException catch (error) {
          // 同步等待的另一个阅读器或下载任务仍可继续。
          if (!CancelToken.isCancel(error) || token.isCancelled) rethrow;
          continue;
        }
      }
      final context = _context = RemoteReadContext(
        priority: priority,
        cancelToken: token,
      );
      state.archiveTokens.add(token);
      _pending = context.run(() async {
        _ensureCurrent();
        try {
          if (!cursor.complete) await cursor.advance();
        } on RemoteStorageException catch (error) {
          if (error.code == 'remote_file_changed') await invalidate();
          rethrow;
        }
        if (token.isCancelled) throw token.cancelError!;
        _ensureCurrent();
        if (cursor.complete) finished = await publish();
      });
      try {
        await _pending;
        return;
      } finally {
        state.archiveTokens.remove(token);
        _pending = null;
        _context = null;
      }
    }
  }
}

/// 阅读器持有的列表只在尾部追加，分页和瀑布流可保留原图索引。
class RemoteEpubChapter extends UnmodifiableListView<String> {
  RemoteEpubChapter._(
    this._session,
    this._archive,
    this._titles,
    this._chapterIndex,
    this._imageKey,
    this._keys,
  ) : super(_keys);

  final _EpubSession _session;
  final RemoteArchiveComic _archive;
  final Map<String, String> Function(RemoteArchiveComic)? _titles;
  bool get _volume => _titles == null;
  final int _chapterIndex;

  // 外部章节已在进入阅读器前验证。导航按非空正文递增，已确认章号不再重排。
  Map<String, String>? get chapterTitles =>
      _titles?.call(_session.finished ?? _archive);
  final String Function(String) _imageKey;

  final List<String> _keys;
  bool _complete = false;
  bool get complete => _complete;
  bool get indexed => complete && _session.finished != null;
  bool get stale =>
      _session.finished == null && _session.currentArchive() == null;

  void promote(RemoteReadPriority priority) => _session.promote(priority);

  void _append() {
    if (complete) return;
    final cursor = _session.cursor;
    final finished = _session.finished;
    if (finished != null) {
      final pages = _volume
          ? finished.epubPages!
          : finished.chapterImages.values.elementAtOrNull(_chapterIndex);
      if (pages == null || pages.isEmpty || pages.length < length) {
        throw const FormatException('No images found in the archive chapter');
      }
      _keys.addAll(pages.skip(length).map(_imageKey));
      _complete = true;
      return;
    }
    var start = 0;
    int? end;
    var available = cursor.pages.length;
    if (!_volume) {
      final index = _chapterIndex;
      final ranges = _archive.metadata?.chapters;
      if (ranges != null && ranges.isNotEmpty) {
        start = ranges[index].start - 1;
        end = ranges[index].end;
      } else if (ranges == null && cursor.mayHaveChapters) {
        final range = cursor.chapter(index);
        if (range == null) return;
        start = range.start;
        end = range.end;
        available = cursor.confirmedLength;
      }
    }
    if (end != null && available >= end) {
      available = end;
      _complete = true;
    }
    if (available > start + length) {
      _keys.addAll(
        cursor.pages.getRange(start + length, available).map(_imageKey),
      );
    }
  }

  Future<void> advance(RemoteReadPriority priority, CancelToken token) async {
    await _session.advance(priority, token);
    if (token.isCancelled) throw token.cancelError!;
    _append();
  }
}

extension RemoteEpubReading on RemoteLibraryEngine {
  Future<void> _invalidateEpub(
    RemoteLibraryConfig config,
    String id,
    RemoteArchiveComic archive,
    RemoteComicVolume? volume,
  ) async {
    final key = jsonEncode([config.cacheKey, id]);
    await _metadata.flushSnapshots();
    await _withSnapshotLock(id, () async {
      final snapshot = _snapshotCache[key];
      if (snapshot == null) return;
      final member = volume == null ? null : snapshot.work?.volume(volume.id);
      final current = volume == null ? snapshot.archive : member?.archive;
      if (current == null) return;
      final reader = _state.epubReaders[archive.epubCursor ?? archive];
      if (!identical(current, archive) &&
          (reader == null ||
              !identical(
                reader,
                _state.epubReaders[current.epubCursor ?? current],
              ))) {
        return;
      }
      // Range 层已清空该读取器的区间。仅让同一代的内存和磁盘索引退回待探测状态。
      _state.epubReaders[current.epubCursor ?? current] = null;
      final summary = RemoteArchiveComic(
        path: current.path,
        size: current.size,
      );
      if (member != null) {
        member.archive = summary;
      } else {
        _snapshotCache.remove(key);
        _state.changedEpubs.add(key);
      }
      if (!current.isInspected) return;
      final cached = await _cache.find(config.cacheKey, id);
      if (cached == null || _state.disposed) return;
      final json = snapshot.toJson();
      if (member == null) {
        json.addAll({
          'archive': summary.toJson(),
          'chaptersInspected': false,
          'chapters': const <String, String>{},
          'chapterImages': const <String, List<String>>{},
          'cover': snapshot.cover.startsWith(remoteArchiveImagePrefix)
              ? summary.imageKey()
              : snapshot.cover,
        });
      }
      await _cache.upsertSnapshot(
        config.cacheKey,
        RemoteLibraryCachedComic(
          id: id,
          sortIndex: cached.sortIndex,
          title: snapshot.title,
          author: snapshot.author,
          tags: snapshot.tags,
          cover: json['cover'] as String,
          snapshot: json,
          remoteETag: cached.remoteETag,
          remoteModifiedAt: cached.remoteModifiedAt,
        ),
      );
    });
  }

  // 有外部范围时只推进至最大结束页。若提前到达 EOF，finishEpub 会整体舍弃无效旁车。
  Future<_RemoteComicSnapshot> _validateEpubRanges(
    RemoteLibraryConfig config,
    String id,
    _RemoteComicSnapshot snapshot,
    CancelToken token,
  ) async {
    final archive = snapshot.archive;
    final cursor = archive?.epubCursor;
    final end = archive?.metadata?.chapters?.lastOrNull?.end;
    if (archive == null || cursor == null || end == null) return snapshot;
    final session = _epubSession(config, id, archive, null);
    while (session.finished == null &&
        (cursor.pages.length < end || cursor.complete)) {
      await session.advance(RemoteReadContext.current.priority, token);
    }
    if (token.isCancelled) throw token.cancelError!;
    final current = _snapshotCache[jsonEncode([config.cacheKey, id])];
    if (current == null ||
        (current.archive?.epubCursor != cursor &&
            (session.finished == null ||
                !identical(current.archive, session.finished)))) {
      throw const FormatException(
        'Remote archive changed. Refresh the comic library',
      );
    }
    return current;
  }

  /// 本地图片、书签和选章也需要目录，独立推进同一个游标，不加载或替换图片。
  Future<void> resolveEpubCatalog(
    String id, {
    required CancelToken cancelToken,
    required EpubCatalogCallback onChapters,
    int? through,
  }) async {
    final config = _config;
    final snapshot = await _loadSnapshot(config, id, cancelToken: cancelToken);
    final archive = (await _validateEpubRanges(
      config,
      id,
      snapshot,
      cancelToken,
    )).archive!;
    if (cancelToken.isCancelled) return;
    final cursor = archive.epubCursor;
    if (cursor == null ||
        !cursor.mayHaveChapters ||
        archive.metadata?.chapters != null) {
      onChapters(_archiveChapterDisplay(archive).titles, true);
      return;
    }
    final session = _epubSession(config, id, archive, null);
    var published = 0;
    while (!cancelToken.isCancelled) {
      final finished = session.finished;
      if (finished != null) {
        onChapters(_archiveChapterDisplay(finished).titles, true);
        return;
      }
      session._ensureCurrent();
      final count = cursor.confirmedChapterCount;
      if (count > published) {
        onChapters(_archiveChapterDisplay(archive).titles, false);
        published = count;
      }
      if (through != null && count >= through) return;
      await session.advance(
        through == null
            ? RemoteReadPriority.background
            : RemoteReadPriority.foreground,
        cancelToken,
      );
    }
  }

  Future<ComicDetails> completeEpubDetails(
    String id, {
    CancelToken? cancelToken,
  }) async {
    final config = _config;
    final snapshot = await _loadSnapshot(config, id, cancelToken: cancelToken);
    final archive = await _completeEpub(
      config,
      id,
      snapshot.archive!,
      null,
      cancelToken: cancelToken,
    );
    final current = _snapshotCache[jsonEncode([config.cacheKey, id])];
    if (current == null || !identical(current.archive, archive)) {
      throw const FormatException(
        'Remote archive changed. Refresh the comic library',
      );
    }
    return _comicDetailsFromSnapshot(id, current);
  }

  _EpubSession _epubSession(
    RemoteLibraryConfig config,
    String id,
    RemoteArchiveComic archive,
    RemoteComicVolume? volume,
  ) {
    final cursor = archive.epubCursor!;
    final memoryKey = jsonEncode([config.cacheKey, id]);
    RemoteArchiveComic? currentArchive() {
      if (_state.disposed) return null;
      final snapshot = _snapshotCache[memoryKey];
      final current = volume == null
          ? snapshot?.archive
          : snapshot?.work?.volume(volume.id)?.archive;
      return current?.epubCursor == cursor ? current : null;
    }

    return _state.epubSessions[cursor] ??= _EpubSession(
      cursor,
      currentArchive,
      () async {
        await _metadata.flushSnapshots();
        return _withSnapshotLock(id, () async {
          final cached = await _cache.find(config.cacheKey, id);
          final live = currentArchive();
          if (live == null) {
            throw const FormatException(
              'Remote archive changed. Refresh the comic library',
            );
          }
          final complete = live.finishEpub();
          _state.epubReaders[complete] = _state.epubReaders[cursor];
          final snapshot = _snapshotCache[memoryKey]!;
          final json = snapshot.toJson();
          if (volume == null) {
            json.addAll({
              'archive': complete.toJson(),
              'title': complete.title,
              'author': complete.metadata!.author,
              'description': complete.metadata!.description,
              'tags': complete.metadata!.tags,
              'bangumiSubjectId': complete.metadata!.bangumiSubjectId,
              'chapters': complete.chapters,
              'chaptersInspected': true,
              'chapterImages': complete.chapterImages,
            });
          } else {
            final volumes = (json['work'] as Map)['volumes'] as List;
            final index = snapshot.work!.volumes.indexWhere(
              (entry) => entry.id == volume.id,
            );
            (volumes[index] as Map)['archive'] = complete.toJson();
          }
          final updated = volume == null
              ? _RemoteComicSnapshot.fromJson(json, retainedArchive: complete)
              : snapshot;
          await _cache.upsertSnapshot(
            config.cacheKey,
            RemoteLibraryCachedComic(
              id: id,
              sortIndex: _state.sortIndexes[id] ?? cached?.sortIndex ?? 0,
              title: updated.title,
              author: updated.author,
              tags: updated.tags,
              cover: updated.cover,
              snapshot: json,
              remoteETag: cached?.remoteETag,
              remoteModifiedAt: cached?.remoteModifiedAt,
            ),
          );
          if (currentArchive() == null) {
            throw const FormatException(
              'Remote archive changed. Refresh the comic library',
            );
          }
          if (volume == null) {
            _snapshotCache[memoryKey] = updated;
          } else {
            snapshot.work!.volume(volume.id)!.archive = complete;
          }
          _notifyContent();
          return complete;
        });
      },
      _state,
      () => _invalidateEpub(config, id, archive, volume),
    );
  }

  Future<RemoteArchiveComic> _completeEpub(
    RemoteLibraryConfig config,
    String id,
    RemoteArchiveComic archive,
    RemoteComicVolume? volume, {
    CancelToken? cancelToken,
  }) async {
    if (archive.epubCursor == null) return archive;
    final session = _epubSession(config, id, archive, volume);
    final context = RemoteReadContext.current;
    final token = cancelToken ?? context.cancelToken ?? CancelToken();
    while (session.finished == null) {
      await session.advance(context.priority, token);
    }
    return session.finished!;
  }

  Future<RemoteEpubChapter?> openReaderEpub(
    String id,
    String? chapter, {
    required int target,
    required bool toEnd,
    required CancelToken cancelToken,
    bool forceRefresh = false,
    int chapterNumber = 1,
    EpubCatalogCallback? onChapters,
  }) async {
    final workId = id.startsWith(remoteComicWorkPrefix);
    if (!isRemoteEpubChapter(id, chapter)) return null;
    final config = _config;
    var snapshot = await _loadSnapshot(
      config,
      id,
      cancelToken: cancelToken,
      forceRefresh: forceRefresh && !workId,
    );
    if (!workId) {
      snapshot = await _validateEpubRanges(config, id, snapshot, cancelToken);
    }
    final work = snapshot.work;
    final volume = work?.volume(chapter ?? work.volumes.first.id);
    final archive = volume == null
        ? snapshot.archive
        : await _loadWorkVolume(
            config,
            snapshot,
            volume.id,
            cancelToken: cancelToken,
            forceRefresh: forceRefresh,
          );
    if (archive == null) return null;
    if (cancelToken.isCancelled) throw cancelToken.cancelError!;
    if (archive.epubCursor == null) {
      if (volume == null) {
        if (chapterNumber < 1 || chapterNumber > archive.chapters.length) {
          throw const FormatException('Comic chapter is unavailable');
        }
        onChapters?.call(_archiveChapterDisplay(archive).titles, true);
      }
      return null;
    }
    final session = _epubSession(config, id, archive, volume);
    var index = 0;
    if (volume == null) {
      index =
          chapter == epubStartId || chapter == null || chapter == rootChapterId
          ? chapterNumber - 1
          : archive.chapterTitles.keys.toList().indexOf(chapter);
      if (index < 0 && chapter != null && chapter.startsWith('__epub_range_')) {
        index = int.tryParse(chapter.substring('__epub_range_'.length)) ?? -1;
      }
      if (index < 0 ||
          ((archive.metadata?.chapters != null ||
                  !session.cursor.mayHaveChapters) &&
              index >= archive.chapterTitles.length)) {
        throw const FormatException('Comic chapter is unavailable');
      }
    }
    final result = RemoteEpubChapter._(
      session,
      archive,
      volume == null ? (live) => _archiveChapterDisplay(live).titles : null,
      index,
      volume == null
          ? archive.imageKey
          : (entry) => work!.imageKey(volume, entry),
      [],
    );
    if (cancelToken.isCancelled) throw cancelToken.cancelError!;
    result._append();
    while (!result.complete && (toEnd || result.length < target)) {
      await result.advance(RemoteReadContext.current.priority, cancelToken);
    }
    if (result.chapterTitles case final titles?) {
      onChapters?.call(
        titles,
        result.indexed ||
            !session.cursor.mayHaveChapters ||
            archive.metadata?.chapters != null,
      );
    }
    return result;
  }
}
