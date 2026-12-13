import 'dart:convert';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/features/local_comics/local_comic_document.dart';
import 'package:venera_plus/features/local_comics/local_comic_metadata_rules.dart';
import 'package:venera_plus/features/local_comics/local_comic_volume_work.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/log.dart';

import 'document_import.dart';

abstract final class VolumeImport {
  static const _titleFileName = '.venera-volume-title';

  static Future<void> copyAndRegister(
    LocalComicVolumeWork work, {
    required DocumentImportCancellation cancellation,
    required Future<void> Function(LocalComic comic) registerComic,
  }) async {
    cancellation.throwIfCancelled();
    final rootFiles = await _listFiles(work.root);
    final sourceFiles = {work.root.path: rootFiles};
    Future<({File? metadata, File? cover})> sidecars(
      Directory directory,
      String? prefix,
    ) async {
      final files = sourceFiles[directory.path] ??= await _listFiles(directory);
      return DocumentImportSession.matchSidecars(files, prefix);
    }

    final workSidecars = DocumentImportSession.matchSidecars(
      rootFiles,
      work.family,
    );
    final title = await _fallbackTitle(work, rootFiles);
    cancellation.throwIfCancelled();
    final directory = DocumentImportSession.allocateDirectory(
      LocalManager().path,
      title,
    );
    try {
      if (workSidecars.metadata case final metadata?) {
        await DocumentImportSession.copyFile(
          metadata,
          directory.joinFile('metadata.json'),
          cancellation: cancellation,
        );
      }
      if (workSidecars.cover case final cover?) {
        await DocumentImportSession.copyFile(
          cover,
          directory.joinFile('cover.${comicFileExtension(cover.name)}'),
          requireNonEmpty: true,
          cancellation: cancellation,
        );
      }

      final ids = work.chapters.ids.toList();
      final preparedDirectories = {directory.path};
      for (final id in ids) {
        cancellation.throwIfCancelled();
        final original = localComicVolumeFile(work.root, id);
        final target = localComicVolumeFile(directory, id);
        final targetParent = target.parent;
        final memberSidecars = await sidecars(original.parent, original.name);
        if (preparedDirectories.add(targetParent.path)) {
          await targetParent.create(recursive: true);
        }
        await DocumentImportSession.copyFile(
          original,
          target,
          requireNonEmpty: true,
          cancellation: cancellation,
        );
        if (memberSidecars.metadata case final metadata?) {
          await DocumentImportSession.copyFile(
            metadata,
            targetParent.joinFile(metadata.name),
            cancellation: cancellation,
          );
        }
        if (memberSidecars.cover case final cover?) {
          await DocumentImportSession.copyFile(
            cover,
            targetParent.joinFile(cover.name),
            requireNonEmpty: true,
            cancellation: cancellation,
          );
        }
      }
      // 用管理目录的分组与顺序入库，恢复扫描会读到同一份结构。
      cancellation.throwIfCancelled();
      final copied = await LocalComicVolumeWork.discover(directory);
      if (copied.length != 1 ||
          copied.single.family != null ||
          copied.single.chapters.length != ids.length ||
          !setEquals(copied.single.chapters.ids.toSet(), ids.toSet())) {
        throw const FormatException(
          'The copied volumes do not match the selected work',
        );
      }
      if (copied.single.title != title) {
        // 目录改名后保留原书名，作品级 metadata.json 仍可由刮削创建。
        await directory
            .joinFile(_titleFileName)
            .writeAsString(title, flush: true);
      }
      final comic = await read(copied.single, cancellation: cancellation);
      cancellation.throwIfCancelled();
      DocumentImportSession.checkTitle(comic.title, matchDirectory: false);
      await registerComic(comic);
    } catch (_) {
      await directory.deleteIgnoreError(recursive: true);
      rethrow;
    }
  }

  static Future<LocalComic> read(
    LocalComicVolumeWork work, {
    required DocumentImportCancellation cancellation,
    DateTime? createdAt,
    String? id,
    Future<List<FileSystemEntity>> Function(Directory)? readEntries,
  }) async {
    cancellation.throwIfCancelled();
    final directory = work.root;
    final files = await _listFiles(directory, readEntries);
    final sidecars = DocumentImportSession.matchSidecars(files, work.family);
    var metadata = ComicMetaData(
      title: await _fallbackTitle(work, files),
      author: '',
      tags: const [],
    );
    if (sidecars.metadata case final file?) {
      try {
        metadata = mergeLocalComicMetadata(
          metadata,
          decodeLocalComicMetadata(
            utf8.decode(await readFileBytesChecked(file)),
          ),
          useChapterRanges: false,
        );
      } on FormatException catch (error) {
        Log.warning('Local comic metadata', '忽略 ${file.path}：$error');
      }
    }

    final String coverName;
    if (sidecars.cover case final cover?) {
      coverName = cover.name;
    } else {
      final firstId = work.chapters.ids.first;
      final original = localComicVolumeFile(directory, firstId);
      final memberFiles = original.parent.path == directory.path
          ? files
          : await _listFiles(original.parent, readEntries);
      final memberSidecars = DocumentImportSession.matchSidecars(
        memberFiles,
        original.name,
      );
      cancellation.throwIfCancelled();
      final cover =
          memberSidecars.cover ??
          await DocumentImportSession.writeOriginalCover(
            original,
            await LocalComicDocument.inspect(original),
            cancellation: cancellation,
          );
      coverName =
          '${firstId.substring(0, firstId.lastIndexOf('/') + 1)}${cover.name}';
    }
    cancellation.throwIfCancelled();
    return LocalComic(
      id: id ?? LocalManager().findValidId(ComicType.local),
      title: metadata.title.trim(),
      subtitle: metadata.author,
      tags: metadata.tags,
      directory: directory.name,
      chapters: work.chapters,
      cover: coverName,
      comicType: ComicType.local,
      downloadedChapters: work.chapters.ids.toList(),
      createdAt: createdAt ?? DateTime.now(),
      description: metadata.description,
      bangumiSubjectId: metadata.bangumiSubjectId,
      isVolumeWork: true,
    );
  }

  static Future<String> _fallbackTitle(
    LocalComicVolumeWork work,
    List<File> files,
  ) async {
    if (work.family != null) return work.title;
    final file = files.where((file) => file.name == _titleFileName).firstOrNull;
    if (file == null) return work.title;
    try {
      final title = utf8.decode(await readFileBytesChecked(file)).trim();
      if (title.isNotEmpty) return title;
    } on FormatException catch (error) {
      Log.warning('Local comic metadata', '忽略 ${file.path}：$error');
    }
    return work.title;
  }

  static Future<List<File>> _listFiles(
    Directory directory, [
    Future<List<FileSystemEntity>> Function(Directory)? readEntries,
  ]) async {
    final entries = readEntries == null
        ? directory.list(followLinks: false)
        : Stream.fromIterable(await readEntries(directory));
    return (await entries.where((entry) => entry is File).cast<File>().toList())
      ..sort((a, b) => compareComicFileNames(a.name, b.name));
  }
}
