import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/foundation/history_contract.dart';

class Comment {
  final String userName;
  final String? userId;
  final String? avatar;
  final String content;
  final String? time;
  final int? replyCount;
  final String? id;
  final String? replyToId;
  final String? replyToUserName;
  int? score;
  final bool? isLiked;
  int? voteStatus; // 1: upvote, -1: downvote, 0: none
  static String? parseTime(dynamic value) {
    if (value == null) return null;
    if (value is int) {
      if (value < 10000000000) {
        return DateTime.fromMillisecondsSinceEpoch(
          value * 1000,
        ).toString().substring(0, 19);
      } else {
        return DateTime.fromMillisecondsSinceEpoch(
          value,
        ).toString().substring(0, 19);
      }
    }
    return value.toString();
  }

  Comment.fromJson(Map<String, dynamic> json)
    : userName = json["userName"],
      userId = json["userId"]?.toString(),
      avatar = json["avatar"],
      content = json["content"],
      time = parseTime(json["time"]),
      replyCount = json["replyCount"],
      id = json["id"]?.toString(),
      replyToId = json["replyToId"]?.toString(),
      replyToUserName = json["replyToUserName"]?.toString(),
      score = json["score"],
      isLiked = json["isLiked"],
      voteStatus = json["voteStatus"];
}

class Comic {
  final String title;

  final String cover;

  final String id;

  final String? subtitle;

  final List<String>? tags;

  final String description;

  final String sourceKey;

  final int? maxPage;

  final String? language;

  final String? favoriteId;

  /// 0-5
  final double? stars;

  const Comic(
    this.title,
    this.cover,
    this.id,
    this.subtitle,
    this.tags,
    this.description,
    this.sourceKey,
    this.maxPage,
    this.language,
  ) : favoriteId = null,
      stars = null;

  Map<String, dynamic> toJson() {
    return {
      "title": title,
      "cover": cover,
      "id": id,
      "subTitle": subtitle,
      "tags": tags,
      "description": description,
      "sourceKey": sourceKey,
      "maxPage": maxPage,
      "language": language,
      "favoriteId": favoriteId,
    };
  }

  Comic.fromJson(Map<String, dynamic> json, this.sourceKey)
    : title = json["title"],
      subtitle = json["subtitle"] ?? json["subTitle"] ?? "",
      cover = json["cover"],
      id = json["id"],
      tags = List<String>.from(json["tags"] ?? []),
      description = json["description"] ?? "",
      maxPage = json["maxPage"],
      language = json["language"],
      favoriteId = json["favoriteId"],
      stars = (json["stars"] as num?)?.toDouble();

  @override
  bool operator ==(Object other) {
    if (other is! Comic) return false;
    return other.id == id && other.sourceKey == sourceKey;
  }

  @override
  int get hashCode => id.hashCode ^ sourceKey.hashCode;

  @override
  toString() => "$sourceKey@$id";
}

class ComicID {
  final ComicType type;

  final String id;

  const ComicID(this.type, this.id);

  @override
  bool operator ==(Object other) {
    if (other is! ComicID) return false;
    return other.type == type && other.id == id;
  }

  @override
  int get hashCode => type.hashCode ^ id.hashCode;

  @override
  String toString() => "$type@$id";
}

class ComicDetails with HistoryMixin {
  @override
  final String title;

  @override
  final String? subTitle;

  @override
  final String cover;

  final String? description;

  final Map<String, List<String>> tags;

  /// id-name
  final ComicChapters? chapters;

  final Map<String, int> chapterPageCounts;

  /// Display-only chapter groups; reading identities and order stay unchanged.
  final Map<String, String> chapterGroups;

  final List<String>? thumbnails;

  final List<Comic>? recommend;

  final String sourceKey;

  final String comicId;

  final bool? isFavorite;

  final String? subId;

  /// External service identifiers keyed by service name.
  final Map<String, String> externalIds;

  final bool? isLiked;

  final int? likesCount;

  final int? commentCount;

  final String? uploader;

  final String? uploadTime;

  final String? updateTime;

  final String? url;

  final double? stars;

  @override
  final int? maxPage;

  final List<Comment>? comments;

