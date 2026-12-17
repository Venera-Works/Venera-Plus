import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:venera_plus/features/comic_storage/comic_storage.dart';

const remoteArchiveImagePrefix = 'remote-zip:';

/// 仅用作尚未确认目录的正文入口，不能作为持久化章节 ID。
const epubStartId = '__epub_start__';

bool isRemoteComicArchive(String name) => isComicVolumeFileName(name);

/// A persisted remote comic page index, without image contents or native handles.
class RemoteArchiveComic {
  RemoteArchiveComic({
    required this.path,
    required this.size,
    this.eTag,
    this.modifiedAt,
    this.index,
    this.epubPages,
    this.epubCursor,
    this.pdfPageCount,
    this.requiresFullDownload = false,
    String? pdfReadId,
    this.metadata,
    this.embeddedMetadata,
    this.chapters = const {},
    this.chapterImages = const {},
    this.coverEntry,
  }) : pdfReadId =
           pdfReadId ??
           (comicFileExtension(path) == 'pdf' &&
                   !(eTag?.isNotEmpty ?? false) &&
                   modifiedAt == null
               ? '${DateTime.now().microsecondsSinceEpoch}-${_nextPdfReadId++}'
               : null);

  static int _nextPdfReadId = 0;

  final String path;
  final int size;
  final String? eTag;
  final int? modifiedAt;
  final RemoteZipIndex? index;

  /// EPUB spine images in reading order, including repeated references.
  final List<String>? epubPages;

  /// 只在内存共享，完整页序和章页数仍以 epubPages 为准。
  final RemoteEpubCursor? epubCursor;
  bool get readable => isInspected || epubCursor != null;

  final int? pdfPageCount;

  /// PDF 必须在文件完整后修复索引，在线详情仍可显示现有资料。
  final bool requiresFullDownload;

  /// An unvalidated PDF has no ZIP directory fingerprint; refreshes must not
  /// reuse bytes from a previous same-size file. Clones keep this identity.
  final String? pdfReadId;

  bool get isPdf => comicFileExtension(path) == 'pdf';
  bool get _isEpub => comicFileExtension(path) == 'epub';

  /// Effective metadata after any sidecar fields have been merged by the source.
  final ComicMetaData? metadata;

  /// Metadata read from the ZIP before applying a sidecar override.
  final ComicMetaData? embeddedMetadata;
  final Map<String, String> chapters;
  final Map<String, List<String>> chapterImages;
  final String? coverEntry;

  bool get isInspected => isPdf
      ? (pdfPageCount ?? 0) > 0
      : index != null && (!_isEpub || epubPages != null);

  /// Display titles retain an explicit volume/chapter root without changing IDs.
  Map<String, String> get chapterTitles {
    final zip = index;
    if (epubCursor case final cursor?) {
      return _epubTitles(cursor, metadata);
    }
    if ((zip == null && !isPdf) || metadata?.chapters?.isNotEmpty == true) {
      return chapters;
    }
    return comicArchiveChapterTitles(
      path,
      chapters,
      metadata: metadata,
      root: _isEpub || isPdf ? '' : ComicZipLayout.fromIndex(zip!).root,
    );
  }

  /// Image counts use the existing chapter IDs and exclude named covers.
  Map<String, int> get chapterPageCounts => {
    for (final chapter in chapterImages.entries)
      chapter.key: chapter.value.length,
  };

  /// All visible image pages, independent of metadata chapter ranges.
  int? get pageCount => isPdf
      ? pdfPageCount
      : _isEpub
      ? epubPages?.length
      : index?.entries.where(ComicZipLayout.isPage).length;

  String get title => metadata?.title.trim().isNotEmpty == true
      ? metadata!.title
      : comicFileStem(path);
  late final String version = sha256
      .convert(
        utf8.encode(
          jsonEncode([
            path,
            size,
            eTag,
            modifiedAt,
            index?.toJson(),
            if (isPdf && pdfReadId != null) pdfReadId,
          ]),
        ),
      )
      .toString();

