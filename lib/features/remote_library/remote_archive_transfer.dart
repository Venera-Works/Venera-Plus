part of 'remote_library_engine.dart';

const _blockSize = 1024 * 1024;

// 账号、路径相同的正文共用一条队列。索引探测仍然走原有的账号限流器。
final _archiveBodyTails = <(String, String), Future<void>>{};

extension _ArchiveTransfers on RemoteLibraryEngine {
  Future<T> _serializeArchiveBody<T>(
    RemoteLibraryConfig config,
    String path,
    CancelToken token,
    Future<T> Function() run,
  ) async {
    final key = (config.archiveAccountKey, path);
    while (true) {
      final previous = _archiveBodyTails[key];
      if (previous == null) break;
      await Future.any([
        previous,
        token.whenCancel.then<void>((error) => throw error),
      ]);
    }
    if (token.isCancelled) throw token.cancelError!;
    _ensureActive();
    final done = Completer<void>();
    _archiveBodyTails[key] = done.future;
    try {
      return await run();
    } finally {
      _archiveBodyTails.remove(key);
      done.complete();
    }
  }

  Future<Uint8List> _readArchiveDownloadRange(
    RemoteLibraryConfig config,
    RemoteOriginalDownloadFile file,
    RemoteRangeReader reader,
    int offset,
    int length,
    CancelToken token,
  ) => _serializeArchiveBody(config, file.sourcePath, token, () async {
    // 清单或续传校验已经确认了 HTTP 版本。只补下载缓存中不存在的连续部分，
    // 不扩大任务指定的范围，避免再次获取已写入 original.part 的字节。
    final cache = _state.originalBlocks[reader] ??= _ArchiveBlocks(
      config,
      file.sourcePath,
      reader,
      file.archive?.index,
    );
    final prefix = cache.versionPrefix;
    if (prefix == null || reader.hasChanged) {
      return reader.read(offset, length, cancelToken: token);
    }
    final keys = await cache.downloadKeys();
    if (keys.isEmpty) return reader.read(offset, length, cancelToken: token);
    final result = Uint8List(length);
    final end = offset + length;
    var cursor = offset;
    Future<void> fillGap(int until) async {
      if (cursor == until) return;
      final bytes = await reader.read(
        cursor,
        until - cursor,
        cancelToken: token,
      );
      result.setRange(cursor - offset, until - offset, bytes);
      cursor = until;
    }

    for (
      var start = offset ~/ _blockSize * _blockSize;
      start < end;
      start += _blockSize
    ) {
      if (token.isCancelled) throw token.cancelError!;
      if (!keys.contains('$prefix$start')) continue;
      final bytes = await cache.load(prefix, start);
      if (bytes == null) continue;
      await fillGap(math.max(cursor, start));
      final until = math.min(end, start + bytes.length);
      result.setRange(cursor - offset, until - offset, bytes, cursor - start);
      cursor = until;
    }
    await fillGap(end);
    if (token.isCancelled) throw token.cancelError!;
    return result;
  });
}

/// 完整块交给现有缓存管理器统一限额、清理和续期。键中不包含直链和凭据。
class _ArchiveBlocks {
  _ArchiveBlocks(
    RemoteLibraryConfig config,
    String path,
    this.reader,
    this.index,
  ) : root =
          'archive-v1:${_digest([_originalAccountKey(config), path, reader.size])}:';

  final String root;
  final RemoteRangeReader reader;
  final RemoteZipIndex? index;

  static String _digest(Object value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();

  late final String? versionPrefix = _versionPrefix();

  String? _versionPrefix() {
    final tag = _originalStrongETag(reader.strongETag, reader.size);
    if (tag != null) return '$root${_digest(tag)}:';
    if (reader.modifiedAt == null || index == null) return null;
    return '$root${_digest([reader.modifiedAt, index!.toJson()])}:';
  }

  // 同一次下载只查询一次完整块列表。阅读器写入新块后，下一段重新取列表。
  static int revision = 0;
  int? _knownRevision;
  Set<String> _keys = const {};

  Future<Set<String>> downloadKeys() async {
    final current = revision;
    if (current != _knownRevision) {
      _keys = await CacheManager().keysWithPrefix(versionPrefix!);
      _knownRevision = current;
    }
    return _keys;
  }

  Future<Uint8List?> load(String prefix, int start) async {
    final key = '$prefix$start';
    final file = await CacheManager().findCache(key);
    if (file == null) return null;
    try {
      final bytes = await file.readAsBytes();
      if (bytes.length == math.min(_blockSize, reader.size - start)) {
        return bytes;
      }
      await CacheManager().delete(key);
    } on FileSystemException {
      // 查询后可能恰好被清理，按未命中处理。
    }
    return null;
  }
}

class _ArchiveReading {
  int users = 0;
  final _files = <RemoteRangeReader, _ReadingFile>{};
  // 同一张图的本地头和数据经常命中同一块。保留最近使用的块，避免反复读盘。
  final recent = <(RemoteRangeReader, int), Uint8List>{};