  static Map<String, List<String>> _generateMap(Map<dynamic, dynamic> map) {
    var res = <String, List<String>>{};
    map.forEach((key, value) {
      if (value is List) {
        res[key] = List<String>.from(value);
      }
    });
    return res;
  }

  static Map<String, String> _generateStringMap(Object? value) {
    if (value is! Map) return const {};
    return {
      for (final entry in value.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: entry.value as String,
    };
  }

  static Map<String, int> _generatePageCounts(Object? value) {
    if (value is! Map) return const {};
    return {
      for (final entry in value.entries)
        if (entry.key is String && entry.value is int && entry.value > 0)
          entry.key as String: entry.value as int,
    };
  }

  const ComicDetails._({
    required this.title,
    required this.subTitle,
    required this.cover,
    required this.description,
    required this.tags,
    required this.chapters,
    required this.chapterPageCounts,
    required this.chapterGroups,
    required this.thumbnails,
    required this.recommend,
    required this.sourceKey,
    required this.comicId,
    required this.isFavorite,
    required this.subId,
    required this.externalIds,
    required this.isLiked,
    required this.likesCount,
    required this.commentCount,
    required this.uploader,
    required this.uploadTime,
    required this.updateTime,
    required this.url,
    required this.stars,
    required this.maxPage,
    required this.comments,
  });

  ComicDetails copyWith({String? cover}) {
    return ComicDetails._(
      title: title,
      subTitle: subTitle,
      cover: cover ?? this.cover,
      description: description,
      tags: tags,
      chapters: chapters,
      chapterPageCounts: chapterPageCounts,
      chapterGroups: chapterGroups,
      thumbnails: thumbnails,
      recommend: recommend,
      sourceKey: sourceKey,
      comicId: comicId,
      isFavorite: isFavorite,
      subId: subId,
      externalIds: externalIds,
      isLiked: isLiked,
      likesCount: likesCount,
      commentCount: commentCount,
      uploader: uploader,
      uploadTime: uploadTime,
      updateTime: updateTime,
      url: url,
      stars: stars,
      maxPage: maxPage,
      comments: comments,
    );
  }

  ComicDetails.fromJson(Map<String, dynamic> json)
    : title = json["title"],
      subTitle = json["subtitle"],
      cover = json["cover"],
      description = json["description"],
      tags = _generateMap(json["tags"]),
      chapters = ComicChapters.fromJsonOrNull(json["chapters"]),
      chapterPageCounts = _generatePageCounts(json["chapterPageCounts"]),
      chapterGroups = _generateStringMap(json["chapterGroups"]),
      sourceKey = json["sourceKey"],
      comicId = json["comicId"],
      thumbnails = ListOrNull.from(json["thumbnails"]),
      recommend = (json["recommend"] as List?)
          ?.map((e) => Comic.fromJson(e, json["sourceKey"]))
          .toList(),
      isFavorite = json["isFavorite"],
      subId = json["subId"],
      externalIds = _generateStringMap(json["externalIds"]),
      likesCount = json["likesCount"],
      isLiked = json["isLiked"],
      commentCount = json["commentCount"],
      uploader = json["uploader"],
      uploadTime = json["uploadTime"],
      updateTime = json["updateTime"],
      url = json["url"],
      stars = (json["stars"] as num?)?.toDouble(),
      maxPage = json["maxPage"],
      comments = (json["comments"] as List?)
          ?.map((e) => Comment.fromJson(e))
          .toList();

  Map<String, dynamic> toJson() {
    return {
      "title": title,
      "subTitle": subTitle,
      "cover": cover,
      "description": description,
      "tags": tags,
      "chapters": chapters,
      "chapterPageCounts": chapterPageCounts,
      "chapterGroups": chapterGroups,
      "thumbnails": thumbnails,
      "recommend": null,
      "sourceKey": sourceKey,
      "comicId": comicId,
      "isFavorite": isFavorite,
      "subId": subId,
      "externalIds": externalIds,
      "isLiked": isLiked,
      "likesCount": likesCount,
      "commentsCount": commentCount,
      "uploader": uploader,
      "uploadTime": uploadTime,
      "updateTime": updateTime,
      "url": url,
    };
  }

  @override
  HistoryType get historyType => HistoryType(sourceKey.hashCode);

  @override
  String get id => comicId;

  ComicType get comicType => ComicType(sourceKey.hashCode);

  /// Convert tags map to plain list
  List<String> get plainTags {
    var res = <String>[];
    tags.forEach((key, value) {
      res.addAll(value.map((e) => "$key:$e"));
    });
    return res;
  }

  /// Find the first author tag
  String? findAuthor() {
    for (var entry in tags.entries) {
      if (isAuthorNamespace(entry.key) && entry.value.isNotEmpty) {
        return entry.value.first;
      }
    }
    return null;
  }

  String? _validateUpdateTime(String time) {
    final value = time.trim();

    if (value.isEmpty) {
      return null;
    }

    final timestamp = int.tryParse(value);
    if (timestamp != null) {
      DateTime dateTime;
      try {
        dateTime = DateTime.fromMillisecondsSinceEpoch(
          timestamp < 10000000000 ? timestamp * 1000 : timestamp,
          isUtc: true,
        );
      } catch (_) {
        return null;
      }
      if (dateTime.year < 2000 || dateTime.year > 3000) {
        return null;
      }
      return dateTime.toIso8601String();
    }

    if (RegExp(r'^\d{4}-\d{1,2}-\d{1,2}$').hasMatch(value)) {
      final parts = value.split('-');
      final y = int.tryParse(parts[0]);
      final m = int.tryParse(parts[1]);
      final d = int.tryParse(parts[2]);
      if (y == null || m == null || d == null) return null;
      if (y < 2000 || y > 3000 || m < 1 || m > 12 || d < 1 || d > 31) {
        return null;
      }
      final year = y.toString().padLeft(4, '0');
      final month = m.toString().padLeft(2, '0');
      final day = d.toString().padLeft(2, '0');
      return "$year-$month-$day";
    }

    final normalizedInput =
        value.endsWith('Z') ||
            value.contains('+') ||
            RegExp(r'-\d{2}:\d{2}$').hasMatch(value)
        ? value
        : '${value.replaceFirst(' ', 'T')}Z';

    final dt = DateTime.tryParse(normalizedInput);
    if (dt == null) return null;

    final utc = dt.toUtc();
    if (utc.year < 2000 || utc.year > 3000) return null;

    return utc.toIso8601String();
  }

  String? findUpdateTime() {
    if (updateTime != null) {
      final valid = _validateUpdateTime(updateTime!);
      if (valid != null) {
        return valid;
      }
    }
    const acceptedNamespaces = ["更新", "最後更新", "最后更新", "update", "last update"];
    for (var entry in tags.entries) {
      if (acceptedNamespaces.contains(entry.key.trim().toLowerCase())) {
        for (var value in entry.value) {
          final valid = _validateUpdateTime(value);
          if (valid != null) {
            return valid;
          }
        }
      }
    }
    return null;
  }
}

const comicAuthorNamespaces = {
  'author',
  'authors',
  'artist',
  'artists',
  '作者',
  '画师',
  '畫師',
};

bool isAuthorNamespace(String namespace) =>
    comicAuthorNamespaces.contains(namespace.trim().toLowerCase());

class ArchiveInfo {
  final String title;
  final String description;
  final String id;

