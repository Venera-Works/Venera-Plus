import 'dart:async';
import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/request_scope.dart';

import 'local.dart';
import 'local_comic_document.dart';
import 'local_comic_metadata_rules.dart';
import 'local_storage_guard.dart';

export 'local_bangumi_tags.dart'
    show showLocalBangumiProgress, showLocalBangumiTagMatch;

enum ChapterIndexResult {
  created,
  existing,
  unsupported,
  unknown,
  missing,
  inaccessible,
  busy,
  failed,
  cancelled,
}

class LocalComicMetadata {
  const LocalComicMetadata._();

  static const _attemptsKey = 'localComicMetadataAttempts';
  static const _retryDelay = Duration(minutes: 15);
  static final _refreshes = <String, Future<_LocalMetadataSnapshot>>{};
  static final _scrapes = <String, Future<RemoteLibraryMetadataScrapeResult>>{};
  static final _bindings = <String, Future<void>>{};
  static final _writes = <String, Future<void>>{};

  // 独立于用户的 metadata.json。目录名用于本地寻址，源 ID 和展示名只作索引。
  static const _chapterIndex = 'venera_chapters.json';
  static const _chapterFormat = 'venera-plus-chapters-1';

  static List<Map<String, dynamic>> _chapterRows(
    LocalComic comic,
    Set<String> remaining,
  ) {
    final catalog = comic.chapters!;
    final rows = <Map<String, dynamic>>[];
    for (final group in catalog.isGrouped ? catalog.groups : const ['']) {
      final chapters = catalog.isGrouped
          ? catalog.getGroup(group)
          : catalog.allChapters;
      for (final chapter in chapters.entries) {
        if (!remaining.remove(chapter.key)) continue;
        rows.add({
          'id': chapter.key,
          'directory': LocalManager.getChapterDirectoryName(chapter.key),
          'title': chapter.value,
          if (catalog.isGrouped) 'group': group,
          if (comic.incompleteChapters[chapter.key] case final missing?)
            'incomplete': missing.toJson(),
        });
      }
    }
    return rows;
  }

  static Future<void> saveDownloadedChapters(LocalComic comic) =>
      _serialize(_LocalMetadataWork(comic), () async {
        if (comic.chapters == null) return;
        final root = Directory(comic.baseDir);
        try {
          if (await FileSystemEntity.type(root.path, followLinks: false) !=
              FileSystemEntityType.directory) {
            return;
          }
          final existing = await _SidecarSnapshot.read(
            root.joinFile(_chapterIndex),
          );
          final document = existing.document;
          if (existing.present && document?['format'] != _chapterFormat) return;

          final remaining = {
            ...comic.downloadedChapters,
            ...comic.incompleteChapters.keys,
          };
          final rows = _chapterRows(comic, remaining);
          // 追加下载时，源端可能已将旧章节从目录移除。
          if (document?['chapters'] case final List previous) {
            for (final row in previous.whereType<Map<String, dynamic>>()) {
              if (remaining.remove(row['id'])) rows.add(row);
            }
          }
          final content = jsonEncode({
            'format': _chapterFormat,
            'chapters': rows,
          });
          if (content == existing.content) return;
          await _writeSidecar(existing, content, () async {
            final current = LocalManager().find(comic.id, comic.comicType);
            if (current == null ||
                current.baseDir != root.path ||
                current.createdAt.millisecondsSinceEpoch !=
                    comic.createdAt.millisecondsSinceEpoch) {
              throw StateError('This local comic has changed'.tl);
            }
          });
        } catch (error, stack) {
          // 图片已入库，辅助索引写入失败不能使队列重复下载。
          Log.error('Download chapter index', error, stack);
        }
      });

