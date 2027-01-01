import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;

import 'download_page_scan.dart';
import 'download_retry.dart';
import 'import_export/cbz.dart';
import 'local_storage_guard.dart';
import 'local_comic_document.dart' show localPdfRangeReader;
import 'package:path/path.dart' as p;

import 'package:flutter/foundation.dart'
    show listEquals, mapEquals, visibleForTesting;
import 'package:flutter/widgets.dart' show ChangeNotifier;
import 'package:flutter_saf/flutter_saf.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/features/history/history.dart'
    show HistoryManager, ReadingPosition;
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/features/reader/reader.dart'
    show readingCatalogFromComicChapters;
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/file_downloader.dart';
import 'package:venera_plus/network/image_http3_fallback.dart';
import 'package:venera_plus/network/images.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart'
    show RemoteStorageException;
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/foundation/file_type.dart';
import 'package:venera_plus/foundation/file_interaction.dart';

part 'cloud_original_download.dart';
part 'cloud_original_transfer.dart';

DownloadTask createComicDownloadTask({
  required ComicSource source,
  required String comicId,
  ComicDetails? comic,
  String? comicTitle,
  List<String>? chapters,
  bool asImages = false,
}) {
  if (!asImages && _supportsOriginalDownload(source.key)) {
    return CloudOriginalDownloadTask(
      sourceKey: source.key,
      comicId: comicId,
      comic: comic,
      comicTitle: comicTitle,
      chapters: chapters,
    );
  }
  return ImagesDownloadTask(
    source: source,
    comicId: comicId,
    comic: comic,
    comicTitle: comicTitle,
    chapters: chapters,
  );
}

bool _supportsOriginalDownload(String sourceKey) =>
    RemoteLibraryEngines.find(sourceKey) != null ||
    sourceKey == RemoteLibrarySource.sourceKey;

abstract class DownloadTask with ChangeNotifier {
  bool get isAwaitingMissingPages => false;
  bool get mayDeletePartialOutput =>
      (_createdOutputDirectory ||
          _createdOutputFiles.isNotEmpty ||
          _createdOutputDirectories.isNotEmpty) &&
      !_keepsOutput;
  Future<void> get pendingCleanup => Future.value();
  bool get isWaitingToRetry => false;
  void retryNow() {}

  /// 0-1
  double get progress;

  String? _errorMessage;
  bool get isError => _errorMessage != null;

  bool get isPaused;
  bool isPausedByUser = false;

  /// bytes per second
  int get speed;

  void cancel();

  void pause();

  void resume();

  String get title;

  String? get cover;

  String get message;

  /// root path for the comic. If null, the task is not scheduled.
  String? path;

  bool _createdOutputDirectory = false;
  final _createdOutputFiles = <String>{};
  final _createdOutputDirectories = <String>{};
  bool _keepDownloadedFiles = false;
  bool _publishingOutput = false;

  bool get _keepsOutput => _keepDownloadedFiles;

  void keepDownloadedOutput() => _keepDownloadedFiles = true;

  LocalComic? _allocateOutput(String name) {
    final (:directory, :local) = LocalManager().findValidDirectory(
      id,
      comicType,
      name,
    );
    path = directory.path;
    _createdOutputDirectory = local == null;
    return local;
  }

  // 旧快照和实时异常都可能包含网址、凭据或文件路径，只接受完整匹配的受控消息。
  static String _safeErrorKey(String message) {
    if (message == 'Error: Remote original file changed' ||
        message == 'Error: ${'Remote original file changed'.tl}') {
      return 'Error: Remote original file changed';
    }
    for (final key in [
      for (final reason in DownloadFailureReason.values) reason.label,
      ImagesDownloadTask._repairMismatch,
      _downloadFormatConflict,
      'Comic source is unavailable',
      'Comic source returned no chapter images.',
    ]) {
      if (message == key ||
          message == key.tl ||
          message == 'Error: ${key.tl}' ||
          message == 'Bad state: ${key.tl}') {
        return key;
      }
    }
    return DownloadFailureReason.task.label;
  }

  static String _safeErrorText(String message) {
    final key = _safeErrorKey(message);
    return key == 'Error: Remote original file changed'
        ? 'Error: ${'Remote original file changed'.tl}'
        : key.tl;
  }

  String get displayMessage =>
      _errorMessage == null ? message : _safeErrorText(_errorMessage!);
  String get failureMessage => _safeErrorText(_errorMessage ?? message);

  Map<String, Object> _checkpointToJson() => {
    'pausedByUser': isPausedByUser,
    if (_errorMessage != null) 'errorMessage': _safeErrorKey(_errorMessage!),
    'keepDownloadedFiles': _keepDownloadedFiles || _publishingOutput,
    'outputOwnership': {
      'createdDirectory': _createdOutputDirectory,
      'files': _createdOutputFiles.toList(),
      'directories': _createdOutputDirectories.toList(),
    },
  };

  void _restoreCheckpoint(Map<String, dynamic> json) {
    isPausedByUser = json['pausedByUser'] == true;
    final message = json['errorMessage'] as String?;
    _errorMessage = message == null ? null : _safeErrorText(message);
    _keepDownloadedFiles = json['keepDownloadedFiles'] == true;
    final ownership = json['outputOwnership'];
    if (path == null || ownership is! Map) return;
    _createdOutputDirectory = ownership['createdDirectory'] == true;
    _createdOutputFiles.addAll(_readOutputEntries(ownership['files']));
    _createdOutputDirectories.addAll(
      _readOutputEntries(ownership['directories']),
    );
  }

  // 使用相对路径记录产物，存储迁移时只需更新漫画目录。
  static Iterable<String> _readOutputEntries(Object? entries) => entries is List
      ? entries.whereType<String>().where(_isOutputEntry)
      : const [];

  static bool _isOutputEntry(String relative) => relative
      .split('/')
      .every(
        (part) =>
            part.isNotEmpty &&
            part != '.' &&
            part != '..' &&
            !part.contains('\\') &&
            !part.contains('\u0000') &&
            (!Platform.isWindows ||
                (!part.contains(':') &&
                    !part.endsWith('.') &&
                    !part.endsWith(' '))),
      );

  String _relativeOutputEntry(String target) {
    final relative = p.split(p.relative(target, from: path!)).join('/');
    if (!_isOutputEntry(relative)) {
      throw FileSystemException('Invalid download output path', target);
    }
    return relative;
  }

  static FileSystemEntityType _entryType(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false);

  static String? _findOutputEntry(
    String output,
    String relative, {
    String? checkedParent,
  }) {
    final parts = relative.split('/');
    var parent = output;
    for (var index = 0; index < parts.length - 1; index++) {
      parent = FilePath.join(parent, parts[index]);
      if (parent != checkedParent &&
          _entryType(parent) != FileSystemEntityType.directory) {
        return null;
      }
    }
    return FilePath.join(parent, parts.last);
  }

  bool _ensureOutputDirectory(
    Directory directory, {
    bool verifyCreation = false,
  }) {
    final type = _entryType(directory.path);
    if (type == FileSystemEntityType.directory) return false;
    if (type != FileSystemEntityType.notFound) {
      throw FileSystemException('Invalid download directory', directory.path);
    }
    final relative = p.equals(directory.path, path!)
        ? null
        : _relativeOutputEntry(directory.path);
    directory.createSync();
    if (relative != null) _createdOutputDirectories.add(relative);
    if (verifyCreation &&
        _entryType(directory.path) != FileSystemEntityType.directory) {
      throw FileSystemException('Invalid download directory', directory.path);
    }
    return relative != null;
  }

  Future<void> _writeOutputFile(
    File file,
    Future<void> Function() write,
    bool Function() isActive, {
    String? checkedSafParent,
  }) async {
    if (!isActive()) throw const DownloadCancelled();
    final output = path!;
    final relative = _relativeOutputEntry(file.path);
    if ((output != checkedSafParent &&
            _entryType(output) != FileSystemEntityType.directory) ||
        _findOutputEntry(output, relative, checkedParent: checkedSafParent) ==
            null) {
      throw FileSystemException('Invalid download directory', file.parent.path);
    }
    final FileSystemEntityType type;
    if (checkedSafParent != null && file is AndroidFile) {
      // 刷新写入句柄本身，避免再为同一路径创建一个仅用于检查类型的文件对象。
      type = file.existsSync()
          ? file.statSync().type
          : FileSystemEntityType.notFound;
    } else {
      type = _entryType(file.path);
    }
    if (type == FileSystemEntityType.file) {
      if (!_createdOutputFiles.contains(relative)) return;
    } else if (type == FileSystemEntityType.notFound) {
      file.createSync(exclusive: true);
      _createdOutputFiles.add(relative);
      // 先记录实际创建的文件，再写入数据，避免重启后丢失归属。
      await LocalManager().saveCurrentDownloadingTasks();
      if (!isActive()) throw const DownloadCancelled();
    } else {
      throw FileSystemException('Invalid download file', file.path);
    }
    await write();
  }

