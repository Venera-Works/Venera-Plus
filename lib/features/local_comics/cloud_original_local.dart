import 'dart:convert';

import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/file_system.dart';

import 'local_comic_volume_work.dart';

File cloudOriginalDataFile(String relativePath) =>
    localComicVolumeFile(Directory(App.dataPath), relativePath);

/// 本地库只登记章节粒度的状态。页顺序和已验证的页面由下载检查点保存。
class CloudOriginalLocalState {
  const CloudOriginalLocalState(this.chapters, {this.sourceKey});

  /// 源章节 ID，包括完整的卷 ID。无章节作品使用空字符串。
  final Map<String, CloudOriginalLocalChapter> chapters;
  final String? sourceKey;

  bool get isIncomplete => chapters.values.any((chapter) => !chapter.complete);

  factory CloudOriginalLocalState.fromJson(Map<String, dynamic> json) =>
      CloudOriginalLocalState({
        for (final chapter
            in (json['chapters'] as Map<String, dynamic>).entries)
          chapter.key: CloudOriginalLocalChapter.fromJson(
            Map<String, dynamic>.from(chapter.value as Map),
          ),
      }, sourceKey: json['sourceKey'] as String?);

  Map<String, dynamic> toJson() => {
    if (sourceKey != null) 'sourceKey': sourceKey,
    'chapters': {
      for (final chapter in chapters.entries)
        chapter.key: chapter.value.toJson(),
    },
  };
}

class CloudOriginalLocalChapter {
  const CloudOriginalLocalChapter({
    required this.pageCount,
    this.originalPath,
    this.indexPath,
    this.complete = false,
  });

  final int pageCount;

  /// 原件相对于作品目录的 POSIX 路径。目录图集没有单个原件。
  final String? originalPath;

  /// 相对于 App.dataPath 的索引路径。同一原件的多个章节共享索引。
  final String? indexPath;

  final bool complete;

  factory CloudOriginalLocalChapter.fromJson(Map<String, dynamic> json) =>
      CloudOriginalLocalChapter(
        pageCount: json['pageCount'] as int,
        originalPath: json['originalPath'] as String?,
        indexPath: json['indexPath'] as String?,
        complete: json['complete'] == true,
      );

  Map<String, dynamic> toJson() => {
    'pageCount': pageCount,
    if (originalPath != null) 'originalPath': originalPath,
    if (indexPath != null) 'indexPath': indexPath,
    if (complete) 'complete': true,
  };
}

/// 下载器在原始区段或目录图像落盘后发布的本地阅读索引。
class CloudOriginalLocalIndex {
  CloudOriginalLocalIndex({
    required this.pages,
    required this.availablePages,
    this.zip,
    this.partialPath,
    this.availabilityPath,
    this.imageExtensions = const {},
    this.pdfImages = const {},
  }) : _sharedZipEntries = null;

  CloudOriginalLocalIndex._withAvailability(
    CloudOriginalLocalIndex index,
    CloudOriginalLocalIndex availability,
  ) : pages = index.pages,
      availablePages = availability.availablePages,
      zip = index.zip,
      partialPath = index.partialPath,
      availabilityPath = index.availabilityPath,
      imageExtensions = availability.imageExtensions,
      pdfImages = availability.pdfImages,
      _sharedZipEntries = index.zipEntries;

  /// ZIP/EPUB 使用条目名，PDF 使用 pdf:页码，目录使用作品内相对路径。
  final Map<String, List<String>> pages;

  /// 已提交且验证的页面标识。
  final Set<String> availablePages;

  final RemoteZipIndex? zip;

  /// ZIP/EPUB 未完成原件相对于 App.dataPath 的路径。
  final String? partialPath;

  /// 频繁变化的可用页、扩展名和 PDF 临时页可独立落盘。
  final String? availabilityPath;

  /// EPUB 等使用图像 MIME 类型推断的扩展名。
  final Map<String, String> imageExtensions;

  /// 已渲染 PDF 页（pdf:页码）及其相对于 App.dataPath 的路径。
  final Map<String, String> pdfImages;

  final Map<String, RemoteZipEntry>? _sharedZipEntries;
  late final zipEntries =
      _sharedZipEntries ??
      {
        for (final entry in zip?.entries ?? const <RemoteZipEntry>[])
          if (!entry.isDirectory) entry.name: entry,
      };

  static final _indexes =
      <
        String,
        ({
          DateTime modified,
          DateTime changed,
          int size,
          Future<CloudOriginalLocalIndex> index,
        })
      >{};

  static Future<CloudOriginalLocalIndex> load(String relativePath) async {
    final index = await _loadSnapshot(relativePath);
    final availabilityPath = index.availabilityPath;
    if (availabilityPath == null) return index;
    return CloudOriginalLocalIndex._withAvailability(
      index,
      await _loadSnapshot(availabilityPath),
    );
  }

  static Future<CloudOriginalLocalIndex> _loadSnapshot(
    String relativePath,
  ) async {
    final file = cloudOriginalDataFile(relativePath);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw FileSystemException(
        'Original comic index is unavailable',
        file.path,
      );
    }
    final cached = _indexes.remove(file.path);
    final index =
        cached != null &&
            cached.modified == stat.modified &&
            cached.changed == stat.changed &&
            cached.size == stat.size
        ? cached.index
        : file.readAsString().then(
            (data) => CloudOriginalLocalIndex.fromJson(
              jsonDecode(data) as Map<String, dynamic>,
            ),
          );
    _indexes[file.path] = (
      modified: stat.modified,
      changed: stat.changed,
      size: stat.size,
      index: index,
    );
    if (_indexes.length > 8) _indexes.remove(_indexes.keys.first);
    try {
      return await index;
    } catch (_) {
      if (identical(_indexes[file.path]?.index, index)) {
        _indexes.remove(file.path);
      }
      rethrow;
    }
  }

  factory CloudOriginalLocalIndex.fromJson(Map<String, dynamic> json) =>
      CloudOriginalLocalIndex(
        pages: {
          for (final chapter
              in (json['pages'] as Map<String, dynamic>? ?? {}).entries)
            chapter.key: List<String>.from(chapter.value as List),
        },
        availablePages: Set<String>.from(json['availablePages'] as List),
        zip: json['zip'] == null
            ? null
            : RemoteZipIndex.fromJson(json['zip'] as Map<String, dynamic>),
        partialPath: json['partialPath'] as String?,
        availabilityPath: json['availabilityPath'] as String?,
        imageExtensions: Map<String, String>.from(
          json['imageExtensions'] as Map? ?? const {},
        ),
        pdfImages: Map<String, String>.from(
          json['pdfImages'] as Map? ?? const {},
        ),
      );

  Map<String, dynamic> toJson() => {
    'pages': pages,
    'availablePages': availablePages.toList(),
    if (zip != null) 'zip': zip!.toJson(),
    if (partialPath != null) 'partialPath': partialPath,
    if (availabilityPath != null) 'availabilityPath': availabilityPath,
    if (imageExtensions.isNotEmpty) 'imageExtensions': imageExtensions,
    if (pdfImages.isNotEmpty) 'pdfImages': pdfImages,
  };
}
