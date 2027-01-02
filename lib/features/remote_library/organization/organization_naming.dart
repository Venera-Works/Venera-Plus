part of 'organization_analyzer.dart';

// 分卷仍以书库解析器为准。仅在普通解析不出卷号时识别末尾的括号编号和版本标记。
final _special = RegExp(r'番外|特[别別]篇');
final _edition = RegExp(
  r'(?:AI\s*)?全彩版?|(?:台|臺|日|港|美|国|國|简体|簡體|繁体|繁體|汉化|漢化|扫描|掃描|电子|電子|彩色|黑白|重制|重製|典藏|珍藏|完全|新装|新裝|限定|原|修订|修訂)版|单行本|單行本',
  caseSensitive: false,
);
final _editionSuffix = RegExp(r'[\[【(（]([^\]】)）]+)[\]】)）]$');
final _bracketSerial = RegExp(r'^(.+?)[\s_.-]*[\[【(（](\d{1,5})[\]】)）]$');
final _unitLabel = RegExp(
  r'(?:第\s*)?[0-9０-９零〇一二三四五六七八九十百千两兩]+(?:\s*[-~～–—]\s*[0-9０-９零〇一二三四五六七八九十百千两兩]+)?\s*[卷巻册冊话話章回]|'
  r'(?:[卷巻册冊话話章回]|vol(?:ume)?|ch(?:apter)?)\.?\s*[0-9０-９零〇一二三四五六七八九十百千两兩]+(?:\s*[-~～–—]\s*[0-9０-９零〇一二三四五六七八九十百千两兩]+)?',
  caseSensitive: false,
);
final _bareLabel = RegExp(r'[0-9０-９]+(?:\.[0-9０-９]+|\s*[-~～–—]\s*[0-9０-９]+)?$');

String _stem(String file) {
  final stem = comicFileStem(file);
  return file.toLowerCase().endsWith('.kepub.epub')
      ? stem.substring(0, stem.length - 6)
      : stem;
}

String _withoutEditionSuffix(String stem) {
  final match = _editionSuffix.firstMatch(stem);
  if (match == null || !_edition.hasMatch(match[1]!)) return stem;
  return stem.substring(0, match.start).trimRight();
}

ComicVolumeName _parseVolume(String file) {
  final number = ComicVolumeName.parse(file, inferSerial: true);
  if (number.numbered || number.special) return number;
  final stem = _stem(file);
  var normalized = _withoutEditionSuffix(stem);
  final bracket = _bracketSerial.firstMatch(normalized);
  if (bracket != null && !_isYear(int.parse(bracket[2]!))) {
    normalized = '${bracket[1]} ${bracket[2]}';
  }
  if (normalized == stem) return number;
  final parsed = ComicVolumeName.parse('$normalized.cbz', inferSerial: true);
  return parsed.numbered && parsed.series.isNotEmpty ? parsed : number;
}

String _withEdition(String title, String stem) {
  for (final match in _edition.allMatches(stem)) {
    final tag = match[0]!;
    if (!title.toLowerCase().contains(tag.toLowerCase())) {
      title = '$title [$tag]';
    }
  }
  return title;
}

String _retainEdition(OrganizationWork work, String title) {
  if (work.directoryWork) {
    return _withEdition(title, _folderName(work.directory));
  }
  return _withEdition(title, work.title);
}

bool _isYear(int value) => value >= 1900 && value <= 2099;

bool _unclearName(OrganizationVolume volume) {
  final stem = _stem(volume.file.name);
  final number = volume.number;
  return _special.hasMatch(stem) ||
      number.unit.isEmpty && number.numbered && _isYear(number.first!) ||
      _edition.hasMatch(stem) ||
      RegExp(r'[\[【(（]|[_]{2,}|[-_]\d+[-_]').hasMatch(stem) ||
      !validOrganizationTitle(stem) ||
      !number.numbered && RegExp(r'^\d+$').hasMatch(stem);
}

