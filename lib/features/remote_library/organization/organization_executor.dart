import 'dart:convert';

import 'package:flutter/foundation.dart' show mapEquals, setEquals;
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import '../remote_library_engine.dart';
import 'organization_plan.dart';

String _parent(String file) => file.substring(0, file.lastIndexOf('/') + 1);

const organizationMetadataFields = {
  'title',
  'author',
  'tags',
  'description',
  'chapters',
  'bangumiSubjectId',
};

Map<String, List<RemoteLibraryEntry>> organizationTree(
  Map<String, List<RemoteEntry>> listing,
) => {
  for (final folder in listing.entries)
    folder.key: [
      for (final entry in folder.value)
        if (!entry.organizationBlocked)
          RemoteLibraryEntry(
            name: entry.name,
            isDirectory: entry.isDirectory,
            modifiedAt: entry.modifiedAt,
            eTag: entry.eTag,
            size: entry.size,
          ),
    ],
};

/// 预览和实际执行共享同一份不可变操作清单。不能将模型回复解释成网盘指令。
class OrganizationProjection {
  OrganizationProjection._(
    this.changes,
    this.before,
    this.after,
    this.moves,
    this.metadataSubjects,
    this.checkDirectories,
    this.changedDirectories,
    this.createDirectories,
  );

  final List<OrganizationChange> changes;
  final List<OrganizationBook> before;
  final List<OrganizationBook> after;
  final Map<String, String> moves;
  final Map<String, int> metadataSubjects;
  final Set<String> checkDirectories;
  final Set<String> changedDirectories;
  final Set<String> createDirectories;

  bool matches(List<OrganizationChange> input) {
    if (changes.length != input.length) return false;
    for (var i = 0; i < input.length; i++) {
      final a = changes[i], b = input[i];
      if (a.groupId != b.groupId ||
          a.destination != b.destination ||
          a.content != b.content ||
          a.source != b.source) {
        return false;
      }
    }
    return true;
  }