  Future<void> _cleanOutput(String output) async {
    if (_keepsOutput || _entryType(output) != FileSystemEntityType.directory) {
      return;
    }
    for (final relative in _createdOutputFiles) {
      final target = _findOutputEntry(output, relative);
      if (target != null && _entryType(target) == FileSystemEntityType.file) {
        await File(target).delete();
      }
    }
    final directories = _createdOutputDirectories.toList()
      ..sort((a, b) => b.compareTo(a));
    for (final relative in directories) {
      final target = _findOutputEntry(output, relative);
      if (target != null &&
          _entryType(target) == FileSystemEntityType.directory) {
        final directory = Directory(target);
        if (directory.listSync(followLinks: false).isEmpty) {
          await directory.delete();
        }
      }
    }
    if (_createdOutputDirectory) {
      final directory = Directory(output);
      if (directory.listSync(followLinks: false).isEmpty) {
        await directory.delete();
      }
    }
  }

  Future<void> _completeDownload(bool Function() isActive) async {
    _publishingOutput = true;
    try {
      // 入库前落盘，避免库记录先被移除时，旧任务恢复后再清理已发布文件。
      await LocalManager().saveCurrentDownloadingTasks();
      if (isActive()) await LocalManager().completeTask(this);
    } finally {
      _publishingOutput = false;
    }
  }

  void relocateOutput(String source, String destination) {
    final output = path;
    if (output != null && p.isWithin(source, output)) {
      path = p.join(destination, p.relative(output, from: source));
    }
  }

  /// convert current state to json, which can be used to restore the task
  Map<String, dynamic> toJson();

  LocalComic toLocalComic();

  String get id;

  ComicType get comicType;

  static DownloadTask? fromJson(Map<String, dynamic> json) {
    switch (json["type"]) {
      case "ImagesDownloadTask":
        return ImagesDownloadTask.fromJson(json);
      case "ArchiveDownloadTask":
        return ArchiveDownloadTask.fromJson(json);
      case "CloudOriginalDownloadTask":
        return CloudOriginalDownloadTask.fromJson(json);
      default:
        return null;
    }
  }

  @override
  bool operator ==(Object other) {
    return other is DownloadTask &&
        other.id == id &&
        other.comicType == comicType;
  }

  @override
  int get hashCode => Object.hash(id, comicType);
}

typedef _RepairCompletion = ({
  int createdAt,
  Map<String, int> pageCounts,
  Map<String, int> pageLengths,
  Map<String, List<int>> missingPages,
});

typedef DownloadFailureTarget = (String chapter, int? page);

class ImagesDownloadTask extends DownloadTask with _TransferSpeedMixin {
  final ComicSource source;

  final String comicId;

  /// comic details. If null, the comic details will be fetched from the source.
  ComicDetails? comic;

  /// chapters to download. If null, all chapters will be downloaded.
  List<String>? _requestedChapters;
  List<String>? get chapters => _requestedChapters;
  bool _hasAppendedChapters = false;

  bool get canAppendChapters =>
      !_cancelled &&
      !_repairExisting &&
      !_awaitingMissingPages &&
      chapters?.isNotEmpty == true &&
      comic?.chapters?.isPending == false &&
      comic!.chapters!.ids.take(2).length == 2;

  bool get isPublishing => _publishingOutput;

  Future<int> appendChapters(
    ComicDetails details,
    List<String> selected,
  ) async {
    final manager = LocalManager();
    final catalog = details.chapters;
    if (!canAppendChapters ||
        isPublishing ||
        details.sourceKey != source.key ||
        details.id != id ||
        catalog == null ||
        catalog.isPending ||
        !identical(manager.downloadFor(id, comicType), this)) {
      return 0;
    }
    final saved = manager.find(id, comicType);
    if (saved != null &&
        (!saved.hasChapters ||
            saved.cloudOriginal != null ||
            saved.originalFileName != null ||
            saved.isVolumeWork)) {
      return 0;
    }
    final queued = chapters!.toSet();
    final available = catalog.ids.toSet();
    if (!available.containsAll(queued)) return 0;
    final wanted = selected.toSet()
      ..removeAll(queued)
      ..removeAll(saved?.downloadedChapters ?? const [])
      ..removeAll(saved?.incompleteChapters.keys ?? const []);
    final additions = available.where(wanted.contains).toList();
    if (additions.isEmpty) return 0;

    // 未启动的任务还没有运行目录。保留原队列顺序，避免前插章节改变当前页归属。
    if (_chapterIds.isEmpty) _prepareChapterLists();
    comic = details;
    _hasAppendedChapters = true;
    _requestedChapters = [..._chapterIds, ...additions];
    _prepareChapterLists();
    notifyListeners();
    await manager.saveCurrentDownloadingTasks();
    return additions.length;
  }

  @override
  String get id => comicId;

  @override
  ComicType get comicType => ComicType(source.key.hashCode);

  String? comicTitle;

  ImagesDownloadTask({
    required this.source,
    required this.comicId,
    this.comic,
    List<String>? chapters,
    this.comicTitle,
    bool? skipUnavailableImages,
  }) : _requestedChapters = chapters,
       skipUnavailableImages =
           skipUnavailableImages ??
           appdata.settings['skipUnavailableDownloadImages'] == true;

  @override
  Future<void> get pendingCleanup =>
      _cancellation ?? _resumeFuture ?? Future.value();

  Future<void>? _cancellation;
  CancelToken? _epubCatalogToken;
  bool _cancelled = false;
  bool _awaitingMissingPages = false;
  bool _repairExisting = false;
  _RepairCompletion? _repairCompletion;
  bool _publishOnly = false;
  static const _repairMismatch =
      'The chapter page list changed. Download this chapter again instead of repairing it.';
  @override
  bool get isAwaitingMissingPages => _awaitingMissingPages;

  @override
  void relocateOutput(String source, String destination) {
    super.relocateOutput(source, destination);
    if (_cover?.startsWith('file://') == true &&
        p.isWithin(source, _cover!.substring(7))) {
      _cover =
          'file://${p.join(destination, p.relative(_cover!.substring(7), from: source))}';
    }
  }

  factory ImagesDownloadTask.repair(LocalComic local) {
    final source = ComicSource.fromIntKey(local.comicType.value);
    if (source == null) throw 'Comic source is unavailable'.tl;
    return ImagesDownloadTask(
        source: source,
        comicId: local.id,
        chapters: local.chapters == null
            ? null
            : local.incompleteChapters.keys.toList(),
        comicTitle: local.title,
      )
      ..path = local.baseDir
      .._cover = 'file://${local.coverFile.path}'
      .._keepDownloadedFiles = true
      .._repairExisting = true;
  }

  bool skipUnavailableImages;
  final _missingImages = <String, Set<int>>{};
  // 未选中的补页章节无需重新拉图集，仍保留原页数供重启和落盘核验。
  final _repairCounts = <String, int>{};
  final _failures = <DownloadFailureTarget, DownloadFailureReason>{};
  Set<DownloadFailureTarget>? _retryOnly;
  Set<DownloadFailureTarget>? _interruptedRetry;

  Map<DownloadFailureTarget, String> get failureDetails => {
    for (final entry in _missingImages.entries)
      for (final page in entry.value)
        (entry.key, page): DownloadFailureReason.image.label.tl,
    for (final entry in _failures.entries) entry.key: entry.value.label.tl,
  };

  bool get canRetryFailures =>
      isPaused &&
      !_cancelled &&
      _retryOnly == null &&
      (_failures.isNotEmpty || _missingImages.isNotEmpty);

  Future<void> retryFailures({String? chapter, int? page}) async {
    final manager = LocalManager();
    if (!canRetryFailures ||
        (page != null && chapter == null) ||
        !manager.downloadingTasks.any((task) => identical(task, this))) {
      return;
    }
    final targets = failureDetails.keys
        .where(
          (target) =>
              (chapter == null || chapter == target.$1) &&
              (page == null || page == target.$2),
        )
        .toSet();
    if (targets.isEmpty) return;
    _retryOnly = targets;
    await manager.resumeTask(this);
  }

  int get missingImageCount =>
      _missingImages.values.fold(0, (count, pages) => count + pages.length);
  DownloadRetry? _retry;
  int _generation = 0;
  bool _isCurrentRun(int generation) => _isRunning && generation == _generation;
  @override
  bool get isWaitingToRetry => _isRunning && (_retry?.isWaiting ?? false);
  @override
  void retryNow() {
    if (_isRunning) _retry?.wake();
  }

  Future<void> updateSkipUnavailableImages(bool value) async {
    skipUnavailableImages = value;
    notifyListeners();
    await LocalManager().saveCurrentDownloadingTasks();
  }

  String get _progressMessage {
    final missing = missingImageCount;
    if (!hasKnownTotalPageCount) {
      final downloaded = '${'Downloaded'.tl} $_downloadedCount';
      return missing == 0
          ? downloaded
          : '$downloaded\n${'Incomplete: @a missing pages'.tlParams({'a': missing})}';
    }
    return missing == 0
        ? '$_downloadedCount/$_totalCount'
        : 'Downloaded @a/@b; missing @c images'.tlParams({
            'a': _downloadedCount,
            'b': _totalCount,
            'c': missing,
          });
  }

