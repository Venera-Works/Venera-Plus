import 'package:enough_convert/enough_convert.dart' show GbkCodec;
import 'package:venera_plus/features/bangumi/bangumi_models.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart'
    show RemoteComicVolumeName;
import 'package:venera_plus/foundation/opencc.dart';

ComicMetaData comicMetadataFromBangumiSubject(BangumiSubject subject) =>
    ComicMetaData(
      title: subject.metadataTitle,
      author: subject.authors.join(', '),
      description: subject.summary,
      tags: subject.tags,
      bangumiSubjectId: subject.id,
    );

enum BangumiMetadataNameForm { full, bracketed, shortened }

class BangumiMetadataName {
  BangumiMetadataName(
    this.title, {
    this.authors = const [],
    this.needsCorroboration = false,
    this.requiresAuthor = false,
    this.form = BangumiMetadataNameForm.full,
    this.tagAuthors = const [],
    this.translatedTitle,
  }) : key = BangumiMetadataHints.normalize(title),
       chineseKey = BangumiMetadataHints.chineseKey(title),
       issue = BangumiMetadataHints.issueOf(title),
       translatedKey = translatedTitle == null
           ? null
           : BangumiMetadataHints.chineseKey(translatedTitle);

  final String title;
  final List<String> authors;
  final bool needsCorroboration;
  final bool requiresAuthor;
  final BangumiMetadataNameForm form;
  final List<String> tagAuthors;
  final String? translatedTitle;
  final String? translatedKey;
  final String key;
  final String chineseKey;
  final String? issue;
}

class BangumiMetadataHints {
  BangumiMetadataHints._({
    required this.names,
    required this.members,
    required this.authors,
    required this.keywords,
    required this.isMagazine,
  });

  final List<BangumiMetadataName> names;
  final List<List<BangumiMetadataName>> members;
  final List<String> authors;
  final List<String> keywords;
  final bool isMagazine;

