import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:isolate';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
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

enum LocalStorageCleanupIssue {
  publicationFailed,
  queueIncomplete,
  rollbackUnsafe,
  legacy,
  invalidRecord,
  unsafePath,
  sourceUnavailable,
  sourceChanged,
  targetUnavailable,
  targetChanged,
  unlistedEntry,
  fileDeleteFailed,
  interruptedDeletion,
  referenced,
  directoryDeleteFailed,
  cleanupFailed,
}

typedef LocalStorageCleanupStatus = ({
  String source,
  String destination,
  int? pendingFiles,
  Map<LocalStorageCleanupIssue, int> issues,
  bool published,
  bool pendingPublish,
  bool rollingBack,
  bool canRollback,
  bool damaged,
});

extension LocalStorageProtection on LocalStorageCleanupStatus {
  bool get blocksWrites => pendingPublish || damaged;
}

typedef LocalStorageMigrationResult = ({
  bool cancelled,
  String activePath,
  String oldPath,
  LocalStorageCleanupStatus? cleanup,
});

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
typedef _VerifiedFile = ({String relative, int length, String sha256});

class _CleanupFailure implements Exception {
  const _CleanupFailure(this.issue);

  final LocalStorageCleanupIssue issue;
}

/// 书库路径、绝对引用和清理清单一起提交。路径及下载记录落盘后才能清理。
class LocalStorageMigration {
  LocalStorageMigration({
    required this.db,
    required this.pathFile,
    required this.publish,
    this.persistRelated,
    this.downloadReferences,
    this.queueReady,
    this.currentPath,
    this.onCommitted,
    Future<void> Function(File, File)? copyFile,
    void Function(FileSystemEntity)? deleteEntry,
  }) : _copyFile = copyFile,
       _deleteEntry = deleteEntry;

  final Database db;
  final File pathFile;
  final void Function(String source, String destination) publish;
  final Future<void> Function()? persistRelated;
  final Iterable<String> Function()? downloadReferences;
  final bool Function()? queueReady;
  final String Function()? currentPath;
  final void Function()? onCommitted;
  String? _activePath;
  final Future<void> Function(File, File)? _copyFile;
  final void Function(FileSystemEntity)? _deleteEntry;

  static const _manifestVersion = 2;
  static final _running = <Object>{};
  static final _sha256 = RegExp(r'^[0-9a-f]{64}$');

  // 新记录不能写入旧表，否则降级后旧版会把整棵源目录当作可删除内容。
  void _ensureTable() {
    db.execute('''
    CREATE TABLE IF NOT EXISTS local_storage_move (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      source TEXT NOT NULL,
      destination TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS local_storage_cleanup (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      source TEXT NOT NULL,
      destination TEXT NOT NULL,
      version INTEGER NOT NULL,
      source_root TEXT NOT NULL,
      destination_root TEXT NOT NULL,
      checkpointed INTEGER NOT NULL DEFAULT 0,
      manifest_count INTEGER,
      summary TEXT
    );
    CREATE TABLE IF NOT EXISTS local_storage_cleanup_entry (
      relative TEXT PRIMARY KEY NOT NULL,
      length INTEGER,
      sha256 TEXT,
      deleting INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS local_storage_relocation (
      id TEXT NOT NULL,
      comic_type INTEGER NOT NULL,
      original TEXT NOT NULL,
      relocated TEXT NOT NULL,
      PRIMARY KEY (id, comic_type)
    );
  ''');
    if (!db
        .select('PRAGMA table_info(local_storage_cleanup)')
        .any((row) => row['name'] == 'manifest_count')) {
      db.execute(
        'ALTER TABLE local_storage_cleanup ADD COLUMN manifest_count INTEGER',
      );
    }
    if (!db
        .select('PRAGMA table_info(local_storage_cleanup_entry)')
        .any((row) => row['name'] == 'deleting')) {
      db.execute(
        'ALTER TABLE local_storage_cleanup_entry ADD COLUMN deleting INTEGER NOT NULL DEFAULT 0',
      );
    }
  }

  ResultSet _journal() => db.select('''
    SELECT source, destination, version, source_root, destination_root, checkpointed, manifest_count
    FROM local_storage_cleanup
    UNION ALL
    SELECT source, destination, NULL, NULL, NULL, 0, NULL FROM local_storage_move
  ''');

  bool get hasPendingCleanup {
    _ensureTable();
    return _journal().isNotEmpty || _hasCleanupEntries;
  }

  bool get _hasCleanupEntries =>
      db
          .select('SELECT 1 FROM local_storage_cleanup_entry LIMIT 1')
          .isNotEmpty ||
      db.select('SELECT 1 FROM local_storage_relocation LIMIT 1').isNotEmpty;

  String get _databasePath =>
      db
              .select('PRAGMA database_list')
              .singleWhere((row) => row['name'] == 'main')['file']
          as String;

  Future<T> _exclusive<T>(Future<T> Function() action) async {
    final databasePath = _databasePath;
    final lock = databasePath.isEmpty ? db : p.canonicalize(databasePath);
    if (!_running.add(lock)) {
      throw StateError('A library storage operation is already running.');
    }
    try {
      _ensureTable();
      return await action();
    } finally {
      _running.remove(lock);
    }
  }

  void _requireNoJournal() {
    final rows = _journal();
    if (rows.isNotEmpty || _hasCleanupEntries) {
      throw LocalStorageMigrationConflict(
        'Finish the previous library cleanup before moving again.',
        rows.firstOrNull?['source']?.toString() ?? pathFile.path,
      );
    }
  }