  bool matches({
    required int size,
    String? eTag,
    int? modifiedAt,
    bool allowMissingValidators = false,
  }) {
    if (this.size != size) return false;
    final hasETag = eTag?.isNotEmpty == true;
    if (!allowMissingValidators) {
      return this.eTag == eTag &&
          this.modifiedAt == modifiedAt &&
          (hasETag || modifiedAt != null);
    }
    final commonETag = hasETag && this.eTag?.isNotEmpty == true;
    final commonModifiedAt = this.modifiedAt != null && modifiedAt != null;
    return (commonETag || commonModifiedAt) &&
        (!commonETag || this.eTag == eTag) &&
        (!commonModifiedAt || this.modifiedAt == modifiedAt);
  }

  String imageKey([String? entry]) =>
      '$remoteArchiveImagePrefix${base64Url.encode(utf8.encode(jsonEncode([path, version, entry ?? coverEntry])))}';

  static ({String path, String version, String? entry})? parseImageKey(
    String key,
  ) {
    if (!key.startsWith(remoteArchiveImagePrefix)) return null;
    final value = jsonDecode(
      utf8.decode(
        base64Url.decode(key.substring(remoteArchiveImagePrefix.length)),
      ),
    );
    if (value is! List ||
        value.length != 3 ||
        value[0] is! String ||
        value[1] is! String ||
        (value[2] != null && value[2] is! String)) {
      throw const FormatException('Invalid remote archive image');
    }
    return (
      path: value[0] as String,
      version: value[1] as String,
      entry: value[2] as String?,
    );
  }

  /// Applies already-merged sidecar metadata without reading archive bytes.
  /// Passing null restores the embedded metadata and its original layout.
  RemoteArchiveComic withMetadata(ComicMetaData? metadata) {
    final effective = metadata ?? embeddedMetadata;
    if (isPdf && pdfPageCount != null) {
      return _withPdfLayout(pdfPageCount!, effective, embeddedMetadata);
    }
    final zip = index;
    if (zip == null || (_isEpub && epubPages == null)) {
      effective?.validateChapterRanges();
      return RemoteArchiveComic(
        path: path,
        size: size,
        eTag: eTag,
        modifiedAt: modifiedAt,
        index: zip,
        epubPages: epubPages,
        epubCursor: epubCursor,
        pdfPageCount: pdfPageCount,
        requiresFullDownload: requiresFullDownload,
        pdfReadId: pdfReadId,
        metadata: effective,
        embeddedMetadata: embeddedMetadata,
        chapters: epubCursor == null
            ? chapters
            : _epubTitles(epubCursor!, effective),
        chapterImages: chapterImages,
        coverEntry: coverEntry,
      );
    }
    if (_isEpub) {
      return _withEpubLayout(
        zip,
        epubPages!,
        effective,
        embeddedMetadata,
        cover: coverEntry!,
      );
    }
    return _withLayout(
      zip,
      ComicZipLayout.fromIndex(zip),
      effective,
      embeddedMetadata,
    );
  }

  static Map<String, String> _epubTitles(
    RemoteEpubCursor cursor,
    ComicMetaData? effective,
  ) {
    final ranges = effective?.chapters;
    if (ranges == null &&
            cursor.mayHaveChapters &&
            cursor.confirmedChapterCount == 0 ||
        ranges != null &&
            ranges.isNotEmpty &&
            ranges.last.end > cursor.pages.length) {
      return {epubStartId: cursor.metadata.title};
    }
    final titles = ranges == null
        ? cursor.navigationTitles
        : ranges.map((chapter) => chapter.title).toList();
    return titles.isEmpty
        ? const {'__root__': 'Images'}
        : {
            for (var i = 0; i < titles.length; i++)
              '__epub_range_$i': titles[i],
          };
  }

