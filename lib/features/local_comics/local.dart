import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'package:venera_plus/foundation/image_provider/cover_image_cache.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/sqlite_connection.dart';
import 'package:venera_plus/features/local_comics/download.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/features/search/library_search_query.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/network/images.dart';

import 'package:venera_plus/foundation/translations.dart';
import 'local_storage_guard.dart';
import 'local_storage_migration.dart';
import 'incomplete_chapter.dart';
import 'cloud_original_local.dart';
import 'local_comic_document.dart';
import 'local_comic_image.dart';
import 'local_comic_metadata.dart';
import 'local_comic_metadata_rules.dart';
import 'local_comic_volume_work.dart';
import 'package:venera_plus/foundation/missing_download_page.dart';
import 'import_export/document_import.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/features/history/history.dart';

export 'local_comic_image.dart';
export 'incomplete_chapter.dart';
export 'cloud_original_local.dart';

class _LocalComicStorageRoot {
  late String path;
}

bool _isRelativeComicDirectory(String directory) =>
    !directory.contains('/') && !directory.contains('\\');

class LocalComic with HistoryMixin implements Comic {
  @override
  final String id;

  @override
  final String title;

  @override
  final String subtitle;

  @override
  final List<String> tags;

  /// The name of the directory where the comic is stored
  final String directory;
  final _LocalComicStorageRoot? _storageRoot;

  /// 作品目录内保留的原始 ZIP、CBZ、EPUB 或 PDF 文件名。
  final String? originalFileName;

  /// 每个原件对应一卷。云端卷以来源 ID 关联相对路径。
  final bool isVolumeWork;
  final CloudOriginalLocalState? cloudOriginal;

  @override
  final String description;

  final int? bangumiSubjectId;
  final Map<String, int> chapterPageCounts;

  /// 章节键用于查找正文，分卷作品使用相对 POSIX 路径。
  final ComicChapters? chapters;

  bool get hasChapters => chapters != null;

  /// relative path to the cover image
  @override
  final String cover;

  final ComicType comicType;

  final List<String> downloadedChapters;

  final Map<String, IncompleteChapter> incompleteChapters;
  bool get isIncomplete =>
      incompleteChapters.isNotEmpty || cloudOriginal?.isIncomplete == true;
  int get missingImageCount => incompleteChapters.values.fold(
    0,
    (count, chapter) => count + chapter.missing.length,
  );

  final DateTime createdAt;

  const LocalComic({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.tags,
    required this.directory,
    required this.chapters,
    required this.cover,
    required this.comicType,
    required this.downloadedChapters,
    required this.createdAt,
    this.incompleteChapters = const {},
    this.originalFileName,
    this.isVolumeWork = false,
    this.cloudOriginal,
    this.description = '',
    this.bangumiSubjectId,
    this.chapterPageCounts = const {},
  }) : _storageRoot = null;

  LocalComic.fromRow(Row row)
    : id = row[0] as String,
      title = row[1] as String,
      subtitle = row[2] as String,
      tags = List.from(jsonDecode(row[3] as String)),
      directory = row[4] as String,
      _storageRoot = LocalManager()._storageRoot,
      chapters = ComicChapters.fromJsonOrNull(jsonDecode(row[5] as String)),
      cover = row[6] as String,
      comicType = ComicType(row[7] as int),
      downloadedChapters = List.from(jsonDecode(row[8] as String)),
      createdAt = DateTime.fromMillisecondsSinceEpoch(row[9] as int),
      originalFileName = row['original_file_name'] as String?,
      isVolumeWork = row['is_volume_work'] == 1,
      cloudOriginal = row['cloud_original'] == null
          ? null
          : CloudOriginalLocalState.fromJson(
              jsonDecode(row['cloud_original'] as String)
                  as Map<String, dynamic>,
            ),
      description = row['description'] as String? ?? '',
      bangumiSubjectId = row['bangumi_subject_id'] as int?,
      chapterPageCounts = Map<String, int>.from(
        jsonDecode(row['chapter_page_counts'] as String? ?? '{}') as Map,
      ),
      incompleteChapters = {
        for (final entry
            in (jsonDecode(row['incomplete_pages'] as String)
                    as Map<String, dynamic>)
                .entries)
          entry.key: IncompleteChapter.fromJson(
            Map<String, dynamic>.from(entry.value as Map),
          ),
      };

  File get coverFile => File(FilePath.join(baseDir, cover));

  String? get originalRelativePath => cloudOriginal == null || isVolumeWork
      ? originalFileName
      : cloudOriginal!.chapters.values.firstOrNull?.originalPath;

  File? get originalFile {
    final name = originalRelativePath;
    if (name == null) return null;
    if (cloudOriginal != null) {
      return localComicVolumeFile(Directory(baseDir), name);
    }
    validateFileNameComponent(name);
    return File(FilePath.join(baseDir, name));
  }

  File? volumeFile(String member) {
    if (!isVolumeWork || chapters?[member] == null) return null;
    if (cloudOriginal case final state?) {
      final relativePath = state.chapters[member]?.originalPath;
      return relativePath == null
          ? null
          : localComicVolumeFile(Directory(baseDir), relativePath);
    }
    return localComicVolumeFile(Directory(baseDir), member);
  }

  bool get _hasRelativeDirectory => _isRelativeComicDirectory(directory);

  String get baseDir => _hasRelativeDirectory
      ? FilePath.join(_storageRoot?.path ?? LocalManager().path, directory)
      : directory;

  @override
  String get sourceKey => cloudOriginal?.sourceKey ?? comicType.sourceKey;

  bool hasReadableChapter(String? chapterId) {
    if (cloudOriginal case final state?) {
      return state.chapters.containsKey(chapterId ?? '');
    }
    return chapterId == null
        ? chapters == null
        : downloadedChapters.contains(chapterId) ||
              incompleteChapters.containsKey(chapterId);
  }

  @override
  Map<String, dynamic> toJson() {
    return {
      "title": title,
      "cover": cover,
      "id": id,
      "subTitle": subtitle,
      "tags": tags,
      "description": description,
      "sourceKey": sourceKey,
      "chapters": chapters?.toJson(),
      if (originalFileName != null) "originalFileName": originalFileName,
      if (isVolumeWork) "isVolumeWork": true,
      if (bangumiSubjectId != null) "bangumiSubjectId": bangumiSubjectId,
      if (chapterPageCounts.isNotEmpty) "chapterPageCounts": chapterPageCounts,
    };
  }

  @override
  int? get maxPage => null;

  void read() {
    final history = HistoryManager().find(id, comicType);
    final hasReadingProgress = history?.hasReadingProgress ?? false;
    ReadingChapter? firstChapter;
    if (!hasReadingProgress && chapters != null) {
      final availableChapters = {
        ...downloadedChapters,
        ...incompleteChapters.keys,
        ...?cloudOriginal?.chapters.keys,
      };
      if (isVolumeWork || availableChapters.isNotEmpty) {
        bool isReadable(ReadingChapter chapter) {
          if (cloudOriginal != null) return hasReadableChapter(chapter.id);
          if (!isVolumeWork) return availableChapters.contains(chapter.id);
          try {
            return volumeFile(chapter.id)!.existsSync();
          } on FormatException {
            return false;
          } on FileSystemException {
            return false;
          }
        }

        firstChapter = readingCatalogFromComicChapters(
          chapters,
        )!.chapters.where(isReadable).firstOrNull;
      }
    }
    App.rootContext.to(
      () => Reader(
        type: comicType,
        sourceKey: cloudOriginal?.sourceKey,
        cid: id,
        name: title,
        chapters: chapters,
        initialChapter: firstChapter?.ep,
        initialPage: firstChapter == null ? null : 1,
        initialChapterGroup: firstChapter?.group,
        initialNavigationSource: ReadingNavigationSource.restore,
        history: history ?? History.fromModel(model: this, ep: 0, page: 0),
        author: subtitle,
        tags: tags,
      ),
      animationsDisabled: readerMotionPreference(id, sourceKey),
    );
  }

  @override
  HistoryType get historyType => comicType;

  @override
  String? get subTitle => subtitle;

  @override
  String? get language => null;

  @override
  String? get favoriteId => null;

  @override
  double? get stars => null;
}

typedef LocalComicCategory = ({int id, String name});
typedef LocalComicDeleteResult = ({
  int deleted,
  Map<LocalComic, String> failures,
  bool relatedDataFailed,
});
typedef LocalChapterDeleteResult = ({
  int deleted,
  Map<String, String> failures,
});

typedef _LocalCover = ({int version, LocalComicImageProvider? image});

class _DownloadHandoff {
  _DownloadHandoff(this.completedTask);

  final DownloadTask completedTask;
  String? stopReason;
}

class LocalManager with ChangeNotifier {
  static const allCategories = -1;
  static const uncategorized = 0;
  static const _searchPageSize = 20;

  static LocalManager? _instance;

  @visibleForTesting
  static bool debugSkipComicSourceInit = false;

  @visibleForTesting
  static void resetForTesting() {
    try {
      _instance?.dispose();
    } catch (_) {
      // ignore cleanup failures in partially initialized tests
    }
    _instance = null;
    debugSkipComicSourceInit = false;
  }

  LocalManager._();
  Future<void>? _storageMove;
  bool _storageOperation = false;
  final _deferredDownloads = Map<DownloadTask, bool>.identity();
  bool _queueIncomplete = false;
  bool get downloadWaitingForStorage =>
      _storageOperation || LocalComicStorageGuard.instance.publicationPending;

  String get downloadAddedMessage => downloadWaitingForStorage
      ? 'Download queued. Finish the storage switch to start it.'.tl
      : 'Download started'.tl;
  bool _storageNotWritable = false;
  bool get storageNotWritable => _storageNotWritable;
  bool get storageOperation => _storageOperation;
  LocalStorageCleanupStatus? _storageCleanup;

  LocalStorageCleanupStatus? get storageCleanup => _storageCleanup;

  factory LocalManager() {
    return _instance ??= LocalManager._();
  }

  late Database _db;

  final _coverIndex = <(String, int), _LocalCover>{};
  static int _nextCoverVersion = 0;
  final _coverChanges = ValueNotifier<int>(0);

  Listenable get coverChanges => _coverChanges;

  var _storageRoot = _LocalComicStorageRoot();

  /// 新漫画使用的存储目录。
  String get path => _storageRoot.path;
  set path(String value) => _storageRoot.path = value;

  Directory get directory => Directory(path);

  Future<T> _runStorageOperation<T>(
    Future<T> Function() action, {
    bool recovery = false,
  }) => LocalComicStorageGuard.instance.runExclusive(
    () async {
      _storageOperation = true;
      notifyListeners();
      return action();
    },
    recoveringStorage: recovery,
    onRelease: () {
      _storageOperation = false;
      if (!LocalComicStorageGuard.instance.publicationPending &&
          _deferredDownloads.isNotEmpty) {
        final requested = downloadingTasks
            .where(
              (task) =>
                  _deferredDownloads[task] == true && !task.isPausedByUser,
            )
            .firstOrNull;
        final next = requested ?? _nextDownloadTask;
        final resume = next != null && _deferredDownloads.containsKey(next);
        _deferredDownloads.clear();
        if (resume && activeDownloadTask == null && _downloadHandoff == null) {
          _resumeDownloadTask(next, requestedByUser: requested != null);
        }
      }
      notifyListeners();
    },
  );

  Future<void> _withPausedDownloads(
    Future<void> Function() action, {
    bool recovery = false,
  }) async {
    final tasks = downloadingTasks.toList();
    for (final task in tasks) {
      if (!task.isPaused) _deferredDownloads.putIfAbsent(task, () => false);
      task.pause();
    }
    // 先捕获已有的停写及取消，再安装屏障。之后发起的取消等待本次迁移，
    // 不能反过来把这些取消也计入本次等待。
    final stopped = [
      for (final task in tasks) task.pendingCleanup,
      ?downloadTransition,
    ];
    final move = Completer<void>();
    _storageMove = move.future;
    try {
      await Future.wait(stopped);
      try {
        await pendingDownloadTaskWrites;
      } catch (error, stack) {
        if (!recovery) rethrow;
        Log.error('Download checkpoint', error, stack);
      }
      await action();
    } finally {
      _storageMove = null;
      move.complete();
    }
  }

