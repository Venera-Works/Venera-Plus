import 'dart:collection';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/features/favorites/local_favorite_image.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/sqlite_connection.dart';
import 'dart:io';

import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/foundation/sync_records.dart';
import 'package:venera_plus/features/favorites/favorite_sync_data.dart';
import 'comic_update_state.dart';

String _getTimeString(DateTime time) {
  return time.toIso8601String().replaceFirst("T", " ").substring(0, 19);
}

class FavoriteFolder {
  static final _pathSeparator = RegExp(r'\s*/\s*');

  const FavoriteFolder({
    required this.id,
    required this.name,
    this.parentId,
    this.parentName,
  });

  final String id;
  final String name;
  final String? parentId;
  final String? parentName;

  String get path => parentName == null ? name : '$parentName / $name';

  bool matchesPath(String query) {
    final value = query.trim().toLowerCase();
    return value.isEmpty ||
        path
            .toLowerCase()
            .replaceAll(_pathSeparator, '/')
            .contains(value.replaceAll(_pathSeparator, '/'));
  }
}

class FavoriteItem implements Comic {
  String name;
  String author;
  ComicType type;
  @override
  List<String> tags;
  @override
  String id;
  String coverPath;
  late String time;

  FavoriteItem({
    required this.id,
    required this.name,
    required this.coverPath,
    required this.author,
    required this.type,
    required this.tags,
    DateTime? favoriteTime,
  }) {
    var t = favoriteTime ?? DateTime.now();
    time = _getTimeString(t);
  }

  FavoriteItem._copy(FavoriteItem item)
    : name = item.name,
      author = item.author,
      type = item.type,
      tags = item.tags,
      id = item.id,
      coverPath = item.coverPath {
    time = item.time;
  }

  FavoriteItem.fromRow(Row row)
    : name = row["name"],
      author = row["author"],
      type = ComicType(row["type"]),
      tags = (row["tags"] as String).split(","),
      id = row["id"],
      coverPath = row["cover_path"],
      time = row["time"] {
    tags.remove("");
  }

  @override
  bool operator ==(Object other) {
    return other is FavoriteItem && other.id == id && other.type == type;
  }

  @override
  int get hashCode => id.hashCode ^ type.hashCode;

  @override
  String toString() {
    var s = "FavoriteItem: $name $author $coverPath $hashCode $tags";
    if (s.length > 100) {
      return s.substring(0, 100);
    }
    return s;
  }

  @override
  String get cover => coverPath;

  @override
  String get description {
    var time = this.time.substring(0, 10);
    return appdata.settings['comicDisplayMode'] == 'detailed'
        ? "$time | ${type == ComicType.local ? 'local' : type.comicSource?.name ?? "Unknown"}"
        : "${type.comicSource?.name ?? "Unknown"} | $time";
  }

  @override
  String? get favoriteId => null;

  @override
  String? get language => null;

  @override
  int? get maxPage => null;

  @override
  String get sourceKey => type == ComicType.local
      ? 'local'
      : type.comicSource?.key ?? "Unknown:${type.value}";

  @override
  double? get stars => null;

  @override
  String? get subtitle => author;

  @override
  String get title => name;

  @override
  Map<String, dynamic> toJson() {
    return {
      "name": name,
      "author": author,
      "type": type.value,
      "tags": tags,
      "id": id,
      "coverPath": coverPath,
    };
  }

  static FavoriteItem fromJson(Map<String, dynamic> json) {
    var type = json["type"] as int;
    if (type == 0 && json['coverPath'].toString().startsWith('http')) {
      type = 'picacg'.hashCode;
    } else if (type == 1) {
      type = 'ehentai'.hashCode;
    } else if (type == 2) {
      type = 'jm'.hashCode;
    } else if (type == 3) {
      type = 'hitomi'.hashCode;
    } else if (type == 4) {
      type = 'wnacg'.hashCode;
    } else if (type == 6) {
      type = 'nhentai'.hashCode;
    }
    return FavoriteItem(
      id: json["id"] ?? json['target'],
      name: json["name"],
      author: json["author"],
      coverPath: json["coverPath"],
      type: ComicType(type),
      tags: List<String>.from(json["tags"] ?? []),
    );
  }
}

class FavoriteItemWithFolderInfo extends FavoriteItem {
  String folder;

  FavoriteItemWithFolderInfo(FavoriteItem item, this.folder)
    : super(
        id: item.id,
        name: item.name,
        coverPath: item.coverPath,
        author: item.author,
        type: item.type,
        tags: item.tags,
      );
}

class FavoriteItemWithUpdateInfo extends FavoriteItem {
  String? updateTime;

  DateTime? lastCheckTime;

  bool hasNewUpdate;

  FavoriteItemWithUpdateInfo(
    super.item,
    this.updateTime,
    this.hasNewUpdate,
    int? lastCheckTime,
  ) : lastCheckTime = lastCheckTime == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(lastCheckTime),
      super._copy();

  @override
  String get description {
    var updateTime = this.updateTime ?? "Unknown";
    if (updateTime.contains('T')) {
      final parsed = DateTime.tryParse(updateTime);
      if (parsed != null) {
        updateTime = parsed.toLocal().toString().substring(0, 19);
      }
    }
    var sourceName = type == ComicType.local
        ? 'local'
        : type.comicSource?.name ?? "Unknown";
    return "$updateTime | $sourceName";
  }

  @override
  operator ==(Object other) {
    return other is FavoriteItemWithUpdateInfo &&
        other.updateTime == updateTime &&
        other.hasNewUpdate == hasNewUpdate &&
        super == other;
  }

  @override
  int get hashCode =>
      super.hashCode ^ updateTime.hashCode ^ hasNewUpdate.hashCode;
}

class LocalFavoritesManager with ChangeNotifier {
  factory LocalFavoritesManager() =>
      cache ?? (cache = LocalFavoritesManager._create());

  LocalFavoritesManager._create();

  static LocalFavoritesManager? cache;

  late Database _db;

  late String _dbPath;

  late Map<String, int> counts;

  var _hashedIds = <(String, int), int>{};

  var _updatedIds = <(String, int)>{};

  final _updateStates = <(String, int), ComicUpdateState>{};
  final _updateCheckTimes = <(String, int), int>{};

  int _generation = 0;

  int get generation => _generation;

  bool isCurrentGeneration(int generation) =>
      !_isClosed && generation == _generation;

  Future<void>? _hashedIdsRefresh;
  final _pendingReadJobs = <Future<dynamic>>{};

  bool _isClosed = true;
  bool _databaseOpen = false;

  int get totalComics {
    return _hashedIds.length;
  }

  int folderComics(String folder) {
    if (folder == localAllFolderLabel) return totalComics;
    return counts[folder] ?? 0;
  }

