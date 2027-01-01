part of 'remote_library_repository.dart';

enum _RemoteLibraryOperation {
  count,
  page,
  pageWithCount,
  availableTags,
  versions,
  all,
  find,
  replaceDirectoryIndex,
  replaceRootDirectoryIndex,
  addRootMembership,
  markRootFailure,
  rootFailures,
  upsertSnapshots,
  upsertSummaries,
  lastSuccessfulSync,
  hasDirectoryIndex,
  initializeRecoveredIndex,
  setLastSuccessfulSync,
  clear,
  directoryEntries,
  directoryEntriesBatch,
  cacheDirectoryEntries,
  cacheDirectoryEntriesBatch,
  invalidateDirectoryEntries,
  invalidateDirectorySubtrees,
  close,
}

class _RemoteLibraryWorkerError {
  const _RemoteLibraryWorkerError(this.message, this.stack);

  final String message;
  final String stack;
}

class _RemoteLibraryWorker {
  _RemoteLibraryWorker(
    this.dataPath,
    this._isolate,
    this._requests,
    this._replies,
    this._messages,
  );

  final String dataPath;
  final Isolate _isolate;
  final SendPort _requests;
  final ReceivePort _replies;
  final StreamIterator<Object?> _messages;
  bool exited = false;

  static Future<_RemoteLibraryWorker> start(String dataPath) async {
    final replies = ReceivePort();
    final messages = StreamIterator<Object?>(replies);
    Isolate? isolate;
    try {
      isolate = await Isolate.spawn(
        _runRemoteLibraryWorker,
        (dataPath, replies.sendPort),
        onError: replies.sendPort,
        onExit: replies.sendPort,
        debugName: 'remote-library-database',
      );
      final requests = await _receive(messages) as SendPort;
      return _RemoteLibraryWorker(
        dataPath,
        isolate,
        requests,
        replies,
        messages,
      );
    } catch (_) {
      isolate?.kill(priority: Isolate.immediate);
      await messages.cancel();
      replies.close();
      rethrow;
    }
  }

  static Future<Object?> _receive(StreamIterator<Object?> messages) async {
    if (!await messages.moveNext() || messages.current == null) {
      throw StateError('云端库数据库 worker 已退出');
    }
    final message = messages.current;
    if (message is _RemoteLibraryWorkerError) {
      Error.throwWithStackTrace(
        StateError(message.message),
        StackTrace.fromString(message.stack),
      );
    }
    // 未捕获的 isolate 错误由 Dart 以二元素列表发送。
    if (message is List) {
      Error.throwWithStackTrace(
        StateError(message[0] as String),
        StackTrace.fromString(message[1] as String),
      );
    }
    return message;
  }

  Future<Object?> request(
    _RemoteLibraryOperation operation,
    List<Object?> arguments,
  ) async {
    _requests.send((operation, arguments));
    try {
      final response = await _receive(_messages) as ({Object? value});
      return response.value;
    } catch (_) {
      if (_messages.current is! _RemoteLibraryWorkerError) exited = true;
      rethrow;
    }
  }

  Future<void> close() async {
    try {
      if (!exited) {
        await request(_RemoteLibraryOperation.close, const []);
        // 关闭响应发出时连接已释放，继续等待 isolate 真正退出。
        await _messages.moveNext();
      }
    } finally {
      exited = true;
      _isolate.kill(priority: Isolate.immediate);
      await _messages.cancel();
      _replies.close();
    }
  }
}

void _runRemoteLibraryWorker((String, SendPort) startup) async {
  final requests = ReceivePort();
  try {
    final database = _RemoteLibraryDatabase.open(startup.$1);
    try {
      startup.$2.send(requests.sendPort);
      await for (final message in requests) {
        final (operation, arguments) =
            message as (_RemoteLibraryOperation, List<Object?>);
        if (operation == _RemoteLibraryOperation.close) break;
        try {
          final value = database.handle(operation, arguments);
          startup.$2.send((value: value));
        } catch (error, stack) {
          startup.$2.send(_RemoteLibraryWorkerError('$error', '$stack'));
        }
      }
    } finally {
      database.db.close();
    }
    startup.$2.send((value: null));
  } catch (error, stack) {
    startup.$2.send(_RemoteLibraryWorkerError('$error', '$stack'));
  } finally {
    requests.close();
  }
}

class _RemoteLibraryDatabase {
  _RemoteLibraryDatabase(this.db);

  final Database db;

  static const _upsertDirectoryCacheSql = '''
    INSERT INTO remote_library_directory_cache VALUES (?, ?, ?, ?)
    ON CONFLICT(config_key, path) DO UPDATE SET
      entries_json = excluded.entries_json, fetched_at = excluded.fetched_at;
  ''';