  static Future<OrganizationProjection> make(
    RemoteLibraryEngine engine,
    List<String> roots,
    Map<String, List<RemoteEntry>> listing,
    List<OrganizationBook> before,
    List<OrganizationChange> input, {
    List<String>? libraryDirectories,
    List<OrganizationExpectedWork> expectedWorks = const [],
    Set<RemoteEntry> backupCandidates = const {},
  }) async {
    Never tooLarge() => throw StateError(
      'Too many files or directories. Select a smaller folder.'.tl,
    );

    final changes = List<OrganizationChange>.unmodifiable(input);
    final scanRoots = roots.toSet();
    final libraryRoots = engine.library.directories.toSet();
    final depthBases = libraryDirectories ?? engine.library.directories;
    final files = <String, RemoteEntry>{};
    final occupied = <String>{};
    // 受保护的条目不进入模拟树，但仍占用实际扫描额度。移动不改变条目总数。
    var entryCount = 0;
    if (listing.length > organizationMaxDirectories) tooLarge();
    for (final entries in listing.values) {
      entryCount += entries.length;
      if (entryCount > organizationMaxEntries) tooLarge();
      for (final entry in entries) {
        final key = entry.path.replaceFirst(RegExp(r'/$'), '').toLowerCase();
        occupied.add(key);
        if (!entry.isDirectory) files[entry.path] = entry;
      }
    }
    final shadow = organizationTree(listing);
    final check = <String>{};
    final changed = <String>{};
    final create = <String>{};
    final moves = <String, String>{};
    final metadata = <String, String>{};
    final subjects = <String, int>{};
    Never conflict(String path) => throw FormatException(
      'Invalid or conflicting organization target: @path'.tlParams({
        'path': path,
      }),
    );
    // 只有本次会话已读取并确认可以补齐的旧资料能备份。每组只允许一对
    // 备份和排他新建，不能将任意文件改成 .bak，也不能借备份腾出其他移动的目标。
    final backups = <String, String>{};
    final replacements = <String, String>{};
    for (final change in changes) {
      if (!change.isMetadataBackup) continue;
      final source = change.source!;
      if (!backupCandidates.contains(source) ||
          backups.containsKey(change.groupId)) {
        conflict(source.path);
      }
      backups[change.groupId] = source.path;
    }
    for (final change in changes) {
      final dest = change.destination;
      final source = change.source;
      final backup = source == null ? backups[change.groupId] : null;
      final parent = _parent(dest);
      final root = organizationRootForDirectory(parent, scanRoots);
      if (root == null ||
          !listing.containsKey(root) ||
          !validOrganizationPath(dest) ||
          dest
              .substring(root.length)
              .split('/')
              .any(
                (part) =>
                    isIgnoredComicStorageEntry(part) ||
                    part.trim().isEmpty ||
                    utf8.encode(part).length > 255,
              ) ||
          backup != dest && !occupied.add(dest.toLowerCase())) {
        conflict(dest);
      }
      final name = dest.split('/').last;
      if (source == null) {
        final content = change.content;
        if (content == null ||
            backup != dest && occupied.contains('${dest.toLowerCase()}.bak') ||
            name == 'metadata.json' && libraryRoots.contains(parent) ||
            !(name == 'metadata.json' || name.endsWith('.metadata.json'))) {
          conflict(dest);
        }
        final json = jsonDecode(content);
        if (json is! Map<String, dynamic> ||
            json.keys.any((key) => !organizationMetadataFields.contains(key)) ||
            json.containsKey('bangumiSubjectId') &&
                json['bangumiSubjectId'] == null ||
            json['chapters'] != null) {
          conflict(dest);
        }
        final parsed = ComicMetaData.fromJson(json);
        if (parsed.bangumiSubjectId case final id?) subjects[dest] = id;
        if (backup != null) {
          if (!moves.containsKey(backup) ||
              !backup.startsWith(root) ||
              parsed.bangumiSubjectId == null ||
              replacements.containsKey(backup)) {
            conflict(dest);
          }
          replacements[backup] = dest;
        }
        final title = parsed.title.trim();
        if (title.isEmpty) conflict(dest);
        metadata[dest] = title;
        if (++entryCount > organizationMaxEntries) tooLarge();
      } else {
        final path = source.path;
        if (source.organizationBlocked ||
            change.content != null ||
            !path.startsWith(root) ||
            files[path] != source ||
            moves.containsKey(path) ||
            !change.isMetadataBackup &&
                (comicFileExtension(source.name) != comicFileExtension(name) ||
                    !(isComicVolumeFileName(name) ||
                        isComicImageFileName(name) ||
                        (name.toLowerCase().endsWith('metadata.json') &&
                            source.name.toLowerCase().endsWith(
                              'metadata.json',
                            ))))) {
          conflict(path);
        }
        moves[path] = dest;
        check.add(_parent(path));
        changed.add(_parent(path));
      }
      var dir = root;
      for (final part in dest.substring(root.length).split('/')..removeLast()) {
        final next = '$dir$part/';
        if (!shadow.containsKey(next)) {
          if (!occupied.add('$dir$part'.toLowerCase())) conflict(next);
          // 只有新目录需要额外检查深度，基准与会话扫描一致。
          // 库外目录借用的扫描器父路径绝不能替代实际选择范围。
          final base = depthBases.where(next.startsWith).firstOrNull;
          if (base == null) conflict(next);
          entryCount++;
          if (shadow.length >= organizationMaxDirectories ||
              entryCount > organizationMaxEntries ||
              next.substring(base.length).split('/').length >
                  organizationMaxDepth) {
            tooLarge();
          }
          if (listing.containsKey(dir)) check.add(dir);
          shadow[dir]!.add(RemoteLibraryEntry(name: part, isDirectory: true));
          shadow[next] = [];
          create.add(next);
        }
        dir = next;
      }
      if (listing.containsKey(dir)) check.add(dir);
      changed.add(dir);
      if (source == null) continue;
      shadow[dir]!.add(
        RemoteLibraryEntry(
          name: name,
          isDirectory: false,
          size: source.size,
          eTag: source.eTag,
          modifiedAt: source.modifiedAt,
        ),
      );
    }
    for (final path in backups.values) {
      if (!replacements.containsKey(path)) conflict(path);
    }
    for (final dir in changed) {
      shadow[dir]!.removeWhere(
        (file) => !file.isDirectory && moves.containsKey('$dir${file.name}'),
      );
    }
    // 先移走原件，再加入新建资料，不能把原路径上新建的同名文件一并删掉。
    for (final path in metadata.keys) {
      shadow[_parent(path)]!.add(
        RemoteLibraryEntry(name: path.split('/').last, isDirectory: false),
      );
    }
    final after = await engine.inspectOrganization(roots, shadow);
    final byMetadata = <String, List<OrganizationBook>>{};
    if (expectedWorks.isNotEmpty || replacements.isNotEmpty) {
      for (final book in after) {
        (byMetadata[book.metadataPath] ??= []).add(book);
      }
    }
    if (expectedWorks.isNotEmpty) {
      // 文件可见不代表归组正确。逐部核对实际扫描到的作品、完整卷集和版本，
      // 包含原本已在目标目录、不需要移动的卷，避免混入未选作品。
      final checked = <String>{};
      for (final expected in expectedWorks) {
        final book = byMetadata[expected.metadataPath]?.singleOrNull;
        if (!checked.add(expected.metadataPath) ||
            book == null ||
            book.volumes.isEmpty ||
            book.volumes.length != expected.editions.length ||
            !mapEquals(expected.editions, {
              for (final volume in book.volumes) volume.id: volume.edition,
            })) {
          throw StateError(
            'The library could not recognize all volumes and editions of “@title” as planned. Review the target folders.'
                .tlParams({'title': expected.title}),
          );
        }
      }
    }
    final targets = {for (final book in after) book.metadataPath};
    for (final path in metadata.keys) {
      if (!targets.contains(path)) conflict(path);
    }
    // 实际扫描会在识别完目录后加载元数据。模拟时只使用本次新建的标题，不回源。
    for (var i = 0; i < after.length; i++) {
      final book = after[i];
      final title = metadata[book.metadataPath];
      if (title == null || title == book.title) continue;
      after[i] = (
        id: book.id,
        title: title,
        archive: book.archive,
        metadataPath: book.metadataPath,
        volumes: book.volumes,
        images: book.images,
      );
    }
    // 已经可读的正文不能因目录标记、冲突归组等从目录中消失。
    Iterable<String> members(OrganizationBook book) sync* {
      if (book.archive case final path?) yield path;
      for (final volume in book.volumes) {
        yield volume.id;
      }
      yield* book.images;
    }

    if (replacements.isNotEmpty) {
      // 不能凭组号或同名书名转移元数据。原件和新文件必须都属于唯一作品，
      // 且原作品全部正文经过本批移动后恰好组成目标作品，不接受合并、拆分。
      final originals = <String, List<OrganizationBook>>{};
      for (final book in before) {
        (originals[book.metadataPath] ??= []).add(book);
      }
      for (final entry in replacements.entries) {
        final original = originals[entry.key]?.singleOrNull;
        final target = byMetadata[entry.value]?.singleOrNull;
        if (original == null || target == null) conflict(entry.key);
        final mapped = {
          for (final path in members(original)) moves[path] ?? path,
        };
        if (mapped.isEmpty || !setEquals(mapped, members(target).toSet())) {
          conflict(entry.key);
        }
      }
    }

    final visible = after.expand(members).toSet();
    for (final file in before.expand(members)) {
      final target = moves[file] ?? file;
      if (!visible.contains(target)) {
        throw StateError(
          'This change would hide a comic file: @path'.tlParams({
            'path': target,
          }),
        );
      }
    }
    for (final entry in moves.entries) {
      if (isComicVolumeFileName(entry.value) &&
          !visible.contains(entry.value)) {
        conflict(entry.value);
      }
    }
    return OrganizationProjection._(
      changes,
      before,
      after,
      moves,
      subjects,
      check,
      changed,
      create,
    );
  }

  String summary() {
    final volumes = after.fold<int>(
      0,
      (total, book) => total + book.volumes.length,
    );
    return 'Works: @before → @after · Volumes: @volumes · New folders: @dirs'
        .tlParams({
          'before': before.length,
          'after': after.length,
          'volumes': volumes,
          'dirs': createDirectories.length,
        });
  }
}
