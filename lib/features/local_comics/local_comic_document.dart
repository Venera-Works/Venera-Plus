import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/missing_download_page.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/images.dart';

import 'local.dart';
import 'local_comic_metadata_rules.dart';
import 'local_comic_volume_work.dart';

const _documentPagePrefix = ImageDownloader.localDocumentPagePrefix;
const _pdfPageDigestPrefix = 'sha256:';

bool isLocalDocumentPageKey(String key) => key.startsWith(_documentPagePrefix);

bool isLocalComicPageKey(String key) => ImageDownloader.isLocalComicImage(key);

class LocalComicDocument {
  LocalComicDocument._(
    this._original,
    this._index,
    this.metadata,
    this._layout,
  );

  final File _original;
  final _LocalDocumentIndex _index;
  final ComicChapterLayout _layout;
  final ComicMetaData metadata;

  bool get hasEmbeddedMetadata => _index.hasEmbeddedMetadata;

  late final Map<String, String> chapterTitles = _displayChapterTitles();

  Map<String, String> _displayChapterTitles() {
    final titles = comicArchiveChapterTitles(
      _original.name,
      _layout.titles,
      metadata: metadata,
      root: _index.zipLayout?.root ?? '',
    );
    final root = titles['__root__'];
    if (metadata.chapters?.isNotEmpty != true &&
        (root == 'Full book' || root == 'Images')) {
      titles['__root__'] = root!.tl;
    }
    return titles;
  }

  late final Map<String, int> chapterPageCounts = {
    for (final chapter in _layout.positions.entries)
      chapter.key: chapter.value.length,
  };

  static Future<LocalComicDocument> inspect(
    File original, {
    File? metadataSidecar,
  }) async {
    final index = await _LocalDocumentIndex.load(original);
    final embedded = index.embeddedMetadata;
    final stem = comicFileStem(original.name).trim();
    final fallback = ComicMetaData(
      title: embedded?.title.trim().isNotEmpty == true
          ? embedded!.title
          : stem.isNotEmpty
          ? stem
          : comicFileExtension(original.name).toUpperCase(),
      author: embedded?.author ?? '',
      tags: embedded?.tags ?? const [],
      description: embedded?.description ?? '',
      chapters: embedded?.chapters,
      bangumiSubjectId: embedded?.bangumiSubjectId,
    );
    final sidecar = metadataSidecar ?? await findMetadataSidecar(original);
    Map<String, dynamic>? overrides;
    if (sidecar != null) {
      try {
        overrides = decodeLocalComicMetadata(
          utf8.decode(await readFileBytesChecked(sidecar)),
        );
      } on FormatException catch (error) {
        Log.warning('Local comic metadata', '忽略 ${sidecar.path}：$error');
      }
    }
    final metadata = mergeLocalComicMetadata(
      fallback,
      overrides,
      pageCount: index.pageCount,
    );
    final layout =
        index.zipLayout?.chapters(metadata) ??
        ComicChapterLayout.flat(
          pageCount: index.pageCount,
          rangePrefix: index.epub == null ? '__pdf_range_' : '__epub_range_',
          metadata: metadata,
        );
    return LocalComicDocument._(original, index, metadata, layout);
  }

  static Future<File?> findMetadataSidecar(File original) async {
    final expected = '${original.name}.metadata.json';
    final exact = original.parent.joinFile(expected);
    if (await exact.exists()) return exact;
    final matches = await original.parent
        .list(followLinks: false)
        .where(
          (entry) =>
              entry is File &&
              entry.name.toLowerCase() == expected.toLowerCase(),
        )
        .cast<File>()
        .toList();
    matches.sort((a, b) => compareComicFileNames(a.name, b.name));
    return matches.firstOrNull;
  }

  Future<({Uint8List bytes, String extension})> readCover() async {
    final index = await _LocalDocumentIndex.load(_original);
    final entry =
        index.zipLayout?.cover ??
        (index.epub == null
            ? null
            : index.archiveEntries[index.epub!.coverEntry]!);
    return (
      bytes: await index.readImage(_original, entry, 0),
      extension: index.extensionOf(entry),
    );
  }

  List<String> imageKeys(LocalComic comic, String chapterId) {
    final positions = _layout.positions[chapterId];
    if (positions == null) {
      throw FileSystemException(
        'Original comic chapter is unavailable',
        _original.path,
      );
    }
    return [
      for (final position in positions) _imageKey(_index, comic, position),
    ];
  }

