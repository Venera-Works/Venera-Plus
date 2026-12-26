import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';

/// All readers and the storage panel share the same serial file operations.
class ImageEnhancementCache {
  ImageEnhancementCache(this.directory, {required this.limitBytes});

  static final shared = ImageEnhancementCache(
    Directory(p.join(App.cachePath, 'sr_cache')),
    limitBytes: () => (appdata.settings['srCacheMiB'] as int) << 20,
  );

  final Directory directory;
  final int Function() limitBytes;
  int _epoch = 0;
  int get writeEpoch => _epoch;
  Future<void> _tail = Future.value();
  DateTime _lastTouch = DateTime.fromMillisecondsSinceEpoch(0);

  Future<T> _serial<T>(Future<T> Function() body) {
    final result = _tail.then((_) => body());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  File _file(String key) {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(key)) {
      throw ArgumentError('Invalid cache key');
    }
    return File(p.join(directory.path, '$key.png'));
  }

  Future<void> _touch(File file) async {
    final now = DateTime.now();
    _lastTouch =
        now.isAfter(_lastTouch) && now.difference(_lastTouch).inMilliseconds > 0
        ? now
        : _lastTouch.add(const Duration(milliseconds: 1));
    await file.setLastModified(_lastTouch);
  }

  Future<Uint8List?> read(String key) => _serial(() async {
    final file = _file(key);
    if (!await file.exists()) return null;
    if (await file.length() > limitBytes()) {
      await file.delete();
      return null;
    }
    final bytes = await file.readAsBytes();
    await _touch(file);
    return bytes;
  });

  Future<void> write(
    String key,
    Uint8List bytes,
    int epoch, {
    bool Function()? canceled,
  }) => _serial(() async {
    bool stale() => epoch != _epoch || canceled?.call() == true;
    if (stale() || bytes.length > limitBytes()) return;
    await directory.create(recursive: true);
    final file = _file(key);
    final tmp = File('${file.path}.tmp');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      if (stale()) return;
      await tmp.rename(file.path);
      await _touch(file);
      await _scan(trim: true);
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  });

  Future<int> _scan({required bool trim}) async {
    if (!await directory.exists()) return 0;
    final entries = <(File, FileStat)>[];
    var total = 0;
    await for (final file in directory.list(followLinks: false)) {
      if (file is! File) continue;
      if (file.path.endsWith('.tmp') && trim) {
        await file.delete();
        continue;
      }
      final stat = await file.stat();
      total += stat.size;
      entries.add((file, stat));
    }
    if (trim) {
      entries.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      for (final (file, stat) in entries) {
        if (total <= limitBytes()) break;
        await file.delete();
        total -= stat.size;
      }
    }
    return total;
  }

  Future<int> size({bool trim = false}) => _serial(() => _scan(trim: trim));

  Future<void> clear() {
    _epoch++;
    return _serial(() async {
      if (await directory.exists()) await directory.delete(recursive: true);
    });
  }
}
