import 'dart:convert';

import 'archive_metadata.dart';
import 'comic_file_rules.dart';
import 'remote_zip.dart';

/// 章节引用原始正文顺序中的零基页位置。
class ComicChapterLayout {
  const ComicChapterLayout(this.titles, this.positions);

  final Map<String, String> titles;
  final Map<String, List<int>> positions;

  factory ComicChapterLayout.flat({
    required int pageCount,
    required String rangePrefix,
    ComicMetaData? metadata,
  }) {
    metadata?.validateChapterRanges(pageCount: pageCount);
    final ranges = metadata?.chapters;
    if (ranges == null || ranges.isEmpty) {
      return ComicChapterLayout(
        {'__root__': 'Images'},
        {'__root__': List.generate(pageCount, (index) => index)},
      );
    }
    return ComicChapterLayout(
      {
        for (var i = 0; i < ranges.length; i++)
          '$rangePrefix$i': ranges[i].title,
      },
      {
        for (var i = 0; i < ranges.length; i++)
          '$rangePrefix$i': [
            for (var page = ranges[i].start; page <= ranges[i].end; page++)
              page - 1,
          ],
      },
    );
  }
}

class ComicZipLayout {
  const ComicZipLayout._(
    this.root,
    this.pages,
    this.cover,
    this._metadataEntry,
  );

  final String root;
  final List<RemoteZipEntry> pages;
  final RemoteZipEntry cover;
  final RemoteZipEntry? _metadataEntry;

  static bool isPage(RemoteZipEntry entry) =>
      _isVisibleEntry(entry) &&
      isComicImageFileName(entry.name) &&
      !isNamedComicCover(entry.name);

  factory ComicZipLayout.fromIndex(RemoteZipIndex zip) {
    final visible = zip.entries.where(_isVisibleEntry).toList();
    final first = visible.firstOrNull?.name ?? '';
    final prefix = first.substring(0, first.indexOf('/') + 1);
    final root = visible.every((entry) => entry.name.startsWith(prefix))
        ? prefix
        : '';
    String relative(RemoteZipEntry entry) => entry.name.substring(root.length);
    final images =
        visible.where((entry) => isComicImageFileName(entry.name)).toList()
          ..sort((a, b) => _comparePaths(relative(a), relative(b)));
    final pages = images
        .where((entry) => !isNamedComicCover(entry.name))
        .toList();
    if (pages.isEmpty) {
      throw const FormatException('No images found in the ZIP/CBZ comic');
    }
    final covers = images.where((entry) => isNamedComicCover(entry.name));
    final cover =
        covers.where((entry) => !relative(entry).contains('/')).firstOrNull ??
        pages.where((entry) => !relative(entry).contains('/')).firstOrNull ??
        covers.firstOrNull ??
        pages.first;
    final metadata = visible
        .where((entry) => relative(entry).toLowerCase() == 'metadata.json')
        .firstOrNull;
    return ComicZipLayout._(root, pages, cover, metadata);
  }

  Future<ComicMetaData?> readMetadata(
    RemoteZipIndex zip,
    ZipRangeRead read,
  ) async {
    final entry = _metadataEntry;
    if (entry == null) return null;
    try {
      final metadata = ComicMetaData.fromJson(
        Map<String, dynamic>.from(
          jsonDecode(utf8.decode(await zip.readEntry(entry, read))) as Map,
        ),
      );
      metadata.validateChapterRanges(pageCount: pages.length);
      return metadata;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  ComicChapterLayout chapters(ComicMetaData? metadata) {
    if (metadata?.chapters?.isNotEmpty == true) {
      return ComicChapterLayout.flat(
        pageCount: pages.length,
        rangePrefix: '__cbz_range_',
        metadata: metadata,
      );
    }
    final titles = <String, String>{};
    final positions = <String, List<int>>{};
    for (var i = 0; i < pages.length; i++) {
      final name = pages[i].name.substring(root.length);
      final slash = name.lastIndexOf('/');
      final directory = slash < 0 ? '' : name.substring(0, slash);
      final id = directory.isEmpty ? '__root__' : 'dir:$directory';
      titles[id] = directory.isEmpty ? 'Images' : directory;
      (positions[id] ??= []).add(i);
    }
    return ComicChapterLayout(titles, positions);
  }
}

Map<String, String> comicArchiveChapterTitles(
  String fileName,
  Map<String, String> chapters, {
  required ComicMetaData? metadata,
  String root = '',
}) {
  if (metadata?.chapters?.isNotEmpty == true) return chapters;
  final rootName = root.isEmpty
      ? ''
      : root.substring(0, root.length - 1).trim();
  final prefix = _wholeChapterTitle.hasMatch(rootName) ? rootName : null;
  final fullBook =
      prefix ??
      _chapterTitleToken
          .firstMatch(comicFileStem(fileName))
          ?.group(0)
          ?.trim() ??
      'Full book';
  return {
    for (final chapter in chapters.entries)
      chapter.key: chapter.key == '__root__'
          ? chapters.length == 1
                ? fullBook
                : chapter.value
          : prefix == null
          ? chapter.value
          : '$prefix/${chapter.value}',
  };
}

const _chapterNumber = r'[0-9０-９零〇一二三四五六七八九十百千两]+(?:[.．][0-9０-９]+)?';
const _chapterTitlePattern =
    '(?:(?:第|全)?\\s*$_chapterNumber\\s*[卷巻话話回章册冊]|'
    '(?<![a-z0-9])(?:vol(?:ume)?|chapter|ch)\\.?\\s*$_chapterNumber(?![a-z0-9])|'
    '番外(?:篇)?|特典|特别篇|特別篇|序章|终章|終章)';
final _chapterTitleToken = RegExp(_chapterTitlePattern, caseSensitive: false);
final _wholeChapterTitle = RegExp(
  '^(?:$_chapterTitlePattern)\$',
  caseSensitive: false,
);

bool _isVisibleEntry(RemoteZipEntry entry) =>
    !entry.isDirectory &&
    !entry.name.split('/').any(isIgnoredComicStorageEntry);

int _comparePaths(String left, String right) {
  final a = left.split('/');
  final b = right.split('/');
  for (var i = 0; i < a.length && i < b.length; i++) {
    final order = compareComicFileNames(a[i], b[i]);
    if (order != 0) return order;
  }
  return a.length.compareTo(b.length);
}
