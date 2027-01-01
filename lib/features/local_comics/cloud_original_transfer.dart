part of 'download.dart';

typedef _SavedByteRange = ({int start, int end});

class _OriginalBytesPending implements Exception {
  const _OriginalBytesPending(this.end);

  final int end;
}

String _originalDownloadKey(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

Future<void> _writeOriginalCheckpoint(File file, Object value) async {
  await file.parent.create(recursive: true);
  final temporary = File('${file.path}.new');
  await temporary.writeAsString(jsonEncode(value), flush: true);
  await temporary.rename(file.path);
}

/// 只以落盘的区段判断进度。写到文件末尾产生的中间空洞仍须下载。
class _CloudOriginalTransfer {
  _CloudOriginalTransfer({
    required this.directory,
    required this.size,
    required this.chunkSize,
    required this.fetch,
    required this.checkActive,
    required this.onSaved,
  });

  final String directory;
  final int size;
  final int chunkSize;
  final ZipRangeRead fetch;
  final void Function() checkActive;
  final void Function(int bytes) onSaved;

  String get relativePath => '$directory/original.part';
  File get file => cloudOriginalDataFile(relativePath);
  File get _checkpoint => cloudOriginalDataFile('$directory/ranges.json');
  final _ranges = <_SavedByteRange>[];
  Future<void> _pendingReads = Future.value();

  // 原始错误由 read 的调用者接收，交接只等待已排队的写入、检查点和句柄关闭。
  Future<void> get pendingReads => _pendingReads;

  int _savedBytes = 0;
  bool get isComplete => _savedBytes == size;
  int get savedBytes => _savedBytes;

  bool hasSaved(int offset, int length) => _ranges.any(
    (range) => range.start <= offset && range.end >= offset + length,
  );

  Future<void> restore() async {
    if (await _checkpoint.exists() && await file.exists()) {
      final length = await file.length();
      final ranges = jsonDecode(await _checkpoint.readAsString()) as List;
      for (final value in ranges) {
        if (value case [
          final int start,
          final int end,
        ] when start >= 0 && start < end && end <= math.min(size, length)) {
          _appendRange(_ranges, (start: start, end: end));
        }
      }
    }
    _reportSaved();
  }

  /// PDFium 可并行请求缺失区段。串行保存避免重复请求重叠区段。
  Future<Uint8List> read(int offset, int length, {int? prefetchEnd}) {
    if (offset < 0 || length < 0 || length > size - offset) {
      throw const FormatException('Invalid original file byte range');
    }
    if (length == 0) return Future.value(Uint8List(0));
    final result = _pendingReads.then((_) async {
      var end = offset + length;
      // 仅在缺字节时合并后续相邻页，避免逐页移动预取窗口又产生小请求。
      if (prefetchEnd != null && !hasSaved(offset, length)) {
        end = math.max(end, math.min(prefetchEnd, offset + chunkSize));
      }
      await _fillRange(offset, end);
      return readSaved(offset, length);
    });
    _pendingReads = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<Uint8List> readSaved(int offset, int length) async {
    checkActive();
    if (length == 0) return Uint8List(0);
    if (!hasSaved(offset, length)) {
      throw _OriginalBytesPending(offset + length);
    }
    final input = await file.open();
    try {
      await input.setPosition(offset);
      final bytes = await input.read(length);
      if (bytes.length != length) {
        throw FileSystemException('Incomplete original file read', file.path);
      }
      return bytes;
    } finally {
      await input.close();
    }
  }

  /// 无可信版本时，同一次响应从零写入，不能用另一响应补空洞。
  Future<void> appendStreamed(Uint8List bytes) async {
    checkActive();
    if (_savedBytes + bytes.length > size) {
      throw const FormatException('Invalid original file length');
    }
    if (bytes.isEmpty) return;
    final target = file;
    await target.parent.create(recursive: true);
    final output = await target.open(mode: FileMode.append);
    try {
      final offset = _savedBytes;
      await _save(output, offset, bytes);
    } finally {
      await output.close();
    }
  }

  Future<void> fill() async {
    await _pendingReads;
    await _fillRange(0, size);
    if (size == 0) await file.create(recursive: true);
    if (_savedBytes != size || await file.length() != size) {
      throw FileSystemException('Incomplete original file', file.path);
    }
  }

  Future<void> _fillRange(int start, int end) async {
    checkActive();
    var position = start;
    for (final range in _ranges.toList()) {
      if (position >= end) return;
      if (range.end <= position) continue;
      if (range.start > position) {
        await _fetchMissing(position, math.min(end, range.start));
      }
      position = range.end;
    }
    if (position < end) await _fetchMissing(position, end);
  }

  Future<void> _fetchMissing(int start, int end) async {
    final target = file;
    await target.parent.create(recursive: true);
    final output = await target.open(mode: FileMode.append);
    try {
      for (var offset = start; offset < end;) {
        checkActive();
        final length = math.min(end - offset, chunkSize);
        final bytes = await fetch(offset, length);
        checkActive();
        if (bytes.length != length) {
          throw const FormatException('Incomplete original range response');
        }
        await _save(output, offset, bytes);
        offset += length;
      }
    } finally {
      await output.close();
    }
  }

  Future<void> _save(
    RandomAccessFile output,
    int offset,
    Uint8List bytes,
  ) async {
    await output.setPosition(offset);
    await output.writeFrom(bytes);
    await output.flush();

    final next = List<_SavedByteRange>.of(_ranges);
    _appendRange(next, (start: offset, end: offset + bytes.length));
    await _writeOriginalCheckpoint(_checkpoint, [
      for (final range in next) [range.start, range.end],
    ]);
    _ranges
      ..clear()
      ..addAll(next);
    _reportSaved();
  }

  void _reportSaved() {
    _savedBytes = _ranges.fold(
      0,
      (bytes, range) => bytes + range.end - range.start,
    );
    onSaved(_savedBytes);
  }

  static void _appendRange(
    List<_SavedByteRange> ranges,
    _SavedByteRange range,
  ) {
    var index = 0;
    while (index < ranges.length && ranges[index].end < range.start) {
      index++;
    }
    var start = range.start;
    var end = range.end;
    while (index < ranges.length && ranges[index].start <= end) {
      final previous = ranges.removeAt(index);
      start = math.min(start, previous.start);
      end = math.max(end, previous.end);
    }
    ranges.insert(index, (start: start, end: end));
  }

  Future<void> removeStagedBytes() async {
    await file.deleteIfExists();
    await _checkpoint.deleteIfExists();
  }
}