  Future<RemoteArchiveComic> openEpub(ZipRangeRead read) async {
    final zip = index ?? await RemoteZipIndex.read(fileSize: size, read: read);
    final cursor = await RemoteEpubIndex.open(
      zip: zip,
      read: read,
      fallbackTitle: comicFileStem(path),
    );
    await cursor.readFirst();
    if (cursor.complete) {
      final epub = cursor.finish();
      return _withEpubLayout(
        zip,
        epub.pages,
        epub.metadata,
        epub.metadata,
        cover: epub.coverEntry,
      );
    }
    return RemoteArchiveComic(
      path: path,
      size: size,
      eTag: eTag,
      modifiedAt: modifiedAt,
      index: zip,
      epubCursor: cursor,
      metadata: cursor.metadata,
      embeddedMetadata: cursor.metadata,
      chapters: _epubTitles(cursor, cursor.metadata),
      coverEntry: cursor.cover ?? cursor.pages.first,
    );
  }

  RemoteArchiveComic finishEpub() {
    final epub = epubCursor!.finish();
    final effective = metadata!;
    final ranges = effective.chapters;
    // 与读取旁车时一致，超过最终正文长度的无效旁车整体忽略。
    final merged =
        ranges != null &&
            ranges.isNotEmpty &&
            ranges.last.end > epub.pages.length
        ? epub.metadata
        : ComicMetaData(
            title: effective.title,
            author: effective.author,
            tags: effective.tags,
            description: effective.description,
            bangumiSubjectId: effective.bangumiSubjectId,
            chapters: ranges ?? epub.metadata.chapters,
          );
    return _withEpubLayout(
      index!,
      epub.pages,
      merged,
      epub.metadata,
      cover: epub.coverEntry,
    );
  }

  Future<RemoteArchiveComic> inspect(
    ZipRangeRead read, {
    CancelToken? cancelToken,
  }) async {
    if (isInspected) return withMetadata(metadata);
    if (isPdf) {
      final pdf = await RemotePdfReader.inspect(
        size: size,
        read: read,
        sourceName: 'remote-pdf:$version',
        fallbackTitle: comicFileStem(path),
        cancelToken: cancelToken,
      );
      return _withPdfLayout(
        pdf.pageCount,
        metadata ?? pdf.metadata,
        pdf.metadata,
      );
    }
    final zip = index ?? await RemoteZipIndex.read(fileSize: size, read: read);
    if (_isEpub) {
      final epub = await RemoteEpubIndex.read(
        zip: zip,
        read: read,
        fallbackTitle: comicFileStem(path),
      );
      return _withEpubLayout(
        zip,
        epub.pages,
        metadata ?? epub.metadata,
        epub.metadata,
        cover: epub.coverEntry,
      );
    }
    final layout = ComicZipLayout.fromIndex(zip);
    final embedded = await layout.readMetadata(zip, read);
    return _withLayout(zip, layout, metadata ?? embedded, embedded);
  }

  RemoteArchiveComic _withLayout(
    RemoteZipIndex zip,
    ComicZipLayout layout,
    ComicMetaData? effective,
    ComicMetaData? embedded,
  ) {
    final chapters = layout.chapters(effective);
    return RemoteArchiveComic(
      path: path,
      size: size,
      eTag: eTag,
      modifiedAt: modifiedAt,
      index: zip,
      metadata: effective,
      embeddedMetadata: embedded,
      chapters: chapters.titles,
      chapterImages: _chapterImages(chapters, (i) => layout.pages[i].name),
      coverEntry: layout.cover.name,
    );
  }

