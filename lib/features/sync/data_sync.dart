import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/window_frame.dart';
import 'package:venera_plus/features/sync/app_data_transfer.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/app_exit.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/network/webdav.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'package:webdav_client/webdav_client.dart' as dav;
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/file_system.dart';

enum _DataSyncTask { upload, download }

enum DataSyncMode { manual, realtime, scheduled }

class DataSyncStatusSnapshot {
  const DataSyncStatusSnapshot({
    this.isConfigured = false,
    required this.isEnabled,
    required this.isUploading,
    required this.isDownloading,
    required this.lastSyncTime,
    required this.lastError,
  });

  final bool isEnabled;
  final bool isConfigured;
  final bool isUploading;
  final bool isDownloading;
  final int lastSyncTime;
  final String? lastError;

  bool get isSyncing => isUploading || isDownloading;

  bool get shouldShow => isConfigured || isEnabled || isSyncing;

  String get title => isSyncing ? 'Syncing Data' : 'Sync Data';

  String get formattedLastSyncTime => _formatTime(lastSyncTime);

  static String _formatTime(int timestamp) {
    final time = DateTime.fromMillisecondsSinceEpoch(timestamp);
    String twoDigits(int value) => value.toString().padLeft(2, '0');
    return '${time.year}-${twoDigits(time.month)}-${twoDigits(time.day)} '
        '${twoDigits(time.hour)}:${twoDigits(time.minute)}';
  }
}

class DataSync with ChangeNotifier {
  static const _remoteDirectory = '/VeneraPlus/';
  static const _remoteLocationSetting = 'syncRemoteLocation';
  static const _realtimeDelay = Duration(seconds: 3);
  static const _realtimeMaxWait = Duration(seconds: 30);
  static const _cleanupInterval = Duration(minutes: 15);
  static const _cleanupSnapshotLimit = 20;

  DataSync._() {
    RemoteStorageAccounts.instance
      ..canCheckAuthorization = _canReadAuthorization
      ..readLatestAuthorization = _readAuthorization
      ..onAuthorizationChanged = _authorizationChanged;
    appdata.registerSyncDataRequestHandler(({domains}) => onDataChanged());
    LocalFavoritesManager().addListener(onDataChanged);
    ComicSourceManager().addListener(onDataChanged);
    checkForAutomaticSync(startup: true);
    if (App.isDesktop && !debugDisableWindowCloseHandler) {
      Future.delayed(const Duration(seconds: 1), () {
        if (_disposed) return;
        var controller = WindowFrame.of(App.rootContext);
        controller.addCloseListener(_handleWindowClose);
      });
    }
  }

  bool _canReadAuthorization(StorageAccount value) {
    if (_disposed ||
        _configuring ||
        isSyncing ||
        isAppDataImporting ||
        !syncStorageAccountsEnabled ||
        !isEnabled) {
      return false;
    }
    final location = _remoteLocation;
    if (location == null) return true;
    final other = RemoteStorageAccounts.instance.account(location.accountId);
    if (other == null ||
        other.id == value.id ||
        other.authorizationIsKnownInvalid ||
        other.authUnconfirmed) {
      return false;
    }
    if (other.driver == value.driver) {
      final version = value.authorization['auth_version'];
      final channelVersion = other.authorization['auth_version'];
      final parents = value.authorization['auth_parents'];
      final channelParents = other.authorization['auth_parents'];
      if ((version != null &&
              (version == channelVersion ||
                  (channelParents is List &&
                      channelParents.contains(version)))) ||
          (channelVersion != null &&
              parents is List &&
              parents.contains(channelVersion))) {
        return false;
      }
      final token =
          other.authorization['refresh_token'] ??
          other.authorization['RefreshToken'];
      if (token == null ||
          token ==
              (value.authorization['refresh_token'] ??
                  value.authorization['RefreshToken'])) {
        return false;
      }
    }
    return true;
  }

