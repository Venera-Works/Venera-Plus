import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import '../remote_library_engine.dart';
import '../remote_comic_work.dart';
import 'organization_executor.dart';
import 'organization_log.dart';
import 'organization_links.dart';
import 'organization_plan.dart';

/// 选择目录和正式扫描使用同一套路径及同名检查。被阻止的条目仍占用其原始路径。
List<RemoteEntry> validateOrganizationListing(
  String directory,
  List<RemoteEntry> entries, {
  bool includeHiddenDirectories = false,
}) {
  final result = <RemoteEntry>[];
  final names = <String>{};
  for (final entry in entries) {
    final path = '$directory${entry.name}';
    if (!validOrganizationPath(path) ||
        entry.name.contains('/') ||
        (entry.path != path &&
            !(entry.isDirectory && entry.path == '$path/')) ||
        !names.add(entry.name.toLowerCase())) {
      throw FormatException(
        'Invalid or ambiguous remote path: @path'.tlParams({'path': path}),
      );
    }
    // 仅允许用户在选择器中显式进入隐藏目录，递归扫描仍忽略隐藏项。
    if (isIgnoredComicStorageEntry(entry.name) &&
        !(includeHiddenDirectories &&
            entry.isDirectory &&
            entry.name.startsWith('.') &&
            entry.name != '.DS_Store')) {
      continue;
    }
    result.add(
      entry.isDirectory
          ? RemoteEntry(
              name: entry.name,
              path: '$path/',
              isDirectory: true,
              size: entry.size,
              modifiedAt: entry.modifiedAt,
              eTag: entry.eTag,
              organizationVersion: entry.organizationVersion,
              organizationBlocked: entry.organizationBlocked,
            )
          : entry,
    );
  }
  return result;
}

/// 一次整理绑定原书库引擎、列目录结果和用户最后预览的操作。
class OrganizationSession {
  OrganizationSession(this.library) : _engine = _open(library);

  static RemoteLibraryEngine? _open(RemoteLibrary library) {
    if (library is! OrganizationFolder) {
      return RemoteLibraryEngines.find(library.sourceKey);
    }
    final storage = RemoteStorageAccounts.instance;
    if (storage.account(library.accountId) == null) return null;
    return RemoteLibraryEngine(
      library: library.copyWith(directories: [library.anchor]),
      store: storage.storeFor(library.accountId),
    );
  }

  final RemoteLibrary library;
  final RemoteLibraryEngine? _engine;
  List<String> get libraryRoots => _current.library.directories;

  RemoteLibraryEngine get _current {
    final engine = _engine;
    if ((_disposed && !_executing) ||
        engine == null ||
        engine.library.id != library.id ||
        engine.library.accountId != library.accountId ||
        library is! OrganizationFolder &&
            (!identical(RemoteLibraryEngines.find(library.sourceKey), engine) ||
                !listEquals(engine.library.directories, library.directories))) {
      throw StateError('Library configuration changed. Scan again.'.tl);
    }
    return engine;
  }

