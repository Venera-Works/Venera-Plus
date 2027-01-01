import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/appdata_sync_policy.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/local_comics/import_export/import_export.dart';
import 'package:venera_plus/features/local_comics/local_storage_guard.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/network/webdav.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'package:webdav_client/webdav_client.dart' hide File;
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:venera_plus/foundation/log_redaction.dart';
import 'comic_archive_batch.dart';

/// WebDAV archive backup configuration for local comic CBZ files.
class BackupConfig {
  BackupConfig({
    required String url,
    required String user,
    required String pass,
    required String remotePath,
    this.location,
  }) : endpoint = WebDavEndpoint(url: url, user: user, password: pass),
       remotePath = normalizeWebDavDirectoryPath(
         remotePath,
         fallback: '/venera_backup/',
       );

  final WebDavEndpoint endpoint;
  final String remotePath;
  final RemoteLocation? location;
  late final _account = location == null
      ? null
      : RemoteStorageAccounts.instance.account(location!.accountId);
  late final _openListBinding = _bindingFor(_account);
  late final _targetFingerprint = _fingerprintFor(_account, _openListBinding);

  String get url => endpoint.url;

  String get user => endpoint.user;

  String get pass => endpoint.password;

  bool get isValid => location != null || endpoint.isValid;

  String get targetIdentity => location == null
      ? '${endpoint.url}|${endpoint.user}|$remotePath'
      : '${location!.accountId}|${location!.directory}';

  static OpenListBinding? _bindingFor(StorageAccount? account) =>
      account?.backend == StorageBackend.openlist
      ? RemoteStorageAccounts.instance.openListBinding(account!.id)
      : null;

  String _fingerprintFor(StorageAccount? account, OpenListBinding? binding) =>
      sha256
          .convert(
            utf8.encode(
              jsonEncode([
                remotePath,
                if (location == null) ...[
                  url,
                  user,
                  pass,
                ] else ...[
                  location!.accountId,
                  account?.backend.name,
                  account?.driver,
                  // 仅使用 OpenList 换绑版本，内核轮换令牌时版本不变。
                  binding?.version,
                  if (account?.backend == StorageBackend.webdav)
                    account!.authorization,
                ],
              ]),
            ),
          )
          .toString();

  static BackupConfig fromSettings() {
    final location = remoteLocation;
    final config = appdata.settings['backupWebdav'];
    final path = appdata.settings['backupWebdavPath'];
    if (config is List && config.whereType<String>().length == 3) {
      final values = config.whereType<String>().toList();
      return BackupConfig(
        url: values[0].trim(),
        user: values[1].trim(),
        pass: values[2].trim(),
        remotePath:
            location?.directory ?? (path is String ? path : '/venera_backup/'),
        location: location,
      );
    }
    return BackupConfig(
      url: '',
      user: '',
      pass: '',
      remotePath:
          location?.directory ?? (path is String ? path : '/venera_backup/'),
      location: location,
    );
  }

  static RemoteLocation? get remoteLocation =>
      parseAppDataRemoteLocation(appdata.settings['backupRemoteLocation']);

  static Future<void> saveToSettings(BackupConfig config) async {
    appdata.settings['backupRemoteLocation'] = config.location?.toJson();
    if (config.location != null ||
        (!config.isValid && config.user.isEmpty && config.pass.isEmpty)) {
      appdata.settings['backupWebdav'] = const [];
    } else {
      appdata.settings['backupWebdav'] = [
        config.url.trim(),
        config.user.trim(),
        config.pass.trim(),
      ];
    }
    appdata.settings['backupWebdavPath'] = config.remotePath;
    await appdata.saveData();
  }

  String remoteFilePath(String fileName, {String? directory}) {
    final path = directory ?? location?.directory ?? remotePath;
    return '${normalizeRemoteDirectory(path)}$fileName';
  }
}

/// 远端归档条目，旧版平铺文件没有独立目录。
class BackupFile {
  const BackupFile({
    required this.name,
    required this.size,
    required this.modified,
    this.directory,
    this.targetIdentity,
    String? targetFingerprint,
    String? eTag,
  }) : _targetFingerprint = targetFingerprint,
       _eTag = eTag;