  Future<void> resolveStorageCleanup({
    required bool ignore,
    bool rollback = false,
  }) => _runStorageOperation(() async {
    final previous = _storageCleanup;
    if (previous == null) return;
    await _withPausedDownloads(() async {
      final migration = _storageMigration;
      if (_queueIncomplete) restoreDownloadingTasks();
      try {
        if (rollback) {
          _recordStorageCleanup(await migration.rollback());
        } else if (ignore) {
          await migration.ignoreCleanup();
          _recordStorageCleanup(null);
        } else {
          _recordStorageCleanup(await migration.recover());
        }
      } catch (_) {
        if (!previous.blocksWrites) {
          _recordStorageCleanup(
            migration.interruptedStatus(previous.source, previous.destination),
          );
        }
        rethrow;
      }
      if (_storageCleanup?.blocksWrites != true) await _checkPathValidation();
    }, recovery: true);
  }, recovery: true);

  void _recordStorageCleanup(LocalStorageCleanupStatus? status) {
    _storageCleanup = status;
    LocalComicStorageGuard.instance.publicationPending =
        status?.blocksWrites == true;
    if (status == null) return;
    Log.warning(
      'Local storage cleanup',
      '${status.source} → ${status.destination}\n'
          '${status.issues.entries.map((entry) => '${entry.key.name}: ${entry.value}').join(', ')}',
    );
  }

  void _checkNoMedia() {
    if (!App.isAndroid) return;
    try {
      final file = File(FilePath.join(path, '.nomedia'));
      if (!file.existsSync()) file.createSync();
    } on FileSystemException catch (error, stack) {
      if (!path.startsWith('android://')) rethrow;
      Log.error('IO', 'Failed to create .nomedia: $error', stack);
    }
  }

  // 失败时返回错误信息，取消迁移时通知调用方并保留原路径。
  Future<String?> setNewPath(
    String newPath, {
    Future<bool> Function()? confirmRebind,
    LocalStorageMigrationCancellation? migrationCancellation,
    void Function(LocalStorageMigrationProgress)? onMigrationProgress,
    VoidCallback? onMigrationCancelled,
  }) async {
    try {
      return await _runStorageOperation(
        () => _setNewPath(
          newPath,
          confirmRebind: confirmRebind,
          migrationCancellation: migrationCancellation,
          onMigrationProgress: onMigrationProgress,
          onMigrationCancelled: onMigrationCancelled,
        ),
      );
    } on LocalComicStorageBusy catch (error) {
      return error.message.tl;
    }
  }

  Future<String?> _setNewPath(
    String newPath, {
    VoidCallback? onMigrationCancelled,
    Future<bool> Function()? confirmRebind,
    LocalStorageMigrationCancellation? migrationCancellation,
    void Function(LocalStorageMigrationProgress)? onMigrationProgress,
  }) async {
    try {
      if (_storageCleanup != null) {
        return 'Finish the previous library cleanup before moving again.'.tl;
      }
      final source = path;
      final newDir = Directory(newPath);
      if (!await newDir.exists()) {
        return "Directory does not exist";
      }
      final safSource = source.startsWith('android://');
      final safChange = safSource || newPath.startsWith('android://');
      if (_queueIncomplete) restoreDownloadingTasks();
      if (_queueIncomplete) {
        return 'Restore the missing download sources and retry. The original queue was kept.'
            .tl;
      }
      final rebind = !await LocalStorageMigration.canReadRoot(source);
      const unavailable =
          'Local comic files are unavailable. Check the storage location or restore the files.';
      if (safChange) {
        final sourceKey = _storagePathKey(source);
        final targetKey = _storagePathKey(newPath);
        if (safSource && sourceKey == targetKey) {
          if (rebind ||
              (source != newPath &&
                  !await LocalStorageMigration.canReadRoot(newPath))) {
            return unavailable.tl;
          }
          notifyListeners();
          return null;
        }
        if (_deletionPathsOverlap(sourceKey, targetKey)) {
          throw LocalStorageMigrationConflict(
            'Source and destination directories must not overlap',
            newPath,
          );
        }
      }
      if (rebind) {
        if (confirmRebind == null) return unavailable.tl;
        if (!await confirmRebind()) return null;
      }
      await _withPausedDownloads(() async {
        // 回退时只允许将本次搬过去的下载路径还原，目标不能已有独立引用。
        _checkStorageDestinationReferences(newPath);
        if (rebind) {
          try {
            await _storageMigration.rebind(source, newDir);
            // 已经加载的旧书继续通过原授权路径读取。
            _storageRoot = _LocalComicStorageRoot()..path = newPath;
          } finally {
            // 即使路径文件发布失败，旧书的绝对目录也可能已经提交。
            _reloadCoverIndex();
          }
        } else {
          final migration = _storageMigration;
          final result = await migration.move(
            directory,
            newDir,
            cancellation: migrationCancellation,
            onProgress: onMigrationProgress,
          );
          if (result.cancelled) {
            onMigrationCancelled?.call();
            return;
          }
          _recordStorageCleanup(result.cleanup);
        }
        if (_storageCleanup?.blocksWrites != true) {
          await _checkPathValidation();
        }
      });
    } catch (e, s) {
      Log.error("IO", e, s);
      // 数据库若已经提交，任何后续异常都不能令旧根恢复可写。
      if (_storageCleanup == null &&
          (LocalComicStorageGuard.instance.publicationPending ||
              _storageMigration.hasPendingCleanup)) {
        _recordStorageCleanup(
          _storageMigration.interruptedStatus(path, newPath),
        );
      }
      if (e is LocalStorageMigrationConflict) {
        return '${e.message.tl}\n${e.path}';
      }
      return e.toString();
    }
    if (_storageCleanup == null && !_storageNotWritable) _checkNoMedia();
    notifyListeners();
    return null;
  }

  static String _storagePathKey(String path) {
    final key = _deletionPathKey(path);
    const prefix = 'android://';
    if (!key.startsWith(prefix) || key == prefix) return key;
    final location = key.substring(prefix.length);
    // 将旧格式的卷根与卷内目录放在同一个层级中比较。
    final normalized = location.startsWith('tree:')
        ? location
        : location.replaceFirst(':', '/');
    return '$prefix${p.posix.normalize(normalized)}';
  }

  void _checkStorageDestinationReferences(String destination) {
    final target = _storagePathKey(destination);
    final safTarget = destination.startsWith('android://');
    final references = {
      for (final row in _db.select('SELECT directory FROM comics'))
        if (row['directory'] case final String directory
            when directory.contains('/') || directory.contains('\\'))
          directory,
      for (final task in downloadsWithUnfinishedOutput)
        if (task.path case final String output when output.isNotEmpty) output,
      ..._cancelledDownloadOutputs,
    };
    if ((!safTarget &&
            _containsDeletionPath(target, _storagePathKey(App.dataPath))) ||
        references.any(
          (reference) =>
              reference.startsWith('android://') == safTarget &&
              _deletionPathsOverlap(target, _storagePathKey(reference)),
        )) {
      throw LocalStorageMigrationConflict(
        'The destination overlaps an existing comic or download location.',
        destination,
      );
    }
  }

  LocalStorageMigration get _storageMigration => LocalStorageMigration(
    db: _db,
    pathFile: File(FilePath.join(App.dataPath, 'local_path')),
    persistRelated: saveCurrentDownloadingTasks,
    currentPath: () => path,
    queueReady: () => !_queueIncomplete,
    onCommitted: () =>
        LocalComicStorageGuard.instance.publicationPending = true,
    downloadReferences: () => [
      for (final task in downloadsWithUnfinishedOutput) ?task.path,
      ..._cancelledDownloadOutputs,
    ],
    publish: (source, destination) {
      path = destination;
      _reloadCoverIndex();
      for (final task in downloadsWithUnfinishedOutput) {
        if (task.path != null &&
            !LocalStorageMigration.ownsReference(source, task.path!) &&
            !LocalStorageMigration.hasExactPrefix(source, task.path!)) {
          continue;
        }
        if (task.path != null && p.equals(source, task.path!)) {
          task.path = destination;
        } else {
          task.relocateOutput(source, destination);
        }
      }
      final cancelledOutputs = _cancelledDownloadOutputs.toList();
      for (final output in cancelledOutputs) {
        if (LocalStorageMigration.ownsReference(source, output) ||
            LocalStorageMigration.hasExactPrefix(source, output)) {
          _cancelledDownloadOutputs.remove(output);
          _cancelledDownloadOutputs.add(
            p.equals(source, output)
                ? destination
                : p.join(destination, p.relative(output, from: source)),
          );
        }
      }
      // 自定义任务可能拒绝重定位。内存队列未切齐时禁止保存检查点及清理。
      for (final task in downloadsWithUnfinishedOutput) {
        final output = task.path;
        if (output != null &&
            LocalStorageMigration.hasExactPrefix(source, output)) {
          throw FileSystemException(
            'Download still references the previous folder',
            output,
          );
        }
      }
    },
  );

  Future<String> findDefaultPath() async {
    if (App.isAndroid) {
      var external = await getExternalStorageDirectories();
      if (external != null && external.isNotEmpty) {
        return FilePath.join(external.first.path, 'local');
      } else {
        return FilePath.join(App.dataPath, 'local');
      }
    } else if (App.isIOS) {
      var oldPath = FilePath.join(App.dataPath, 'local');
      if (Directory(oldPath).existsSync() &&
          Directory(oldPath).listSync().isNotEmpty) {
        return oldPath;
      } else {
        var directory = await getApplicationDocumentsDirectory();
        return FilePath.join(directory.path, 'local');
      }
    } else {
      return FilePath.join(App.dataPath, 'local');
    }
  }

  Future<void> _checkPathValidation() async {
    _storageNotWritable = false;
    try {
      // 迁移后的库中可能已有用户的同名文件，验证写权限时只删除本次探针。
      final testFile = directory.joinFile(
        'venera-test-${const Uuid().v4()}.tmp',
      );
      testFile.createSync(exclusive: true);
      testFile.deleteSync();
    } catch (error, stack) {
      _storageNotWritable = true;
      Log.error('IO', 'Keeping configured storage path: $error', stack);
    }
  }

  Future<void> init() async {
    _db = openSqliteDatabase('${App.dataPath}/local.db');
    _db.execute('''
      PRAGMA foreign_keys = ON;
      CREATE TABLE IF NOT EXISTS local_comic_categories (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL COLLATE NOCASE UNIQUE
      );
      CREATE TABLE IF NOT EXISTS comics (
        id TEXT NOT NULL,
        title TEXT NOT NULL,
        subtitle TEXT NOT NULL,
        tags TEXT NOT NULL,
        directory TEXT NOT NULL,
        chapters TEXT NOT NULL,
        cover TEXT NOT NULL,
        comic_type INTEGER NOT NULL,
        downloadedChapters TEXT NOT NULL,
        created_at INTEGER,
        PRIMARY KEY (id, comic_type)
      );
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS natural_sort_migration (
        id TEXT NOT NULL,
        comic_type INTEGER NOT NULL,
        history_time INTEGER,
        old_page INTEGER,
        new_page INTEGER,
        PRIMARY KEY (id, comic_type)
      );
    ''');
    final columns = _db
        .select('PRAGMA table_info(comics)')
        .map((row) => row['name'])
        .toSet();
    if (!columns.contains('incomplete_pages')) {
      _db.execute(
        "ALTER TABLE comics ADD COLUMN incomplete_pages TEXT NOT NULL DEFAULT '{}'",
      );
    }
    if (!columns.contains('category_id')) {
      _db.execute('''
        ALTER TABLE comics ADD COLUMN category_id INTEGER
          REFERENCES local_comic_categories(id) ON DELETE SET NULL;
      ''');
    }
    if (!columns.contains('original_search_metadata')) {
      _db.execute(
        'ALTER TABLE comics ADD COLUMN original_search_metadata TEXT',
      );
    }
    const detailColumns = {
      'original_file_name': 'TEXT',
      'is_volume_work': 'INTEGER NOT NULL DEFAULT 0',
      'description': "TEXT NOT NULL DEFAULT ''",
      'bangumi_subject_id': 'INTEGER',
      'chapter_page_counts': "TEXT NOT NULL DEFAULT '{}'",
      'cloud_original': 'TEXT',
    };
    for (final column in detailColumns.entries) {
      if (!columns.contains(column.key)) {
        _db.execute(
          'ALTER TABLE comics ADD COLUMN ${column.key} ${column.value}',
        );
      }
    }
    final migration = _storageMigration;
    final hasPendingCleanup = migration.hasPendingCleanup;
    LocalComicStorageGuard.instance.publicationPending = hasPendingCleanup;
    final configured = File(FilePath.join(App.dataPath, 'local_path'));
    final hasConfiguredPath = configured.existsSync();
    if (hasConfiguredPath) {
      try {
        path = configured.readAsStringSync();
      } on FileSystemException {
        if (!hasPendingCleanup) rethrow;
        path = await findDefaultPath();
      }
    } else {
      path = await findDefaultPath();
    }
    try {
      if (!hasConfiguredPath &&
          !hasPendingCleanup &&
          !path.startsWith('android://') &&
          !directory.existsSync()) {
        await directory.create();
      }
    } catch (e, s) {
      Log.error("IO", "Failed to create local folder: $e", s);
    }
    if (!debugSkipComicSourceInit) {
      await ComicSourceManager().ensureInit();
    }
    restoreDownloadingTasks();
    _recordStorageCleanup(await migration.recover());
    if (_storageCleanup?.blocksWrites != true) await _checkPathValidation();
    _reloadCoverIndex();
    if (_storageCleanup == null && !_storageNotWritable) _checkNoMedia();
    ImageDownloader.configureLocalDocumentImageReader(readLocalComicPage);
  }

