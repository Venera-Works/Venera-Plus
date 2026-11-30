import 'dart:convert';
import 'dart:isolate';

import 'package:archive/archive_io.dart' as archive_io;
import 'package:enough_convert/enough_convert.dart';
import 'package:flutter_7zip/flutter_7zip.dart';
import 'package:path/path.dart' as path;
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/file_type.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:zip_flutter/zip_flutter.dart';
import 'document_import.dart';

/// Comic Book Archive. Currently supports CBZ, ZIP and 7Z formats.
abstract class CBZ {
  static Future<FileType> checkType(File file) async {
    var header = <int>[];
    await for (var bytes in file.openRead()) {
      header.addAll(bytes);
      if (header.length >= 32) break;
    }
    return detectFileType(header);
  }

  static Future<void> extractArchive(File file, Directory out) async {
    await extractArchiveForTesting(file, out);
  }

  static Future<void> extractArchiveForTesting(
    File file,
    Directory out, {
    Future<void> Function(String archivePath, String outputPath, int threads)?
    zipExtractor,
    Future<void> Function(String archivePath, String outputPath, int threads)?
    sevenZipExtractor,
    Future<void> Function(String archivePath, String outputPath)?
    dartZipExtractor,
  }) async {
    final zipExtract = zipExtractor ?? _extractZipWithZipFlutter;
    final sevenZipExtract = sevenZipExtractor ?? _extractWithSevenZip;
    final dartZipExtract = dartZipExtractor ?? _extractZipWithDart;
    var fileType = await checkType(file);
    if (fileType.mime == 'application/zip') {
      try {
        await zipExtract(file.path, out.path, 4);
      } on _UnsafeArchivePathException {
        await out.deleteContents();
        rethrow;
      } catch (e) {
        Log.warning(
          "CBZ",
          "Failed to extract ZIP archive with zip_flutter, retry with 7z: $e",
        );
        await out.deleteContents();
        try {
          await sevenZipExtract(file.path, out.path, 4);
        } on _UnsafeArchivePathException {
          await out.deleteContents();
          rethrow;
        } catch (sevenZipError) {
          Log.warning(
            "CBZ",
            "Failed to extract ZIP archive with 7z, retry with Dart archive: $sevenZipError",
          );
          await out.deleteContents();
          await dartZipExtract(file.path, out.path);
        }
      }
    } else if (fileType.mime == "application/x-7z-compressed") {
      try {
        await sevenZipExtract(file.path, out.path, 4);
      } on _UnsafeArchivePathException {
        await out.deleteContents();
        rethrow;
      }
    } else {
      throw Exception('Unsupported archive type');
    }
  }

  static String? resolveSafeArchiveEntryPath(
    String outputPath,
    String rawEntryName,
  ) {
    if (rawEntryName.contains('\u0000')) {
      throw _UnsafeArchivePathException(
        'Unsafe archive entry path: $rawEntryName',
      );
    }
    final normalized = rawEntryName.replaceAll('\\', '/');
    if (normalized.startsWith('/') ||
        RegExp(r'^[a-zA-Z]:').hasMatch(normalized)) {
      throw _UnsafeArchivePathException(
        'Unsafe archive entry path: $rawEntryName',
      );
    }
    final rawSegments = normalized.split('/');
    if (rawSegments.any((segment) => segment == '..')) {
      throw _UnsafeArchivePathException(
        'Unsafe archive entry path: $rawEntryName',
      );
    }
    final segments = rawSegments
        .where((segment) => segment.isNotEmpty && segment != '.')
        .toList();
    if (segments.isEmpty) {
      return null;
    }
    final root = path.normalize(Directory(outputPath).absolute.path);
    final destination = path.normalize(path.joinAll([root, ...segments]));
    if (!path.isWithin(root, destination)) {
      throw _UnsafeArchivePathException(
        'Unsafe archive entry path: $rawEntryName',
      );
    }
    return destination;
  }