  final String name;
  final int size;
  final DateTime modified;
  final String? directory;
  final String? targetIdentity;
  final String? _targetFingerprint;
  final String? _eTag;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackupFile &&
          runtimeType == other.runtimeType &&
          name == other.name &&
          size == other.size &&
          modified == other.modified &&
          directory == other.directory &&
          targetIdentity == other.targetIdentity &&
          _targetFingerprint == other._targetFingerprint &&
          _eTag == other._eTag;

  @override
  int get hashCode => Object.hash(
    name,
    size,
    modified,
    directory,
    targetIdentity,
    _targetFingerprint,
    _eTag,
  );
}

/// Abstraction over WebDAV operations to keep backup logic testable.
abstract class ComicBackupWebDavOps {
  Future<void> test(BackupConfig config);

  Future<List<RemoteEntry>> list(BackupConfig config, String directory);

  Future<void> ensureDirectory(BackupConfig config, String directory);

  Future<void> uploadFile(
    BackupConfig config,
    String localPath,
    String remotePath,
  );

  Future<void> downloadFile(
    BackupConfig config,
    String remotePath,
    String localPath,
  );

  Future<void> deleteFile(BackupConfig config, String remotePath);
}

class _WebDavComicBackupOps implements ComicBackupWebDavOps {
  Client _client(BackupConfig config) {
    return config.endpoint.createClient();
  }

  @override
  Future<void> test(BackupConfig config) async {
    await _client(config).readDir(config.remotePath);
  }

  @override
  Future<List<RemoteEntry>> list(BackupConfig config, String directory) async {
    final entries = await _client(config).readDir(directory);
    return entries
        .where((entry) => entry.name != null)
        .map(
          (entry) => RemoteEntry(
            name: entry.name!,
            path: '$directory${entry.name!}',
            isDirectory: entry.isDir == true,
            size: entry.size,
            modifiedAt: entry.mTime?.millisecondsSinceEpoch,
            eTag: entry.eTag?.isEmpty == true ? null : entry.eTag,
          ),
        )
        .toList();
  }

  @override
  Future<void> ensureDirectory(BackupConfig config, String directory) async {
    await _client(config).mkdirAll(directory);
  }

  @override
  Future<void> uploadFile(
    BackupConfig config,
    String localPath,
    String remotePath,
  ) async {
    final client = _client(config);
    client.c.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'PUT') options.headers['If-None-Match'] = '*';
          handler.next(options);
        },
      ),
    );
    await client.writeFromFile(localPath, remotePath);
  }

  @override
  Future<void> downloadFile(
    BackupConfig config,
    String remotePath,
    String localPath,
  ) async {
    await _client(config).read2File(remotePath, localPath);
  }

  @override
  Future<void> deleteFile(BackupConfig config, String remotePath) async {
    await _client(config).remove(remotePath);
  }
}

class _RemoteComicBackupOps implements ComicBackupWebDavOps {
  static final _active = <RemoteFileStore>{};

  static Future<void> cancelActive() =>
      Future.wait(_active.map((store) => store.cancelAll()));

  Future<T> _run<T>(
    BackupConfig config,
    Future<T> Function(RemoteFileStore store) action, {
    bool createOnly = false,
  }) async {
    final accounts = RemoteStorageAccounts.instance;
    final id = config.location!.accountId;
    final account = config._account;
    final current = accounts.account(id);
    final binding = BackupConfig._bindingFor(current);
    if (binding?.changing == true ||
        config._targetFingerprint != config._fingerprintFor(current, binding)) {
      throw ComicBackupManager._targetChanged;
    }
    if (binding?.retry == true) {
      throw const ArchiveTransferFailure(
        'Cloud account change could not be confirmed. '
        'Save the account again, then refresh the archive list.',
        retryAllowed: false,
      );
    }
    final webdav = createOnly && account?.backend == StorageBackend.webdav
        ? WebDavFileStore(account!)
        : null;
    final store = webdav ?? accounts.storeFor(id);
    void cancelOnRebind() {
      if (accounts.openListBinding(id) == binding) return;
      accounts.openListBindingChanges.removeListener(cancelOnRebind);
      unawaited(
        store.cancelAll().catchError((Object _) {
          Log.warning('Comic archive', '取消换绑账号上的归档请求失败');
        }),
      );
    }

    if (binding != null) {
      accounts.openListBindingChanges.addListener(cancelOnRebind);
    }
    _active.add(store);
    try {
      return await action(store);
    } finally {
      _active.remove(store);
      if (binding != null) {
        accounts.openListBindingChanges.removeListener(cancelOnRebind);
      }
      if (webdav == null) {
        accounts.release(store);
      } else {
        webdav.close();
      }
    }
  }

