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
import 'package:path/path.dart' as p;

import 'package:flutter/foundation.dart' show visibleForTesting;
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

  bool get isError;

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

  Map<String, Object> _outputToJson() => {
    'keepDownloadedFiles': _keepDownloadedFiles || _publishingOutput,
    'outputOwnership': {
      'createdDirectory': _createdOutputDirectory,
      'files': _createdOutputFiles.toList(),
      'directories': _createdOutputDirectories.toList(),
    },
  };

  void _restoreOutput(Map<String, dynamic> json) {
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

class ImagesDownloadTask extends DownloadTask with _TransferSpeedMixin {
  final ComicSource source;

  final String comicId;

  /// comic details. If null, the comic details will be fetched from the source.
  ComicDetails? comic;

  /// chapters to download. If null, all chapters will be downloaded.
  final List<String>? chapters;

  @override
  String get id => comicId;

  @override
  ComicType get comicType => ComicType(source.key.hashCode);

  String? comicTitle;

  ImagesDownloadTask({
    required this.source,
    required this.comicId,
    this.comic,
    this.chapters,
    this.comicTitle,
    bool? skipUnavailableImages,
  }) : skipUnavailableImages =
           skipUnavailableImages ??
           appdata.settings['skipUnavailableDownloadImages'] == true;

  @override
  Future<void> get pendingCleanup =>
      _cancellation ?? _resumeFuture ?? Future.value();

  Future<void>? _cancellation;
  bool _cancelled = false;
  bool _awaitingMissingPages = false;
  bool _repairExisting = false;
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

  String get _progressMessage => missingImageCount == 0
      ? '$_downloadedCount/$_totalCount'
      : 'Downloaded @a/@b; missing @c images'.tlParams({
          'a': _downloadedCount,
          'b': _totalCount,
          'c': missingImageCount,
        });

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
    _cancelled = true;
    pause();
    _cancellation = LocalManager().cancelTask(
      this,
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
      : _message;

  @override
  void pause() {
    if (isPaused) {
      stopRecorder();
      return;
    }
    _isRunning = false;
    _message = "Paused".tl;
    _currentSpeed = 0;
    _retry?.cancel();
    _generation++;
    for (var entry in tasks.entries) {
      if (!entry.value.isComplete) {
        entry.value.cancel();
      }
    }
    stopRecorder();
    notifyListeners();
  }

  @override
  double get progress => _totalCount == 0 ? 0 : _downloadedCount / _totalCount;

  bool _isRunning = false;

  bool _isError = false;

  String _message = "Fetching comic info...".tl;

  String? _cover;

  /// All images to download, key is chapter name
  Map<String, List<String>>? _images;

  // 归属落盘时记录预期长度，以便恢复时区分已写完的页面和残留半文件。
  final _pendingPageWrites = <String, int>{};

  /// Downloaded image count
  int _downloadedCount = 0;

  /// Total image count
  int _totalCount = 0;

  /// Current downloading image index
  int _index = 0;

  /// Current downloading chapter, index of [_images]
  int _chapter = 0;

  var tasks = <int, _ImageDownloadWrapper>{};

  int get _maxConcurrentTasks =>
      (appdata.settings["downloadThreads"] as num).toInt();

  Future<void>? _resumeFuture;

  @visibleForTesting
  Future<void>? get debugResumeFuture => _resumeFuture;

  Future<Res<T>> _runDownloadStepWithRetry<T>(Future<T> Function() task) async {
    try {
      return Res(await _retry!.run(task, retryUnknown: true));
    } catch (error) {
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
    _isRunning = true;
    _awaitingMissingPages = false;
    _isError = false;
    _message = 'Resuming...'.tl;
    notifyListeners();
    _resumeFuture = () async {
      await previous;
      await transition;
      if (!_isCurrentRun(generation)) return;
      if (LocalManager().downloadingTasks.contains(this) &&
          LocalManager().currentDownloadTask != this) {
        _isRunning = false;
        notifyListeners();
        return;
      }
      _retry = DownloadRetry(
        isActive: () => _isCurrentRun(generation),
        onWaitingChanged: notifyListeners,
      );
      try {
        await _download(generation);
      } catch (error, stack) {
        if (_isCurrentRun(generation)) {
          Log.error('Download', error, stack);
          _setError('Error: $error');
        }
      } finally {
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

  Future<bool> _loadImageLists(int generation) async {
    final sourceChapters = comic!.chapters;
    final selected = sourceChapters == null
        ? {''}
        : {
            for (final chapter in sourceChapters.ids)
              if (chapters == null || chapters!.contains(chapter)) chapter,
          };
    final images = _images ??= {};
    images.removeWhere((chapter, _) => !selected.contains(chapter));
    for (final (position, chapter) in selected.indexed) {
      if (!_isCurrentRun(generation)) return false;
      if (images.containsKey(chapter)) continue;
      _message = sourceChapters == null
          ? 'Fetching image list...'.tl
          : 'Fetching image list (@a/@b)...'.tlParams({
              'a': position + 1,
              'b': selected.length,
            });
      notifyListeners();
      final result = await _runDownloadStepWithRetry(() async {
        final pages = await source.loadComicPages!(
          comicId,
          sourceChapters == null ? null : chapter,
        );
        if (pages.error) throw pages.errorMessage!;
        return pages.data;
      });
      if (!_isCurrentRun(generation)) return false;
      if (result.error) {
        Log.error('Download', result.errorMessage!);
        _setError('Error: ${result.errorMessage}');
        return false;
      }
      images[chapter] = result.data;
    }
    return _isCurrentRun(generation);
  }

  Future<Map<String, Set<int>>?> _scanDiskPages(
    Map<String, ({String? directoryName, int pageCount})> chapters,
    int generation,
  ) => scanDownloadedPages(
    path!,
    chapters,
    isCurrentRun: () => _isCurrentRun(generation),
    pendingWriteLength: (filePath) {
      if (_pendingPageWrites.isEmpty) return null;
      final name = _relativeOutputEntry(filePath);
      return _createdOutputFiles.contains(name)
          ? _pendingPageWrites[name]
          : null;
    },
  );

  void _applyDiskPages(Map<String, Set<int>> present) {
    _downloadedCount = present.values.fold(
      0,
      (count, pages) => count + pages.length,
    );
    _missingImages.removeWhere((chapter, missing) {
      final pages = present[chapter];
      if (pages == null) return true;
      final total = _images![chapter]!.length;
      missing.removeWhere((index) => index >= total || pages.contains(index));
      return missing.isEmpty;
    });
    _pendingPageWrites.clear();
    _message = _progressMessage;
    notifyListeners();
  }

  Future<bool> _downloadChapterPages(
    String chapter,
    String? directoryName,
    Set<int> present,
    int generation,
  ) async {
    final images = _images![chapter]!;
    final pending = [
      for (var index = 0; index < images.length; index++)
        if (!present.contains(index)) index,
    ];
    if (pending.isEmpty) return _isCurrentRun(generation);
    final saveTo = Directory(
      directoryName == null ? path! : FilePath.join(path!, directoryName),
    );
    var next = 0;
    void schedule() {
      if (!_isCurrentRun(generation)) return;
      var active = tasks.values
          .where((task) => !task.isComplete && task.error == null)
          .length;
      while (next < pending.length && active < _maxConcurrentTasks) {
        final index = pending[next++];
        final task = tasks[index] = _ImageDownloadWrapper(
          this,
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
      _index = index;
      schedule();
      final task = tasks[index]!;
      await task.wait();
      if (!_isCurrentRun(generation)) return false;
      tasks.remove(index);
      if (task.error != null) {
        if (!skipUnavailableImages || !task.canSkip) {
          _setError('Error: ${task.error}');
          return false;
        }
        (_missingImages[chapter] ??= {}).add(index);
      } else {
        final missing = _missingImages[chapter];
        missing?.remove(index);
        if (missing?.isEmpty == true) _missingImages.remove(chapter);
        _downloadedCount++;
      }
      _index = index + 1;
      _message = _progressMessage;
      await LocalManager().saveCurrentDownloadingTasks();
    }
    return _isCurrentRun(generation);
  }

  Future<void> _download(int generation) async {
    _isError = false;
    _message = "Resuming...".tl;
    _isRunning = true;
    notifyListeners();
    runRecorder();

    if (comic == null) {
      _message = "Fetching comic info...".tl;
      notifyListeners();
      var res = await _runDownloadStepWithRetry(() async {
        var r = await source.loadComicInfo!(comicId);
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
        comic = res.data;
      }
    }

    if (!_isCurrentRun(generation)) return;
    if (_supportsOriginalDownload(source.key) &&
        LocalManager().find(id, comicType)?.cloudOriginal != null) {
      _setError(_downloadFormatConflict.tl);
      return;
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
        )) {
          if (progress.imageBytes != null) {
            data = progress.imageBytes;
          }
        }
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
      });
      if (!_isCurrentRun(generation)) {
        return;
      }
      if (res.error) {
        Log.error("Download", res.errorMessage!);
        _setError("Error: ${res.errorMessage}");
        return;
      } else {
        _cover = res.data;
        notifyListeners();
      }
      await LocalManager().saveCurrentDownloadingTasks();
    }

    if (!_isCurrentRun(generation)) return;
    if (!await _loadImageLists(generation)) return;
    if (!_isCurrentRun(generation)) return;

    final repairMissing = <String, Set<int>>{};
    if (_repairExisting) {
      final local = LocalManager().find(id, comicType);
      if (local == null) throw 'Comic Not Found';
      for (final entry in local.incompleteChapters.entries) {
        if (chapters != null && !chapters!.contains(entry.key)) continue;
        if (_images![entry.key]?.length != entry.value.pageCount) {
          throw 'The chapter page list changed. Download this chapter again instead of repairing it.'
              .tl;
        }
        repairMissing[entry.key] = entry.value.missing.toSet();
      }
    }

    final chapterPages = <String, ({String? directoryName, int pageCount})>{};
    for (final entry in _images!.entries) {
      final name = comic!.chapters == null
          ? null
          : LocalManager.getChapterDirectoryName(entry.key);
      if (name != null && !DownloadTask._isOutputEntry(name)) {
        throw FileSystemException('Invalid download chapter directory', name);
      }
      chapterPages[entry.key] = (
        directoryName: name,
        pageCount: entry.value.length,
      );
    }
    final onDisk = await _scanDiskPages(chapterPages, generation);
    if (onDisk == null || !_isCurrentRun(generation)) return;

    _missingImages.addAll(repairMissing);
    _repairExisting = false;
    _totalCount = chapterPages.values.fold(
      0,
      (count, chapter) => count + chapter.pageCount,
    );
    _chapter = _index = 0;
    tasks.clear();
    _applyDiskPages(onDisk);
    if (!_isCurrentRun(generation)) return;
    await LocalManager().saveCurrentDownloadingTasks();
    for (final entry in chapterPages.entries) {
      if (!_isCurrentRun(generation)) return;
      if (!await _downloadChapterPages(
        entry.key,
        entry.value.directoryName,
        onDisk[entry.key]!,
        generation,
      )) {
        return;
      }
      if (!_isCurrentRun(generation)) return;
      _index = 0;
      _chapter++;
    }

    final verified = await _scanDiskPages(chapterPages, generation);
    if (verified == null || !_isCurrentRun(generation)) return;
    _applyDiskPages(verified);
    if (!_isCurrentRun(generation)) return;
    if (_downloadedCount + missingImageCount != _totalCount) {
      await LocalManager().saveCurrentDownloadingTasks();
      throw FileSystemException(
        'Downloaded pages are missing from storage',
        path,
      );
    }

    if (missingImageCount > 0) {
      _keepDownloadedFiles = true;
      try {
        await LocalManager().saveCurrentDownloadingTasks();
        if (!_isCurrentRun(generation)) return;
        _isRunning = false;
        _awaitingMissingPages = true;
        await LocalManager().retainIncompleteTask(this);
      } catch (error, stack) {
        if (generation != _generation) return;
        _awaitingMissingPages = false;
        Log.error('Download checkpoint', error, stack);
        _setError('Error: $error');
      }
      notifyListeners();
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
    _isRunning = false;
    _isError = true;
    _message = message;
    notifyListeners();
    stopRecorder();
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
      "comic": comic?.toJson(),
      "chapters": chapters,
      "path": path,
      "cover": _cover,
      "images": _images,
      "downloadedCount": _downloadedCount,
      "totalCount": _totalCount,
      "index": _index,
      "chapter": _chapter,
      "skipUnavailableImages": skipUnavailableImages,
      'awaitingMissingPages': _awaitingMissingPages,
      ..._outputToJson(),
      'repairExisting': _repairExisting,
      if (_pendingPageWrites.isNotEmpty)
        'pendingPageWrites': _pendingPageWrites,
      "missingImages": {
        for (final entry in _missingImages.entries)
          entry.key: entry.value.toList()..sort(),
      },
    };
  }

  static ImagesDownloadTask? fromJson(Map<String, dynamic> json) {
    if (json["type"] != "ImagesDownloadTask") {
      return null;
    }

    Map<String, List<String>>? images;
    if (json["images"] != null) {
      images = {};
      for (var entry in json["images"].entries) {
        // 旧队列里的空清单需要在恢复时从源重新获取。
        final pages = List<String>.from(entry.value);
        if (pages.isNotEmpty) images[entry.key] = pages;
      }
    }

    final task =
        ImagesDownloadTask(
            source: ComicSource.find(json["source"])!,
            comicId: json["comicId"],
            comic: json["comic"] == null
                ? null
                : ComicDetails.fromJson(json["comic"]),
            chapters: ListOrNull.from(json["chapters"]),
            skipUnavailableImages: json["skipUnavailableImages"] == true,
          )
          ..path = json["path"]
          .._cover = json["cover"]
          .._images = images
          .._downloadedCount = json["downloadedCount"]
          .._totalCount = json["totalCount"]
          .._index = json["index"]
          .._chapter = json["chapter"]
          .._restoreOutput(json);
    final missing = json['missingImages'];
    if (missing is Map && images != null) {
      for (final entry in missing.entries) {
        final chapterImages = images[entry.key];
        if (chapterImages == null || entry.value is! List) continue;
        final indices = (entry.value as List)
            .whereType<int>()
            .where((index) => index >= 0 && index < chapterImages.length)
            .toSet();
        if (indices.isNotEmpty) {
          task._missingImages[entry.key as String] = indices;
        }
      }
    }
    task._awaitingMissingPages =
        json['awaitingMissingPages'] == true && task.missingImageCount > 0;
    if (task._awaitingMissingPages) task._keepDownloadedFiles = true;
    task._repairExisting = json['repairExisting'] == true;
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
  bool get isError => _isError;

  @override
  bool get isPaused => !_isRunning;

  @override
  LocalComic toLocalComic() {
    return LocalComic(
      id: comic!.id,
      title: title,
      subtitle: comic!.subTitle ?? '',
      tags: comic!.tags.entries.expand((e) {
        return e.value.map((v) => "${e.key}:$v");
      }).toList(),
      directory: Directory(path!).name,
      chapters: comic!.chapters,
      cover: File(_cover!.split("file://").last).name,
      comicType: ComicType(source.key.hashCode),
      downloadedChapters: comic!.chapters == null
          ? []
          : _images!.keys
                .where((chapter) => !_missingImages.containsKey(chapter))
                .toList(),
      incompleteChapters: {
        for (final entry in _missingImages.entries)
          entry.key: IncompleteChapter(
            pageCount: _images![entry.key]!.length,
            missing: entry.value,
          ),
      },
      createdAt: DateTime.now(),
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
    this.chapter,
    this.image,
    this.saveTo,
    this.index,
  ) {
    _finished = _start().then((_) => this);
  }
  final ImagesDownloadTask task;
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
    _cancelling?.catchError((Object error, StackTrace stack) {
      Log.error('Download cancellation', error, stack);
    });
  }

  Future<void> _start() async {
    try {
      await task._retry!.run(_download, retryUnknown: true);
      isComplete = !isCancelled;
    } catch (failure, stack) {
      if (!isCancelled) {
        error = failure;
        canSkip = canSkipUnavailableDownloadImage(failure);
        Log.error('Download', failure, stack);
      }
    }
  }

  Future<void> _download() async {
    if (isCancelled) throw const DownloadCancelled();
    var lastBytes = 0;
    String? unsupportedMime;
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

  bool _isError = false;

  void _setError(String message) {
    _isRunning = false;
    _isError = true;
    _message = message;
    notifyListeners();
    Log.error("Download", message);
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
    _cancelled = true;
    pause();
    _cancellation = LocalManager().cancelTask(
      this,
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
  bool get isError => _isError;

  @override
  bool get isPaused => !_isRunning;

  @override
  String get message => isWaitingToRetry
      ? 'Connection interrupted. Waiting to retry...'.tl
      : _message;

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
    notifyListeners();
    _resumeFuture = () async {
      await previous;
      await transition;
      await _stopping;
      if (!_isCurrentRun(generation)) return;
      _retry = DownloadRetry(
        isActive: () => _isCurrentRun(generation),
        onWaitingChanged: notifyListeners,
      );
      try {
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
    _isError = false;
    _isRunning = true;
    notifyListeners();
    _message = "Downloading...".tl;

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
    _isRunning = false;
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
      ..._outputToJson(),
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
          .._restoreOutput(json);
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