String _volumeLabel(OrganizationVolume volume, OrganizationNaming naming) {
  final number = volume.number;
  final stem = _withoutEditionSuffix(_stem(volume.file.name));
  if (naming == OrganizationNaming.original && volume.correctedSerial == null) {
    if (number.unit.isNotEmpty) {
      return _unitLabel.firstMatch(stem)?[0] ?? number.title;
    }
    final bracket = _bracketSerial.firstMatch(stem);
    if (bracket != null) return bracket[2]!;
    return _bareLabel.firstMatch(stem)?[0] ?? number.title;
  }
  final serial = naming == OrganizationNaming.original
      ? volume.correctedSerial!
      : number.first.toString().padLeft(2, '0');
  final label =
      '$serial'
      '${number.fraction.isEmpty ? '' : '.${number.fraction}'}'
      '${number.last == number.first ? '' : '-${number.last.toString().padLeft(2, '0')}'}';
  if (number.unit == '话' || number.unit == '章') {
    return '第$label${number.unit}';
  }
  if (number.fraction.isNotEmpty) return label;
  return naming == OrganizationNaming.volume ||
          naming == OrganizationNaming.original && number.unit.isNotEmpty
      ? '第$label卷'
      : label;
}

// 版本归档只认完整、独立且能被书库识别的版本标签。
final _editionTag = RegExp(r'\[[^\[\]]+\]|【[^【】]+】|\([^()]+\)|（[^（）]+）');
final _tagDelimiter = RegExp(r'[\[\]【】()（）]');

// 不把同一版别的繁简写法或空格差异当作两个版本。
String _editionKey(String label) => label
    .toLowerCase()
    .replaceAll(RegExp(r'\s+'), '')
    .replaceAll('臺版', '台版')
    .replaceAll('漢化版', '汉化版')
    .replaceAll('掃描版', '扫描版')
    .replaceAll('電子版', '电子版')
    .replaceAll('重製版', '重制版')
    .replaceAll('單行本', '单行本')
    .replaceAll('全彩版', '全彩');

({String title, String edition})? _editionEvidence(OrganizationVolume volume) {
  final number = volume.number;
  if (!number.numbered ||
      number.first != number.last ||
      number.fraction.isNotEmpty ||
      number.unit.isNotEmpty && number.unit != '卷' ||
      number.unit.isEmpty && _isYear(number.first!)) {
    return null;
  }
  var stem = _stem(volume.file.name);
  if (_special.hasMatch(stem)) return null;
  final tag = _editionTag.firstMatch(stem);
  var edition = '';
  if (tag != null) {
    edition = stem.substring(tag.start + 1, tag.end - 1).trim();
    if (_edition.matchAsPrefix(edition)?.end != edition.length ||
        !validOrganizationTitle(edition)) {
      return null;
    }
    stem = stem.replaceRange(tag.start, tag.end, ' ').trim();
  }
  if (_tagDelimiter.hasMatch(stem) || _edition.hasMatch(stem)) return null;

  // 用去除版本标签后的文件名重新解析，不能单靠模型建议合并。
  final parsed = ComicVolumeName.parse('$stem.cbz', inferSerial: true);
  final title = parsed.series;
  if (parsed.first != number.first ||
      parsed.last != number.last ||
      parsed.unit != number.unit ||
      parsed.fraction.isNotEmpty ||
      !validOrganizationTitle(title) ||
      parsed.unit.isNotEmpty &&
          _unitLabel.firstMatch(stem)?.end != stem.length ||
      edition.isNotEmpty &&
          !isRemoteComicEditionDirectory(edition, parent: title)) {
    return null;
  }
  return (title: title, edition: edition);
}

String _layoutStem(OrganizationWork work, OrganizationVolume volume) {
  if (!volume.number.numbered) return work.title;
  final label = _volumeLabel(volume, OrganizationNaming.volume);
  // 单文件按文件名独立收录，多卷归档按上级作品目录命名。
  return work.volumes.length == 1 ? '${work.title} $label' : label;
}