  @override
  bool get _keepsOutput {
    if (super._keepsOutput) return true;
    final output = path;
    if (output == null) return false;
    final local = LocalManager().find(id, comicType);
    return local != null &&
        local.isIncomplete &&
        p.equals(local.baseDir, output);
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
      stopped: _resumeFuture,
      cleanOutput: _cleanOutput,
    );
  }

  @override
  String? get cover => _cover ?? comic?.cover;

  @override
  String get message => _awaitingMissingPages
      ? '${'Waiting for missing pages'.tl}\n$_progressMessage'
      : isWaitingToRetry
      ? 'Connection interrupted. Waiting to retry...'.tl
      : _errorMessage ?? _message ?? _progressMessage;

  @override
  void pause() {
    if (isPausedByUser) _retryOnly = null;
    if (isPaused) {
      stopRecorder();
      return;
    }
    _isRunning = false;
    _message = "Paused".tl;
    _currentSpeed = 0;
    _retry?.cancel();
    _generation++;
    _epubCatalogToken?.cancel();
    _chapterListWait?.complete();
    _chapterListWait = null;
    for (var entry in tasks.entries) {
      if (!entry.value.isComplete) {
        entry.value.cancel();
      }
    }
    stopRecorder();
    notifyListeners();
  }

  @override
  double get progress =>
      hasKnownTotalPageCount ? _downloadedCount / _totalCount : 0;

  int? _pageCount(String chapter) =>
      _images[chapter]?.length ?? _repairCounts[chapter];

  bool get hasKnownTotalPageCount =>
      _chapterIds.isNotEmpty &&
      (_images.length == _chapterIds.length ||
          _repairCounts.isNotEmpty &&
              _chapterIds.every((chapter) => _pageCount(chapter) != null));

  ({int number, int total, int? downloadedPages, int? pages})?
  get chapterProgress {
    final chapter = _chapterIds.elementAtOrNull(_chapter);
    if (chapter == null) return null;
    return (
      number: _chapter + 1,
      total: _chapterIds.length,
      downloadedPages: _chapterDownloadedCount,
      pages: _pageCount(chapter),
    );
  }

  bool _isRunning = false;

  String? _message = "Fetching comic info...".tl;

  String? _cover;

  static const _chapterPrefetchWindow = 2;
  final _images = <String, List<String>>{};
  List<String> _chapterIds = const [];
  Future<void>? _chapterListRequest;
  Completer<void>? _chapterListWait;

  // 归属落盘时记录预期长度，以便恢复时区分已写完的页面和残留半文件。
  final _pendingPageWrites = <String, int>{};

  /// Downloaded image count
  int _downloadedCount = 0;

  // 仅统计已经取得的图集，全部就绪前不把已知页数当作整本总页数。
  int _totalCount = 0;
  int? _chapterDownloadedCount;
  int _chapter = 0;

  var tasks = <int, _ImageDownloadWrapper>{};

  int get _maxConcurrentTasks =>
      (appdata.settings["downloadThreads"] as num).toInt();

  Future<void>? _resumeFuture;

  @visibleForTesting
  Future<void>? get debugResumeFuture => _resumeFuture;

  Future<Res<T>> _runDownloadStepWithRetry<T>(
    Future<T> Function() task, {
    bool cover = false,
  }) async {
    try {
      return Res(await _retry!.run(task, retryUnknown: true));
    } catch (error) {
      if (cover) {
        if (!isDownloadCancellation(error)) {
          Log.error('Download cover', imageFailureSummary(error));
        }
        return Res.error(
          DownloadFailureReason.classify(
            error,
            fallback: DownloadFailureReason.image,
          ).label.tl,
        );
      }
      return Res.error(error.toString());
    }
  }

  @override
  void resume() {
    if (_isRunning ||
        _cancelled ||
        LocalComicStorageGuard.instance.isExclusive) {
      return;
    }
    final previous = _resumeFuture;
    final transition = LocalManager().downloadTransition;
    final generation = ++_generation;
    final retryOnly = _retryOnly ?? _interruptedRetry;
    _retryOnly = null;
    _interruptedRetry = retryOnly;
    _isRunning = true;
    if (_awaitingMissingPages) {
      _repairExisting = true;
      _awaitingMissingPages = false;
      // 有发布凭据时，先按原范围核对磁盘和书库，再缩小补页范围。
      if (_repairCompletion == null) {
        _requestedChapters = _missingImages.keys.toList();
        _prepareChapterLists();
        _resetChapterProgress();
      }
    }
    _errorMessage = null;
    _message = 'Resuming...'.tl;
    notifyListeners();
    _resumeFuture = () async {
      try {
        await previous;
        await transition;
        if (!_isCurrentRun(generation)) return;
        if (!LocalManager().mayRunDownloadTask(this)) {
          _isRunning = false;
          notifyListeners();
          return;
        }
        _retry = DownloadRetry(
          isActive: () => _isCurrentRun(generation),
          onWaitingChanged: notifyListeners,
        );
        await _download(generation, retryOnly);
      } catch (error) {
        if (_isCurrentRun(generation)) {
          Log.error('Download', imageFailureSummary(error));
          _setError('Error: $error');
        }
      } finally {
        if (generation == _generation) _interruptedRetry = null;
        _retry?.cancel();
        final active = tasks.values.toList();
        for (final task in active) {
          if (!task.isComplete) task.cancel();
        }
        await Future.wait(active.map((task) => task.wait()));
        stopRecorder();
      }
    }();
  }

  void _prepareChapterLists() {
    final catalog = comic?.chapters;
    final selected = chapters?.toSet();
    final ordered = comic == null
        ? const <String>{}
        : catalog == null
        ? const {''}
        : _hasAppendedChapters && selected != null
        ? (selected..retainAll(catalog.ids))
        : {
            for (final chapter in catalog.ids)
              if (selected == null || selected.contains(chapter)) chapter,
          };
    _chapterIds = ordered.toList(growable: false);
    _images.removeWhere((chapter, _) => !ordered.contains(chapter));
    _missingImages.removeWhere((chapter, _) => !ordered.contains(chapter));
    _repairCounts.removeWhere((chapter, _) => !ordered.contains(chapter));
    _failures.removeWhere((target, _) => !ordered.contains(target.$1));
    _updateTotalCount();
  }

  void _updateTotalCount() {
    _totalCount = _chapterIds.fold<int>(
      0,
      (sum, id) => sum + (_pageCount(id) ?? 0),
    );
  }

  void _resetChapterProgress() {
    _downloadedCount = 0;
    _chapter = 0;
    _chapterDownloadedCount = null;
  }

  LocalComic _validateDownloadOutput(LocalComic? local) {
    final current = comic;
    if (current == null ||
        local == null ||
        path == null ||
        !p.equals(path!, local.baseDir) ||
        local.hasChapters != (current.chapters != null) ||
        local.cloudOriginal != null ||
        local.isVolumeWork ||
        local.originalFileName != null) {
      throw _repairMismatch.tl;
    }
    return local;
  }

  LocalComic _validateRepairTarget(LocalComic? existing) {
    final local = _validateDownloadOutput(existing);
    final requested = chapters?.toSet() ?? const {''};
    final localChapters = local.chapters?.ids.toSet() ?? const {''};
    if (_chapterIds.isEmpty ||
        _chapterIds.length != requested.length ||
        !_chapterIds.every(requested.contains) ||
        !localChapters.containsAll(requested)) {
      throw _repairMismatch.tl;
    }
    if (_repairCompletion case final completed?
        when completed.createdAt != local.createdAt.millisecondsSinceEpoch) {
      throw _repairMismatch.tl;
    }
    return local;
  }

  Map<String, IncompleteChapter> _targetRepairs(LocalComic local) {
    return {
      for (final chapter in _chapterIds)
        chapter:
            local.incompleteChapters[chapter] ?? (throw _repairMismatch.tl),
    };
  }

  Map<String, String?> _chapterDirectories(LocalComic? local) {
    final catalog = comic!.chapters;
    if (catalog == null) return {'': null};
    final names = <String, String>{};
    final owners = <String, String>{};
    String key(String name) => Platform.isWindows ? name.toLowerCase() : name;
    Never rejectConflict(String owner, String chapter, String name) =>
        throw FileSystemException(
          'Download chapters "$owner" and "$chapter" use the same directory',
          name,
        );

    final output = path ?? local?.baseDir;
    final indexed = <String>{
      if (local != null &&
          output != null &&
          p.equals(local.baseDir, output)) ...[
        ...local.downloadedChapters,
        ...local.incompleteChapters.keys,
      ],
    };
    final aliases = <String, Set<String>>{};
    for (final chapter in {
      ...catalog.ids,
      ...?local?.chapters?.ids,
      ...indexed,
    }) {
      final name = LocalManager.getChapterDirectoryName(chapter);
      (aliases[key(name)] ??= {}).add(chapter);
    }
    final ownedFolders = {
      ..._createdOutputDirectories.map(key),
      for (final file in _createdOutputFiles)
        if (file.contains('/')) key(file.split('/').first),
    };

    for (final chapter in _chapterIds) {
      final name = LocalManager.getChapterDirectoryName(chapter);
      if (!DownloadTask._isOutputEntry(name)) {
        throw FileSystemException('Invalid download chapter directory', name);
      }
      final folderKey = key(name);
      final owner = owners.putIfAbsent(folderKey, () => chapter);
      if (owner != chapter) rejectConflict(owner, chapter, name);
      final otherChapters = aliases[folderKey]!.where((id) => id != chapter);
      if (otherChapters.where(indexed.contains).firstOrNull
          case final existing?) {
        rejectConflict(existing, chapter, name);
      }

      if (output != null) {
        final directory = FilePath.join(output, name);
        final type = DownloadTask._entryType(directory);
        if (type == FileSystemEntityType.directory &&
            !indexed.contains(chapter) &&
            !ownedFolders.contains(folderKey)) {
          if (otherChapters.firstOrNull case final other?) {
            rejectConflict(other, chapter, directory);
          }
          throw FileSystemException(
            'Download chapter directory has no known owner',
            directory,
          );
        } else if (type != FileSystemEntityType.directory &&
            type != FileSystemEntityType.notFound) {
          throw FileSystemException(
            'Invalid download chapter directory',
            directory,
          );
        }
      }
      names[chapter] = name;
    }
    return names;
  }

  Future<void> _fetchChapterList(
    String chapter,
    int generation,
    int? expectedPageCount,
  ) async {
    if (!_isCurrentRun(generation)) throw const DownloadCancelled();
    final result = await source.loadComicPages!(
      comicId,
      comic!.chapters == null ? null : chapter,
    );
    if (!_isCurrentRun(generation)) throw const DownloadCancelled();
    if (result.error) throw result.errorMessage!;
    final pages = result.data;
    if (expectedPageCount != null && pages.length != expectedPageCount) {
      throw StateError(_repairMismatch.tl);
    }
    if (pages.isEmpty) {
      throw StateError('Comic source returned no chapter images.'.tl);
    }
    _totalCount += pages.length - (_pageCount(chapter) ?? 0);
    _images[chapter] = pages;
    notifyListeners();
    if (expectedPageCount == null) {
      await LocalManager().saveCurrentDownloadingTasks();
    }
  }

  Future<void> _ensureChapterList(
    String chapter,
    int generation, {
    int? prefetchAtChapter,
    int? expectedPageCount,
  }) async {
    while (_isCurrentRun(generation) &&
        (prefetchAtChapter == null || _chapter == prefetchAtChapter)) {
      if (_images.containsKey(chapter)) return;
      if (_chapterListRequest case final pending?) {
        try {
          await pending;
        } catch (_) {
          // 预取失败或结果已过期，由本次请求重新加载。
        }
        continue;
      }
      // 源接口不能中止在途请求。代次作废后也继续占用单飞槽，直到源返回。
      final request = _chapterListRequest = Future<void>.microtask(
        () => _fetchChapterList(chapter, generation, expectedPageCount),
      );
      try {
        await request;
      } finally {
        _chapterListRequest = null;
      }
      return;
    }
    throw const DownloadCancelled();
  }

  Future<void> _loadCurrentChapterList(
    int generation, {
    int? expectedPageCount,
  }) async {
    final chapter = _chapterIds[_chapter];
    if (_images.containsKey(chapter)) {
      _failures.remove((chapter, null));
      return;
    }
    _message = comic!.chapters == null
        ? 'Fetching image list...'.tl
        : 'Fetching image list (@a/@b)...'.tlParams({
            'a': _chapter + 1,
            'b': _chapterIds.length,
          });
    notifyListeners();
    final stopped = _chapterListWait = Completer<void>();
    try {
      await Future.any([
        _retry!.run(
          () => _ensureChapterList(
            chapter,
            generation,
            expectedPageCount: expectedPageCount,
          ),
          retryUnknown: true,
        ),
        stopped.future,
      ]);
      if (_isCurrentRun(generation)) _failures.remove((chapter, null));
    } catch (error) {
      if (_isCurrentRun(generation)) {
        final reason = DownloadFailureReason.classify(
          error,
          fallback: DownloadFailureReason.chapter,
        );
        _failures[(chapter, null)] = reason;
        final text = DownloadTask._safeErrorText(error.toString());
        _setError(
          text == DownloadFailureReason.task.label.tl ? reason.label.tl : text,
        );
        return;
      }
      rethrow;
    } finally {
      if (identical(_chapterListWait, stopped)) _chapterListWait = null;
    }
  }

  Future<void> _prefetchChapterLists(int current, int generation) async {
    final end = math.min(
      _chapterIds.length,
      current + _chapterPrefetchWindow + 1,
    );
    for (var next = current + 1; next < end; next++) {
      try {
        await _ensureChapterList(
          _chapterIds[next],
          generation,
          prefetchAtChapter: current,
        );
      } catch (_) {
        // 预取是提前准备，进入该章时再按正常策略重试并显示错误。
        return;
      }
    }
  }

  Future<Map<String, Set<int>>?> _scanDiskPages(
    Map<String, ({String? directoryName, int pageCount})> chapters,
    int generation, {
    bool cleanIncompleteFiles = true,
    Map<String, int>? pageLengths,
  }) => scanDownloadedPages(
    path!,
    chapters,
    isCurrentRun: () => _isCurrentRun(generation),
    cleanIncompleteFiles: cleanIncompleteFiles,
    onPageLength: pageLengths == null
        ? null
        : (path, length) => pageLengths[_relativeOutputEntry(path)] = length,
    pendingWriteLength: (filePath) {
      if (_pendingPageWrites.isEmpty) return null;
      final name = _relativeOutputEntry(filePath);
      return _createdOutputFiles.contains(name)
          ? _pendingPageWrites[name]
          : null;
    },
  );

  void _applyDiskPages(
    Map<String, Set<int>> present,
    Map<String, IncompleteChapter> repair,
  ) {
    _downloadedCount = present.values.fold(
      0,
      (count, pages) => count + pages.length,
    );
    _missingImages.removeWhere((chapter, missing) {
      final pages = present[chapter];
      if (pages == null) return false;
      final total = _images[chapter]?.length ?? repair[chapter]!.pageCount;
      missing.removeWhere((index) => index >= total || pages.contains(index));
      return missing.isEmpty;
    });
    _failures.removeWhere(
      (target, _) =>
          target.$2 != null && present[target.$1]?.contains(target.$2) == true,
    );
  }

  Future<bool> _downloadChapterPages(
    String chapter,
    String? directoryName,
    Set<int> present,
    int generation,
    Set<DownloadFailureTarget>? retryOnly,
  ) async {
    final images = _images[chapter]!;
    final pending = [
      for (var index = 0; index < images.length; index++)
        if (!present.contains(index) &&
            (retryOnly == null || retryOnly.contains((chapter, index))))
          index,
    ];
    if (pending.isEmpty) return _isCurrentRun(generation);
    final saveTo = Directory(
      directoryName == null ? path! : FilePath.join(path!, directoryName),
    );
    var next = 0;
    bool mustStop(_ImageDownloadWrapper task) =>
        !skipUnavailableImages || !task.canSkip;

    void schedule() {
      if (!_isCurrentRun(generation)) return;
      var active = 0;
      for (final task in tasks.values) {
        // 前一页还在保存进度时，后面的页可能已失败。停止补位，仍按页序回收。
        if (task.error != null) {
          if (mustStop(task)) return;
        } else if (!task.isComplete) {
          active++;
        }
      }
      while (next < pending.length && active < _maxConcurrentTasks) {
        final index = pending[next++];
        final task = tasks[index] = _ImageDownloadWrapper(
          this,
          generation,
          chapter,
          images[index],
          saveTo,
          index,
        );
        active++;
        task.wait().then((finished) {
          if (finished.isComplete) schedule();
        });
      }
    }

    for (final index in pending) {
      if (!_isCurrentRun(generation)) return false;
      schedule();
      final task = tasks[index]!;
      await task.wait();
      if (!_isCurrentRun(generation)) return false;
      tasks.remove(index);
      if (task.error != null) {
        if (mustStop(task)) {
          final reason =
              _failures[(chapter, index)] ?? DownloadFailureReason.image;
          _setError(reason.label.tl);
          return false;
        }
        (_missingImages[chapter] ??= {}).add(index);
      } else {
        _failures.remove((chapter, index));
        final missing = _missingImages[chapter];
        missing?.remove(index);
        if (missing?.isEmpty == true) _missingImages.remove(chapter);
        _downloadedCount++;
        present.add(index);
        _chapterDownloadedCount = present.length;
      }
      notifyListeners();
      await LocalManager().saveCurrentDownloadingTasks();
    }
    return _isCurrentRun(generation);
  }

  Future<void> _retainIncomplete(
    LocalManager manager,
    int generation, {
    required bool alreadyPublished,
  }) async {
    final publishOnly = _publishOnly;
    _isRunning = false;
    _awaitingMissingPages = true;
    _interruptedRetry = null;
    _publishOnly = false;
    try {
      await manager.retainIncompleteTask(
        this,
        alreadyPublished: alreadyPublished,
      );
    } catch (error, stack) {
      if (generation != _generation) return;
      _awaitingMissingPages = false;
      _publishOnly = publishOnly;
      Log.error('Download checkpoint', error, stack);
      _setError('Error: $error');
      return;
    }
    notifyListeners();
  }

  bool _matchesPublishedPages(
    LocalComic current,
    Map<String, List<int>> missingPages,
    Map<String, int> pageCounts,
  ) => _chapterIds.every((chapter) {
    final missing = missingPages[chapter];
    final stored = current.incompleteChapters[chapter];
    if (missing == null) {
      return stored == null &&
          (!current.hasChapters ||
              current.downloadedChapters.contains(chapter));
    }
    return stored != null &&
        stored.pageCount == pageCounts[chapter] &&
        listEquals(stored.missing, missing);
  });

  Future<bool> _recoverRepairCompletion(
    LocalManager manager,
    int generation,
    Set<DownloadFailureTarget>? retryOnly,
  ) async {
    final completed = _repairCompletion;
    if (completed == null) return false;
    final local = _validateRepairTarget(manager.find(id, comicType));
    if (completed.pageCounts.length != _chapterIds.length ||
        !_chapterIds.every(completed.pageCounts.containsKey)) {
      throw _repairMismatch.tl;
    }

    final names = _chapterDirectories(local);
    final chapters = {
      for (final chapter in _chapterIds)
        chapter: (
          directoryName: names[chapter],
          pageCount: completed.pageCounts[chapter]!,
        ),
    };
    final lengths = <String, int>{};
    final pages = await _scanDiskPages(
      chapters,
      generation,
      cleanIncompleteFiles: false,
      pageLengths: lengths,
    );
    if (pages == null || !_isCurrentRun(generation)) return true;
    if (!mapEquals(lengths, completed.pageLengths) ||
        _chapterIds.any((chapter) {
          final present = pages[chapter]!;
          final missing = completed.missingPages[chapter] ?? const <int>[];
          return present.length + missing.length !=
                  completed.pageCounts[chapter] ||
              missing.any(present.contains);
        })) {
      throw FileSystemException(
        'Downloaded pages are missing from storage',
        path,
      );
    }
    // 文件复核期间库记录可能已变更，按当前记录判断写库是否已完成。
    final current = _validateRepairTarget(manager.find(id, comicType));
    var published = _matchesPublishedPages(
      current,
      completed.missingPages,
      completed.pageCounts,
    );
    if (!published &&
        _chapterIds.any(
          (chapter) =>
              current.incompleteChapters[chapter]?.pageCount !=
              completed.pageCounts[chapter],
        )) {
      throw _repairMismatch.tl;
    }
    if (_publishOnly && completed.missingPages.isNotEmpty) {
      // 上次只请求了部分缺页，崩溃恢复只能补做已验证的发布，不能续拉其他章。
      if (retryOnly == null) {
        await _retainIncomplete(
          manager,
          generation,
          alreadyPublished: published,
        );
        return true;
      }
      if (!published) {
        await manager.publishDownloadedTask(this);
        if (!_isCurrentRun(generation)) return true;
        published = true;
      }
      _publishOnly = false;
    }
    if (published) {
      if (completed.missingPages.isEmpty) {
        await manager.dequeueCompletedTask(this);
        if (_isCurrentRun(generation)) _isRunning = false;
        return true;
      }
      _requestedChapters = completed.missingPages.keys.toList();
      _prepareChapterLists();
      _resetChapterProgress();
    }
    _repairCompletion = null;
    return false;
  }

  Future<void> _download(
    int generation,
    Set<DownloadFailureTarget>? retryOnly,
  ) async {
    _message = "Resuming...".tl;
    _isRunning = true;
    notifyListeners();
    runRecorder();

    final manager = LocalManager();
    final selectedChapters = retryOnly?.map((target) => target.$1).toSet();
    if (_repairExisting &&
        await _recoverRepairCompletion(manager, generation, retryOnly)) {
      return;
    }
    var candidate = comic;
    if (candidate == null || _repairExisting) {
      final loadComicInfo = source.loadComicInfo;
      if (loadComicInfo == null) throw 'Comic source is unavailable'.tl;
      _message = "Fetching comic info...".tl;
      notifyListeners();
      var res = await _runDownloadStepWithRetry(() async {
        var r = await loadComicInfo(comicId);
        if (r.error) {
          throw r.errorMessage!;
        } else {
          return r.data;
        }
      });
      if (!_isCurrentRun(generation)) {
        return;
      }
      if (res.error) {
        _setError("Error: ${res.errorMessage}");
        return;
      } else {
        candidate = res.data;
      }
    }

    if (!_isCurrentRun(generation)) return;
    // 批量下载和补页可能没有经过选章弹窗，必须用最终目录创建本地章节。
    if (comicFileExtension(comicId) == 'epub' && candidate.maxPage == null) {
      final engine = RemoteLibraryEngines.forSearch(source.key);
      if (engine != null) {
        final token = _epubCatalogToken = CancelToken();
        final resolved = await _runDownloadStepWithRetry(
          () => engine.completeEpubDetails(comicId, cancelToken: token),
        );
        if (!_isCurrentRun(generation) || token.isCancelled) return;
        if (resolved.error) {
          _setError('Error: ${resolved.errorMessage}');
          return;
        }
        candidate = resolved.data;
        if (!_repairExisting &&
            _requestedChapters?.contains(epubStartId) == true) {
          _requestedChapters = null;
        }
      }
    }
    final local =
        _repairExisting ||
            candidate.chapters != null ||
            _supportsOriginalDownload(source.key)
        ? manager.find(id, comicType)
        : null;
    if (local?.cloudOriginal != null) {
      _setError(_downloadFormatConflict.tl);
      return;
    }
    if (_repairExisting) {
      final requested = chapters?.toSet() ?? const {''};
      final available = candidate.chapters?.ids.toSet() ?? const {''};
      if (local == null ||
          local.hasChapters != (candidate.chapters != null) ||
          !available.containsAll(requested)) {
        throw _repairMismatch.tl;
      }
    }
    comic = candidate;
    _prepareChapterLists();
    final repairTarget = _repairExisting ? _validateRepairTarget(local) : null;
    final repair = repairTarget == null
        ? const <String, IncompleteChapter>{}
        : _targetRepairs(repairTarget);
    if (_chapterIds.isEmpty) {
      throw StateError('Comic source returned no chapter images.'.tl);
    }
    final directoryNames = _chapterDirectories(local);
    if (repairTarget != null) {
      // 所有补页目标通过页数预检后，才允许扫描或改写任何一章。
      _images.clear();
      _repairCounts
        ..clear()
        ..addAll(
          repair.map((chapter, record) => MapEntry(chapter, record.pageCount)),
        );
      _updateTotalCount();
      _resetChapterProgress();
      _missingImages
        ..clear()
        ..addEntries(
          repair.entries.map(
            (entry) => MapEntry(entry.key, entry.value.missing.toSet()),
          ),
        );
      for (final (position, chapter) in _chapterIds.indexed) {
        if (selectedChapters != null && !selectedChapters.contains(chapter)) {
          continue;
        }
        _chapter = position;
        await _loadCurrentChapterList(
          generation,
          expectedPageCount: repair[chapter]!.pageCount,
        );
        if (!_isCurrentRun(generation)) return;
      }
      final current = _validateRepairTarget(manager.find(id, comicType));
      if (current.createdAt != repairTarget.createdAt ||
          _chapterIds.any(
            (chapter) =>
                current.incompleteChapters[chapter]?.pageCount !=
                repair[chapter]!.pageCount,
          )) {
        throw _repairMismatch.tl;
      }
    }

    if (path == null) {
      final local = _allocateOutput(comic!.title);
      if (local != null &&
          DownloadTask._entryType(local.coverFile.path) ==
              FileSystemEntityType.file) {
        _cover = 'file://${local.coverFile.path}';
      }
    }
    _ensureOutputDirectory(Directory(path!));

    await LocalManager().saveCurrentDownloadingTasks();
    if (!_isCurrentRun(generation)) return;

    if (_cover == null) {
      _message = "Downloading cover...".tl;
      notifyListeners();
      var res = await _runDownloadStepWithRetry(() async {
        Uint8List? data;
        await for (var progress in ImageDownloader.loadThumbnail(
          comic!.cover,
          source.key,
          null,
          _retry!.cancelSignal,
        )) {
          if (progress.imageBytes != null) {
            data = progress.imageBytes;
          }
        }
        if (!_isCurrentRun(generation)) throw const DownloadCancelled();
        if (data == null) {
          throw "Failed to download cover";
        }
        var fileType = detectFileType(data);
        var file = File(FilePath.join(path!, "cover${fileType.ext}"));
        await _writeOutputFile(
          file,
          () => file.writeAsBytes(data!),
          () => _isCurrentRun(generation),
        );
        return "file://${file.path}";
      }, cover: true);
      if (!_isCurrentRun(generation)) {
        return;
      }
      if (res.error) {
        _setError(res.errorMessage!);
        return;
      } else {
        _cover = res.data;
        notifyListeners();
      }
      await LocalManager().saveCurrentDownloadingTasks();
    }

    if (!_isCurrentRun(generation)) return;
    final chapterPages = <String, ({String? directoryName, int pageCount})>{
      for (final chapter in _chapterIds)
        if ((_images[chapter]?.length ?? repair[chapter]?.pageCount)
            case final int count)
          chapter: (directoryName: directoryNames[chapter], pageCount: count),
    };
    final onDisk = await _scanDiskPages(chapterPages, generation);
    if (onDisk == null || !_isCurrentRun(generation)) return;

    tasks.clear();
    _applyDiskPages(onDisk, repair);
    if (retryOnly == null) _pendingPageWrites.clear();
    final pageLengths = repairTarget == null ? null : <String, int>{};
    var position = 0;
    late Map<String, Set<int>> verified;
    do {
      for (; position < _chapterIds.length; position++) {
        if (!_isCurrentRun(generation)) return;
        final chapter = _chapterIds[position];
        if (selectedChapters != null && !selectedChapters.contains(chapter)) {
          continue;
        }
        if (!directoryNames.containsKey(chapter)) {
          directoryNames.addAll(
            _chapterDirectories(manager.find(id, comicType)),
          );
        }
        _chapter = position;
        _chapterDownloadedCount = onDisk[chapter]?.length;
        await _loadCurrentChapterList(generation);
        if (!_isCurrentRun(generation)) return;

        final imageCount = _images[chapter]!.length;
        final name = directoryNames[chapter];
        var present = onDisk[chapter];
        if (present == null) {
          final spec = chapterPages[chapter] = (
            directoryName: name,
            pageCount: imageCount,
          );
          final scanned = await _scanDiskPages({chapter: spec}, generation);
          if (scanned == null || !_isCurrentRun(generation)) return;
          present = scanned[chapter]!;
          _downloadedCount += present.length;
        }
        _chapterDownloadedCount = present.length;
        _message = null;
        notifyListeners();

        if (repairTarget == null && retryOnly == null) {
          unawaited(_prefetchChapterLists(position, generation));
        }
        if (!await _downloadChapterPages(
          chapter,
          name,
          present,
          generation,
          retryOnly,
        )) {
          return;
        }
      }

      final scanned = await _scanDiskPages(
        chapterPages,
        generation,
        pageLengths: pageLengths,
      );
      if (scanned == null || !_isCurrentRun(generation)) return;
      verified = scanned;
      // 末章落盘核验也可能跨过一次追加，未处理完的章节不能提前入库。
    } while (position < _chapterIds.length);
    _applyDiskPages(verified, repair);
    // 传输结束后仍以实际文件为准，校验未通过的目标必须保留重试入口。
    if (retryOnly != null) {
      for (final target in retryOnly) {
        final (chapter, page) = target;
        if (page != null &&
            verified[chapter]?.contains(page) == false &&
            _missingImages[chapter]?.contains(page) != true) {
          _failures[target] = DownloadFailureReason.storage;
        }
      }
    }
    _chapterDownloadedCount = verified[_chapterIds[_chapter]]?.length;
    if (retryOnly == null) _pendingPageWrites.clear();
    if (!_isCurrentRun(generation)) return;
    final expected = chapterPages.values.fold<int>(
      0,
      (total, spec) => total + spec.pageCount,
    );
    final remainingFailure = _failures.entries
        .where(
          (entry) =>
              entry.key.$2 == null ||
              _missingImages[entry.key.$1]?.contains(entry.key.$2) != true,
        )
        .firstOrNull;
    if (retryOnly != null &&
        (chapterPages.length != _chapterIds.length ||
            _downloadedCount + missingImageCount != expected ||
            (repairTarget == null && remainingFailure != null))) {
      // 分项重试不能擅自下载后续页。保留队列及正常继续入口，交还活跃槽。
      _interruptedRetry = null;
      if (remainingFailure != null) {
        _setError(remainingFailure.value.label.tl);
      } else {
        _isRunning = false;
        isPausedByUser = true;
        _message = 'Paused'.tl;
        notifyListeners();
        manager.downloadTaskStopped(this);
      }
      return;
    }
    if (_downloadedCount + missingImageCount != expected) {
      await LocalManager().saveCurrentDownloadingTasks();
      throw FileSystemException(
        'Downloaded pages are missing from storage',
        path,
      );
    }

    // 首次转待补还没有书库凭据，写库前的快照必须保留原定向范围。
    if (repairTarget != null || missingImageCount == 0) {
      _interruptedRetry = null;
    }
    late final pageCounts = chapterPages.map(
      (id, spec) => MapEntry(id, spec.pageCount),
    );
    late final missingPages = _missingImages.map(
      (chapter, pages) => MapEntry(chapter, pages.toList()..sort()),
    );
    if (repairTarget != null) {
      // 写库前保存本次结果，恢复时核验后出队或仅继续补剩余章节。
      _publishOnly = retryOnly != null && missingImageCount > 0;
      _repairCompletion = (
        createdAt: repairTarget.createdAt.millisecondsSinceEpoch,
        pageCounts: pageCounts,
        pageLengths: pageLengths!,
        missingPages: missingPages,
      );
    }
    if (missingImageCount > 0) {
      _keepDownloadedFiles = true;
      _publishingOutput = true;
      try {
        await manager.saveCurrentDownloadingTasks();
      } finally {
        _publishingOutput = false;
      }
      if (!_isCurrentRun(generation)) return;
      var published = false;
      if (repairTarget == null && retryOnly != null) {
        final current = manager.find(id, comicType);
        if (current != null) {
          // 首次写库后队列可能仍是上一快照，已发布则只交接，不覆盖书库。
          _validateDownloadOutput(current);
          published = _matchesPublishedPages(current, missingPages, pageCounts);
          if (_createdOutputDirectory && !published) throw _repairMismatch.tl;
        }
      }
      await _retainIncomplete(manager, generation, alreadyPublished: published);
      return;
    }
    await _completeDownload(() => _isCurrentRun(generation));
    if (!_isCurrentRun(generation)) return;
    _isRunning = false;
    stopRecorder();
  }

  @override
  void onNextSecond(Timer t) {
    notifyListeners();
    super.onNextSecond(t);
  }

  void _setError(String message) {
    _interruptedRetry = null;
    _isRunning = false;
    _errorMessage = message;
    stopRecorder();
    notifyListeners();
    LocalManager().downloadTaskFailed(this);
  }

  @override
  int get speed => currentSpeed;

  @override
  String get title => comic?.title ?? comicTitle ?? "Loading...";

  @override
  Map<String, dynamic> toJson() {
    return {
      "type": "ImagesDownloadTask",
      "source": source.key,
      "comicId": comicId,
      "comicTitle": comicTitle,
      "comic": comic?.toJson(),
      "chapters": chapters,
      if (_hasAppendedChapters) 'hasAppendedChapters': true,
      "path": path,
      "cover": _cover,
      "images": _images,
      "downloadedCount": _downloadedCount,
      "totalCount": _totalCount,
      "index": _chapterDownloadedCount ?? 0,
      "chapterDownloadedCount": ?_chapterDownloadedCount,
      "chapter": _chapter,
      "skipUnavailableImages": skipUnavailableImages,
      'awaitingMissingPages': _awaitingMissingPages,
      ..._checkpointToJson(),
      'repairExisting': _repairExisting,
      if (_repairCounts.isNotEmpty) 'repairPageCounts': _repairCounts,
      if (_repairCompletion case final completed?)
        'repairCompletion': {
          if (_publishOnly) 'publishOnly': true,
          'createdAt': completed.createdAt,
          'pageCounts': completed.pageCounts,
          'pageLengths': completed.pageLengths,
          'missingPages': completed.missingPages,
        },
      if (_pendingPageWrites.isNotEmpty)
        'pendingPageWrites': _pendingPageWrites,
      "missingImages": {
        for (final entry in _missingImages.entries)
          entry.key: entry.value.toList()..sort(),
      },
      if (_failures.isNotEmpty)
        'failures': [
          for (final entry in _failures.entries)
            {
              'chapter': entry.key.$1,
              'page': entry.key.$2,
              'reason': entry.value.name,
            },
        ],
      if ((_retryOnly ?? _interruptedRetry) case final targets?)
        'retryTargets': [
          for (final target in targets) [target.$1, target.$2],
        ],
    };
  }

  static ImagesDownloadTask? fromJson(Map<String, dynamic> json) {
    if (json["type"] != "ImagesDownloadTask") {
      return null;
    }

    final task =
        ImagesDownloadTask(
            source: ComicSource.find(json["source"])!,
            comicId: json["comicId"],
            comicTitle: json["comicTitle"] as String?,
            comic: json["comic"] == null
                ? null
                : ComicDetails.fromJson(json["comic"]),
            chapters: ListOrNull.from(json["chapters"]),
            skipUnavailableImages: json["skipUnavailableImages"] == true,
          )
          ..path = json["path"]
          .._hasAppendedChapters = json['hasAppendedChapters'] == true
          .._cover = json["cover"]
          .._downloadedCount = json["downloadedCount"] as int? ?? 0
          .._chapterDownloadedCount = json["chapterDownloadedCount"] as int?
          .._chapter = json["chapter"] as int? ?? 0
          .._restoreCheckpoint(json);
    if (json['images'] case final Map images) {
      for (final entry in images.entries) {
        // 旧队列里的空清单需要在恢复时从源重新获取。
        final pages = List<String>.from(entry.value);
        if (pages.isNotEmpty) task._images[entry.key as String] = pages;
      }
    }
    task._prepareChapterLists();
    if (json['repairPageCounts'] case final Map counts
        when json['repairExisting'] == true) {
      for (final chapter in task._chapterIds) {
        if (counts[chapter] case final int count when count > 0) {
          task._repairCounts[chapter] = count;
        }
      }
    }
    task._updateTotalCount();
    if (task._downloadedCount > task._totalCount) task._resetChapterProgress();
    final missing = json['missingImages'];
    if (missing is Map) {
      for (final entry in missing.entries) {
        final count =
            task._images[entry.key]?.length ?? task._repairCounts[entry.key];
        if (count == null || entry.value is! List) continue;
        final indices = (entry.value as List)
            .whereType<int>()
            .where((index) => index >= 0 && index < count)
            .toSet();
        if (indices.isNotEmpty) {
          task._missingImages[entry.key as String] = indices;
        }
      }
    }
    if (json['failures'] case final List failures) {
      for (final item in failures) {
        if (item case {
          'chapter': final String chapter,
          'page': final int? page,
          'reason': final String name,
        }) {
          if (!task._chapterIds.contains(chapter)) continue;
          final count =
              task._images[chapter]?.length ?? task._repairCounts[chapter];
          if (page != null && (page < 0 || count == null || page >= count)) {
            continue;
          }
          final reason = DownloadFailureReason.values.asNameMap()[name];
          if (reason != null) task._failures[(chapter, page)] = reason;
        }
      }
    }
    if (json['retryTargets'] case final List pending) {
      final targets = <DownloadFailureTarget>{};
      for (final item in pending) {
        if (item case [final String chapter, final int? page]) {
          if (task._chapterIds.contains(chapter) &&
              (page == null ||
                  (page >= 0 &&
                      page <
                          (task._images[chapter]?.length ??
                              task._repairCounts[chapter] ??
                              0)))) {
            targets.add((chapter, page));
          }
        }
      }
      if (targets.isNotEmpty) task._interruptedRetry = targets;
    }
    task._awaitingMissingPages =
        json['awaitingMissingPages'] == true && task.missingImageCount > 0;
    if (task._awaitingMissingPages) task._keepDownloadedFiles = true;
    task._repairExisting = json['repairExisting'] == true;
    final completion = json['repairCompletion'];
    if (completion
        case {
          'createdAt': final int createdAt,
          'pageCounts': final Map counts,
          'pageLengths': final Map lengths,
        }
        when counts.isNotEmpty &&
            counts.values.every((value) => value is int && value > 0) &&
            lengths.values.every((value) => value is int && value > 0)) {
      final missing = completion['missingPages'] as Map? ?? const {};
      task._publishOnly =
          completion['publishOnly'] == true && !task._awaitingMissingPages;
      task._repairCompletion = (
        createdAt: createdAt,
        pageCounts: Map<String, int>.from(counts),
        pageLengths: Map<String, int>.from(lengths),
        missingPages: {
          for (final entry in missing.entries)
            entry.key as String: IncompleteChapter(
              pageCount: counts[entry.key] as int,
              missing: List<int>.from(entry.value as List),
            ).missing,
        },
      );
    }
    if (json['pendingPageWrites'] case final Map writes) {
      for (final entry in writes.entries) {
        if (entry case MapEntry(
          key: final String name,
          value: final int size,
        ) when size > 0 && task._createdOutputFiles.contains(name)) {
          task._pendingPageWrites[name] = size;
        }
      }
    }
    return task;
  }

  @override
  bool get isPaused => !_isRunning;

  @override
  LocalComic toLocalComic() {
    final repair = _repairExisting
        ? _validateRepairTarget(LocalManager().find(id, comicType))
        : null;
    if (repair != null &&
        _targetRepairs(repair).entries.any(
          (entry) =>
              _images[entry.key] != null &&
              _images[entry.key]!.length != entry.value.pageCount,
        )) {
      throw _repairMismatch.tl;
    }
    return LocalComic(
      id: repair?.id ?? comic!.id,
      title: repair?.title ?? title,
      subtitle: repair?.subtitle ?? comic!.subTitle ?? '',
      tags:
          repair?.tags ??
          comic!.tags.entries.expand((e) {
            return e.value.map((v) => "${e.key}:$v");
          }).toList(),
      directory: repair?.directory ?? Directory(path!).name,
      chapters: repair == null ? comic!.chapters : repair.chapters,
      cover: repair?.cover ?? File(_cover!.split("file://").last).name,
      comicType: comicType,
      downloadedChapters: comic!.chapters == null
          ? []
          : _chapterIds
                .where((chapter) => !_missingImages.containsKey(chapter))
                .toList(),
      incompleteChapters: {
        for (final entry in _missingImages.entries)
          entry.key: IncompleteChapter(
            pageCount:
                _images[entry.key]?.length ??
                repair!.incompleteChapters[entry.key]!.pageCount,
            missing: entry.value,
          ),
      },
      createdAt: repair?.createdAt ?? DateTime.now(),
      description: repair?.description ?? '',
      bangumiSubjectId: repair?.bangumiSubjectId,
      chapterPageCounts: repair?.chapterPageCounts ?? const {},
    );
  }

  @override
  bool operator ==(Object other) {
    if (other is ImagesDownloadTask) {
      return other.comicId == comicId && other.source.key == source.key;
    }
    return false;
  }

  @override
  int get hashCode => Object.hash(comicId, source.key);
}