  static Future<List<String>> volumeImageKeys(
    File original,
    LocalComic comic,
    String member,
  ) async {
    final index = await _LocalDocumentIndex.load(original);
    return List.generate(
      index.pageCount,
      (position) => _imageKey(index, comic, position, member: member),
    );
  }

  static Future<List<String>> cloudImageKeys(
    LocalComic comic,
    String chapterId,
  ) async {
    try {
      return await _cloudImageKeys(comic, chapterId);
    } on FileSystemException {
      final current = _replacementFor(comic, chapterId);
      if (current == null) rethrow;
      return _cloudImageKeys(current, chapterId);
    }
  }

  static Future<List<String>> _cloudImageKeys(
    LocalComic comic,
    String chapterId,
  ) async {
    final chapter = comic.cloudOriginal!.chapters[chapterId];
    if (chapter == null) {
      throw FileSystemException(
        'Original comic chapter is unavailable',
        chapterId,
      );
    }
    final originalPath = chapter.originalPath;
    final original = originalPath == null
        ? null
        : localComicVolumeFile(Directory(comic.baseDir), originalPath);
    if (chapter.complete && chapter.indexPath == null && original != null) {
      if (comic.isVolumeWork) {
        return volumeImageKeys(original, comic, chapterId);
      }
      final document = await inspect(original);
      return document.imageKeys(
        comic,
        comic.chapters == null ? document.chapterTitles.keys.single : chapterId,
      );
    }

    final index = await _CloudChapterIndex.load(chapter, chapterId, original);
    return [
      for (final (position, ref) in index.pages.indexed)
        if (!index.checkpoint.availablePages.contains(ref))
          '$missingCloudOriginalPagePrefix${Uri.encodeComponent(comic.id)}/'
              '${Uri.encodeComponent(chapterId)}/$position'
        else if (originalPath == null)
          'file://${localComicVolumeFile(Directory(comic.baseDir), ref).path}'
        else
          _encodeDocumentPage((
            type: comic.comicType,
            id: comic.id,
            createdAt: comic.createdAt.millisecondsSinceEpoch,
            relativePath: chapterId,
            position: position,
            entry: index.entry(ref)?.name,
            extension: index.extension(ref),
            stamp: index.stamp(ref),
            isVolumeWork: comic.isVolumeWork,
            isCloudOriginal: true,
          )),
    ];
  }

  static String _imageKey(
    _LocalDocumentIndex index,
    LocalComic comic,
    int position, {
    String? member,
  }) {
    final entry = index.entryAt(position);
    // PDF 使用文件修订标识。ZIP 和 EPUB 可从已有索引识别原始图片。
    return _encodeDocumentPage((
      type: comic.comicType,
      id: comic.id,
      createdAt: comic.createdAt.millisecondsSinceEpoch,
      relativePath: member ?? comic.originalRelativePath!,
      position: position,
      entry: entry?.name,
      extension: index.extensionOf(entry),
      stamp: member == null || entry == null
          ? index.stamp
          : _archivePageStamp(entry),
      isVolumeWork: member != null,
      isCloudOriginal: false,
    ));
  }
}

typedef _DocumentPage = ({
  ComicType type,
  String id,
  int createdAt,
  String relativePath,
  int position,
  String? entry,
  String extension,
  String stamp,
  bool isVolumeWork,
  bool isCloudOriginal,
});

String _encodeDocumentPage(_DocumentPage page, {String? stamp}) {
  final value = jsonEncode([
    page.type.value,
    page.id,
    page.createdAt,
    page.relativePath,
    page.position,
    page.entry,
    page.extension,
    stamp ?? page.stamp,
    if (page.isVolumeWork) true,
    if (page.isCloudOriginal) 'cloud',
  ]);
  return '$_documentPagePrefix${base64Url.encode(utf8.encode(value))}';
}