  @override
  Future<void> test(BackupConfig config) =>
      _run(config, (store) => store.list(config.remotePath));

  @override
  Future<List<RemoteEntry>> list(BackupConfig config, String directory) =>
      _run(config, (store) => store.list(directory, refresh: true));

  @override
  Future<void> ensureDirectory(BackupConfig config, String directory) =>
      _run(config, (store) => store.mkdir(directory));

  @override
  Future<void> uploadFile(
    BackupConfig config,
    String localPath,
    String remotePath,
  ) => _run(
    config,
    (store) => store is WebDavFileStore
        ? store.uploadCreateOnly(localPath, remotePath)
        : store.upload(localPath, remotePath),
    createOnly: true,
  );

  @override
  Future<void> downloadFile(
    BackupConfig config,
    String remotePath,
    String localPath,
  ) => _run(config, (store) => store.download(remotePath, localPath));

  @override
  Future<void> deleteFile(BackupConfig config, String remotePath) =>
      _run(config, (store) => store.delete(remotePath));
}

/// Aggregate result for backup and restore operations.
class BackupResult {
  const BackupResult({
    required this.success,
    required this.skipped,
    required this.failed,
    this.errors = const [],
    this.archiveListOutdated = false,
  });

  final int success;
  final int skipped;
  final int failed;
  final List<String> errors;
  final bool archiveListOutdated;

  factory BackupResult.fromBatch(ComicArchiveBatch batch) => BackupResult(
    success: batch.count(ArchiveItemState.success),
    skipped: batch.count(ArchiveItemState.skipped),
    failed: batch.count(ArchiveItemState.failed),
    archiveListOutdated: batch.items.any(
      (item) => identical(item.error, ComicBackupManager._archiveChanged),
    ),
    errors: [
      for (final item in batch.items)
        if (item.error != null)
          '${item.title}: ${batch.errorText(item.error!)}',
    ],
  );
}

typedef _ArchiveListKey = ({String target, ComicBackupWebDavOps operations});

/// Manager for WebDAV comic archive backup and restore operations.
class ComicBackupManager {
  const ComicBackupManager._();

  static const _metadataSuffix = '.metadata.json';
  static final _backupDirectoryPattern = RegExp(
    r'_\d{4}-\d{2}-\d{2}_[0-9a-f]{16}$',
    caseSensitive: false,
  );
  static const _uploadConflict = ArchiveTransferFailure(
    'Remote archive conflicts with this transfer. No file was overwritten.',
  );
  static const _targetChanged = ArchiveTransferFailure(
    'Backup target changed. Refresh the archive list.',
    retryAllowed: false,
  );
  static const _archiveChanged = ArchiveTransferFailure(
    'Remote original file changed',
    retryAllowed: false,
  );
  static const _archiveListTtl = Duration(minutes: 2);
  static ({_ArchiveListKey key, Stopwatch age, List<BackupFile> files})?
  _cachedList;
  static ({
    _ArchiveListKey key,
    Object id,
    Future<Res<List<BackupFile>>> result,
  })?
  _pendingList;

  static ComicBackupWebDavOps ops = _WebDavComicBackupOps();
  static final ComicBackupWebDavOps _remoteOps = _RemoteComicBackupOps();

  static ComicBackupWebDavOps _opsFor(BackupConfig config) =>
      config.location == null ? ops : _remoteOps;

  static void resetOps() {
    ops = _WebDavComicBackupOps();
    _invalidateArchiveList();
  }

  static Future<void> Function(LocalComic comic, String outputPath)?
  exportComic;