  static Future<void> _extractZipWithZipFlutter(
    String archivePath,
    String outputPath,
    int threads,
  ) async {
    final directoryPaths = <String>{};
    final fileTaskByDest = <String, int>{};
    final zip = ZipFile.openRead(archivePath);
    try {
      for (final entry in zip.getAllEntries()) {
        final destination = resolveSafeArchiveEntryPath(outputPath, entry.name);
        if (destination == null) continue;
        if (entry.isDir) {
          directoryPaths.add(destination);
        } else {
          fileTaskByDest[destination] = entry.index;
        }
      }
    } finally {
      zip.close();
    }

    _prepareExtractionDirectories(directoryPaths, fileTaskByDest.keys);
    final fileTasks = fileTaskByDest.entries.toList(growable: false);
    if (fileTasks.isEmpty) return;

    await _runChunkedIsolates(fileTasks, threads, (chunk) {
      final workerZip = ZipFile.openRead(archivePath);
      try {
        for (final task in chunk) {
          workerZip.getEntryByIndex(task.value).writeToFile(task.key);
        }
      } finally {
        workerZip.close();
      }
    });
  }

  static Future<void> _extractWithSevenZip(
    String archivePath,
    String outputPath,
    int threads,
  ) async {
    final directoryPaths = <String>{};
    final fileTaskByDest = <String, int>{};
    final archive = SZArchive.open(archivePath);
    try {
      final total = archive.numFiles;
      for (var i = 0; i < total; i++) {
        final entry = archive.getFile(i);
        final destination = resolveSafeArchiveEntryPath(outputPath, entry.name);
        if (destination == null) continue;
        if (entry.isDirectory) {
          directoryPaths.add(destination);
        } else {
          fileTaskByDest[destination] = i;
        }
      }
    } finally {
      archive.dispose();
    }

    _prepareExtractionDirectories(directoryPaths, fileTaskByDest.keys);
    final fileTasks = fileTaskByDest.entries.toList(growable: false);
    if (fileTasks.isEmpty) return;

    await _runChunkedIsolates(fileTasks, threads, (chunk) {
      final workerArchive = SZArchive.open(archivePath);
      try {
        for (final task in chunk) {
          workerArchive.extractToFile(task.value, task.key);
        }
      } finally {
        workerArchive.dispose();
      }
    });
  }

  static void _prepareExtractionDirectories(
    Iterable<String> directoryPaths,
    Iterable<String> fileDestinations,
  ) {
    final parentDirs = <String>{};
    for (final dirPath in directoryPaths) {
      Directory(dirPath).createSync(recursive: true);
    }
    for (final destination in fileDestinations) {
      final parentPath = path.dirname(destination);
      if (parentDirs.add(parentPath)) {
        Directory(parentPath).createSync(recursive: true);
      }
    }
  }

  static Future<void> _runChunkedIsolates<T>(
    List<T> items,
    int threads,
    void Function(List<T> chunk) worker,
  ) {
    final requested = threads < 1 ? 1 : threads;
    final workerCount = requested < items.length ? requested : items.length;
    final chunkSize = (items.length / workerCount).ceil();
    final futures = <Future<void>>[];
    for (var start = 0; start < items.length; start += chunkSize) {
      final end = start + chunkSize < items.length
          ? start + chunkSize
          : items.length;
      final chunk = items.sublist(start, end);
      futures.add(Isolate.run(() => worker(chunk)));
    }
    return Future.wait(futures);
  }

  static Future<void> _extractZipWithDart(
    String archivePath,
    String outputPath,
  ) {
    return Isolate.run(() => _extractZipWithDartSync(archivePath, outputPath));
  }