  Future<File> _stagePath(String path) =>
      File('${pathFile.path}.new').writeAsString(path, flush: true);

  Future<void> _savePath(String path) async {
    final temporary = await _stagePath(path);
    await temporary.rename(pathFile.path);
  }

  static bool _validRoots(String source, String destination) =>
      (_isSaf(source) || p.isAbsolute(source)) &&
      (_isSaf(destination) || p.isAbsolute(destination)) &&
      !source.contains('\u0000') &&
      !destination.contains('\u0000') &&
      !_overlaps(source, destination);

  static bool _overlaps(String source, String destination) =>
      p.equals(source, destination) ||
      p.isWithin(source, destination) ||
      p.isWithin(destination, source);

  /// Windows 路径比较会折叠大小写。必须用引用本身的拼写重新定位根前缀。
  static bool ownsReference(String root, String reference) {
    if (!p.equals(root, reference) && !p.isWithin(root, reference)) {
      return false;
    }
    if (_isSaf(root)) {
      return reference == root || reference.startsWith('$root/');
    }
    final parts = p.split(p.normalize(reference));
    final depth = p.split(p.normalize(root)).length;
    if (parts.length < depth || p.split(reference).contains('..')) return false;
    final prefix = p.joinAll(parts.take(depth));
    try {
      return FileSystemEntity.typeSync(prefix, followLinks: false) ==
              FileSystemEntityType.directory &&
          !_reparsePoint(prefix) &&
          FileSystemEntity.identicalSync(root, prefix);
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _publish(
    String source,
    String destination, {
    required bool checkpointed,
    bool rollback = false,
  }) async {
    final configured = pathFile.existsSync()
        ? pathFile.readAsStringSync()
        : null;
    if (!rollback &&
        (checkpointed && configured != destination ||
            configured != null &&
                configured != source &&
                configured != destination)) {
      throw FileSystemException(
        'Unexpected configured storage path',
        pathFile.path,
      );
    }
    if (queueReady?.call() == false) {
      throw const _CleanupFailure(LocalStorageCleanupIssue.queueIncomplete);
    }
    if (!checkpointed && !await canReadRoot(destination)) {
      throw FileSystemException(
        'The relocated comic directory is unavailable.',
        destination,
      );
    }
    // 只有路径和下载队列均已落盘才算发布成功。中断时按同一方向重放。
    if (configured != destination) await _savePath(destination);
    publish(source, destination);
    _activePath = destination;
    await persistRelated?.call();
    if (currentPath != null && currentPath!() != destination ||
        pathFile.readAsStringSync() != destination ||
        queueReady?.call() == false) {
      throw FileSystemException('Storage switch incomplete', destination);
    }
    if (!rollback && !checkpointed) {
      // 无清单的旧记录一旦落盘就转存为只可人工核对的已发布记录。
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute(
          '''INSERT INTO local_storage_cleanup
          (id, source, destination, version, source_root, destination_root, checkpointed)
          SELECT 1, source, destination, 1, source, destination, 1 FROM local_storage_move''',
        );
        db.execute('DELETE FROM local_storage_move');
        db.execute(
          'UPDATE local_storage_cleanup SET checkpointed = 1 WHERE id = 1',
        );
        db.execute('COMMIT');
      } catch (_) {
        if (!db.autocommit) db.execute('ROLLBACK');
        rethrow;
      }
    }
  }

  void _forgetJournal() {
    db.execute('BEGIN IMMEDIATE');
    try {
      db.execute('DELETE FROM local_storage_cleanup_entry');
      db.execute('DELETE FROM local_storage_relocation');
      db.execute('DELETE FROM local_storage_cleanup');
      db.execute('DELETE FROM local_storage_move');
      db.execute('COMMIT');
    } catch (_) {
      if (!db.autocommit) db.execute('ROLLBACK');
      rethrow;
    }
  }

  bool _damaged(ResultSet rows) {
    if (rows.length != 1) return true;
    final row = rows.single;
    final source = row['source'];
    final destination = row['destination'];
    if (source is! String ||
        destination is! String ||
        !_validRoots(source, destination)) {
      return true;
    }
    final version = row['version'];
    if (version == null) return _hasCleanupEntries;
    if (version == 1) return ![0, 1].contains(row['checkpointed']);
    if (version != _manifestVersion ||
        ![-1, 0, 1].contains(row['checkpointed'])) {
      return true;
    }
    final from = row['source_root'];
    final to = row['destination_root'];
    return from is! String ||
        to is! String ||
        (!_isSaf(source) && !_isSaf(destination) && !_validRoots(from, to));
  }

  /// 损坏记录只能在人工确认后清除，不尝试从错误的表头推导任何文件操作。
  Future<void> ignoreCleanup() => _exclusive(() async {
    final rows = _journal();
    if (!_damaged(rows)) {
      final row = rows.single;
      if (row['checkpointed'] == -1) {
        throw const FormatException('Rollback incomplete');
      }
      await _publish(
        row['source'] as String,
        row['destination'] as String,
        checkpointed: row['checkpointed'] == 1,
      );
    }
    _forgetJournal();
  });

  static const _unsafeRollback = _CleanupFailure(
    LocalStorageCleanupIssue.rollbackUnsafe,
  );

  Future<void> _verifyRollback(Row header) async {
    if (queueReady?.call() == false) {
      throw const _CleanupFailure(LocalStorageCleanupIssue.queueIncomplete);
    }
    final source = header['source'] as String;
    final destination = header['destination'] as String;
    final root = header['source_root'] as String;
    if (header['version'] != _manifestVersion || _isSaf(source)) {
      throw _unsafeRollback;
    }
    _checkRoot(source, root, LocalStorageCleanupIssue.rollbackUnsafe);
    final files = db.select('SELECT * FROM local_storage_cleanup_entry');
    if (files.length != header['manifest_count']) throw _unsafeRollback;
    for (final file in files) {
      final relative = file['relative'] as String;
      if (file['deleting'] != 0 ||
          file['length'] is! int ||
          file['sha256'] is! String) {
        throw _unsafeRollback;
      }
      final input = File(_manifestPath(root, relative));
      _checkComponents(
        root,
        input.path,
        LocalStorageCleanupIssue.rollbackUnsafe,
      );
      final before = _cleanupFileStat(input, source: true);
      await _verifyCleanupFingerprint(
        input,
        before,
        file['length'] as int,
        file['sha256'] as String,
        source: true,
      );
      _checkComponents(
        root,
        input.path,
        LocalStorageCleanupIssue.rollbackUnsafe,
      );
      _requireUnchanged(input, before, source: true);
    }
    _checkRoot(source, root, LocalStorageCleanupIssue.rollbackUnsafe);
    void checkDirectory(String path) {
      if (!ownsReference(source, path)) throw _unsafeRollback;
      final actual = p.equals(source, path)
          ? root
          : p.join(root, p.relative(path, from: source));
      _checkComponents(root, actual, LocalStorageCleanupIssue.rollbackUnsafe);
      if (_cleanupType(actual) != FileSystemEntityType.directory) {
        throw _unsafeRollback;
      }
    }

    final refs = {
      for (final ref in db.select('SELECT * FROM local_storage_relocation'))
        (ref['id'], ref['comic_type']): ref,
    };
    for (final comic in db.select(
      'SELECT id, comic_type, directory FROM comics',
    )) {
      final path = comic['directory'] as String;
      final ref = refs.remove((comic['id'], comic['comic_type']));
      if (ref != null) {
        final old = ref['original'] as String;
        if (path != (header['checkpointed'] == -1 ? old : ref['relocated'])) {
          throw _unsafeRollback;
        }
        checkDirectory(old);
      } else if (!path.contains('/') && !path.contains('\\')) {
        if (path.isNotEmpty) validateFileNameComponent(path);
        checkDirectory(path.isEmpty ? source : p.join(source, path));
      } else if (_overlaps(destination, path)) {
        throw _unsafeRollback;
      }
    }
    if (refs.isNotEmpty) throw _unsafeRollback;
    for (final output in downloadReferences?.call() ?? const <String>[]) {
      if (p.equals(output, destination) || p.isWithin(destination, output)) {
        if (!hasExactPrefix(destination, output)) throw _unsafeRollback;
        checkDirectory(
          p.equals(output, destination)
              ? source
              : p.join(source, p.relative(output, from: destination)),
        );
      } else if (p.equals(output, source) || p.isWithin(source, output)) {
        checkDirectory(output);
      }
    }
  }

  /// 回退方向与原始引用一起提交，重启后仍需重新验证源文件。
  Future<LocalStorageCleanupStatus?> rollback() => _exclusive(() async {
    final rows = _journal();
    if (_damaged(rows)) return _recover();
    final row = rows.single;
    if (row['checkpointed'] == -1) return _recover();
    if (row['checkpointed'] != 0 || row['version'] != _manifestVersion) {
      // 手动回退绝不能意外触发正向发布或清理。
      if (row['checkpointed'] == 1) {
        throw const FormatException(
          'The storage switch has already been published.',
        );
      }
      return _blocked(row, LocalStorageCleanupIssue.rollbackUnsafe);
    }
    try {
      await _verifyRollback(row);
    } catch (error, stack) {
      Log.error('Local storage rollback', error, stack);
      return _blocked(
        row,
        error is _CleanupFailure &&
                error.issue == LocalStorageCleanupIssue.queueIncomplete
            ? error.issue
            : LocalStorageCleanupIssue.rollbackUnsafe,
      );
    }
    db.execute('BEGIN IMMEDIATE');
    try {
      for (final ref in db.select('SELECT * FROM local_storage_relocation')) {
        db.execute(
          'UPDATE comics SET directory = ? WHERE id = ? AND comic_type = ? AND directory = ?',
          [ref['original'], ref['id'], ref['comic_type'], ref['relocated']],
        );
        if (db.updatedRows != 1) throw _unsafeRollback;
      }
      db.execute('UPDATE local_storage_cleanup SET checkpointed = -1');
      db.execute('COMMIT');
    } catch (_) {
      if (!db.autocommit) db.execute('ROLLBACK');
      rethrow;
    }
    return _recover(verifiedRollback: true);
  });

  LocalStorageCleanupStatus _blocked(
    Row row,
    LocalStorageCleanupIssue reason,
  ) => (
    source: row['source'] as String,
    destination: row['destination'] as String,
    pendingFiles: null,
    issues: {reason: 1},
    published: false,
    pendingPublish: true,
    rollingBack: row['checkpointed'] == -1,
    canRollback:
        row['checkpointed'] == 0 &&
        row['version'] == _manifestVersion &&
        row['manifest_count'] is int &&
        !_isSaf(row['source'] as String),
    damaged: false,
  );

  LocalStorageCleanupStatus interruptedStatus(
    String source,
    String destination,
  ) => (
    source: source,
    destination: destination,
    pendingFiles: null,
    issues: const {LocalStorageCleanupIssue.publicationFailed: 1},
    published: false,
    pendingPublish: true,
    rollingBack: false,
    canRollback: false,
    damaged: false,
  );

  Future<LocalStorageCleanupStatus?> recover() => _exclusive(_recover);

  Future<LocalStorageCleanupStatus?> _recover({
    bool verifiedRollback = false,
  }) async {
    final rows = _journal();
    if (rows.isEmpty && !_hasCleanupEntries) return null;
    final entries =
        db
                .select(
                  'SELECT COUNT(*) AS total FROM local_storage_cleanup_entry',
                )
                .single['total']
            as int;
    final row = rows.firstOrNull;
    final source = switch (row?['source']) {
      final String value => value,
      _ => '',
    };
    final destination = switch (row?['destination']) {
      final String value => value,
      _ => '',
    };
    final version = row?['version'];
    final issues = <LocalStorageCleanupIssue, int>{};
    var published = false;

    final from = row?['source_root'];
    final to = row?['destination_root'];
    final saf = _isSaf(source) || _isSaf(destination);
    final checkpointed = row?['checkpointed'] == 1;
    final rollingBack = row?['checkpointed'] == -1;
    final legacy = version == null || version == 1;
    final damaged = _damaged(rows);
    if (damaged) {
      issues[LocalStorageCleanupIssue.invalidRecord] = 1;
    } else {
      try {
        if (rollingBack) {
          if (!verifiedRollback) {
            try {
              await _verifyRollback(row!);
            } catch (error, stack) {
              Log.error('Local storage rollback', error, stack);
              return _blocked(row!, LocalStorageCleanupIssue.rollbackUnsafe);
            }
          }
          await _publish(
            destination,
            source,
            checkpointed: false,
            rollback: true,
          );
          _forgetJournal();
          return null;
        }
        await _publish(source, destination, checkpointed: checkpointed);
        published = true;
      } catch (error, stack) {
        Log.error('Local storage publication', error, stack);
        issues[error is _CleanupFailure
                ? error.issue
                : LocalStorageCleanupIssue.publicationFailed] =
            1;
      }
      if (legacy) {
        issues[LocalStorageCleanupIssue.legacy] = 1;
      } else if (saf) {
        // SAF 无法通过原生文件标识排除两个授权指向同一份文档。
        issues[LocalStorageCleanupIssue.unsafePath] = math.max(1, entries);
      } else if (issues.isEmpty && from is String && to is String) {
        try {
          final databasePath = _databasePath;
          final deleteEntry = _deleteEntry;
          final outputs = downloadReferences?.call().toList() ?? <String>[];
          issues.addAll(
            databasePath.isEmpty || deleteEntry != null
                ? await _cleanVerifiedEntries(
                    db,
                    source,
                    destination,
                    from,
                    to,
                    outputs,
                    deleteEntry,
                  )
                : await _cleanInBackground(
                    databasePath,
                    source,
                    destination,
                    from,
                    to,
                    outputs,
                  ),
          );
        } catch (error, stack) {
          Log.error('Local storage cleanup', error, stack);
          issues[LocalStorageCleanupIssue.cleanupFailed] = 1;
        }
      }
    }

    int? pendingFiles;
    try {
      if (issues.isEmpty) {
        _forgetJournal();
        return null;
      }
      if (version == _manifestVersion) {
        pendingFiles =
            db
                    .select(
                      'SELECT COUNT(*) AS total FROM local_storage_cleanup_entry WHERE length IS NOT NULL',
                    )
                    .single['total']
                as int;
        db.execute(
          'UPDATE local_storage_cleanup SET summary = ? WHERE id = 1',
          [
            jsonEncode({
              for (final issue in issues.entries) issue.key.name: issue.value,
            }),
          ],
        );
      }
    } on SqliteException catch (error, stack) {
      Log.error('Local storage cleanup journal', error, stack);
      issues[LocalStorageCleanupIssue.cleanupFailed] = 1;
    }
    return (
      source: source,
      destination: destination,
      pendingFiles: pendingFiles,
      issues: Map<LocalStorageCleanupIssue, int>.unmodifiable(issues),
      published: published,
      pendingPublish: !damaged && !published,
      rollingBack: !damaged && rollingBack,
      damaged: damaged,
      canRollback:
          !damaged &&
          !published &&
          !legacy &&
          !checkpointed &&
          !rollingBack &&
          !_isSaf(source) &&
          row?['manifest_count'] is int,
    );
  }

  static Future<Map<LocalStorageCleanupIssue, int>> _cleanInBackground(
    String databasePath,
    String source,
    String destination,
    String from,
    String to,
    List<String> outputs,
  ) => Isolate.run(
    () => withDatabase(
      databasePath,
      (db) => _cleanVerifiedEntries(
        db,
        source,
        destination,
        from,
        to,
        outputs,
        null,
      ),
    ),
  );

  static Future<Map<LocalStorageCleanupIssue, int>> _cleanVerifiedEntries(
    Database db,
    String source,
    String destination,
    String from,
    String to,
    List<String> outputs,
    void Function(FileSystemEntity)? deleteEntry,
  ) async {
    final rows = db.select('SELECT * FROM local_storage_cleanup_entry');
    final remaining = {
      for (final row in rows)
        if (row['relative'] case final String relative) relative,
    };
    final issues = <LocalStorageCleanupIssue, int>{};
    void record(LocalStorageCleanupIssue issue) =>
        issues.update(issue, (count) => count + 1, ifAbsent: () => 1);
    void forget(String relative) {
      db.execute('DELETE FROM local_storage_cleanup_entry WHERE relative = ?', [
        relative,
      ]);
      remaining.remove(relative);
    }

    try {
      _checkRoot(source, from, LocalStorageCleanupIssue.sourceUnavailable);
      _checkRoot(destination, to, LocalStorageCleanupIssue.targetUnavailable);
      _requireDistinct(from, to);
    } on _CleanupFailure catch (failure) {
      return {failure.issue: math.max(1, rows.length)};
    }

    // 写入方已在主 isolate 停写。保留配置路径与解析路径两种表示，覆盖短路径和别名。
    final references = <String>{};
    for (final reference in [
      for (final row in db.select('SELECT directory FROM comics'))
        row['directory'] as String,
      ...outputs,
    ]) {
      if (!p.isAbsolute(reference) || _isSaf(reference)) continue;
      references.add(reference);
      try {
        references.add(File(reference).resolveSymbolicLinksSync());
      } on FileSystemException {
        // 缺失的引用也参与字面路径比较。
      }
    }
    references.removeWhere(
      (ref) => !_overlaps(ref, from) && !_overlaps(ref, source),
    );
    bool referenced(String path) =>
        references.any((ref) => _overlaps(ref, path));
    final affectedParents = <String>{};
    for (final row in rows) {
      final relative = row['relative'];
      final length = row['length'];
      final digest = row['sha256'];
      if (relative is! String) {
        record(LocalStorageCleanupIssue.invalidRecord);
        continue;
      }
      final String inputPath;
      final String outputPath;
      try {
        inputPath = _manifestPath(from, relative);
        outputPath = _manifestPath(to, relative);
      } on FormatException {
        record(LocalStorageCleanupIssue.invalidRecord);
        continue;
      }

      if (length == null && digest == null) {
        // 先前未能移除的子目录可能已被替换，交由用户确认或移除。
        if (FileSystemEntity.typeSync(inputPath, followLinks: false) ==
            FileSystemEntityType.notFound) {
          forget(relative);
        } else {
          record(LocalStorageCleanupIssue.directoryDeleteFailed);
        }
        continue;
      }
      if (length is! int ||
          length < 0 ||
          digest is! String ||
          !_sha256.hasMatch(digest)) {
        record(LocalStorageCleanupIssue.invalidRecord);
        continue;
      }

      final input = File(inputPath);
      final output = File(outputPath);
      if (row['deleting'] != 0) {
        // 删除与销账之间退出时，同名同内容也不能证明还是当初的文件。
        if (FileSystemEntity.typeSync(inputPath, followLinks: false) ==
            FileSystemEntityType.notFound) {
          forget(relative);
        } else {
          record(LocalStorageCleanupIssue.interruptedDeletion);
        }
        continue;
      }
      if (referenced(inputPath) ||
          referenced(p.joinAll([source, ...relative.split('/')]))) {
        record(LocalStorageCleanupIssue.referenced);
        continue;
      }
      late FileStat beforeInput;
      try {
        _checkComponents(
          from,
          inputPath,
          LocalStorageCleanupIssue.sourceUnavailable,
        );
        _checkComponents(
          to,
          outputPath,
          LocalStorageCleanupIssue.targetUnavailable,
        );
        beforeInput = _cleanupFileStat(input, source: true);
        final beforeOutput = _cleanupFileStat(output, source: false);
        _requireDistinct(inputPath, outputPath);
        await _verifyCleanupFingerprint(
          output,
          beforeOutput,
          length,
          digest,
          source: false,
        );
        await _verifyCleanupFingerprint(
          input,
          beforeInput,
          length,
          digest,
          source: true,
        );
        db.execute(
          'UPDATE local_storage_cleanup_entry SET deleting = 1 WHERE relative = ? AND deleting = 0',
          [relative],
        );
        if (db.updatedRows != 1) {
          record(LocalStorageCleanupIssue.interruptedDeletion);
          continue;
        }
        // 两次读取与日志写入之间可能有外部写入。删除前最后检查路径和文件属性。
        _checkRoot(source, from, LocalStorageCleanupIssue.sourceUnavailable);
        _checkRoot(destination, to, LocalStorageCleanupIssue.targetUnavailable);
        _requireDistinct(source, destination);
        _checkComponents(
          from,
          inputPath,
          LocalStorageCleanupIssue.sourceUnavailable,
        );
        _checkComponents(
          to,
          outputPath,
          LocalStorageCleanupIssue.targetUnavailable,
        );
        _requireUnchanged(input, beforeInput, source: true);
        _requireUnchanged(output, beforeOutput, source: false);
        _requireDistinct(inputPath, outputPath);
      } on _CleanupFailure catch (failure) {
        db.execute(
          'UPDATE local_storage_cleanup_entry SET deleting = 0 WHERE relative = ? AND deleting = 1',
          [relative],
        );
        record(failure.issue);
        continue;
      }

      try {
        _delete(input, deleteEntry);
      } catch (error, stack) {
        Log.error('Local storage file cleanup', error, stack);
        // 明确删除失败且原件仍未变化才允许下次重试，否则保持删除中。
        try {
          _requireUnchanged(input, beforeInput, source: true);
          db.execute(
            'UPDATE local_storage_cleanup_entry SET deleting = 0 WHERE relative = ?',
            [relative],
          );
        } on _CleanupFailure {
          record(LocalStorageCleanupIssue.interruptedDeletion);
          continue;
        }
        record(LocalStorageCleanupIssue.fileDeleteFailed);
        continue;
      }
      if (FileSystemEntity.typeSync(inputPath, followLinks: false) !=
          FileSystemEntityType.notFound) {
        record(LocalStorageCleanupIssue.interruptedDeletion);
        continue;
      }
      forget(relative);

      // 同一卷可能包含数千页，每个受影响的目录只检查一次。
      var parent = p.dirname(inputPath);
      while (p.isWithin(from, parent) && affectedParents.add(parent)) {
        parent = p.dirname(parent);
      }
    }

    // 先子后父，始终保留根目录。非递归删除也会拒绝列举后又写入的内容。
    final parents = affectedParents.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    for (final parent in parents) {
      try {
        if (referenced(parent)) continue;
        _checkRoot(source, from, LocalStorageCleanupIssue.sourceUnavailable);
        _checkRoot(destination, to, LocalStorageCleanupIssue.targetUnavailable);
        _requireDistinct(source, destination);
        final directory = Directory(parent);
        _checkComponents(
          from,
          parent,
          LocalStorageCleanupIssue.sourceUnavailable,
        );
        if (_cleanupType(parent) != FileSystemEntityType.directory ||
            directory.listSync(followLinks: false).isNotEmpty) {
          continue;
        }
        _delete(directory, deleteEntry);
      } catch (error, stack) {
        Log.error('Local storage directory cleanup', error, stack);
        final directoryRelative = p
            .split(p.relative(parent, from: from))
            .join('/');
        if (remaining.add(directoryRelative)) {
          db.execute(
            'INSERT INTO local_storage_cleanup_entry (relative) VALUES (?)',
            [directoryRelative],
          );
          record(LocalStorageCleanupIssue.directoryDeleteFailed);
        }
      }
    }

    // 只列出旧目录中剩余的内容，续跑时无需重新读取已经清理的文件。
    final directories = [(from, '')];
    while (directories.isNotEmpty) {
      final (path, relative) = directories.removeLast();
      try {
        _checkComponents(
          from,
          path,
          LocalStorageCleanupIssue.sourceUnavailable,
        );
        if (_cleanupType(path) != FileSystemEntityType.directory) {
          record(LocalStorageCleanupIssue.sourceUnavailable);
          continue;
        }
        final entries = Directory(path).listSync(followLinks: false);
        if (entries.isEmpty &&
            relative.isNotEmpty &&
            !remaining.contains(relative.substring(0, relative.length - 1))) {
          record(LocalStorageCleanupIssue.unlistedEntry);
        }
        for (final entry in entries) {
          final child = '$relative${entry.name}';
          if (entry is Directory) {
            directories.add((entry.path, '$child/'));
          } else if (!remaining.contains(child)) {
            record(
              entry is Link
                  ? LocalStorageCleanupIssue.unsafePath
                  : LocalStorageCleanupIssue.unlistedEntry,
            );
          }
        }
      } on FileSystemException catch (error, stack) {
        Log.error('Local storage cleanup inventory', error, stack);
        record(LocalStorageCleanupIssue.sourceUnavailable);
      } on _CleanupFailure catch (failure) {
        record(failure.issue);
      }
    }
    return issues;
  }

  static String _manifestPath(String root, String relative) {
    final parts = relative.split('/');
    for (final part in parts) {
      validateFileNameComponent(part);
      if (Platform.isWindows && (part.endsWith('.') || part.endsWith(' '))) {
        throw const FormatException('Aliased Windows path');
      }
    }
    return p.joinAll([root, ...parts]);
  }

  // 回退时目标盘可能已离线，只有原拼写完全一致的路径才能反向恢复。
  static bool hasExactPrefix(String root, String reference) {
    if (_isSaf(root)) {
      return reference == root || reference.startsWith('$root/');
    }
    final parts = p.split(p.normalize(root));
    final path = p.split(p.normalize(reference));
    return path.length >= parts.length &&
        !p.split(reference).contains('..') &&
        parts.asMap().entries.every((entry) => entry.value == path[entry.key]);
  }

  static void _delete(
    FileSystemEntity entry,
    void Function(FileSystemEntity)? override,
  ) {
    if (override == null) {
      entry.deleteSync();
    } else {
      override(entry);
    }
  }

  // Dart 的 link 类型不能覆盖所有 Windows 重解析点。属性读取失败同样拒绝删除。
  static final _attributes = ffi.DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        ffi.Uint32 Function(ffi.Pointer<Utf16>),
        int Function(ffi.Pointer<Utf16>)
      >('GetFileAttributesW');

  static bool _reparsePoint(String path) {
    if (!Platform.isWindows) return false;
    final pointer = path.toNativeUtf16();
    try {
      return _attributes(pointer) & 0x400 != 0;
    } finally {
      malloc.free(pointer);
    }
  }

  static void _checkComponents(
    String root,
    String path,
    LocalStorageCleanupIssue unavailable,
  ) {
    if (root == path) return;
    if (!p.isWithin(root, path)) {
      throw const _CleanupFailure(LocalStorageCleanupIssue.unsafePath);
    }
    final parts = p.split(p.relative(path, from: root));
    var current = root;
    try {
      for (var i = 0; i < parts.length; i++) {
        current = p.join(current, parts[i]);
        final type = _cleanupType(current);
        if (type == FileSystemEntityType.notFound) {
          throw _CleanupFailure(unavailable);
        }
        if (i < parts.length - 1 && type != FileSystemEntityType.directory) {
          throw const _CleanupFailure(LocalStorageCleanupIssue.unsafePath);
        }
      }
    } on FileSystemException {
      throw _CleanupFailure(unavailable);
    }
  }

  static FileSystemEntityType _cleanupType(String path) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return type;
    if (type == FileSystemEntityType.link ||
        _reparsePoint(path) ||
        !p.equals(path, File(path).resolveSymbolicLinksSync())) {
      throw const _CleanupFailure(LocalStorageCleanupIssue.unsafePath);
    }
    return type;
  }