  String findValidId(ComicType type) => _withImportIdTables(
    type,
    (tables) => (_highestNumericId(type, tables) + BigInt.one).toString(),
  );

  /// 批次内沿用已分配的最大 ID，插入前仍检查本地库、收藏和保留的历史。
  String addBatchImportedComic(
    LocalComic comic,
    Map<ComicType, BigInt> allocatedIds,
  ) {
    final type = comic.comicType;
    final next = _withImportIdTables(type, (tables) {
      // 锁住本地库的写入，防止另一连接在冲突检查后占用 ID。
      _db.execute('BEGIN IMMEDIATE');
      try {
        var last = allocatedIds[type];
        if (last == null ||
            _isImportIdTaken((last + BigInt.one).toString(), type, tables)) {
          last = _highestNumericId(type, tables);
        }
        final next = last + BigInt.one;
        final id = next.toString();
        _writeComic(comic, id);
        _db.execute('COMMIT');
        return next;
      } catch (_) {
        if (!_db.autocommit) _db.execute('ROLLBACK');
        rethrow;
      }
    });
    _refreshCoverIndexEntry(next.toString(), type);
    allocatedIds[type] = next;
    notifyListeners();
    return next.toString();
  }

  bool _isImportIdTaken(
    String id,
    ComicType type,
    List<({Database db, String table})> tables,
  ) {
    final key = [id, type.value];
    return _db
            .select(
              'SELECT 1 FROM comics WHERE id = ? AND comic_type = ? LIMIT 1',
              key,
            )
            .isNotEmpty ||
        tables.any(
          (entry) => entry.db
              .select(
                'SELECT 1 FROM ${entry.table} WHERE id = ? AND type = ? LIMIT 1',
                key,
              )
              .isNotEmpty,
        );
  }

  BigInt _highestNumericId(
    ComicType type,
    List<({Database db, String table})> tables,
  ) {
    var highest = BigInt.zero;
    void includeIds(ResultSet rows) {
      for (final row in rows) {
        final value = BigInt.tryParse(row['id'] as String, radix: 10);
        if (value != null && value > highest) highest = value;
      }
    }

    includeIds(
      _db.select('SELECT id FROM comics WHERE comic_type = ?', [type.value]),
    );
    for (final entry in tables) {
      includeIds(
        entry.db.select('SELECT id FROM ${entry.table} WHERE type = ?', [
          type.value,
        ]),
      );
    }
    return highest;
  }

  T _withImportIdTables<T>(
    ComicType type,
    T Function(List<({Database db, String table})> tables) action,
  ) {
    final databasePath =
        _db
                .select('PRAGMA database_list;')
                .singleWhere((row) => row['name'] == 'main')['file']
            as String;
    final directory = File(databasePath).parent.path;
    final databases = <Database>[];
    final tables = <({Database db, String table})>[];
    // 收藏和历史可能先于本地索引恢复，直接读取同目录下的持久化记录。
    try {
      for (final name in [
        'local_favorite.db',
        if (type == ComicType.local) 'history.db',
      ]) {
        final path = FilePath.join(directory, name);
        final kind = FileSystemEntity.typeSync(path);
        if (kind == FileSystemEntityType.notFound) continue;
        if (kind != FileSystemEntityType.file) {
          throw FileSystemException('Database is unavailable', path);
        }
        final db = sqlite3.open(path, mode: OpenMode.readOnly);
        databases.add(db);
        db.execute('BEGIN');
        if (name == 'history.db') {
          tables.add((db: db, table: 'history'));
          continue;
        }
        final rows = db.select(
          "SELECT name FROM sqlite_master WHERE type = 'table';",
        );
        for (final row in rows) {
          final table = row['name'] as String;
          if (!isInternalFavoriteTable(table)) {
            tables.add((db: db, table: quoteSqlIdentifier(table)));
          }
        }
      }
      return action(tables);
    } finally {
      for (final db in databases) {
        db.close();
      }
    }
  }

  Future<void> add(LocalComic comic, [String? id]) async {
    _writeComic(comic, id);
    notifyListeners();
  }

  Future<void> replaceCloudOriginalChapters(
    LocalComic comic,
    String originalPath,
  ) async {
    _writeComic(comic, null, replacingOriginalPath: originalPath);
    notifyListeners();
  }

  void _writeComic(
    LocalComic comic,
    String? id, {
    String? replacingOriginalPath,
    String? downloadOutput,
  }) {
    LocalComicStorageGuard.instance.requirePublished();
    if (_storageMove != null) {
      throw const LocalComicStorageBusy(
        'Local comic storage is busy. Try again later.',
      );
    }
    var directory = comic.directory;
    if (comic._hasRelativeDirectory) {
      if (downloadOutput != null &&
          downloadOutput.startsWith('android://') &&
          downloadOutput != FilePath.join(path, directory)) {
        directory = downloadOutput;
      } else if (comic._storageRoot != null &&
          !identical(comic._storageRoot, _storageRoot)) {
        directory = comic.baseDir;
      }
    }
    final old = find(id ?? comic.id, comic.comicType);
    final cloud = comic.cloudOriginal;
    final previousCloud = old?.cloudOriginal;
    if (old != null &&
        ((cloud == null) != (previousCloud == null) ||
            cloud != null &&
                (old.directory != directory ||
                    old.isVolumeWork != comic.isVolumeWork ||
                    old.originalFileName != comic.originalFileName))) {
      throw StateError('Local comic storage format has changed');
    }
    final removedChapters = {
      if (replacingOriginalPath != null &&
          cloud != null &&
          previousCloud != null)
        for (final chapter in previousCloud.chapters.entries)
          if (chapter.value.originalPath == replacingOriginalPath &&
              !cloud.chapters.containsKey(chapter.key))
            chapter.key,
    };
    final mergedCloud = cloud == null
        ? null
        : CloudOriginalLocalState({
            for (final chapter
                in previousCloud?.chapters.entries ??
                    const <MapEntry<String, CloudOriginalLocalChapter>>[])
              if (!removedChapters.contains(chapter.key))
                chapter.key: chapter.value,
            ...cloud.chapters,
          }, sourceKey: cloud.sourceKey ?? previousCloud?.sourceKey);
    final catalog = mergedCloud == null
        ? comic.chapters
        : _mergeCloudCatalog(old?.chapters, comic.chapters, mergedCloud);
    if (old == null) {
      // Newly imported books already use natural ordering.
      _db.execute(
        'INSERT OR REPLACE INTO natural_sort_migration (id, comic_type) VALUES (?, ?)',
        [id ?? comic.id, comic.comicType.value],
      );
    }
    final downloaded = mergedCloud == null
        ? {...?old?.downloadedChapters, ...comic.downloadedChapters}.toList()
        : [
            for (final chapter in mergedCloud.chapters.entries)
              if (chapter.value.complete) chapter.key,
          ];
    final incomplete = {...?old?.incompleteChapters}
      ..removeWhere(
        (chapter, _) =>
            removedChapters.contains(chapter) ||
            comic.chapters == null ||
            comic.downloadedChapters.contains(chapter),
      )
      ..addAll(comic.incompleteChapters);
    downloaded.removeWhere(incomplete.containsKey);
    _db.execute(
      '''
      INSERT INTO comics (
        id, title, subtitle, tags, directory, chapters, cover, comic_type,
        downloadedChapters, created_at, incomplete_pages, original_file_name,
        description, bangumi_subject_id, chapter_page_counts, is_volume_work,
        cloud_original
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id, comic_type) DO UPDATE SET
        title = excluded.title, subtitle = excluded.subtitle, tags = excluded.tags,
        directory = excluded.directory, chapters = excluded.chapters,
        cover = excluded.cover, downloadedChapters = excluded.downloadedChapters,
        created_at = excluded.created_at, incomplete_pages = excluded.incomplete_pages,
        original_file_name = excluded.original_file_name,
        description = excluded.description, bangumi_subject_id = excluded.bangumi_subject_id,
        chapter_page_counts = excluded.chapter_page_counts,
        is_volume_work = excluded.is_volume_work,
        cloud_original = excluded.cloud_original;
      ''',
      [
        id ?? comic.id,
        comic.title,
        comic.subtitle,
        jsonEncode(comic.tags),
        directory,
        jsonEncode(catalog),
        cloud != null && comic.cover.isEmpty ? old?.cover ?? '' : comic.cover,
        comic.comicType.value,
        jsonEncode(downloaded),
        (cloud == null ? comic.createdAt : old?.createdAt ?? comic.createdAt)
            .millisecondsSinceEpoch,
        jsonEncode({
          for (final entry in incomplete.entries)
            entry.key: entry.value.toJson(),
        }),
        comic.originalFileName,
        comic.description,
        comic.bangumiSubjectId,
        jsonEncode(
          ({
            if (mergedCloud != null) ...?old?.chapterPageCounts,
            ...comic.chapterPageCounts,
            if (mergedCloud != null)
              for (final chapter in mergedCloud.chapters.entries)
                chapter.key: chapter.value.pageCount,
          })..removeWhere((chapter, _) => removedChapters.contains(chapter)),
        ),
        comic.isVolumeWork ? 1 : 0,
        mergedCloud == null ? null : jsonEncode(mergedCloud),
      ],
    );
    if (_db.autocommit) {
      _refreshCoverIndexEntry(id ?? comic.id, comic.comicType);
    }
  }

  ComicChapters? _mergeCloudCatalog(
    ComicChapters? old,
    ComicChapters? incoming,
    CloudOriginalLocalState state,
  ) {
    if (old == null || incoming == null) return incoming ?? old;
    final missing = state.chapters.keys
        .where((id) => old[id] != null && incoming[id] == null)
        .toSet();
    if (missing.isEmpty) return incoming;
    if (incoming.ids.every((id) => old[id] != null)) return old;
    if (!old.isGrouped && !incoming.isGrouped) {
      return ComicChapters({...old.allChapters, ...incoming.allChapters});
    }
    final groups = <String, Map<String, String>>{};
    for (final group in incoming.isGrouped ? incoming.groups : const ['']) {
      groups[group] = Map.of(
        incoming.isGrouped ? incoming.getGroup(group) : incoming.allChapters,
      );
    }
    for (final group in old.isGrouped ? old.groups : const ['']) {
      final chapters = old.isGrouped ? old.getGroup(group) : old.allChapters;
      for (final chapter in chapters.entries) {
        if (missing.contains(chapter.key)) {
          (groups[group] ??= {})[chapter.key] = chapter.value;
        }
      }
    }
    return ComicChapters.grouped(groups);
  }

  void remove(String id, ComicType comicType, {bool notify = true}) {
    _deleteComicRows(id, comicType);
    _removeIndexedCovers([(id, comicType.value)]);
    if (notify) {
      notifyListeners();
    }
  }