  static void _extractZipWithDartSync(String archivePath, String outputPath) {
    final input = archive_io.InputFileStream(archivePath);
    try {
      // Verify CRC32 & size on decode and preserve legacy filename bytes.
      final archive = archive_io.ZipDecoder(
        filenameEncoding: latin1,
      ).decodeStream(input, verify: true, throwOnError: true);
      final destinations = <String?>[];
      for (final entry in archive) {
        final decodedName = _decodeLegacyZipName(entry.name);
        destinations.add(resolveSafeArchiveEntryPath(outputPath, decodedName));
      }
      for (var i = 0; i < archive.length; i++) {
        final destination = destinations[i];
        if (destination == null) continue;
        final entry = archive[i];
        if (entry.isDirectory) {
          Directory(destination).createSync(recursive: true);
        } else {
          File(destination).parent.createSync(recursive: true);
          final output = archive_io.OutputFileStream(destination);
          try {
            entry.writeContent(output);
          } finally {
            output.closeSync();
          }
        }
      }
    } finally {
      input.closeSync();
    }
  }

  static String _decodeLegacyZipName(String name) {
    final bytes = name.codeUnits;
    if (bytes.any((byte) => byte > 0xff)) {
      return name;
    }
    try {
      return utf8.decode(bytes);
    } on FormatException {
      // Legacy names without valid UTF-8 are decoded as GBK below.
    }
    try {
      final decoded = const GbkCodec().decode(bytes);
      if (_containsCjk(decoded) &&
          (!_containsCjk(name) || _looksLikeMojibake(name))) {
        return decoded;
      }
      return name;
    } catch (_) {
      return name;
    }
  }

  static bool _containsCjk(String name) {
    return name.runes.any(
      (rune) =>
          rune >= 0x3400 && rune <= 0x9fff || rune >= 0xf900 && rune <= 0xfaff,
    );
  }

  static bool _looksLikeMojibake(String name) {
    return name.contains('�') ||
        name.contains('├') ||
        name.contains('┬') ||
        name.contains('╬') ||
        name.contains('▒') ||
        name.contains('╫') ||
        name.contains('╓') ||
        name.contains('╘') ||
        name.contains('─') ||
        name.contains('│') ||
        name.contains('µ') ||
        name.contains('Ú') ||
        name.contains('¾') ||
        name.contains('Ï') ||
        name.contains('Ã') ||
        name.contains('Â');
  }

  static Future<LocalComic> import(
    File file, {
    bool allowDuplicateTitle = false,
    File? metadataSidecar,
    File? coverSidecar,
  }) async {
    final extractionRoot = Directory(
      App.cachePath,
    ).createTempSync('cbz_import_');
    try {
      await extractArchive(file, extractionRoot);
      final layout = ComicFileSystemLayout.inspect(
        extractionRoot,
        unwrapSingleDirectory: true,
      );
      return await _importFromLayout(
        layout,
        fallbackTitle: comicFileStem(file.name),
        allowDuplicateTitle: allowDuplicateTitle,
        metadataSidecar: metadataSidecar,
        coverSidecar: coverSidecar,
      );
    } finally {
      await extractionRoot.deleteIgnoreError(recursive: true);
    }
  }

  static Future<({int importedCount, List<String> failures})> importArchive(
    File file, {
    required Future<void> Function(LocalComic comic) registerComic,
    String? failurePrefix,
  }) async {
    final extractionRoot = Directory(
      App.cachePath,
    ).createTempSync('cbz_import_');
    try {
      await extractArchive(file, extractionRoot);
      final layout = ComicFileSystemLayout.inspect(
        extractionRoot,
        unwrapSingleDirectory: true,
      );
      final collectionFiles = _findCollectionCbzFiles(layout);
      if (collectionFiles.isEmpty) {
        final comic = await _importFromLayout(
          layout,
          fallbackTitle: comicFileStem(file.name),
          allowDuplicateTitle: false,
        );
        try {
          await registerComic(comic);
        } catch (_) {
          await Directory(comic.baseDir).deleteIgnoreError(recursive: true);
          rethrow;
        }
        return (importedCount: 1, failures: const <String>[]);
      }

      var importedCount = 0;
      final failures = <String>[];
      for (final childFile in collectionFiles) {
        LocalComic? comic;
        try {
          comic = await import(childFile, allowDuplicateTitle: true);
          await registerComic(comic);
          importedCount++;
        } catch (e, s) {
          if (comic != null) {
            await Directory(comic.baseDir).deleteIgnoreError(recursive: true);
          }
          final label = failurePrefix == null
              ? childFile.name
              : '$failurePrefix/${childFile.name}';
          Log.error("Import Comic", '$label: $e', s);
          failures.add('$label: $e');
        }
      }
      return (importedCount: importedCount, failures: failures);
    } finally {
      await extractionRoot.deleteIgnoreError(recursive: true);
    }
  }