_DocumentPage _parseDocumentPage(String key) {
  final value = jsonDecode(
    utf8.decode(base64Url.decode(key.substring(_documentPagePrefix.length))),
  );
  if (value
      case [
        final int type,
        final String id,
        final int createdAt,
        final String relativePath,
        final int position,
        final String? entry,
        final String extension,
        final String stamp,
        ...final suffix,
      ]
      when position >= 0 &&
          comicImageExtensions.contains(extension) &&
          (suffix.isEmpty ||
              suffix.length == 1 &&
                  (suffix.single == true || suffix.single == 'cloud') ||
              suffix.length == 2 &&
                  suffix.first == true &&
                  suffix.last == 'cloud')) {
    return (
      type: ComicType(type),
      id: id,
      createdAt: createdAt,
      relativePath: relativePath,
      position: position,
      entry: entry,
      extension: extension,
      stamp: stamp,
      isVolumeWork: suffix.firstOrNull == true,
      isCloudOriginal: suffix.lastOrNull == 'cloud',
    );
  }
  throw const FormatException('Invalid original comic page key');
}

String _archivePageStamp(RemoteZipEntry entry) =>
    '${entry.crc32}:${entry.uncompressedSize}';

String _pdfPageStamp(Uint8List bytes) =>
    '$_pdfPageDigestPrefix${sha256.convert(bytes)}';

bool isLocalPdfVolumePageKey(String key) {
  if (!isLocalDocumentPageKey(key)) return false;
  final page = _parseDocumentPage(key);
  return page.isVolumeWork && page.entry == null;
}

/// 只为收藏的 PDF 页保存可跨迁库校验的内容标识。
Future<String> localPdfVolumeFavoriteKey(String imageKey) async {
  final page = _parseDocumentPage(imageKey);
  final bytes = await readLocalComicPage(imageKey);
  return _encodeDocumentPage(page, stamp: _pdfPageStamp(bytes));
}

/// 扩展名不带点，兼容旧导出器传入的路径。
String localComicPageExtension(String imageKey) =>
    isLocalDocumentPageKey(imageKey)
    ? _parseDocumentPage(imageKey).extension
    : comicFileExtension(imageKey);

Future<Uint8List> readLocalComicPage(
  String imageKey, {
  void Function()? checkStop,
  Future<void>? cancelSignal,
  ({LocalComic comic, String member, int page})? expectedVolumePage,
}) async {
  if (!isLocalDocumentPageKey(imageKey)) {
    if (expectedVolumePage != null) {
      throw FileSystemException(
        'Original comic page is unavailable',
        expectedVolumePage.member,
      );
    }
    return ImageDownloader.readLocalComicImage(
      imageKey,
      checkStop: checkStop,
      cancelSignal: cancelSignal,
    );
  }

  checkStop?.call();
  final page = _parseDocumentPage(imageKey);
  final hasPdfDigest =
      page.isVolumeWork &&
      page.entry == null &&
      page.stamp.startsWith(_pdfPageDigestPrefix);
  if (expectedVolumePage != null &&
      (!page.isVolumeWork ||
          page.id != expectedVolumePage.comic.id ||
          page.type != expectedVolumePage.comic.comicType ||
          page.relativePath != expectedVolumePage.member ||
          page.position + 1 != expectedVolumePage.page ||
          (page.entry == null && !hasPdfDigest))) {
    throw FileSystemException(
      'Original comic page is unavailable',
      expectedVolumePage.member,
    );
  }
  final comic = LocalManager().find(page.id, page.type);
  if (comic == null ||
      comic.createdAt.millisecondsSinceEpoch != page.createdAt ||
      comic.isVolumeWork != page.isVolumeWork) {
    throw FileSystemException(
      'Original comic is unavailable',
      page.relativePath,
    );
  }
  if (page.isCloudOriginal) {
    final String chapterId = page.relativePath;
    Uint8List bytes;
    try {
      bytes = await _readCloudPage(comic, page, hasPdfDigest);
    } on FileSystemException {
      final current = _replacementFor(comic, chapterId);
      if (current == null) rethrow;
      bytes = await _readCloudPage(current, page, hasPdfDigest);
    }
    if (hasPdfDigest && _pdfPageStamp(bytes) != page.stamp) {
      throw FileSystemException(
        'Original comic page has changed',
        comic.baseDir,
      );
    }
    checkStop?.call();
    return bytes;
  }
  final original = page.isVolumeWork
      ? comic.volumeFile(page.relativePath)
      : comic.originalRelativePath == page.relativePath
      ? comic.originalFile
      : null;
  if (original == null) {
    throw FileSystemException(
      'Original comic is unavailable',
      page.relativePath,
    );
  }
  final index = await _LocalDocumentIndex.load(original);
  checkStop?.call();
  if (page.position >= index.pageCount) {
    throw FileSystemException(
      'Original comic page is unavailable',
      original.path,
    );
  }
  final entry = index.entryAt(page.position);
  if (page.entry != entry?.name || page.extension != index.extensionOf(entry)) {
    throw FileSystemException('Original comic page has changed', original.path);
  }
  if (page.isVolumeWork &&
      !hasPdfDigest &&
      page.stamp != (entry == null ? index.stamp : _archivePageStamp(entry))) {
    throw FileSystemException('Original comic page has changed', original.path);
  }
  final bytes = await index.readImage(original, entry, page.position);
  if ((page.isVolumeWork &&
          await _LocalDocumentIndex._revisionOf(original) != index.revision) ||
      (hasPdfDigest && _pdfPageStamp(bytes) != page.stamp)) {
    throw FileSystemException('Original comic page has changed', original.path);
  }
  checkStop?.call();
  return bytes;
}