  void _deleteComicRows(String id, ComicType comicType) {
    _db.execute(
      'DELETE FROM natural_sort_migration WHERE id = ? AND comic_type = ?',
      [id, comicType.value],
    );
    _db.execute('DELETE FROM comics WHERE id = ? AND comic_type = ?;', [
      id,
      comicType.value,
    ]);
  }

  void removeComic(LocalComic comic) {
    remove(comic.id, comic.comicType);
  }

  List<LocalComic> getComics(LocalSortType sortType) =>
      search('', sortType: sortType);

  List<LocalComicCategory> get comicCategories => _db
      .select('SELECT id, name FROM local_comic_categories ORDER BY id')
      .map((row) => (id: row['id'] as int, name: row['name'] as String))
      .toList();

  int? createComicCategory(String name) {
    name = name.trim();
    if (name.isEmpty) return null;
    _db.execute(
      '''
      INSERT INTO local_comic_categories (name) VALUES (?)
      ON CONFLICT(name) DO NOTHING;
    ''',
      [name],
    );
    if (_db.updatedRows == 0) return null;
    final id = _db.lastInsertRowId;
    notifyListeners();
    return id;
  }

  bool renameComicCategory(int id, String name) {
    name = name.trim();
    if (name.isEmpty) return false;
    _db.execute(
      'UPDATE OR IGNORE local_comic_categories SET name = ? WHERE id = ?',
      [name, id],
    );
    if (_db.updatedRows == 0) return false;
    notifyListeners();
    return true;
  }

  void deleteComicCategory(int id) {
    _db.execute('DELETE FROM local_comic_categories WHERE id = ?', [id]);
    notifyListeners();
  }

