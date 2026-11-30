import 'dart:convert';

import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/local_comics/import_export/import_export.dart';
import 'package:venera_plus/features/local_comics/local_storage_guard.dart';
import 'package:venera_plus/foundation/file_system.dart';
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

  String get url => endpoint.url;

  String get user => endpoint.user;

  String get pass => endpoint.password;

  bool get isValid => location != null || endpoint.isValid;

  String get targetIdentity => location == null
      ? '${endpoint.url}|${endpoint.user}|$remotePath'
      : '${location!.accountId}|${location!.directory}';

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

  static RemoteLocation? get remoteLocation {
    final raw = appdata.settings['backupRemoteLocation'];
    if (raw is! Map) return null;
    final location = RemoteLocation.fromJson(raw);
    return location.accountId.isEmpty ? null : location;
  }

  static Future<void> saveToSettings(BackupConfig config) async {
    if (!config.isValid && config.user.isEmpty && config.pass.isEmpty) {
      appdata.settings['backupWebdav'] = [];
    } else {
      appdata.settings['backupWebdav'] = [
        config.url.trim(),
        config.user.trim(),
        config.pass.trim(),
      ];
    }
    appdata.settings['backupWebdavPath'] = config.remotePath;
    await appdata.saveData(false);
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
  });

  final String name;
  final int size;
  final DateTime modified;
  final String? directory;
  final String? targetIdentity;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackupFile &&
          runtimeType == other.runtimeType &&
          name == other.name &&
          size == other.size &&
          modified == other.modified &&
          directory == other.directory &&
          targetIdentity == other.targetIdentity;

  @override
  int get hashCode =>
      Object.hash(name, size, modified, directory, targetIdentity);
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
    final account = createOnly ? accounts.account(id) : null;
    final webdav = account?.backend == StorageBackend.webdav
        ? WebDavFileStore(account!)
        : null;
    final store = webdav ?? accounts.storeFor(id);
    _active.add(store);
    try {
      return await action(store);
    } finally {
      _active.remove(store);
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
  });

  final int success;
  final int skipped;
  final int failed;
  final List<String> errors;

  factory BackupResult.fromBatch(ComicArchiveBatch batch) => BackupResult(
    success: batch.count(ArchiveItemState.success),
    skipped: batch.count(ArchiveItemState.skipped),
    failed: batch.count(ArchiveItemState.failed),
    errors: [
      for (final item in batch.items)
        if (item.error != null)
          '${item.title}: ${batch.errorText(item.error!)}',
    ],
  );
}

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

  static ComicBackupWebDavOps ops = _WebDavComicBackupOps();
  static final ComicBackupWebDavOps _remoteOps = _RemoteComicBackupOps();

  static ComicBackupWebDavOps _opsFor(BackupConfig config) =>
      config.location == null ? ops : _remoteOps;

  static void resetOps() {
    ops = _WebDavComicBackupOps();
  }

  static Future<void> Function(LocalComic comic, String outputPath)?
  exportComic;

  static Future<LocalComic> Function(String filePath)? importComic;

  static Future<void> Function(LocalComic comic)? registerImportedComic;

  static BackupConfig get config => BackupConfig.fromSettings();
  static int _taskEpoch = 0;

  static Future<void> cancelActiveTasks() async {
    _taskEpoch++;
    await _RemoteComicBackupOps.cancelActive();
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

  static Future<Res<List<BackupFile>>> listBackups() async {
    final config = BackupConfig.fromSettings();
    if (!config.isValid) {
      return const Res.error('Invalid WebDAV archive configuration');
    }
    try {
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
          ),
        );
      }

      for (final entry in await operations.list(config, config.remotePath)) {
        if (!_isFileName(entry.name)) continue;
        if (!entry.isDirectory) {
          if (comicFileExtension(entry.name) == 'cbz') addArchive(entry);
        } else if (_backupDirectoryPattern.hasMatch(entry.name)) {
          final directory = config.remoteFilePath('${entry.name}/');
          final contents = await _listArchiveDirectory(
            operations,
            config,
            directory,
          );
          final archive = _namedEntry(contents, '${entry.name}.cbz');
          if (archive != null && !archive.isDirectory) {
            addArchive(archive, directory: directory);
          }
        }
      }
      files.sort((a, b) => b.modified.compareTo(a.modified));
      return Res(files);
    } catch (e) {
      return Res.error(e.toString());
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
    final epoch = _taskEpoch;
    final cache = App.cachePath;
    final exporter = exportComic;
    final items = [
      for (final comic in targets)
        ArchiveItem(title: comic.title, fileName: backupFileName(comic)),
    ];
    final uploadedDigests = <int, Digest>{};
    final location = config.location;
    final isOpenList =
        location != null &&
        RemoteStorageAccounts.instance.account(location.accountId)?.backend ==
            StorageBackend.openlist;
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
        bool stopped() => cancelled() || epoch != _taskEpoch;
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
            await operations.uploadFile(
              config,
              component.path,
              '$directory$name',
            );
          }
          return epoch == _taskEpoch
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
    final epoch = _taskEpoch;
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
            bool stopped() => cancelled() || epoch != _taskEpoch;
            if (!config.isValid) {
              throw const ArchiveTransferFailure(
                'Invalid WebDAV archive configuration',
              );
            }
            final backup = targets[index];
            if (backup.targetIdentity != null &&
                backup.targetIdentity != config.targetIdentity) {
              throw const ArchiveTransferFailure(
                'Backup target changed. Refresh the archive list.',
                retryAllowed: false,
              );
            }
            if (stopped()) return ArchiveItemState.cancelled;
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
              final siblings = await _listArchiveDirectory(
                operations,
                config,
                directory,
              );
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
                validateFileNameComponent(cover.name);
                coverSidecar = workspace.joinFile(cover.name);
                await operations.downloadFile(
                  config,
                  '$directory${cover.name}',
                  coverSidecar.path,
                );
              }
              if (stopped()) return ArchiveItemState.cancelled;
              await operations.downloadFile(
                config,
                '$directory${backup.name}',
                file.path,
              );
              if (stopped()) return ArchiveItemState.cancelled;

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
    if (file.targetIdentity != null &&
        file.targetIdentity != config.targetIdentity) {
      return const Res.error(
        'Backup target changed. Refresh the archive list.',
      );
    }
    try {
      final operations = _opsFor(config);
      final directory = file.directory;
      if (directory != null) {
        final siblings = await operations.list(config, directory);
        for (final sidecar in _archiveSidecars(siblings, file.name)) {
          await operations.deleteFile(config, '$directory${sidecar.name}');
        }
      }
      await operations.deleteFile(
        config,
        config.remoteFilePath(file.name, directory: directory),
      );
      if (directory != null &&
          (await operations.list(config, directory)).isEmpty) {
        await operations.deleteFile(config, directory);
      }
      return const Res(true);
    } catch (e) {
      return Res.error(e.toString());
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