  Future<void> init({bool reconcileReadingBinding = true}) async {
    await waitForPendingReads();
    if (!_isClosed) {
      close();
    }
    _generation++;
    counts = {};
    _dbPath = "${App.dataPath}/local_favorite.db";
    if (reconcileReadingBinding && App.isInitialized) {
      await appdata.ensureInit();
    }
    _db = openSqliteDatabase(_dbPath);
    _databaseOpen = true;
    _isClosed = false;
    FavoriteSyncData.ensureComicUpdateSchema(_db);
    _loadUpdateStates();
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    final folderNames = _getFolderNamesWithDB();
    for (var folder in folderNames) {
      FavoriteSyncData.ensureFolderTableSchema(_db, folder);
      final qf = quoteSqlIdentifier(folder);
      var unpopulated = _db.select(
        'SELECT 1 FROM $qf WHERE translated_tags IS NULL LIMIT 1;',
      );
      if (unpopulated.isNotEmpty) {
        var comics = getFolderComics(folder);
        for (var comic in comics) {
          var translatedTags = _translateTags(comic.tags);
          _db.execute(
            """
            update $qf
            set translated_tags = ?
            where id == ? and type == ?;
          """,
            [translatedTags, comic.id, comic.type.value],
          );
        }
      }
    }
    if (reconcileReadingBinding) {
      await reconcileReadingFolderBinding();
    }
    // A migration already rebuilt these caches; avoid a second isolate scan.
    if (counts.isEmpty) initCounts();
    final quickFavorite = appdata.settings['quickFavorite'];
    if (reconcileReadingBinding &&
        (quickFavorite is! String ||
            quickFavorite == localAllFolderLabel ||
            !this.folderNames.contains(quickFavorite))) {
      final reading = readingFolder;
      final fallback = reading == localAllFolderLabel ? null : reading;
      if (quickFavorite != fallback) {
        appdata.settings['quickFavorite'] = fallback;
        await appdata.saveData(false);
      }
    }
    await _waitForHashedIdsRefresh();
  }

  void initCounts() {
    counts.clear();
    for (var folder in folderNames) {
      counts[folder] = count(folder);
    }
    refreshUpdateIds();
    _refreshHashedIds(folderNames);
  }

  void refreshHashedIds() {
    _refreshHashedIds(folderNames);
  }

  String? get readingFolder {
    final configured = appdata.settings['readingFolder'];
    if (_isClosed || configured == null) return null;
    if (configured is String) {
      if (configured == localAllFolderLabel || existsFolder(configured)) {
        return configured;
      }
      final resolved = getFolderNameById(configured);
      if (resolved != null && existsFolder(resolved)) return resolved;
    }
    return null;
  }

  Future<void> setReadingFolder(String? folder) async {
    if (folder != null &&
        folder != localAllFolderLabel &&
        !existsFolder(folder)) {
      throw ArgumentError.value(folder, 'folder', 'Folder does not exist');
    }
    appdata.settings['readingFolder'] = folder;
    await appdata.saveData(false);
    notifyListeners();
  }

  /// Resolves an existing reading-folder ID binding and clears invalid bindings.
  /// A missing binding remains unbound; existing folders are never adopted.
  Future<void> reconcileReadingFolderBinding() async {
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    var changed = false;
    if (appdata.settings.containsKey('readingFolder')) {
      final binding = appdata.settings['readingFolder'];
      if (binding != null) {
        if (binding is String) {
          if (binding != localAllFolderLabel && !existsFolder(binding)) {
            final resolved = getFolderNameById(binding);
            if (resolved != null && existsFolder(resolved)) {
              appdata.settings['readingFolder'] = resolved;
              changed = true;
            } else {
              appdata.settings['readingFolder'] = null;
              changed = true;
            }
          }
        } else {
          appdata.settings['readingFolder'] = null;
          changed = true;
        }
      }
    }
    if (appdata.settings.containsKey('followUpdatesFolder')) {
      appdata.settings.remove('followUpdatesFolder');
      changed = true;
    }
    if (changed) {
      initCounts();
      await appdata.saveData(false);
      notifyListeners();
    }
  }

  void close() {
    if (_isClosed && !_databaseOpen) return;
    _isClosed = true;
    _generation++;
    _hashedIds.clear();
    _updatedIds.clear();
    _updateStates.clear();
    _updateCheckTimes.clear();
    counts.clear();
    if (_databaseOpen) {
      _db.close();
      _databaseOpen = false;
    }
  }

  List<FavoriteItemWithUpdateInfo> getAllComicsWithUpdatesInfo() =>
      getAllComics().map(_withUpdateInfo).toList();

