import 'dart:convert';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:zip_flutter/zip_flutter.dart';

import '../local_comic_volume_work.dart';

/// 各导出格式使用阅读器的章节顺序和正文页标识。
Future<List<({String title, List<String> pages})>> localComicExportChapters(
  LocalComic comic, {
  void Function()? checkStop,
}) async {
  if (comic.isIncomplete) {
    throw StateError('Retry missing images before exporting this comic.'.tl);
  }
  final manager = LocalManager();
  final chapters = comic.chapters;
  if (chapters == null) {
    final pages = await manager.getImages(comic.id, comic.comicType, 1);
    return [(title: comic.title, pages: pages)];
  }
  final downloaded = comic.downloadedChapters.toSet();
  final titles = comic.isVolumeWork && chapters.isGrouped
      ? {
          for (final edition in chapters.groups)
            for (final chapter in chapters.getGroup(edition).entries)
              chapter.key: '${chapter.value} ($edition)',
        }
      : chapters.allChapters;
  final result = <({String title, List<String> pages})>[];
  for (final chapter in titles.entries) {
    if ((comic.isVolumeWork && comic.cloudOriginal == null) ||
        downloaded.contains(chapter.key)) {
      checkStop?.call();
      result.add((
        title: chapter.value,
        pages: await manager.getImages(comic.id, comic.comicType, chapter.key),
      ));
    }
  }
  return result;
}

/// 漫画导出元信息
class ComicExportInfo {
  final String id;
  final String title;
  final String subtitle;
  final List<String> tags;
  final String directory;

  /// Chapter data as stored by [ComicChapters.toJson].
  /// May be a flat `Map<String, String>` or grouped `Map<String, Map<String, String>>`.
  final Map<String, dynamic> chapters;
  final String cover;
  final int comicType;
  final List<String> downloadedChapters;
  final int createdAt;
  final String sourceDirectory;
  final String? originalFileName;
  final bool isVolumeWork;
  final String description;
  final int? bangumiSubjectId;
  final Map<String, int> chapterPageCounts;
  final CloudOriginalLocalState? cloudOriginal;
  final Map<String, List<String>> cloudPageOrder;

