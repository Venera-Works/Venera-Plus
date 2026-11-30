import 'dart:async' show Future;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/foundation/image_provider/base_image_provider.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/missing_download_page.dart';

import 'local_comic_document.dart';
import 'local_comic_volume_work.dart';
import 'local_comic_image.dart' as image_provider;

class LocalComicImageProvider
    extends BaseImageProvider<image_provider.LocalComicImageProvider> {
  /// Image provider for normal image.
  ///
  /// [url] is the url of the image. Local file path is also supported.
  const LocalComicImageProvider(this.comic);

  final LocalComic comic;

  @override
  Future<Uint8List> load(chunkEvents, checkStop) async =>
      (await readLocalComicCover(comic, checkStop: checkStop)).bytes;

  @override
  Future<LocalComicImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  String get key =>
      "local${comic.id}${comic.comicType.value}"
      "${comic.cloudOriginal == null ? '' : ':${comic.createdAt.millisecondsSinceEpoch}:${comic.cover}'}";
}

Future<({Uint8List bytes, String extension})> readLocalComicCover(
  LocalComic comic, {
  void Function()? checkStop,
}) async {
  final root = Directory(comic.baseDir);
  final cloud = comic.cloudOriginal;
  final configured = comic.cover.isEmpty
      ? null
      : cloud == null
      ? comic.coverFile
      : localComicVolumeFile(root, comic.cover);
  if (configured != null && await configured.exists()) {
    checkStop?.call();
    return (
      bytes: await readFileBytesChecked(configured),
      extension: comicFileExtension(configured.name),
    );
  }
  if (cloud != null) {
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
  } else if (await root.exists()) {
    final inferred = await _inferCover(root);
    if (inferred != null) {
      checkStop?.call();
      return (
        bytes: await readFileBytesChecked(inferred),
        extension: comicFileExtension(inferred.name),
      );
    }
  }
  throw FileSystemException('Cover not found', comic.baseDir);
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
