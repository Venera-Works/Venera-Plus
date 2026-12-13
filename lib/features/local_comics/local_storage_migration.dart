import 'dart:isolate';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/sqlite_connection.dart';

class LocalStorageMigrationConflict extends FileSystemException {
  const LocalStorageMigrationConflict(super.message, super.path);
}

enum LocalStorageMigrationResult { completed, cancelled }

enum LocalStorageMigrationPhase { planning, copying, committing }

/// 已处理文件数包含复制完成的文件和指纹匹配的已有文件。
typedef LocalStorageMigrationProgress = ({
  LocalStorageMigrationPhase phase,
  int processedFiles,
  int? totalFiles,
});

/// 每次迁移使用一个取消信号。提交开始后不再接受取消。
class LocalStorageMigrationCancellation {
  bool _requested = false;
  bool _committing = false;
  void Function()? _notifyWorker;

  bool get isCancelled => _requested;
  bool get canCancel => !_requested && !_committing;

  void cancel() {
    if (!canCancel) return;
    _requested = true;
    _notifyWorker?.call();
  }
}

class _MigrationCancelled implements Exception {
  const _MigrationCancelled();
}

typedef _CopyEntry = ({String relative, String source, String destination});
typedef _Fingerprint = ({int length, Digest digest});

/// The database journal commits the new root and owned absolute references
/// together. Both copies survive until that root has also been saved to disk.
class LocalStorageMigration {
  LocalStorageMigration({
    required this.db,
    required this.pathFile,
    required this.publish,
    this.persistRelated,
    Future<void> Function(File, File)? copyFile,
    Future<void> Function(Directory)? clear,
  }) : _copyFile = copyFile,
       clear =
           clear ?? ((directory) => directory.deleteContents(recursive: true));

  final Database db;
  final File pathFile;
  final void Function(String source, String destination) publish;
  final Future<void> Function()? persistRelated;
  final Future<void> Function(File, File)? _copyFile;
  final Future<void> Function(Directory) clear;

  void _ensureTable() => db.execute('''
    CREATE TABLE IF NOT EXISTS local_storage_move (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      source TEXT NOT NULL,
      destination TEXT NOT NULL
    );
  ''');

  Future<File> _stagePath(String path) =>
      File('${pathFile.path}.new').writeAsString(path, flush: true);

  Future<void> _savePath(String path) async {
    final temporary = await _stagePath(path);
    await temporary.rename(pathFile.path);
  }

  Future<bool> recover() async {
    _ensureTable();
    final rows = db.select(
      'SELECT source, destination FROM local_storage_move',
    );
    if (rows.isEmpty) return true;
    final source = rows.single['source'] as String;
    final destination = rows.single['destination'] as String;
    if (p.equals(source, destination) ||
        p.isWithin(source, destination) ||
        p.isWithin(destination, source)) {
      throw const FormatException('Invalid local storage relocation');
    }
    if (!await Directory(destination).exists()) {
      throw FileSystemException(
        'The relocated comic directory is unavailable. Both copies were kept.',
        destination,
      );
    }
    publish(source, destination);
    await _savePath(destination);
    await persistRelated?.call();
    try {
      await clear(Directory(source));
    } catch (error, stack) {
      Log.error('Local storage cleanup', error, stack);
      return false;
    }
    db.execute('DELETE FROM local_storage_move WHERE id = 1');
    return true;
  }