  static Future<ChapterIndexResult> rebuildDownloadedChapters(
    LocalComic comic, {
    bool Function()? isCancelled,
  }) async {
    if (comic.comicType == ComicType.local ||
        !comic.hasChapters ||
        comic.originalFileName != null ||
        comic.cloudOriginal != null ||
        comic.isVolumeWork) {
      return ChapterIndexResult.unsupported;
    }
    final work = _LocalMetadataWork(comic);
    try {
      if (LocalComicStorageGuard.instance.isExclusive) {
        return ChapterIndexResult.busy;
      }
      return await _serializeWrite(work, () async {
        final manager = LocalManager();
        final saf = work.root.startsWith('android://');
        if (saf && !Platform.isAndroid) return ChapterIndexResult.inaccessible;
        if (comic.directory == '.' ||
            comic.directory == '..' ||
            comic.directory.trim().isEmpty ||
            (!saf && !p.isAbsolute(work.root)) ||
            p.split(work.root).any((part) => part == '..' || part == '.')) {
          return ChapterIndexResult.unknown;
        }
        final remaining = {
          ...comic.downloadedChapters,
          ...comic.incompleteChapters.keys,
        };
        final rows = _chapterRows(comic, remaining);
        final content = jsonEncode({
          'format': _chapterFormat,
          'chapters': rows,
        });
        Future<void> ensureCurrent() async {
          if (isCancelled?.call() == true) throw ChapterIndexResult.cancelled;
          if (isAppDataImporting || manager.isDownloadDirectoryBusy(comic)) {
            throw ChapterIndexResult.busy;
          }
          final current = manager.find(comic.id, comic.comicType);
          if (current == null ||
              current.createdAt.millisecondsSinceEpoch !=
                  comic.createdAt.millisecondsSinceEpoch ||
              current.baseDir != work.root ||
              current.originalFileName != null ||
              current.cloudOriginal != null ||
              current.isVolumeWork ||
              current.chapters == null ||
              jsonEncode(current.chapters) != jsonEncode(comic.chapters) ||
              jsonEncode(current.downloadedChapters) !=
                  jsonEncode(comic.downloadedChapters) ||
              jsonEncode(current.incompleteChapters) !=
                  jsonEncode(comic.incompleteChapters)) {
            throw ChapterIndexResult.busy;
          }
        }

        await ensureCurrent();
        // SAF 查不到句柄也可能是授权失效。只有父目录能正常列出且没有该项才认定丢失。
        final List<FileSystemEntity> children;
        try {
          final type = await FileSystemEntity.type(
            work.root,
            followLinks: false,
          );
          if (type != FileSystemEntityType.directory &&
              type != FileSystemEntityType.notFound) {
            return ChapterIndexResult.unknown;
          }
          children = await Directory(
            work.root,
          ).list(followLinks: false).toList();
        } on FileSystemException {
          final parent = Directory(p.dirname(work.root));
          final found = await parent
              .list(followLinks: false)
              .any((entry) => entry.name == p.basename(work.root));
          return found
              ? ChapterIndexResult.inaccessible
              : ChapterIndexResult.missing;
        }
        final entities = <String, FileSystemEntity>{};
        for (final child in children) {
          if (entities.containsKey(child.name)) {
            return ChapterIndexResult.unknown;
          }
          entities[child.name] = child;
        }
        final target = Directory(work.root).joinFile(_chapterIndex);
        final existing = await _SidecarSnapshot.read(target);
        if (existing.present || entities.containsKey(_chapterIndex)) {
          if (existing.error is FileSystemException &&
              entities[_chapterIndex] is File) {
            return ChapterIndexResult.inaccessible;
          }
          return existing.document?['format'] == _chapterFormat &&
                  existing.document?['chapters'] is List
              ? ChapterIndexResult.existing
              : ChapterIndexResult.unknown;
        }
        if (rows.isEmpty || remaining.isNotEmpty) {
          return ChapterIndexResult.unknown;
        }
        final names = <String>{};
        for (final row in rows) {
          if (isCancelled?.call() == true) return ChapterIndexResult.cancelled;
          final name = row['directory'] as String;
          validateFileNameComponent(name);
          if ((row['title'] as String).trim().isEmpty ||
              !names.add(Platform.isWindows ? name.toLowerCase() : name)) {
            return ChapterIndexResult.unknown;
          }
          final directory = entities[name];
          if (directory == null) return ChapterIndexResult.missing;
          if (directory is! Directory) return ChapterIndexResult.unknown;
          final hasImage = await directory
              .list(followLinks: false)
              .any(
                (entry) => entry is File && isComicImageFileName(entry.name),
              );
          final incomplete = comic.incompleteChapters[row['id']];
          if (!hasImage &&
              (incomplete == null ||
                  incomplete.pageCount != incomplete.missing.length)) {
            return ChapterIndexResult.unknown;
          }
        }
        final saved = await _writeSidecar(existing, content, ensureCurrent);
        if (!saved) return ChapterIndexResult.existing;
        if (saf &&
            (await _SidecarSnapshot.read(File(target.path))).content !=
                content) {
          return ChapterIndexResult.failed;
        }
        return ChapterIndexResult.created;
      });
    } on ChapterIndexResult catch (status) {
      return status;
    } on LocalComicStorageBusy {
      return ChapterIndexResult.busy;
    } on FormatException {
      return ChapterIndexResult.unknown;
    } catch (error, stack) {
      Log.error('Rebuild download chapter index', error, stack);
      if (error is FileSystemException &&
          (work.root.startsWith('android://') ||
              error is PathAccessException ||
              const {1, 5, 13, 30}.contains(error.osError?.errorCode))) {
        return ChapterIndexResult.inaccessible;
      }
      return ChapterIndexResult.failed;
    }
  }

