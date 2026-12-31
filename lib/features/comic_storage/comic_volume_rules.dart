import 'comic_file_rules.dart';

bool isComicVolumeFileName(String name) =>
    const {'zip', 'cbz', 'epub', 'pdf'}.contains(comicFileExtension(name));

/// 仅按文件名识别卷号、系列和显示标题。
class ComicVolumeName {
  const ComicVolumeName({
    required this.series,
    required this.title,
    required this.unit,
    required this.first,
    required this.last,
    this.fraction = '',
    this.special = false,
  });

  final String series;
  final String title;
  final String unit;
  final int? first;
  final int? last;
  final String fraction;
  final bool special;

  bool get numbered => first != null;
  String get identity => first == null ? title : '$unit:$first:$fraction:$last';

  static const _number = r'(?:\d+|[零〇一二三四五六七八九十百千两兩]+)';
  static final _unitNumber = RegExp(
    '(?:第\\s*)?($_number)\\s*(?:[-~～–—]\\s*($_number)\\s*)?([卷巻册冊话話章回])|'
    '([卷巻册冊话話章回]|vol(?:ume)?|ch(?:apter)?)\\.?\\s*($_number)(?:\\s*[-~～–—]\\s*($_number))?',
    caseSensitive: false,
  );
  static final _serial = RegExp(r'^(.*?)[\s_.-]+(\d+)(?:\s*[-~～–—]\s*(\d+))?$');
  static final _bareSerial = RegExp(r'^(\d+)(?:\s*[-~～–—]\s*(\d+))?$');
  static final _decimal = RegExp(r'^(?:(.+?)[\s_.-]+)?(\d+)\.(\d+)$');
  static final _attached = RegExp(
    r'^(.*[^\d\s_.-])(\d{1,3})(?:\s*[-~～–—]\s*(\d+))?$',
  );
  static final _trailingZeros = RegExp(r'0+$');
  static final _special = RegExp(r'^(.*?)(?:特别篇|特別篇|番外)');
  static final _fullWidthDigits = RegExp(r'[０-９]');
  static final _seriesSuffix = RegExp(r'[\s_—–-]+$');
  static final _singleBracket = RegExp(r'^\[([^\[\]]+)\]$|^【([^【】]+)】$');

  static ComicVolumeName parse(String fileName, {bool inferSerial = false}) {
    var stem = comicFileStem(fileName);
    if (comicFileExtension(fileName) == 'epub' &&
        stem.toLowerCase().endsWith('.kepub')) {
      stem = stem.substring(0, stem.length - 6);
    }
    stem = stem.replaceAllMapped(
      _fullWidthDigits,
      (match) => String.fromCharCode(match[0]!.codeUnitAt(0) - 0xfee0),
    );
    final match = _unitNumber.firstMatch(stem);
    if (match != null) {
      final rawUnit = (match[3] ?? match[4]!).toLowerCase();
      final unit =
          const {'卷', '巻', '册', '冊'}.contains(rawUnit) ||
              rawUnit.startsWith('vol')
          ? '卷'
          : const {'话', '話', '回'}.contains(rawUnit)
          ? '话'
          : '章';
      final first = _integer(match[1] ?? match[5]!);
      final last = _integer(match[2] ?? match[6] ?? match[1] ?? match[5]!);
      if (first != null && last != null && first <= last) {
        final number = first.toString().padLeft(2, '0');
        return ComicVolumeName(
          series: _series(stem.substring(0, match.start)),
          title: first == last
              ? '第$number$unit'
              : '第$number–${last.toString().padLeft(2, '0')}$unit',
          unit: unit,
          first: first,
          last: last,
        );
      }
    }
    // 云端扫描还会结合目录及同级文件确认归属，单独的刮削关键词不做这种推断。
    if (inferSerial) {
      final special = _special.firstMatch(stem);
      if (special != null) {
        return ComicVolumeName(
          series: _series(special[1]!),
          title: stem,
          unit: '',
          first: null,
          last: null,
          special: true,
        );
      }
      final bare = _bareSerial.firstMatch(stem);
      if (bare != null) {
        return ComicVolumeName(
          series: '',
          title: stem,
          unit: '',
          first: int.tryParse(bare[1]!),
          last: int.tryParse(bare[2] ?? bare[1]!),
        );
      }
      final decimal = _decimal.firstMatch(stem);
      if (decimal != null) {
        final first = int.tryParse(decimal[2]!);
        return ComicVolumeName(
          series: _series(decimal[1] ?? ''),
          title: stem,
          unit: '',
          first: first,
          last: first,
          fraction: decimal[3]!.replaceFirst(_trailingZeros, ''),
        );
      }
    }
    final serial =
        _serial.firstMatch(stem) ??
        (inferSerial ? _attached.firstMatch(stem) : null);
    return ComicVolumeName(
      series: serial == null ? '' : _series(serial[1]!),
      title: stem,
      unit: '',
      first: serial == null ? null : int.tryParse(serial[2]!),
      last: serial == null ? null : int.tryParse(serial[3] ?? serial[2]!),
    );
  }