// 读取旧索引或预览时，下载器可能刚切换并清理旧代。仅同一作品同一原件的
// 同章入口确已更新时重取一次，路径未变、作品重建等情况保留原异常。
LocalComic? _replacementFor(LocalComic comic, String chapterId) {
  final old = comic.cloudOriginal?.chapters[chapterId];
  if (old == null || old.indexPath == null) return null;
  final current = LocalManager().find(comic.id, comic.comicType);
  final next = current?.cloudOriginal?.chapters[chapterId];
  if (current == null ||
      next == null ||
      current.createdAt != comic.createdAt ||
      current.isVolumeWork != comic.isVolumeWork ||
      current.cloudOriginal?.sourceKey != comic.cloudOriginal?.sourceKey ||
      next.originalPath != old.originalPath ||
      (next.indexPath == old.indexPath && (old.complete || !next.complete))) {
    return null;
  }
  return current;
}

class _CloudChapterIndex {
  _CloudChapterIndex(this.checkpoint, this.pages, this.nativeArchive);

  final CloudOriginalLocalIndex checkpoint;
  final List<String> pages;
  final _LocalDocumentIndex? nativeArchive;
  RemoteZipIndex? get zip => checkpoint.zip ?? nativeArchive?.zip;

  RemoteZipEntry? entry(String ref) {
    if (zip == null) return null;
    final entry =
        checkpoint.zipEntries[ref] ?? nativeArchive?.archiveEntries[ref];
    if (entry == null) {
      throw FileSystemException('Original comic page is unavailable', ref);
    }
    return entry;
  }

  String extension(String ref) =>
      checkpoint.imageExtensions[ref] ??
      (checkpoint.pdfImages[ref] == null
          ? nativeArchive?.extensionOf(entry(ref)) ??
                (zip == null ? 'jpg' : comicFileExtension(ref))
          : comicFileExtension(checkpoint.pdfImages[ref]!));

  String stamp(String ref) {
    final item = entry(ref);
    return item == null ? ref : _archivePageStamp(item);
  }

  static Future<_CloudChapterIndex> load(
    CloudOriginalLocalChapter chapter,
    String chapterId,
    File? original,
  ) async {
    final path = chapter.indexPath;
    if (path == null) {
      throw const FileSystemException('Original comic index is unavailable');
    }
    final checkpoint = await CloudOriginalLocalIndex.load(path);
    final pages = checkpoint.pages[chapterId];
    if (pages == null || pages.length != chapter.pageCount) {
      throw FileSystemException(
        'Original comic chapter is unavailable',
        chapterId,
      );
    }
    // 迁移包保存页序，ZIP 偏移与 EPUB 图片类型从同一份完整原件读取。
    final nativeArchive =
        chapter.complete &&
            checkpoint.zip == null &&
            original != null &&
            comicFileExtension(original.name) != 'pdf'
        ? await _LocalDocumentIndex.load(original)
        : null;
    return _CloudChapterIndex(checkpoint, pages, nativeArchive);
  }
}