  static Future<bool> canReadSafRoot(String path) async {
    try {
      final directory = Directory(path);
      if (!await directory.exists() ||
          (await directory.stat()).type != FileSystemEntityType.directory) {
        return false;
      }
      await directory.list(followLinks: false).drain<void>();
      return true;
    } on FileSystemException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> rebind(String source, Directory destination) async {
    assert(source.startsWith('android://'));
    _ensureTable();
    if (db.select('SELECT id FROM local_storage_move').isNotEmpty) {
      throw LocalStorageMigrationConflict(
        'Finish the previous library cleanup before moving again.',
        source,
      );
    }
    await _canonical(destination);
    _requireEmptyDestination(destination);
    final probe = destination.joinFile(
      'venera-rebind-${const Uuid().v4()}.tmp',
    );
    if (_isSaf(destination.path)) {
      final document = await _createSafEntry(probe.path);
      await _saf<void>('removeProbe', probe.path, {'document': document});
    } else {
      await probe.create(exclusive: true);
      await probe.delete();
    }
    if (await canReadSafRoot(source)) {
      throw LocalStorageMigrationConflict(
        'The previous storage folder is available again. Retry to move your comics.',
        source,
      );
    }
    _requireEmptyDestination(destination);
    final temporary = await _stagePath(destination.path);
    // 先固定旧书的实际路径。即使重命名失败，旧引用也仍指向原处。
    db.execute(
      '''
      UPDATE comics
      SET directory = CASE WHEN directory = '' THEN ? ELSE ? || directory END
      WHERE instr(directory, '/') = 0 AND instr(directory, char(92)) = 0
    ''',
      [source, source.endsWith('/') ? source : '$source/'],
    );
    temporary.renameSync(pathFile.path);
  }

  static void _requireEmptyDestination(Directory destination) {
    if (_entries(destination).isNotEmpty) {
      throw LocalStorageMigrationConflict(
        'Choose an empty folder for the new storage path.',
        destination.path,
      );
    }
  }

  Future<LocalStorageMigrationResult> move(
    Directory source,
    Directory destination, {
    LocalStorageMigrationCancellation? cancellation,
    void Function(LocalStorageMigrationProgress)? onProgress,
  }) async {
    onProgress?.call((
      phase: LocalStorageMigrationPhase.planning,
      processedFiles: 0,
      totalFiles: null,
    ));
    bool isCancelled() => cancellation?.isCancelled == true;
    if (isCancelled()) return LocalStorageMigrationResult.cancelled;
    if (!await recover()) {
      throw StateError(
        'Finish the previous library cleanup before moving again.',
      );
    }
    if (isCancelled()) return LocalStorageMigrationResult.cancelled;
    final sourcePath = await _canonical(source);
    final destinationPath = await _canonical(destination);
    if (p.equals(sourcePath, destinationPath) ||
        p.isWithin(sourcePath, destinationPath) ||
        p.isWithin(destinationPath, sourcePath)) {
      throw LocalStorageMigrationConflict(
        'Source and destination directories must not overlap',
        destination.path,
      );
    }
    final roots = [sourcePath, destinationPath];
    final databasePath =
        db
                .select('PRAGMA database_list')
                .singleWhere((row) => row['name'] == 'main')['file']
            as String;
    final copyFile = _copyFile;
    int totalFiles;
    try {
      if (copyFile == null && databasePath.isNotEmpty) {
        totalFiles = await _copyInBackground(
          databasePath,
          source.path,
          destination.path,
          roots,
          cancellation,
          onProgress,
        );
      } else {
        totalFiles = await _copyContents(
          db,
          source,
          destination,
          roots,
          copyFile ?? _copyToCreatedFile,
          cancellation == null ? null : isCancelled,
          onProgress,
        );
      }
    } on _MigrationCancelled {
      return LocalStorageMigrationResult.cancelled;
    }
    // 即使后台刚好完成，主 isolate 上已经收到的取消请求仍优先于提交。
    if (isCancelled()) return LocalStorageMigrationResult.cancelled;
    cancellation?._committing = true;
    onProgress?.call((
      phase: LocalStorageMigrationPhase.committing,
      processedFiles: totalFiles,
      totalFiles: totalFiles,
    ));
    db.execute('BEGIN IMMEDIATE');
    try {
      for (final row in db.select(
        'SELECT id, comic_type, directory FROM comics',
      )) {
        final directory = row['directory'] as String;
        if (p.isWithin(source.path, directory)) {
          db.execute(
            'UPDATE comics SET directory = ? WHERE id = ? AND comic_type = ?',
            [
              p.join(
                destination.path,
                p.relative(directory, from: source.path),
              ),
              row['id'],
              row['comic_type'],
            ],
          );
        }
      }
      db.execute(
        'INSERT INTO local_storage_move (id, source, destination) VALUES (1, ?, ?)',
        [source.path, destination.path],
      );
      db.execute(
        'DELETE FROM local_storage_copy WHERE source = ? AND destination = ?',
        roots,
      );
      db.execute('COMMIT');
    } catch (error, stack) {
      if (!db.autocommit) {
        db.execute('ROLLBACK');
      } else {
        // A failed COMMIT acknowledgement can still leave a committed root.
        try {
          await recover();
        } catch (recoveryError, recoveryStack) {
          Log.error('Local storage recovery', recoveryError, recoveryStack);
        }
      }
      Error.throwWithStackTrace(error, stack);
    }
    publish(source.path, destination.path);
    await recover();
    return LocalStorageMigrationResult.completed;
  }

  static Future<int> _copyInBackground(
    String databasePath,
    String source,
    String destination,
    List<String> roots,
    LocalStorageMigrationCancellation? cancellation,
    void Function(LocalStorageMigrationProgress)? onProgress,
  ) async {
    final updates = ReceivePort();
    SendPort? commands;
    cancellation?._notifyWorker = () => commands?.send(true);
    Future<void> relay() async {
      await for (final message in updates) {
        switch (message) {
          case SendPort port:
            commands = port;
            if (cancellation?.isCancelled == true) port.send(true);
          case LocalStorageMigrationProgress progress:
            onProgress?.call(progress);
          case null:
            return;
        }
      }
    }

    late int totalFiles;
    Future<void> copy() async {
      try {
        totalFiles = await _runCopyIsolate(
          databasePath,
          source,
          destination,
          roots,
          updates.sendPort,
          cancellation != null,
          onProgress != null,
        );
      } catch (_) {
        updates.close();
        rethrow;
      }
    }

    try {
      // 完成标记与进度走同一个端口，确保提交前已处理最后一次进度回调。
      await Future.wait([copy(), relay()]);
      return totalFiles;
    } finally {
      cancellation?._notifyWorker = null;
      updates.close();
    }
  }

  static Future<int> _runCopyIsolate(
    String databasePath,
    String source,
    String destination,
    List<String> roots,
    SendPort updates,
    bool cancellable,
    bool reportProgress,
  ) {
    final token = _isSaf(destination) ? ServicesBinding.rootIsolateToken : null;
    return Isolate.run(() async {
      final commands = cancellable ? ReceivePort() : null;
      var cancelled = false;
      if (commands != null) {
        commands.listen((_) => cancelled = true);
        updates.send(commands.sendPort);
      }
      try {
        if (token != null) {
          BackgroundIsolateBinaryMessenger.ensureInitialized(token);
        }
        return await overrideIO(
          () => withDatabase(
            databasePath,
            (db) => _copyContents(
              db,
              Directory(source),
              Directory(destination),
              roots,
              _copyToCreatedFile,
              cancellable ? () => cancelled : null,
              reportProgress ? updates.send : null,
            ),
          ),
        );
      } finally {
        commands?.close();
        updates.send(null);
      }
    });
  }

  static Future<int> _copyContents(
    Database db,
    Directory source,
    Directory destination,
    List<String> roots,
    Future<void> Function(File, File) copyFile,
    bool Function()? isCancelled,
    void Function(LocalStorageMigrationProgress)? onProgress,
  ) async {
    final sinceYield = Stopwatch()..start();
    Future<void> checkpoint() async {
      if (isCancelled == null) return;
      if (sinceYield.elapsedMilliseconds >= 100) {
        // 同步文件操作之间定时让出事件循环，接收取消消息。
        await Future<void>.delayed(Duration.zero);
        sinceYield.reset();
      }
      if (isCancelled()) throw const _MigrationCancelled();
    }

    await checkpoint();
    final safDestination = _isSaf(destination.path);
    // 提交前的记录只跟踪当前文件，启动时仍通过旧的路径打开书库。
    db.execute('''
      CREATE TABLE IF NOT EXISTS local_storage_copy (
        source TEXT NOT NULL,
        destination TEXT NOT NULL,
        staging TEXT NOT NULL,
        relative TEXT,
        modified INTEGER,
        changed INTEGER,
        document TEXT,
        probe TEXT,
        PRIMARY KEY (source, destination)
      );
    ''');
    final previous = db
        .select(
          'SELECT * FROM local_storage_copy WHERE source = ? AND destination = ?',
          roots,
        )
        .firstOrNull;
    final stagingName =
        previous?['staging'] as String? ??
        'venera-move-${const Uuid().v4()}.tmp';
    validateFileNameComponent(stagingName);
    final stage = destination.joinFile(stagingName);
    final bool stageExists;
    if (previous == null) {
      if (_existingFile(stage.path)) throw _contentConflict(stage.path);
      db.execute(
        'INSERT INTO local_storage_copy (source, destination, staging) VALUES (?, ?, ?)',
        [...roots, stagingName],
      );
      stageExists = false;
    } else {
      stageExists = _existingFile(stage.path);
      if (!safDestination && !stageExists && previous['relative'] != null) {
        _clearClaim(db, roots);
      }
    }
    final ({List<String> directories, List<_CopyEntry> files}) plan;
    // 不同 SAF 授权可指向同一目录。独有的探针可在源目录遍历时识别该情况。
    final nativeProbe = !safDestination && !stageExists && _isSaf(source.path);
    String? safProbe;
    if (safDestination) {
      if (stageExists) {
        safProbe = previous?['probe'] as String?;
        if (safProbe == null) throw _contentConflict(stage.path);
      } else {
        safProbe = await _createSafEntry(stage.path);
        db.execute(
          '''
          UPDATE local_storage_copy SET probe = ? WHERE source = ? AND destination = ?
        ''',
          [safProbe, ...roots],
        );
      }
    } else if (nativeProbe) {
      stage.createSync(exclusive: true);
    }
    try {
      plan = await _planCopy(
        source,
        destination,
        stageExists || nativeProbe || safProbe != null ? stagingName : null,
        checkpoint,
      );
    } finally {
      if (nativeProbe) stage.deleteSync();
      if (safProbe != null) {
        await _saf<void>('removeProbe', stage.path, {'document': safProbe});
        db.execute('''
          UPDATE local_storage_copy SET probe = NULL WHERE source = ? AND destination = ?
        ''', roots);
      }
    }
    if (!safDestination && stageExists && previous != null) {
      final relative = previous['relative'];
      final file = plan.files
          .where((file) => file.relative == relative)
          .firstOrNull;
      if (file != null) {
        final target = File(file.destination);
        if (_matchesClaim(
          target,
          previous['modified'] as int,
          previous['changed'] as int,
        )) {
          // 归属记录只会出现在原生独占创建成功之后。
          target.deleteSync();
        }
      }
      stage.deleteSync();
      _clearClaim(db, roots);
    }

    if (safDestination && previous?['document'] != null) {
      final relative = previous!['relative'];
      final pending = plan.files.indexWhere(
        (file) => file.relative == relative,
      );
      // 先收完上一份文档，避免新文件失败时覆盖它的归属记录。
      if (pending > 0) plan.files.insert(0, plan.files.removeAt(pending));
    }

    final totalFiles = plan.files.length;
    final sinceProgress = Stopwatch()..start();
    void report(int processedFiles) {
      if (onProgress == null) return;
      if (processedFiles > 1 &&
          processedFiles < totalFiles &&
          sinceProgress.elapsedMilliseconds < 100) {
        return;
      }
      sinceProgress.reset();
      onProgress((
        phase: LocalStorageMigrationPhase.copying,
        processedFiles: processedFiles,
        totalFiles: totalFiles,
      ));
    }

    report(0);
    for (final path in plan.directories) {
      await checkpoint();
      if (_type(path) != FileSystemEntityType.notFound) {
        throw _typeConflict(path);
      }
      if (safDestination) {
        await _createSafEntry(path, directory: true);
      } else {
        Directory(path).createSync();
      }
    }
    for (var index = 0; index < totalFiles; index++) {
      if (index > 0) report(index);
      await checkpoint();
      final entry = plan.files[index];
      final input = File(entry.source);
      final output = File(entry.destination);
      if (!_existingFile(input.path)) throw _typeConflict(input.path);
      if (_existingFile(output.path)) {
        final actual = await _fingerprint(output);
        final expected = await _fingerprint(input);
        if (actual == expected) continue;
        final owned = previous?['document'] as String?;
        if (!safDestination ||
            owned == null ||
            previous?['relative'] != entry.relative ||
            actual.length >= expected.length ||
            actual != await _fingerprint(input, limit: actual.length)) {
          throw _contentConflict(output.path);
        }
        await _copySafFile(input.path, output.path, owned, actual.length);
        _clearClaim(db, roots);
        continue;
      }
      if (safDestination) {
        final document = await _createSafEntry(output.path);
        // 在写入前保存 Provider 返回的新文档 URI。重试还要验证内容是源文件前缀。
        db.execute(
          '''
          UPDATE local_storage_copy SET relative = ?, document = ?
          WHERE source = ? AND destination = ?
        ''',
          [entry.relative, document, ...roots],
        );
        await _copySafFile(input.path, output.path, document, 0);
        _clearClaim(db, roots);
        continue;
      }
      stage.createSync(exclusive: true);
      await copyFile(input, stage);
      // 普通位置只复制一次到临时文件。最终文件名必须先由原生文件系统独占创建。
      try {
        output.createSync(exclusive: true);
      } on PathExistsException {
        _type(output.path);
        throw _contentConflict(output.path);
      }
      final claim = output.statSync();
      final modified = claim.modified.microsecondsSinceEpoch;
      final changed = claim.changed.microsecondsSinceEpoch;
      if (claim.size != 0) throw _contentConflict(output.path);
      db.execute(
        '''
        UPDATE local_storage_copy SET relative = ?, modified = ?, changed = ?
        WHERE source = ? AND destination = ?
      ''',
        [entry.relative, modified, changed, ...roots],
      );
      if (!_matchesClaim(output, modified, changed)) {
        throw _contentConflict(output.path);
      }
      stage.renameSync(output.path);
      _clearClaim(db, roots);
    }
    if (totalFiles > 0) report(totalFiles);
    await checkpoint();
    return totalFiles;
  }

  static void _clearClaim(Database db, List<String> roots) => db.execute('''
    UPDATE local_storage_copy SET relative = NULL, modified = NULL, changed = NULL, document = NULL
    WHERE source = ? AND destination = ?
  ''', roots);

  static bool _matchesClaim(File file, int modified, int changed) {
    if (!_existingFile(file.path)) return false;
    final stat = file.statSync();
    return stat.size == 0 &&
        stat.modified.microsecondsSinceEpoch == modified &&
        stat.changed.microsecondsSinceEpoch == changed;
  }

  static Future<({List<String> directories, List<_CopyEntry> files})> _planCopy(
    Directory source,
    Directory destination,
    String? stagingName,
    Future<void> Function() checkpoint,
  ) async {
    final directories = <String>[];
    final files = <_CopyEntry>[];
    Future<void> visit(
      String relative,
      Directory from,
      String targetPath,
      Directory? to,
    ) async {
      await checkpoint();
      final inputs = _entries(from);
      if (inputs.containsKey(stagingName)) {
        throw LocalStorageMigrationConflict(
          'Source and destination directories must not overlap',
          destination.path,
        );
      }
      final outputs = to == null ? <String, FileSystemEntity>{} : _entries(to);
      if (relative.isEmpty) outputs.remove(stagingName);
      for (final output in outputs.entries) {
        final matching = inputs[output.key];
        if (matching == null) {
          throw LocalStorageMigrationConflict(
            'The destination contains an extra entry',
            output.value.path,
          );
        }
        if ((matching is Directory) != (output.value is Directory)) {
          throw _typeConflict(output.value.path);
        }
      }
      for (final input in inputs.entries) {
        final child = input.value;
        final name = input.key;
        final output = outputs[name];
        final path = output?.path ?? FilePath.join(targetPath, name);
        final childRelative = '$relative$name';
        if (child is Directory) {
          if (output == null) directories.add(path);
          await visit('$childRelative/', child, path, output as Directory?);
        } else {
          files.add((
            relative: childRelative,
            source: child.path,
            destination: path,
          ));
        }
      }
    }

    await visit('', source, destination.path, destination);
    return (directories: directories, files: files);
  }

  static Map<String, FileSystemEntity> _entries(Directory directory) {
    final entries = <String, FileSystemEntity>{};
    for (final entry in directory.listSync(followLinks: false)) {
      if (entry is Link) throw _linkConflict(entry.path);
      if (entry is! File && entry is! Directory) {
        throw _typeConflict(entry.path);
      }
      final name = _isSaf(directory.path)
          ? entry.path.substring(directory.path.length + 1)
          : entry.name;
      try {
        validateFileNameComponent(name);
      } on FormatException {
        throw FileSystemException('Invalid directory entry name', entry.path);
      }
      if (entries.containsKey(name)) throw _typeConflict(entry.path);
      entries[name] = entry;
    }
    return entries;
  }

  static Future<_Fingerprint> _fingerprint(File file, {int? limit}) async {
    final size = limit ?? file.lengthSync();
    final input = file.openSync();
    final buffer = Uint8List(1024 * 1024);
    var length = 0;
    Stream<List<int>> chunks() async* {
      while (limit == null || length < limit) {
        final end = limit == null
            ? buffer.length
            : math.min(limit - length, buffer.length);
        final count = input.readIntoSync(buffer, 0, end);
        if (count == 0) break;
        length += count;
        yield Uint8List.sublistView(buffer, 0, count);
      }
    }

    try {
      final digest = await sha256.bind(chunks()).single;
      if ((limit != null || size > 0) && size != length) {
        throw FileSystemException('Incomplete file read', file.path);
      }
      return (length: length, digest: digest);
    } finally {
      input.closeSync();
    }
  }

  static Future<void> _copyToCreatedFile(File source, File target) =>
      copyFileBytesChecked(
        source,
        target,
        createDestination: false,
        synchronousIO: true,
      );

  static bool _existingFile(String path) {
    final type = _type(path);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) throw _typeConflict(path);
    return true;
  }