  void _renameTables(String before, String after) {
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    _db.execute('BEGIN TRANSACTION');
    try {
      var source = before;
      if (favoriteFolderNameKey(before) == favoriteFolderNameKey(after)) {
        String temporary;
        do {
          temporary = '__tmp_fav_${const Uuid().v4()}';
        } while (_db.select(
          'SELECT 1 FROM sqlite_master WHERE name = ? COLLATE NOCASE;',
          [temporary],
        ).isNotEmpty);
        _db.execute(
          'ALTER TABLE ${quoteSqlIdentifier(before)} RENAME TO ${quoteSqlIdentifier(temporary)};',
        );
        source = temporary;
      }
      _db.execute(
        'ALTER TABLE ${quoteSqlIdentifier(source)} RENAME TO ${quoteSqlIdentifier(after)};',
      );
      _db.execute(
        'update folder_order set folder_name = ? where folder_name == ?;',
        [after, before],
      );
      _db.execute(
        'update folder_sync set folder_name = ? where folder_name == ?;',
        [after, before],
      );
      _db.execute(
        'update folder_metadata set folder_name = ?, logical_name = ? where folder_name == ?;',
        [after, after, before],
      );
      _db.execute('COMMIT');
      _generation++;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _refreshHashedIds(List<String> folders) {
    if (folders.isEmpty) {
      _hashedIds = {};
      _hashedIdsRefresh = Future.value();
      return;
    }
    late Future<void> refresh;
    final generation = _generation;
    refresh = _trackPendingRead(
      _initHashedIds(folders, _dbPath).then(
        (value) {
          if (_isClosed || !identical(_hashedIdsRefresh, refresh)) {
            return;
          }
          if (generation != _generation) {
            _refreshHashedIds(folderNames);
            return;
          }
          if (mapEquals(_hashedIds, value)) return;
          _hashedIds = value;
          notifyListeners();
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!_isClosed &&
              identical(_hashedIdsRefresh, refresh) &&
              generation != _generation) {
            _refreshHashedIds(folderNames);
            return;
          }
          Log.error("LocalFavoritesManager", error, stackTrace);
        },
      ),
    );
    _hashedIdsRefresh = refresh;
  }

  Future<void> waitForPendingReads() async {
    while (_pendingReadJobs.isNotEmpty) {
      await Future.wait(_pendingReadJobs.toList());
    }
  }

  Future<T> _trackPendingRead<T>(Future<T> read) {
    late final Future<T> tracked;
    tracked = read.whenComplete(() {
      _pendingReadJobs.remove(tracked);
    });
    _pendingReadJobs.add(tracked);
    return tracked;
  }

  Future<void> _waitForHashedIdsRefresh() async {
    while (true) {
      final pending = _hashedIdsRefresh;
      await pending;
      if (identical(pending, _hashedIdsRefresh)) return;
    }
  }

  void refreshUpdateIds() {
    _updatedIds = {
      for (final entry in _updateStates.entries)
        if (entry.value.hasNewUpdate) entry.key,
    };
  }

  void _loadUpdateStates() {
    _updateStates
      ..clear()
      ..addAll(FavoriteSyncData.readComicUpdateStates(_db));
    _updateCheckTimes.clear();
    for (final row in _db.select(
      'SELECT id, type, last_check_time FROM comic_update_state '
      'WHERE last_check_time IS NOT NULL;',
    )) {
      _updateCheckTimes[(row['id'] as String, row['type'] as int)] =
          row['last_check_time'] as int;
    }
    refreshUpdateIds();
  }

  void reduceHashedId(String id, int type) {
    var hash = (id, type);
    if (_hashedIds.containsKey(hash)) {
      if (_hashedIds[hash]! > 1) {
        _hashedIds[hash] = _hashedIds[hash]! - 1;
      } else {
        _hashedIds.remove(hash);
      }
    }
  }

  static Future<Map<(String, int), int>> _initHashedIds(
    List<String> folders,
    String dbPath,
  ) {
    return Isolate.run(() {
      final db = openSqliteDatabase(dbPath);
      try {
        var hashedIds = <(String, int), int>{};
        for (var folder in folders) {
          final qf = quoteSqlIdentifier(folder);
          var rows = db.select("select id, type from $qf;");
          for (var row in rows) {
            var id = row["id"] as String;
            var type = row["type"] as int;
            var hash = (id, type);
            hashedIds[hash] = (hashedIds[hash] ?? 0) + 1;
          }
        }
        return hashedIds;
      } finally {
        db.close();
      }
    });
  }

  List<String> find(String id, ComicType type) {
    var res = <String>[];
    for (var folder in folderNames) {
      final qf = quoteSqlIdentifier(folder);
      var rows = _db.select("select * from $qf where id == ? and type == ?;", [
        id,
        type.value,
      ]);
      if (rows.isNotEmpty) {
        res.add(folder);
      }
    }
    return res;
  }

  Future<List<String>> findWithModel(FavoriteItem item) async {
    var res = <String>[];
    for (var folder in folderNames) {
      final qf = quoteSqlIdentifier(folder);
      var rows = _db.select("select * from $qf where id == ? and type == ?;", [
        item.id,
        item.type.value,
      ]);
      if (rows.isNotEmpty) {
        res.add(folder);
      }
    }
    return res;
  }

  List<String> _getFolderNamesWithDB() {
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    final rows = _db.select('''
      SELECT folder_name, order_value
      FROM folder_metadata
      ORDER BY order_value, folder_name;
    ''');
    return rows.map((element) => element["folder_name"] as String).toList();
  }

  List<FavoriteFolder> get folders {
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    return _db
        .select('''
      SELECT f.folder_id, f.folder_name,
             p.folder_id AS parent_id, p.folder_name AS parent_name
      FROM folder_metadata f
      LEFT JOIN folder_metadata p ON p.folder_id = f.parent_folder_id
        AND p.parent_folder_id IS NULL
      ORDER BY COALESCE(p.order_value, f.order_value),
               COALESCE(p.folder_name, f.folder_name), p.folder_id IS NOT NULL,
               f.order_value, f.folder_name;
    ''')
        .map(
          (row) => FavoriteFolder(
            id: row['folder_id'] as String,
            name: row['folder_name'] as String,
            parentId: row['parent_id'] as String?,
            parentName: row['parent_name'] as String?,
          ),
        )
        .toList();
  }

  void updateOrder(List<String> folders, {String? parentFolderId}) {
    final remaining = this.folders
        .where((folder) => folder.parentId == parentFolderId)
        .map((folder) => folder.name)
        .toSet();
    final sorted = [...folders.where(remaining.remove), ...remaining];
    _db.execute('BEGIN TRANSACTION');
    try {
      for (int i = 0; i < sorted.length; i++) {
        _db.execute(
          """
          insert or replace into folder_order (folder_name, order_value)
          values (?, ?);
        """,
          [sorted[i], i],
        );
        _db.execute(
          """
          update folder_metadata
          set order_value = ?
          where folder_name == ?;
        """,
          [i, sorted[i]],
        );
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    notifyListeners();
  }

  int count(String folderName) {
    return _db
        .select("select count(*) as c from ${quoteSqlIdentifier(folderName)};")
        .first["c"];
  }

  List<String> get folderNames => _getFolderNamesWithDB();

  int maxValue(String folder) {
    return _db
            .select(
              "SELECT MAX(display_order) AS max_value FROM ${quoteSqlIdentifier(folder)};",
            )
            .firstOrNull?["max_value"] ??
        0;
  }

  int minValue(String folder) {
    return _db
            .select(
              "SELECT MIN(display_order) AS min_value FROM ${quoteSqlIdentifier(folder)};",
            )
            .firstOrNull?["min_value"] ??
        0;
  }

  // 各实体夹仍独立排序。用带符号的时间区分跨夹的头尾操作，
  // 同一时刻的连续写入和既有顺序值也必须落在目标夹的边界之外。
  int _lastOrderMagnitude = 0;

  int _nextOrder(String folder, bool append) {
    final edge = append ? maxValue(folder) : -minValue(folder);
    _lastOrderMagnitude = math.max(
      DateTime.now().microsecondsSinceEpoch,
      math.max(_lastOrderMagnitude, edge) + 1,
    );
    return append ? _lastOrderMagnitude : -_lastOrderMagnitude;
  }

  List<FavoriteItem> getFolderComics(String folder) {
    var rows = _db.select(
      "select * from ${quoteSqlIdentifier(folder)} ORDER BY display_order;",
    );
    return rows.map((element) => FavoriteItem.fromRow(element)).toList();
  }

  static Future<List<FavoriteItem>> _getFolderComicsAsync(
    String folder,
    String dbPath,
  ) {
    return Isolate.run(() {
      var db = openSqliteDatabase(dbPath);
      try {
        var rows = db.select(
          "select * from ${quoteSqlIdentifier(folder)} ORDER BY display_order;",
        );
        return rows.map((element) => FavoriteItem.fromRow(element)).toList();
      } finally {
        db.close();
      }
    });
  }

  /// Start a new isolate to get the comics in the folder
  Future<List<FavoriteItem>> getFolderComicsAsync(String folder) {
    return _trackPendingRead(_getFolderComicsAsync(folder, _dbPath));
  }

  List<FavoriteItem> getAllComics() => _readAllComics(_db, folderNames);

  static List<FavoriteItem> _readAllComics(Database db, List<String> folders) {
    final items = <(String, int), ({int order, FavoriteItem comic})>{};
    for (final folder in folders) {
      final rows = db.select('SELECT * FROM ${quoteSqlIdentifier(folder)};');
      for (final row in rows) {
        final key = (row['id'] as String, row['type'] as int);
        final order = row['display_order'] as int? ?? 0;
        // 同一作品在多个夹中时，保留最近一次置顶或置底的记录。
        final previous = items[key];
        if (previous != null && previous.order.abs() >= order.abs()) continue;
        items[key] = (order: order, comic: FavoriteItem.fromRow(row));
      }
    }
    final sorted = items.values.toList()
      ..sort((a, b) {
        final order = a.order.compareTo(b.order);
        if (order != 0) return order;
        final type = a.comic.type.value.compareTo(b.comic.type.value);
        return type != 0 ? type : a.comic.id.compareTo(b.comic.id);
      });
    return [for (final item in sorted) item.comic];
  }

  static Future<List<FavoriteItem>> _getAllComicsAsync(
    List<String> folders,
    String dbPath,
  ) {
    return Isolate.run(() {
      var db = openSqliteDatabase(dbPath);
      try {
        return _readAllComics(db, folders);
      } finally {
        db.close();
      }
    });
  }

  /// Start a new isolate to get all the comics
  Future<List<FavoriteItem>> getAllComicsAsync() {
    return _trackPendingRead(_getAllComicsAsync(folderNames, _dbPath));
  }

  void addTagTo(String folder, String id, String tag) {
    _db.execute(
      "update ${quoteSqlIdentifier(folder)} set tags = ? || tags where id == ?;",
      ['$tag,', id],
    );
    notifyListeners();
  }

  List<FavoriteItemWithFolderInfo> allComics() {
    var res = <FavoriteItemWithFolderInfo>[];
    for (final folder in folderNames) {
      var comics = _db.select("select * from ${quoteSqlIdentifier(folder)};");
      res.addAll(
        comics.map(
          (element) =>
              FavoriteItemWithFolderInfo(FavoriteItem.fromRow(element), folder),
        ),
      );
    }
    return res;
  }

  bool existsFolder(String name) {
    return hasFavoriteFolderName(folderNames, name);
  }

  /// create a folder
  String createFolder(
    String name, [
    bool renameWhenInvalidName = false,
    String? folderId,
  ]) => _createFolder(
    name,
    renameWhenInvalidName: renameWhenInvalidName,
    folderId: folderId,
  );

  String createSubfolder(String name, String parentFolderId) =>
      _createFolder(name, parentFolderId: parentFolderId);

  int _nextFolderOrder(String? parentFolderId) =>
      _db
              .select(
                '''
    SELECT COALESCE(MAX(order_value), -1) + 1 AS next_order
    FROM folder_metadata WHERE parent_folder_id IS ?;
  ''',
                [parentFolderId],
              )
              .single['next_order']
          as int;

  String _createFolder(
    String name, {
    bool renameWhenInvalidName = false,
    String? folderId,
    String? parentFolderId,
  }) {
    final folders = folderNames;
    if (parentFolderId != null &&
        _db
            .select(
              '''
          SELECT 1 FROM folder_metadata
          WHERE folder_id = ? AND parent_folder_id IS NULL;
        ''',
              [parentFolderId],
            )
            .isEmpty) {
      throw StateError('Invalid parent favorite folder');
    }
    bool unavailable(String candidate) =>
        candidate == localAllFolderLabel ||
        hasFavoriteFolderName(folders, candidate) ||
        isInternalFavoriteTable(candidate);
    if (name.isEmpty && !renameWhenInvalidName) {
      throw "name is empty!";
    }
    if (name.isEmpty || unavailable(name)) {
      if (!renameWhenInvalidName) {
        throw Exception("Folder is existing");
      }
      final base = favoriteFolderNameBase(name);
      var i = 0;
      do {
        name = '$base${i++}';
      } while (unavailable(name));
    }
    final stableId = folderId ?? const Uuid().v4();
    final nextOrder = _nextFolderOrder(parentFolderId);
    _db.execute('BEGIN TRANSACTION');
    try {
      _db.execute('''
        CREATE TABLE ${quoteSqlIdentifier(name)} (
          id TEXT, name TEXT, author TEXT, type INT, tags TEXT, cover_path TEXT,
          time TEXT, display_order INT, translated_tags TEXT,
          PRIMARY KEY (id, type)
        );
      ''');
      _db.execute(
        '''
        INSERT INTO folder_metadata
          (folder_id, folder_name, logical_name, order_value, parent_folder_id)
        VALUES (?, ?, ?, ?, ?);
      ''',
        [stableId, name, name, nextOrder, parentFolderId],
      );
      _db.execute(
        'INSERT OR REPLACE INTO folder_order (folder_name, order_value) VALUES (?, ?);',
        [name, nextOrder],
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }

    counts[name] = 0;
    _generation++;
    notifyListeners();
    return name;
  }

  void moveFolder(String folderId, String? parentFolderId) {
    final folders = this.folders;
    final folder = folders.firstWhere((item) => item.id == folderId);
    if (folder.parentId == parentFolderId) return;
    if (parentFolderId != null &&
        (parentFolderId == folderId ||
            !folders.any(
              (item) => item.id == parentFolderId && item.parentId == null,
            ) ||
            folders.any((item) => item.parentId == folderId))) {
      throw StateError('Invalid parent favorite folder');
    }

    final nextOrder = _nextFolderOrder(parentFolderId);
    _db.execute('BEGIN TRANSACTION');
    try {
      _db.execute(
        '''
        UPDATE folder_metadata SET parent_folder_id = ?, order_value = ?
        WHERE folder_id = ?;
      ''',
        [parentFolderId, nextOrder, folderId],
      );
      _db.execute(
        'INSERT OR REPLACE INTO folder_order (folder_name, order_value) VALUES (?, ?);',
        [folder.name, nextOrder],
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    notifyListeners();
  }

  void linkFolderToNetwork(String folder, String source, String networkFolder) {
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    _db.execute(
      """
      insert or replace into folder_sync (folder_name, source_key, source_folder)
      values (?, ?, ?);
    """,
      [folder, source, networkFolder],
    );
    _db.execute(
      """
      update folder_metadata
      set source_key = ?, source_folder = ?
      where folder_name == ?;
    """,
      [source, networkFolder, folder],
    );
    notifyListeners();
  }

  bool isLinkedToNetworkFolder(
    String folder,
    String source,
    String networkFolder,
  ) {
    var res = _db.select(
      """
      select * from folder_sync
      where folder_name == ? and source_key == ? and source_folder == ?;
    """,
      [folder, source, networkFolder],
    );
    return res.isNotEmpty;
  }

  (String?, String?) findLinked(String folder) {
    var res = _db.select(
      """
      select * from folder_sync
      where folder_name == ?;
    """,
      [folder],
    );
    if (res.isEmpty) {
      return (null, null);
    }
    return (res.first["source_key"], res.first["source_folder"]);
  }

  bool comicExists(String folder, String id, ComicType type) {
    final qf = quoteSqlIdentifier(folder);
    var res = _db.select("select * from $qf where id == ? and type == ?;", [
      id,
      type.value,
    ]);
    return res.isNotEmpty;
  }

  FavoriteItem getComic(String folder, String id, ComicType type) {
    final qf = quoteSqlIdentifier(folder);
    var res = _db.select("select * from $qf where id == ? and type == ?;", [
      id,
      type.value,
    ]);
    if (res.isEmpty) {
      throw Exception("Comic not found");
    }
    return FavoriteItem.fromRow(res.first);
  }

  String _translateTags(List<String> tags) {
    var res = <String>[];
    for (var tag in tags) {
      var translated = tag.translateTagsToCN;
      if (translated != tag) {
        res.add(translated);
      }
    }
    return res.join(",");
  }

  /// add comic to a folder.
  /// return true if success, false if already exists
  bool addComic(
    String folder,
    FavoriteItem comic, [
    int? order,
    ComicUpdateSnapshot? updateSnapshot,
  ]) {
    final key = favoriteFolderNameKey(folder);
    final canonical = folderNames
        .where((name) => favoriteFolderNameKey(name) == key)
        .firstOrNull;
    if (canonical == null) {
      throw Exception("Folder does not exists");
    }
    folder = canonical;
    final qf = quoteSqlIdentifier(folder);
    var res = _db.select("select * from $qf where id == ? and type == ?;", [
      comic.id,
      comic.type.value,
    ]);
    if (res.isNotEmpty) {
      return false;
    }
    var translatedTags = _translateTags(comic.tags);
    final params = [
      comic.id,
      comic.name,
      comic.author,
      comic.type.value,
      comic.tags.join(","),
      comic.coverPath,
      comic.time,
      translatedTags,
    ];
    _db.execute(
      """
      insert into $qf (id, name, author, type, tags, cover_path, time, translated_tags, display_order)
      values (?, ?, ?, ?, ?, ?, ?, ?, ?);
    """,
      [
        ...params,
        order ??
            _nextOrder(folder, appdata.settings['newFavoriteAddTo'] == 'end'),
      ],
    );
    if (updateSnapshot != null) {
      saveUpdateState(
        comic.id,
        comic.type,
        getUpdateState(comic.id, comic.type).observe(updateSnapshot).state,
        notify: false,
      );
    }
    if (counts[folder] == null) {
      counts[folder] = count(folder);
    } else {
      counts[folder] = counts[folder]! + 1;
    }
    _generation++;
    var hash = (comic.id, comic.type.value);
    _hashedIds[hash] = (_hashedIds[hash] ?? 0) + 1;
    refreshUpdateIds();
    notifyListeners();
    return true;
  }

  /// 只在事务提交后更新缓存和通知页面，已收藏的作品保留原来的资料和位置。
  void batchAddFavorites(String folder, Iterable<FavoriteItem> comics) {
    if (!existsFolder(folder)) throw Exception('Folder does not exist');
    final table = quoteSqlIdentifier(folder);
    final append = appdata.settings['newFavoriteAddTo'] == 'end';
    var next = _nextOrder(folder, append);
    final inserted = <(String, int)>[];
    _db.execute('BEGIN TRANSACTION');
    try {
      final statement = _db.prepare('''
        INSERT OR IGNORE INTO $table
          (id, name, author, type, tags, cover_path, time, translated_tags, display_order)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''');
      try {
        for (final comic in comics) {
          statement.execute([
            comic.id,
            comic.name,
            comic.author,
            comic.type.value,
            comic.tags.join(','),
            comic.coverPath,
            comic.time,
            _translateTags(comic.tags),
            next,
          ]);
          if (_db.updatedRows == 0) continue;
          _lastOrderMagnitude = next.abs();
          next += append ? 1 : -1;
          inserted.add((comic.id, comic.type.value));
        }
      } finally {
        statement.close();
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    if (inserted.isEmpty) return;
    _generation++;
    counts[folder] = count(folder);
    for (final key in inserted) {
      _hashedIds[key] = (_hashedIds[key] ?? 0) + 1;
    }
    notifyListeners();
  }

  void moveFavorite(
    String sourceFolder,
    String targetFolder,
    String id,
    ComicType type,
  ) {
    if (!existsFolder(sourceFolder)) {
      throw Exception("Source folder does not exist");
    }
    if (!existsFolder(targetFolder)) {
      throw Exception("Target folder does not exist");
    }

    final qTarget = quoteSqlIdentifier(targetFolder);
    final qSource = quoteSqlIdentifier(sourceFolder);
    var res = _db.select(
      "select * from $qTarget where id == ? and type == ?;",
      [id, type.value],
    );
    if (res.isNotEmpty) {
      return;
    }

    _db.execute('BEGIN TRANSACTION');
    try {
      _db.execute(
        '''
        insert into $qTarget (id, name, author, type, tags, cover_path,
          time, display_order, translated_tags)
        select id, name, author, type, tags, cover_path,
          time, ?, translated_tags
        from $qSource where id == ? and type == ?;
        ''',
        [minValue(targetFolder) - 1, id, type.value],
      );
      _db.execute('delete from $qSource where id == ? and type == ?;', [
        id,
        type.value,
      ]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    _generation++;

    counts[targetFolder] = count(targetFolder);
    counts[sourceFolder] = count(sourceFolder);
    refreshUpdateIds();
    notifyListeners();
  }

  void batchMoveFavorites(
    String sourceFolder,
    String targetFolder,
    List<FavoriteItem> items,
  ) {
    if (!existsFolder(sourceFolder)) {
      throw Exception("Source folder does not exist");
    }
    if (!existsFolder(targetFolder)) {
      throw Exception("Target folder does not exist");
    }
    if (items.isEmpty) {
      return;
    }

    final qTarget = quoteSqlIdentifier(targetFolder);
    final qSource = quoteSqlIdentifier(sourceFolder);
    _db.execute("BEGIN TRANSACTION");
    var displayOrder = maxValue(targetFolder) + 1;
    try {
      for (var item in items) {
        _db.execute(
          """
          insert or ignore into $qTarget (id, name, author, type, tags, cover_path, time, display_order, translated_tags)
          select id, name, author, type, tags, cover_path, time, ?, translated_tags
          from $qSource
          where id == ? and type == ?;
        """,
          [displayOrder, item.id, item.type.value],
        );

        _db.execute(
          """
          delete from $qSource
          where id == ? and type == ?;
        """,
          [item.id, item.type.value],
        );

        displayOrder++;
      }
    } catch (e) {
      Log.error("Batch Move Favorites", e.toString());
      _db.execute("ROLLBACK");
      return;
    }
    _db.execute("COMMIT");
    _generation++;

    // Update counts
    counts[targetFolder] = count(targetFolder);
    counts[sourceFolder] = count(sourceFolder);
    refreshHashedIds();
    refreshUpdateIds();

    notifyListeners();
  }

  void batchCopyFavorites(
    String sourceFolder,
    String targetFolder,
    List<FavoriteItem> items,
  ) {
    if (!existsFolder(sourceFolder)) {
      throw Exception("Source folder does not exist");
    }
    if (!existsFolder(targetFolder)) {
      throw Exception("Target folder does not exist");
    }
    if (items.isEmpty) {
      return;
    }
    final qTarget = quoteSqlIdentifier(targetFolder);
    final qSource = quoteSqlIdentifier(sourceFolder);
    _db.execute("BEGIN TRANSACTION");
    var displayOrder = maxValue(targetFolder) + 1;
    try {
      for (var item in items) {
        _db.execute(
          """
          insert or ignore into $qTarget (id, name, author, type, tags, cover_path, time, display_order, translated_tags)
          select id, name, author, type, tags, cover_path, time, ?, translated_tags
          from $qSource
          where id == ? and type == ?;
        """,
          [displayOrder, item.id, item.type.value],
        );

        displayOrder++;
      }
    } catch (e) {
      Log.error("Batch Copy Favorites", e.toString());
      _db.execute("ROLLBACK");
      return;
    }

    _db.execute("COMMIT");
    _generation++;

    // Update counts
    counts[targetFolder] = count(targetFolder);
    refreshHashedIds();
    refreshUpdateIds();

    notifyListeners();
  }

  /// delete a folder
  void deleteFolder(String name) {
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    if (_db
        .select(
          '''
      SELECT 1 FROM folder_metadata child JOIN folder_metadata parent
        ON child.parent_folder_id = parent.folder_id
      WHERE parent.folder_name = ? COLLATE NOCASE LIMIT 1;
    ''',
          [name],
        )
        .isNotEmpty) {
      throw StateError('Move or delete subfolders first');
    }
    final wasReadingFolder = readingFolder == name;
    _db.execute('BEGIN TRANSACTION');
    try {
      _db.execute('drop table ${quoteSqlIdentifier(name)};');
      _db.execute('delete from folder_order where folder_name == ?;', [name]);
      _db.execute('delete from folder_sync where folder_name == ?;', [name]);
      _db.execute('delete from folder_metadata where folder_name == ?;', [
        name,
      ]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    _generation++;
    counts.remove(name);
    if (appdata.settings['quickFavorite'] == name) {
      appdata.settings['quickFavorite'] = null;
      appdata.saveData();
    }
    refreshHashedIds();
    if (wasReadingFolder) {
      appdata.settings['readingFolder'] = null;
      appdata.saveData();
    }
    refreshUpdateIds();
    notifyListeners();
  }

  void deleteComicWithId(String folder, String id, ComicType type) {
    LocalFavoriteImageProvider.delete(id, type.value);
    final qf = quoteSqlIdentifier(folder);
    _db.execute("delete from $qf where id == ? and type == ?;", [
      id,
      type.value,
    ]);
    _generation++;
    if (counts[folder] != null) {
      counts[folder] = counts[folder]! - 1;
    } else {
      counts[folder] = count(folder);
    }
    reduceHashedId(id, type.value);
    refreshUpdateIds();
    notifyListeners();
  }

  void batchDeleteComics(String folder, List<FavoriteItem> comics) {
    if (comics.isEmpty) {
      return;
    }
    _db.execute("BEGIN TRANSACTION");
    try {
      final qf = quoteSqlIdentifier(folder);
      for (var comic in comics) {
        LocalFavoriteImageProvider.delete(comic.id, comic.type.value);
        _db.execute("delete from $qf where id == ? and type == ?;", [
          comic.id,
          comic.type.value,
        ]);
      }
      if (counts[folder] != null) {
        counts[folder] = counts[folder]! - comics.length;
      } else {
        counts[folder] = count(folder);
      }
    } catch (e) {
      Log.error("Batch Delete Comics", e.toString());
      _db.execute("ROLLBACK");
      return;
    }
    _db.execute("COMMIT");
    _generation++;
    for (var comic in comics) {
      reduceHashedId(comic.id, comic.type.value);
    }
    refreshUpdateIds();
    notifyListeners();
  }

  void batchDeleteComicsInAllFolders(List<ComicID> comics) {
    if (comics.isEmpty) {
      return;
    }
    _db.execute("BEGIN TRANSACTION");
    var folderNames = _getFolderNamesWithDB();
    try {
      for (var comic in comics) {
        LocalFavoriteImageProvider.delete(comic.id, comic.type.value);
        for (var folder in folderNames) {
          _db.execute(
            "delete from ${quoteSqlIdentifier(folder)} where id == ? and type == ?;",
            [comic.id, comic.type.value],
          );
        }
      }
    } catch (e) {
      Log.error("Batch Delete Comics in All Folders", e.toString());
      _db.execute("ROLLBACK");
      return;
    }
    _db.execute("COMMIT");
    _generation++;
    initCounts();
    for (var comic in comics) {
      var hash = (comic.id, comic.type.value);
      _hashedIds.remove(hash);
    }
    refreshUpdateIds();
    notifyListeners();
  }

  Future<int> removeInvalid() async {
    int count = 0;
    await Future.microtask(() {
      var all = allComics();
      for (var c in all) {
        var comicSource = c.type.comicSource;
        if ((c.type == ComicType.local &&
                LocalManager().find(c.id, c.type) == null) ||
            (c.type != ComicType.local && comicSource == null)) {
          deleteComicWithId(c.folder, c.id, c.type);
          count++;
        }
      }
    });
    return count;
  }

  Future<void> clearAll() async {
    close();
    File("${App.dataPath}/local_favorite.db").deleteSync();
    await init();
  }

  void reorder(List<FavoriteItem> newFolder, String folder) async {
    if (!existsFolder(folder)) {
      throw Exception("Failed to reorder: folder not found");
    }
    _db.execute("BEGIN TRANSACTION");
    try {
      for (int i = 0; i < newFolder.length; i++) {
        _db.execute(
          "update ${quoteSqlIdentifier(folder)} set display_order = ? where id == ? and type == ?;",
          [i, newFolder[i].id, newFolder[i].type.value],
        );
      }
    } catch (e) {
      Log.error("Reorder", e.toString());
      _db.execute("ROLLBACK");
      return;
    }
    _db.execute("COMMIT");
    notifyListeners();
  }

  void rename(String before, String after) {
    if (before == after) return;
    final folders = folderNames;
    final sourceKey = favoriteFolderNameKey(before);
    before = folders.firstWhere(
      (folder) => favoriteFolderNameKey(folder) == sourceKey,
    );
    if (after.isEmpty ||
        after == localAllFolderLabel ||
        isInternalFavoriteTable(after) ||
        hasFavoriteFolderName(folders, after, excluding: before)) {
      throw "Name already exists!";
    }
    if (before == after) return;
    final wasReadingFolder = readingFolder == before;
    _renameTables(before, after);
    counts[after] = counts[before] ?? 0;
    counts.remove(before);
    if (appdata.settings['quickFavorite'] == before) {
      appdata.settings['quickFavorite'] = after;
      appdata.saveData();
    }
    if (wasReadingFolder) {
      appdata.settings['readingFolder'] = after;
      appdata.saveData();
    }
    refreshUpdateIds();
    notifyListeners();
  }

  void onRead(String id, ComicType type) {
    final move = appdata.settings['moveFavoriteAfterRead'];
    if (_isClosed || (move != 'start' && move != 'end')) return;
    final time = _getTimeString(DateTime.now());
    var changed = false;
    for (final folder in folderNames) {
      final qf = quoteSqlIdentifier(folder);
      var rows = _db.select("select * from $qf where id == ? and type == ?;", [
        id,
        type.value,
      ]);
      if (rows.isNotEmpty) {
        _db.execute(
          'UPDATE $qf SET display_order = ?, time = ? WHERE id == ? AND type == ?;',
          [_nextOrder(folder, move == 'end'), time, id, type.value],
        );
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }

  List<FavoriteItem> searchInFolder(String folder, String keyword) {
    var keywordList = keyword.split(" ");
    keyword = keywordList.first;
    keyword = "%$keyword%";
    var res = _db.select(
      "SELECT * FROM ${quoteSqlIdentifier(folder)} WHERE name LIKE ? OR author LIKE ? OR tags LIKE ? OR translated_tags LIKE ?;",
      [keyword, keyword, keyword, keyword],
    );
    var comics = res.map((e) => FavoriteItem.fromRow(e)).toList();
    bool test(FavoriteItem comic, String keyword) {
      if (comic.name.contains(keyword)) {
        return true;
      } else if (comic.author.contains(keyword)) {
        return true;
      } else if (comic.tags.any((element) => element.contains(keyword))) {
        return true;
      }
      return false;
    }

    for (var i = 1; i < keywordList.length; i++) {
      comics = comics
          .where((element) => test(element, keywordList[i]))
          .toList();
    }
    return comics;
  }

  List<FavoriteItem> search(String keyword) {
    var keywordList = keyword.split(" ");
    keyword = keywordList.first;
    var comics = <FavoriteItem>{};
    for (var table in folderNames) {
      keyword = "%$keyword%";
      var res = _db.select(
        "SELECT * FROM ${quoteSqlIdentifier(table)} WHERE name LIKE ? OR author LIKE ? OR tags LIKE ? OR translated_tags LIKE ?;",
        [keyword, keyword, keyword, keyword],
      );
      for (var comic in res) {
        comics.add(FavoriteItem.fromRow(comic));
      }
      if (comics.length > 200) {
        break;
      }
    }

    bool test(FavoriteItem comic, String keyword) {
      keyword = keyword.trim();
      if (keyword.isEmpty) {
        return true;
      }
      if (comic.name.contains(keyword)) {
        return true;
      } else if (comic.author.contains(keyword)) {
        return true;
      } else if (comic.tags.any((element) => element.contains(keyword))) {
        return true;
      }
      return false;
    }

    return comics.where((element) {
      for (var i = 1; i < keywordList.length; i++) {
        if (!test(element, keywordList[i])) {
          return false;
        }
      }
      return true;
    }).toList();
  }

  void editTags(String id, String folder, List<String> tags) {
    _db.execute(
      "update ${quoteSqlIdentifier(folder)} set tags = ? where id == ?;",
      [tags.join(","), id],
    );
    notifyListeners();
  }

  bool isExist(String id, ComicType type) {
    var hash = (id, type.value);
    return _hashedIds.containsKey(hash);
  }

  bool hasNewUpdate(String id, ComicType type, [String? folder]) {
    if (folder == localAllFolderLabel) {
      return isExist(id, type) && _updatedIds.contains((id, type.value));
    }
    if (folder != null &&
        (!existsFolder(folder) || !comicExists(folder, id, type))) {
      return false;
    }
    return _updatedIds.contains((id, type.value));
  }

  void updateInfo(String folder, FavoriteItem comic, [bool notify = true]) {
    _db.execute(
      """
      update ${quoteSqlIdentifier(folder)}
      set name = ?, author = ?, cover_path = ?, tags = ?, translated_tags = ?
      where id == ? and type == ?;
    """,
      [
        comic.name,
        comic.author,
        comic.coverPath,
        comic.tags.join(","),
        _translateTags(comic.tags),
        comic.id,
        comic.type.value,
      ],
    );
    if (notify) {
      notifyListeners();
    }
  }

  void updateCover(String id, ComicType type, String cover) {
    final folders = find(id, type);
    if (folders.isEmpty) return;
    _db.execute('BEGIN TRANSACTION');
    try {
      for (final folder in folders) {
        _db.execute(
          'UPDATE ${quoteSqlIdentifier(folder)} SET cover_path = ? WHERE id = ? AND type = ?;',
          [cover, id, type.value],
        );
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    notifyListeners();
  }

  /// 同一作品在网盘中改名。与换源不同，各文件夹的自定义标签、标题、
  /// 排序和加入时间都保留，追更基线与身份一起迁移，不合并目标记录。
  void relocateComic(
    String id,
    ComicType type,
    String newId,
    String Function(String) cover,
    ComicUpdateState state,
  ) {
    final folders = find(id, type);
    final key = (id, type.value);
    final target = (newId, type.value);
    _db.execute('BEGIN TRANSACTION');
    try {
      for (final folder in folders) {
        final item = getComic(folder, id, type);
        _db.execute(
          'UPDATE ${quoteSqlIdentifier(folder)} SET id = ?, cover_path = ? WHERE id = ? AND type = ?',
          [newId, cover(item.coverPath), id, type.value],
        );
      }
      _db.execute(
        'UPDATE comic_update_state SET id = ?, state = ? WHERE id = ? AND type = ?',
        [newId, jsonEncode(state.toJson()), id, type.value],
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    _generation++;
    _hashedIds.remove(key);
    if (folders.isNotEmpty) _hashedIds[target] = folders.length;
    if (_updateStates.remove(key) != null) _updateStates[target] = state;
    if (_updateCheckTimes.remove(key) case final time?) {
      _updateCheckTimes[target] = time;
    }
    if (_updatedIds.remove(key)) _updatedIds.add(target);
    notifyListeners();
  }

  /// Replace only this source identity, preserving each folder's position.
  void replaceComic(
    String id,
    ComicType type,
    FavoriteItem replacement, {
    ComicUpdateSnapshot? updateSnapshot,
  }) {
    if (id == replacement.id && type == replacement.type) return;
    final folders = find(id, type);
    if (folders.isEmpty) return;
    final targetFolders = find(replacement.id, replacement.type);
    _db.execute('BEGIN TRANSACTION');
    try {
      for (final folder in folders) {
        final table = quoteSqlIdentifier(folder);
        final old = _db.select(
          'SELECT time, display_order FROM $table WHERE id = ? AND type = ?;',
          [id, type.value],
        ).single;
        if (comicExists(folder, replacement.id, replacement.type)) {
          _db.execute('DELETE FROM $table WHERE id = ? AND type = ?;', [
            id,
            type.value,
          ]);
          updateInfo(folder, replacement, false);
          _db.execute(
            'UPDATE $table SET time = ?, display_order = ? WHERE id = ? AND type = ?;',
            [
              old['time'],
              old['display_order'],
              replacement.id,
              replacement.type.value,
            ],
          );
        } else {
          _db.execute(
            '''
            UPDATE $table SET id = ?, type = ?, name = ?, author = ?,
              cover_path = ?, tags = ?, translated_tags = ?
            WHERE id = ? AND type = ?;
          ''',
            [
              replacement.id,
              replacement.type.value,
              replacement.name,
              replacement.author,
              replacement.coverPath,
              replacement.tags.join(','),
              _translateTags(replacement.tags),
              id,
              type.value,
            ],
          );
        }
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    if (updateSnapshot != null) {
      saveUpdateState(
        replacement.id,
        replacement.type,
        getUpdateState(
          replacement.id,
          replacement.type,
        ).observe(updateSnapshot).state,
        notify: false,
      );
    }
    _generation++;
    for (final folder in folders) {
      counts[folder] = count(folder);
    }
    _hashedIds.remove((id, type.value));
    _hashedIds[(replacement.id, replacement.type.value)] = {
      ...targetFolders,
      ...folders,
    }.length;
    refreshUpdateIds();
    notifyListeners();
  }

  String folderToJson(String folder) {
    var res = _db.select("select * from ${quoteSqlIdentifier(folder)};");
    return jsonEncode({
      "info": "Generated by VeneraPlus",
      "name": folder,
      "folderId": getFolderId(folder),
      "comics": res.map((e) => FavoriteItem.fromRow(e).toJson()).toList(),
    });
  }

  void fromJson(String json) {
    var data = jsonDecode(json);
    var folder = data["name"];
    if (folder == null || folder is! String) {
      throw "Invalid data";
    }
    final rawFolderId = data["folderId"] as String?;
    var finalFolderId = rawFolderId;
    final base = favoriteFolderNameBase(folder);
    if (base != folder ||
        existsFolder(folder) ||
        isInternalFavoriteTable(folder)) {
      int i = 0;
      do {
        folder = '$base(${i++})';
      } while (existsFolder(folder) || isInternalFavoriteTable(folder));
    }
    if (finalFolderId != null && getFolderNameById(finalFolderId) != null) {
      finalFolderId = const Uuid().v4();
    }
    folder = createFolder(folder, false, finalFolderId);
    for (var comic in data["comics"]) {
      try {
        addComic(folder, FavoriteItem.fromJson(comic));
      } catch (e) {
        Log.error("Import Data", e.toString());
      }
    }
  }

  bool hasUpdateState(String id, ComicType type) =>
      _updateStates.containsKey((id, type.value));

  ComicUpdateState getUpdateState(String id, ComicType type) =>
      _updateStates[(id, type.value)] ?? ComicUpdateState.empty();

  int? getUpdateCheckTime(String id, ComicType type) =>
      _updateCheckTimes[(id, type.value)];

  void saveUpdateState(
    String id,
    ComicType type,
    ComicUpdateState state, {
    int? checkedAt,
    bool notify = true,
  }) {
    if (_isClosed) return;
    final key = (id, type.value);
    final previous = _updateStates[key];
    final changed = previous != state;
    if (changed) {
      _db.execute(
        'INSERT INTO comic_update_state (id, type, state, last_check_time) '
        'VALUES (?, ?, ?, ?) ON CONFLICT(id, type) DO UPDATE SET '
        'state = excluded.state, '
        'last_check_time = coalesce(excluded.last_check_time, last_check_time);',
        [id, type.value, jsonEncode(state.toJson()), checkedAt],
      );
      _updateStates[key] = state;
      if (state.hasNewUpdate) {
        _updatedIds.add(key);
      } else {
        _updatedIds.remove(key);
      }
    } else if (checkedAt != null) {
      _db.execute(
        'UPDATE comic_update_state SET last_check_time = ? '
        'WHERE id = ? AND type = ?;',
        [checkedAt, id, type.value],
      );
    }
    if (checkedAt != null) _updateCheckTimes[key] = checkedAt;
    if (changed && notify) notifyListeners();
  }

  void acknowledgeChapter(
    String id,
    ComicType type,
    ComicUpdateSnapshot snapshot, {
    required String chapterId,
    String? groupId,
    required bool isLastChapter,
  }) {
    if (_isClosed) return;
    saveUpdateState(
      id,
      type,
      getUpdateState(id, type).acknowledgeSnapshot(
        snapshot,
        chapterId: chapterId,
        groupId: groupId,
        isLastChapter: isLastChapter,
      ),
    );
  }

  Map<(String, int), ComicUpdateState> exportComicUpdateStates() =>
      Map.unmodifiable(_updateStates);

  bool mergeComicUpdateStates(
    Map<(String, int), ComicUpdateState> states, {
    bool notify = true,
  }) {
    if (_isClosed) return false;
    final changed = FavoriteSyncData.mergeComicUpdateStates(_db, states);
    if (changed) {
      _loadUpdateStates();
      if (notify) notifyListeners();
    }
    return changed;
  }

  FavoriteItemWithUpdateInfo _withUpdateInfo(FavoriteItem item) {
    final state = getUpdateState(item.id, item.type);
    return FavoriteItemWithUpdateInfo(
      item,
      state.updateTime,
      state.hasNewUpdate,
      getUpdateCheckTime(item.id, item.type),
    );
  }

  FavoriteItemWithUpdateInfo getComicWithUpdatesInfo(
    String folder,
    String id,
    ComicType type,
  ) {
    if (folder == localAllFolderLabel) {
      final match = find(id, type).firstOrNull;
      if (match == null) throw Exception('Comic not found');
      folder = match;
    }
    return _withUpdateInfo(getComic(folder, id, type));
  }

  int countUpdates(String folder) {
    if (folder == localAllFolderLabel) {
      return _updatedIds.where(_hashedIds.containsKey).length;
    }
    var count = 0;
    for (final row in _db.select(
      'SELECT id, type FROM ${quoteSqlIdentifier(folder)};',
    )) {
      if (_updatedIds.contains((row['id'] as String, row['type'] as int))) {
        count++;
      }
    }
    return count;
  }

  List<FavoriteItemWithUpdateInfo> getUpdates(String folder) =>
      getComicsWithUpdatesInfo(
        folder,
      ).where((comic) => comic.hasNewUpdate).toList();

  List<FavoriteItemWithUpdateInfo> getComicsWithUpdatesInfo(String folder) {
    if (folder == localAllFolderLabel) return getAllComicsWithUpdatesInfo();
    if (!existsFolder(folder)) return [];
    return getFolderComics(folder).map(_withUpdateInfo).toList();
  }

  Future<List<FavoriteItemWithUpdateInfo>> getComicsWithUpdatesInfoAsync(
    String folder,
  ) async {
    final generation = _generation;
    final items = folder == localAllFolderLabel
        ? await getAllComicsAsync()
        : await getFolderComicsAsync(folder);
    if (!isCurrentGeneration(generation)) return [];
    return items.map(_withUpdateInfo).toList();
  }

  void markAsRead(String id, ComicType type, {bool notify = true}) {
    if (_isClosed) return;
    saveUpdateState(
      id,
      type,
      getUpdateState(id, type).acknowledgeAll(),
      notify: notify,
    );
  }

  void notifyChanges() {
    if (_isClosed) return;
    notifyListeners();
  }

  String? getFolderId(String folderName) {
    if (_isClosed) return null;
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    final rows = _db.select(
      'SELECT folder_id FROM folder_metadata WHERE folder_name = ? COLLATE NOCASE;',
      [folderName],
    );
    return rows.isNotEmpty ? rows.first['folder_id'] as String : null;
  }

  String? getFolderNameById(String folderId) {
    if (_isClosed) return null;
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    final rows = _db.select(
      'SELECT folder_name FROM folder_metadata WHERE folder_id = ?;',
      [folderId],
    );
    return rows.isNotEmpty ? rows.first['folder_name'] as String : null;
  }

  String? getFolderLogicalName(String folderName) {
    if (_isClosed) return null;
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    final rows = _db.select(
      'SELECT logical_name FROM folder_metadata WHERE folder_name = ? COLLATE NOCASE;',
      [folderName],
    );
    return rows.isNotEmpty ? rows.first['logical_name'] as String? : null;
  }

  String? get readingFolderId {
    final current = readingFolder;
    if (current == null || current == localAllFolderLabel) return null;
    return getFolderId(current);
  }

  SyncRecords exportSyncRecords() {
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    return FavoriteSyncData.readSyncRecords(
      _db,
      readingFolderId: readingFolderId,
    );
  }

  void applySyncRecords(SyncRecords records) {
    FavoriteSyncData.ensureFolderMetadataTable(_db);
    final result = FavoriteSyncData.applyFavoriteSyncRecords(
      _db,
      records,
      currentReadingFolderId: readingFolderId,
    );

    if (result.readingFolderChanged) {
      appdata.settings['readingFolder'] = result.newReadingFolderName;
      appdata.saveData(false);
    }

    _loadUpdateStates();
    if (result.changed || result.readingFolderChanged) {
      _generation++;
      initCounts();
      refreshHashedIds();
      refreshUpdateIds();
      notifyListeners();
    }
  }
}