  static Future<LocalComic> Function(String filePath)? importComic;

  static Future<void> Function(LocalComic comic)? registerImportedComic;

  static BackupConfig get config => BackupConfig.fromSettings();
  static final _taskEpoch = ValueNotifier(0);

  static Listenable get archiveTaskChanges => _taskEpoch;
  static String get archiveListTarget => _archiveListTarget(config);
  static bool get archiveTargetChanging =>
      config._openListBinding?.changing == true;

  static String _archiveListTarget(BackupConfig config) =>
      '${_taskEpoch.value}:${config._targetFingerprint}';

  static void _invalidateArchiveList([String? target]) {
    if (target == null || _cachedList?.key.target == target) _cachedList = null;
    if (target == null || _pendingList?.key.target == target) {
      _pendingList = null;
    }
  }

  static Future<void> cancelActiveTasks() async {
    _invalidateArchiveList();
    final cancellation = _RemoteComicBackupOps.cancelActive();
    _taskEpoch.value++;
    await cancellation;
  }

  static Future<Res<bool>> testConnection(BackupConfig config) async {
    if (!config.isValid) {
      return const Res.error('Invalid WebDAV archive configuration');
    }
    try {
      await _opsFor(config).test(config);
      return const Res(true);
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  static Future<Res<List<BackupFile>>> listBackups() => _listBackups(config);

  /// 仅归档页面复用完整列表，直接调用 listBackups 始终读取远端。
  static Future<Res<List<BackupFile>>> listBackupsForPage({
    bool refresh = false,
  }) async {
    final settings = config;
    // OpenList 由原生内核维护账号状态，继续实时读取。
    if (settings._account?.backend == StorageBackend.openlist) {
      return _listBackups(settings);
    }
    final key = (
      target: _archiveListTarget(settings),
      operations: _opsFor(settings),
    );
    if (!refresh) {
      final pending = _pendingList;
      if (pending != null && pending.key == key) return pending.result;
      final cached = _cachedList;
      if (cached != null &&
          cached.key == key &&
          cached.age.elapsed < _archiveListTtl) {
        return Res(cached.files);
      }
    }

    _cachedList = null;
    final id = Object();
    final result = () async {
      final result = await _listBackups(
        settings,
        isCurrent: () => _pendingList?.id == id,
      );
      final isPending = _pendingList?.id == id;
      if (isPending) _pendingList = null;
      final current = config;
      if (key !=
          (target: _archiveListTarget(current), operations: _opsFor(current))) {
        return Res<List<BackupFile>>.error(_targetChanged.message);
      }
      // 期间若有远程修改或另一次刷新，等待当前目标的新结果。
      if (!isPending) return listBackupsForPage();
      if (result.success) {
        final files = List<BackupFile>.unmodifiable(result.data);
        _cachedList = (key: key, age: Stopwatch()..start(), files: files);
        return Res(files);
      }
      return result;
    }();
    _pendingList = (key: key, id: id, result: result);
    return result;
  }

  static Future<Res<List<BackupFile>>> _listBackups(
    BackupConfig config, {
    bool Function()? isCurrent,
  }) async {
    if (!config.isValid) {
      return const Res.error('Invalid WebDAV archive configuration');
    }
    try {
      final target = _archiveListTarget(config);
      final fingerprint = config._targetFingerprint;
      final operations = _opsFor(config);
      final files = <BackupFile>[];
      void addArchive(RemoteEntry entry, {String? directory}) {
        files.add(
          BackupFile(
            name: entry.name,
            size: entry.size ?? 0,
            modified: DateTime.fromMillisecondsSinceEpoch(
              entry.modifiedAt ?? 0,
            ),
            directory: directory,
            targetIdentity: config.targetIdentity,
            targetFingerprint: fingerprint,
            eTag: entry.eTag,
          ),
        );
      }

      final directories = <RemoteEntry>[];
      for (final entry in await operations.list(config, config.remotePath)) {
        if (!_isFileName(entry.name)) continue;
        if (!entry.isDirectory) {
          if (comicFileExtension(entry.name) == 'cbz') addArchive(entry);
        } else if (_backupDirectoryPattern.hasMatch(entry.name)) {
          directories.add(entry);
        }
      }
      final account = config._account;
      final scheduler = account?.backend == StorageBackend.webdav
          ? RemoteStorageAccounts.instance.readSchedulerFor(account!)
          : null;
      final concurrency = account?.backend == StorageBackend.openlist ? 1 : 3;
      for (var i = 0; i < directories.length; i += concurrency) {
        final archives = await Future.wait(
          directories.skip(i).take(concurrency).map((entry) async {
            final directory = config.remoteFilePath('${entry.name}/');
            Future<List<RemoteEntry>> listDirectory() {
              if (isCurrent?.call() == false) throw _targetChanged;
              _checkTarget(target);
              return _listArchiveDirectory(operations, config, directory);
            }

            final contents =
                await (scheduler?.run(listDirectory) ?? listDirectory());
            return (_namedEntry(contents, '${entry.name}.cbz'), directory);
          }),
        );
        for (final (archive, directory) in archives) {
          if (archive != null && !archive.isDirectory) {
            addArchive(archive, directory: directory);
          }
        }
      }
      _checkTarget(target);
      files.sort((a, b) => b.modified.compareTo(a.modified));
      return Res(files);
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  static void _checkTarget(String target) {
    if (target != archiveListTarget) throw _targetChanged;
  }

  static bool _matchesListedTarget(BackupFile file, BackupConfig config) =>
      (file.targetIdentity == null ||
          file.targetIdentity == config.targetIdentity) &&
      (file._targetFingerprint == null ||
          file._targetFingerprint == config._targetFingerprint);

  static void _checkListedArchive(
    BackupFile file,
    List<RemoteEntry> entries,
    String target,
  ) {
    if (file._targetFingerprint == null) return;
    final entry = entries.firstWhereOrNull((entry) => entry.name == file.name);
    if (entry == null ||
        entry.isDirectory ||
        (entry.size ?? 0) != file.size ||
        (entry.modifiedAt ?? 0) != file.modified.millisecondsSinceEpoch ||
        (file._eTag != null && file._eTag != entry.eTag)) {
      _invalidateArchiveList(target);
      throw _archiveChanged;
    }
  }

  static bool _isFileName(String name) =>
      name.isNotEmpty && !name.contains('/') && !name.contains(r'\');

  static RemoteEntry? _namedEntry(List<RemoteEntry> entries, String name) {
    final lowerName = name.toLowerCase();
    return entries.firstWhereOrNull(
      (entry) => entry.name.toLowerCase() == lowerName,
    );
  }

  static Future<List<RemoteEntry>> _listArchiveDirectory(
    ComicBackupWebDavOps operations,
    BackupConfig config,
    String directory,
  ) async {
    try {
      return await operations.list(config, directory);
    } on RemoteStorageException catch (error) {
      if (!error.isNotFound) rethrow;
    } on DioException catch (error) {
      if (error.response?.statusCode != 404) rethrow;
    }
    return const [];
  }

  static Iterable<RemoteEntry> _archiveSidecars(
    List<RemoteEntry> entries,
    String archiveName,
  ) {
    final metadataName = '${archiveName.toLowerCase()}$_metadataSuffix';
    return entries.where(
      (entry) =>
          !entry.isDirectory &&
          _isFileName(entry.name) &&
          (entry.name.toLowerCase() == metadataName ||
              matchesComicCoverFileName(entry.name, prefix: archiveName)),
    );
  }

  static String _safeError(Object error, BackupConfig config) {
    var text = redactLogText(error.toString());
    if (config.pass.length >= 4) {
      text = text.replaceAll(config.pass, logRedactionMask);
    }
    return text;
  }

  static Future<void> _verifyRemoteFile(
    ComicBackupWebDavOps operations,
    BackupConfig config,
    String remotePath,
    File downloaded,
    Digest? expected,
  ) async {
    if (expected == null) throw _uploadConflict;
    await operations.downloadFile(config, remotePath, downloaded.path);
    if (await sha256.bind(downloaded.openRead()).first != expected) {
      throw _uploadConflict;
    }
  }

  static ComicArchiveBatch createBackupBatch(List<LocalComic> comics) {
    final targets = List<LocalComic>.of(comics);
    final config = BackupConfig.fromSettings();
    final operations = _opsFor(config);
    final target = _archiveListTarget(config);
    final cache = App.cachePath;
    final exporter = exportComic;
    final items = [
      for (final comic in targets)
        ArchiveItem(title: comic.title, fileName: backupFileName(comic)),
    ];
    final uploadedDigests = <int, Digest>{};
    final isOpenList = config._account?.backend == StorageBackend.openlist;
    Future<Map<String, RemoteEntry>>? setup;
    Future<Map<String, RemoteEntry>> initialize() async {
      if (!config.isValid) {
        throw const ArchiveTransferFailure(
          'Invalid WebDAV archive configuration',
        );
      }
      await operations.ensureDirectory(config, config.remotePath);
      return {
        for (final entry in await operations.list(config, config.remotePath))
          entry.name.toLowerCase(): entry,
      };
    }

    return ComicArchiveBatch(
      items: items,
      errorText: (error) => _safeError(error, config),
      action: (index, retry, cancelled) async {
        bool stopped() => cancelled() || target != archiveListTarget;
        if (stopped()) return ArchiveItemState.cancelled;
        if (targets[index].isIncomplete) {
          throw const ArchiveTransferFailure(
            'Retry missing images before exporting this comic.',
            retryAllowed: false,
          );
        }
        if (retry) setup = null;
        final root = await (setup ??= initialize());
        if (stopped()) return ArchiveItemState.cancelled;
        final item = items[index];
        if (root[item.fileName.toLowerCase()]?.isDirectory == false) {
          return ArchiveItemState.skipped;
        }
        final directoryName = comicFileStem(item.fileName);
        final folder = root[directoryName.toLowerCase()];
        if (folder?.isDirectory == false) throw _uploadConflict;
        final directory = config.remoteFilePath(
          '${folder?.name ?? directoryName}/',
        );
        final contents = folder == null
            ? const <RemoteEntry>[]
            : await _listArchiveDirectory(operations, config, directory);
        if (stopped()) return ArchiveItemState.cancelled;
        final existingArchive = _namedEntry(contents, item.fileName);
        if (existingArchive?.isDirectory == true) throw _uploadConflict;
        if (existingArchive != null && !retry) return ArchiveItemState.skipped;
        final workspace = await Directory(cache).createTemp('comic-backup-');
        try {
          final downloaded = workspace.joinFile('verify');
          if (existingArchive != null) {
            await _verifyRemoteFile(
              operations,
              config,
              '$directory${existingArchive.name}',
              downloaded,
              uploadedDigests[index],
            );
            return stopped()
                ? ArchiveItemState.cancelled
                : ArchiveItemState.success;
          }
          final file = workspace.joinFile('archive.cbz');
          if (exporter != null) {
            await exporter(targets[index], file.path);
          } else {
            await CBZ.export(targets[index], file.path, writeSidecars: true);
          }
          if (stopped()) return ArchiveItemState.cancelled;
          final cover = workspace.listSync().whereType<File>().firstWhere(
            (entry) => matchesComicCoverFileName(entry.name, prefix: file.name),
          );
          final metadata = File('${file.path}$_metadataSuffix');
          if (folder == null) {
            await operations.ensureDirectory(config, directory);
            root[directoryName.toLowerCase()] = RemoteEntry(
              name: directoryName,
              path: directory,
              isDirectory: true,
            );
          }
          // 先准备元数据和封面，最后上传正文以供归档列表识别。
          final components = {
            '${item.fileName}$_metadataSuffix': metadata,
            '${item.fileName}.cover.${cover.extension}': cover,
            item.fileName: file,
          };
          for (final MapEntry(key: name, value: component)
              in components.entries) {
            if (stopped()) return ArchiveItemState.cancelled;
            final siblings = isOpenList
                ? await operations.list(config, directory)
                : contents;
            final existing = _namedEntry(siblings, name);
            if (stopped()) return ArchiveItemState.cancelled;
            if (existing?.isDirectory == true) throw _uploadConflict;
            if (component == cover &&
                _archiveSidecars(siblings, item.fileName).any(
                  (entry) =>
                      entry != existing &&
                      matchesComicCoverFileName(
                        entry.name,
                        prefix: item.fileName,
                      ),
                )) {
              throw _uploadConflict;
            }
            if (existing != null) {
              if (component == file && !retry) return ArchiveItemState.skipped;
              final expected = component == file
                  ? uploadedDigests[index]
                  : await sha256.bind(component.openRead()).first;
              if (stopped()) return ArchiveItemState.cancelled;
              await _verifyRemoteFile(
                operations,
                config,
                '$directory${existing.name}',
                downloaded,
                expected,
              );
              continue;
            }
            if (component == file) {
              uploadedDigests[index] = await sha256.bind(file.openRead()).first;
            }
            if (stopped()) return ArchiveItemState.cancelled;
            final writesArchive = component == file;
            if (writesArchive) _invalidateArchiveList(target);
            try {
              await operations.uploadFile(
                config,
                component.path,
                '$directory$name',
              );
            } finally {
              // 上传响应丢失时，远端也可能已经保存正文。
              if (writesArchive) _invalidateArchiveList(target);
            }
          }
          return target == archiveListTarget
              ? ArchiveItemState.success
              : ArchiveItemState.cancelled;
        } finally {
          await workspace.deleteIgnoreError(recursive: true);
        }
      },
    );
  }

  static ComicArchiveBatch createRestoreBatch(List<BackupFile> files) {
    final targets = List<BackupFile>.of(files);
    final config = BackupConfig.fromSettings();
    final operations = _opsFor(config);
    final epoch = _taskEpoch.value;
    final target = _archiveListTarget(config);
    final cache = App.cachePath;
    final importer = importComic;
    final register = registerImportedComic;
    return ComicArchiveBatch(
      items: [
        for (final file in targets)
          ArchiveItem(title: file.name, fileName: file.name),
      ],
      errorText: (error) => _safeError(error, config),
      action: (index, retry, cancelled) =>
          LocalComicStorageGuard.instance.runImport(() async {
            bool stopped() => cancelled() || epoch != _taskEpoch.value;
            if (!config.isValid) {
              throw const ArchiveTransferFailure(
                'Invalid WebDAV archive configuration',
              );
            }
            final backup = targets[index];
            if (!_matchesListedTarget(backup, config)) throw _targetChanged;
            if (stopped()) return ArchiveItemState.cancelled;
            _checkTarget(target);
            final workspace = await Directory(
              cache,
            ).createTemp('comic-restore-');
            var registering = false;
            try {
              validateFileNameComponent(backup.name);
              final file = workspace.joinFile(backup.name);
              final directory = config.remoteFilePath(
                '',
                directory: backup.directory,
              );
              File? metadataSidecar;
              File? coverSidecar;
              if (stopped()) return ArchiveItemState.cancelled;
              _checkTarget(target);
              final siblings = await _listArchiveDirectory(
                operations,
                config,
                directory,
              );
              if (stopped()) return ArchiveItemState.cancelled;
              _checkTarget(target);
              _checkListedArchive(backup, siblings, target);
              final sidecars = _archiveSidecars(siblings, backup.name).toList()
                ..sort((a, b) => compareComicFileNames(a.name, b.name));
              final metadata = _namedEntry(
                sidecars,
                '${backup.name}$_metadataSuffix',
              );
              final cover = findMatchingComicCover(
                sidecars,
                nameOf: (entry) => entry.name,
                prefix: backup.name,
              );
              if (metadata != null) {
                if (stopped()) return ArchiveItemState.cancelled;
                validateFileNameComponent(metadata.name);
                metadataSidecar = workspace.joinFile(metadata.name);
                await operations.downloadFile(
                  config,
                  '$directory${metadata.name}',
                  metadataSidecar.path,
                );
              }
              if (cover != null) {
                if (stopped()) return ArchiveItemState.cancelled;
                _checkTarget(target);
                validateFileNameComponent(cover.name);
                coverSidecar = workspace.joinFile(cover.name);
                await operations.downloadFile(
                  config,
                  '$directory${cover.name}',
                  coverSidecar.path,
                );
              }
              if (stopped()) return ArchiveItemState.cancelled;
              _checkTarget(target);
              await operations.downloadFile(
                config,
                '$directory${backup.name}',
                file.path,
              );
              if (stopped()) return ArchiveItemState.cancelled;
              _checkTarget(target);

              Future<void> registerRestored(LocalComic comic) async {
                registering = true;
                if (register != null) {
                  await register(comic);
                } else {
                  await const ImportComic().registerComic(comic);
                }
              }

              if (importer != null) {
                await registerRestored(await importer(file.path));
              } else {
                await CBZ.import(
                  file,
                  discoverSidecars: false,
                  metadataSidecar: metadataSidecar,
                  coverSidecar: coverSidecar,
                  cancellation: DocumentImportCancellation(
                    shouldCancel: stopped,
                  ),
                  registerComic: registerRestored,
                );
              }
              return ArchiveItemState.success;
            } on DocumentImportCancelled {
              return ArchiveItemState.cancelled;
            } catch (error, stack) {
              if (registering) {
                Error.throwWithStackTrace(
                  ArchiveTransferFailure(error.toString(), retryAllowed: false),
                  stack,
                );
              }
              rethrow;
            } finally {
              await workspace.deleteIgnoreError(recursive: true);
            }
          }),
    );
  }

  static Future<BackupResult> backup(
    List<LocalComic> comics, {
    void Function(int current, int total, String currentTitle)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final batch = createBackupBatch(comics);
    try {
      await batch.run(onProgress: onProgress, isCancelled: isCancelled);
      return BackupResult.fromBatch(batch);
    } finally {
      batch.dispose();
    }
  }

  static Future<BackupResult> restore(
    List<BackupFile> files, {
    void Function(int current, int total, String currentTitle)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final batch = createRestoreBatch(files);
    try {
      await batch.run(onProgress: onProgress, isCancelled: isCancelled);
      return BackupResult.fromBatch(batch);
    } finally {
      batch.dispose();
    }
  }

  static Future<Res<bool>> deleteBackup(BackupFile file) async {
    final config = BackupConfig.fromSettings();
    if (!config.isValid) {
      return const Res.error('Invalid WebDAV archive configuration');
    }
    if (!_matchesListedTarget(file, config)) {
      return Res.error(_targetChanged.message);
    }
    final target = _archiveListTarget(config);
    try {
      final operations = _opsFor(config);
      final directory = file.directory;
      final siblings = directory != null || file._targetFingerprint != null
          ? await operations.list(config, directory ?? config.remotePath)
          : const <RemoteEntry>[];
      _checkListedArchive(file, siblings, target);
      if (directory != null) {
        for (final sidecar in _archiveSidecars(siblings, file.name)) {
          _checkTarget(target);
          await operations.deleteFile(config, '$directory${sidecar.name}');
        }
      }
      _checkTarget(target);
      await operations.deleteFile(
        config,
        config.remoteFilePath(file.name, directory: directory),
      );
      if (directory != null) {
        _checkTarget(target);
        if ((await operations.list(config, directory)).isEmpty) {
          _checkTarget(target);
          await operations.deleteFile(config, directory);
        }
      }
      return const Res(true);
    } catch (e) {
      return Res.error(e.toString());
    } finally {
      _invalidateArchiveList(target);
    }
  }

  static String backupFileName(LocalComic comic) {
    final now = DateTime.now();
    final timestamp =
        '${now.year}-${_twoDigits(now.month)}-${_twoDigits(now.day)}';
    final identity = sha256.convert(
      utf8.encode(jsonEncode([comic.comicType.value, comic.id])),
    );
    final suffix = identity.toString().substring(0, 16);
    final metadataName = sanitizeFileNameWithSuffix(
      comic.title,
      middle: '_${timestamp}_$suffix',
      extension: '.cbz$_metadataSuffix',
      fallback: 'comic',
    );
    return metadataName
        .substring(0, metadataName.length - _metadataSuffix.length)
        .replaceFirst(RegExp(r'^[. ]+'), '');
  }

  static String _twoDigits(int value) => value.toString().padLeft(2, '0');
}
