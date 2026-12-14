import 'dart:async' show Future;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/image_provider/base_image_provider.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/missing_download_page.dart';

import 'local_comic_document.dart';
import 'local_comic_volume_work.dart';
import 'local_comic_image.dart' as image_provider;

class LocalComicImageProvider
    extends BaseImageProvider<image_provider.LocalComicImageProvider> {
  LocalComicImageProvider(LocalComic comic, {int? version})
    : this._(
        comic.id,
        comic.comicType,
        version ??
            LocalManager().indexedCoverVersion(comic.id, comic.comicType),
        comic.comicType == ComicType.local
            ? comic.createdAt.millisecondsSinceEpoch
            : null,
        (checkStop) => readLocalComicCover(comic, checkStop: checkStop),
      );

  LocalComicImageProvider.indexedFile({
    required String id,
    required ComicType type,
    required int version,
    required String directory,
    required String cover,
    int? createdAtMs,
  }) : this._(
         id,
         type,
         version,
         createdAtMs,
         (checkStop) => _readDirectoryCover(directory, cover, checkStop),
       );

  const LocalComicImageProvider._(
    this.id,
    this.type,
    this.version,
    this.createdAtMs,
    this._read,
  );

  final String id;
  final ComicType type;
  final int version;
  final int? createdAtMs;
  final Future<({Uint8List bytes, String extension})> Function(
    void Function() checkStop,
  )
  _read;

  Future<Uint8List> readBytes({void Function()? checkStop}) async {
    void checkVersion() {
      checkStop?.call();
      if (version != LocalManager().indexedCoverVersion(id, type)) {
        throw StateError('Local cover changed during loading');
      }
    }

    checkVersion();
    final result = await _read(checkVersion);
    checkVersion();
    return result.bytes;
  }

  @override
  Future<Uint8List> load(chunkEvents, checkStop) =>
      readBytes(checkStop: checkStop);

  @override
  Future<LocalComicImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  String get key => 'local:${type.value}:$version:$id';
}

Future<({Uint8List bytes, String extension})> readLocalComicCover(
  LocalComic comic, {
  void Function()? checkStop,
}) async {
  final cloud = comic.cloudOriginal;
  if (cloud == null) {
    return _readDirectoryCover(comic.baseDir, comic.cover, checkStop);
  }
  final root = Directory(comic.baseDir);
  final configured = comic.cover.isEmpty
      ? null
      : localComicVolumeFile(root, comic.cover);
  if (configured != null && await configured.exists()) {
    checkStop?.call();
    return (
      bytes: await readFileBytesChecked(configured),
      extension: comicFileExtension(configured.name),
    );
  }
  final ids = comic.chapters?.ids ?? const [''];
  final tried = <String>{};
  for (final id in ids) {
    final chapter = cloud.chapters[id];
    if (chapter == null) continue;
    checkStop?.call();
    if (chapter.originalPath case final path? when chapter.complete) {
      if (!tried.add(path)) continue;
      final original = localComicVolumeFile(root, path);
      if (await original.exists()) {
        return (await LocalComicDocument.inspect(original)).readCover();
      }
      continue;
    }
    final pages = await LocalComicDocument.cloudImageKeys(comic, id);
    final page = pages
        .where((key) => !key.startsWith(missingDownloadPagePrefix))
        .firstOrNull;
    if (page == null) continue;
    return (
      bytes: await readLocalComicPage(page, checkStop: checkStop),
      extension: localComicPageExtension(page),
    );
  }
  throw FileSystemException('Cover not found', comic.baseDir);
}

Future<({Uint8List bytes, String extension})> _readDirectoryCover(
  String directory,
  String cover,
  void Function()? checkStop,
) async {
  final root = Directory(directory);
  final configured = cover.isEmpty ? null : root.joinFile(cover);
  final file = configured != null && await configured.exists()
      ? configured
      : await root.exists()
      ? await _inferCover(root)
      : null;
  if (file == null) throw FileSystemException('Cover not found', directory);
  checkStop?.call();
  return (
    bytes: await readFileBytesChecked(file),
    extension: comicFileExtension(file.name),
  );
}

Future<File?> _inferCover(Directory directory) async {
  final entries = await directory.list().toList();
  final rootImages = sortedComicImageEntries(
    entries.whereType<File>(),
    nameOf: (file) => file.name,
  );
  final rootCover = findNamedComicCover(
    rootImages,
    nameOf: (file) => file.name,
  );
  if (rootCover != null) return rootCover;
  if (rootImages.isNotEmpty) return rootImages.first;

  final directories =
      entries
          .whereType<Directory>()
          .where((entry) => !isIgnoredComicStorageEntry(entry.name))
          .toList()
        ..sort((a, b) => compareComicFileNames(a.name, b.name));
  for (final chapter in directories) {
    final images = sortedComicImageEntries(
      (await chapter.list().toList()).whereType<File>(),
      nameOf: (file) => file.name,
    );
    final chapterCover = findNamedComicCover(
      images,
      nameOf: (file) => file.name,
    );
    if (chapterCover != null) return chapterCover;
    if (images.isNotEmpty) return images.first;
  }
  return null;
}
