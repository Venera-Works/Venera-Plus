import 'package:path/path.dart' as p;
import 'package:venera_plus/features/comic_source/comic_source.dart'
    show ComicChapters;
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/file_system.dart';

const _safPathPrefix = 'android://';

class LocalComicVolumeWork {
  LocalComicVolumeWork._(this.root, this.title, this.family, this.chapters);

  final Directory root;
  final String title;

  /// 平铺系列的旁车前缀。作品目录使用根目录旁车。
  final String? family;
  final ComicChapters chapters;

  /// 从目录项识别当前目录的分卷。批量导入由调用方探测其他作品目录。
  static Future<List<LocalComicVolumeWork>> discover(
    Directory root, {
    bool libraryRoot = false,
    Future<List<FileSystemEntity>> Function(Directory)? readEntries,
  }) async {
    if (!root.path.startsWith(_safPathPrefix) &&
        await FileSystemEntity.isLink(p.normalize(root.path))) {
      return [];
    }
    final entries = await _VolumeDirectory.read(root, readEntries);
    if (entries.hasPages) return [];
    final editions = <_LocalVolume>[];
    final childEntries = <String, _VolumeDirectory>{};
    for (final directory in entries.directories) {
      final name = _entryName(directory);
      if (!entries.hasMetadata && !isComicEditionDirectory(name)) continue;
      final child = await _VolumeDirectory.read(directory, readEntries);
      childEntries[directory.path] = child;
      if (child.hasPages || child.directories.isNotEmpty || child.hasMetadata) {
        continue;
      }
      editions.addAll([
        for (final volume in child.volumes)
          _LocalVolume('$name/${volume.id}', edition: name),
      ]);
    }
    if (entries.volumes.length + editions.length < 2) return [];
    if (!libraryRoot) {
      // 章节子目录含有正文图片时，沿用图片漫画的导入方式。
      for (final directory in entries.directories) {
        final child =
            childEntries[directory.path] ??
            await _VolumeDirectory.read(directory, readEntries);
        if (child.hasPages) return [];
      }
    }

    final title = _workTitle(root);
    final members = [
      for (final volume in entries.volumes)
        editions.isEmpty ? volume : volume.withEdition(title),
      ...editions,
    ];
    final seriesKeys = members.map((volume) => volume.seriesKey).toSet();
    final namedSeries = seriesKeys.where((key) => key.isNotEmpty).length;
    // 多个明确系列共用库根时，按系列前缀匹配各自的旁车。
    final hasWorkMarker =
        entries.hasMetadata && (!libraryRoot || namedSeries <= 1);
    if (hasWorkMarker ||
        members.every((volume) => volume.name.numbered) &&
            namedSeries <= 1 &&
            (!libraryRoot || editions.isNotEmpty && !seriesKeys.contains(''))) {
      return [_build(root, title, null, members)];
    }

    final families = <String, List<_LocalVolume>>{};
    for (final volume in entries.volumes) {
      final key = volume.seriesKey;
      if (volume.name.numbered && key.isNotEmpty) {
        (families[key] ??= []).add(volume);
      }
    }
    return [
      for (final volumes in families.values)
        if (volumes.length >= 2)
          _build(
            root,
            volumes.first.name.series,
            volumes.first.name.series,
            volumes,
          ),
    ];
  }

  static LocalComicVolumeWork _build(
    Directory root,
    String title,
    String? family,
    List<_LocalVolume> volumes,
  ) {
    final sorted = separateComicVolumeEditions(
      volumes,
      (volume, edition) => volume.withEdition(edition),
    );
    return LocalComicVolumeWork._(
      root,
      title,
      family,
      ComicChapters.fromJson(comicVolumeChapters(sorted)),
    );
  }
}

/// 将已有分卷的相对标识还原为本机或 SAF 文件，也可用于生成复制目标。
File localComicVolumeFile(Directory root, String relativePath) {
  final components = relativePath.split('/');
  final saf = root.path.startsWith(_safPathPrefix);
  if (components.any((name) => !_isPathComponent(name))) {
    throw FormatException('Invalid file name', relativePath);
  }
  if (saf) {
    final prefix = root.path.endsWith('/') ? root.path : '${root.path}/';
    return File('$prefix$relativePath');
  }
  var resolved = root.path;
  if (FileSystemEntity.isLinkSync(p.normalize(resolved))) {
    throw FormatException('Invalid file name', relativePath);
  }
  for (final component in components) {
    resolved = p.join(resolved, component);
    if (FileSystemEntity.isLinkSync(resolved)) {
      throw FormatException('Invalid file name', relativePath);
    }
  }
  return File(resolved);
}

bool _isPathComponent(String name) {
  try {
    validateFileNameComponent(name);
  } on FormatException {
    return false;
  }
  return !Platform.isWindows || !name.endsWith('.') && !name.endsWith(' ');
}

String _entryName(FileSystemEntity entry) =>
    entry.path.startsWith(_safPathPrefix)
    ? p.posix.basename(entry.path)
    : entry.name;

String _workTitle(Directory root) {
  if (root.path.startsWith(_safPathPrefix)) {
    final tree = root.path.substring(_safPathPrefix.length);
    final part = tree.substring(tree.indexOf(':') + 1);
    if (part.isNotEmpty) return p.posix.basename(part);
  }
  return root.name;
}

class _VolumeDirectory {
  final volumes = <_LocalVolume>[];
  final directories = <Directory>[];
  bool hasMetadata = false;
  bool hasPages = false;

  static Future<_VolumeDirectory> read(
    Directory root,
    Future<List<FileSystemEntity>> Function(Directory)? readEntries,
  ) async {
    final result = _VolumeDirectory();
    final entries = readEntries == null
        ? root.list(followLinks: false)
        : Stream.fromIterable(await readEntries(root));
    await for (final entity in entries) {
      if (entity is! File && entity is! Directory) continue;
      final name = _entryName(entity);
      if (isIgnoredComicStorageEntry(name) || !_isPathComponent(name)) continue;
      if (entity is Directory) {
        result.directories.add(entity);
      } else if (isComicVolumeFileName(name)) {
        result.volumes.add(_LocalVolume(name));
      } else if (name.toLowerCase() == 'metadata.json') {
        result.hasMetadata = true;
      } else if (isComicImageFileName(name) && !isComicCoverFileName(name)) {
        result.hasPages = true;
      }
    }
    result.volumes.sort((a, b) => compareComicFileNames(a.id, b.id));
    result.directories.sort((a, b) => compareComicFileNames(a.path, b.path));
    return result;
  }
}

class _LocalVolume implements ComicVolumeEntry {
  _LocalVolume(this.id, {this.edition = ''});

  @override
  final String id;
  @override
  final String edition;
  @override
  late final ComicVolumeName name = ComicVolumeName.parse(id);
  late final String seriesKey = comicSeriesKey(name.series);

  @override
  String get title => name.title;

  _LocalVolume withEdition(String edition) =>
      _LocalVolume(id, edition: edition);
}