  static Future<ComicChapters> readDownloadedChapters(
    Directory directory,
    Iterable<String> folders,
  ) async {
    final index = await _SidecarSnapshot.read(
      directory.joinFile(_chapterIndex),
    );
    final document = index.document;
    final remaining = folders.toSet();
    final groups = <String, Map<String, String>>{};
    var grouped = false;
    if (document?['format'] == _chapterFormat &&
        document?['chapters'] is List) {
      for (final row in document!['chapters'] as List) {
        if (row is! Map) continue;
        final folder = row['directory'];
        final title = row['title'];
        final group = row['group'];
        // 不以外部索引构造路径，只接受实际扫描到的有图片的目录。
        if (folder is! String ||
            title is! String ||
            title.trim().isEmpty ||
            group != null && group is! String ||
            !remaining.remove(folder)) {
          continue;
        }
        if (group is String) grouped = true;
        (groups[group as String? ?? ''] ??= {})[folder] = title;
      }
    }
    for (final folder in remaining) {
      (groups[''] ??= {})[folder] = folder;
    }
    return grouped ? ComicChapters.grouped(groups) : ComicChapters(groups['']!);
  }

  static BangumiService get _bangumi => BangumiService();

  /// 刷新本地索引，另行调度后续的 Bangumi 请求。
  static Future<LocalComic> refresh(
    LocalComic comic, {
    bool automatic = true,
  }) async {
    if (comic.comicType != ComicType.local) return comic;
    final work = _LocalMetadataWork(comic);
    final snapshot = await _refreshes.putIfAbsent(
      work.key,
      () =>
          _serialize(work, () async {
            final snapshot = await work.inspect();
            return snapshot.withComic(await work.publish(snapshot.comic));
          }).whenComplete(() {
            _refreshes.remove(work.key);
          }),
    );
    if (automatic) _queueAutomatic(work, snapshot);
    return snapshot.comic;
  }

  static Future<RemoteLibraryMetadataScrapeResult> rescrape(
    LocalComic comic,
  ) async {
    if (comic.comicType != ComicType.local) {
      return RemoteLibraryMetadataScrapeResult.notNeeded;
    }
    final work = _LocalMetadataWork(comic);
    // 等待已开始的刮削。如果期间关闭了自动刮削，手动请求仍可继续。
    final pending = _scrapes[work.key];
    if (pending != null) {
      try {
        final result = await pending;
        if (result != RemoteLibraryMetadataScrapeResult.notNeeded) {
          return result;
        }
      } catch (_) {
        // 手动重试可以跳过失败后的等待时间。
      }
    }
    RequestScope.current?.check();
    return _startScrape(work, automatic: false);
  }

  static Future<void> applySubject(LocalComic comic, BangumiSubject subject) =>
      _applySubject(
        _LocalMetadataWork(comic),
        subject,
        isCurrent: _bangumi.isConnected ? _bangumi.captureConnection() : null,
      );

  static Future<void> _applySubject(
    _LocalMetadataWork work,
    BangumiSubject subject, {
    bool Function()? isCurrent,
    _OriginalRevision? expectedRevision,
    bool bindFromMetadata = true,
  }) async {
    if (subject.id <= 0) {
      throw ArgumentError.value(subject.id, 'subject.id');
    }
    final snapshot = await _serializeWrite(work, () async {
      final current = await work.inspect();
      if (expectedRevision != null && current.revision != expectedRevision) {
        throw StateError('This local comic has changed'.tl);
      }
      if (!await _writeAndPublish(
        work,
        current,
        subject,
        isCurrent: isCurrent,
      )) {
        throw StateError('Local metadata has changed'.tl);
      }
      return work.requireCurrent();
    });
    if (bindFromMetadata && isCurrent?.call() != false) {
      _queueBinding(work, snapshot.bangumiSubjectId);
    }
  }