  void remember(RemoteRangeReader reader, int start, Uint8List bytes) {
    recent[(reader, start)] = bytes;
    if (recent.length > 4) recent.remove(recent.keys.first);
  }

  _ReadingFile file(
    RemoteLibraryEngine engine,
    RemoteLibraryConfig config,
    RemoteArchiveComic archive,
    RemoteRangeReader reader,
  ) => _files.putIfAbsent(
    reader,
    () => _ReadingFile(this, engine, config, archive, reader),
  );

  Future<void> close() async {
    await Future.wait([for (final file in _files.values) file.close()]);
  }
}

/// 一个窗口对应一次 HTTP 响应。按块发布，页面不用等待整个窗口下载完毕。
class _ReadingWindow {
  _ReadingWindow(this.position, this.end, this.context);
  int position;
  final int end;
  final RemoteReadContext context;
  final token = CancelToken();
  int foregroundWaiters = 0;
  late Uint8List bytes = Uint8List(math.min(_blockSize, end - position));
  int filled = 0;
  int notifyAt = _blockSize;
  var progress = Completer<void>();
  late final Future<void> done;
  (Object, StackTrace)? failure;

  void notify() {
    notifyAt = _blockSize;
    progress.complete();
    progress = Completer<void>();
  }
}

class _ReadingFile {
  _ReadingFile(
    this.reading,
    this.engine,
    this.config,
    RemoteArchiveComic archive,
    this.reader,
  ) : path = archive.path,
      cache = _ArchiveBlocks(config, archive.path, reader, archive.index);

  final _ArchiveReading reading;
  final RemoteLibraryEngine engine;
  final RemoteLibraryConfig config;
  final String path;
  final RemoteRangeReader reader;
  final _ArchiveBlocks cache;
  final _lifetime = CancelToken();
  final _saved = <int>{};
  Future<void>? _opening;
  String? _prefix;
  _ReadingWindow? _window;
  int? _previousEnd;
  int _windowSize = 0;

  Future<void> close() async {
    _lifetime.cancel('Reader closed');
    _window?.token.cancel('Reader closed');
    await _window?.done;
    await _opening?.then<void>((_) {}, onError: (Object _, StackTrace _) {});
  }

  void _check(CancelToken token) {
    if (_lifetime.isCancelled) throw _lifetime.cancelError!;
    if (token.isCancelled) throw token.cancelError!;
    if (reader.hasChanged) _originalFileChanged();
  }

  Future<void> _open() async {
    final keys = await CacheManager().keysWithPrefix(cache.root);
    if (keys.isEmpty) return;
    // 不能仅凭目录条目的修改时间复用上一次会话的数据。
    await reader.probe(cancelToken: _lifetime);
    final prefix = cache.versionPrefix;
    if (prefix == null) return;
    final positions = keys
        .where((key) => key.startsWith(prefix))
        .map((key) => int.tryParse(key.substring(prefix.length)))
        .whereType<int>();
    if (positions.isEmpty) return;
    if (_originalStrongETag(reader.strongETag, reader.size) == null) {
      // 弱校验值额外复核中央目录（包含每页的大小、偏移与 CRC）。
      final current = await RemoteZipIndex.read(
        fileSize: reader.size,
        read: (offset, length) async {
          final bytes = BytesBuilder(copy: false);
          await reader.streamRange(
            offset,
            length,
            (chunk) async => bytes.add(chunk),
            cancelToken: _lifetime,
          );
          return bytes.takeBytes();
        },
      );
      if (jsonEncode(current.toJson()) != jsonEncode(cache.index!.toJson())) {
        _originalFileChanged();
      }
    }
    _prefix = prefix;
    _saved.addAll(positions);
  }

  Future<Uint8List> read(int offset, int length, CancelToken token) async {
    _check(token);
    try {
      await (_opening ??= engine._serializeArchiveBody(
        config,
        path,
        _lifetime,
        _open,
      ));
    } catch (_) {
      _opening = null;
      rethrow;
    }
    final bytes = Uint8List(length);
    final end = offset + length;
    var cursor = offset;
    while (cursor < end) {
      _check(token);
      final start = cursor ~/ _blockSize * _blockSize;
      final until = math.min(end, start + _blockSize);
      final block = await _block(start, until - start, token);
      bytes.setRange(cursor - offset, until - offset, block, cursor - start);
      cursor = until;
    }
    _check(token);
    return bytes;
  }