  static void _checkRoot(
    String configured,
    String canonical,
    LocalStorageCleanupIssue unavailable,
  ) {
    try {
      if (_cleanupType(canonical) != FileSystemEntityType.directory) {
        throw _CleanupFailure(unavailable);
      }
      if (FileSystemEntity.typeSync(configured, followLinks: false) !=
              FileSystemEntityType.directory ||
          _reparsePoint(configured) ||
          !FileSystemEntity.identicalSync(configured, canonical) ||
          !p.equals(
            Directory(configured).resolveSymbolicLinksSync(),
            canonical,
          )) {
        throw const _CleanupFailure(LocalStorageCleanupIssue.unsafePath);
      }
    } on FileSystemException catch (error, stack) {
      Log.error('Local storage cleanup root', error, stack);
      throw _CleanupFailure(unavailable);
    }
  }

  static void _requireDistinct(String from, String to) {
    try {
      if (!FileSystemEntity.identicalSync(from, to)) return;
    } on FileSystemException catch (error, stack) {
      Log.error('Local storage cleanup identity', error, stack);
    }
    throw const _CleanupFailure(LocalStorageCleanupIssue.unsafePath);
  }

  static FileStat _cleanupFileStat(File file, {required bool source}) {
    final unavailable = source
        ? LocalStorageCleanupIssue.sourceUnavailable
        : LocalStorageCleanupIssue.targetUnavailable;
    try {
      final type = _cleanupType(file.path);
      if (type == FileSystemEntityType.notFound) {
        throw _CleanupFailure(unavailable);
      }
      if (type != FileSystemEntityType.file) {
        throw const _CleanupFailure(LocalStorageCleanupIssue.unsafePath);
      }
      final stat = file.statSync();
      if (stat.type == FileSystemEntityType.file) return stat;
    } on FileSystemException catch (error, stack) {
      Log.error('Local storage cleanup stat', error, stack);
    }
    throw _CleanupFailure(unavailable);
  }