  /// 进度面板从这里绑定或重新绑定，以便向读者提示元数据写回错误。
  static Future<void> bindSubject(
    LocalComic comic,
    BangumiSubject subject,
    BangumiProgressMode mode,
    BangumiProgress? reliableLocalProgress,
  ) async {
    final work = _LocalMetadataWork(comic);
    final connectionIsCurrent = _bangumi.captureConnection();
    final revision = await work.originalRevision();
    if (!connectionIsCurrent()) _throwAccountChanged();
    final detailed = await _bangumi.getSubject(subject.id);
    if (detailed.id != subject.id) {
      throw StateError('Bangumi subject does not match the selected id');
    }
    bool isCurrent() => connectionIsCurrent() && work.current != null;

    if (!connectionIsCurrent()) _throwAccountChanged();
    work.requireCurrent();
    if (await work.originalRevision() != revision) {
      throw StateError('This local comic has changed'.tl);
    }
    await _bangumi.bind(
      sourceKey: comic.sourceKey,
      comicId: comic.id,
      subject: detailed,
      mode: mode,
      reliableLocalProgress: reliableLocalProgress,
      isComicCurrent: isCurrent,
    );
    await _applySubject(
      work,
      detailed,
      isCurrent: () {
        if (!isCurrent()) return false;
        if (_bangumi.bindingFor(comic.sourceKey, comic.id)?.subjectId !=
            subject.id) {
          throw StateError('This local comic has changed'.tl);
        }
        return true;
      },
      expectedRevision: revision,
      bindFromMetadata: false,
    );
  }