  static final _labeledNoise = RegExp(
    r'\s*(?:语言|語言|language|版本|version|汉化者|漢化者|汉化组|漢化組)'
    r'\s*[:：]?\s*(?:\[([^\[\]]+)\]|【([^【】]+)】)\s*$',
    caseSensitive: false,
  );
  static final _labeledAuthor = RegExp(
    r'\s*(?:作者|著者|原作|作画|作畫|漫画|漫畫|脚本|剧本|劇本|繪者|绘者|author|writer|artist)'
    r'\s*(?:(?:[:：]\s*)?(?:\[([^\[\]]+)\]|【([^【】]+)】)|'
    r'[:：]\s*([^【】\[\]]+))\s*$',
    caseSensitive: false,
  );
  static final _leadingBracket = RegExp(
    r'^(?:\[([^\[\]]+)\]|【([^【】]+)】|\(([^()]+)\))\s*',
  );
  static final _trailingBracket = RegExp(
    r'\s*(?:\[([^\[\]]+)\]|【([^【】]+)】|\(([^()]+)\))\s*$',
  );
  static const _editionTag =
      r'(?:[無无]修正?|去[碼码]|步兵|[单單]行本|'
      r'(?:修正|完全|限定|特[装裝]|通常|[電电]子|[數数]位|デジタル|dl)版)';
  static final _knownTag = RegExp(
    '^(?:$_editionTag|'
    r'(?:[简簡繁][体體])?(?:[中日英][文語语]|[中英][国國][語语]|日本[語语]|chinese|japanese|english)'
    r'(?:[简簡繁][体體]|\([简簡繁][体體]\))?(?:版)?|[简簡繁][体體中](?:版)?|'
    r'中[国國]翻[訳譯译]|英[訳譯译]|[漢汉]化|翻[訳譯译]|'
    r'digital|完[结結]|已完[结結]|全\d+[卷巻册冊]|kindle(?:版)?|高清(?:版)?|'
    r'台版|臺版|台湾版|台灣版|典藏版|珍藏版|重制版|重製版|'
    r'(?:成年|一般)コミック|成人漫[画畫]|同人[誌志]|雑誌|雜誌|杂志|漫画|漫畫|'
    r'c\d{2,3}|comic1(?:[☆★]\d+)?|(?:comiket|コミックマーケット)\d+|'
    r'(?:19|20)\d{2}(?:年)?(?:重制|重製|重制版|重製版|新版|修订版|修訂版)?)$',
    caseSensitive: false,
  );
  static final _trailingReleaseTag = RegExp(
    r'(?:[漢汉]化[組组]?|翻[訳譯译]|通[譯译]|[中英][訳譯译]|'
    r'嵌字|[掃扫][圖图]|自炊|重嵌|'
    '$_editionTag)\$',
    caseSensitive: false,
  );
  static final _magazine = RegExp(r'雑誌|雜誌|杂志');
  static final _issue = RegExp(
    r'((?:19|20)\d{2})\s*年\s*(0?[1-9]|1[0-2])\s*月\s*[号號]',
  );
  static final _catalogPrefix = RegExp(
    r'^(?:[a-z]|\d+)[\s_-]+(.+)$',
    caseSensitive: false,
  );
  static final _creatorPrefix = RegExp(
    r'^(?:\[([^\[\]]+)\]|【([^【】]+)】)\s*(.+)$',
  );
  static final _circleAuthor = RegExp(r'^(.+?)\s*\(([^()]+)\)$');
  static final _authorListSeparator = RegExp(r'[,、;]');
  static final _coauthorSeparator = RegExp(r'[×/&・]');
  static final _squareTag = RegExp(r'\[([^\[\]]*)\]|【([^【】]*)】');
  static final _extraSeparator = RegExp(r'\s+\+\s+');
  static final _bonusTitle = RegExp(
    r'(?:特典|小[冊册]子|リーフレット|leaflet|bonus booklet)$',
    caseSensitive: false,
  );
  static const _kanaPattern = r'[\p{Script=Hiragana}\p{Script=Katakana}]';
  static const _originalTitle =
      r'^(.*?'
      '$_kanaPattern'
      r'.*?)';
  static const _translationCharacters = r'\p{Script=Latin}\p{Nd}\p{P}\p{S} ';
  static const _han = r'\p{Script=Han}';
  static const _translatedTitle =
      '([$_translationCharacters]*$_han[$_han$_translationCharacters]*)\$';
  static final _bilingualTitleWithSeparator = RegExp(
    _originalTitle + r'\s*[/|]\s*' + _translatedTitle,
    unicode: true,
  );
  static final _bilingualTitle = RegExp(
    _originalTitle + r'\s+' + _translatedTitle,
    unicode: true,
  );
  static final _pageSuffix = RegExp(
    r'(?:[_ -]+p(?:age)?\d+)?[_ -]+img\d+$|[_ -]+p(?:age)?\d+$',
    caseSensitive: false,
  );
  static final _generic = RegExp(
    r'^(?:(?:\d+[_ -]*)?(?:img|image|page|p|vol)[_. -]*\d*|\d+|'
    r'(?:全|第)?\d+[卷巻册冊话話章回]|images?|cover|'
    r'(?:【(?:漫画|漫畫)】)?(?:epub|pdf|cbz|zip)(?:格式|版)?|'
    r'(?:pixiv)?fanbox)$',
    caseSensitive: false,
  );
  static final _bareVolumeTag = RegExp(r'^\d+(?:\s*[-~–—]\s*\d+)?$');
  static final _kana = RegExp(_kanaPattern, unicode: true);
  static final _punctuation = RegExp(
    r'''[\s\u3000·・:：!！?？,，.。\-—_~～/／\\|｜「」『』【】\[\]()（）'"“”‘’]+''',
  );