  ComicExportInfo({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.tags,
    required this.directory,
    required this.chapters,
    required this.cover,
    required this.comicType,
    required this.downloadedChapters,
    required this.createdAt,
    required this.sourceDirectory,
    this.originalFileName,
    this.isVolumeWork = false,
    this.description = '',
    this.bangumiSubjectId,
    this.chapterPageCounts = const {},
    this.cloudOriginal,
    this.cloudPageOrder = const {},
  });

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'title': title,
      'subtitle': subtitle,
      'tags': tags,
      'directory': directory,
      'chapters': chapters,
      'cover': cover,
      'comicType': comicType,
      'downloadedChapters': downloadedChapters,
      'createdAt': createdAt,
      'sourceDirectory': sourceDirectory,
      if (originalFileName != null) 'originalFileName': originalFileName,
      if (isVolumeWork) 'isVolumeWork': true,
      if (description.isNotEmpty) 'description': description,
      if (bangumiSubjectId != null) 'bangumiSubjectId': bangumiSubjectId,
      if (chapterPageCounts.isNotEmpty) 'chapterPageCounts': chapterPageCounts,
      if (cloudOriginal != null) 'cloudOriginal': cloudOriginal!.toJson(),
      if (cloudPageOrder.isNotEmpty) 'cloudPageOrder': cloudPageOrder,
    };
  }

  factory ComicExportInfo.fromJson(Map<String, dynamic> json) {
    String asString(dynamic value, String field) {
      if (value is String) return value;
      throw FormatException(
        'Invalid metadata: "$field" must be a String, got ${value.runtimeType}',
      );
    }

    int asInt(dynamic value, String field) {
      if (value is int) return value;
      throw FormatException(
        'Invalid metadata: "$field" must be an int, got ${value.runtimeType}',
      );
    }

    List<String> asStringList(dynamic value, String field) {
      if (value is List) {
        return value.map((e) {
          if (e is String) return e;
          throw FormatException(
            'Invalid metadata: items in "$field" must be Strings',
          );
        }).toList();
      }
      throw FormatException(
        'Invalid metadata: "$field" must be a List, got ${value.runtimeType}',
      );
    }

    Map<String, dynamic> asStringMap(dynamic value, String field) {
      if (value is Map) {
        return value.map((k, v) {
          if (v is String) return MapEntry(k.toString(), v);
          if (v is Map) {
            return MapEntry(k.toString(), Map<String, dynamic>.from(v));
          }
          throw FormatException(
            'Invalid metadata: values in "$field" must be Strings or Maps',
          );
        });
      }
      throw FormatException(
        'Invalid metadata: "$field" must be a Map, got ${value.runtimeType}',
      );
    }

    final fileName = json['originalFileName'] == null
        ? null
        : asString(json['originalFileName'], 'originalFileName');
    if (fileName != null) validateFileNameComponent(fileName);
    final comicType = asInt(json['comicType'], 'comicType');
    final chapters = asStringMap(json['chapters'], 'chapters');
    final cloudJson = json['cloudOriginal'];
    final cloud = cloudJson == null
        ? null
        : CloudOriginalLocalState.fromJson(cloudJson as Map<String, dynamic>);
    final cloudPages = {
      for (final entry
          in (json['cloudPageOrder'] as Map<String, dynamic>? ?? {}).entries)
        entry.key: asStringList(entry.value, 'cloudPageOrder'),
    };
    final isVolumeWork = json['isVolumeWork'] ?? false;
    if (isVolumeWork is! bool ||
        isVolumeWork &&
            (fileName != null ||
                (cloud == null && comicType != ComicType.local.value))) {
      throw const FormatException('Invalid metadata: isVolumeWork');
    }
    if (cloud != null) {
      final sourceKey = cloud.sourceKey;
      final ids = chapters.isEmpty
          ? const {''}
          : ComicChapters.fromJson(chapters).ids.toSet();
      if (cloud.chapters.isEmpty ||
          cloud.chapters.keys.any((id) => !ids.contains(id)) ||
          (sourceKey != null &&
              ComicType.fromKey(sourceKey).value != comicType)) {
        throw const FormatException('Invalid metadata: cloudOriginal');
      }
      for (final entry in cloud.chapters.entries) {
        final chapter = entry.value;
        final pages = cloudPages[entry.key];
        if (!chapter.complete ||
            chapter.indexPath != null ||
            chapter.pageCount <= 0 ||
            (chapter.originalPath == null && (isVolumeWork || pages == null)) ||
            (pages != null && pages.length != chapter.pageCount)) {
          throw const FormatException('Invalid metadata: cloudOriginal');
        }
      }
    }
    if (cloudPages.keys.any((id) => cloud?.chapters[id] == null)) {
      throw const FormatException('Invalid metadata: cloudPageOrder');
    }
    final counts = json['chapterPageCounts'];
    if (counts != null &&
        (counts is! Map<String, dynamic> ||
            counts.values.any((value) => value is! int || value < 0))) {
      throw const FormatException('Invalid metadata: chapterPageCounts');
    }
    final subjectId = json['bangumiSubjectId'];
    if (subjectId != null && (subjectId is! int || subjectId <= 0)) {
      throw const FormatException('Invalid metadata: bangumiSubjectId');
    }
    final sourceDirectory = asString(
      json['sourceDirectory'],
      'sourceDirectory',
    );
    validateFileNameComponent(sourceDirectory);
    return ComicExportInfo(
      id: asString(json['id'], 'id'),
      title: asString(json['title'], 'title'),
      subtitle: asString(json['subtitle'], 'subtitle'),
      tags: asStringList(json['tags'], 'tags'),
      directory: asString(json['directory'], 'directory'),
      chapters: chapters,
      cover: asString(json['cover'], 'cover'),
      comicType: comicType,
      downloadedChapters: asStringList(
        json['downloadedChapters'],
        'downloadedChapters',
      ),
      createdAt: asInt(json['createdAt'], 'createdAt'),
      sourceDirectory: sourceDirectory,
      originalFileName: fileName,
      isVolumeWork: isVolumeWork,
      description: asString(json['description'] ?? '', 'description'),
      bangumiSubjectId: subjectId as int?,
      chapterPageCounts: counts == null
          ? const {}
          : Map<String, int>.from(counts as Map),
      cloudOriginal: cloud,
      cloudPageOrder: cloudPages,
    );
  }

  factory ComicExportInfo.fromLocalComic(
    LocalComic comic, {
    Map<String, List<String>> cloudPageOrder = const {},
  }) {
    if (comic.isIncomplete) {
      throw StateError('Retry missing images before exporting this comic.'.tl);
    }
    final cloud = comic.cloudOriginal;
    final sourceDirectory = cloud == null
        ? '${comic.id}_${comic.comicType.value}'
        : 'cloud-${sha256.convert(utf8.encode(jsonEncode([comic.id, comic.comicType.value])))}';
    final chapters = comic.chapters?.toJson() ?? <String, dynamic>{};
    return ComicExportInfo(
      id: comic.id,
      title: comic.title,
      subtitle: comic.subtitle,
      tags: comic.tags,
      directory: comic.directory,
      chapters: chapters,
      cover: comic.cover,
      comicType: comic.comicType.value,
      downloadedChapters: comic.downloadedChapters,
      createdAt: comic.createdAt.millisecondsSinceEpoch,
      sourceDirectory: sourceDirectory,
      originalFileName: comic.originalFileName,
      isVolumeWork: comic.isVolumeWork,
      description: comic.description,
      bangumiSubjectId: comic.bangumiSubjectId,
      chapterPageCounts: comic.chapterPageCounts,
      cloudOriginal: cloud == null
          ? null
          : CloudOriginalLocalState({
              for (final entry in cloud.chapters.entries)
                entry.key: CloudOriginalLocalChapter(
                  pageCount: entry.value.pageCount,
                  originalPath: entry.value.originalPath,
                  complete: true,
                ),
            }, sourceKey: comic.sourceKey),
      cloudPageOrder: cloudPageOrder,
    );
  }

  Future<void> verifyRequiredFiles(
    Directory root,
    ComicChapters? catalog,
  ) async {
    final cloud = cloudOriginal;
    if (cloud == null && isVolumeWork) {
      await verifyVolumeWorkFiles(root, catalog);
      return;
    }
    final paths = {
      if (cloud == null) ?originalFileName,
      if (cloud != null)
        for (final chapter in cloud.chapters.values) ?chapter.originalPath,
      for (final entry in cloudPageOrder.entries)
        if (cloud!.chapters[entry.key]!.originalPath == null) ...entry.value,
    };
    for (final path in paths) {
      final file = localComicVolumeFile(root, path);
      if (!await file.exists()) {
        throw FileSystemException(
          'Original comic file is unavailable',
          file.path,
        );
      }
    }
  }
}