class _ImageDownloadWrapper {
  _ImageDownloadWrapper(
    this.task,
    this.generation,
    this.chapter,
    this.image,
    this.saveTo,
    this.index,
  ) {
    _finished = _start().then((_) => this);
  }
  final ImagesDownloadTask task;
  final int generation;
  final String chapter;
  final String image;
  final Directory saveTo;
  final int index;
  bool isComplete = false;
  bool isCancelled = false;
  bool canSkip = false;
  Object? error;
  StreamIterator<ImageDownloadProgress>? _iterator;
  Future<void>? _cancelling;
  late final Future<_ImageDownloadWrapper> _finished;

  void cancel() {
    if (isCancelled) return;
    isCancelled = true;
    _cancelling = _iterator?.cancel();
    _cancelling?.catchError((Object error, StackTrace _) {
      Log.error('Download cancellation', imageFailureSummary(error));
    });
  }

  Future<void> _start() async {
    try {
      await task._retry!.run(_download, retryUnknown: true);
      isComplete = !isCancelled;
    } catch (failure) {
      if (!isCancelled && task._isCurrentRun(generation)) {
        error = failure;
        canSkip = canSkipUnavailableDownloadImage(failure);
        // 后页可能先于队首页失败，暂停时的快照不能等按页序回收才登记。
        if (!isDownloadCancellation(failure)) {
          final reason = DownloadFailureReason.classify(
            failure,
            fallback: DownloadFailureReason.image,
          );
          task._failures[(chapter, index)] = reason;
          Log.error('Download image', imageFailureSummary(failure));
        }
      }
    }
  }