  static void _queueAutomatic(
    _LocalMetadataWork work,
    _LocalMetadataSnapshot snapshot,
  ) {
    if (!_bangumi.isConnected) return;
    final subjectId = snapshot.comic.bangumiSubjectId;
    if (subjectId != null) {
      _queueBinding(work, subjectId);
    } else if (!snapshot.hasMetadata && _automaticEnabled && _retryDue(work)) {
      unawaited(
        _startScrape(work, automatic: true).then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) =>
              Log.error('Local comic metadata', error, stack),
        ),
      );
    }
  }

  static void _queueBinding(_LocalMetadataWork work, int? subjectId) {
    if (subjectId == null ||
        subjectId <= 0 ||
        !_bangumi.isConnected ||
        _bangumi.bindingFor('local', work.comic.id) != null) {
      return;
    }
    final key = '${work.key}/$subjectId';
    _bindings.putIfAbsent(key, () {
      final connectionIsCurrent = _bangumi.captureConnection();
      return Future<void>(() async {
            bool isCurrent() =>
                connectionIsCurrent() &&
                work.current?.bangumiSubjectId == subjectId;
            if (!isCurrent()) return;
            await _bangumi.bindFromMetadata(
              scopeId: '',
              sourceKey: 'local',
              comicId: work.comic.id,
              subjectId: subjectId,
              isComicCurrent: isCurrent,
            );
          })
          .catchError((Object error, StackTrace stack) {
            Log.error('Local comic Bangumi binding', error, stack);
          })
          .whenComplete(() {
            _bindings.remove(key);
          });
    });
  }

  static bool get _automaticEnabled =>
      _bangumi.isConnected &&
      appdata.settings['bangumiAutoMetadataScrapeEnabled'] == true;

  static Future<RemoteLibraryMetadataScrapeResult> _startScrape(
    _LocalMetadataWork work, {
    required bool automatic,
  }) => _scrapes.putIfAbsent(
    work.key,
    () => Future(() => _scrape(work, automatic: automatic)).whenComplete(() {
      _scrapes.remove(work.key);
    }),
  );

  static Future<RemoteLibraryMetadataScrapeResult> _scrape(
    _LocalMetadataWork work, {
    required bool automatic,
  }) async {
    const notNeeded = RemoteLibraryMetadataScrapeResult.notNeeded;
    if (automatic && (!_automaticEnabled || !_retryDue(work))) return notNeeded;
    final scope = automatic ? null : RequestScope.current;
    scope?.check();
    final current = await _serialize(work, work.inspect);
    scope?.check();
    if (current.hasMetadata) {
      final updated = await refresh(current.comic, automatic: false);
      _queueBinding(work, updated.bangumiSubjectId);
      return notNeeded;
    }
    if (!_bangumi.isConnected) {
      if (automatic) return notNeeded;
      throw StateError('Connect Bangumi in Settings first'.tl);
    }
    final connectionIsCurrent = _bangumi.captureConnection();
    bool isCurrent() =>
        scope?.isCancelled != true &&
        connectionIsCurrent() &&
        work.current != null &&
        (!automatic || _automaticEnabled);

    final indexed = current.comic;
    final original = indexed.originalFileName;
    final fileNames = <String>[?original];
    if (indexed.isVolumeWork) {
      final workSeries = comicSeriesKey(indexed.title);
      final namedVolumes = <String, ({String series, int number})>{};
      for (final id in indexed.chapters!.ids) {
        final name = id.split('/').last;
        final volume = ComicVolumeName.parse(name);
        final series = comicSeriesKey(volume.series);
        if (volume.first case final number? when series.isNotEmpty) {
          namedVolumes[name] = (series: series, number: number);
        }
      }
      // 文件名中的系列须与书名一致，或有不同卷号的文件相互印证。
      final sameSeries =
          namedVolumes.values.map((volume) => volume.series).toSet().length ==
          1;
      final differentVolumes =
          namedVolumes.values.map((volume) => volume.number).toSet().length > 1;
      for (final entry in namedVolumes.entries) {
        if (entry.value.series == workSeries ||
            sameSeries && differentVolumes) {
          fileNames.add(entry.key);
        }
      }
    }
    try {
      final subject = await _bangumi.matchSubjectForMetadata(
        indexed.title,
        interactive: !automatic,
        directoryTitle: original == null ? Directory(work.root).name : null,
        fileNames: fileNames,
        authors: [indexed.subtitle],
        isCurrent: isCurrent,
      );
      if (!isCurrent()) {
        if (automatic) return notNeeded;
        work.requireCurrent();
        _throwAccountChanged();
      }
      if (subject == null) {
        if (await work.originalRevision() != current.revision) {
          if (automatic) return notNeeded;
          throw StateError('This local comic has changed'.tl);
        }
        if (!isCurrent()) {
          if (automatic) return notNeeded;
          work.requireCurrent();
          _throwAccountChanged();
        }
        await _recordAttempt(work, retryAt: null);
        return RemoteLibraryMetadataScrapeResult.noMatch;
      }
      final saved = await _serializeWrite(work, () async {
        // 网络查询期间原件或旁车可能已被修改。
        final latest = await work.inspect();
        if (latest.revision != current.revision) {
          if (automatic) return false;
          throw StateError('This local comic has changed'.tl);
        }
        if (latest.hasMetadata) {
          await work.publish(latest.comic);
          return false;
        }
        return _writeAndPublish(work, latest, subject, isCurrent: isCurrent);
      });
      if (isCurrent()) _queueBinding(work, work.current?.bangumiSubjectId);
      return saved ? RemoteLibraryMetadataScrapeResult.matched : notNeeded;
    } catch (_) {
      if (isCurrent()) {
        await _recordAttempt(
          work,
          retryAt: DateTime.now().add(_retryDelay).millisecondsSinceEpoch,
        );
      } else if (automatic) {
        return notNeeded;
      }
      rethrow;
    }
  }

  static bool _retryDue(_LocalMetadataWork work) {
    final attempts = appdata.implicitData[_attemptsKey];
    final saved = attempts is Map ? attempts[work.comic.id] : null;
    if (saved is! Map ||
        saved['work'] != work.identity ||
        saved['scraperVersion'] != defaultMetadataScraperVersion) {
      return true;
    }
    final retryAt = saved['retryAt'];
    if (retryAt == null && saved.containsKey('retryAt')) return false;
    return retryAt is! int || retryAt <= DateTime.now().millisecondsSinceEpoch;
  }

  static Future<void> _recordAttempt(
    _LocalMetadataWork work, {
    required int? retryAt,
  }) async {
    final raw = appdata.implicitData[_attemptsKey];
    final attempts = <String, dynamic>{
      if (raw is Map)
        for (final entry in raw.entries)
          if (entry.key is String) entry.key as String: entry.value,
      work.comic.id: {
        'work': work.identity,
        'retryAt': retryAt,
        'scraperVersion': defaultMetadataScraperVersion,
      },
    };
    appdata.implicitData[_attemptsKey] = attempts;
    await appdata.writeImplicitData();
  }

  static Future<T> _serialize<T>(
    _LocalMetadataWork work,
    Future<T> Function() action,
  ) async {
    final key = Platform.isWindows
        ? work.sidecarPath.toLowerCase()
        : work.sidecarPath;
    final previous = _writes[key];
    final done = Completer<void>();
    _writes[key] = done.future;
    try {
      if (previous != null) await previous;
      return await action();
    } finally {
      done.complete();
      if (identical(_writes[key], done.future)) _writes.remove(key);
    }
  }

  static Future<T> _serializeWrite<T>(
    _LocalMetadataWork work,
    Future<T> Function() action,
  ) =>
      LocalComicStorageGuard.instance.runImport(() => _serialize(work, action));

  static Future<bool> _writeAndPublish(
    _LocalMetadataWork work,
    _LocalMetadataSnapshot snapshot,
    BangumiSubject subject, {
    bool Function()? isCurrent,
  }) async {
    Future<void> ensureCurrent() async {
      work.requireCurrent();
      if (await work.originalRevision() != snapshot.revision) {
        throw StateError('This local comic has changed'.tl);
      }
      work.requireCurrent();
      if (isCurrent?.call() == false) _throwAccountChanged();
    }

    await ensureCurrent();
    final existing = snapshot.sidecar;
    // 手动更新保留自定义字段，无法解析的旁车须先修复。
    if (existing.present && existing.document == null) {
      if (existing.error case final error?) throw error;
      throw FileSystemException('Cannot read metadata', existing.file.path);
    }
    final metadata = comicMetadataFromBangumiSubject(subject);
    final fields = metadata.toJson();
    if (snapshot.comic.isVolumeWork) {
      // 分卷由独立原件组成，保留作品 JSON 中已有的章节字段。
      fields.remove('chapters');
    } else {
      final existingChapters = existing.document?['chapters'];
      final ranges = snapshot.metadata.chapters;
      final validChapters = parseLocalComicChapterRanges(existingChapters);
      final preserveChapterDocument =
          validChapters != null &&
          ranges != null &&
          validChapters.length == ranges.length &&
          validChapters.indexed.every((entry) {
            final chapter = ranges[entry.$1];
            final candidate = entry.$2;
            return candidate.title == chapter.title &&
                candidate.start == chapter.start &&
                candidate.end == chapter.end;
          });
      fields['chapters'] = preserveChapterDocument
          ? existingChapters
          : ranges?.map((chapter) => chapter.toJson()).toList();
    }
    final document = <String, dynamic>{
      ...?existing.document,
      ...fields,
      'title': metadata.title.isEmpty ? snapshot.comic.title : metadata.title,
    };
    final written = await _writeSidecar(
      existing,
      '${const JsonEncoder.withIndent('  ').convert(document)}\n',
      ensureCurrent,
      findArchiveSidecar: work.findArchiveSidecar,
    );
    final latest = await work.inspect();
    await work.publish(latest.comic);
    return written;
  }

  static Never _throwAccountChanged() =>
      throw StateError('Bangumi account has changed'.tl);
}