  factory BangumiMetadataHints.parse(
    String title, {
    String? directoryTitle,
    Iterable<String> fileNames = const [],
    Iterable<String> authors = const [],
  }) {
    final names = <BangumiMetadataName>[];
    final members = <List<BangumiMetadataName>>[];
    final memberKeys = <String>{};
    final titleKeys = {
      normalize(title),
      if (directoryTitle != null) normalize(directoryTitle),
    };
    final explicitAuthors = <String>{
      for (final author in authors)
        if (author.trim().isNotEmpty) author.trim(),
    };
    final primary = _parseName(title, explicitAuthors: explicitAuthors);
    names.addAll(primary);
    if (directoryTitle != null && directoryTitle != title) {
      names.addAll(
        _parseName(
          directoryTitle,
          explicitAuthors: explicitAuthors,
          needsCorroboration: true,
        ),
      );
    }
    final abbreviations = _abbreviatedEditionFiles(title, fileNames);
    for (final fileName in fileNames) {
      if (isComicCoverFileName(fileName) || abbreviations.contains(fileName)) {
        continue;
      }
      final parsed = _parseName(fileName, isFile: true);
      if (parsed.isEmpty) continue;
      final key = parsed
          .map((name) => '${name.chineseKey}:${name.authors.join(',')}')
          .join('|');
      if (!memberKeys.add(key)) continue;
      final stem = comicFileStem(fileName.trim());
      final stemKey = normalize(
        stem.toLowerCase().endsWith('.kepub')
            ? stem.substring(0, stem.length - 6)
            : stem,
      );
      // 目录和同名压缩包来自同一个命名提示。
      if (!titleKeys.contains(stemKey) &&
          parsed.any(
            (name) =>
                name.form == BangumiMetadataNameForm.full &&
                !name.needsCorroboration,
          )) {
        members.add(parsed);
      }
      names.addAll(parsed);
    }
    final keywords = <String>[];
    final keywordKeys = <String>{};
    void addKeyword(String value) {
      if (keywords.length == 3) return;
      final key = value.toLowerCase().replaceAll(RegExp(r'\s+'), ' ').trim();
      if (key.isNotEmpty && keywordKeys.add(key)) keywords.add(value);
    }

    void addVariant(String value) {
      if (_kana.hasMatch(value)) return;
      final simplified = OpenCC.traditionalToSimplified(value);
      addKeyword(
        simplified == value
            ? OpenCC.simplifiedToTraditional(value)
            : simplified,
      );
    }

    void addTitleKeywords(BangumiMetadataName name) {
      addKeyword(name.title);
      if (name.translatedTitle case final translation?) {
        addKeyword(OpenCC.traditionalToSimplified(translation));
      }
    }

    final cleaned = primary
        .where((name) => name.form == BangumiMetadataNameForm.shortened)
        .firstOrNull;
    if (cleaned != null) addTitleKeywords(cleaned);
    final bracketed = primary
        .where((name) => name.form == BangumiMetadataNameForm.bracketed)
        .lastOrNull;
    if (bracketed != null) addKeyword(bracketed.title);
    if (primary.isNotEmpty) {
      addKeyword(primary.first.title);
    }
    final shortened =
        cleaned ??
        names
            .where((name) => name.form == BangumiMetadataNameForm.shortened)
            .firstOrNull;
    if (shortened != null) {
      addTitleKeywords(shortened);
      addVariant(shortened.title);
    }
    if (primary.isNotEmpty) addVariant(primary.first.title);
    for (final member in members) {
      addKeyword(member.first.title);
    }
    for (final name in names) {
      if (name.form == BangumiMetadataNameForm.shortened) continue;
      addKeyword(name.title);
      addVariant(name.title);
    }
    return BangumiMetadataHints._(
      names: names,
      members: members,
      authors: explicitAuthors.toList(growable: false),
      keywords: keywords,
      isMagazine:
          _magazine.hasMatch(title) || names.any((name) => name.issue != null),
    );
  }

  static final _hanTitle = RegExp(r'^[\u4e00-\u9fff]{3,}$');
  static final _abbreviatedVolume = RegExp(
    r'^[a-zA-Z]+[ _-]*第\d+(?:[-~～–—]\d+)?[卷巻册冊话話章回](?:\.kepub)?$',
  );