  static String _series(String value) {
    var result = value.trim().replaceFirst(_seriesSuffix, '');
    final bracket = _singleBracket.firstMatch(result);
    if (bracket != null) {
      result = (bracket[1] ?? bracket[2]!).trim();
    }
    return result;
  }

  static int? _integer(String value) {
    final number = int.tryParse(value);
    if (number != null) return number;
    const digits = {
      '零': 0,
      '〇': 0,
      '一': 1,
      '二': 2,
      '两': 2,
      '兩': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '七': 7,
      '八': 8,
      '九': 9,
    };
    const units = {'十': 10, '百': 100, '千': 1000};
    if (!value.runes.any(
      (rune) => units.containsKey(String.fromCharCode(rune)),
    )) {
      return int.tryParse(
        [
          for (final rune in value.runes) digits[String.fromCharCode(rune)],
        ].join(),
      );
    }
    var total = 0;
    var digit = 0;
    for (final rune in value.runes) {
      final char = String.fromCharCode(rune);
      if (digits.containsKey(char)) {
        digit = digits[char]!;
      } else if (units.containsKey(char)) {
        total += (digit == 0 ? 1 : digit) * units[char]!;
        digit = 0;
      } else {
        return null;
      }
    }
    return total + digit;
  }
}

final _editionDirectoryPattern = RegExp(
  r'(?:^|[^a-z])(?:epub|pdf|cbz|zip)(?:[^a-z]|$)|(?:台|臺|日|港|汉化|漢化|扫描|掃描|电子|電子|彩色|黑白|重制|重製|典藏|珍藏)版',
  caseSensitive: false,
);

bool isComicEditionDirectory(String name) =>
    _editionDirectoryPattern.hasMatch(name);

final _seriesKeyPattern = RegExp(r'[\s\[\]【】_—–-]+');

String comicSeriesKey(String title) =>
    title.toLowerCase().replaceAll(_seriesKeyPattern, '');

abstract interface class ComicVolumeEntry {
  ComicVolumeName get name;
  String get id;
  String get title;
  String get edition;
}

void sortComicVolumes<T extends ComicVolumeEntry>(List<T> volumes) {
  volumes.sort((a, b) {
    final edition = compareComicFileNames(a.edition, b.edition);
    if (edition != 0) return edition;
    final left = a.name;
    final right = b.name;
    if (left.special != right.special) return left.special ? 1 : -1;
    const units = {'卷': 0, '': 0, '话': 1, '章': 2};
    if (left.numbered && right.numbered) {
      final unit = units[left.unit]!.compareTo(units[right.unit]!);
      if (unit != 0) return unit;
      final number = left.first!.compareTo(right.first!);
      if (number != 0) return number;
      final fraction = left.fraction.compareTo(right.fraction);
      if (fraction != 0) return fraction;
    }
    return compareComicFileNames(a.id, b.id);
  });
}

/// 同一卷的多份文件分入各自的版本，保留每份原件及其标识。
List<T> separateComicVolumeEditions<T extends ComicVolumeEntry>(
  List<T> volumes,
  T Function(T volume, String edition) withEdition,
) {
  final identities = <String>{};
  final hasDuplicates = volumes.any(
    (volume) => !identities.add('${volume.edition}:${volume.name.identity}'),
  );
  if (!hasDuplicates) {
    sortComicVolumes(volumes);
    return volumes;
  }

  final groups = <String, List<Set<String>>>{};
  final result = <T>[];
  for (final volume in volumes) {
    final base = volume.edition.isEmpty
        ? comicFileExtension(volume.id).toUpperCase()
        : volume.edition;
    final bins = groups.putIfAbsent(base, () => []);
    final identity = volume.name.identity;
    var bin = bins.indexWhere((identities) => !identities.contains(identity));
    if (bin < 0) {
      bin = bins.length;
      bins.add({});
    }
    bins[bin].add(identity);
    result.add(withEdition(volume, bin == 0 ? base : '$base (${bin + 1})'));
  }
  sortComicVolumes(result);
  return result;
}

Map<String, dynamic> comicVolumeChapters(Iterable<ComicVolumeEntry> volumes) {
  if (volumes.every((volume) => volume.edition.isEmpty)) {
    return {for (final volume in volumes) volume.id: volume.title};
  }
  final groups = <String, Map<String, String>>{};
  for (final volume in volumes) {
    (groups[volume.edition] ??= {})[volume.id] = volume.title;
  }
  return groups;
}