typedef _OriginalRevision = ({int size, DateTime modified, DateTime changed});

class _LocalMetadataWork {
  _LocalMetadataWork(this.comic) : root = comic.baseDir;

  final LocalComic comic;
  final String root;

  String get identity => jsonEncode([
    comic.directory,
    comic.originalFileName,
    comic.createdAt.millisecondsSinceEpoch,
    if (comic.isVolumeWork) true,
  ]);

  String get key => jsonEncode([comic.id, identity, root]);

  String get sidecarPath => FilePath.join(
    root,
    comic.isVolumeWork || comic.originalFileName == null
        ? 'metadata.json'
        : '${comic.originalFileName}.metadata.json',
  );

  LocalComic? get current {
    if (comic.comicType != ComicType.local || isAppDataImporting) return null;
    final current = LocalManager().find(comic.id, comic.comicType);
    return current != null &&
            current.createdAt.millisecondsSinceEpoch ==
                comic.createdAt.millisecondsSinceEpoch &&
            current.directory == comic.directory &&
            current.isVolumeWork == comic.isVolumeWork &&
            current.originalFileName == comic.originalFileName &&
            current.baseDir == root
        ? current
        : null;
  }

  LocalComic requireCurrent() =>
      current ?? (throw StateError('This local comic has changed'.tl));

  Future<File?> findArchiveSidecar() async {
    final original = _originalFile(requireCurrent());
    return original == null
        ? null
        : LocalComicDocument.findMetadataSidecar(original);
  }

  File? _originalFile(LocalComic indexed) =>
      indexed.isVolumeWork ? null : indexed.originalFile;

