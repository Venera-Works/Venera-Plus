import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/log.dart';

import 'backend.dart';
import 'model_archive.dart';
import 'models.dart';

/// 安装回执仅用于核对本应用提取的文件。文件名始终取自固定发行版清单。
class ManagedInstall {
  ManagedInstall._(this.directory, this.hashes);

  final Directory directory;
  final Map<String, String> hashes;
  static const _receipt = '.venera-install.json';
  static const _pending = '.venera-remove.json';

  static File _file(Directory dir, String name) =>
      File(p.joinAll([dir.path, ...name.split('/')]));

  static bool _regular(FileSystemEntity entity) =>
      FileSystemEntity.typeSync(entity.path, followLinks: false) ==
      (entity is Directory
          ? FileSystemEntityType.directory
          : FileSystemEntityType.file);

  static void record(Directory dir, String name, ModelRelease release) {
    _file(dir, _receipt).writeAsStringSync(
      jsonEncode({
        'directory': name,
        'files': {
          for (final path in release.files)
            path: hashModelFile(_file(dir, path)),
        },
      }),
      flush: true,
    );
  }

  static ManagedInstall? open(Directory root, File exe, String engine) {
    try {
      return openForUse(root, exe, engine);
    } on EnhancementIssue {
      // 不能确认所有权时，管理页只允许解除关联，不删除任何文件。
      return null;
    }
  }

  /// 手动配置没有回执。受管目录已有回执时，损坏的回执必须阻止使用。
  static ManagedInstall? openForUse(Directory root, File exe, String engine) {
    final dir = exe.parent;
    final name = p.basename(exe.path);
    final release = ModelRelease.values
        .where(
          (item) => item.engine == engine && p.equals(item.executable, name),
        )
        .firstOrNull;
    if (release == null ||
        !p.equals(dir.parent.path, root.path) ||
        !RegExp(
          '^${RegExp.escape(engine)}-[0-9]+-[a-zA-Z0-9_]+\$',
        ).hasMatch(p.basename(dir.path))) {
      return null;
    }
    try {
      final receipts = [_file(dir, _receipt), _file(dir, _pending)]
          .where(
            (file) =>
                FileSystemEntity.typeSync(file.path, followLinks: false) !=
                FileSystemEntityType.notFound,
          )
          .toList();
      if (receipts.isEmpty) return null;
      if (receipts.length != 1 ||
          !_regular(root) ||
          !_regular(dir) ||
          !_regular(receipts.single) ||
          receipts.single.lengthSync() > 16384) {
        throw EnhancementIssue.missingModel;
      }
      final receipt = receipts.single;
      final data = jsonDecode(receipt.readAsStringSync());
      if (data is! Map || data['directory'] != p.basename(dir.path)) {
        throw EnhancementIssue.missingModel;
      }
      final files = data['files'];
      final allowed = release.files;
      if (files is! Map ||
          files.length != allowed.length ||
          !allowed.every(
            (key) =>
                files[key] is String &&
                RegExp(r'^[a-f0-9]{64}$').hasMatch(files[key]),
          )) {
        throw EnhancementIssue.missingModel;
      }
      return ManagedInstall._(dir, Map<String, String>.from(files));
    } on FileSystemException {
      throw EnhancementIssue.missingModel;
    } on FormatException {
      throw EnhancementIssue.missingModel;
    }
  }

  bool intact() {
    var size = 0;
    for (final entry in hashes.entries) {
      final file = _file(directory, entry.key);
      if (!_regular(file.parent) || !_regular(file)) return false;
      size += file.lengthSync();
      if (size > modelPackageLimit || hashModelFile(file) != entry.value) {
        return false;
      }
    }
    return true;
  }

  bool _referenced(dynamic settings) {
    for (final id in modelFamilies.keys) {
      for (final key in [
        EnhancementModels.executableKey(id),
        EnhancementModels.modelsKey(id),
      ]) {
        final value = settings[key];
        if (value == null || value == '') continue;
        if (value is! String) return true;
        final path = p.normalize(p.absolute(value));
        if (p.equals(path, directory.path) ||
            p.isWithin(directory.path, path)) {
          return true;
        }
        if (FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound) {
          final resolved = File(path).resolveSymbolicLinksSync();
          final real = directory.resolveSymbolicLinksSync();
          if (p.equals(real, resolved) || p.isWithin(real, resolved)) {
            return true;
          }
        }
      }
    }
    return false;
  }

