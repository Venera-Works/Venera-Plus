import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/features/local_comics/local_comic_document.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/file_type.dart';

typedef DocumentImportProgress = void Function(int current, int total);

class DocumentImportCancellation {
  DocumentImportCancellation({bool Function()? shouldCancel})
    : _shouldCancel = shouldCancel;

  final bool Function()? _shouldCancel;
  bool _cancelled = false;

  bool get isCancelled => _cancelled || (_shouldCancel?.call() ?? false);

  void cancel() => _cancelled = true;

  void throwIfCancelled() {
    if (isCancelled) throw const DocumentImportCancelled();
  }
}

class DocumentImportCancelled implements Exception {
  const DocumentImportCancelled();
}

class DocumentImportDuplicateTitle implements Exception {
  const DocumentImportDuplicateTitle(this.title);

  final String title;

  @override
  String toString() => 'Comic with name $title already exists';
}

class DocumentImportSession {
  DocumentImportSession._({required this.title, required this.directory});

  final String title;
  final Directory directory;

  static String findUniqueDirectoryName(
    String localPath,
    String baseName, {
    bool preserveOriginalName = false,
  }) {
    bool isTaken(String name) {
      final path = FilePath.join(localPath, name);
      return Directory(path).existsSync() ||
          File(path).existsSync() ||
          (preserveOriginalName &&
              !path.startsWith('android://') &&
              FileSystemEntity.isLinkSync(path));
    }

    if (preserveOriginalName) {
      validateFileNameComponent(baseName);
      if (Platform.isWindows &&
          (RegExp(r'[<>:"|?*\x00-\x1f]|[. ]$').hasMatch(baseName) ||
              RegExp(
                r'^(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(?:\.|$)',
                caseSensitive: false,
              ).hasMatch(baseName))) {
        throw FormatException('Invalid file name', baseName);
      }
      var candidate = baseName;
      for (var i = 1; isTaken(candidate); i++) {
        candidate = '$baseName($i)';
      }
      return candidate;
    }
    String sanitizedBase;
    try {
      sanitizedBase = sanitizeFileName(
        baseName,
        maxLength: maxSanitizedFileNameLength,
      );
    } catch (_) {
      sanitizedBase = 'comic';
    }
    var candidate = sanitizedBase;
    var i = 1;
    while (isTaken(candidate)) {
      final suffix = '($i)';
      final stemLength = maxSanitizedFileNameLength - suffix.length;
      candidate =
          '${sanitizedBase.substring(0, sanitizedBase.length < stemLength ? sanitizedBase.length : stemLength)}$suffix';
      i++;
    }
    return candidate;
  }

  /// Create synchronously on the caller isolate before any asynchronous copy.
  /// Even an empty directory belongs to its writer and must never be reused.
  static Directory allocateDirectory(
    String localPath,
    String baseName, {
    bool preserveOriginalName = false,
  }) {
    final name = findUniqueDirectoryName(
      localPath,
      baseName,
      preserveOriginalName: preserveOriginalName,
    );
    return Directory(FilePath.join(localPath, name))
      ..createSync(recursive: true);
  }

  static DocumentImportSession start(
    String title, {
    bool allowDuplicateTitle = false,
  }) {
    final normalizedTitle = title.trim();
    checkTitle(normalizedTitle, allowDuplicateTitle: allowDuplicateTitle);
    final directory = allocateDirectory(LocalManager().path, normalizedTitle);
    return DocumentImportSession._(
      title: normalizedTitle,
      directory: directory,
    );
  }

  static void checkTitle(
    String normalizedTitle, {
    bool allowDuplicateTitle = false,
    bool matchDirectory = true,
  }) {
    if (normalizedTitle.isEmpty) {
      throw const FormatException('Document title is empty');
    }
    if (allowDuplicateTitle) return;
    final manager = LocalManager();
    final match = manager.findByName(normalizedTitle);
    if (match != null &&
        (matchDirectory ||
            match.title == normalizedTitle ||
            manager
                .getComics(LocalSortType.name)
                .any((comic) => comic.title == normalizedTitle))) {
      throw DocumentImportDuplicateTitle(normalizedTitle);
    }
  }