  Future<void> _download() async {
    if (isCancelled) throw const DownloadCancelled();
    var lastBytes = 0;
    String? unsupportedMime;
    String? unsupportedCacheKey;
    final iterator = StreamIterator(
      ImageDownloader.loadComicImageUnwrapped(
        image,
        task.source.key,
        task.comicId,
        chapter,
      ),
    );
    _iterator = iterator;
    try {
      while (await iterator.moveNext()) {
        if (isCancelled) throw const DownloadCancelled();
        final progress = iterator.current;
        task.onData(progress.currentBytes - lastBytes);
        lastBytes = progress.currentBytes;
        final bytes = progress.imageBytes;
        if (bytes == null) continue;
        final fileType = detectFileType(bytes);
        final filename = '$index${fileType.ext}';
        if (!isComicImageFileName(filename)) {
          unsupportedMime = fileType.mime;
          unsupportedCacheKey = progress.diskCacheKey;
          continue;
        }
        final isSaf = saveTo is AndroidDirectory;
        // 本次写入刚确认的父目录可沿用。下一页仍按路径重新确认，避免目录变动后使用旧句柄。
        task._ensureOutputDirectory(saveTo, verifyCreation: isSaf);
        final file = saveTo.joinFile(filename);
        final outputName = task._relativeOutputEntry(file.path);
        task._pendingPageWrites[outputName] = bytes.length;
        await task._writeOutputFile(
          file,
          () => file.writeAsBytes(bytes, flush: true),
          () => !isCancelled,
          checkedSafParent: isSaf ? saveTo.path : null,
        );
        task._pendingPageWrites.remove(outputName);
        if (isCancelled) throw const DownloadCancelled();
        return;
      }
      if (unsupportedMime != null) {
        if (isCancelled || !task._isCurrentRun(generation)) {
          throw const DownloadCancelled();
        }
        if (unsupportedCacheKey != null) {
          try {
            await ImageDownloader.deleteComicImageCache(unsupportedCacheKey);
          } catch (_) {
            Log.warning('Download', '无法清理无效图片缓存');
          }
          if (isCancelled || !task._isCurrentRun(generation)) {
            throw const DownloadCancelled();
          }
        }
        throw UnsupportedDownloadImage(unsupportedMime);
      }
      throw StateError('Failed to download image');
    } finally {
      await (_cancelling ?? iterator.cancel());
      if (identical(_iterator, iterator)) _iterator = null;
    }
  }