  // 只在另一种格式有同卷全名、且缩写逐字对应作品名时，排除该版本的缩写。
  // 缩写本身不用于认定书名，其他作品名、作者和标签仍需按原规则验证。
  static Set<String> _abbreviatedEditionFiles(
    String title,
    Iterable<String> fileNames,
  ) {
    final key = chineseKey(title);
    if (!_hanTitle.hasMatch(key)) return const {};
    final full = <String, Set<String>>{};
    final short = <String, List<({String file, String number})>>{};
    late final initials = pinyinInitials(key);
    for (final file in fileNames) {
      if (!isComicVolumeFileName(file)) continue;
      final volume = ComicVolumeName.parse(file);
      if (!volume.numbered || volume.unit.isEmpty) continue;
      final format = comicFileExtension(file);
      if (chineseKey(volume.series) == key) {
        (full[volume.identity] ??= {}).add(format);
      } else if (volume.series.length == key.length &&
          _abbreviatedVolume.hasMatch(comicFileStem(file)) &&
          volume.series.toLowerCase() == initials) {
        (short[format] ??= []).add((file: file, number: volume.identity));
      }
    }
    return {
      for (final entry in short.entries)
        if (entry.value.any(
          (item) =>
              full[item.number]?.any((format) => format != entry.key) == true,
        ))
          for (final item in entry.value) item.file,
    };
  }

  static String? pinyinInitials(String title) {
    if (!_hanTitle.hasMatch(title)) return null;
    // GB 2312 一级汉字按拼音排列。只认该区的首字母分界，扩展字不猜读音。
    const initials = 'abcdefghjklmnopqrstwxyz';
    const starts = [
      1601,
      1637,
      1833,
      2078,
      2274,
      2302,
      2433,
      2594,
      2787,
      3106,
      3212,
      3472,
      3635,
      3722,
      3730,
      3858,
      4027,
      4086,
      4390,
      4558,
      4684,
      4925,
      5249,
    ];
    final bytes = const GbkCodec().encode(title);
    if (bytes.length != title.length * 2) return null;
    final result = StringBuffer();
    for (var i = 0; i < bytes.length; i += 2) {
      final row = bytes[i] - 160;
      final column = bytes[i + 1] - 160;
      final code = row * 100 + column;
      if (column < 1 || column > 94 || code < 1601 || code > 5589) return null;
      result.write(initials[starts.lastIndexWhere((start) => start <= code)]);
    }
    return result.toString();
  }

  bool matches(BangumiMetadataName name, BangumiSubject subject) {
    if (subject.platform != null &&
        subject.platform != '漫画' &&
        !(isMagazine && const {'杂志', '雜誌', '雑誌'}.contains(subject.platform))) {
      return false;
    }
    if (isMagazine && name.issue == null) return false;
    bool equal(String value, {bool chinese = false}) {
      if (value.isEmpty) return false;
      if (name.issue != null && issueOf(value) != name.issue) return false;
      return normalize(value) == name.key ||
          (chinese &&
              !_kana.hasMatch(value) &&
              chineseKey(value) == name.chineseKey);
    }

    if (name.translatedKey case final translatedKey?) {
      if (chineseKey(subject.nameCn) != translatedKey &&
          !subject.aliases.any((alias) => chineseKey(alias) == translatedKey)) {
        return false;
      }
    }
    return equal(subject.title, chinese: subject.nameCn.isNotEmpty) ||
        equal(subject.originalTitle) ||
        equal(subject.nameCn, chinese: true) ||
        subject.aliases.any((alias) => equal(alias, chinese: true));
  }