  static Future<LocalComic> importOriginal(
    File source, {
    String? originalFileName,
    String? title,
    File? metadataSidecar,
    File? coverSidecar,
    bool discoverSidecars = true,
    bool allowDuplicateTitle = false,
    DocumentImportProgress? onProgress,
    DocumentImportCancellation? cancellation,
    Future<void> Function(File original)? validateOriginal,
    Future<void> Function(LocalComic comic)? registerComic,
  }) async {
    cancellation?.throwIfCancelled();
    final fileName = originalFileName ?? source.name;
    validateFileNameComponent(fileName);
    if (discoverSidecars) {
      final adjacent = await findSidecars(source.parent, fileName);
      metadataSidecar ??= adjacent.metadata;
      coverSidecar ??= adjacent.cover;
    }
    cancellation?.throwIfCancelled();
    final directory = allocateDirectory(
      LocalManager().path,
      comicFileStem(fileName),
    );
    try {
      final original = directory.joinFile(fileName);
      await copyFile(
        source,
        original,
        requireNonEmpty: true,
        onProgress: onProgress,
        cancellation: cancellation,
      );
      File? metadata;
      File? cover;
      if (metadataSidecar != null) {
        final expected = '$fileName.metadata.json';
        final sidecarName =
            metadataSidecar.name.toLowerCase() == expected.toLowerCase()
            ? metadataSidecar.name
            : expected;
        metadata = directory.joinFile(sidecarName);
        await copyFile(metadataSidecar, metadata, cancellation: cancellation);
      }
      if (coverSidecar != null) {
        if (!isComicImageFileName(coverSidecar.name)) {
          throw const FormatException('Unsupported cover image type');
        }
        final sidecarName =
            matchesComicCoverFileName(coverSidecar.name, prefix: fileName)
            ? coverSidecar.name
            : '$fileName.cover.${comicFileExtension(coverSidecar.name)}';
        cover = directory.joinFile(sidecarName);
        await copyFile(
          coverSidecar,
          cover,
          requireNonEmpty: true,
          cancellation: cancellation,
        );
      }
      cancellation?.throwIfCancelled();
      await validateOriginal?.call(original);
      cancellation?.throwIfCancelled();
      final comic = await _inspectOriginal(
        original,
        directory: directory.name,
        metadataSidecar: metadata,
        coverSidecar: cover,
        title: title,
        cancellation: cancellation,
      );
      cancellation?.throwIfCancelled();
      checkTitle(
        comic.title,
        allowDuplicateTitle: allowDuplicateTitle,
        matchDirectory: false,
      );
      await registerComic?.call(comic);
      return comic;
    } catch (_) {
      await directory.deleteIgnoreError(recursive: true);
      rethrow;
    }
  }

  static Future<LocalComic> readOriginal(
    File original, {
    required DateTime createdAt,
    Iterable<File>? siblings,
    String? id,
  }) async {
    final adjacent = siblings == null
        ? await findSidecars(original.parent, original.name)
        : matchSidecars(
            siblings.toList()
              ..sort((a, b) => compareComicFileNames(a.name, b.name)),
            original.name,
          );
    return _inspectOriginal(
      original,
      directory: original.parent.name,
      metadataSidecar: adjacent.metadata,
      coverSidecar: adjacent.cover,
      createdAt: createdAt,
      id: id,
    );
  }

  static Future<LocalComic> _inspectOriginal(
    File original, {
    required String directory,
    File? metadataSidecar,
    File? coverSidecar,
    String? title,
    DateTime? createdAt,
    DocumentImportCancellation? cancellation,
    String? id,
  }) async {
    final document = await LocalComicDocument.inspect(
      original,
      metadataSidecar: metadataSidecar,
    );
    cancellation?.throwIfCancelled();
    final metadata = document.metadata;
    final cover =
        coverSidecar ??
        await writeOriginalCover(
          original,
          document,
          cancellation: cancellation,
        );
    return LocalComic(
      id: id ?? LocalManager().findValidId(ComicType.local),
      title: title?.trim() ?? metadata.title.trim(),
      subtitle: metadata.author,
      tags: metadata.tags,
      directory: directory,
      chapters: ComicChapters(document.chapterTitles),
      cover: cover.name,
      comicType: ComicType.local,
      downloadedChapters: document.chapterTitles.keys.toList(),
      createdAt: createdAt ?? DateTime.now(),
      originalFileName: original.name,
      description: metadata.description,
      bangumiSubjectId: metadata.bangumiSubjectId,
      chapterPageCounts: document.chapterPageCounts,
    );
  }