  Future<_ImageDownloadWrapper> wait() => _finished;
}

abstract mixin class _TransferSpeedMixin {
  int _bytesSinceLastSecond = 0;

  int _currentSpeed = 0;

  int get currentSpeed => _currentSpeed;

  Timer? timer;

  void onData(int length) {
    if (timer == null) return;
    if (length < 0) {
      return;
    }
    _bytesSinceLastSecond += length;
  }

  void onNextSecond(Timer t) {
    _currentSpeed = _bytesSinceLastSecond;
    _bytesSinceLastSecond = 0;
  }

  void runRecorder() {
    if (timer != null) {
      timer!.cancel();
    }
    _bytesSinceLastSecond = 0;
    timer = Timer.periodic(const Duration(seconds: 1), onNextSecond);
  }

  void stopRecorder() {
    timer?.cancel();
    timer = null;
    _currentSpeed = 0;
    _bytesSinceLastSecond = 0;
  }
}

class ArchiveDownloadTask extends DownloadTask {
  static const _workspacePrefix = 'archive-downloading-';

  final String archiveUrl;

  final ComicDetails comic;

  late ComicSource source;

  /// Download comic by archive url
  ///
  /// Currently only support zip file and comics without chapters
  ArchiveDownloadTask(this.archiveUrl, this.comic) {
    source = ComicSource.find(comic.sourceKey)!;
  }