  static _RemoteLibraryDatabase open(String dataPath) {
    final db = openSqliteDatabase('$dataPath/remote_library.db');
    try {
      final database = _RemoteLibraryDatabase(db);
      final legacyPath = '$dataPath/webdav_library.db';
      final hasLegacyFile =
          File(legacyPath).existsSync() &&
          !database._migrationCompleted('legacy_database');
      if (hasLegacyFile) {
        db.execute('ATTACH DATABASE ? AS legacy_library;', [legacyPath]);
      }
      try {
        database._transaction(() {
          database._createSchema();
          database._importLegacy('main', 'legacy_tables');
          if (hasLegacyFile) {
            database._importLegacy('legacy_library', 'legacy_database');
          }
          database._backfillSnapshotStates();
        });
      } finally {
        if (hasLegacyFile) db.execute('DETACH DATABASE legacy_library;');
      }
      return database;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  void _createSchema() {
    db.execute('''
      CREATE TABLE IF NOT EXISTS remote_library_comics (
        config_key TEXT NOT NULL,
        id TEXT NOT NULL,
        sort_index INTEGER NOT NULL,
        title TEXT NOT NULL,
        author TEXT NOT NULL,
        tags TEXT NOT NULL,
        cover TEXT NOT NULL,
        snapshot_json TEXT,
        snapshot_state_json TEXT,
        remote_etag TEXT,
        remote_modified_at INTEGER,
        updated_at INTEGER NOT NULL,
        discovered_at INTEGER NOT NULL DEFAULT 0,
        source_modified_at INTEGER,
        PRIMARY KEY (config_key, id)
      );
      CREATE TABLE IF NOT EXISTS remote_library_root_membership (
        config_key TEXT NOT NULL,
        root_path TEXT NOT NULL,
        comic_id TEXT NOT NULL,
        PRIMARY KEY (config_key, root_path, comic_id)
      );
      CREATE INDEX IF NOT EXISTS remote_library_root_membership_comic
        ON remote_library_root_membership(config_key, comic_id);
      CREATE TABLE IF NOT EXISTS remote_library_root_state (
        config_key TEXT NOT NULL,
        root_path TEXT NOT NULL,
        last_successful_sync INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        failed_directories_json TEXT,
        PRIMARY KEY (config_key, root_path)
      );
      CREATE INDEX IF NOT EXISTS remote_library_comics_page
        ON remote_library_comics(config_key, sort_index, id);
      CREATE TABLE IF NOT EXISTS remote_library_state (
        config_key TEXT PRIMARY KEY,
        last_successful_sync INTEGER NOT NULL DEFAULT 0,
        index_initialized INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS remote_library_migrations (
        name TEXT PRIMARY KEY
      );
      CREATE TABLE IF NOT EXISTS remote_library_directory_cache (
        config_key TEXT NOT NULL,
        path TEXT NOT NULL,
        entries_json TEXT NOT NULL,
        fetched_at INTEGER NOT NULL,
        PRIMARY KEY (config_key, path)
      );
    ''');
    if (!_columns(
      'main',
      'remote_library_root_state',
    ).contains('failed_directories_json')) {
      db.execute(
        'ALTER TABLE remote_library_root_state ADD COLUMN failed_directories_json TEXT;',
      );
    }
    final comicColumns = _columns('main', 'remote_library_comics');
    if (!comicColumns.contains('snapshot_state_json')) {
      db.execute(
        'ALTER TABLE remote_library_comics ADD COLUMN snapshot_state_json TEXT;',
      );
    }
    if (!comicColumns.contains('discovered_at')) {
      db.execute('''
        ALTER TABLE remote_library_comics
          ADD COLUMN discovered_at INTEGER NOT NULL DEFAULT 0;
        UPDATE remote_library_comics SET discovered_at = updated_at
          WHERE discovered_at = 0;
      ''');
    }
    if (!comicColumns.contains('source_modified_at')) {
      db.execute(
        'ALTER TABLE remote_library_comics ADD COLUMN source_modified_at INTEGER;',
      );
    }
    db.execute('''
      CREATE INDEX IF NOT EXISTS remote_library_comics_discovered
        ON remote_library_comics(config_key, discovered_at DESC, sort_index, id);
    ''');
    if (!_columns(
      'main',
      'remote_library_state',
    ).contains('index_initialized')) {
      db.execute('''
        ALTER TABLE remote_library_state
          ADD COLUMN index_initialized INTEGER NOT NULL DEFAULT 0;
      ''');
    }
  }

  Set<String> _columns(String schema, String table) => {
    for (final row in db.select('PRAGMA $schema.table_info($table);'))
      row['name'] as String,
  };

  bool _migrationCompleted(String name) {
    if (db.select('''
      SELECT 1 FROM sqlite_master
      WHERE type = 'table' AND name = 'remote_library_migrations';
    ''').isEmpty) {
      return false;
    }
    return db.select(
      'SELECT 1 FROM remote_library_migrations WHERE name = ?;',
      [name],
    ).isNotEmpty;
  }

  void _importLegacy(String schema, String migration) {
    if (_migrationCompleted(migration)) return;
    final tables = {
      for (final row in db.select(
        "SELECT name FROM $schema.sqlite_master WHERE type = 'table';",
      ))
        row['name'] as String,
    };
    // 新库内可能仍是旧表名，旧文件也可能已含新表名。两者均幂等合并。
    for (final prefix in [
      'webdav_library',
      if (schema != 'main') 'remote_library',
    ]) {
      if (tables.contains('${prefix}_comics')) {
        db.execute('''
          INSERT INTO remote_library_comics (
            config_key, id, sort_index, title, author, tags, cover,
            snapshot_json, remote_etag, remote_modified_at, updated_at, discovered_at
          )
          SELECT config_key, id, sort_index, title, author, tags, cover,
            snapshot_json, remote_etag, remote_modified_at, updated_at, updated_at
          FROM $schema.${prefix}_comics WHERE true
          ON CONFLICT(config_key, id) DO UPDATE SET
            sort_index = excluded.sort_index,
            title = excluded.title,
            author = excluded.author,
            tags = excluded.tags,
            cover = excluded.cover,
            snapshot_json = excluded.snapshot_json,
            snapshot_state_json = NULL,
            remote_etag = excluded.remote_etag,
            remote_modified_at = excluded.remote_modified_at,
            updated_at = excluded.updated_at,
            $_discoveryUpdates
          WHERE (excluded.snapshot_json IS NOT NULL
                 AND remote_library_comics.snapshot_json IS NULL)
             OR ((excluded.snapshot_json IS NULL) =
                 (remote_library_comics.snapshot_json IS NULL)
                 AND excluded.updated_at > remote_library_comics.updated_at);
        ''');
      }
      if (tables.contains('${prefix}_root_membership')) {
        db.execute('''
          INSERT OR IGNORE INTO remote_library_root_membership
          SELECT config_key, root_path, comic_id
          FROM $schema.${prefix}_root_membership;
        ''');
      }
      if (tables.contains('${prefix}_root_state')) {
        db.execute('''
          INSERT INTO remote_library_root_state
            (config_key, root_path, last_successful_sync, last_error)
          SELECT config_key, root_path, last_successful_sync, last_error
          FROM $schema.${prefix}_root_state WHERE true
          ON CONFLICT(config_key, root_path) DO UPDATE SET
            last_successful_sync = excluded.last_successful_sync,
            last_error = excluded.last_error,
            failed_directories_json = NULL
          WHERE excluded.last_successful_sync > remote_library_root_state.last_successful_sync;
        ''');
      }
      if (tables.contains('${prefix}_state')) {
        final hasIndexState = _columns(
          schema,
          '${prefix}_state',
        ).contains('index_initialized');
        db.execute('''
          INSERT INTO remote_library_state
          SELECT config_key, last_successful_sync,
            ${hasIndexState ? 'index_initialized' : '0'}
          FROM $schema.${prefix}_state WHERE true
          ON CONFLICT(config_key) DO UPDATE SET
            last_successful_sync = MAX(remote_library_state.last_successful_sync,
                                       excluded.last_successful_sync),
            index_initialized = MAX(remote_library_state.index_initialized,
                                    excluded.index_initialized);
        ''');
      }
    }
    // 标记与导入同事务提交。旧库保留，失败或中断时可重新导入。
    db.execute('INSERT INTO remote_library_migrations(name) VALUES (?);', [
      migration,
    ]);
  }

  static String? _snapshotState(Map<String, dynamic>? snapshot) =>
      snapshot == null
      ? null
      : jsonEncode({
          for (final key in const [
            'formatVersion',
            'metadataFilePresent',
            'metadataScrapeStatus',
            'metadataScraperVersion',
            'metadataScrapeRetryAt',
            'metadataScrapeAttemptedAt',
            'bangumiSubjectId',
            'chaptersInspected',
          ])
            if (snapshot.containsKey(key)) key: snapshot[key],
        });

  void _backfillSnapshotStates() {
    final update = db.prepare('''
      UPDATE remote_library_comics SET snapshot_state_json = ?
      WHERE config_key = ? AND id = ?;
    ''');
    try {
      // 先读取键，每次只解码一个旧快照，避免迁移时同时载入全部大 JSON。
      for (final row in db.select('''
        SELECT config_key, id FROM remote_library_comics
        WHERE snapshot_json IS NOT NULL AND snapshot_state_json IS NULL;
      ''')) {
        final snapshot = Map<String, dynamic>.from(
          jsonDecode(
                db
                        .select(
                          '''
            SELECT snapshot_json FROM remote_library_comics
            WHERE config_key = ? AND id = ?;
          ''',
                          [row['config_key'], row['id']],
                        )
                        .single['snapshot_json']
                    as String,
              )
              as Map,
        );
        update.execute([
          _snapshotState(snapshot),
          row['config_key'],
          row['id'],
        ]);
      }
    } finally {
      update.close();
    }
  }

  Object? handle(_RemoteLibraryOperation operation, List<Object?> arguments) {
    final configKey = arguments[0] as String;
    switch (operation) {
      case _RemoteLibraryOperation.count:
        return _count(_catalogFilter(configKey, arguments[1] as List<String>?));
      case _RemoteLibraryOperation.page:
        return _page(
          _catalogFilter(configKey, arguments[3] as List<String>?),
          page: arguments[1] as int,
          pageSize: arguments[2] as int,
          sort: arguments[4] as RemoteLibrarySort,
        );
      case _RemoteLibraryOperation.pageWithCount:
        final filter = _catalogFilter(
          configKey,
          arguments[3] as List<String>?,
          keyword: arguments[4] as String,
          tags: arguments[5] as List<String>,
        );
        return (
          count: _count(filter),
          rows: _page(
            filter,
            page: arguments[1] as int,
            pageSize: arguments[2] as int,
            sort: arguments[6] as RemoteLibrarySort,
          ),
        );
      case _RemoteLibraryOperation.availableTags:
        return _availableTags(
          _catalogFilter(configKey, arguments[1] as List<String>?),
        );
      case _RemoteLibraryOperation.versions:
        return versions(configKey, arguments[1] as List<String>?);
      case _RemoteLibraryOperation.all:
        return {
          for (final row in db.select(
            'SELECT * FROM remote_library_comics WHERE config_key = ?;',
            [configKey],
          ))
            row['id'] as String: _comic(row, fullSnapshot: true),
        };
      case _RemoteLibraryOperation.find:
        final rows = db.select(
          'SELECT * FROM remote_library_comics WHERE config_key = ? AND id = ?;',
          [configKey, arguments[1] as String],
        );
        return rows.isEmpty ? null : _comic(rows.single, fullSnapshot: true);
      case _RemoteLibraryOperation.replaceDirectoryIndex:
        replaceDirectoryIndex(
          configKey,
          arguments[1] as List<RemoteLibraryRemoteDirectory>,
        );
        return null;
      case _RemoteLibraryOperation.replaceRootDirectoryIndex:
        replaceRootDirectoryIndex(
          configKey,
          arguments[1] as RemoteLibraryRootIndex,
        );
        return null;
      case _RemoteLibraryOperation.addRootMembership:
        db.execute(
          '''
          INSERT OR IGNORE INTO remote_library_root_membership
            (config_key, root_path, comic_id) VALUES (?, ?, ?);
        ''',
          [configKey, arguments[1] as String, arguments[2] as String],
        );
        return null;
      case _RemoteLibraryOperation.markRootFailure:
        db.execute(
          '''
          INSERT INTO remote_library_root_state
            (config_key, root_path, last_successful_sync, last_error)
          VALUES (?, ?, 0, ?)
          ON CONFLICT(config_key, root_path) DO UPDATE SET
            last_error = excluded.last_error, failed_directories_json = NULL;
        ''',
          [configKey, arguments[1] as String, arguments[2] as String],
        );
        return null;
      case _RemoteLibraryOperation.rootFailures:
        return {
          for (final row in db.select(
            '''
            SELECT root_path, last_error, failed_directories_json FROM remote_library_root_state
            WHERE config_key = ? AND last_error IS NOT NULL;
          ''',
            [configKey],
          ))
            row['root_path'] as String: (
              message: row['last_error'] as String,
              directories: _decodeFailures(row['failed_directories_json']),
            ),
        };
      case _RemoteLibraryOperation.upsertSnapshots:
        upsertComics(configKey, arguments[1] as List<RemoteLibraryCachedComic>);
        return null;
      case _RemoteLibraryOperation.upsertSummaries:
        upsertComics(
          configKey,
          arguments[1] as List<RemoteLibraryCachedComic>,
          summariesOnly: true,
          rootPath: arguments[2] as String?,
        );
        return null;
      case _RemoteLibraryOperation.lastSuccessfulSync:
        final rows = db.select(
          'SELECT last_successful_sync FROM remote_library_state WHERE config_key = ?;',
          [configKey],
        );
        return rows.isEmpty ? 0 : rows.single['last_successful_sync'] as int;
      case _RemoteLibraryOperation.hasDirectoryIndex:
        return db
            .select(
              '''
          SELECT 1 FROM remote_library_state
          WHERE config_key = ? AND index_initialized = 1;
        ''',
              [configKey],
            )
            .isNotEmpty;
      case _RemoteLibraryOperation.initializeRecoveredIndex:
        final roots = arguments[1] as List<String>;
        final complete = db
            .select(
              '''
          SELECT root_path FROM remote_library_root_state
          WHERE config_key = ? AND last_error IS NULL AND last_successful_sync > 0;
          ''',
              [configKey],
            )
            .map((row) => row['root_path'] as String)
            .toSet();
        if (roots.isNotEmpty && complete.containsAll(roots)) {
          _markIndexInitialized(configKey);
        }
        return null;
      case _RemoteLibraryOperation.setLastSuccessfulSync:
        db.execute(
          '''
          INSERT INTO remote_library_state
            (config_key, last_successful_sync, index_initialized)
          VALUES (?, ?, 1)
          ON CONFLICT(config_key) DO UPDATE SET
            last_successful_sync = excluded.last_successful_sync,
            index_initialized = 1;
        ''',
          [configKey, arguments[1] as int],
        );
        return null;
      case _RemoteLibraryOperation.clear:
        _transaction(() {
          for (final table in [
            'comics',
            'state',
            'root_membership',
            'root_state',
            'directory_cache',
          ]) {
            db.execute(
              'DELETE FROM remote_library_$table WHERE config_key = ?;',
              [configKey],
            );
          }
        });
        return null;
      case _RemoteLibraryOperation.directoryEntries:
        final now = arguments[2] as int;
        final rows = db.select(
          '''
          SELECT entries_json FROM remote_library_directory_cache
          WHERE config_key = ? AND path = ? AND fetched_at <= ? AND fetched_at > ?;
        ''',
          [configKey, arguments[1] as String, now, now - (arguments[3] as int)],
        );
        if (rows.isEmpty) return null;
        return (jsonDecode(rows.single['entries_json'] as String) as List)
            .cast<Map<String, dynamic>>();
      case _RemoteLibraryOperation.directoryEntriesBatch:
        final paths = arguments[1] as List<String>;
        final now = arguments[2] as int?;
        final maxAge = arguments[3] as int?;
        return directoryEntriesBatch(
          configKey,
          paths,
          now: now,
          maxAge: maxAge,
        );
      case _RemoteLibraryOperation.cacheDirectoryEntries:
        db.execute(_upsertDirectoryCacheSql, [
          configKey,
          arguments[1] as String,
          jsonEncode(arguments[2]),
          arguments[3] as int,
        ]);
        return null;
      case _RemoteLibraryOperation.cacheDirectoryEntriesBatch:
        final items =
            arguments[1]
                as List<
                  ({
                    String path,
                    List<Map<String, dynamic>> entries,
                    int fetchedAt,
                  })
                >;
        _transaction(() {
          final upsert = db.prepare(_upsertDirectoryCacheSql);
          try {
            for (final item in items) {
              upsert.execute([
                configKey,
                item.path,
                jsonEncode(item.entries),
                item.fetchedAt,
              ]);
            }
          } finally {
            upsert.close();
          }
        });
        return null;
      case _RemoteLibraryOperation.invalidateDirectoryEntries:
        db.execute(
          'DELETE FROM remote_library_directory_cache WHERE config_key = ? AND path = ?;',
          [configKey, arguments[1] as String],
        );
        return null;
      case _RemoteLibraryOperation.invalidateDirectorySubtrees:
        final paths = arguments[1] as List<String>;
        _transaction(() {
          final remove = db.prepare('''
            DELETE FROM remote_library_directory_cache
            WHERE config_key = ? AND path >= ? AND path < ?;
          ''');
          try {
            for (final path in paths) {
              // 末尾的斜杠与 ASCII 的 0 相邻，这个范围精确匹配目录及其子树。
              remove.execute([
                configKey,
                path,
                '${path.substring(0, path.length - 1)}0',
              ]);
            }
          } finally {
            remove.close();
          }
        });
        return null;
      case _RemoteLibraryOperation.close:
        throw StateError('关闭请求应由 worker 处理');
    }
  }

  Map<String, List<Map<String, dynamic>>> directoryEntriesBatch(
    String configKey,
    List<String> paths, {
    required int? now,
    required int? maxAge,
  }) {
    final result = <String, List<Map<String, dynamic>>>{};
    final filterByAge = now != null && maxAge != null;
    const pageSize = 200;
    for (var start = 0; start < paths.length; start += pageSize) {
      final end = start + pageSize;
      final batch = paths.sublist(
        start,
        end < paths.length ? end : paths.length,
      );
      final rows = db.select(
        '''
        SELECT path, entries_json FROM remote_library_directory_cache
        WHERE config_key = ? AND path IN (${List.filled(batch.length, '?').join(', ')})
        ${filterByAge ? 'AND fetched_at <= ? AND fetched_at > ?' : ''};
      ''',
        [
          configKey,
          ...batch,
          if (filterByAge) ...[now, now - maxAge],
        ],
      );
      for (final row in rows) {
        result[row['path']
            as String] = (jsonDecode(row['entries_json'] as String) as List)
            .cast<Map<String, dynamic>>();
      }
    }
    return result;
  }

  // EXISTS 避免重叠根产生重复行，也避免 DISTINCT 将大快照带入临时排序。
  String _rootFilter(String configKey, List<String>? roots) {
    final hasRoots =
        roots != null ||
        db
            .select(
              '''
      SELECT 1 FROM remote_library_root_state WHERE config_key = ?
      UNION ALL
      SELECT 1 FROM remote_library_root_membership WHERE config_key = ?
      LIMIT 1;
    ''',
              [configKey, configKey],
            )
            .isNotEmpty;
    if (!hasRoots) return '';
    if (roots != null && roots.isEmpty) return ' AND 0';
    return ''' AND EXISTS (
      SELECT 1 FROM remote_library_root_membership m
      WHERE m.config_key = c.config_key AND m.comic_id = c.id
      ${roots == null ? '' : 'AND m.root_path IN (${List.filled(roots.length, '?').join(', ')})'}
    )''';
  }

  ({String sql, List<Object?> parameters}) _catalogFilter(
    String configKey,
    List<String>? roots, {
    String keyword = '',
    List<String> tags = const [],
  }) {
    final search = librarySearchFilter(
      titleColumn: 'c.title',
      authorColumn: 'c.author',
      tagsColumn: 'c.tags',
      keyword: keyword,
      tags: tags,
    );
    return (
      sql:
          'WHERE c.config_key = ?${_rootFilter(configKey, roots)}${search.sql}',
      parameters: [configKey, ...?roots, ...search.parameters],
    );
  }

  int _count(({String sql, List<Object?> parameters}) filter) {
    return db.select('''
      SELECT COUNT(*) AS count FROM remote_library_comics c
      ${filter.sql};
    ''', filter.parameters).single['count']
        as int;
  }

  List<RemoteLibraryCachedComic> _page(
    ({String sql, List<Object?> parameters}) filter, {
    required int page,
    required int pageSize,
    required RemoteLibrarySort sort,
  }) {
    final order = switch (sort) {
      RemoteLibrarySort.name => 'c.sort_index, c.id',
      RemoteLibrarySort.recentlyAdded =>
        'c.discovered_at DESC, c.sort_index ASC, c.id ASC',
      RemoteLibrarySort.recentlyModified =>
        'COALESCE(c.source_modified_at, c.discovered_at) DESC, c.sort_index ASC, c.id ASC',
    };
    return db
        .select(
          '''
      SELECT c.id, c.sort_index, c.title, c.author, c.tags, c.cover,
        c.remote_etag, c.remote_modified_at, c.snapshot_state_json, c.source_modified_at
      FROM remote_library_comics c
      ${filter.sql}
      ORDER BY $order LIMIT ? OFFSET ?;
    ''',
          [...filter.parameters, pageSize, (page - 1) * pageSize],
        )
        .map((row) => _comic(row))
        .toList();
  }

  List<String> _availableTags(
    ({String sql, List<Object?> parameters}) filter,
  ) => [
    for (final row in db.select('''
      SELECT MIN(tag) AS tag
      FROM (
        SELECT ${libraryTagSql('t.value')} AS tag
        FROM remote_library_comics c JOIN json_each(c.tags) t
        ${filter.sql}
      )
      WHERE tag IS NOT NULL AND tag != ''
      GROUP BY lower(tag)
      ORDER BY tag COLLATE NOCASE, tag;
    ''', filter.parameters))
      row['tag'] as String,
  ];

  Map<String, RemoteLibraryCachedComic> versions(
    String configKey,
    List<String>? roots,
  ) {
    final versions = <String, RemoteLibraryCachedComic>{};
    for (final row in db.select(
      '''
      SELECT c.id, c.sort_index, c.remote_etag, c.remote_modified_at,
        c.snapshot_state_json, c.source_modified_at
      FROM remote_library_comics c
      WHERE c.config_key = ?${roots == null ? '' : _rootFilter(configKey, roots)};
    ''',
      [configKey, ...?roots],
    )) {
      final id = row['id'] as String;
      try {
        versions[id] = _comic(row, versionOnly: true);
      } catch (error, stackTrace) {
        Log.error('Remote Library cached summary', '$id: $error', stackTrace);
      }
    }
    return versions;
  }

  RemoteLibraryCachedComic _comic(
    Row row, {
    bool fullSnapshot = false,
    bool versionOnly = false,
  }) {
    final snapshotText =
        row[fullSnapshot ? 'snapshot_json' : 'snapshot_state_json'] as String?;
    final tags = versionOnly ? const [] : jsonDecode(row['tags'] as String);
    return RemoteLibraryCachedComic(
      id: row['id'] as String,
      sortIndex: row['sort_index'] as int,
      title: versionOnly ? row['id'] as String : row['title'] as String,
      author: versionOnly ? '' : row['author'] as String,
      tags: tags is List ? tags.whereType<String>().toList() : const [],
      cover: versionOnly ? '' : row['cover'] as String,
      snapshot: snapshotText == null
          ? null
          : Map<String, dynamic>.from(jsonDecode(snapshotText) as Map),
      remoteETag: row['remote_etag'] as String?,
      remoteModifiedAt: row['remote_modified_at'] as int?,
      sourceModifiedAt: row['source_modified_at'] as int?,
    );
  }

  static const _discoveryUpdates = '''
    discovered_at = CASE WHEN remote_library_comics.discovered_at > 0
      THEN remote_library_comics.discovered_at ELSE excluded.discovered_at END,
    source_modified_at = COALESCE(excluded.source_modified_at, remote_library_comics.source_modified_at)
  ''';

  static const _discoveryChanged = '''
    remote_library_comics.discovered_at <= 0 OR (excluded.source_modified_at IS NOT NULL
      AND remote_library_comics.source_modified_at IS NOT excluded.source_modified_at)
  ''';

  static const _directoryUpsert =
      '''
    INSERT INTO remote_library_comics (
      config_key, id, sort_index, title, author, tags, cover,
      remote_etag, remote_modified_at, updated_at, discovered_at, source_modified_at
    ) VALUES (?, ?, ?, ?, '', '[]', '', ?, ?, ?, ?, ?)
    ON CONFLICT(config_key, id) DO UPDATE SET $_discoveryUpdates, sort_index = excluded.sort_index
    WHERE remote_library_comics.sort_index != excluded.sort_index OR $_discoveryChanged;
  ''';

  void replaceDirectoryIndex(
    String configKey,
    List<RemoteLibraryRemoteDirectory> directories,
  ) {
    _transaction(() {
      final ids = directories.map((directory) => directory.id).toSet();
      final remove = db.prepare(
        'DELETE FROM remote_library_comics WHERE config_key = ? AND id = ?;',
      );
      try {
        for (final row in db.select(
          'SELECT id FROM remote_library_comics WHERE config_key = ?;',
          [configKey],
        )) {
          if (!ids.contains(row['id'])) remove.execute([configKey, row['id']]);
        }
      } finally {
        remove.close();
      }
      _upsertDirectories(configKey, directories);
      _markIndexInitialized(configKey);
    });
  }

  void _markIndexInitialized(String configKey) {
    db.execute(
      '''
        INSERT INTO remote_library_state
          (config_key, last_successful_sync, index_initialized)
        VALUES (?, 0, 1)
        ON CONFLICT(config_key) DO UPDATE SET index_initialized = 1;
      ''',
      [configKey],
    );
  }

  void _upsertDirectories(
    String configKey,
    List<RemoteLibraryRemoteDirectory> directories,
  ) {
    final insert = db.prepare(_directoryUpsert);
    final now = DateTime.now().millisecondsSinceEpoch;
    try {
      for (final directory in directories) {
        insert.execute([
          configKey,
          directory.id,
          directory.sortIndex,
          directory.id,
          directory.eTag,
          directory.modifiedAt,
          now,
          now,
          directory.sourceModifiedAt,
        ]);
      }
    } finally {
      insert.close();
    }
  }

  Map<String, String> _decodeFailures(Object? encoded) {
    if (encoded is! String) return {};
    try {
      final value = jsonDecode(encoded);
      if (value is Map) {
        return {
          for (final entry in value.entries)
            if (entry.key is String && entry.value is String)
              entry.key as String: entry.value as String,
        };
      }
    } on FormatException {
      // 子目录详情损坏时仍保留根目录错误，按整根失败处理。
    }
    return {};
  }

  void replaceRootDirectoryIndex(
    String configKey,
    RemoteLibraryRootIndex index,
  ) {
    _transaction(() {
      final existing = {
        for (final row in db.select(
          '''
          SELECT comic_id FROM remote_library_root_membership
          WHERE config_key = ? AND root_path = ?;
        ''',
          [configKey, index.rootPath],
        ))
          row['comic_id'] as String,
      };
      final ids = index.directories.map((directory) => directory.id).toSet()
        ..addAll(index.preserveIds.where(existing.contains));
      _upsertDirectories(configKey, index.directories);
      final remove = db.prepare('''
        DELETE FROM remote_library_root_membership
        WHERE config_key = ? AND root_path = ? AND comic_id = ?;
      ''');
      PreparedStatement? insert;
      try {
        insert = db.prepare('''
          INSERT INTO remote_library_root_membership
            (config_key, root_path, comic_id) VALUES (?, ?, ?);
        ''');
        for (final id in existing.difference(ids)) {
          remove.execute([configKey, index.rootPath, id]);
        }
        for (final id in ids.difference(existing)) {
          insert.execute([configKey, index.rootPath, id]);
        }
      } finally {
        remove.close();
        insert?.close();
      }
      final failures = index.failedDirectories;
      db.execute(
        '''
        INSERT INTO remote_library_root_state
          (config_key, root_path, last_successful_sync, last_error, failed_directories_json)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(config_key, root_path) DO UPDATE SET
          last_successful_sync = CASE WHEN excluded.last_error IS NULL
            THEN excluded.last_successful_sync ELSE remote_library_root_state.last_successful_sync END,
          last_error = excluded.last_error,
          failed_directories_json = excluded.failed_directories_json;
      ''',
        [
          configKey,
          index.rootPath,
          failures.isEmpty ? DateTime.now().millisecondsSinceEpoch : 0,
          failures.values.firstOrNull,
          failures.isEmpty ? null : jsonEncode(failures),
        ],
      );
    });
  }

  void upsertComics(
    String configKey,
    List<RemoteLibraryCachedComic> comics, {
    bool summariesOnly = false,
    String? rootPath,
  }) {
    _transaction(() {
      final updates = summariesOnly
          ? '''
          sort_index = excluded.sort_index,
          title = CASE WHEN remote_library_comics.snapshot_json IS NULL
            THEN excluded.title ELSE remote_library_comics.title END,
          author = CASE WHEN remote_library_comics.snapshot_json IS NULL
            THEN excluded.author ELSE remote_library_comics.author END,
          tags = CASE WHEN remote_library_comics.snapshot_json IS NULL
            THEN excluded.tags ELSE remote_library_comics.tags END,
          cover = CASE WHEN remote_library_comics.snapshot_json IS NULL
            THEN excluded.cover ELSE remote_library_comics.cover END,
          remote_etag = CASE WHEN remote_library_comics.snapshot_json IS NULL
            THEN excluded.remote_etag ELSE remote_library_comics.remote_etag END,
          remote_modified_at = CASE WHEN remote_library_comics.snapshot_json IS NULL
            THEN excluded.remote_modified_at ELSE remote_library_comics.remote_modified_at END,
          updated_at = CASE WHEN remote_library_comics.snapshot_json IS NULL
            THEN excluded.updated_at ELSE remote_library_comics.updated_at END
          WHERE remote_library_comics.sort_index IS NOT excluded.sort_index
            OR $_discoveryChanged
            OR (remote_library_comics.snapshot_json IS NULL AND (
              remote_library_comics.title IS NOT excluded.title
              OR remote_library_comics.author IS NOT excluded.author
              OR remote_library_comics.tags IS NOT excluded.tags
              OR remote_library_comics.cover IS NOT excluded.cover
              OR remote_library_comics.remote_etag IS NOT excluded.remote_etag
              OR remote_library_comics.remote_modified_at IS NOT excluded.remote_modified_at
            ))
          '''
          : '''
          sort_index = excluded.sort_index,
          title = excluded.title,
          author = excluded.author,
          tags = excluded.tags,
          cover = excluded.cover,
          snapshot_json = excluded.snapshot_json,
          snapshot_state_json = excluded.snapshot_state_json,
          remote_etag = excluded.remote_etag,
          remote_modified_at = excluded.remote_modified_at,
          updated_at = excluded.updated_at
          ''';
      final upsert = db.prepare('''
        INSERT INTO remote_library_comics (
          config_key, id, sort_index, title, author, tags, cover,
          snapshot_json, snapshot_state_json, remote_etag, remote_modified_at,
          updated_at, discovered_at, source_modified_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(config_key, id) DO UPDATE SET $_discoveryUpdates, $updates;
      ''');
      PreparedStatement? membership;
      try {
        if (rootPath != null) {
          membership = db.prepare('''
            INSERT OR IGNORE INTO remote_library_root_membership
              (config_key, root_path, comic_id) VALUES (?, ?, ?);
          ''');
        }
        final now = DateTime.now().millisecondsSinceEpoch;
        for (final comic in comics) {
          final snapshot = summariesOnly ? null : comic.snapshot;
          upsert.execute([
            configKey,
            comic.id,
            comic.sortIndex,
            comic.title,
            comic.author,
            jsonEncode(comic.tags),
            comic.cover,
            snapshot == null ? null : jsonEncode(snapshot),
            _snapshotState(snapshot),
            comic.remoteETag,
            comic.remoteModifiedAt,
            now,
            now,
            comic.sourceModifiedAt,
          ]);
          membership?.execute([configKey, rootPath, comic.id]);
        }
      } finally {
        upsert.close();
        membership?.close();
      }
    });
  }

  void _transaction(void Function() action) {
    db.execute('BEGIN IMMEDIATE;');
    try {
      action();
      db.execute('COMMIT;');
    } catch (_) {
      db.execute('ROLLBACK;');
      rethrow;
    }
  }
}