  static Future<File> writeOriginalCover(
    File original,
    LocalComicDocument document, {
    DocumentImportCancellation? cancellation,
  }) async {
    final cover = await document.readCover();
    cancellation?.throwIfCancelled();
    final format = detectFileType(cover.bytes);
    final detected = format.mime == 'image/jpeg'
        ? 'jpg'
        : comicFileExtension('cover${format.ext}');
    final extension = comicImageExtensions.contains(detected)
        ? detected
        : _normalizeExtension(cover.extension);
    final file = original.parent.joinFile('${original.name}.cover.$extension');
    await file.writeAsBytes(cover.bytes, flush: true);
    return file;
  }

  static Future<({File? metadata, File? cover})> findSidecars(
    Directory parent,
    String fileName,
  ) async {
    final List<File> siblings;
    try {
      siblings = await parent
          .list(followLinks: false)
          .where((entry) => entry is File)
          .cast<File>()
          .toList();
    } on PathAccessException {
      // 文件选择器可能只授予原文件的读取权限。
      return (metadata: null, cover: null);
    }
    siblings.sort((a, b) => compareComicFileNames(a.name, b.name));
    return matchSidecars(siblings, fileName);
  }

  static ({File? metadata, File? cover}) matchSidecars(
    List<File> sortedSiblings,
    String? prefix,
  ) {
    final metadataName = prefix == null
        ? 'metadata.json'
        : '$prefix.metadata.json';
    return (
      metadata:
          sortedSiblings
              .where((file) => file.name == metadataName)
              .firstOrNull ??
          sortedSiblings
              .where(
                (file) => file.name.toLowerCase() == metadataName.toLowerCase(),
              )
              .firstOrNull,
      cover: findMatchingComicCover(
        sortedSiblings,
        nameOf: (file) => file.name,
        prefix: prefix,
      ),
    );
  }

  static Future<void> copyFile(
    File source,
    File destination, {
    bool requireNonEmpty = false,
    DocumentImportProgress? onProgress,
    DocumentImportCancellation? cancellation,
  }) => copyFileBytesChecked(
    source,
    destination,
    requireNonEmpty: requireNonEmpty,
    checkStop: cancellation?.throwIfCancelled,
    onProgress: onProgress,
  );

  String pagePath({
    required int pageIndex,
    required String extension,
    String? chapterId,
  }) {
    final normalizedExtension = _normalizeExtension(extension);
    final fileName =
        '${pageIndex.toString().padLeft(4, '0')}.$normalizedExtension';
    if (chapterId == null) {
      return FilePath.join(directory.path, fileName);
    }
    final chapterDirectory = Directory(FilePath.join(directory.path, chapterId))
      ..createSync(recursive: true);
    return FilePath.join(chapterDirectory.path, fileName);
  }

  Future<void> copyPage(
    File source, {
    required int pageIndex,
    required String extension,
    String? chapterId,
  }) {
    return source.copyMem(
      pagePath(
        pageIndex: pageIndex,
        extension: extension,
        chapterId: chapterId,
      ),
    );
  }

  Future<String> copyCover(File source, {required String extension}) async {
    final coverName = 'cover.${_normalizeExtension(extension)}';
    await source.copyMem(FilePath.join(directory.path, coverName));
    return coverName;
  }

  LocalComic finish({
    required String author,
    required List<String> tags,
    required String cover,
    Map<String, String>? chapters,
    String description = '',
    int? bangumiSubjectId,
    Map<String, int> chapterPageCounts = const {},
  }) {
    final normalizedChapters = chapters == null || chapters.isEmpty
        ? null
        : Map<String, String>.from(chapters);
    return LocalComic(
      id: LocalManager().findValidId(ComicType.local),
      title: title,
      subtitle: author,
      tags: tags,
      directory: directory.name,
      chapters: normalizedChapters == null
          ? null
          : ComicChapters(normalizedChapters),
      cover: cover,
      comicType: ComicType.local,
      downloadedChapters: normalizedChapters?.keys.toList() ?? const [],
      createdAt: DateTime.now(),
      description: description,
      bangumiSubjectId: bangumiSubjectId,
      chapterPageCounts: chapterPageCounts,
    );
  }

  Future<void> abort() async {
    await directory.deleteIgnoreError(recursive: true);
  }

  static String _normalizeExtension(String extension) {
    final normalized = extension.startsWith('.')
        ? extension.substring(1)
        : extension;
    if (normalized.isEmpty) {
      throw const FormatException('Image extension is empty');
    }
    return normalized.toLowerCase();
  }
}