Future<Uint8List> _readCloudPage(
  LocalComic comic,
  _DocumentPage page,
  bool hasPdfDigest,
) async {
  final chapter = comic.cloudOriginal?.chapters[page.relativePath];
  final originalPath = chapter?.originalPath;
  if (chapter == null ||
      originalPath == null ||
      page.position >= chapter.pageCount) {
    throw FileSystemException(
      'Original comic page is unavailable',
      page.relativePath,
    );
  }
  final original = localComicVolumeFile(Directory(comic.baseDir), originalPath);
  if (chapter.complete && chapter.indexPath == null) {
    final _LocalDocumentIndex index;
    final int position;
    if (comic.isVolumeWork) {
      index = await _LocalDocumentIndex.load(original);
      position = page.position;
    } else {
      final document = await LocalComicDocument.inspect(original);
      final chapterId = comic.chapters == null
          ? document.chapterTitles.keys.single
          : page.relativePath;
      final mapped = document._layout.positions[chapterId]?.elementAtOrNull(
        page.position,
      );
      if (mapped == null) {
        throw FileSystemException(
          'Original comic page is unavailable',
          original.path,
        );
      }
      index = document._index;
      position = mapped;
    }
    if (position >= index.pageCount) {
      throw FileSystemException(
        'Original comic page is unavailable',
        original.path,
      );
    }
    final entry = index.entryAt(position);
    if (entry?.name != page.entry ||
        (entry != null && _archivePageStamp(entry) != page.stamp) ||
        (entry == null &&
            !hasPdfDigest &&
            page.stamp != 'pdf:${position + 1}')) {
      throw FileSystemException(
        'Original comic page has changed',
        original.path,
      );
    }
    return index.readImage(original, entry, position);
  }

  final index = await _CloudChapterIndex.load(
    chapter,
    page.relativePath,
    original,
  );
  final ref = index.pages[page.position];
  if (!index.checkpoint.availablePages.contains(ref)) {
    throw MissingDownloadPage(
      'This page has not been downloaded. Resume the download from Downloads.'
          .tl,
    );
  }
  final zip = index.zip;
  if (zip != null) {
    final entry = index.entry(ref)!;
    if (ref != page.entry || _archivePageStamp(entry) != page.stamp) {
      throw FileSystemException('Original comic page has changed', ref);
    }
    final partial = index.checkpoint.partialPath;
    final file = chapter.complete || partial == null
        ? original
        : cloudOriginalDataFile(partial);
    return _withRangeReader(
      file,
      (read) => zip.readEntry(entry, read, prefetch: false),
    );
  }
  final number = ref.startsWith('pdf:') ? int.tryParse(ref.substring(4)) : null;
  if (number == null ||
      page.entry != null ||
      (!hasPdfDigest && ref != page.stamp)) {
    throw FileSystemException('Original comic page has changed', ref);
  }
  final image = index.checkpoint.pdfImages[ref];
  if (!chapter.complete && image != null) {
    return readFileBytesChecked(cloudOriginalDataFile(image));
  }
  return RemotePdfReader.renderPage(
    size: (await _LocalDocumentIndex._revisionOf(original)).size,
    read: localPdfRangeReader(original),
    sourceName: original.path,
    localPath: original.path,
    pageNumber: number,
  );
}

typedef _FileRevision = ({int size, DateTime modified, DateTime changed});

class _LocalDocumentIndex {
  _LocalDocumentIndex(
    this.revision,
    this.pageCount,
    this.embeddedMetadata, {
    this.zip,
    this.zipLayout,
    this.epub,
  });

  final _FileRevision revision;
  final int pageCount;
  final ComicMetaData? embeddedMetadata;
  final RemoteZipIndex? zip;
  final ComicZipLayout? zipLayout;
  final RemoteEpubIndex? epub;

  bool get hasEmbeddedMetadata =>
      epub?.hasEmbeddedMetadata ?? (embeddedMetadata != null);

  late final String stamp =
      '${revision.size}:${revision.modified.microsecondsSinceEpoch}:${revision.changed.microsecondsSinceEpoch}';

  late final Map<String, RemoteZipEntry> archiveEntries = {
    for (final entry in zip?.entries ?? const <RemoteZipEntry>[])
      if (!entry.isDirectory) entry.name: entry,
  };

  RemoteZipEntry? entryAt(int position) =>
      zipLayout?.pages[position] ??
      (epub == null ? null : archiveEntries[epub!.pages[position]]!);

  String extensionOf(RemoteZipEntry? entry) => entry == null
      ? 'jpg'
      : epub?.imageExtension(entry.name) ?? comicFileExtension(entry.name);

