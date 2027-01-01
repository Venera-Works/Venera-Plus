import 'dart:convert';

import 'package:venera_plus/features/comic_storage/comic_storage.dart';

import 'remote_archive_comic.dart';

const remoteComicWorkPrefix = 'remote-work:';
const remoteComicWorkImagePrefix = 'remote-work-image:';

/// A file remains an independent range-readable archive inside a work.
class RemoteComicVolume implements ComicVolumeEntry {
  RemoteComicVolume({
    required this.archive,
    required this.title,
    this.edition = '',
  });

  RemoteArchiveComic archive;
  @override
  final String title;
  @override
  final String edition;

  @override
  String get id => archive.path;

  @override
  late final ComicVolumeName name = ComicVolumeName.parse(
    id,
    inferSerial: true,
  );

  Map<String, dynamic> toJson() => {
    'archive': archive.toJson(),
    'title': title,
    'edition': edition,
  };

  factory RemoteComicVolume.fromJson(Map<String, dynamic> json) =>
      RemoteComicVolume(
        archive: RemoteArchiveComic.fromJson(
          Map<String, dynamic>.from(json['archive'] as Map),
        ),
        title: json['title'] as String,
        edition: json['edition'] as String? ?? '',
      );
}

class RemoteComicWork {
  RemoteComicWork({
    required this.directory,
    required this.title,
    required this.volumes,
    this.family,
  });

  final String directory;
  final String title;

  /// Null for a work directory; a title for a family in a flat library folder.
  final String? family;
  final List<RemoteComicVolume> volumes;

  String get id =>
      '$remoteComicWorkPrefix${base64Url.encode(utf8.encode(jsonEncode([directory, family])))}';

  String get metadataFileName =>
      family == null ? 'metadata.json' : '$family.metadata.json';

  static ({String directory, String? family}) location(String id) {
    final values =
        jsonDecode(
              utf8.decode(
                base64Url.decode(id.substring(remoteComicWorkPrefix.length)),
              ),
            )
            as List;
    return (directory: values[0] as String, family: values[1] as String?);
  }

  RemoteComicVolume? volume(String id) {
    for (final volume in volumes) {
      if (volume.id == id) return volume;
    }
    return null;
  }

  Map<String, dynamic> get chapters => comicVolumeChapters(volumes);

  Map<String, int> get pageCounts => {
    for (final volume in volumes)
      if (volume.archive.pageCount case final int count) volume.id: count,
  };

  String imageKey(RemoteComicVolume volume, [String? entry]) =>
      '$remoteComicWorkImagePrefix${base64Url.encode(utf8.encode(jsonEncode([id, volume.id, volume.archive.readable ? volume.archive.imageKey(entry) : null])))}';

  static ({String work, String volume, String? image}) parseImageKey(
    String key,
  ) {
    final values =
        jsonDecode(
              utf8.decode(
                base64Url.decode(
                  key.substring(remoteComicWorkImagePrefix.length),
                ),
              ),
            )
            as List;
    return (
      work: values[0] as String,
      volume: values[1] as String,
      image: values[2] as String?,
    );
  }

  void retainIndexes(RemoteComicWork? previous) {
    if (previous == null) return;
    for (final volume in volumes) {
      final old = previous.volume(volume.id)?.archive;
      if (old != null &&
          old.matches(
            size: volume.archive.size,
            eTag: volume.archive.eTag,
            modifiedAt: volume.archive.modifiedAt,
          )) {
        volume.archive = old;
      }
    }
  }

  Map<String, dynamic> toJson() => {
    'directory': directory,
    'title': title,
    'family': family,
    'volumes': volumes.map((volume) => volume.toJson()).toList(),
  };

  factory RemoteComicWork.fromJson(Map<String, dynamic> json) =>
      RemoteComicWork(
        directory: json['directory'] as String,
        title: json['title'] as String,
        family: json['family'] as String?,
        volumes: [
          for (final volume in json['volumes'] as List)
            RemoteComicVolume.fromJson(
              Map<String, dynamic>.from(volume as Map),
            ),
        ],
      );
}

typedef RemoteComicVolumeName = ComicVolumeName;

final _remoteEdition = RegExp(
  r'^(?:单行本|單行本|官方同人|特别篇|特別篇|番外篇?|(?:AI\s*)?全彩版?)$',
  caseSensitive: false,
);
final _colorEdition = RegExp(
  r'^(.*?)[【\[(（]\s*(?:AI\s*)?全彩版?\s*[】\])）]$',
  caseSensitive: false,
);
final _titleQuotes = RegExp(r'''["'“”‘’]''');

bool isRemoteComicEditionDirectory(String name, {required String parent}) {
  if (isComicEditionDirectory(name) || _remoteEdition.hasMatch(name)) {
    return true;
  }
  final color = _colorEdition.firstMatch(name);
  if (color == null) return false;
  // 作者目录下可能并列存放多部全彩作品，带书名时要求与父目录一致。
  String key(String title) =>
      comicSeriesKey(title.replaceAll(_titleQuotes, ''));
  return color[1]!.isEmpty || key(color[1]!) == key(parent);
}

String remoteComicSeriesKey(String title) => comicSeriesKey(title);

void sortRemoteComicVolumes(List<RemoteComicVolume> volumes) =>
    sortComicVolumes(volumes);

List<RemoteComicVolume> separateRemoteComicEditions(
  List<RemoteComicVolume> volumes,
) => separateComicVolumeEditions(
  volumes,
  (volume, edition) => RemoteComicVolume(
    archive: volume.archive,
    title: volume.title,
    edition: edition,
  ),
);

bool isRemoteComicChapterName(String name) {
  final normalized = name.trim().toLowerCase();
  return RegExp(
    r'^(?:'
    r'\d+(?:[._-]\d+)?|'
    r'第?\s*(?:\d+|[零〇一二三四五六七八九十百两兩]+)\s*(?:话|話|章|卷|册|冊|回|集)(?:[\s._:—–~\[-].*)?|'
    r'\d+\s+第?\s*(?:\d+|[零〇一二三四五六七八九十百两兩]+)\s*(?:话|話|章|卷|册|冊|回|集)?(?:[\s._:—–~\[-].*)?|'
    r'卷\s*(?:\d+|[零〇一二三四五六七八九十百两兩]+)(?:[\s._:—–~\[-].*)?|'
    r'全\s*(?:\d+|[零〇一二三四五六七八九十百两兩]+)\s*(?:卷|册|冊|部|篇)(?:[\s._:—–~\[-].*)?|'
    r'(?:上|中|下|全)\s*(?:卷|册|冊|部|篇)(?:[\s._:—–~\[-].*)?|'
    r'(?:单行本|單行本)\s*\d+(?:[\s._:—–~\[-].*)?|'
    r'(?:ch(?:apter)?|ep(?:isode)?|vol(?:ume)?)\.?\s*\d+(?:[._-]\d+)?(?:[\s._:—–~\[-].*)?|'
    r'序章|终章|終章|番外(?:合集)?|外传|外傳|后日谈|後日談|后记|後記|短篇(?:集)?|特别篇(?:合集)?|附录|附錄|'
    r'prologue|epilogue|extra|extras|bonus|special|omake|side\s*story'
    r')$',
    caseSensitive: false,
  ).hasMatch(normalized);
}