  RemoteArchiveComic _withEpubLayout(
    RemoteZipIndex zip,
    List<String> pages,
    ComicMetaData? effective,
    ComicMetaData? embedded, {
    required String cover,
  }) {
    final chapters = ComicChapterLayout.flat(
      pageCount: pages.length,
      rangePrefix: '__epub_range_',
      metadata: effective,
    );
    return RemoteArchiveComic(
      path: path,
      size: size,
      eTag: eTag,
      modifiedAt: modifiedAt,
      index: zip,
      epubPages: List<String>.unmodifiable(pages),
      metadata: effective,
      embeddedMetadata: embedded,
      chapters: chapters.titles,
      chapterImages: _chapterImages(chapters, (i) => pages[i]),
      coverEntry: cover,
    );
  }

  RemoteArchiveComic _withPdfLayout(
    int count,
    ComicMetaData? effective,
    ComicMetaData? embedded,
  ) {
    if (count <= 0) throw const FormatException('PDF contains no pages');
    final chapters = ComicChapterLayout.flat(
      pageCount: count,
      rangePrefix: '__pdf_range_',
      metadata: effective,
    );
    return RemoteArchiveComic(
      path: path,
      size: size,
      eTag: eTag,
      modifiedAt: modifiedAt,
      pdfPageCount: count,
      pdfReadId: pdfReadId,
      metadata: effective,
      embeddedMetadata: embedded,
      chapters: chapters.titles,
      chapterImages: _chapterImages(chapters, (i) => 'pdf:${i + 1}'),
      coverEntry: 'pdf:1',
    );
  }

  static Map<String, List<String>> _chapterImages(
    ComicChapterLayout chapters,
    String Function(int index) imageAt,
  ) => {
    for (final chapter in chapters.positions.entries)
      chapter.key: chapter.value.map(imageAt).toList(),
  };

  Map<String, dynamic> toJson() => {
    'path': path,
    'size': size,
    'eTag': eTag,
    'modifiedAt': modifiedAt,
    // 其他分卷完成时也可能序列化整部作品，未完成的分卷只保留文件摘要。
    if (epubCursor == null) ...{
      if (index != null) 'index': index!.toJson(),
      if (epubPages != null) 'epubPages': epubPages,
      if (pdfPageCount != null) 'pdfPageCount': pdfPageCount,
      if (requiresFullDownload) 'requiresFullDownload': true,
      if (pdfReadId != null) 'pdfReadId': pdfReadId,
      if (metadata != null) 'metadata': metadata!.toJson(),
      'embeddedMetadata': embeddedMetadata?.toJson(),
      'chapters': chapters,
      'chapterImages': chapterImages,
      'coverEntry': coverEntry,
    },
  };

  factory RemoteArchiveComic.fromJson(Map<String, dynamic> json) {
    final metadata = json['metadata'] is Map
        ? ComicMetaData.fromJson(
            Map<String, dynamic>.from(json['metadata'] as Map),
          )
        : null;
    final embedded = json.containsKey('embeddedMetadata')
        ? json['embeddedMetadata']
        : json['metadata'];
    return RemoteArchiveComic(
      path: json['path'] as String,
      size: json['size'] as int,
      eTag: json['eTag'] as String?,
      modifiedAt: json['modifiedAt'] as int?,
      index: json['index'] is Map
          ? RemoteZipIndex.fromJson(
              Map<String, dynamic>.from(json['index'] as Map),
            )
          : null,
      epubPages: json['epubPages'] is List
          ? List<String>.from(json['epubPages'] as List)
          : null,
      pdfPageCount: json['pdfPageCount'] as int?,
      requiresFullDownload: json['requiresFullDownload'] == true,
      pdfReadId: json['pdfReadId'] as String?,
      metadata: metadata,
      embeddedMetadata: embedded is Map
          ? ComicMetaData.fromJson(Map<String, dynamic>.from(embedded))
          : null,
      chapters: Map<String, String>.from(json['chapters'] as Map? ?? const {}),
      chapterImages: {
        for (final entry in (json['chapterImages'] as Map? ?? const {}).entries)
          entry.key as String: List<String>.from(entry.value as List),
      },
      coverEntry: json['coverEntry'] as String?,
    );
  }
}