String _targetStem(
  OrganizationWork work,
  OrganizationVolume volume,
  OrganizationNaming naming,
) {
  final stem = _stem(volume.file.name);
  final number = volume.number;
  var title = work.title;
  if (!work.directoryWork && volume.edition.isNotEmpty) {
    // 新归档的卷由子目录标识版别，避免文件名再次附加原版标。
    return '$title ${_volumeLabel(volume, naming)}';
  }
  final single = work.volumes.length == 1;
  if (work.directoryWork &&
      number.series.isNotEmpty &&
      comicSeriesKey(number.series) !=
          comicSeriesKey(_folderName(work.directory))) {
    // 已有目录元数据可能把多部作品标为一本，不能用目录名覆盖原书名。
    title = number.series;
  }
  if (_special.hasMatch(stem)) {
    // 保留“第01卷 番外”等完整后缀，不能只截取“番外”之后的内容。
    if (title == stem) return stem;
    final suffix = number.series.isNotEmpty && stem.startsWith(number.series)
        ? stem.substring(number.series.length).trim()
        : stem;
    return title.endsWith(suffix) ? title : '$title $suffix';
  }
  if (!number.numbered) {
    if (single) {
      // 模型仅给出书名时，不删掉仍无法确认用途的序号。
      if (work.suggested &&
          RegExp(r'[0-9０-９]').hasMatch(stem.replaceFirst(title, ''))) {
        return stem;
      }
      return title;
    }
    final suffix = stem.startsWith(title)
        ? stem.substring(title.length).trim()
        : stem;
    return suffix.isEmpty ? title : '$title $suffix';
  }
  if (single && title == stem) {
    if (naming == OrganizationNaming.original &&
        volume.correctedSerial == null) {
      return stem;
    }
    title = number.series;
  }
  final unit = number.unit.isEmpty ? null : _unitLabel.firstMatch(stem);
  final suffix = unit == null ? '' : stem.substring(unit.end).trim();
  // 版标后的副标题也属于原文件名，不可仅提取“台版”等几个字后丢弃其余内容。
  title = _withEdition(
    title,
    unit == null ? stem : stem.substring(0, unit.start),
  );
  // 裸数字必须位于文件名末尾才能被书库识别。含副标题的多卷保留显式单位，
  // 以免将同一系列拆成独立文件，导致共享资料失去归属。
  final keepUnit =
      !single &&
      suffix.isNotEmpty &&
      number.unit == '卷' &&
      naming == OrganizationNaming.number;
  final label = _volumeLabel(
    volume,
    keepUnit ? OrganizationNaming.volume : naming,
  );
  final result = title.isEmpty ? label : '$title $label';
  if (suffix.isEmpty || _edition.hasMatch(suffix) && title.endsWith(suffix)) {
    return result;
  }
  if (single && naming == OrganizationNaming.number && number.unit == '卷') {
    return '$title $suffix $label'.trim();
  }
  return '$result $suffix';
}

/// 分版本、分单位检查区间，按范围显示缺号，避免对很大的卷号逐一枚举。
({List<String> missing, List<String> duplicates}) _numberIssues(
  OrganizationWork work,
) {
  if (work.volumes.length < 2) {
    return (missing: const [], duplicates: const []);
  }
  final missing = <String>[];
  final duplicates = <String>[];
  final ranges = <(String, String), List<ComicVolumeName>>{};
  final fractions = <(String, String, int, String)>{};
  for (final volume in work.volumes) {
    final number = volume.number;
    if (!number.numbered || _special.hasMatch(volume.file.name)) continue;
    final unit = number.unit.isEmpty ? '卷' : number.unit;
    final edition = work.smartLayout
        ? volume.edition
        : _withEdition(volume.edition, _stem(volume.file.name)).trim();
    if (number.fraction.isNotEmpty) {
      if (!fractions.add((edition, unit, number.first!, number.fraction))) {
        duplicates.add(
          '$edition ${number.first}.${number.fraction}$unit'.trim(),
        );
      }
      continue;
    }
    if (number.last == null || number.first! > number.last!) continue;
    (ranges[(edition, unit)] ??= []).add(number);
  }
  for (final entry in ranges.entries) {
    final (edition, unit) = entry.key;
    String label(int start, int end) {
      final value = start == end ? '$start' : '$start–$end';
      return '$edition $value$unit'.trim();
    }

    entry.value.sort((a, b) => a.first!.compareTo(b.first!));
    int? end;
    for (final number in entry.value) {
      final first = number.first!;
      final last = number.last!;
      if (end != null) {
        if (first <= end) {
          duplicates.add(label(first, last < end ? last : end));
        } else if (first - end > 1) {
          missing.add(label(end + 1, first - 1));
        }
      }
      if (end == null || last > end) end = last;
    }
  }
  return (missing: missing, duplicates: duplicates);
}