  static List<File> _findCollectionCbzFiles(ComicFileSystemLayout layout) {
    if (layout.hasImages) return const [];
    final files = <File>[];
    for (final entity in layout.root.listSync()) {
      if (isIgnoredComicStorageEntry(entity.name)) continue;
      if (entity is File && comicFileExtension(entity.name) == 'cbz') {
        files.add(entity);
      }
    }
    files.sort((a, b) => compareComicFileNames(a.name, b.name));
    return files;
  }

  static Future<LocalComic> _importFromLayout(
    ComicFileSystemLayout layout, {
    required String fallbackTitle,
    bool allowDuplicateTitle = false,
    File? metadataSidecar,
    File? coverSidecar,
  }) async {
    DocumentImportSession? session;
    try {
      final cache = layout.root;
      var metaDataFile = File(FilePath.join(cache.path, 'metadata.json'));
      ComicMetaData? metaData;
      if (metaDataFile.existsSync()) {
        try {
          metaData = ComicMetaData.fromJson(
            jsonDecode(metaDataFile.readAsStringSync()),
          );
        } catch (e) {
          Log.warning("CBZ", "Failed to parse metadata: $e");
        }
      }
      if (metadataSidecar != null) {
        final sidecar = jsonDecode(await metadataSidecar.readAsString());
        if (sidecar is! Map<String, dynamic>) {
          throw const FormatException('metadata.json must contain an object');
        }
        metaData = ComicMetaData.fromJson({
          'title': fallbackTitle,
          'author': '',
          'tags': const <String>[],
          ...?metaData?.toJson(),
          ...sidecar,
        });
      }
      if (metaData == null) {
        metaData = ComicMetaData(title: fallbackTitle, author: "", tags: []);
      } else if (metaData.title.trim().isEmpty) {
        metaData = ComicMetaData(
          title: fallbackTitle,
          author: metaData.author,
          tags: metaData.tags,
          description: metaData.description,
          chapters: metaData.chapters,
          bangumiSubjectId: metaData.bangumiSubjectId,
        );
      }
      final files = layout.rootPages;
      final chapterRanges = metaData.chapters ?? const <ComicChapter>[];
      final useChapterDirectories =
          chapterRanges.isEmpty && layout.useChapterDirectories;
      if (files.isEmpty && !useChapterDirectories) {
        throw Exception('No images found in the archive');
      }
      metaData.validateChapterRanges(pageCount: files.length);

      session = DocumentImportSession.start(
        metaData.title,
        allowDuplicateTitle: allowDuplicateTitle,
      );
      final coverFile = coverSidecar ?? layout.inferredCover!;
      final coverName = await session.copyCover(
        coverFile,
        extension: coverFile.extension,
      );
      Map<String, String>? cpMap;

      if (useChapterDirectories) {
        cpMap = <String, String>{};
        for (var i = 0; i < layout.chapters.length; i++) {
          final chapter = layout.chapters[i];
          final chapterKey = i.toString();
          cpMap[chapterKey] = chapter.title;
          for (var j = 0; j < chapter.pages.length; j++) {
            final src = chapter.pages[j];
            await session.copyPage(
              src,
              pageIndex: j + 1,
              extension: src.extension,
              chapterId: chapterKey,
            );
          }
        }
      } else if (chapterRanges.isEmpty) {
        for (var i = 0; i < files.length; i++) {
          final src = files[i];
          await session.copyPage(
            src,
            pageIndex: i + 1,
            extension: src.extension,
          );
        }
      } else {
        cpMap = <String, String>{};
        for (var i = 0; i < chapterRanges.length; i++) {
          final chapter = chapterRanges[i];
          final chapterKey = i.toString();
          cpMap[chapterKey] = chapter.title;
          for (var page = chapter.start; page <= chapter.end; page++) {
            final src = files[page - 1];
            await session.copyPage(
              src,
              pageIndex: page - chapter.start + 1,
              extension: src.extension,
              chapterId: chapterKey,
            );
          }
        }
      }

      return session.finish(
        author: metaData.author,
        tags: metaData.tags,
        cover: coverName,
        chapters: cpMap,
      );
    } catch (_) {
      await session?.abort();
      rethrow;
    }
  }