Future<Map<String, List<String>>> _cloudPageOrder(LocalComic comic) async {
  final cloud = comic.cloudOriginal;
  if (cloud == null || cloud.isIncomplete) return const {};
  final pages = <String, List<String>>{};
  for (final entry in cloud.chapters.entries) {
    final chapter = entry.value;
    final indexPath = chapter.indexPath;
    if (indexPath == null) {
      if (chapter.originalPath != null) continue;
      throw FileSystemException(
        'Original comic index is unavailable',
        comic.baseDir,
      );
    }
    final index = await CloudOriginalLocalIndex.load(indexPath);
    final paths = index.pages[entry.key];
    if (paths == null ||
        paths.length != chapter.pageCount ||
        !index.availablePages.containsAll(paths)) {
      throw FileSystemException(
        'Original comic chapter is unavailable',
        comic.baseDir,
      );
    }
    pages[entry.key] = paths;
  }
  return pages;
}

/// 确认备份的每个分卷成员都有原件，按保存的相对路径恢复。
Future<void> verifyVolumeWorkFiles(
  Directory root,
  ComicChapters? chapters,
) async {
  final members = chapters?.ids;
  if (members == null || members.isEmpty) {
    throw const FormatException(
      'Invalid metadata: volume work has no chapters',
    );
  }
  for (final member in members) {
    final file = localComicVolumeFile(root, member);
    if (!await file.exists()) {
      throw FileSystemException(
        'Original comic file is unavailable',
        file.path,
      );
    }
  }
}