  static List<BangumiMetadataName> _parseName(
    String value, {
    bool isFile = false,
    bool needsCorroboration = false,
    Set<String>? explicitAuthors,
  }) {
    // 文件名里的全角斜杠可以分隔作者，先保留它以免被误认成路径分隔符。
    var remaining = width(value, preserveFileSeparators: isFile).trim();
    if (isFile) {
      final image = isComicImageFileName(remaining);
      if (!image &&
          !const {
            'zip',
            'cbz',
            'epub',
            'pdf',
          }.contains(comicFileExtension(remaining))) {
        return const [];
      }
      remaining = comicFileStem(remaining);
      if (remaining.toLowerCase().endsWith('.kepub')) {
        remaining = remaining.substring(0, remaining.length - 6);
      }
      final withoutPage = remaining.replaceFirst(_pageSuffix, '');
      final hasPageSuffix = withoutPage != remaining;
      remaining = withoutPage;
      final volume = RemoteComicVolumeName.parse('$remaining.cbz');
      if (image &&
          !(hasPageSuffix && volume.numbered && volume.unit.isNotEmpty)) {
        return const [];
      }
      if (volume.numbered &&
          volume.unit.isEmpty &&
          !_leadingBracket.hasMatch(remaining)) {
        needsCorroboration = true;
      }
      remaining = width(volume.series.isNotEmpty ? volume.series : remaining);
    }
    final labeledAuthors = <String>{};
    while (true) {
      final before = remaining;
      final noise = _labeledNoise.firstMatch(remaining);
      if (noise != null) {
        remaining = remaining.substring(0, noise.start).trimRight();
      }
      final author = _labeledAuthor.firstMatch(remaining);
      if (author != null) {
        final name = (author[1] ?? author[2] ?? author[3]!).trim();
        if (name.isNotEmpty) labeledAuthors.add(name);
        remaining = remaining.substring(0, author.start).trimRight();
      }
      for (final pattern in [_leadingBracket, _trailingBracket]) {
        final bracket = pattern.firstMatch(remaining);
        if (bracket == null) continue;
        final marker = (bracket[1] ?? bracket[2] ?? bracket[3]!).replaceAll(
          RegExp(r'\s+'),
          '',
        );
        if (!_knownTag.hasMatch(marker) &&
            !(pattern == _trailingBracket &&
                bracket.start > 0 &&
                _trailingReleaseTag.hasMatch(marker))) {
          continue;
        }
        remaining = remaining
            .replaceRange(bracket.start, bracket.end, '')
            .trim();
      }
      if (before == remaining) break;
    }
    remaining = remaining
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceFirst(RegExp(r'[\s\-—_·|｜,，;；]+$'), '')
        .trim();
    if (remaining.isEmpty || _generic.hasMatch(remaining)) return const [];
    explicitAuthors?.addAll(labeledAuthors);
    final result = <BangumiMetadataName>[];
    void add(
      String title, {
      List<String> creator = const [],
      bool corroboration = false,
    }) {
      title = title.trim();
      final bracket = _leadingBracket.firstMatch(title);
      if (bracket != null && bracket.end == title.length) {
        title = bracket[1] ?? bracket[2] ?? bracket[3]!;
      }
      if (title.isEmpty || _generic.hasMatch(title)) return;
      result.add(
        BangumiMetadataName(
          title,
          authors: [...labeledAuthors, ...creator],
          needsCorroboration: corroboration || needsCorroboration,
        ),
      );
    }

    var candidate = remaining;
    final catalog = _catalogPrefix.firstMatch(candidate);
    if (catalog != null) candidate = catalog[1]!;
    final creator = _creatorPrefix.firstMatch(candidate);
    if (creator != null) {
      final credit = (creator[1] ?? creator[2]!).trim();
      add(creator[3]!, creator: [credit]);
      if (_generic.hasMatch(creator[3]!.trim())) return const [];
    }
    if (catalog != null) add(candidate, corroboration: true);
    add(remaining);
    result.addAll(
      _namesFromTags(
        candidate,
        labeledAuthors.toList(),
        needsCorroboration: needsCorroboration || catalog != null,
      ),
    );
    return result;
  }