  ArchiveInfo.fromJson(Map<String, dynamic> json)
    : title = json["title"],
      description = json["description"],
      id = json["id"];
}

class ComicChapters {
  final Map<String, String>? _chapters;

  final Map<String, Map<String, String>>? _groupedChapters;

  /// 临时阅读入口不代表已确认的章节目录，不可用于历史重映射或追更。
  final bool isPending;

  const ComicChapters.pending(Map<String, String> this._chapters)
    : isPending = true,
      _groupedChapters = null;

  /// Create a ComicChapters object with a flat map
  const ComicChapters(Map<String, String> this._chapters)
    : isPending = false,
      _groupedChapters = null;

  /// Create a ComicChapters object with a grouped map
  const ComicChapters.grouped(
    Map<String, Map<String, String>> this._groupedChapters,
  ) : isPending = false,
      _chapters = null;

  factory ComicChapters.fromJson(dynamic json) {
    if (json is! Map) throw ArgumentError("Invalid json type");
    var chapters = <String, String>{};
    var groupedChapters = <String, Map<String, String>>{};
    for (var entry in json.entries) {
      var key = entry.key;
      var value = entry.value;
      if (key is! String) throw ArgumentError("Invalid key type");
      if (value is Map) {
        groupedChapters[key] = Map.from(value);
      } else {
        chapters[key] = value.toString();
      }
    }
    if (chapters.isNotEmpty) {
      return ComicChapters(chapters);
    } else if (groupedChapters.isNotEmpty) {
      return ComicChapters.grouped(groupedChapters);
    } else {
      // return a empty list.
      return ComicChapters(chapters);
    }
  }