  Future<StorageAccount?> _readAuthorization(StorageAccount value) async {
    if (!_canReadAuthorization(value)) return null;
    final epoch = _taskEpoch;
    final location = _remoteLocation;
    final config = _validateConfig();
    final directory = location?.directory ?? _remoteDirectory;
    final store = location == null
        ? _legacyStore(config!)
        : RemoteStorageAccounts.instance.storeFor(
            location.accountId,
            optimizeWebDavTransfers: true,
          );
    final file = File(
      FilePath.join(App.cachePath, 'auth-${const Uuid().v4()}.venera'),
    );
    bool current() =>
        _isTaskCurrent(epoch) &&
        _canReadAuthorization(value) &&
        _remoteLocation?.accountId == location?.accountId &&
        _remoteLocation?.directory == location?.directory;
    try {
      final files = await store.list(directory, refresh: true);
      final latest = _latestSnapshot(files);
      if (latest == null || !current()) return null;
      final path = '${normalizeRemoteDirectory(directory)}${latest.name}';
      if (latest.name.contains('/') || latest.name.contains(r'\')) return null;
      await store
          .download(path, file.path)
          .timeout(
            const Duration(seconds: 10),
            onTimeout: () async {
              await store.cancelAll();
              throw const RemoteStorageException(
                'Storage authorization refresh could not be confirmed.',
                code: 'timeout',
              );
            },
          );
      if (!current()) return null;
      final candidate =
          await (debugAuthorizationReader ?? readSnapshotAuthorization)(
            file,
            value,
          );
      return current() ? candidate : null;
    } on RemoteStorageException catch (error) {
      if (error.isNotFound) return null;
      // 同步通道拒绝访问不代表百度账号失效。
      throw const RemoteStorageException(
        'Storage authorization refresh could not be confirmed.',
        code: 'auth_service_error',
        structured: true,
      );
    } catch (_) {
      // 不输出快照、路径中的身份信息或解析异常中的 JSON 原文。
      throw const RemoteStorageException(
        'Storage authorization refresh could not be confirmed.',
        code: 'auth_service_error',
      );
    } finally {
      if (store is WebDavFileStore) store.close();
      RemoteStorageAccounts.instance.release(store);
      await file.deleteIgnoreError();
    }
  }

  int _authorizationGeneration = 0;
  int _includedAuthorization = 0;
  bool _authFollowUp = false;
  static const _authorizationOnlyKey = 'webdavAuthorizationOnly';
  static const _authorizationPausedKey = 'webdavAuthorizationPaused';
  bool get _authorizationOnly =>
      hasPendingChanges && appdata.implicitData[_authorizationOnlyKey] == true;
  bool get _authorizationPaused =>
      appdata.implicitData[_authorizationPausedKey] == true;

  void _clearAuthorizationOnly() {
    appdata.implicitData.remove(_authorizationOnlyKey);
    appdata.implicitData.remove(_authorizationPausedKey);
  }

  void _authorizationChanged() {
    if (_disposed) return;
    if (_configuring && (!syncStorageAccountsEnabled || !hasConfiguration)) {
      _authorizationGeneration++;
      return;
    }
    if (!syncStorageAccountsEnabled || !hasConfiguration) return;
    // 只有内核实质轮换进入这里。导入本身及纯状态更新不发通知。
    if (!hasPendingChanges) appdata.implicitData[_authorizationOnlyKey] = true;
    _authorizationGeneration++;
    if (!isSyncing) _authFollowUp = false;
    _markPending();
  }

  void onDataChanged() {
    // Import notifications describe the downloaded snapshot, not local edits.
    if (_disposed ||
        _isDownloading ||
        isAppDataImporting ||
        !hasConfiguration) {
      return;
    }
    if (_authorizationOnly) {
      // 普通编辑会改变上传内容，但不会解决已检测到的远端冲突。
      appdata.implicitData.remove(_authorizationOnlyKey);
      unawaited(appdata.writeImplicitData());
    }
    _changeGeneration++;
    _authFollowUp = false;
    _markPending();
  }

  void _markPending() {
    if (!hasPendingChanges) {
      appdata.implicitData['webdavSyncPending'] = true;
      appdata.writeImplicitData();
    }
    if (isEnabled && mode == DataSyncMode.realtime && !_configuring) {
      _scheduleRealtimeUpload();
    }
  }

  void _scheduleRealtimeUpload() {
    if (_disposed ||
        _configuring ||
        _authorizationPaused ||
        !isEnabled ||
        mode != DataSyncMode.realtime) {
      return;
    }
    _firstRealtimeChange ??= _now;
    if (_activeTask != null) return;
    final elapsed = _now.difference(_firstRealtimeChange!);
    final remaining =
        _realtimeMaxWait - (elapsed.isNegative ? Duration.zero : elapsed);
    final delay = remaining < _realtimeDelay ? remaining : _realtimeDelay;
    _realtimeTimer?.cancel();
    _realtimeTimer = Timer(delay.isNegative ? Duration.zero : delay, () {
      _realtimeTimer = null;
      unawaited(_uploadAutomatically());
    });
  }

  void _cancelRealtimeUpload() {
    _realtimeTimer?.cancel();
    _realtimeTimer = null;
    _firstRealtimeChange = null;
  }

  static DataSyncMode get mode {
    final stored = appdata.implicitData['webdavSyncMode'];
    return DataSyncMode.values.firstWhereOrNull(
          (value) => value.name == stored,
        ) ??
        (appdata.implicitData['webdavAutoSync'] == true
            ? DataSyncMode.realtime
            : DataSyncMode.manual);
  }

  static const intervalOptions = [5, 15, 30, 60, 180, 360];

  static int get intervalMinutes {
    final value = appdata.implicitData['webdavSyncIntervalMinutes'];
    return value is int && intervalOptions.contains(value) ? value : 30;
  }

  bool get hasConfiguration {
    final location = _remoteLocation;
    return location != null
        ? RemoteStorageAccounts.instance.account(location.accountId) != null
        : _validateConfig()?.isValid == true;
  }

  RemoteLocation? get _remoteLocation {
    final raw = appdata.settings[_remoteLocationSetting];
    if (raw is! Map) return null;
    final location = RemoteLocation.fromJson(raw);
    return location.accountId.isEmpty ? null : location;
  }

  bool get hasPendingChanges =>
      appdata.implicitData['webdavSyncPending'] == true;

  Timer? _scheduleTimer;
  Timer? _realtimeTimer;
  Future<void>? _automaticSyncCheck;
  DateTime? _firstRealtimeChange;
  bool _disposed = false;
  bool _configuring = false;
  int _changeGeneration = 0;
  int _taskEpoch = 0;
  DateTime? _lastRealtimeCheck;

  @visibleForTesting
  static DateTime Function()? debugNow;

  DateTime get _now => debugNow?.call() ?? DateTime.now();

  /// Called at startup and resume, independently of the home page being mounted.
  /// Timers only run in this process; overdue checks are caught up on next launch.
  void checkForAutomaticSync({bool startup = false}) {
    _scheduleTimer?.cancel();
    _scheduleTimer = null;
    final epoch = _taskEpoch;
    if (!_canCheckForAutomaticSync(epoch)) return;
    late final Future<void> check;
    check = _checkForAutomaticSync(epoch, startup: startup).whenComplete(() {
      if (identical(_automaticSyncCheck, check)) {
        _automaticSyncCheck = null;
      }
    });
    _automaticSyncCheck = check;
    unawaited(check);
  }

  bool _canCheckForAutomaticSync(int epoch) =>
      _isTaskCurrent(epoch) &&
      !_configuring &&
      !_authorizationPaused &&
      isEnabled &&
      _activeTask == null &&
      _pendingTask == null;

  Future<void> _checkForAutomaticSync(
    int epoch, {
    required bool startup,
  }) async {
    bool localSaveSucceeded;
    int saveGeneration;
    // Include local edits queued while the current snapshot was still saving.
    do {
      saveGeneration = appdata.dataWriteGeneration;
      localSaveSucceeded = await appdata.waitForQueuedDataSaves();
      if (!_canCheckForAutomaticSync(epoch)) return;
    } while (appdata.dataWriteGeneration != saveGeneration);

    _scheduleTimer?.cancel();
    _scheduleTimer = null;
    if (mode == DataSyncMode.realtime) {
      if (!startup &&
          _lastRealtimeCheck != null &&
          _now.difference(_lastRealtimeCheck!) < const Duration(minutes: 10)) {
        return;
      }
      _lastRealtimeCheck = _now;
    } else {
      final stored = appdata.implicitData['webdavSyncLastAttempt'];
      final last = stored is int
          ? DateTime.fromMillisecondsSinceEpoch(stored)
          : null;
      final interval = Duration(minutes: intervalMinutes);
      // A clock moved backwards must not delay syncing indefinitely.
      final elapsed = last == null ? interval : _now.difference(last);
      final remaining = interval - (elapsed.isNegative ? interval : elapsed);
      if (remaining > Duration.zero) {
        _scheduleTimer = Timer(remaining, checkForAutomaticSync);
        return;
      }
    }
    if (hasPendingChanges) {
      // Upload saves the local snapshot again before exporting it.
      unawaited(_uploadAutomatically());
    } else if (localSaveSucceeded) {
      unawaited(downloadData(force: false));
    } else if (mode == DataSyncMode.scheduled) {
      _scheduleTimer = Timer(
        Duration(minutes: intervalMinutes),
        checkForAutomaticSync,
      );
    }
  }

  /// Save a draft only after its initial transfer succeeds. Automatic work is
  /// suspended while validating it, and existing transfers finish first.
  Future<Res<bool>> configure({
    required List<String> config,
    required String excludedFields,
    required DataSyncMode syncMode,
    required int minutes,
    required bool initialUpload,
    RemoteLocation? remoteLocation,
  }) async {
    if (_configuring) return const Res.error('Sync configuration is busy');
    const cancelled = 'Sync configuration was cancelled';
    if (_disposed) return const Res.error(cancelled);
    _configuring = true;
    _scheduleTimer?.cancel();
    _cancelRealtimeUpload();
    final epoch = ++_taskEpoch;
    final oldLocation = _remoteLocation;
    if (remoteLocation?.normalized().toJson().toString() !=
        oldLocation?.toJson().toString()) {
      await _activeStore?.cancelAll();
    }
    while (_activeTask != null || _pendingTask != null) {
      await (_pendingTask ?? _activeTask!);
    }
    if (!_isTaskCurrent(epoch)) {
      _configuring = false;
      return const Res.error(cancelled);
    }
    const draftKeys = ['webdav', _remoteLocationSetting, 'disableSyncFields'];
    final previousSettings = {
      for (final key in draftKeys)
        if (appdata.settings.containsKey(key)) key: appdata.settings[key],
    };
    const keys = [
      'webdavSyncMode',
      'webdavAutoSync',
      'webdavSyncIntervalMinutes',
      'webdavSyncLastAttempt',
      'webdavSyncPending',
      _authorizationOnlyKey,
      _authorizationPausedKey,
      'webdavLastBackup',
    ];
    final previous = {
      for (final key in keys)
        if (appdata.implicitData.containsKey(key))
          key: appdata.implicitData[key],
    };
    final previousGeneration = _changeGeneration;
    final previousAuthorization = _authorizationGeneration;
    final previousDataWriteGeneration = appdata.dataWriteGeneration;
    VoidCallback? releasePreservedSettings;
    var implicitDraftQueued = false;
    var finalCommitStarted = false;
    var committed = false;
    Res<bool>? failureResult;
    try {
      releasePreservedSettings = appdata.preserveSettingsForSave(
        draftKeys,
        previousSettings,
      );
      appdata.settings['webdav'] = config;
      if (remoteLocation == null) {
        appdata.settings.remove(_remoteLocationSetting);
      } else {
        appdata.settings[_remoteLocationSetting] = remoteLocation
            .normalized()
            .toJson();
      }
      appdata.settings['disableSyncFields'] = excludedFields;
      if ((config.isNotEmpty || remoteLocation != null) && !hasConfiguration) {
        failureResult = const Res.error('Invalid storage configuration');
        return failureResult;
      }
      if ((config.isNotEmpty || remoteLocation != null) &&
          syncMode != DataSyncMode.manual) {
        final result = initialUpload
            ? await uploadData()
            : await downloadData();
        if (result.error) {
          failureResult = result;
          return result;
        }
      }
      if (!_isTaskCurrent(epoch)) return const Res.error(cancelled);
      final selected = config.isEmpty && remoteLocation == null
          ? DataSyncMode.manual
          : syncMode;
      appdata.implicitData['webdavSyncMode'] = selected.name;
      appdata.implicitData['webdavAutoSync'] = selected != DataSyncMode.manual;
      appdata.implicitData['webdavSyncIntervalMinutes'] =
          intervalOptions.contains(minutes) ? minutes : 30;
      appdata.implicitData['webdavSyncLastAttempt'] =
          _now.millisecondsSinceEpoch;
      if (config.isEmpty && remoteLocation == null) {
        _clearAuthorizationOnly();
        appdata.implicitData['webdavSyncPending'] = false;
      }
      implicitDraftQueued = true;
      await appdata.writeImplicitData();
      finalCommitStarted = true;
      await appdata.commitPreservedSettings(() {
        if (!_isTaskCurrent(epoch)) throw StateError(cancelled);
      });
      committed = true;
      return const Res(true);
    } catch (error, stack) {
      Log.error('Data Sync', error, stack);
      failureResult = Res.error(error.toString());
      return failureResult;
    } finally {
      try {
        if (!committed) {
          for (final key in draftKeys) {
            if (previousSettings.containsKey(key)) {
              appdata.settings[key] = previousSettings[key];
            } else {
              appdata.settings.remove(key);
            }
          }
          releasePreservedSettings?.call();
          for (final key in keys) {
            if (previous.containsKey(key)) {
              appdata.implicitData[key] = previous[key];
            } else {
              appdata.implicitData.remove(key);
            }
          }
          final edited = _changeGeneration != previousGeneration;
          final rotated =
              _authorizationGeneration != previousAuthorization &&
              syncStorageAccountsEnabled;
          final hasConcurrentChanges = edited || rotated;
          if (hasConcurrentChanges && hasConfiguration) {
            if (edited) {
              appdata.implicitData.remove(_authorizationOnlyKey);
            } else if (!hasPendingChanges) {
              appdata.implicitData[_authorizationOnlyKey] = true;
            }
            appdata.implicitData['webdavSyncPending'] = true;
          }
          // The final commit restores its projection if the primary was not
          // replaced. A second full save would rotate the untouched backup.
          final restoreDataOnDisk =
              !finalCommitStarted &&
              (appdata.dataWriteGeneration != previousDataWriteGeneration ||
                  hasConcurrentChanges);
          if (implicitDraftQueued || restoreDataOnDisk) {
            await appdata.writeImplicitData().catchError(
              (Object error, StackTrace stack) => Log.error(
                'Data Sync',
                'Failed to save rolled back implicit data: $error',
                stack,
              ),
            );
          }
          if (restoreDataOnDisk) {
            try {
              await appdata.saveData(false);
            } catch (e, s) {
              Log.error(
                'Data Sync',
                'Failed to save rolled back appdata: $e',
                s,
              );
            }
          }
        }
      } finally {
        releasePreservedSettings?.call();
        _configuring = false;
        _lastRealtimeCheck = _now;
        if (mode == DataSyncMode.scheduled) {
          checkForAutomaticSync();
        } else if (mode == DataSyncMode.realtime &&
            hasPendingChanges &&
            isEnabled) {
          _scheduleRealtimeUpload();
        }
        if (!_disposed) notifyListeners();
      }
    }
  }

  bool _windowCloseDialogOpen = false;

  bool _handleWindowClose() {
    if (_isUploading || _windowCloseDialogOpen || _realtimeTimer != null) {
      _showWindowCloseDialog();
      return false;
    }
    return true;
  }

  void _showWindowCloseDialog() async {
    if (_windowCloseDialogOpen) return;
    _windowCloseDialogOpen = true;
    final shutDown = Completer<void>();
    final dialog = showLoadingDialog(
      App.rootContext,
      cancelButtonText: "Shut Down".tl,
      onCancel: () {
        if (!shutDown.isCompleted) shutDown.complete();
      },
      barrierDismissible: false,
      message: "Uploading data...".tl,
    );
    try {
      await Future.any([_waitForUploadBeforeClose(), shutDown.future]);
      await exitApp();
    } catch (error, stackTrace) {
      Log.error(
        'Window close',
        'Failed to save reading data before exit: $error',
        stackTrace,
      );
      showToast(context: App.rootContext, message: 'Saved Failed'.tl);
    } finally {
      dialog.close();
      _windowCloseDialogOpen = false;
    }
  }

  Future<void> _waitForUploadBeforeClose() async {
    do {
      if (isEnabled &&
          mode == DataSyncMode.realtime &&
          hasPendingChanges &&
          !_authorizationPaused &&
          !_isDownloading) {
        await _uploadAutomatically();
      }
      await _waitForTask(_DataSyncTask.upload);
    } while (isEnabled &&
        mode == DataSyncMode.realtime &&
        hasPendingChanges &&
        !_isDownloading &&
        !_authFollowUp &&
        !_authorizationPaused &&
        _lastError == null);
  }

  Future<void> waitForDownload() async {
    // Startup may still be deciding the direction while local saves finish.
    await _automaticSyncCheck;
    await _waitForTask(_DataSyncTask.download);
  }

  Future<void> _waitForTask(_DataSyncTask task) async {
    while (true) {
      Future<Res<bool>>? taskFuture;
      if (_pendingTaskType == task) {
        taskFuture = _pendingTask;
      } else if (_activeTaskType == task) {
        taskFuture = _activeTask;
      }
      if (taskFuture == null) {
        return;
      }
      await taskFuture;
    }
  }

  static DataSync? instance;

  factory DataSync() => instance ?? (instance = DataSync._());

  @visibleForTesting
  static Future<Res<bool>> Function()? debugUploadOverride;

  @visibleForTesting
  static Future<Res<bool>> Function()? debugDownloadOverride;

  @visibleForTesting
  static dav.Client Function(WebDavEndpoint endpoint)? debugClientFactory;

  /// Lets transfer tests provide a small snapshot without bypassing the
  /// upload, retention, or target-selection code.
  @visibleForTesting
  static Future<File> Function()? debugSnapshotProducer;

  @visibleForTesting
  static Future<StorageAccount?> Function(File, StorageAccount)?
  debugAuthorizationReader;

  @visibleForTesting
  static bool debugDisableWindowCloseHandler = false;

  @visibleForTesting
  bool debugHandleWindowClose() => _handleWindowClose();

  @visibleForTesting
  Future<void> debugWaitForUploadBeforeClose() {
    return _waitForUploadBeforeClose();
  }

  @visibleForTesting
  static void resetForTesting() {
    instance?.dispose();
    instance = null;
    debugUploadOverride = null;
    debugDownloadOverride = null;
    debugClientFactory = null;
    debugSnapshotProducer = null;
    debugAuthorizationReader = null;
    debugDisableWindowCloseHandler = false;
    debugNow = null;
  }

  bool _isDownloading = false;
  bool _downloadApplied = false;

  bool get isDownloading => _isDownloading;

  bool _isUploading = false;

  bool get isUploading => _isUploading;

  bool get isSyncing => _isUploading || _isDownloading;

  Future<Res<bool>>? _activeTask;

  Future<Res<bool>>? _pendingTask;

  _DataSyncTask? _activeTaskType;
  int? _activeGeneration;

  _DataSyncTask? _pendingTaskType;

  String? _lastError;

  RemoteFileStore? _activeStore;

  String? get lastError => _lastError;

  @override
  void dispose() {
    _disposed = true;
    _scheduleTimer?.cancel();
    _cancelRealtimeUpload();
    RemoteStorageAccounts.instance
      ..canCheckAuthorization = null
      ..readLatestAuthorization = null
      ..onAuthorizationChanged = null;
    appdata.registerSyncDataRequestHandler(null);
    LocalFavoritesManager().removeListener(onDataChanged);
    ComicSourceManager().removeListener(onDataChanged);
    unawaited(_activeStore?.cancelAll() ?? Future.value());
    super.dispose();
  }

  DataSyncStatusSnapshot get statusSnapshot => DataSyncStatusSnapshot(
    isConfigured: hasConfiguration,
    isEnabled: isEnabled,
    isUploading: _isUploading,
    isDownloading: _isDownloading,
    lastSyncTime: (appdata.settings['lastSyncTime'] as int?) ?? 0,
    lastError: _lastError,
  );

  bool get isEnabled => mode != DataSyncMode.manual && hasConfiguration;

  WebDavEndpoint? _validateConfig() {
    var config = appdata.settings['webdav'];
    if (config is! List) {
      return null;
    }
    if (config.isEmpty) {
      return WebDavEndpoint(url: '', user: '', password: '');
    }
    if (config.length != 3 || config.whereType<String>().length != 3) {
      return null;
    }
    return WebDavEndpoint(
      url: config[0] as String,
      user: config[1] as String,
      password: config[2] as String,
    );
  }

  Future<Res<bool>> uploadData() => _requestUpload(automatic: false);

  Future<Res<bool>> _uploadAutomatically() => _requestUpload(automatic: true);

  Future<Res<bool>> _requestUpload({required bool automatic}) async {
    if (automatic && _authorizationPaused) return const Res(true);
    final guard = automatic && _authorizationOnly;
    Future<Res<bool>> run() => _transferSnapshot(
      _DataSyncTask.upload,
      guardAuthorization: guard || automatic && _authorizationOnly,
    );
    _cancelRealtimeUpload();
    if (_activeTaskType == _DataSyncTask.download) {
      return const Res(true);
    }
    if (_activeTask != null) {
      if (_activeTaskType == _DataSyncTask.upload &&
          _activeGeneration == _changeGeneration &&
          _includedAuthorization == _authorizationGeneration) {
        return _activeTask!;
      }
      return _schedulePendingTask(
        _DataSyncTask.upload,
        run,
        automatic: automatic,
      );
    }
    return _startTask(_DataSyncTask.upload, run);
  }

  /// Explicit downloads restore the latest remote snapshot, including an older
  /// or already restored backup. Automatic checks pass [force] as false.
  Future<Res<bool>> downloadData({bool force = true}) async {
    _cancelRealtimeUpload();
    Future<Res<bool>> run() => _downloadDataNow(force: force);
    if (_activeTask != null) {
      return _schedulePendingTask(_DataSyncTask.download, run);
    }
    return _startTask(_DataSyncTask.download, run);
  }

  Future<Res<bool>> _schedulePendingTask(
    _DataSyncTask task,
    Future<Res<bool>> Function() run, {
    bool automatic = false,
  }) {
    if (_pendingTask != null) {
      return Future.value(const Res(true));
    }
    var activeTask = _activeTask!;
    final epoch = _taskEpoch;
    _pendingTaskType = task;
    var pendingTask = activeTask.then(
      (_) {
        _pendingTask = null;
        _pendingTaskType = null;
        if (epoch != _taskEpoch ||
            automatic && (_authorizationPaused || !hasPendingChanges)) {
          return Future<Res<bool>>.value(const Res(true));
        }
        return _startTask(task, run);
      },
      onError: (_) {
        _pendingTask = null;
        _pendingTaskType = null;
        if (epoch != _taskEpoch ||
            automatic && (_authorizationPaused || !hasPendingChanges)) {
          return Future<Res<bool>>.value(const Res(true));
        }
        return _startTask(task, run);
      },
    );
    _pendingTask = pendingTask;
    return pendingTask;
  }

  Future<Res<bool>> _startTask(
    _DataSyncTask task,
    Future<Res<bool>> Function() run,
  ) {
    late Future<Res<bool>> activeTask;
    activeTask = _runTask(task, run).whenComplete(() {
      if (identical(_activeTask, activeTask)) {
        _activeTask = null;
        if (_lastError != null) _cancelRealtimeUpload();
        if (mode == DataSyncMode.scheduled && _pendingTask == null) {
          checkForAutomaticSync();
        } else if (_pendingTask == null &&
            hasPendingChanges &&
            _lastError == null) {
          // 同步通道本身每次上传都轮换时最多补传一次，保留待同步状态供下次触发。
          if (_includedAuthorization != _authorizationGeneration) {
            if (_authFollowUp) return;
            _authFollowUp = true;
          } else {
            _authFollowUp = false;
          }
          _scheduleRealtimeUpload();
        }
      }
    });
    _activeTask = activeTask;
    return activeTask;
  }

  Future<Res<bool>> _runTask(
    _DataSyncTask task,
    Future<Res<bool>> Function() run,
  ) async {
    _activeTaskType = task;
    _isUploading = task == _DataSyncTask.upload;
    _isDownloading = task == _DataSyncTask.download;
    _downloadApplied = false;
    _lastError = null;
    final generation = _changeGeneration;
    _activeGeneration = generation;
    _includedAuthorization = _authorizationGeneration;
    final stopwatch = Stopwatch()..start();
    if (hasConfiguration && !_configuring) {
      appdata.implicitData['webdavSyncLastAttempt'] =
          _now.millisecondsSinceEpoch;
      appdata.writeImplicitData();
    }
    notifyListeners();
    try {
      final result = await run();
      if (result.error) {
        _lastError = result.errorMessage;
      } else if (hasConfiguration &&
          task == _DataSyncTask.upload &&
          generation == _changeGeneration &&
          _includedAuthorization != _authorizationGeneration) {
        // 普通编辑已随本次快照上传，此后只剩上传中发生的授权轮换。
        appdata.implicitData[_authorizationOnlyKey] = true;
        appdata.implicitData['webdavSyncPending'] = true;
      } else if (hasConfiguration &&
          generation == _changeGeneration &&
          _includedAuthorization == _authorizationGeneration &&
          (task == _DataSyncTask.upload || _downloadApplied)) {
        _clearAuthorizationOnly();
        appdata.implicitData['webdavSyncPending'] = false;
        _authFollowUp = false;
      }
      return result;
    } catch (e, s) {
      Log.error(_taskLogTag(task), e, s);
      _lastError = e.toString();
      return Res.error(e.toString());
    } finally {
      _activeTaskType = null;
      _activeGeneration = null;
      _isUploading = false;
      _isDownloading = false;
      if (hasConfiguration && !_configuring && !_disposed) {
        appdata.implicitData['webdavSyncLastAttempt'] =
            _now.millisecondsSinceEpoch;
        appdata.writeImplicitData();
      }
      if (!_disposed) notifyListeners();
      Log.info(
        _taskLogTag(task),
        '同步结束，耗时 ${stopwatch.elapsedMilliseconds} ms',
      );
    }
  }

  String _taskLogTag(_DataSyncTask task) {
    return task == _DataSyncTask.upload ? 'Upload Data' : 'Data Sync';
  }

  Future<File> _exportSnapshot() {
    return debugSnapshotProducer?.call() ??
        exportSyncSnapshot(
          configuring: _configuring,
          authorizationCaptured: () {
            _includedAuthorization = _authorizationGeneration;
          },
        );
  }

  bool _isTaskCurrent(int epoch) => !_disposed && epoch == _taskEpoch;

  Future<Res<bool>> _downloadDataNow({required bool force}) =>
      _transferSnapshot(_DataSyncTask.download, force: force);

  Future<Res<bool>> _transferSnapshot(
    _DataSyncTask task, {
    bool force = true,
    bool guardAuthorization = false,
  }) async {
    final debugTransfer = task == _DataSyncTask.upload
        ? debugUploadOverride
        : debugDownloadOverride;
    if (debugTransfer != null) return debugTransfer();
    final epoch = _taskEpoch;
    RemoteFileStore? store;
    try {
      final location = _remoteLocation;
      late String directory;
      late String target;
      if (location != null) {
        store = RemoteStorageAccounts.instance.storeFor(
          location.accountId,
          optimizeWebDavTransfers: true,
        );
        directory = location.directory;
        target = _storeTarget(location);
      } else {
        final config = _validateConfig();
        if (config == null) {
          return const Res.error('Invalid WebDAV configuration');
        }
        if (!config.isValid) return const Res(true);
        store = _legacyStore(config);
        directory = _remoteDirectory;
        target = _webDavTarget(config);
      }
      _activeStore = store;
      return task == _DataSyncTask.upload
          ? await _uploadToStore(
              store,
              directory,
              target,
              epoch,
              guardAuthorization,
            )
          : await _downloadFromStore(
              store,
              directory,
              target,
              epoch,
              force: force,
            );
    } catch (error, stack) {
      Log.error(_taskLogTag(task), error, stack);
      return Res.error(error.toString());
    } finally {
      if (identical(_activeStore, store)) _activeStore = null;
      if (store is WebDavFileStore) store.close();
      if (store != null) RemoteStorageAccounts.instance.release(store);
    }
  }

  WebDavFileStore _legacyStore(WebDavEndpoint config) => WebDavFileStore(
    StorageAccount(
      id: 'legacy-sync',
      backend: StorageBackend.webdav,
      driver: 'webdav',
      name: 'WebDAV',
      authorization: {
        'url': config.url,
        'user': config.user,
        'password': config.password,
      },
    ),
    client: debugClientFactory?.call(config),
    optimizeTransfers: true,
  );

  Future<Res<bool>> _uploadToStore(
    RemoteFileStore store,
    String directory,
    String target,
    int epoch,
    bool guardAuthorization,
  ) async {
    File? data;
    final previousVersion = appdata.settings['dataVersion'] as int;
    int? uploadingVersion;
    var uploaded = false;
    final stopwatch = Stopwatch()..start();
    try {
      late List<RemoteEntry> files;
      try {
        files = await store.list(directory, refresh: true);
      } on RemoteStorageException catch (error) {
        if (error.code != 'not_found') rethrow;
        await store.mkdir(directory);
        files = await store.list(directory, refresh: true);
      }
      Log.info('Upload Data', '读取目录耗时 ${stopwatch.elapsedMilliseconds} ms');
      if (!_isTaskCurrent(epoch)) return const Res(true);
      final names = files
          .where((file) => !file.isDirectory)
          .map((file) => file.name)
          .toList();
      if (guardAuthorization &&
          _hasUnmergedSnapshot(files, target, previousVersion)) {
        // 授权变更不能替用户决定如何合并另一台设备的整包数据。
        _cancelRealtimeUpload();
        appdata.implicitData[_authorizationPausedKey] = true;
        await appdata.writeImplicitData();
        return Res.error(
          'A newer or conflicting snapshot is available. Sync manually to resolve it.'
              .tl,
        );
      }
      uploadingVersion = _nextSnapshotVersion(previousVersion, names);
      appdata.settings['dataVersion'] = uploadingVersion;
      await appdata.saveData(false);
      stopwatch.reset();
      _includedAuthorization = _authorizationGeneration;
      data = await _exportSnapshot();
      final length = await data.length();
      Log.info(
        'Upload Data',
        '生成快照耗时 ${stopwatch.elapsedMilliseconds} ms，大小 $length 字节',
      );
      if (!_isTaskCurrent(epoch)) return const Res(true);
      final filename = _snapshotName(uploadingVersion);
      final path = '${normalizeRemoteDirectory(directory)}$filename';
      stopwatch.reset();
      if (syncStorageAccountsEnabled) {
        RemoteStorageAccounts.instance.checkAuthorizationForExport();
      }
      await store.upload(data.path, path);
      uploaded = true;
      Log.info('Upload Data', '上传快照耗时 ${stopwatch.elapsedMilliseconds} ms');
      if (!_isTaskCurrent(epoch)) return const Res(true);
      await _rememberSnapshot(target, filename, _snapshotIdentity(filename));
      appdata.settings['lastSyncTime'] = _now.millisecondsSinceEpoch;
      await appdata.saveData(false);
      await _cleanupSnapshots(store, directory, target, names, filename, epoch);
      return const Res(true);
    } finally {
      if (!uploaded &&
          uploadingVersion != null &&
          appdata.settings['dataVersion'] == uploadingVersion) {
        appdata.settings['dataVersion'] = previousVersion;
        await appdata.saveData(false);
      }
      if (data != null) await data.deleteIgnoreError();
    }
  }

  bool _hasUnmergedSnapshot(
    List<RemoteEntry> files,
    String target,
    int version,
  ) {
    final last = appdata.implicitData['webdavLastBackup'];
    for (final file in files) {
      if (file.isDirectory) continue;
      final counter = _snapshotVersion(file.name)?.$2;
      if (counter == null || counter < version) continue;
      if (counter > version ||
          last is! Map ||
          last['target'] != target ||
          last['name'] != file.name ||
          last['identity'] !=
              _snapshotIdentity(
                file.name,
                eTag: file.eTag,
                modifiedAt: file.modifiedAt,
                size: file.size,
              )) {
        return true;
      }
    }
    return false;
  }

  Future<void> _cleanupSnapshots(
    RemoteFileStore store,
    String directory,
    String target,
    List<String> names,
    String uploaded,
    int epoch,
  ) async {
    final previous = appdata.implicitData['webdavLastCleanup'];
    final lastTime = previous is Map && previous['target'] == target
        ? previous['time']
        : null;
    final elapsed = lastTime is int
        ? _now.difference(DateTime.fromMillisecondsSinceEpoch(lastTime))
        : null;
    final count =
        names.where((name) => _snapshotVersion(name) != null).length + 1;
    if (elapsed != null &&
        !elapsed.isNegative &&
        elapsed < _cleanupInterval &&
        count < _cleanupSnapshotLimit) {
      return;
    }
    final stopwatch = Stopwatch()..start();
    try {
      // 只清理本次上传前已看到的旧快照，不再次列目录或触碰并发新快照。
      final obsolete = _snapshotsToPrune(names, uploaded);
      for (final name in obsolete) {
        if (!_isTaskCurrent(epoch)) return;
        await store.delete('${normalizeRemoteDirectory(directory)}$name');
      }
      if (!_isTaskCurrent(epoch)) return;
      appdata.implicitData['webdavLastCleanup'] = {
        'target': target,
        'time': _now.millisecondsSinceEpoch,
      };
      await appdata.writeImplicitData();
      Log.info(
        'Upload Data',
        '清理 ${obsolete.length} 份旧快照，耗时 ${stopwatch.elapsedMilliseconds} ms',
      );
    } catch (error, stack) {
      Log.error('Upload Data', '清理旧快照失败：$error', stack);
    }
  }

  Future<Res<bool>> _downloadFromStore(
    RemoteFileStore store,
    String directory,
    String target,
    int epoch, {
    required bool force,
  }) async {
    File? localFile;
    try {
      final files = await store.list(directory, refresh: true);
      if (!_isTaskCurrent(epoch)) return const Res(true);
      final file = _latestSnapshot(files);
      if (file == null) return const Res.error('No data file found');
      final identity = _snapshotIdentity(
        file.name,
        eTag: file.eTag,
        modifiedAt: file.modifiedAt,
        size: file.size,
      );
      if (!force &&
          _shouldSkipSnapshot(
            target,
            file.name,
            identity,
            hasMetadata:
                file.eTag?.isNotEmpty == true || file.modifiedAt != null,
          )) {
        return const Res(true);
      }
      localFile = File(FilePath.join(App.cachePath, file.name));
      await store.download(file.path, localFile.path);
      if (!_isTaskCurrent(epoch)) return const Res(true);
      await importAppData(
        localFile,
        checkVersion: true,
        allowSameOrOlderVersion: true,
      );
      _downloadApplied = true;
      if (!_isTaskCurrent(epoch)) return const Res(true);
      await _rememberSnapshot(target, file.name, identity);
      HistoryManager().notifyChanges();
      LocalFavoritesManager().notifyChanges();
      ImageFavoriteManager().notifyChanges();
      appdata.settings['lastSyncTime'] = _now.millisecondsSinceEpoch;
      await appdata.saveData(false);
      return const Res(true);
    } finally {
      if (localFile != null) await localFile.deleteIgnoreError();
    }
  }

  static RemoteEntry? _latestSnapshot(List<RemoteEntry> files) {
    final snapshots =
        files
            .where(
              (item) =>
                  !item.isDirectory && _snapshotVersion(item.name) != null,
            )
            .toList()
          ..sort((a, b) => _compareSnapshotNames(b.name, a.name));
    return snapshots.firstOrNull;
  }

  static (int, int)? _snapshotVersion(String name) {
    final match = RegExp(r'^(\d+)-(\d+)(?:-(.+))?\.venera$').firstMatch(name);
    if (match == null) return null;
    final day = int.tryParse(match.group(1)!);
    final version = int.tryParse(match.group(2)!);
    return day == null || version == null ? null : (day, version);
  }

  static int _compareSnapshotNames(String left, String right) {
    final a = _snapshotVersion(left)!;
    final b = _snapshotVersion(right)!;
    final version = a.$2.compareTo(b.$2);
    if (version != 0) return version;
    final day = a.$1.compareTo(b.$1);
    return day != 0 ? day : left.compareTo(right);
  }

  String _snapshotName(int version) {
    final now = _now;
    final day = now.millisecondsSinceEpoch ~/ 86400000;
    final time = now.microsecondsSinceEpoch.toString().padLeft(20, '0');
    final id = const Uuid().v4().replaceAll('-', '');
    return '$day-$version-$time-$id.venera';
  }

  static int _nextSnapshotVersion(int current, Iterable<String> names) {
    for (final name in names) {
      final version = _snapshotVersion(name)?.$2;
      if (version != null && version > current) current = version;
    }
    return current + 1;
  }

  static List<String> _snapshotsToPrune(
    Iterable<String> names,
    String uploaded,
  ) {
    final current = _snapshotVersion(uploaded)!;
    final snapshots =
        names.where((name) => _snapshotVersion(name) != null).toSet()
          ..add(uploaded);
    final obsolete = snapshots.where((name) {
      final version = _snapshotVersion(name)!;
      return version.$1 == current.$1 && version.$2 < current.$2;
    }).toList();
    final remaining =
        snapshots.where((name) => !obsolete.contains(name)).toList()
          ..sort(_compareSnapshotNames);
    // Concurrent writers can share a counter. Keep all such snapshots, even
    // when that temporarily exceeds the normal ten-backup retention limit.
    final older = remaining.where(
      (name) => _snapshotVersion(name)!.$2 < current.$2,
    );
    final excess = remaining.length - 10;
    if (excess > 0) obsolete.addAll(older.take(excess));
    return obsolete;
  }

  static bool _hasUniqueSnapshotName(String name) =>
      RegExp(r'^\d+-\d+-\d{20}-[0-9a-f]{32}\.venera$').hasMatch(name);

  static String _snapshotIdentity(
    String name, {
    String? eTag,
    int? modifiedAt,
    int? size,
  }) => jsonEncode([
    name,
    if (!_hasUniqueSnapshotName(name)) ...[eTag, modifiedAt, size],
  ]);

  static String _webDavTarget(WebDavEndpoint endpoint) => sha256
      .convert(
        utf8.encode(
          jsonEncode(['webdav', endpoint.url, endpoint.user, _remoteDirectory]),
        ),
      )
      .toString();

  static String _storeTarget(RemoteLocation location) => sha256
      .convert(
        utf8.encode(jsonEncode(['store', location.normalized().toJson()])),
      )
      .toString();

  bool _shouldSkipSnapshot(
    String target,
    String name,
    String identity, {
    required bool hasMetadata,
  }) {
    final version = _snapshotVersion(name)!.$2;
    final current = appdata.settings['dataVersion'] as int;
    if (version < current) return true;
    final previous = appdata.implicitData['webdavLastBackup'];
    return previous is Map &&
        previous['target'] == target &&
        (_hasUniqueSnapshotName(name) || hasMetadata) &&
        previous['identity'] == identity;
  }

  Future<void> _rememberSnapshot(
    String target,
    String name,
    String identity,
  ) async {
    appdata.implicitData['webdavLastBackup'] = {
      'target': target,
      'name': name,
      'identity': identity,
    };
    await appdata.writeImplicitData();
  }
}