  static FileSystemEntityType _type(String path) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.link) throw _linkConflict(path);
    return type;
  }

  static LocalStorageMigrationConflict _contentConflict(String path) =>
      LocalStorageMigrationConflict(
        'The destination file differs from the source',
        path,
      );

  static LocalStorageMigrationConflict _typeConflict(String path) =>
      LocalStorageMigrationConflict(
        'The file or directory type does not match',
        path,
      );

  static LocalStorageMigrationConflict _linkConflict(String path) =>
      LocalStorageMigrationConflict('Symbolic links cannot be migrated', path);

  static bool _isSaf(String path) =>
      path.startsWith('android://') || path.startsWith('content://');

  static Future<String> _canonical(Directory directory) async {
    if (_type(directory.path) != FileSystemEntityType.directory) {
      throw _typeConflict(directory.path);
    }
    if (_isSaf(directory.path)) return p.posix.normalize(directory.path);
    final resolved = await directory.resolveSymbolicLinks();
    return Platform.isWindows ? resolved.toLowerCase() : resolved;
  }

  static Future<String> _createSafEntry(
    String path, {
    bool directory = false,
  }) async => (await _saf<String>('create', path, {'directory': directory}))!;

  static Future<void> _copySafFile(
    String source,
    String path,
    String document,
    int existingLength,
  ) => _saf<void>('copy', path, {
    'source': source,
    'document': document,
    'existingLength': existingLength,
  });

  static Future<T?> _saf<T>(
    String method,
    String path,
    Map<String, Object> args,
  ) async {
    const channel = MethodChannel('venera/local_storage_migration');
    try {
      return await channel.invokeMethod<T>(method, {'path': path, ...args});
    } on PlatformException catch (error) {
      final message = error.message ?? 'Local storage migration failed';
      final location = error.details as String? ?? path;
      if (error.code == 'conflict') {
        throw LocalStorageMigrationConflict(message, location);
      }
      throw FileSystemException(message, location);
    }
  }
}