  bool _canRemove() {
    if (_referenced(appdata.settings)) return false;
    for (final name in ['appdata.json', 'appdata.json.bak']) {
      final file = File(p.join(App.dataPath, name));
      if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        continue;
      }
      if (!_regular(file)) return false;
      final data = jsonDecode(file.readAsStringSync());
      if (data is! Map ||
          data['settings'] is! Map ||
          _referenced(data['settings'])) {
        return false;
      }
    }
    return true;
  }

  /// 设置备份仍引用旧安装时只标记，在后续进入管理页时重新核对。
  Future<bool> remove() async {
    try {
      final marker = _file(directory, _receipt);
      final pending = _file(directory, _pending);
      if (!_regular(directory.parent) || !_regular(directory)) return false;
      if (_regular(marker)) {
        if (FileSystemEntity.typeSync(pending.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          return false;
        }
        marker.renameSync(pending.path);
      }
      final generation = appdata.dataWriteGeneration;
      await appdata.waitForQueuedDataSaves();
      if (generation != appdata.dataWriteGeneration || !_canRemove()) {
        return false;
      }
      final matches = await Isolate.run(() {
        final files = <String, FileStat>{};
        var size = 0;
        for (final entry in hashes.entries) {
          final file = _file(directory, entry.key);
          if (!_regular(file.parent) || !_regular(file)) continue;
          final stat = file.statSync();
          size += stat.size;
          if (size > modelPackageLimit) break;
          if (hashModelFile(file) == entry.value) files[entry.key] = stat;
        }
        return files;
      });
      if (generation != appdata.dataWriteGeneration ||
          !_regular(directory.parent) ||
          !_regular(directory) ||
          !_regular(pending) ||
          !_canRemove()) {
        return false;
      }
      final folders = <String>{};
      for (final entry in matches.entries) {
        final file = _file(directory, entry.key);
        if (!_regular(file.parent) || !_regular(file)) continue;
        final stat = file.statSync();
        if (stat.size != entry.value.size ||
            stat.modified != entry.value.modified ||
            stat.changed != entry.value.changed) {
          continue;
        }
        file.deleteSync();
        if (entry.key.contains('/')) folders.add(file.parent.path);
      }
      for (final path in folders) {
        final dir = Directory(path);
        if (_regular(dir) && dir.listSync(followLinks: false).isEmpty) {
          dir.deleteSync();
        }
      }
      pending.deleteSync();
      if (directory.listSync(followLinks: false).isNotEmpty) return false;
      directory.deleteSync();
      return true;
    } catch (error, stack) {
      Log.error('AI tool cleanup', error, stack);
      return false;
    }
  }

  static Future<void> cleanPending(Directory root) async {
    try {
      if (!_regular(root)) return;
      for (final dir
          in root.listSync(followLinks: false).whereType<Directory>()) {
        if (!_regular(_file(dir, _pending))) continue;
        final engine = p.basename(dir.path).split('-').first;
        if (!modelFamilies.containsKey(engine)) continue;
        await open(
          root,
          _file(dir, ModelRelease.current(engine).executable),
          engine,
        )?.remove();
      }
    } on FileSystemException catch (error, stack) {
      Log.error('AI tool cleanup', error, stack);
    }
  }
}

/// 同一 isolate 内同步逐块读取，复用缓冲区，避免为每份模型分配等大的字节数组。
String hashModelFile(File file) {
  final input = file.openSync();
  try {
    final length = input.lengthSync();
    if (length > modelPackageLimit) throw EnhancementIssue.missingModel;
    final result = _ModelDigest();
    final sink = sha256.startChunkedConversion(result);
    final buffer = _ModelDigest.buffer;
    var remaining = length;
    while (remaining > 0) {
      final count = input.readIntoSync(
        buffer,
        0,
        remaining.clamp(0, buffer.length),
      );
      if (count == 0) throw EnhancementIssue.missingModel;
      sink.addSlice(buffer, 0, count, false);
      remaining -= count;
    }
    if (input.lengthSync() != length) throw EnhancementIssue.missingModel;
    sink.close();
    return result.digest.toString();
  } finally {
    input.closeSync();
  }
}

class _ModelDigest implements Sink<Digest> {
  static final buffer = Uint8List(64 << 10);
  late final Digest digest;
  @override
  void add(Digest data) => digest = data;
  @override
  void close() {}
}