  Future<_OriginalRevision?> originalRevision() async {
    final original = _originalFile(requireCurrent());
    if (original == null) {
      if (!await Directory(root).exists()) {
        throw FileSystemException('Local comic directory is unavailable', root);
      }
      return null;
    }
    final stat = await original.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw FileSystemException(
        'Local comic file is unavailable',
        original.path,
      );
    }
    return (size: stat.size, modified: stat.modified, changed: stat.changed);
  }

  Future<LocalComic> publish(LocalComic updated) async {
    requireCurrent();
    await LocalManager().updateImportedDetails(updated);
    return requireCurrent();
  }

  Future<_LocalMetadataSnapshot> inspect() async {
    final original = _originalFile(requireCurrent());
    final revision = await originalRevision();
    final metadataFile = await findArchiveSidecar();
    final existing = await _SidecarSnapshot.read(
      metadataFile ?? File(sidecarPath),
    );
    final indexed = requireCurrent();
    final ComicChapters? chapters;
    final Map<String, int> counts;
    final ComicMetaData metadata;
    final bool hasEmbedded;

    if (original != null) {
      final document = await LocalComicDocument.inspect(
        original,
        metadataSidecar: metadataFile,
      );
      chapters = ComicChapters(document.chapterTitles);
      counts = document.chapterPageCounts;
      metadata = document.metadata;
      hasEmbedded = document.hasEmbeddedMetadata;
    } else {
      final layout = indexed.isVolumeWork
          ? null
          : await ComicFileSystemLayout.inspectAsync(Directory(root));
      if (layout?.hasImages == false) {
        throw FileSystemException('Local comic directory has no pages', root);
      }
      metadata = mergeLocalComicMetadata(
        ComicMetaData(
          title: indexed.title,
          author: indexed.subtitle,
          tags: indexed.tags,
          description: indexed.description,
          bangumiSubjectId: indexed.bangumiSubjectId,
        ),
        existing.document,
        pageCount: layout?.useChapterDirectories == true
            ? null
            : layout?.rootPages.length,
        useChapterRanges: !indexed.isVolumeWork,
      );
      final ranges = metadata.chapters ?? const <ComicChapter>[];
      if (layout == null) {
        // 卷的相对路径、版本分组和已缓存页数来自索引。
        chapters = indexed.chapters;
        counts = indexed.chapterPageCounts;
      } else if (layout.useChapterDirectories) {
        counts = {
          for (final chapter in layout.chapters)
            chapter.title: chapter.pages.length,
        };
        // 旧图册和 7z 可用数字作目录名，实际章节标题、分组和顺序保存在索引中。
        final stored = indexed.chapters;
        final titles = stored?.allChapters ?? const <String, String>{};
        chapters =
            stored != null &&
                titles.length == counts.length &&
                titles.keys.every(counts.containsKey)
            ? stored
            : ComicChapters({
                for (final entry in titles.entries)
                  if (counts.containsKey(entry.key)) entry.key: entry.value,
                for (final id in counts.keys)
                  if (!titles.containsKey(id)) id: id,
              });
      } else if (ranges.isNotEmpty) {
        chapters = ComicChapters({
          for (final (index, range) in ranges.indexed)
            '$localComicRangeChapterPrefix$index': range.title,
        });
        counts = {
          for (final (index, range) in ranges.indexed)
            '$localComicRangeChapterPrefix$index': range.end - range.start + 1,
        };
      } else {
        chapters = null;
        counts = {'': layout.rootPages.length};
      }
      hasEmbedded = false;
    }

    if (original != null && await originalRevision() != revision) {
      throw StateError('This local comic has changed'.tl);
    }
    final live = requireCurrent();
    return _LocalMetadataSnapshot(
      comic: LocalComic(
        id: indexed.id,
        title: metadata.title,
        subtitle: metadata.author,
        tags: metadata.tags,
        directory: indexed.directory,
        chapters: chapters,
        cover: live.cover,
        comicType: indexed.comicType,
        downloadedChapters: indexed.isVolumeWork
            ? indexed.downloadedChapters
            : chapters?.ids.toList() ?? const [],
        incompleteChapters: live.incompleteChapters,
        createdAt: indexed.createdAt,
        originalFileName: indexed.originalFileName,
        isVolumeWork: indexed.isVolumeWork,
        description: metadata.description,
        bangumiSubjectId: metadata.bangumiSubjectId,
        chapterPageCounts: counts,
      ),
      sidecar: existing,
      metadata: metadata,
      hasEmbeddedMetadata: hasEmbedded,
      revision: revision,
    );
  }
}

class _LocalMetadataSnapshot {
  const _LocalMetadataSnapshot({
    required this.comic,
    required this.sidecar,
    required this.metadata,
    required this.hasEmbeddedMetadata,
    required this.revision,
  });

  final LocalComic comic;
  final _SidecarSnapshot sidecar;
  final ComicMetaData metadata;
  final bool hasEmbeddedMetadata;
  final _OriginalRevision? revision;

  bool get hasMetadata =>
      sidecar.present || hasEmbeddedMetadata || comic.bangumiSubjectId != null;

  _LocalMetadataSnapshot withComic(LocalComic comic) => _LocalMetadataSnapshot(
    comic: comic,
    sidecar: sidecar,
    metadata: metadata,
    hasEmbeddedMetadata: hasEmbeddedMetadata,
    revision: revision,
  );
}