  Future<Uint8List> readImage(
    File original,
    RemoteZipEntry? entry,
    int position,
  ) async {
    if (entry == null) {
      return RemotePdfReader.renderPage(
        size: revision.size,
        read: localPdfRangeReader(original),
        sourceName: original.path,
        localPath: original.path,
        pageNumber: position + 1,
        expectedPageCount: pageCount,
      );
    }
    final bytes = await _withRangeReader(
      original,
      (read) => zip!.readEntry(entry, read, prefetch: false),
    );
    if (bytes.isEmpty) {
      throw const FormatException('Original comic image is empty');
    }
    return bytes;
  }

  static final _cache =
      <String, ({_FileRevision revision, Future<_LocalDocumentIndex> index})>{};

  static Future<_FileRevision> _revisionOf(File file) async {
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw FileSystemException(
        'Original comic file is unavailable',
        file.path,
      );
    }
    var size = stat.size;
    if (size <= 0 && file.path.startsWith('android://')) {
      // 文档提供者可能不填写长度，直接查询已打开的文件描述符。
      final input = await file.open();
      try {
        size = await input.length();
      } finally {
        await input.close();
      }
    }
    return (size: size, modified: stat.modified, changed: stat.changed);
  }

  static Future<_LocalDocumentIndex> load(File file) async {
    final revision = await _revisionOf(file);
    final cached = _cache.remove(file.path);
    final index = cached?.revision == revision
        ? cached!.index
        : _inspect(file, revision);
    _cache[file.path] = (revision: revision, index: index);
    if (_cache.length > 8) _cache.remove(_cache.keys.first);
    try {
      return await index;
    } catch (_) {
      if (identical(_cache[file.path]?.index, index)) _cache.remove(file.path);
      rethrow;
    }
  }

  static Future<_LocalDocumentIndex> _inspect(
    File file,
    _FileRevision revision,
  ) async {
    final extension = comicFileExtension(file.name);
    final _LocalDocumentIndex index;
    if (extension == 'pdf') {
      final pdf = await RemotePdfReader.inspect(
        size: revision.size,
        read: localPdfRangeReader(file),
        sourceName: file.path,
        fallbackTitle: comicFileStem(file.name),
        localPath: file.path,
      );
      index = _LocalDocumentIndex(revision, pdf.pageCount, pdf.metadata);
    } else if (const {'zip', 'cbz', 'epub'}.contains(extension)) {
      index = await _withRangeReader(file, (read) async {
        final zip = await RemoteZipIndex.read(
          fileSize: revision.size,
          read: read,
        );
        if (extension == 'epub') {
          final epub = await RemoteEpubIndex.read(
            zip: zip,
            read: read,
            fallbackTitle: comicFileStem(file.name),
          );
          return _LocalDocumentIndex(
            revision,
            epub.pages.length,
            epub.metadata,
            zip: zip,
            epub: epub,
          );
        }
        final layout = ComicZipLayout.fromIndex(zip);
        final metadata = await layout.readMetadata(zip, read);
        return _LocalDocumentIndex(
          revision,
          layout.pages.length,
          metadata,
          zip: zip,
          zipLayout: layout,
        );
      });
    } else {
      throw UnsupportedError('Unsupported original comic format: $extension');
    }
    if (await _revisionOf(file) != revision) {
      throw FileSystemException(
        'Original comic changed while reading its index',
        file.path,
      );
    }
    return index;
  }
}

// PDFium 的 SAF 分段请求可以并发，每段使用各自的随机访问文件。
ZipRangeRead localPdfRangeReader(File file) =>
    (offset, length) => _withRangeReader(file, (read) => read(offset, length));

Future<T> _withRangeReader<T>(
  File file,
  Future<T> Function(ZipRangeRead read) action,
) async {
  final input = await file.open();
  try {
    return await action((offset, length) async {
      await input.setPosition(offset);
      final bytes = await input.read(length);
      if (bytes.length == length) return bytes;
      final result = Uint8List(length)..setAll(0, bytes);
      var read = bytes.length;
      while (read < length) {
        final count = await input.readInto(result, read, length);
        if (count <= 0) {
          throw FileSystemException('Incomplete archive read', file.path);
        }
        read += count;
      }
      return result;
    });
  } finally {
    await input.close();
  }
}