  static Future<void> _verifyCleanupFingerprint(
    File file,
    FileStat stat,
    int length,
    String digest, {
    required bool source,
  }) async {
    if (stat.size == length) {
      try {
        final fingerprint = await _fingerprint(file);
        if (fingerprint.length == length &&
            fingerprint.digest.toString() == digest) {
          return;
        }
      } on FileSystemException catch (error, stack) {
        Log.error('Local storage cleanup fingerprint', error, stack);
        throw _CleanupFailure(
          source
              ? LocalStorageCleanupIssue.sourceUnavailable
              : LocalStorageCleanupIssue.targetUnavailable,
        );
      }
    }
    throw _CleanupFailure(
      source
          ? LocalStorageCleanupIssue.sourceChanged
          : LocalStorageCleanupIssue.targetChanged,
    );
  }

  static void _requireUnchanged(
    File file,
    FileStat before, {
    required bool source,
  }) {
    final current = _cleanupFileStat(file, source: source);
    if (current.size != before.size ||
        current.modified != before.modified ||
        current.changed != before.changed ||
        current.mode != before.mode) {
      throw _CleanupFailure(
        source
            ? LocalStorageCleanupIssue.sourceChanged
            : LocalStorageCleanupIssue.targetChanged,
      );
    }
  }

  static Future<bool> canReadRoot(String path) async {
    try {
      final directory = Directory(path);
      if (!await directory.exists() ||
          (await directory.stat()).type != FileSystemEntityType.directory) {
        return false;
      }
      await directory.list(followLinks: false).take(1).drain<void>();
      return true;
    } on FileSystemException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> rebind(
    String source,
    Directory destination,
  ) => _exclusive(() async {
    _requireNoJournal();
    if (!_validRoots(source, destination.path)) {
      throw _typeConflict(destination.path);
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
    if (await canReadRoot(source)) {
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
  });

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
  }) => _exclusive(() async {
    _activePath = source.path;
    onProgress?.call((
      phase: LocalStorageMigrationPhase.planning,
      processedFiles: 0,
      totalFiles: null,
    ));
    bool isCancelled() => cancellation?.isCancelled == true;
    final cancelled = (
      cancelled: true,
      activePath: source.path,
      oldPath: source.path,
      cleanup: null,
    );
    if (isCancelled()) return cancelled;
    _requireNoJournal();
    final sourcePath = await _canonical(source);
    final destinationPath = await _canonical(destination);
    if (_overlaps(sourcePath, destinationPath) ||
        _overlaps(source.path, destination.path)) {
      throw LocalStorageMigrationConflict(
        'Source and destination directories must not overlap',
        destination.path,
      );
    }
    // 只有续传记录使用历史的大小写折叠键。任何实际 I/O 都使用原始解析路径。
    final roots = [
      for (final root in [sourcePath, destinationPath])
        Platform.isWindows ? root.toLowerCase() : root,
    ];
    final databasePath = _databasePath;
    final copyFile = _copyFile;
    List<_VerifiedFile> manifest;
    try {
      if (copyFile == null && databasePath.isNotEmpty) {
        manifest = await _copyInBackground(
          databasePath,
          source.path,
          destination.path,
          roots,
          cancellation,
          onProgress,
        );
      } else {
        manifest = await _copyContents(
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
      return cancelled;
    }
    // 即使后台刚好完成，主 isolate 上已经收到的取消请求仍优先于提交。
    if (isCancelled()) return cancelled;
    if (await _canonical(source) != sourcePath ||
        await _canonical(destination) != destinationPath) {
      throw _typeConflict(destination.path);
    }
    if (isCancelled()) return cancelled;
    cancellation?._committing = true;
    onProgress?.call((
      phase: LocalStorageMigrationPhase.committing,
      processedFiles: manifest.length,
      totalFiles: manifest.length,
    ));
    final synchronous = db.select('PRAGMA synchronous').single['synchronous'];
    // 回滚日志模式下 EXTRA 还会同步日志所在目录，提交确认后才允许清理。
    db.execute('PRAGMA synchronous = EXTRA');
    try {
      db.execute('BEGIN IMMEDIATE');
      _requireNoJournal();
      for (final row in db.select(
        'SELECT id, comic_type, directory FROM comics',
      )) {
        final directory = row['directory'] as String;
        if (ownsReference(source.path, directory)) {
          final relocated = p.equals(source.path, directory)
              ? destination.path
              : p.join(
                  destination.path,
                  p.relative(directory, from: source.path),
                );
          db.execute(
            'INSERT INTO local_storage_relocation (id, comic_type, original, relocated) VALUES (?, ?, ?, ?)',
            [row['id'], row['comic_type'], directory, relocated],
          );
          db.execute(
            'UPDATE comics SET directory = ? WHERE id = ? AND comic_type = ?',
            [relocated, row['id'], row['comic_type']],
          );
        }
      }
      db.execute(
        '''INSERT INTO local_storage_cleanup
        (id, source, destination, version, source_root, destination_root, manifest_count)
        VALUES (1, ?, ?, ?, ?, ?, ?)''',
        [
          source.path,
          destination.path,
          _manifestVersion,
          sourcePath,
          destinationPath,
          manifest.length,
        ],
      );
      final insert = db.prepare('''
        INSERT INTO local_storage_cleanup_entry (relative, length, sha256) VALUES (?, ?, ?)
      ''');
      try {
        for (final file in manifest) {
          insert.execute([file.relative, file.length, file.sha256]);
        }
      } finally {
        insert.close();
      }
      db.execute(
        'DELETE FROM local_storage_copy WHERE source = ? AND destination = ?',
        roots,
      );
      db.execute('COMMIT');
      onCommitted?.call();
    } catch (_) {
      if (!db.autocommit) db.execute('ROLLBACK');
      rethrow;
    } finally {
      db.execute('PRAGMA synchronous = $synchronous');
    }
    LocalStorageCleanupStatus? cleanup;
    try {
      cleanup = await _recover();
    } catch (error, stack) {
      // 路径迁移事务已提交，日志读取失败也必须交还一个阻写状态。
      Log.error('Local storage recovery', error, stack);
      cleanup = interruptedStatus(source.path, destination.path);
    }
    return (
      cancelled: false,
      activePath: currentPath?.call() ?? _activePath ?? source.path,
      oldPath: source.path,
      cleanup: cleanup,
    );
  });

  static Future<List<_VerifiedFile>> _copyInBackground(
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

    late List<_VerifiedFile> manifest;
    Future<void> copy() async {
      try {
        manifest = await _runCopyIsolate(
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
      return manifest;
    } finally {
      cancellation?._notifyWorker = null;
      updates.close();
    }
  }

  static Future<List<_VerifiedFile>> _runCopyIsolate(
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

  static Future<List<_VerifiedFile>> _copyContents(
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
    final manifest = <_VerifiedFile>[];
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
      final expected = await _fingerprint(input);
      if (_existingFile(output.path)) {
        final actual = await _fingerprint(output);
        if (actual != expected) {
          final owned = previous?['document'] as String?;
          if (!safDestination ||
              owned == null ||
              previous?['relative'] != entry.relative ||
              actual.length >= expected.length ||
              actual != await _fingerprint(input, limit: actual.length)) {
            throw _contentConflict(output.path);
          }
          await _copySafFile(input.path, output.path, owned, actual.length);
          if (await _fingerprint(output) != expected) {
            throw _contentConflict(output.path);
          }
          _clearClaim(db, roots);
        }
      } else if (safDestination) {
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
        if (await _fingerprint(output) != expected) {
          throw _contentConflict(output.path);
        }
        _clearClaim(db, roots);
      } else {
        stage.createSync(exclusive: true);
        await copyFile(input, stage);
        if (await _fingerprint(stage) != expected) {
          throw _contentConflict(stage.path);
        }
        // 原生文件先校验临时文件，再独占占位并原子重命名。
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
      manifest.add((
        relative: entry.relative,
        length: expected.length,
        sha256: expected.digest.toString(),
      ));
    }
    if (totalFiles > 0) report(totalFiles);
    await checkpoint();
    return manifest;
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
      if (entry is Link || _reparsePoint(entry.path)) {
        throw _linkConflict(entry.path);
      }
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
    final buffer = Uint8List(
      size > 0 ? math.min(size, 1024 * 1024) : 1024 * 1024,
    );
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
    if (type == FileSystemEntityType.link ||
        type != FileSystemEntityType.notFound && _reparsePoint(path)) {
      throw _linkConflict(path);
    }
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
    return directory.resolveSymbolicLinks();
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