  static Map<String, Object?> inspectImportLayoutForTesting(
    Directory directory,
  ) {
    final layout = ComicFileSystemLayout.inspect(
      directory,
      unwrapSingleDirectory: true,
    );
    return {
      'root': layout.root.name,
      'rootImages': layout.rootPages.map((file) => file.name).toList(),
      'cover': layout.inferredCover?.name,
      'chapters': {
        for (final chapter in layout.chapters)
          chapter.title: chapter.pages.map((file) => file.name).toList(),
      },
      'useChapterDirectories': layout.useChapterDirectories,
    };
  }

  static Future<File> export(
    LocalComic comic,
    String outFilePath, {
    bool writeSidecars = false,
  }) async {
    if (comic.isIncomplete) {
      throw StateError('Retry missing images before exporting this comic.'.tl);
    }
    final cache = await Directory(App.cachePath).createTemp('cbz_export_');
    try {
      final comicChapters = comic.chapters;
      final List<String> images;
      List<ComicChapter>? chapters;
      if (comicChapters == null) {
        images = await LocalManager().getImages(comic.id, comic.comicType, 1);
      } else {
        images = [];
        final chapterPageCounts = <MapEntry<String, int>>[];
        for (final chapterId in comic.downloadedChapters) {
          final chapterImages = await LocalManager().getImages(
            comic.id,
            comic.comicType,
            chapterId,
          );
          images.addAll(chapterImages);
          chapterPageCounts.add(
            MapEntry(comicChapters[chapterId]!, chapterImages.length),
          );
        }
        chapters = _buildChapterRanges(chapterPageCounts);
      }

      for (var i = 0; i < images.length; i++) {
        final src = File(_localFilePathFromImageUri(images[i]));
        final name = compatiblePageFileName(i + 1, src.extension);
        await src.copyMem(FilePath.join(cache.path, name));
      }
      final cover = comic.coverFile;
      final coverName = 'cover.${cover.extension}';
      await cover.copyMem(
        writeSidecars
            ? '$outFilePath.$coverName'
            : cache.joinFile(coverName).path,
      );
      final metaData = ComicMetaData(
        title: comic.title,
        author: comic.subtitle,
        tags: comic.tags,
        chapters: chapters,
      );
      final metadataFile = writeSidecars
          ? File('$outFilePath.metadata.json')
          : cache.joinFile('metadata.json');
      await metadataFile.writeAsString(jsonEncode(metaData));
      if (!writeSidecars) {
        await cache
            .joinFile('ComicInfo.xml')
            .writeAsString(
              _buildComicInfoXml(metaData, pageCount: images.length),
            );
      }
      final cbz = File(outFilePath);
      if (cbz.existsSync()) cbz.deleteSync();
      await _compress(cache.path, cbz.path);
      return cbz;
    } finally {
      await cache.deleteIgnoreError(recursive: true);
    }
  }