  void moveComicsToCategory(List<LocalComic> comics, int categoryId) {
    final storedId = categoryId == uncategorized ? null : categoryId;
    _db.execute('BEGIN');
    try {
      for (final comic in comics) {
        _db.execute(
          'UPDATE comics SET category_id = ? WHERE id = ? AND comic_type = ?',
          [storedId, comic.id, comic.comicType.value],
        );
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    notifyListeners();
  }

  void updateImportedMetadata(
    String id, {
    required List<String> tags,
    required String author,
  }) {
    final identity = [id, ComicType.local.value];
    final row = _db.select('''
      SELECT subtitle, tags, original_search_metadata FROM comics
      WHERE id = ? AND comic_type = ?;
    ''', identity).firstOrNull;
    if (row == null) return;

    final original = _mergeImportedSearchMetadata(row, tags);
    _db.execute(
      '''
      UPDATE comics SET subtitle = ?, tags = ?, original_search_metadata = ?
      WHERE id = ? AND comic_type = ?;
      ''',
      [
        original.subtitle.trim().isEmpty ? author : original.subtitle,
        original.tags,
        original.snapshot,
        ...identity,
      ],
    );
    _refreshCoverIndexEntry(id, ComicType.local);
    notifyListeners();
  }

  /// 更新独立本地漫画的详情，避免覆盖归类或迁移后的目录。
  Future<void> updateImportedDetails(LocalComic comic) async {
    if (comic.comicType != ComicType.local) return;
    final identity = [
      comic.id,
      comic.comicType.value,
      comic.createdAt.millisecondsSinceEpoch,
      comic.originalFileName,
      comic.isVolumeWork ? 1 : 0,
    ];
    const where =
        'id = ? AND comic_type = ? AND created_at = ? AND original_file_name IS ? AND is_volume_work = ?';
    final row = _db
        .select('SELECT * FROM comics WHERE $where', identity)
        .firstOrNull;
    if (row == null) return;
    final original = _mergeImportedSearchMetadata(row, comic.tags);
    final pageCounts = comic.isVolumeWork
        ? (LocalComic.fromRow(row).chapterPageCounts
            ..removeWhere((id, _) => comic.chapters?[id] == null))
        : comic.chapterPageCounts;
    final changes = <String, Object?>{
      'title': comic.title,
      'subtitle': comic.subtitle,
      'tags': original.tags,
      'description': comic.description,
      'bangumi_subject_id': comic.bangumiSubjectId,
      'chapters': jsonEncode(comic.chapters),
      'chapter_page_counts': jsonEncode(pageCounts),
      'downloadedChapters': jsonEncode(comic.downloadedChapters),
      'cover': comic.cover,
    };
    if (changes.entries.every((entry) => row[entry.key] == entry.value)) return;
    _db.execute(
      'UPDATE comics SET ${changes.keys.map((key) => '$key = ?').join(', ')}, '
      'original_search_metadata = ? WHERE $where',
      [...changes.values, original.snapshot, ...identity],
    );
    _refreshCoverIndexEntry(comic.id, comic.comicType);
    notifyListeners();
  }

  /// 重选条目时保留首次补充资料前的标签，替换上次刮削补入的标签。
  ({String subtitle, String tags, String snapshot})
  _mergeImportedSearchMetadata(Row row, List<String> tags) {
    final raw = row['original_search_metadata'] as String?;
    final original = raw == null
        ? {
            'subtitle': row['subtitle'] as String,
            'tags': jsonDecode(row['tags'] as String),
          }
        : jsonDecode(raw) as Map<String, dynamic>;
    final originalTags = (original['tags'] as List).cast<String>();
    final seen = {for (final tag in originalTags) tag.trim().toLowerCase()};
    final mergedTags = [
      ...originalTags,
      for (final tag in tags)
        if (seen.add(tag.trim().toLowerCase())) tag,
    ];
    return (
      subtitle: original['subtitle'] as String,
      tags: jsonEncode(mergedTags),
      snapshot: raw ?? jsonEncode(original),
    );
  }

  Row? _findComicRow(String id, ComicType type) => _db.select(
    'SELECT * FROM comics WHERE id = ? AND comic_type = ?',
    [id, type.value],
  ).firstOrNull;

  LocalComic? find(String id, ComicType comicType) {
    final row = _findComicRow(id, comicType);
    return row == null ? null : LocalComic.fromRow(row);
  }

  static (String, int) _coverIndexKey(Row row) =>
      (row['id'] as String, row['comic_type'] as int);

  void _reloadCoverIndex() {
    final previousKeys = {
      for (final entry in _coverIndex.entries)
        if (entry.value.image != null) entry.key,
    };
    for (final rows in [
      _db.select(
        'SELECT id, comic_type, directory, cover, created_at FROM comics WHERE cloud_original IS NULL',
      ),
      _db.select('SELECT * FROM comics WHERE cloud_original IS NOT NULL'),
    ]) {
      for (final row in rows) {
        final key = _coverIndexKey(row);
        _replaceIndexedCover(key, row);
        previousKeys.remove(key);
      }
    }
    _removeIndexedCovers(previousKeys);
  }

  void _refreshCoverIndexEntry(String id, ComicType type) {
    _replaceIndexedCover((id, type.value), _findComicRow(id, type));
    _coverChanges.value++;
  }

  void _removeIndexedCovers(Iterable<(String, int)> keys) {
    for (final key in keys) {
      _replaceIndexedCover(key, null);
    }
    _coverChanges.value++;
  }

  void _replaceIndexedCover((String, int) key, Row? row) {
    final previous = _coverIndex[key]?.image;
    final version = ++_nextCoverVersion;
    LocalComicImageProvider? image;
    if (row != null) {
      try {
        if (row['cloud_original'] != null) {
          image = LocalComicImageProvider(
            LocalComic.fromRow(row),
            version: version,
          );
        } else {
          final directory = row['directory'] as String;
          image = LocalComicImageProvider.indexedFile(
            id: key.$1,
            type: ComicType(key.$2),
            version: version,
            directory: _isRelativeComicDirectory(directory)
                ? FilePath.join(path, directory)
                : directory,
            cover: row['cover'] as String,
            createdAtMs: key.$2 == ComicType.local.value
                ? row['created_at'] as int?
                : null,
          );
        }
      } catch (error, stack) {
        Log.warning(
          'Local cover index',
          '${key.$1} (${key.$2}): $error\n$stack',
        );
      }
    }
    _coverIndex[key] = (version: version, image: image);
    if (previous != null) {
      unawaited(evictComicCover(previous));
      unawaited(CachedImageProvider.evictFallbackKey(previous.key));
    }
  }

  LocalComicImageProvider? findIndexedCover(String id, ComicType type) =>
      _coverIndex[(id, type.value)]?.image;

  int indexedCoverVersion(String id, ComicType type) =>
      _coverIndex[(id, type.value)]?.version ?? 0;

  @override
  void dispose() {
    if (identical(_instance, this)) {
      LocalComicStorageGuard.instance.publicationPending = false;
    }
    for (final cover in _coverIndex.values) {
      if (cover.image case final image?) {
        unawaited(evictComicCover(image));
        unawaited(CachedImageProvider.evictFallbackKey(image.key));
      }
    }
    _coverIndex.clear();
    _coverChanges.dispose();
    super.dispose();
    _db.close();
  }

  List<LocalComic> getRecent() {
    final res = _db.select('''
      SELECT * FROM comics
      ORDER BY created_at DESC
      LIMIT 20;
    ''');
    return res.map((row) => LocalComic.fromRow(row)).toList();
  }

  int get count {
    final res = _db.select('''
      SELECT COUNT(*) FROM comics;
    ''');
    return res.first[0] as int;
  }

  LocalComic? findByName(String name) {
    final res = _db.select(
      '''
      SELECT * FROM comics
      WHERE title = ? OR directory = ?;
    ''',
      [name, name],
    );
    if (res.isEmpty) {
      return null;
    }
    return LocalComic.fromRow(res.first);
  }

  List<LocalComic> search(
    String keyword, {
    LocalSortType sortType = LocalSortType.timeDesc,
    int categoryId = allCategories,
    Iterable<String> tags = const [],
  }) {
    final category = _categoryFilter(categoryId);
    final filter = _searchFilter(keyword, tags);
    final res = _db.select(
      '''
      SELECT * FROM comics
      WHERE 1${category.sql}${filter.sql}
      ORDER BY
        ${sortType == LocalSortType.name ? 'title' : 'created_at'}
        ${sortType == LocalSortType.timeAsc ? 'ASC' : 'DESC'};
    ''',
      [...category.parameters, ...filter.parameters],
    );
    return res.map((row) => LocalComic.fromRow(row)).toList();
  }

  Future<Res<List<LocalComic>>> searchPage(
    int page, {
    String keyword = '',
    Iterable<String> tags = const [],
  }) async {
    if (page < 1) return const Res([], subData: 1);

    final filter = _searchFilter(keyword, tags);
    final countRow = _db
        .select(
          'SELECT COUNT(*) FROM comics WHERE 1${filter.sql}',
          filter.parameters,
        )
        .single;
    final count = countRow[0] as int;
    final maxPage = count == 0
        ? 1
        : (count + _searchPageSize - 1) ~/ _searchPageSize;
    if (page > maxPage) return Res([], subData: maxPage);

    final rows = _db.select(
      '''
      SELECT * FROM comics
      WHERE 1${filter.sql}
      ORDER BY created_at DESC, id, comic_type
      LIMIT ? OFFSET ?;
      ''',
      [...filter.parameters, _searchPageSize, (page - 1) * _searchPageSize],
    );
    return Res(rows.map(LocalComic.fromRow).toList(), subData: maxPage);
  }

  ({String sql, List<Object?> parameters}) _searchFilter(
    String keyword,
    Iterable<String> tags,
  ) => librarySearchFilter(
    titleColumn: 'title',
    authorColumn: 'subtitle',
    tagsColumn: 'tags',
    keyword: keyword,
    tags: tags,
  );

  List<String> availableTags(int categoryId) {
    final category = _categoryFilter(categoryId);
    return _db
        .select('''
      SELECT DISTINCT ${libraryTagSql('t.value')} COLLATE NOCASE AS tag_name
      FROM comics, json_each(comics.tags) t
      WHERE tag_name IS NOT NULL AND tag_name <> ''${category.sql}
      ORDER BY tag_name;
    ''', category.parameters)
        .map((row) => row['tag_name'] as String)
        .toList();
  }

  ({String sql, List<Object?> parameters}) _categoryFilter(int categoryId) =>
      switch (categoryId) {
        allCategories => (sql: '', parameters: const []),
        uncategorized => (
          sql: ' AND category_id IS NULL',
          parameters: const [],
        ),
        _ => (sql: ' AND category_id = ?', parameters: [categoryId]),
      };

  Future<List<String>> getImages(String id, ComicType type, Object ep) async {
    if (ep is! String && ep is! int) {
      throw "Invalid ep";
    }
    final comic = find(id, type) ?? (throw "Comic Not Found");
    final chapterId = comic.chapters == null
        ? ''
        : ep is int
        ? comic.chapters!.ids.elementAt(ep - 1)
        : ep as String;
    if (comic.cloudOriginal != null) {
      return LocalComicDocument.cloudImageKeys(comic, chapterId);
    }
    if (comic.isVolumeWork) {
      return _getVolumeImages(comic, chapterId);
    }
    final original = comic.originalFile;
    if (original != null) {
      final document = await LocalComicDocument.inspect(original);
      final chapter = comic.chapters == null
          ? document.chapterTitles.keys.single
          : chapterId;
      return document.imageKeys(comic, chapter);
    }

    var directory = Directory(comic.baseDir);
    final independent = type == ComicType.local;
    Future<List<File>> listImages(Directory dir) async =>
        sortedComicImageEntries(
          (await dir.list().toList()).whereType<File>().where(
            (file) => !independent || !isSidecarComicCover(file.name),
          ),
          nameOf: (file) => file.name,
          includeCover: false,
        );
    if (independent && chapterId.startsWith(localComicRangeChapterPrefix)) {
      final rootPages = await listImages(directory);
      if (rootPages.isNotEmpty) {
        final sidecar = directory.joinFile('metadata.json');
        final metadata = decodeLocalComicMetadata(
          utf8.decode(await readFileBytesChecked(sidecar)),
        );
        final ranges = parseLocalComicChapterRanges(
          metadata['chapters'],
          pageCount: rootPages.length,
        );
        final position = int.tryParse(
          chapterId.substring(localComicRangeChapterPrefix.length),
        );
        final range = position == null || position < 0
            ? null
            : ranges?.elementAtOrNull(position);
        if (range == null) {
          throw FileSystemException(
            'Local comic chapter is unavailable',
            sidecar.path,
          );
        }
        return [
          for (var page = range.start - 1; page < range.end; page++)
            'file://${rootPages[page].path}',
        ];
      }
    }
    if (comic.hasChapters) {
      final cid = getChapterDirectoryName(chapterId);
      directory = Directory(FilePath.join(directory.path, cid));
    }
    final files = await listImages(directory);
    final incomplete = comic.incompleteChapters[chapterId];
    if (incomplete != null) {
      final byIndex = {
        for (final file in files)
          int.tryParse(file.name.split('.').first): file,
      };
      return List.generate(
        incomplete.pageCount,
        (index) => byIndex[index] == null
            ? '$missingDownloadPagePrefix${Uri.encodeComponent(id)}/$index'
            : 'file://${byIndex[index]!.path}',
      );
    }
    return files.map((e) => "file://${e.path}").toList();
  }

  Future<List<String>> _getVolumeImages(LocalComic comic, String member) async {
    final file = comic.volumeFile(member);
    if (file == null) {
      throw FileSystemException(
        'Original comic chapter is unavailable',
        member,
      );
    }
    final images = await LocalComicDocument.volumeImageKeys(
      file,
      comic,
      member,
    );

    // 等待索引时可能有其他卷打开、资料刷新或迁库，只合并这一卷的页数。
    final current = find(comic.id, comic.comicType);
    if (current != null &&
        current.createdAt == comic.createdAt &&
        current.volumeFile(member)?.path == file.path &&
        current.chapterPageCounts[member] != images.length) {
      _db.execute(
        'UPDATE comics SET chapter_page_counts = ? WHERE id = ? AND comic_type = ?',
        [
          jsonEncode({...current.chapterPageCounts, member: images.length}),
          comic.id,
          comic.comicType.value,
        ],
      );
      _refreshCoverIndexEntry(comic.id, comic.comicType);
      notifyListeners();
    }
    return images;
  }

  /// Preserve the actual saved image on the first read after the sort upgrade.
  /// Record the mapping before writing history so an interrupted migration can
  /// be resumed without interpreting an already converted page a second time.
  Future<void> migrateLegacyPageOrder(
    History history, [
    List<String>? loadedImages,
  ]) async {
    final comic = find(history.id, history.type);
    if (loadedImages?.any(isLocalDocumentPageKey) == true ||
        comic?.originalFileName != null ||
        comic?.cloudOriginal != null ||
        comic?.isVolumeWork == true) {
      return;
    }
    final key = [history.id, history.type.value];
    var rows = _db.select(
      'SELECT * FROM natural_sort_migration WHERE id = ? AND comic_type = ?',
      key,
    );
    if (rows.isEmpty) {
      var page = history.page;
      if (history.ep > 0 && page > 0) {
        List<String>? images = loadedImages;
        if (images == null) {
          var chapter = history.ep;
          if (comic != null) {
            final chapters = comic.chapters;
            if (chapters != null &&
                chapters.isGrouped &&
                history.group != null) {
              for (var group = 0; group < history.group! - 1; group++) {
                chapter += chapters.getGroupByIndex(group).length;
              }
            }
            images = await getImages(history.id, history.type, chapter);
          }
        }
        if (images != null) {
          final legacy = images.toList()..sort(compareLegacyComicFileNames);
          if (page <= legacy.length) {
            page = images.indexOf(legacy[page - 1]) + 1;
          }
        }
      }
      _db.execute('INSERT INTO natural_sort_migration VALUES (?, ?, ?, ?, ?)', [
        ...key,
        history.time.millisecondsSinceEpoch,
        history.page,
        page,
      ]);
      rows = _db.select(
        'SELECT * FROM natural_sort_migration WHERE id = ? AND comic_type = ?',
        key,
      );
    }
    final migration = rows.single;
    if (migration['history_time'] == history.time.millisecondsSinceEpoch &&
        migration['old_page'] == history.page &&
        migration['new_page'] != history.page) {
      history.page = migration['new_page'] as int;
      HistoryManager().addHistory(history);
    }
  }

  bool isDownloaded(
    String id,
    ComicType type, [
    int? ep,
    ComicChapters? chapters,
  ]) {
    var comic = find(id, type);
    if (comic == null) return false;
    if (comic.cloudOriginal case final state?) {
      bool isComplete(String id) {
        final chapter = state.chapters[id];
        if (chapter?.complete != true) return false;
        final path = chapter!.originalPath;
        return path == null ||
            localComicVolumeFile(Directory(comic.baseDir), path).existsSync();
      }

      final catalog = chapters ?? comic.chapters;
      if (catalog == null) return isComplete('');
      if (ep == null) {
        return catalog.ids.isNotEmpty && catalog.ids.every(isComplete);
      }
      final chapterId = ep > 0 ? catalog.ids.elementAtOrNull(ep - 1) : null;
      return chapterId != null && isComplete(chapterId);
    }
    if (comic.isVolumeWork) {
      return ep == null ||
          (ep > 0 && comic.chapters?.ids.elementAtOrNull(ep - 1) != null);
    }
    if (comic.chapters == null || ep == null) return true;
    if (chapters != null) {
      if (comic.chapters?.length != chapters.length) {
        // update
        add(
          LocalComic(
            id: comic.id,
            title: comic.title,
            subtitle: comic.subtitle,
            tags: comic.tags,
            directory: comic.directory,
            chapters: chapters,
            cover: comic.cover,
            comicType: comic.comicType,
            downloadedChapters: comic.downloadedChapters,
            createdAt: comic.createdAt,
            incompleteChapters: comic.incompleteChapters,
            originalFileName: comic.originalFileName,
            isVolumeWork: comic.isVolumeWork,
            description: comic.description,
            bangumiSubjectId: comic.bangumiSubjectId,
            chapterPageCounts: comic.chapterPageCounts,
          ),
        );
      }
    }
    return comic.downloadedChapters.contains(
      (chapters ?? comic.chapters)!.ids.elementAtOrNull(ep - 1),
    );
  }

  List<DownloadTask> downloadingTasks = [];
  final _cancellingDownloads = Map<DownloadTask, Future<void>>.identity();
  static const _cancelledDownloadOutputType = 'CancelledDownloadOutput';
  final _cancelledDownloadOutputs = <String>{};
  Future<void>? _downloadTransition;
  _DownloadHandoff? _downloadHandoff;
  DownloadTask? _rolledBackDownload;

  Iterable<DownloadTask> get downloadsWithUnfinishedOutput =>
      downloadingTasks.followedBy(_cancellingDownloads.keys);

  Iterable<String> get cancelledDownloadOutputs => _cancelledDownloadOutputs;

  Future<void>? get downloadTransition {
    final previous = _downloadTransition;
    if (_cancellingDownloads.isEmpty) return previous;
    return Future.wait([
      ?previous,
      ..._cancellingDownloads.values,
    ]).then<void>((_) {});
  }

  Map<DownloadTask, bool>? _resumesBlockedByChapterDeletion;

  DownloadTask? get activeDownloadTask =>
      downloadingTasks.where((task) => !task.isPaused).firstOrNull;

  // 页面在没有活跃任务时仍能展示队首的暂停或错误状态。
  DownloadTask? get currentDownloadTask =>
      activeDownloadTask ??
      downloadingTasks
          .where((task) => !task.isAwaitingMissingPages)
          .firstOrNull;

  bool _canAutoResume(DownloadTask task) =>
      !task.isError && !task.isPausedByUser && !task.isAwaitingMissingPages;

  DownloadTask? get _nextDownloadTask =>
      downloadingTasks.where(_canAutoResume).firstOrNull;

  // 完成项退出队列后仍保留前台会话，直到队列落盘并交给下一项。
  DownloadTask? get foregroundDownloadTask {
    // 完成项回滚后仍在收尾，过滤它尚未清除的运行标记。
    if (activeDownloadTask case final task?
        when !identical(task, _rolledBackDownload)) {
      return task;
    }
    final handoff = _downloadHandoff;
    if (handoff == null ||
        handoff.stopReason != null ||
        _nextDownloadTask == null) {
      return null;
    }
    return handoff.completedTask;
  }

  void _resumeNextDownloadTask() {
    if (_downloadHandoff != null || activeDownloadTask != null) return;
    final task = _nextDownloadTask;
    if (task != null) _resumeDownloadTask(task);
  }

  void _resumeDownloadTask(DownloadTask task, {bool requestedByUser = false}) {
    if (downloadWaitingForStorage) {
      _deferredDownloads[task] =
          requestedByUser || _deferredDownloads[task] == true;
      return;
    }
    final blocked = _resumesBlockedByChapterDeletion;
    if (blocked == null) {
      task.resume();
      notifyListeners();
    } else if (requestedByUser || _canAutoResume(task)) {
      blocked[task] = requestedByUser || blocked[task] == true;
    }
  }

  void _resumeAfterChapterDeletion() {
    final blocked = _resumesBlockedByChapterDeletion!;
    _resumesBlockedByChapterDeletion = null;
    if (activeDownloadTask != null) return;
    final first = downloadingTasks.firstOrNull;
    // 显式重试缺页会把任务移到最前面，但开始续传前它仍被自动队列跳过。
    final task =
        first != null && !first.isPausedByUser && blocked[first] == true
        ? first
        : _nextDownloadTask;
    if (task != null && blocked.containsKey(task)) _resumeDownloadTask(task);
  }

  Future<void> pauseTask(DownloadTask task, {bool byUser = true}) {
    if (byUser) _deferredDownloads.remove(task);
    final wasActive = identical(activeDownloadTask, task);
    if (byUser) task.isPausedByUser = true;
    task.pause();
    if (wasActive) _downloadTransition = task.pendingCleanup;
    return saveCurrentDownloadingTasks();
  }

  Future<void> stopForegroundDownload(String reason) async {
    final byUser = reason == 'notification_pause';
    final handoff = _downloadHandoff;
    final stoppingHandoff = handoff != null && handoff.stopReason == null;
    // Retry 可能已切换活跃项，停止回调仍须同时终止原交接。
    if (stoppingHandoff) handoff.stopReason = reason;
    if (activeDownloadTask case final task?) {
      await pauseTask(task, byUser: byUser);
      return;
    }
    if (!stoppingHandoff) return;

    final next = _nextDownloadTask;
    if (byUser && next != null) next.isPausedByUser = true;
    notifyListeners();
    if (byUser && next != null) await saveCurrentDownloadingTasks();
  }

  void downloadTaskFailed(DownloadTask task) => downloadTaskStopped(task);

  // 失败或分项重试结束后仍有待继续的工作，均保留原任务并交接活跃槽。
  void downloadTaskStopped(DownloadTask task) {
    if (!downloadingTasks.any((entry) => identical(entry, task))) return;
    unawaited(
      saveCurrentDownloadingTasks().catchError((
        Object error,
        StackTrace stack,
      ) {
        Log.error('Download checkpoint', error, stack);
      }),
    );
    if (identical(_rolledBackDownload, task)) {
      // 完成落盘失败时保留原队列，由下一次明确的调度操作继续。
      _rolledBackDownload = null;
      return;
    }
    if (activeDownloadTask == null) {
      _downloadTransition = task.pendingCleanup;
      _resumeNextDownloadTask();
    }
  }

  Future<void> publishDownloadedTask(DownloadTask task) async {
    final comic = task.toLocalComic();
    _writeComic(comic, null, downloadOutput: task.path);
    // 已入库的文件不能在等待索引写入或队列交接时被取消操作清理。
    task.keepDownloadedOutput();
    if (task is ImagesDownloadTask && comic.hasChapters) {
      // 入库后读取合并结果，保留此前已下载和待补页的章节。
      final saved = find(comic.id, comic.comicType)!;
      await LocalComicMetadata.saveDownloadedChapters(saved);
    }
  }

  Future<void> retainIncompleteTask(
    DownloadTask task, {
    bool alreadyPublished = false,
  }) async {
    if (!alreadyPublished) await publishDownloadedTask(task);
    _downloadTransition = task.pendingCleanup;
    _resumeNextDownloadTask();
    notifyListeners();
    await saveCurrentDownloadingTasks();
  }

  Future<void> resumeTask(DownloadTask task) async {
    final index = downloadingTasks.indexWhere(
      (entry) => identical(entry, task),
    );
    if (index < 0) return;
    final active = activeDownloadTask;
    if (active != null && !identical(active, task)) {
      active.pause();
      _downloadTransition = active.pendingCleanup;
    }
    downloadingTasks.removeAt(index);
    downloadingTasks.insert(0, task);
    if (identical(_rolledBackDownload, task)) _rolledBackDownload = null;
    task.isPausedByUser = false;
    _resumeDownloadTask(task, requestedByUser: true);
    await saveCurrentDownloadingTasks();
  }

  bool mayRunDownloadTask(DownloadTask task) =>
      identical(activeDownloadTask, task) ||
      !downloadingTasks.any((entry) => identical(entry, task));

  DownloadTask? downloadFor(
    String id,
    ComicType type, {
    bool includeFinishing = false,
  }) {
    bool matches(DownloadTask task) => task.id == id && task.comicType == type;
    final finishing = _downloadHandoff?.completedTask;
    if (includeFinishing && finishing != null && matches(finishing)) {
      return finishing;
    }
    return downloadingTasks.where(matches).firstOrNull;
  }

  bool isDownloading(String id, ComicType type) =>
      downloadFor(id, type) != null;

  bool isDownloadDirectoryBusy(LocalComic comic) =>
      _queueIncomplete ||
      downloadWaitingForStorage ||
      downloadsWithUnfinishedOutput.any(
        (task) =>
            task.id == comic.id && task.comicType == comic.comicType ||
            task.path != null && p.equals(task.path!, comic.baseDir),
      );

  ({Directory directory, LocalComic? local}) findValidDirectory(
    String id,
    ComicType type,
    String name, {
    bool preserveOriginalName = false,
  }) {
    LocalComicStorageGuard.instance.requirePublished();
    final comic = find(id, type);
    if (comic != null) {
      return (directory: Directory(comic.baseDir), local: comic);
    }
    const comicDirectoryMaxLength = 80;
    if (!preserveOriginalName && name.length > comicDirectoryMaxLength) {
      name = name.substring(0, comicDirectoryMaxLength);
    }
    final directory = DocumentImportSession.allocateDirectory(
      path,
      name,
      preserveOriginalName: preserveOriginalName,
    );
    _cancelledDownloadOutputs.removeWhere(
      (output) => p.equals(output, directory.path),
    );
    return (directory: directory, local: null);
  }

  Future<void> completeTask(DownloadTask task) async {
    await publishDownloadedTask(task);
    await dequeueCompletedTask(task);
  }

  Future<void> dequeueCompletedTask(DownloadTask task) async {
    task.keepDownloadedOutput();
    final index = downloadingTasks.indexWhere(
      (entry) => identical(entry, task),
    );
    if (index < 0) {
      notifyListeners();
      return;
    }
    final handoff = _downloadHandoff = _DownloadHandoff(task);
    downloadingTasks.removeAt(index);
    _downloadTransition = task.pendingCleanup;
    notifyListeners();
    try {
      await saveCurrentDownloadingTasks();
    } catch (_) {
      downloadingTasks.insert(index.clamp(0, downloadingTasks.length), task);
      if (identical(_downloadHandoff, handoff)) _rolledBackDownload = task;
      rethrow;
    } finally {
      if (identical(_downloadHandoff, handoff)) _downloadHandoff = null;
      notifyListeners();
    }
    if (handoff.stopReason == null) _resumeNextDownloadTask();
  }

  bool removeTask(DownloadTask task) {
    final index = downloadingTasks.indexWhere(
      (entry) => identical(entry, task),
    );
    if (index < 0) return false;
    downloadingTasks.removeAt(index);
    if (identical(_rolledBackDownload, task)) _rolledBackDownload = null;
    notifyListeners();
    if (!_cancellingDownloads.containsKey(task)) saveCurrentDownloadingTasks();
    return true;
  }

  Future<void> cancelTask(
    DownloadTask task, {
    required bool wasActive,
    required Future<void>? stopped,
    required Future<void> Function(String output) cleanOutput,
  }) {
    final done = Completer<void>();
    final moving = _storageMove;
    _cancellingDownloads[task] = done.future;
    final wasQueued = removeTask(task);
    done.complete(() async {
      var checkpointSaved = false;
      try {
        final initialOutput = task.path;
        // 清理前同时等待旧任务停写和取消状态落盘。
        await Future.wait([
          saveCurrentDownloadingTasks().then((_) {
            checkpointSaved = true;
          }),
          ?stopped,
          ?moving,
        ]);
        final output = task.path;
        if (output != null && output.isNotEmpty) {
          if (output != initialOutput) await saveCurrentDownloadingTasks();
          await cleanOutput(output);
        }
      } catch (error, stack) {
        final output = task.path;
        if (output != null && output.isNotEmpty) {
          _cancelledDownloadOutputs.add(output);
        }
        Log.error('Download cancellation', error, stack);
      } finally {
        _cancellingDownloads.remove(task);
        final output = task.path;
        if (!checkpointSaved || (output != null && output.isNotEmpty)) {
          try {
            await saveCurrentDownloadingTasks();
          } catch (error, stack) {
            Log.error('Download checkpoint', error, stack);
          }
        }
      }
    }());
    if (wasQueued && wasActive) _resumeNextDownloadTask();
    return done.future;
  }

  void moveToFirst(DownloadTask task) {
    final index = downloadingTasks.indexWhere(
      (entry) => identical(entry, task),
    );
    if (index <= 0) return;
    if (activeDownloadTask != null && _canAutoResume(task)) {
      unawaited(resumeTask(task));
      return;
    }
    downloadingTasks.removeAt(index);
    downloadingTasks.insert(0, task);
    notifyListeners();
    unawaited(saveCurrentDownloadingTasks());
  }

  Future<void> _downloadTaskWrites = Future.value();
  Future<void> get pendingDownloadTaskWrites => _downloadTaskWrites;

  Future<void> saveCurrentDownloadingTasks() {
    // 未完整恢复的队列不能被部分内存快照覆盖，恢复后再由发布步骤统一落盘。
    if (_queueIncomplete) return Future.value();
    final cancelledOutputs = {
      ..._cancelledDownloadOutputs,
      for (final task in _cancellingDownloads.keys)
        if (task.path case final String output when output.isNotEmpty) output,
    };
    final snapshot = jsonEncode([
      for (final task in downloadingTasks) task.toJson(),
      for (final output in cancelledOutputs)
        {'type': _cancelledDownloadOutputType, 'path': output},
    ]);
    final file = File(FilePath.join(App.dataPath, 'downloading_tasks.json'));
    return _downloadTaskWrites = _downloadTaskWrites
        .catchError((Object error, StackTrace stack) {
          Log.error('Download checkpoint', error, stack);
        })
        .then((_) async {
          if (snapshot == '[]' && !await file.exists()) return;
          final temporary = File('${file.path}.new');
          await temporary.writeAsString(snapshot, flush: true);
          await temporary.rename(file.path);
        });
  }

  void restoreDownloadingTasks() {
    final file = File(FilePath.join(App.dataPath, 'downloading_tasks.json'));
    if (!file.existsSync()) return;
    final restored = <DownloadTask>[];
    final cancelled = <String>{};
    try {
      final entries = jsonDecode(file.readAsStringSync()) as List;
      for (final raw in entries) {
        final entry = raw as Map<String, dynamic>;
        if (entry['type'] == _cancelledDownloadOutputType) {
          final output = entry['path'] as String;
          if (output.isEmpty) {
            throw const FormatException('Missing download path');
          }
          cancelled.add(output);
        } else {
          final task = DownloadTask.fromJson(entry);
          if (task == null) {
            throw const FormatException('Unknown download task');
          }
          restored.add(task);
        }
      }
    } catch (error, stack) {
      _queueIncomplete = true;
      Log.error('Download checkpoint', error, stack);
      return;
    }
    // 完整解析成功后一次性恢复。重试期间新排队的任务保留在后面。
    downloadingTasks.insertAll(0, restored);
    _cancelledDownloadOutputs.addAll(cancelled);
    _queueIncomplete = false;
  }

  void addTask(DownloadTask task) {
    if (_storageMove != null && task.path != null) {
      throw const LocalComicStorageBusy(
        'Local comic storage is busy. Try again later.',
      );
    }
    downloadingTasks.add(task);
    notifyListeners();
    saveCurrentDownloadingTasks();
    _resumeNextDownloadTask();
  }

  Future<LocalComicDeleteResult> deleteComic(
    LocalComic comic, [
    bool removeFileOnDisk = true,
  ]) => batchDeleteComics(
    [comic],
    removeFileOnDisk,
    comic.comicType == ComicType.local,
  );

  Future<LocalChapterDeleteResult> deleteComicChapters(
    LocalComic comic,
    List<String> chapters,
  ) async {
    final requested = chapters.toSet();
    if (requested.isEmpty) return (deleted: 0, failures: <String, String>{});

    LocalChapterDeleteResult failed(String reason) => (
      deleted: 0,
      failures: {for (final chapter in requested) chapter: reason},
    );
    const changed = 'This comic has changed. Reopen it and try again.';
    final baseDir = comic.baseDir;
    bool matches(LocalComic current) =>
        current.createdAt.millisecondsSinceEpoch ==
            comic.createdAt.millisecondsSinceEpoch &&
        current.directory == comic.directory &&
        current.baseDir == baseDir &&
        current.hasChapters &&
        current.originalFileName == null &&
        current.cloudOriginal == null &&
        !current.isVolumeWork;

    try {
      return await LocalComicStorageGuard.instance.runExclusive(() async {
        _resumesBlockedByChapterDeletion = Map<DownloadTask, bool>.identity();
        final current = find(comic.id, comic.comicType);
        if (current == null || !matches(current)) return failed(changed);
        final downloads = downloadsWithUnfinishedOutput.toList();
        if (downloads.any(
          (task) => task.id == comic.id && task.comicType == comic.comicType,
        )) {
          return failed('The comic is downloading');
        }

        final libraryRoot = path;
        final indexed = {
          ...current.downloadedChapters,
          ...current.incompleteChapters.keys,
        };
        final unchangedSinceSelection = _matchIndexedChapters(comic, current);
        final selected = requested
            .where(
              (id) =>
                  indexed.contains(id) &&
                  (current.comicType != ComicType.local ||
                      !id.startsWith(localComicRangeChapterPrefix)) &&
                  unchangedSinceSelection(id),
            )
            .toSet();
        final failures = {
          for (final id in requested)
            if (!selected.contains(id)) id: changed,
        };
        if (selected.isEmpty) return (deleted: 0, failures: failures);

        final otherDirectories = [
          for (final other in getComics(LocalSortType.name))
            if (other.id != current.id ||
                other.comicType != current.comicType) ...[
              other.baseDir,
              if (other.cloudOriginal != null)
                cloudOriginalDownloadDirectory(other.sourceKey, other.id).path,
            ],
        ];
        try {
          final disk = await _deleteChapterDirectories(
            baseDir,
            current._hasRelativeDirectory ? current.directory : null,
            current.comicType == ComicType.local,
            indexed,
            selected,
            otherDirectories,
            [for (final task in downloads) ?task.path],
            libraryRoot,
            App.dataPath,
          );
          failures.addAll(disk.failures);
          for (final error in disk.errors) {
            Log.error('LocalManager', error);
          }
        } catch (error, stack) {
          Log.error(
            'LocalManager',
            'Chapter directory cleanup failed: $error',
            stack,
          );
          return failed(
            'Some local files may already be gone. Check storage access and try again.',
          );
        }
        selected.removeAll(failures.keys);
        if (selected.isEmpty) return (deleted: 0, failures: failures);

        // 文件操作期间书库可能变更，只从最新记录移除仍匹配的章节。
        final latest = find(comic.id, comic.comicType);
        if (latest == null || !matches(latest) || path != libraryRoot) {
          failures.addAll({for (final id in selected) id: changed});
          return (deleted: 0, failures: failures);
        }
        final unchangedSinceDeletion = _matchIndexedChapters(current, latest);
        selected.removeWhere((id) {
          if (unchangedSinceDeletion(id)) return false;
          failures[id] = changed;
          return true;
        });
        if (selected.isEmpty) return (deleted: 0, failures: failures);

        try {
          _commitChapterDeletion(latest, selected);
        } catch (error, stack) {
          if (!_db.autocommit) _db.execute('ROLLBACK;');
          Log.error(
            'LocalManager',
            'Failed to update the local library: $error',
            stack,
          );
          for (final id in selected) {
            failures[id] =
                'Files may already be gone, but the library could not be updated. Try again.';
          }
          return (deleted: 0, failures: failures);
        }
        notifyListeners();
        return (deleted: selected.length, failures: failures);
      }, onRelease: _resumeAfterChapterDeletion);
    } on LocalComicStorageBusy catch (error) {
      return failed(error.message);
    }
  }

  static bool Function(String) _matchIndexedChapters(
    LocalComic first,
    LocalComic second,
  ) {
    final firstDownloaded = first.downloadedChapters.toSet();
    final secondDownloaded = second.downloadedChapters.toSet();
    return (id) {
      final left = first.incompleteChapters[id];
      final right = second.incompleteChapters[id];
      return firstDownloaded.contains(id) == secondDownloaded.contains(id) &&
          first.chapterPageCounts[id] == second.chapterPageCounts[id] &&
          left?.pageCount == right?.pageCount &&
          listEquals(left?.missing, right?.missing);
    };
  }

  void _commitChapterDeletion(LocalComic current, Set<String> selected) {
    final newDownloadedChapters = current.downloadedChapters
        .where((chapter) => !selected.contains(chapter))
        .toList();
    final incomplete = {...current.incompleteChapters}
      ..removeWhere((chapter, _) => selected.contains(chapter));
    if (newDownloadedChapters.isNotEmpty || incomplete.isNotEmpty) {
      _db.execute(
        'UPDATE comics SET downloadedChapters = ?, incomplete_pages = ?, chapter_page_counts = ? WHERE id = ? AND comic_type = ?;',
        [
          jsonEncode(newDownloadedChapters),
          jsonEncode({
            for (final entry in incomplete.entries)
              entry.key: entry.value.toJson(),
          }),
          jsonEncode({
            for (final entry in current.chapterPageCounts.entries)
              if (!selected.contains(entry.key)) entry.key: entry.value,
          }),
          current.id,
          current.comicType.value,
        ],
      );
      _refreshCoverIndexEntry(current.id, current.comicType);
    } else {
      _db.execute('BEGIN IMMEDIATE;');
      _deleteComicRows(current.id, current.comicType);
      _db.execute('COMMIT;');
      _removeIndexedCovers([(current.id, current.comicType.value)]);
    }
  }

  Future<LocalComicDeleteResult> batchDeleteComics(
    List<LocalComic> comics, [
    bool removeFileOnDisk = true,
    bool removeFavoriteAndHistory = true,
  ]) async {
    final selected = <(String, int), LocalComic>{};
    final failures = <LocalComic, String>{};
    final downloads = downloadsWithUnfinishedOutput.toList();
    for (final comic in comics) {
      final current = find(comic.id, comic.comicType);
      if (current == null ||
          current.createdAt.millisecondsSinceEpoch !=
              comic.createdAt.millisecondsSinceEpoch ||
          current.directory != comic.directory) {
        failures[comic] = 'This comic has changed. Reopen it and try again.';
      } else if ((removeFileOnDisk || current.cloudOriginal != null) &&
          downloads.any(
            (task) => task.id == comic.id && task.comicType == comic.comicType,
          )) {
        failures[comic] = 'The comic is downloading';
      } else {
        selected[(comic.id, comic.comicType.value)] = current;
      }
    }

    if (!removeFileOnDisk || selected.isEmpty) {
      return _commitComicDeletion(
        selected.values,
        failures,
        removeFavoriteAndHistory: removeFavoriteAndHistory,
        filesMayBeGone: false,
      );
    }

    final previousDownload = _nextDownloadTask;
    var enteredStorageGuard = false;
    try {
      return await LocalComicStorageGuard.instance.runExclusive(() async {
        enteredStorageGuard = true;
        final directories = {
          for (final comic in getComics(LocalSortType.name))
            (comic.id, comic.comicType.value): [
              comic.baseDir,
              if (comic.cloudOriginal != null)
                cloudOriginalDownloadDirectory(comic.sourceKey, comic.id).path,
            ],
        };
        final Map<(String, int), ({String reason, String details})> diskErrors;
        try {
          diskErrors = await _deleteComicDirectories(
            selected.keys.toList(),
            directories,
            [for (final task in downloads) ?task.path],
            path,
            App.dataPath,
          );
        } catch (error, stack) {
          Log.error('LocalManager', 'Directory cleanup failed: $error', stack);
          for (final comic in selected.values) {
            failures[comic] =
                'Some local files may already be gone. Check storage access and try again.';
          }
          return (deleted: 0, failures: failures, relatedDataFailed: false);
        }
        final removed = <LocalComic>[];
        for (final entry in selected.entries) {
          final comic = entry.value;
          final error = diskErrors[entry.key];
          if (error != null) {
            failures[comic] = error.reason;
            Log.error('LocalManager', error.details);
            continue;
          }
          final current = find(comic.id, comic.comicType);
          if (current == null ||
              current.createdAt != comic.createdAt ||
              current.directory != comic.directory) {
            failures[comic] =
                'This comic has changed. Reopen it and try again.';
            continue;
          }
          removed.add(comic);
        }
        return _commitComicDeletion(
          removed,
          failures,
          removeFavoriteAndHistory: removeFavoriteAndHistory,
          filesMayBeGone: true,
        );
      });
    } on LocalComicStorageBusy catch (error) {
      for (final comic in selected.values) {
        failures[comic] = error.message;
      }
      return (deleted: 0, failures: failures, relatedDataFailed: false);
    } finally {
      if (enteredStorageGuard &&
          !identical(_nextDownloadTask, previousDownload)) {
        _resumeNextDownloadTask();
      }
    }
  }

  LocalComicDeleteResult _commitComicDeletion(
    Iterable<LocalComic> comics,
    Map<LocalComic, String> failures, {
    required bool removeFavoriteAndHistory,
    required bool filesMayBeGone,
  }) {
    if (comics.isEmpty) {
      return (deleted: 0, failures: failures, relatedDataFailed: false);
    }
    try {
      _db.execute('BEGIN IMMEDIATE;');
      for (final comic in comics) {
        _deleteComicRows(comic.id, comic.comicType);
      }
      _db.execute('COMMIT;');
    } catch (error, stack) {
      if (!_db.autocommit) _db.execute('ROLLBACK;');
      Log.error(
        'LocalManager',
        'Failed to update the local library: $error',
        stack,
      );
      for (final comic in comics) {
        failures[comic] = filesMayBeGone
            ? 'Files may already be gone, but the library could not be updated. Try again.'
            : 'Could not update the local library. Try again.';
      }
      return (deleted: 0, failures: failures, relatedDataFailed: false);
    }

    _removeIndexedCovers(
      comics.map((comic) => (comic.id, comic.comicType.value)),
    );
    var relatedDataFailed = false;
    if (removeFavoriteAndHistory) {
      final ids = comics
          .map((comic) => ComicID(comic.comicType, comic.id))
          .toList();
      try {
        final favorites = LocalFavoritesManager();
        favorites.batchDeleteComicsInAllFolders(ids);
        relatedDataFailed = ids.any((id) => favorites.isExist(id.id, id.type));
      } catch (error, stack) {
        relatedDataFailed = true;
        Log.error('LocalManager', 'Failed to remove favorites: $error', stack);
      }
      try {
        HistoryManager().batchDeleteHistories(ids);
      } catch (error, stack) {
        relatedDataFailed = true;
        Log.error(
          'LocalManager',
          'Failed to remove reading history: $error',
          stack,
        );
      }
    }
    notifyListeners();
    return (
      deleted: comics.length,
      failures: failures,
      relatedDataFailed: relatedDataFailed,
    );
  }

  static Future<Map<(String, int), ({String reason, String details})>>
  _deleteComicDirectories(
    List<(String, int)> selected,
    Map<(String, int), List<String>> directories,
    List<String> downloading,
    String libraryRoot,
    String dataRoot,
  ) => Isolate.run(
    () => overrideIO(() {
      final comparable = {
        for (final directory in {
          libraryRoot,
          dataRoot,
          ...downloading,
          ...directories.values.expand((paths) => paths),
        })
          directory: _deletionPathKey(directory),
      };
      final failures = <(String, int), ({String reason, String details})>{};
      for (final id in selected) {
        final paths = directories[id]!;
        String? refusal;
        for (final target in paths) {
          final normalized = comparable[target]!;
          if (!_canDeleteDirectory(target, libraryRoot) ||
              _containsDeletionPath(normalized, comparable[libraryRoot]!) ||
              _containsDeletionPath(normalized, comparable[dataRoot]!) ||
              [libraryRoot, dataRoot].any(
                (root) =>
                    !root.startsWith('android://') &&
                    !target.startsWith('android://') &&
                    p.isWithin(root, target) &&
                    !p.isWithin(comparable[root]!, normalized),
              )) {
            refusal = 'This comic folder cannot be safely removed.';
          } else if (downloading.any(
            (output) => _deletionPathsOverlap(normalized, comparable[output]!),
          )) {
            refusal = 'The comic is downloading';
          } else if (directories.entries.any(
            (entry) =>
                entry.key != id &&
                entry.value.any(
                  (other) =>
                      _deletionPathsOverlap(normalized, comparable[other]!),
                ),
          )) {
            refusal = 'Another comic uses this folder.';
          }
          if (refusal != null) {
            failures[id] = (reason: refusal, details: '$refusal $target');
            break;
          }
        }
        if (refusal != null) continue;

        var attemptedDeletion = false;
        try {
          for (final (index, target) in paths.indexed) {
            final directory = _findDirectoryToDelete(
              target,
              index == 0 ? libraryRoot : dataRoot,
            );
            if (directory == null) continue;
            attemptedDeletion = true;
            directory.deleteSync(recursive: true);
          }
        } catch (error) {
          failures[id] = (
            reason: attemptedDeletion
                ? 'Some local files may already be gone. Check storage access and try again.'
                : 'Could not access the comic folder. Check storage access and try again.',
            details: 'Failed to delete comic directories: $error',
          );
        }
      }
      return failures;
    }),
  );

  static String _deletionPathKey(String path) {
    if (path.startsWith('android://')) {
      final tree = _safTreeRoot(path);
      const prefix = 'android://tree:';
      if (tree.startsWith(prefix)) {
        try {
          final encoded = base64Url.normalize(tree.substring(prefix.length));
          final uri = Uri.parse(utf8.decode(base64Url.decode(encoded)));
          if (uri.authority == 'com.android.externalstorage.documents' &&
              uri.pathSegments.length == 2 &&
              uri.pathSegments.first == 'tree') {
            return 'android://${uri.pathSegments.last}${path.substring(tree.length)}';
          }
        } on FormatException {
          // 无法解析的授权路径在打开目录时报告失败。
        }
      }
      return path;
    }
    // Windows 临时目录可能使用 8.3 路径，缺失项也应与已解析的库根比较。
    final missing = <String>[];
    var ancestor = path;
    while (true) {
      try {
        final resolved = Directory(ancestor).resolveSymbolicLinksSync();
        return p.canonicalize(p.joinAll([resolved, ...missing.reversed]));
      } on FileSystemException catch (error) {
        // resolveSymbolicLinksSync 也会用普通异常报告文件缺失（2）或 Windows 路径缺失（3）。
        final code = error.osError?.errorCode;
        if (error is! PathNotFoundException &&
            code != 2 &&
            !(Platform.isWindows && code == 3)) {
          return p.canonicalize(path);
        }
        final parent = p.dirname(ancestor);
        if (p.equals(parent, ancestor)) return p.canonicalize(path);
        missing.add(p.basename(ancestor));
        ancestor = parent;
      }
    }
  }

  static bool _containsDeletionPath(String root, String target) {
    if (root.startsWith('android://') || target.startsWith('android://')) {
      return root == target || _isSafChildPath(root, target);
    }
    return p.equals(root, target) || p.isWithin(root, target);
  }

  static bool _deletionPathsOverlap(String left, String right) =>
      _containsDeletionPath(left, right) || _containsDeletionPath(right, left);

  static bool _canDeleteDirectory(String target, String libraryRoot) {
    if (target.startsWith('android://')) {
      final root = libraryRoot.startsWith('android://')
          ? libraryRoot
          : _safTreeRoot(target);
      return App.isAndroid &&
          _isSafChildPath(_safTreeRoot(target), target) &&
          _isSafChildPath(root, target);
    }
    return p.isAbsolute(target) && !p.equals(target, p.dirname(target));
  }

  static String _safTreeRoot(String path) {
    final separator = path.indexOf('/', 'android://'.length);
    return separator == -1 ? path : path.substring(0, separator);
  }

  static Iterable<String> _safGrantRoots() => Directory('android://')
      .listSync(followLinks: false)
      .whereType<Directory>()
      .map(
        (grant) => 'android://${grant.path.substring('android:///'.length)}',
      );

  static String? _matchingSafGrant(String target, Iterable<String> grants) {
    String? root;
    for (final grant in grants) {
      if ((root == null || grant.length > root.length) &&
          (target == grant || _isSafChildPath(grant, target))) {
        root = grant;
      }
    }
    return root;
  }

  static Directory? _findDirectoryToDelete(
    String target,
    String storageRoot, {
    bool allowSafRoot = false,
  }) {
    if (target.startsWith('android://')) {
      var root = _safTreeRoot(target);
      if (storageRoot.startsWith('android://')) {
        root = storageRoot;
      } else if (!target.startsWith('android://tree:')) {
        // 旧版外置存储授权 ID 可包含子目录，沿用插件的最长授权根规则。
        root = _matchingSafGrant(target, _safGrantRoots()) ?? root;
      }
      if (target == root && allowSafRoot) return Directory(root);
      if (!_isSafChildPath(root, target)) {
        throw FileSystemException(
          'Refusing to delete the SAF storage root',
          target,
        );
      }
      var directory = Directory(root);
      final prefixLength = root.endsWith('/') ? root.length : root.length + 1;
      for (final part in target.substring(prefixLength).split('/')) {
        // 只有成功枚举才能确认缺失，exists 无法区分目录不存在和失权。
        final matches = directory
            .listSync(followLinks: false)
            .where((entry) => entry.name == part);
        if (matches.isEmpty) return null;
        final entry = matches.first;
        if (entry is! Directory || matches.length != 1) {
          throw FileSystemException('Invalid SAF comic directory', target);
        }
        directory = entry;
      }
      return directory;
    }

    final type = FileSystemEntity.typeSync(target, followLinks: false);
    if (type == FileSystemEntityType.directory) return Directory(target);
    if (type != FileSystemEntityType.notFound) {
      throw FileSystemException('Comic path is not a directory', target);
    }
    var missing = target;
    while (true) {
      final parent = p.dirname(missing);
      if (p.equals(parent, missing) || p.equals(missing, storageRoot)) {
        throw FileSystemException('Comic storage is unavailable', target);
      }
      try {
        final entries = Directory(parent).listSync(followLinks: false);
        final name = p.basename(missing);
        if (entries.any((entry) => p.equals(entry.name, name))) {
          throw FileSystemException(
            'Cannot access the comic directory',
            target,
          );
        }
        return null;
      } on PathNotFoundException {
        // 外部直引目录只能由直属父目录证明缺失，避免把掉线卷当成已删除。
        if (!p.isWithin(storageRoot, missing)) rethrow;
        missing = parent;
      }
    }
  }

  static bool _isSafChildPath(String root, String target) {
    final prefix = root.endsWith('/') ? root : '$root/';
    if (!target.startsWith(prefix)) return false;
    return target
        .substring(prefix.length)
        .split('/')
        .every(
          (part) =>
              part.isNotEmpty &&
              part != '.' &&
              part != '..' &&
              !part.contains('\\'),
        );
  }

  static Future<({Map<String, String> failures, List<String> errors})>
  _deleteChapterDirectories(
    String baseDir,
    String? relativeDirectory,
    bool useOriginalNames,
    Set<String> indexed,
    Set<String> selected,
    List<String> otherDirectories,
    List<String> downloads,
    String libraryRoot,
    String dataRoot,
  ) => Isolate.run(
    () => overrideIO(() {
      const unsafe = 'This comic folder cannot be safely removed.';
      const inaccessible =
          'Could not access the comic folder. Check storage access and try again.';
      final failures = <String, String>{};
      final errors = <String>[];
      final result = (failures: failures, errors: errors);
      void rejectAll(String reason) =>
          failures.addAll({for (final id in selected) id: reason});

      final isSaf = baseDir.startsWith('android://');
      if (isSaf && !App.isAndroid) {
        rejectAll(unsafe);
        return result;
      }
      final base = _storagePathKey(baseDir);
      final library = _storagePathKey(libraryRoot);
      final data = _storagePathKey(dataRoot);
      try {
        if (relativeDirectory != null) {
          validateFileNameComponent(relativeDirectory);
        }
      } on FormatException {
        rejectAll(unsafe);
        return result;
      }
      if (!isSaf &&
          (!p.isAbsolute(baseDir) ||
              ((relativeDirectory != null ||
                      p.isWithin(libraryRoot, baseDir)) &&
                  !p.isWithin(library, base)))) {
        rejectAll(unsafe);
        return result;
      }

      final directories = <String, ({String name, String path, String key})>{};
      final owners = <String, int>{};
      for (final id in indexed) {
        final downloadName = getChapterDirectoryName(id);
        final name = useOriginalNames ? id : downloadName;
        if (useOriginalNames && Platform.isWindows && name != downloadName) {
          continue;
        }
        try {
          validateFileNameComponent(name);
        } on FormatException {
          continue;
        }
        final target = FilePath.join(baseDir, name);
        final key = _storagePathKey(target);
        directories[id] = (name: name, path: target, key: key);
        owners.update(key, (count) => count + 1, ifAbsent: () => 1);
      }

      final Directory? comicDirectory;
      final childrenByName = <String, List<FileSystemEntity>>{};
      var storageRoot = libraryRoot;
      Set<String> safGrantKeys = const {};
      try {
        if (isSaf) {
          final grants = _safGrantRoots();
          safGrantKeys = grants.map(_storagePathKey).toSet();
          if (relativeDirectory == null) {
            // 重绑后，绝对路径仍属于旧授权，按实际持久授权根枚举。
            final grant = _matchingSafGrant(baseDir, grants);
            if (grant == null) {
              throw FileSystemException(
                'No SAF grant for comic directory',
                baseDir,
              );
            }
            storageRoot = grant;
          }
        }
        comicDirectory = _findDirectoryToDelete(
          baseDir,
          storageRoot,
          allowSafRoot: true,
        );
        if ((isSaf || useOriginalNames) && comicDirectory != null) {
          // 按原名精确匹配；SAF 还需要复用枚举返回的句柄。
          for (final child in comicDirectory.listSync(followLinks: false)) {
            (childrenByName[child.name] ??= []).add(child);
          }
        }
      } on FileSystemException catch (error) {
        errors.add('Could not open chapter directory: $error');
        rejectAll(inaccessible);
        return result;
      }

      final otherKeys = otherDirectories.map(_storagePathKey).toSet();
      final downloadKeys = downloads.map(_storagePathKey).toSet();
      for (final id in selected) {
        final target = directories[id];
        if (target == null ||
            !_canDeleteDirectory(target.path, storageRoot) ||
            (isSaf
                ? !_isSafChildPath(base, target.key)
                : !p.equals(p.dirname(target.key), base)) ||
            _containsDeletionPath(target.key, library) ||
            _containsDeletionPath(target.key, data) ||
            safGrantKeys.any(
              (grant) => _containsDeletionPath(target.key, grant),
            ) ||
            owners[target.key] != 1) {
          failures[id] = unsafe;
          continue;
        }
        if (downloadKeys.any((key) => _deletionPathsOverlap(target.key, key))) {
          failures[id] = 'The comic is downloading';
          continue;
        }
        if (otherKeys.any((key) => _deletionPathsOverlap(target.key, key))) {
          failures[id] = 'Another comic uses this folder.';
          continue;
        }
        if (comicDirectory == null) continue;

        var attemptedDeletion = false;
        try {
          final Directory? directory;
          if (isSaf || useOriginalNames) {
            final entries = childrenByName[target.name];
            if (entries == null) {
              if (useOriginalNames &&
                  (childrenByName.containsKey(getChapterDirectoryName(id)) ||
                      (!isSaf &&
                          FileSystemEntity.typeSync(
                                target.path,
                                followLinks: false,
                              ) !=
                              FileSystemEntityType.notFound))) {
                failures[id] = unsafe;
              }
              continue;
            }
            if (entries.length != 1 || entries.single is! Directory) {
              throw FileSystemException(
                'Invalid chapter directory',
                target.path,
              );
            }
            directory = entries.single as Directory;
          } else {
            directory = _findDirectoryToDelete(target.path, baseDir);
          }
          if (directory == null) continue;
          attemptedDeletion = true;
          directory.deleteSync(recursive: true);
        } on FileSystemException catch (error) {
          errors.add('Chapter directory cleanup failed: $error');
          failures[id] = attemptedDeletion
              ? 'Some local files may already be gone. Check storage access and try again.'
              : inaccessible;
        }
      }
      return result;
    }),
  );

  static String getChapterDirectoryName(String name) {
    var builder = StringBuffer();
    for (var i = 0; i < name.length; i++) {
      var char = name[i];
      if (char == '/' ||
          char == '\\' ||
          char == ':' ||
          char == '*' ||
          char == '?' ||
          char == '"' ||
          char == '<' ||
          char == '>' ||
          char == '|') {
        builder.write('_');
      } else {
        builder.write(char);
      }
    }
    return builder.toString();
  }
}

enum LocalSortType {
  name("name"),
  timeAsc("time_asc"),
  timeDesc("time_desc");

  final String value;

  const LocalSortType(this.value);

  static LocalSortType fromString(String value) {
    for (var type in values) {
      if (type.value == value) {
        return type;
      }
    }
    return name;
  }
}