/// 导出元数据
class ComicExportMetadata {
  final int version;
  final String exportTime;
  final int totalCount;
  final List<ComicExportInfo> comics;

  ComicExportMetadata({
    required this.version,
    required this.exportTime,
    required this.totalCount,
    required this.comics,
  });

  Map<String, dynamic> toJson() {
    return {
      'version': version,
      'exportTime': exportTime,
      'totalCount': totalCount,
      'comics': comics.map((e) => e.toJson()).toList(),
    };
  }
}

/// 漫画导出工具
class ComicExporter {
  /// 导出漫画到 .venera-comics 文件
  ///
  /// Throws [FileSystemException] if source comics cannot be read or
  /// the output path is not writable.
  /// Throws [StateException] if a comic's source directory is missing.
  static Future<void> exportComics({
    required List<LocalComic> comics,
    required String outputPath,
    void Function(int current, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    // 1. 创建临时目录
    final tempDirPath = FilePath.join(
      App.cachePath,
      'comic_export_temp_${DateTime.now().millisecondsSinceEpoch}',
    );
    final tempDir = Directory(tempDirPath);
    tempDir.createSync(recursive: true);

    try {
      // 2. 生成元数据
      final exportInfos = [
        for (final comic in comics)
          ComicExportInfo.fromLocalComic(
            comic,
            cloudPageOrder: await _cloudPageOrder(comic),
          ),
      ];
      final metadata = ComicExportMetadata(
        version: 1,
        exportTime: DateTime.now().toIso8601String(),
        totalCount: comics.length,
        comics: exportInfos,
      );

      // 3. 写入 metadata.json
      final metadataFile = File(FilePath.join(tempDirPath, 'metadata.json'));
      await metadataFile.writeAsString(jsonEncode(metadata.toJson()));

      // 4. 复制漫画文件
      for (var i = 0; i < comics.length; i++) {
        if (isCancelled?.call() == true) return;

        final comic = comics[i];
        final sourceDir = Directory(comic.baseDir);
        final targetDir = Directory(
          FilePath.join(tempDirPath, exportInfos[i].sourceDirectory),
        );

        if (!sourceDir.existsSync()) {
          throw StateError(
            'Source directory missing for comic "${comic.title}" '
            '(id: ${comic.id}): ${sourceDir.path}',
          );
        }
        await copyDirectoryIsolate(sourceDir, targetDir);
        await exportInfos[i].verifyRequiredFiles(targetDir, comic.chapters);

        onProgress?.call(i + 1, comics.length);
      }

      // 5. 打包成 ZIP
      // Ensure the parent directory of the output file exists
      final outputDir = Directory(outputPath).parent;
      if (!outputDir.existsSync()) {
        outputDir.createSync(recursive: true);
      }

      // Convert to plain Maps before passing to Isolate to ensure sendability
      final metadataFilePath = metadataFile.path;
      final exportInfosData = exportInfos.map((e) => e.toJson()).toList();

      await Isolate.run(() {
        final zipFile = ZipFile.open(outputPath);

        // 添加 metadata.json
        zipFile.addFile('metadata.json', metadataFilePath);

        // 添加漫画文件夹
        for (var info in exportInfosData) {
          final sourceDir = info['sourceDirectory'] as String;
          final comicDirPath = '$tempDirPath/$sourceDir';
          final comicDir = Directory(comicDirPath);
          if (comicDir.existsSync()) {
            _addDirectoryToZip(zipFile, comicDir, sourceDir);
          }
        }

        zipFile.close();
      });
    } finally {
      // 6. 清理临时目录
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  }

  /// 递归添加目录到 ZIP
  static void _addDirectoryToZip(
    ZipFile zipFile,
    Directory dir,
    String basePath,
  ) {
    for (var entity in dir.listSync(recursive: true)) {
      if (entity is File) {
        var relativePath = entity.path.substring(dir.path.length + 1);
        // ZIP entries must use forward slashes regardless of platform
        relativePath = relativePath.replaceAll('\\', '/');
        final zipPath = '$basePath/$relativePath';
        zipFile.addFile(zipPath, entity.path);
      }
    }
  }
}