  Future<Uint8List> _block(int start, int needed, CancelToken token) async {
    final context = RemoteReadContext.current;
    while (true) {
      _check(token);
      final recent = reading.recent[(reader, start)];
      if (recent != null) return recent;
      if (_saved.contains(start)) {
        final block = await cache.load(_prefix!, start);
        if (block != null) {
          reading.remember(reader, start, block);
          return block;
        }
        _saved.remove(start);
        continue;
      }
      var window = _window;
      if (window == null) {
        window = _start(start, context);
      } else if (window.foregroundWaiters == 0 &&
          context.priority == RemoteReadPriority.foreground &&
          (start < window.position ||
              start > window.position + 4 * _blockSize)) {
        // 远跳时先让旧请求退出，避免新旧正文并行下载。
        window.token.cancel('Reader seek');
        await window.done;
        continue;
      }
      if (start == window.position && start + needed < window.end) {
        // 首张图不必等到完整磁盘块落盘。调用方只复制已收到的字节。
        if (window.filled >= needed) return window.bytes;
        window.notifyAt = math.min(window.notifyAt, needed);
      }
      window.context.promote(context.priority);
      final foreground = context.priority == RemoteReadPriority.foreground;
      if (foreground) window.foregroundWaiters++;
      try {
        await Future.any([
          window.progress.future,
          token.whenCancel.then<void>((error) => throw error),
        ]);
      } finally {
        if (foreground) window.foregroundWaiters--;
      }
      if (window.failure case (final error, final stack)) {
        Error.throwWithStackTrace(error, stack);
      }
    }
  }

  _ReadingWindow _start(int start, RemoteReadContext context) {
    final size = reader.size;
    if (_previousEnd == null) {
      _windowSize = size < 128 * _blockSize
          ? size
          : (size <= 512 * _blockSize ? 32 : 16) * _blockSize;
    } else if (start == _previousEnd) {
      _windowSize = math.min(64 * _blockSize, _windowSize * 2);
    } else {
      _windowSize = 4 * _blockSize;
    }
    // 用户可将缓存上限设为零。这时只预读内存能保留的部分。
    final budget = math.max(4, CacheManager().limitBytes ~/ _blockSize);
    final length = math.min(budget * _blockSize, _windowSize);
    var end = math.min(size, start + length);
    for (var cursor = start + _blockSize; cursor < end; cursor += _blockSize) {
      if (_saved.contains(cursor) ||
          reading.recent.containsKey((reader, cursor))) {
        end = cursor;
        break;
      }
    }
    _previousEnd = end;
    final window = _window = _ReadingWindow(start, end, context);
    window.done = _receive(window);
    return window;
  }

  Future<void> _receive(_ReadingWindow window) async {
    try {
      await engine._serializeArchiveBody(config, path, window.token, () async {
        Future<void> publish() async {
          final start = window.position;
          final bytes = window.bytes;
          reading.remember(reader, start, bytes);
          // 缺少可靠版本的缓存块只在当前阅读会话内寻址。
          final prefix = _prefix ??=
              cache.versionPrefix ??
              'temporary-archive:${DateTime.now().microsecondsSinceEpoch}:${cache.root}';
          if (CacheManager().limitBytes >= bytes.length) {
            await CacheManager().writeCache('$prefix$start', bytes);
            _ArchiveBlocks.revision++;
            _saved.add(start);
          }
          window.position += bytes.length;
          window.filled = 0;
          if (window.position < window.end) {
            window.bytes = Uint8List(
              math.min(_blockSize, window.end - window.position),
            );
          }
          window.notify();
        }

        await reader.streamRange(
          window.position,
          window.end - window.position,
          (chunk) async {
            var offset = 0;
            while (offset < chunk.length) {
              final count = math.min(
                window.bytes.length - window.filled,
                chunk.length - offset,
              );
              window.bytes.setRange(
                window.filled,
                window.filled + count,
                chunk,
                offset,
              );
              window.filled += count;
              offset += count;
              if (window.filled == _blockSize &&
                  window.position + window.filled < window.end) {
                await publish();
              } else if (window.filled >= window.notifyAt) {
                window.notify();
              }
            }
          },
          cancelToken: window.token,
        );
        if (window.filled > 0) await publish();
      });
    } catch (error, stack) {
      window.failure = (error, stack);
    } finally {
      _window = null;
      window.notify();
    }
  }
}