class _SidecarSnapshot {
  const _SidecarSnapshot({
    required this.file,
    required this.present,
    this.content,
    this.document,
    this.error,
  });

  final File file;
  final bool present;
  final String? content;
  final Map<String, dynamic>? document;
  final Object? error;

  static Future<_SidecarSnapshot> read(File file) async {
    try {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        return _SidecarSnapshot(file: file, present: false);
      }
      if (type != FileSystemEntityType.file) {
        throw FileSystemException('Metadata path is not a file', file.path);
      }
      final content = utf8.decode(await readFileBytesChecked(file));
      return _SidecarSnapshot(
        file: file,
        present: true,
        content: content,
        document: decodeLocalComicMetadata(content),
      );
    } catch (error) {
      Log.warning('Local comic metadata', 'Ignoring ${file.path}: $error');
      return _SidecarSnapshot(file: file, present: true, error: error);
    }
  }
}

Future<bool> _sidecarExists(File target) async =>
    await FileSystemEntity.type(target.path, followLinks: false) !=
    FileSystemEntityType.notFound;

Future<bool> _writeSidecar(
  _SidecarSnapshot existing,
  String content,
  Future<void> Function() ensureCurrent, {
  Future<File?> Function()? findArchiveSidecar,
}) async {
  final target = existing.file;
  final targetPath = target.path;
  final name = '.venera-metadata-${const Uuid().v4()}';
  final temporary = target.parent.joinFile('$name.tmp');
  final bytes = utf8.encode(content);
  final saf = target.path.startsWith('android://');
  try {
    await temporary.writeAsBytes(bytes, flush: true);
    if (await temporary.length() != bytes.length) {
      throw FileSystemException('Incomplete metadata write', temporary.path);
    }
    final activeArchiveSidecar = await findArchiveSidecar?.call();
    if (activeArchiveSidecar != null) {
      if (!existing.present) return false;
      if (activeArchiveSidecar.path != targetPath) {
        throw StateError('Local metadata has changed'.tl);
      }
    }
    await ensureCurrent();
    if (existing.present) {
      final latest = await _SidecarSnapshot.read(target);
      if (latest.content != existing.content) {
        throw StateError('Local metadata has changed'.tl);
      }
      await ensureCurrent();
      if (saf) {
        await _replaceSafSidecar(
          target,
          temporary,
          backupName: '$name.bak',
          ensureCurrent: ensureCurrent,
          originalContent: existing.content!,
        );
      } else {
        await temporary.rename(target.path);
      }
    } else if (saf) {
      try {
        await temporary.rename(target.path);
      } on FileSystemException {
        if (!await _sidecarExists(target)) rethrow;
        return false;
      }
    } else {
      try {
        // 文件重命名会覆盖目标，先独占文件名以保护刮削期间新建的旁车。
        await target.create(exclusive: true);
      } on FileSystemException {
        if (!await _sidecarExists(target)) rethrow;
        return false;
      }
      try {
        await ensureCurrent();
        if (await target.length() != 0) return false;
        await temporary.rename(target.path);
      } catch (_) {
        if (await target.exists() && await target.length() == 0) {
          await target.deleteIgnoreError();
        }
        rethrow;
      }
    }
    return true;
  } finally {
    // SAF 重命名会直接改变原 File 对象的路径。
    if (temporary.path != targetPath) await temporary.deleteIgnoreError();
  }
}

Future<void> _replaceSafSidecar(
  File target,
  File temporary, {
  required String backupName,
  required Future<void> Function() ensureCurrent,
  required String originalContent,
}) async {
  final path = target.path;
  final backup = await target.copy(target.parent.joinFile(backupName).path);
  var targetRemoved = false;
  try {
    final saved = utf8.decode(await readFileBytesChecked(backup));
    final current = utf8.decode(await readFileBytesChecked(target));
    if (saved != originalContent || current != originalContent) {
      throw StateError('Local metadata has changed'.tl);
    }
    await ensureCurrent();
    await target.delete();
    targetRemoved = true;
    await ensureCurrent();
    await temporary.rename(path);
  } catch (_) {
    try {
      if (!targetRemoved) {
        await backup.deleteIgnoreError();
      } else if (!await _sidecarExists(File(path))) {
        await backup.rename(path);
      }
    } catch (error, stack) {
      Log.error('Restore local metadata backup', error, stack);
    }
    rethrow;
  }
  await backup.deleteIgnoreError();
}