  FileDownloader? _downloader;

  String _message = "Fetching comic info...".tl;

  DownloadRetry? _retry;
  Future<void>? _resumeFuture;
  Future<void>? _stopping;
  Future<void>? _cancellation;
  String? _workspaceName;
  bool _cancelled = false;
  int _generation = 0;
  bool _isCurrentRun(int generation) => _isRunning && _generation == generation;
  @override
  Future<void> get pendingCleanup =>
      _cancellation ?? _resumeFuture ?? Future.value();
  @override
  bool get isWaitingToRetry => _isRunning && (_retry?.isWaiting ?? false);
  @override
  void retryNow() {
    if (_isRunning) _retry?.wake();
  }

  bool _isRunning = false;

  void _setError(String message) {
    _isRunning = false;
    _errorMessage = message;
    notifyListeners();
    Log.error("Download", message);
    LocalManager().downloadTaskFailed(this);
  }

  @override
  bool get mayDeletePartialOutput =>
      _workspaceName != null || super.mayDeletePartialOutput;

  Directory? get _workspace => _workspaceName == null
      ? null
      : Directory(FilePath.join(App.dataPath, _workspaceName!));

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
      stopped: _resumeFuture ?? _stopping,
      cleanOutput: (output) async {
        try {
          await _cleanOutput(output);
        } finally {
          await _workspace?.deleteIfExists(recursive: true);
        }
      },
    );
  }

  @override
  ComicType get comicType => ComicType(source.key.hashCode);

  @override
  String? get cover => comic.cover;

  @override
  String get id => comic.id;

  @override
  bool get isPaused => !_isRunning;

  @override
  String get message => isWaitingToRetry
      ? 'Connection interrupted. Waiting to retry...'.tl
      : _errorMessage ?? _message;

  int _currentBytes = 0;

  int _expectedBytes = 0;

  int _speed = 0;

  @override
  void pause() {
    _isRunning = false;
    _message = "Paused".tl;
    _generation++;
    _retry?.cancel();
    _stopping = _downloader?.stop();
    notifyListeners();
  }

  @override
  double get progress =>
      _expectedBytes == 0 ? 0 : _currentBytes / _expectedBytes;

  @override
  void resume() {
    if (_isRunning ||
        _cancelled ||
        LocalComicStorageGuard.instance.isExclusive) {
      return;
    }
    final previous = _resumeFuture;
    final transition = LocalManager().downloadTransition;
    final generation = ++_generation;
    _isRunning = true;
    _errorMessage = null;
    notifyListeners();
    _resumeFuture = () async {
      try {
        await previous;
        await transition;
        await _stopping;
        if (!_isCurrentRun(generation)) return;
        if (!LocalManager().mayRunDownloadTask(this)) {
          _isRunning = false;
          notifyListeners();
          return;
        }
        _retry = DownloadRetry(
          isActive: () => _isCurrentRun(generation),
          onWaitingChanged: notifyListeners,
        );
        await _resume(generation);
      } catch (error, stack) {
        if (_isCurrentRun(generation)) {
          Log.error('Download', error, stack);
          _setError('Error: $error');
        }
      } finally {
        _retry?.cancel();
        await _stopping;
      }
    }();
  }

  Future<void> _resume(int generation) async {
    _message = "Downloading...".tl;
    notifyListeners();

    if (!_isCurrentRun(generation)) return;
    if (path == null) _allocateOutput(comic.title);
    _ensureOutputDirectory(Directory(path!));

    final workspace =
        _workspace ?? Directory(App.dataPath).createTempSync(_workspacePrefix);
    _workspaceName = workspace.name;
    if (!workspace.existsSync()) workspace.createSync();

    await LocalManager().saveCurrentDownloadingTasks();
    if (!_isCurrentRun(generation)) return;

    final archiveFile = workspace.joinFile('download.zip');

    Log.info("Download", "Downloading $archiveUrl");

    bool isDownloaded = false;
    try {
      await _retry!.run<void>(() async {
        final downloader = _downloader = FileDownloader(
          archiveUrl,
          archiveFile.path,
        );
        isDownloaded = false;
        try {
          await for (final status in downloader.start()) {
            if (!_isCurrentRun(generation)) throw const DownloadCancelled();
            _currentBytes = status.downloadedBytes;
            _expectedBytes = status.totalBytes;
            _message =
                '${bytesToReadableString(_currentBytes)}/${bytesToReadableString(_expectedBytes)}';
            _speed = status.bytesPerSecond;
            isDownloaded = status.isFinished;
            notifyListeners();
          }
        } catch (_) {
          await downloader.stop();
          rethrow;
        }
      }, retryUnknown: true);
    } catch (error) {
      if (_isCurrentRun(generation)) _setError('Error: $error');
      return;
    }

    if (!_isCurrentRun(generation)) {
      return;
    }

    if (!isDownloaded) {
      _setError("Error: Download failed");
      return;
    }

    final staged = Directory(FilePath.join(workspace.path, 'extracted'));
    try {
      staged.forceCreateSync();
      await CBZ.extractArchive(archiveFile, staged);
      if (!_isCurrentRun(generation)) return;
      await _copyArchiveOutput(staged, Directory(path!), generation);
    } catch (e) {
      if (_isCurrentRun(generation)) _setError("Failed to extract archive: $e");
      return;
    } finally {
      await staged.deleteIgnoreError(recursive: true);
    }

    if (!_isCurrentRun(generation)) return;
    await workspace.deleteIgnoreError(recursive: true);
    if (!_isCurrentRun(generation)) return;
    await _completeDownload(() => _isCurrentRun(generation));
    if (_isCurrentRun(generation)) _isRunning = false;
  }

  Future<void> _copyArchiveOutput(
    Directory source,
    Directory output,
    int generation,
  ) async {
    if (_ensureOutputDirectory(output)) {
      await LocalManager().saveCurrentDownloadingTasks();
    }
    await for (final entry in source.list(followLinks: false)) {
      if (!_isCurrentRun(generation)) return;
      final target = FilePath.join(output.path, entry.name);
      if (entry is Directory) {
        await _copyArchiveOutput(entry, Directory(target), generation);
      } else if (entry is File) {
        final file = File(target);
        await _writeOutputFile(
          file,
          () =>
              file is AndroidFile ? entry.copyMem(target) : entry.copy(target),
          () => _isCurrentRun(generation),
        );
      }
    }
  }

  @override
  int get speed => _speed;

  @override
  String get title => comic.title;

  @override
  Map<String, dynamic> toJson() {
    return {
      "type": "ArchiveDownloadTask",
      "archiveUrl": archiveUrl,
      "comic": comic.toJson(),
      "path": path,
      'workspaceName': _workspaceName,
      ..._checkpointToJson(),
    };
  }

  static ArchiveDownloadTask? fromJson(Map<String, dynamic> json) {
    if (json["type"] != "ArchiveDownloadTask") {
      return null;
    }
    final task =
        ArchiveDownloadTask(
            json["archiveUrl"],
            ComicDetails.fromJson(json["comic"]),
          )
          ..path = json["path"]
          .._restoreCheckpoint(json);
    final workspace = json['workspaceName'];
    if (workspace is String &&
        workspace.startsWith(_workspacePrefix) &&
        !workspace.contains('/') &&
        DownloadTask._isOutputEntry(workspace)) {
      task._workspaceName = workspace;
    }
    return task;
  }

  String _findCover() {
    final files = sortedComicImageEntries(
      Directory(path!).listSync().whereType<File>(),
      nameOf: (file) => file.name,
    );
    final cover = findNamedComicCover(files, nameOf: (file) => file.name);
    return (cover ?? files.first).name;
  }

  @override
  LocalComic toLocalComic() {
    return LocalComic(
      id: comic.id,
      title: title,
      subtitle: comic.subTitle ?? '',
      tags: comic.tags.entries.expand((e) {
        return e.value.map((v) => "${e.key}:$v");
      }).toList(),
      directory: Directory(path!).name,
      chapters: null,
      cover: _findCover(),
      comicType: ComicType(source.key.hashCode),
      downloadedChapters: [],
      createdAt: DateTime.now(),
    );
  }
}