  static ComicChapters? fromJsonOrNull(dynamic json) {
    if (json == null || json is ComicChapters) return json as ComicChapters?;
    return ComicChapters.fromJson(json);
  }

  Map<String, dynamic> toJson() {
    if (_chapters != null) {
      return _chapters;
    } else {
      return _groupedChapters!;
    }
  }

  /// Whether the chapters are grouped
  bool get isGrouped => _groupedChapters != null;

  /// All group names
  Iterable<String> get groups => _groupedChapters?.keys ?? [];

  /// All chapters.
  /// If the chapters are grouped, all groups will be merged.
  Map<String, String> get allChapters {
    if (_chapters != null) return _chapters;
    var res = <String, String>{};
    for (var entry in _groupedChapters!.values) {
      res.addAll(entry);
    }
    return res;
  }

  /// Get a group of chapters by name
  Map<String, String> getGroup(String group) {
    return _groupedChapters![group] ?? {};
  }

  /// Get a group of chapters by index(0-based)
  Map<String, String> getGroupByIndex(int index) {
    return _groupedChapters!.values.elementAt(index);
  }

  /// Get total number of chapters
  int get length {
    return isGrouped
        ? _groupedChapters!.values.map((e) => e.length).reduce((a, b) => a + b)
        : _chapters!.length;
  }

  /// Get the number of groups
  int get groupCount => _groupedChapters?.length ?? 0;

  /// Iterate all chapter ids
  Iterable<String> get ids sync* {
    if (isGrouped) {
      for (var entry in _groupedChapters!.values) {
        yield* entry.keys;
      }
    } else {
      yield* _chapters!.keys;
    }
  }

  /// Iterate all chapter titles
  Iterable<String> get titles sync* {
    if (isGrouped) {
      for (var entry in _groupedChapters!.values) {
        yield* entry.values;
      }
    } else {
      yield* _chapters!.values;
    }
  }

  String? operator [](String key) {
    if (isGrouped) {
      for (var entry in _groupedChapters!.values) {
        if (entry.containsKey(key)) return entry[key];
      }
      return null;
    } else {
      return _chapters![key];
    }
  }
}

class PageJumpTarget {
  final String sourceKey;

  final String page;

  final Map<String, dynamic>? attributes;

  const PageJumpTarget(this.sourceKey, this.page, this.attributes);

  static PageJumpTarget parse(String sourceKey, dynamic value) {
    if (value is Map) {
      if (value['page'] != null) {
        return PageJumpTarget(
          sourceKey,
          value["page"] ?? "search",
          value["attributes"],
        );
      } else if (value["action"] != null) {
        // old version `onClickTag`
        var page = value["action"];
        if (page == "search") {
          return PageJumpTarget(sourceKey, "search", {
            "text": value["keyword"],
          });
        } else if (page == "category") {
          return PageJumpTarget(sourceKey, "category", {
            "category": value["keyword"],
            "param": value["param"],
          });
        } else {
          return PageJumpTarget(sourceKey, page, null);
        }
      }
    } else if (value is String) {
      // old version string encoding. search: `search:keyword`, category: `category:keyword` or `category:keyword@param`
      var segments = value.split(":");
      var page = segments[0];
      if (page == "search") {
        return PageJumpTarget(sourceKey, "search", {"text": segments[1]});
      } else if (page == "category") {
        var c = segments[1];
        if (c.contains('@')) {
          var parts = c.split('@');
          return PageJumpTarget(sourceKey, "category", {
            "category": parts[0],
            "param": parts[1],
          });
        } else {
          return PageJumpTarget(sourceKey, "category", {"category": c});
        }
      } else {
        return PageJumpTarget(sourceKey, page, null);
      }
    }
    return PageJumpTarget(sourceKey, "Invalid Data", null);
  }
}