  static String compatiblePageFileName(int pageIndex, String extension) {
    final normalizedExtension = extension.startsWith('.')
        ? extension.substring(1)
        : extension;
    return '${pageIndex.toString().padLeft(4, '0')}.$normalizedExtension';
  }

  static String localFilePathFromImageUriForTesting(String imageUri) {
    return _localFilePathFromImageUri(imageUri);
  }

  static String _localFilePathFromImageUri(String imageUri) {
    return imageUri.replaceFirst('file://', '');
  }

  static List<ComicChapter> buildChapterRangesForTesting(
    Map<String, int> chapterPageCounts,
  ) {
    return _buildChapterRanges(chapterPageCounts.entries);
  }

  static List<ComicChapter> _buildChapterRanges(
    Iterable<MapEntry<String, int>> chapterPageCounts,
  ) {
    final chapters = <ComicChapter>[];
    var nextPage = 1;
    for (final chapter in chapterPageCounts) {
      final start = nextPage;
      final end = start + chapter.value - 1;
      chapters.add(ComicChapter(title: chapter.key, start: start, end: end));
      nextPage = end + 1;
    }
    return chapters;
  }

  static String buildComicInfoXmlForTesting(
    ComicMetaData data, {
    required int pageCount,
  }) {
    return _buildComicInfoXml(data, pageCount: pageCount);
  }

  static String _buildComicInfoXml(
    ComicMetaData data, {
    required int pageCount,
  }) {
    final buffer = StringBuffer();
    buffer.writeln('<?xml version="1.0" encoding="utf-8"?>');
    buffer.writeln(
      '<ComicInfo xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">',
    );

    buffer.writeln('  <Title>${_escapeXml(data.title)}</Title>');
    buffer.writeln('  <Series>${_escapeXml(data.title)}</Series>');

    final comicInfoTags = _buildComicInfoTags(data);

    if (comicInfoTags.writer.isNotEmpty) {
      buffer.writeln('  <Writer>${_escapeXml(comicInfoTags.writer)}</Writer>');
    }

    if (comicInfoTags.genres.isNotEmpty) {
      buffer.writeln(
        '  <Genre>${_escapeXml(comicInfoTags.genres.join(', '))}</Genre>',
      );
    }

    if (comicInfoTags.tags.isNotEmpty) {
      buffer.writeln(
        '  <Tags>${_escapeXml(comicInfoTags.tags.join(', '))}</Tags>',
      );
    }

    buffer.writeln('  <PageCount>$pageCount</PageCount>');

    if (data.chapters != null && data.chapters!.isNotEmpty) {
      final chaptersInfo = data.chapters!
          .map(
            (chapter) =>
                '${_escapeXml(chapter.title)}: ${chapter.start}-${chapter.end}',
          )
          .join('; ');
      buffer.writeln('  <Notes>Chapters: $chaptersInfo</Notes>');
    }

    buffer.writeln('  <Manga>Unknown</Manga>');
    buffer.writeln('  <BlackAndWhite>Unknown</BlackAndWhite>');

    if (pageCount > 0) {
      buffer.writeln('  <Pages>');
      for (var i = 0; i < pageCount; i++) {
        buffer.writeln('    <Page Image="$i" Type="Story" />');
      }
      buffer.writeln('  </Pages>');
    }

    final now = DateTime.now();
    buffer.writeln('  <Year>${now.year}</Year>');

    buffer.writeln('</ComicInfo>');
    return buffer.toString();
  }

  static String _escapeXml(String text) {
    return text
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }

  static _ComicInfoTags _buildComicInfoTags(ComicMetaData data) {
    final writers = <String>[];
    if (data.author.isNotEmpty) {
      writers.add(data.author);
    }

    final genres = <String>[];
    final tags = <String>[];

    for (final tag in data.tags) {
      final normalizedTag = tag.trim();
      if (normalizedTag.isEmpty) continue;

      final separator = normalizedTag.indexOf(':');
      if (separator <= 0) {
        tags.add(normalizedTag);
        continue;
      }

      final key = normalizedTag.substring(0, separator).trim().toLowerCase();
      final value = normalizedTag.substring(separator + 1).trim();
      if (value.isEmpty) continue;

      switch (key) {
        case 'author':
        case 'authors':
        case 'artist':
        case 'artists':
          writers.addAll(_splitComicInfoValues(value));
        case 'category':
        case 'categories':
        case 'genre':
        case 'genres':
          genres.addAll(_splitComicInfoValues(value));
        case 'tag':
        case 'tags':
          tags.addAll(_splitComicInfoValues(value));
        default:
          tags.add(normalizedTag);
      }
    }

    return _ComicInfoTags(
      writer: _uniqueValues(writers).join(', '),
      genres: _uniqueValues(genres),
      tags: _uniqueValues(tags),
    );
  }

  static List<String> _splitComicInfoValues(String value) {
    return value
        .split(RegExp(r'[,，]'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  static List<String> _uniqueValues(List<String> values) {
    return values.toSet().toList();
  }

  static const _precompressedZipExtensions = {
    ...comicImageExtensions,
    ...comicArchiveExtensions,
    'epub',
  };

  static String allocateExportFileName(
    String title,
    String extension,
    Set<String> usedLowerNames, {
    String fallback = 'comic',
  }) {
    var counter = 1;
    while (true) {
      final candidate = sanitizeFileNameWithSuffix(
        title,
        middle: counter == 1 ? '' : ' ($counter)',
        extension: extension,
        fallback: fallback,
      );
      if (usedLowerNames.add(candidate.toLowerCase())) {
        return candidate;
      }
      counter++;
    }
  }

  static Future<void> compressDirectory(String src, String dst) {
    return Isolate.run(() => _compressDirectorySync(src, dst));
  }

  static void _compressDirectorySync(String src, String dst) {
    final sourceDir = Directory(src);
    final files = <({File file, String entryName})>[];
    for (final entity in sourceDir.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File) {
        final relative = path.relative(entity.path, from: sourceDir.path);
        final entryName = path.posix.joinAll(path.split(relative));
        files.add((file: entity, entryName: entryName));
      }
    }
    files.sort((a, b) => a.entryName.compareTo(b.entryName));

    final targetFile = File(dst);
    targetFile.parent.createSync(recursive: true);
    if (targetFile.existsSync()) {
      targetFile.deleteSync();
    }

    final output = archive_io.OutputFileStream(dst);
    final encoder = archive_io.ZipEncoder(streamed: true);
    var succeeded = false;
    try {
      encoder.startEncode(output, level: archive_io.DeflateLevel.bestSpeed);
      for (final item in files) {
        final input = archive_io.InputFileStream(item.file.path);
        try {
          final entry = archive_io.ArchiveFile.stream(item.entryName, input);
          if (_precompressedZipExtensions.contains(
            comicFileExtension(item.entryName),
          )) {
            entry.compression = archive_io.CompressionType.none;
          }
          final stat = item.file.statSync();
          entry.mode = stat.mode;
          entry.lastModTime = stat.modified.millisecondsSinceEpoch ~/ 1000;
          encoder.add(entry);
        } finally {
          input.closeSync();
        }
      }
      encoder.endEncode();
      succeeded = true;
    } finally {
      output.closeSync();
      if (!succeeded && targetFile.existsSync()) {
        targetFile.deleteSync();
      }
    }
  }

  static Future<void> _compress(String src, String dst) {
    return compressDirectory(src, dst);
  }
}

class _ComicInfoTags {
  final String writer;

  final List<String> genres;

  final List<String> tags;

  _ComicInfoTags({
    required this.writer,
    required this.genres,
    required this.tags,
  });
}

class _UnsafeArchivePathException extends FormatException {
  const _UnsafeArchivePathException(super.message);
}
