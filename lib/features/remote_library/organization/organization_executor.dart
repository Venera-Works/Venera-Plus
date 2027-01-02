import 'dart:convert';

import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import '../remote_library_engine.dart';
import 'organization_plan.dart';

String _parent(String file) => file.substring(0, file.lastIndexOf('/') + 1);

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
    this.checkDirectories,
    this.changedDirectories,
    this.createDirectories,
  );

  final List<OrganizationChange> changes;
  final List<OrganizationBook> before;
  final List<OrganizationBook> after;
  final Map<String, String> moves;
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
    Never conflict(String path) => throw FormatException(
      'Invalid or conflicting organization target: @path'.tlParams({
        'path': path,
      }),
    );
    for (final change in changes) {
      final dest = change.destination;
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
          !occupied.add(dest.toLowerCase())) {
        conflict(dest);
      }
      final name = dest.split('/').last;
      final source = change.source;
      if (source == null) {
        final content = change.content;
        if (content == null ||
            name == 'metadata.json' && libraryRoots.contains(parent) ||
            !(name == 'metadata.json' || name.endsWith('.metadata.json'))) {
          conflict(dest);
        }
        final json = jsonDecode(content);
        if (json is! Map<String, dynamic> ||
            json.keys.any(
              (key) => !const {
                'title',
                'author',
                'tags',
                'description',
                'chapters',
              }.contains(key),
            ) ||
            json['chapters'] != null) {
          conflict(dest);
        }
        final title = ComicMetaData.fromJson(json).title.trim();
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
            comicFileExtension(source.name) != comicFileExtension(name) ||
            !(isComicVolumeFileName(name) ||
                isComicImageFileName(name) ||
                (name.toLowerCase().endsWith('metadata.json') &&
                    source.name.toLowerCase().endsWith('metadata.json')))) {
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
      shadow[dir]!.add(
        RemoteLibraryEntry(
          name: name,
          isDirectory: false,
          size: source?.size,
          eTag: source?.eTag,
          modifiedAt: source?.modifiedAt,
        ),
      );
    }
    for (final dir in changed) {
      shadow[dir]!.removeWhere(
        (file) => !file.isDirectory && moves.containsKey('$dir${file.name}'),
      );
    }
    final after = await engine.inspectOrganization(roots, shadow);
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