  static List<BangumiMetadataName> _namesFromTags(
    String title,
    List<String> authors, {
    required bool needsCorroboration,
  }) {
    final result = <BangumiMetadataName>[];
    final issue = issueOf(title);
    void add(
      String value,
      List<String> tags, {
      BangumiMetadataNameForm form = BangumiMetadataNameForm.shortened,
      String? translation,
      bool requiresAuthor = false,
    }) {
      value = value.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (value.isEmpty ||
          _generic.hasMatch(value) ||
          issueOf(value) != issue) {
        return;
      }
      result.add(
        BangumiMetadataName(
          value,
          authors: authors,
          needsCorroboration: needsCorroboration,
          requiresAuthor: requiresAuthor,
          form: form,
          tagAuthors: tags.expand(_authorNames).toSet().toList(growable: false),
          translatedTitle: translation,
        ),
      );
    }

    String stripOutside(String value, RegExp pattern, List<String> tags) {
      while (true) {
        final bracket = pattern.firstMatch(value);
        if (bracket == null || bracket[0] == value) break;
        final tag = bracket[1] ?? bracket[2] ?? bracket[3]!;
        if (_isVolumeTag(tag)) break;
        tags.add(tag);
        value = value.replaceRange(bracket.start, bracket.end, '').trim();
        // 保留可能属于正式书名的括号，供匹配时优先核对。
        if (_squareTag.hasMatch(value) ||
            _leadingBracket.hasMatch(value) ||
            _trailingBracket.hasMatch(value)) {
          add(value, tags, form: BangumiMetadataNameForm.bracketed);
        }
      }
      return value;
    }

    final tags = <String>[];
    final withoutLeading = stripOutside(title, _leadingBracket, tags);
    if (withoutLeading != title) {
      stripOutside(title, _trailingBracket, []);
    }
    final bracketed = stripOutside(withoutLeading, _trailingBracket, tags);
    final cleaned = bracketed.replaceAllMapped(_squareTag, (match) {
      final tag = match[1] ?? match[2]!;
      if (_isVolumeTag(tag)) return match[0]!;
      tags.add(tag);
      return ' ';
    }).trim();
    final parts = cleaned.split(_extraSeparator);
    final mainTitle = parts.first;
    final bilingual =
        _bilingualTitleWithSeparator.firstMatch(mainTitle) ??
        _bilingualTitle.firstMatch(mainTitle);
    if (bilingual != null) {
      add(bilingual[1]!, tags, translation: bilingual[2]!);
    }
    if (mainTitle != title) {
      add(
        mainTitle,
        tags,
        requiresAuthor: !parts.skip(1).every((part) {
          return _bonusTitle.hasMatch(part.trim());
        }),
      );
    }
    if (cleaned != mainTitle && cleaned != title) add(cleaned, tags);
    return result;
  }

  static bool _isVolumeTag(String tag) {
    tag = tag.trim();
    if (_bareVolumeTag.hasMatch(tag)) return true;
    final volume = RemoteComicVolumeName.parse('$tag.cbz');
    return volume.numbered && volume.unit.isNotEmpty;
  }

  static Iterable<String> _splitAuthors(String value, RegExp separator) => value
      .split(separator)
      .map((name) => name.trim())
      .where((name) => name.isNotEmpty);

  static Iterable<String> _authorNames(String tag) sync* {
    tag = tag.trim();
    if (tag.isEmpty) return;
    yield tag;
    final circle = _circleAuthor.firstMatch(tag);
    if (circle != null) {
      yield circle[1]!.trim();
      tag = circle[2]!.trim();
      yield tag;
    }
    for (final name in _splitAuthors(tag, _authorListSeparator)) {
      yield name;
      yield* _splitAuthors(name, _coauthorSeparator);
    }
  }

  static bool matchesAuthor(String value, Set<String> authorKeys) {
    bool credited(String name) => authorKeys.contains(chineseKey(name));

    if (credited(value)) return true;
    final credit = width(value).trim();
    final circle = _circleAuthor.firstMatch(credit);
    if (circle != null && credited(circle[1]!)) return true;
    final names = circle?[2] ?? credit;
    final authors = _splitAuthors(names, _authorListSeparator);
    return authors.isNotEmpty &&
        authors.every((author) {
          if (credited(author)) return true;
          final coauthors = _splitAuthors(author, _coauthorSeparator);
          return coauthors.isNotEmpty && coauthors.every(credited);
        });
  }

  static String width(String value, {bool preserveFileSeparators = false}) =>
      String.fromCharCodes(
        value.runes.map((rune) {
          if (rune == 0x3000) return 0x20;
          if (preserveFileSeparators && (rune == 0xff0f || rune == 0xff3c)) {
            return rune;
          }
          return rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune;
        }),
      );

  static String? issueOf(String value) {
    final issue = _issue.firstMatch(width(value));
    return issue == null ? null : '${issue[1]}:${int.parse(issue[2]!)}';
  }

  static String normalize(String value) => width(value)
      .replaceAllMapped(
        _issue,
        (match) => '${match[1]}年${int.parse(match[2]!)}月号',
      )
      .toLowerCase()
      .replaceAll(_punctuation, '');

  static String chineseKey(String value) => normalize(
    _kana.hasMatch(value) ? value : OpenCC.traditionalToSimplified(value),
  );
}