  bool _disposed = false;
  bool _executing = false;
  List<String> _roots = const [];
  final _listing = <String, List<RemoteEntry>>{};
  final _backupCandidates = <RemoteEntry>{};
  List<OrganizationBook>? _before;
  OrganizationProjection? _projection;
  bool get needsRescan => _roots.isEmpty;
  List<OrganizationBook> get previewBooks => _projection?.after ?? const [];
  List<OrganizationBook> get previewBeforeBooks =>
      _projection?.before ?? const [];
  List<String> get previewDirectories =>
      _projection?.createDirectories.toList(growable: false) ?? const [];
  RemoteFileStore get _store => _current.organizationStore;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (!_executing && library is OrganizationFolder) {
      unawaited(_engine?.cancel());
    }
  }

  Future<T> _run<T>(Future<T> Function() request, [CancelToken? token]) =>
      _current.organizationScheduler.run(
        request,
        cancelToken: token,
        context: RemoteReadContext(priority: RemoteReadPriority.background),
      );

  Future<OrganizationCapabilities> capabilities() =>
      _store.organizationCapabilities();
  bool canMove(RemoteEntry source) =>
      _engine?.organizationStore.canMoveForOrganization(source) ?? false;

  /// 只读本轮可核对版本的小型标准资料。未知结构、章节或已有绑定均保留原件。
  Future<ComicMetaData?> readOrganizationMetadata(
    RemoteEntry entry,
    CancelToken token,
  ) async {
    final size = entry.size;
    final name = entry.name.toLowerCase();
    if (_roots.isEmpty ||
        _executing ||
        !canMove(entry) ||
        size == null ||
        size <= 0 ||
        size > 256 * 1024 ||
        !(name == 'metadata.json' || name.endsWith('.metadata.json'))) {
      return null;
    }
    final parent = entry.path.substring(0, entry.path.lastIndexOf('/') + 1);
    if (_listing[parent]?.contains(entry) != true) return null;
    _backupCandidates.remove(entry);
    final file = await _run(() => _store.readText(entry.path), token);
    if (token.isCancelled) throw token.cancelError!;
    if (file.eTag != null && entry.eTag != null && file.eTag != entry.eTag ||
        utf8.encode(file.content).length != size) {
      throw StateError(
        'Directory changed. Scan again: @path'.tlParams({'path': parent}),
      );
    }
    try {
      final json = jsonDecode(file.content);
      if (json is! Map<String, dynamic> ||
          json.keys.any((key) => !organizationMetadataFields.contains(key)) ||
          json['chapters'] != null ||
          json['bangumiSubjectId'] != null) {
        return null;
      }
      final metadata = ComicMetaData.fromJson(json);
      if (metadata.title.trim().isEmpty) return null;
      _backupCandidates.add(entry);
      return metadata;
    } on FormatException {
      return null;
    }
  }

  void _checkDirectory(String directory) {
    if (!library.directories.any(directory.startsWith) ||
        directory != normalizeRemoteDirectory(directory) ||
        directory != '/' &&
            !validOrganizationPath(
              directory.substring(0, directory.length - 1),
            )) {
      throw FormatException('Select a directory in this library.'.tl);
    }
  }

  Future<List<RemoteEntry>> _read(
    String directory, [
    CancelToken? token,
  ]) async {
    _checkDirectory(directory);
    final entries = await _run(
      () => _store.listForOrganization(directory),
      token,
    );
    return validateOrganizationListing(directory, entries);
  }

  Future<List<RemoteEntry>> listDirectories(String directory) async =>
      (await _read(directory))
          .where((entry) => entry.isDirectory && !entry.organizationBlocked)
          .toList();

  Future<List<RemoteEntry>> scan(
    List<String> roots, {
    required CancelToken cancelToken,
    required void Function(int) onProgress,
  }) async {
    if (_executing || roots.isEmpty || _listing.isNotEmpty) {
      throw StateError('Start a new organization scan.'.tl);
    }
    for (final root in roots) {
      _checkDirectory(root);
      if (roots.where(root.startsWith).length != 1) {
        throw FormatException('Select non-overlapping directories.'.tl);
      }
    }
    final queue = List.of(roots);
    final files = <RemoteEntry>[];
    for (var i = 0; i < queue.length; i++) {
      if (cancelToken.isCancelled) throw cancelToken.cancelError!;
      final path = queue[i];
      final root = library.directories.firstWhere(path.startsWith);
      if (i >= organizationMaxDirectories ||
          path.substring(root.length).split('/').length >
              organizationMaxDepth) {
        throw StateError(
          'Too many files or directories. Select a smaller folder.'.tl,
        );
      }
      final entries = await _read(path, cancelToken);
      _listing[path] = entries;
      files.addAll(entries);
      if (files.length > organizationMaxEntries) {
        throw StateError(
          'Too many files or directories. Select a smaller folder.'.tl,
        );
      }
      queue.addAll(
        entries
            .where((entry) => entry.isDirectory && !entry.organizationBlocked)
            .map((entry) => entry.path),
      );
      onProgress(i + 1);
    }
    if (cancelToken.isCancelled) throw cancelToken.cancelError!;
    _roots = List.unmodifiable(roots);
    return files;
  }

  Future<String> preview(
    List<OrganizationChange> changes, {
    List<OrganizationExpectedWork> expectedWorks = const [],
  }) async {
    _projection = null;
    if (_roots.isEmpty || _executing) {
      throw StateError('Start a new organization scan.'.tl);
    }
    _before ??= await _current.inspectOrganization(
      _roots,
      organizationTree(_listing),
    );
    final plan = await OrganizationProjection.make(
      _current,
      _roots,
      _listing,
      _before!,
      changes,
      libraryDirectories: library.directories,
      expectedWorks: expectedWorks,
      backupCandidates: _backupCandidates,
    );
    _projection = plan;
    return plan.summary();
  }

  /// 逐目录复核。文件变化、同名目标和目录结构变化均要求重新预览。
  Future<void> _verify(OrganizationProjection plan) async {
    if (library is OrganizationFolder) {
      final storage = RemoteStorageAccounts.instance;
      final account = storage.account(library.accountId);
      if (account == null ||
          OrganizationLog.accountIdentity(_store.account) !=
              OrganizationLog.accountIdentity(account)) {
        throw StateError(
          'Cloud storage account changed. Select the folder again.'.tl,
        );
      }
    }
    // 选择目录后可能又创建了漫画库。不能绕过另一个库的收藏与进度迁移。
    for (final other in RemoteStorageAccounts.instance.mountableLibraries) {
      if (other.accountId != library.accountId || other.id == library.id) {
        continue;
      }
      if (other.directories.any(
        (root) => plan.changes.any(
          (change) =>
              change.destination.startsWith(root) ||
              (change.source?.path.startsWith(root) ?? false),
        ),
      )) {
        throw StateError(
          'These changes also affect “@name”. Select a folder that belongs to just one library.'
              .tlParams({'name': other.name}),
        );
      }
    }
    final caps = await capabilities();
    if (plan.changes.any(
      (change) => change.source == null
          ? !caps.create
          : !caps.move || !canMove(change.source!),
    )) {
      throw organizationUnsupported;
    }
    // 子目录可能只是上层作品的一个版本或章节，局部预览无法覆盖整本书的记录。
    for (final root in _roots) {
      if (library.directories.contains(root)) continue;
      final parts = root.split('/');
      final name = parts[parts.length - 2];
      final parent = root.substring(0, root.length - name.length - 1);
      if (library.directories.contains(parent)) continue;
      if (isRemoteComicChapterName(name) ||
          isRemoteComicEditionDirectory(
            name,
            parent: parts[parts.length - 3],
          ) ||
          (await _read(
            parent,
          )).any((entry) => entry.name.toLowerCase() == 'metadata.json')) {
        throw StateError(
          'Select the parent work folder before applying changes: @path'
              .tlParams({'path': parent}),
        );
      }
    }
    final pending = _current.metadataPendingStatuses
        .map((item) => item.comicId)
        .toSet();
    final createdMetadata = {
      if (pending.isNotEmpty)
        for (final change in plan.changes)
          if (change.source == null) change.destination,
    };
    for (final book in plan.before) {
      if (pending.contains(book.id) &&
          (createdMetadata.contains(book.metadataPath) ||
              plan.moves.containsKey(book.archive) ||
              plan.moves.containsKey(book.metadataPath) ||
              book.images.any(plan.moves.containsKey) ||
              book.volumes.any(
                (volume) => plan.moves.containsKey(volume.id),
              ))) {
        throw StateError(
          'Metadata updates are pending for @title.'.tlParams({
            'title': book.title,
          }),
        );
      }
    }
    for (final path in plan.checkDirectories) {
      Map<String, Object> versions(List<RemoteEntry> entries) => {
        for (final entry in entries)
          entry.path: (
            entry.isDirectory,
            entry.size,
            entry.eTag,
            entry.modifiedAt,
            entry.organizationVersion,
            entry.organizationBlocked,
          ),
      };
      if (!mapEquals(versions(_listing[path]!), versions(await _read(path)))) {
        throw StateError(
          'Directory changed. Scan again: @path'.tlParams({'path': path}),
        );
      }
    }
  }

  /// 重新列出变动目录，按网盘实况复查识别结果。中断时只关联已确认移完的作品。
  Future<Map<String, RemoteEntry>> _readBack(
    OrganizationProjection plan,
    int completed,
  ) async {
    final observed = {..._listing};
    final actual = <String, RemoteEntry>{};
    for (final directory in {
      ...plan.checkDirectories,
      ...plan.createDirectories,
      ...plan.changedDirectories,
    }) {
      final entries = await _read(directory);
      observed[directory] = entries;
      for (final entry in entries) {
        actual[entry.path] = entry;
      }
    }
    final confirmed = plan.changes.take(completed);
    final created = {
      for (final change in confirmed)
        if (change.source == null) change.destination,
    };
    for (final change in confirmed) {
      final file = actual[change.destination];
      final source = change.source;
      final expectedSize = source == null
          ? utf8.encode(change.content!).length
          : source.size;
      if (file == null ||
          file.isDirectory ||
          file.size != null &&
              expectedSize != null &&
              file.size != expectedSize ||
          source != null &&
              actual.containsKey(source.path) &&
              !(change.isMetadataBackup && created.contains(source.path))) {
        throw StateError(
          'Remote verification failed: @path'.tlParams({
            'path': change.destination,
          }),
        );
      }
    }
    final books = await _current.inspectOrganization(
      _roots,
      organizationTree(observed),
    );
    if (completed == plan.changes.length) {
      final predicted = {for (final book in plan.after) book.id: book};
      for (final book in books) {
        final expected = predicted.remove(book.id);
        if (expected == null ||
            expected.metadataPath != book.metadataPath ||
            expected.archive != book.archive ||
            !listEquals(expected.images, book.images) ||
            !listEquals(
              expected.volumes.map((v) => (v.id, v.edition)).toList(),
              book.volumes.map((v) => (v.id, v.edition)).toList(),
            )) {
          throw StateError('Library configuration changed. Scan again.'.tl);
        }
      }
      if (predicted.isNotEmpty) {
        throw StateError('Library configuration changed. Scan again.'.tl);
      }
    } else if (library is! OrganizationFolder) {
      final moved = {
        for (final change in confirmed)
          if (change.source case final file?) file.path: change.destination,
      };
      final finished = plan.before.where((book) {
        final paths = [
          ?book.archive,
          ...book.images,
          for (final volume in book.volumes) volume.id,
        ].where(plan.moves.containsKey);
        return paths.isNotEmpty && paths.every(moved.containsKey);
      }).toList();
      final links = await OrganizationLinks.prepare(
        library.sourceKey,
        finished,
        books,
        moved,
      );
      await links.apply();
    }
    return actual;
  }

  Future<String> execute(
    List<OrganizationChange> changes, {
    required void Function(int) onProgress,
  }) async {
    final plan = _projection;
    if (_executing ||
        plan == null ||
        !plan.matches(changes) ||
        changes.isEmpty) {
      throw StateError('Preview the selected changes again.'.tl);
    }
    final engine = _current;
    _projection = null;
    _executing = true;
    var attempted = false;
    var verified = false;
    var completed = 0;
    var refreshed = false;
    final pendingBackups = <String, String>{};
    String? verifyingMetadata;
    final log = OrganizationLog(library);
    try {
      await engine.organize(() async {
        await _verify(plan);
        final links = library is OrganizationFolder
            ? null
            : await OrganizationLinks.prepare(
                library.sourceKey,
                _before!,
                plan.after,
                plan.moves,
                metadataSubjects: plan.metadataSubjects,
              );
        await log.begin(
          _roots,
          plan.changes,
          account: engine.organizationStore.account,
        );
        try {
          for (final directory in plan.createDirectories) {
            attempted = true;
            await _run(() => _store.mkdirForOrganization(directory));
            if ((await _read(directory)).isNotEmpty) {
              throw StateError(
                'Directory changed. Scan again: @path'.tlParams({
                  'path': directory,
                }),
              );
            }
            await log.createdDirectory(directory);
          }
          for (final change in plan.changes) {
            attempted = true;
            final source = change.source;
            final path = change.destination;
            if (source != null) {
              if (change.isMetadataBackup) {
                pendingBackups[change.groupId] = path;
              }
              await _run(() => _store.moveForOrganization(source, path));
            } else {
              final content = change.content!;
              await _run(() => _store.createOrganizationText(path, content));
              // 上传回执或临时文件校验不能证明最终路径上的资料与预览一致。
              // 每份新资料只回读一次，确认前保留备份提示，也不继续下一项写入。
              verifyingMetadata = path;
              final saved = await _run(() => _store.readText(path));
              if (saved.content != content) {
                throw StateError(MetadataWriteStage.readBack.message.tl);
              }
              verifyingMetadata = null;
              pendingBackups.remove(change.groupId);
            }
            await log.completed(path);
            onProgress(++completed);
          }
          final actual = await _readBack(plan, completed);
          verified = true;
          await links?.apply();
          await log.finish(plan.changes.map((c) => actual[c.destination]!));
        } catch (error) {
          // 网络超时后写入结果可能未知，绝不自动重放，也不伪造撤销记录。
          final hint = error is RemoteStorageException
              ? error.organizationPath
              : null;
          final location = hint != null && _roots.any(hint.startsWith)
              ? hint
              : null;
          final stage = verifyingMetadata != null
              ? MetadataWriteStage.readBack
              : error is RemoteStorageException
              ? error.metadataStage
              : null;
          await log.interrupted(verified, location, stage);
          // 部分回读也可能因同一次断网而失败，先记录原始异常中的中间路径。
          var incomplete = false;
          if (completed > 0 && completed < plan.changes.length) {
            try {
              await _readBack(plan, completed);
            } catch (_) {
              incomplete = true;
            }
          }
          final reason =
              (verified
                      ? 'Remote files verified. Local record migration or logging failed. Check organization history.'
                      : 'Stopped after @count confirmed operations. Check organization history and rescan.')
                  .tlParams({'count': completed});
          throw StateError(
            [
              reason,
              if (pendingBackups.isNotEmpty)
                'Metadata replacement was interrupted. Check the .bak files before refreshing the library: @paths'
                    .tlParams({'paths': pendingBackups.values.join('\n')}),
              if (stage != null) stage.message.tl,
              if (verifyingMetadata case final path?)
                'Remote verification failed: @path'.tlParams({'path': path}),
              if (error is RemoteStorageException &&
                  (error.code == 'source_changed' ||
                      error.code == 'conflict' ||
                      stage == null &&
                          error.code == 'organization_unconfirmed'))
                error.message,
              if (location != null)
                'Check this intermediate path: @path'.tlParams({
                  'path': location,
                }),
              if (incomplete)
                'Could not verify all completed moves. Check the files and reading records before trying again.'
                    .tl,
            ].join('\n'),
          );
        }
      });
    } finally {
      _executing = false;
      if (attempted) {
        _roots = const [];
        // 备份可能已生效而新资料还未确认，避免将中间状态发布到书库。
        if (library is! OrganizationFolder &&
            pendingBackups.isEmpty &&
            identical(RemoteLibraryEngines.find(library.sourceKey), engine)) {
          final refresh = await engine.refreshAfterOrganization();
          refreshed = !refresh.error && engine.failedPaths.isEmpty;
        }
      }
      if (_disposed && library is OrganizationFolder) await engine.cancel();
    }
    if (library is OrganizationFolder) {
      return 'Verified @count file changes in the selected folder.'.tlParams({
        'count': completed,
      });
    }
    return (refreshed
            ? 'Verified @count file changes and refreshed the library.'
            : 'Verified @count file changes. Library refresh is incomplete. Run a full refresh.')
        .tlParams({'count': completed});
  }
}
