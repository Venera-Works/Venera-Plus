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
    _initialTarget = _target;
    _upgradeLocationKey();
    RemoteStorageAccounts.instance
      ..canCheckAuthorization = _canReadAuthorization
      ..readLatestAuthorization = _readAuthorization
      ..onAuthorizationChanged = _authorizationChanged;
    appdata.registerSyncDataRequestHandler(({domains}) => onDataChanged());
    configureHistoryDataPendingHandler(onDataChanged);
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
    final target = _target;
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
        _target == target;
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
  static const _pausesKey = 'webdavSyncPauses';
  static const _noBaseline =
      'Auto sync paused. No confirmed snapshot for this target.';
  static const _missing =
      'Auto sync paused. The confirmed snapshot is missing or changed.';
  static const _fork =
      'Auto sync paused. Multiple snapshots share the latest version.';
  static const _diverged =
      'Auto sync paused. Both local and cloud data have changed.';
  static const _edited = 'Restore stopped. Local data changed during download.';
  static const _remoteChanged =
      'Restore stopped. The cloud snapshot changed during download.';
  static const _verification =
      'Auto sync paused. The uploaded snapshot could not be verified.';

  static const _confirmedTargetKey = 'webdavSyncTarget';
  late final String? _initialTarget;

  /// The account editor preserves IDs across server and username changes.
  /// Compare against the last confirmed binding, never a rotating credential.
  bool needsInitialTransfer(RemoteLocation location) {
    final last = appdata.implicitData['webdavLastBackup'];
    final confirmed =
        appdata.implicitData[_confirmedTargetKey] ??
        (last is Map ? last['target'] : null) ??
        _initialTarget;
    return confirmed != _storeTarget(location);
  }

  String? get _target {
    final location = _remoteLocation;
    if (location != null) return _storeTarget(location);
    final config = _validateConfig();
    return config != null && config.isValid ? _webDavTarget(config) : null;
  }

  Map get _pauses {
    final value = appdata.implicitData[_pausesKey];
    return value is Map ? value : const {};
  }

  String? get pauseReason {
    final reason = _pauses[_target];
    if (reason is String) return reason.tl;
    // Older clients only persisted a flag for authorization conflicts.
    if (appdata.implicitData[_authorizationPausedKey] == true &&
        _pauses.isEmpty) {
      return 'A newer or conflicting snapshot is available. Sync manually to resolve it.'
          .tl;
    }
    return null;
  }

  bool get _automaticPaused => pauseReason != null;

  Future<Res<bool>> _pause(
    String target,
    String reason, {
    bool pending = false,
  }) async {
    _cancelRealtimeUpload();
    _scheduleTimer?.cancel();
    appdata.implicitData[_pausesKey] = {..._pauses, target: reason};
    if (_authorizationOnly) {
      appdata.implicitData[_authorizationPausedKey] = true;
    }
    if (pending) appdata.implicitData['webdavSyncPending'] = true;
    await appdata.writeImplicitData();
    return Res.error(reason.tl);
  }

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
        _applyingSnapshot ||
        isAppDataImportNotification ||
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
        _automaticPaused ||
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
      !_automaticPaused &&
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
      _pausesKey,
      _confirmedTargetKey,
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
      appdata.implicitData[_confirmedTargetKey] = _target;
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
          !_automaticPaused &&
          !_isDownloading) {
        await _uploadAutomatically();
      }
      await _waitForTask(_DataSyncTask.upload);
    } while (isEnabled &&
        mode == DataSyncMode.realtime &&
        hasPendingChanges &&
        !_isDownloading &&
        !_authFollowUp &&
        !_automaticPaused &&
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
  bool _applyingSnapshot = false;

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

  String? _errorTarget;
  String? get lastError =>
      (_errorTarget == _target ? _lastError : null) ?? pauseReason;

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
    configureHistoryDataPendingHandler(null);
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
    lastError: lastError,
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
    if (automatic && _automaticPaused) return const Res(true);
    Future<Res<bool>> run() =>
        _transferSnapshot(_DataSyncTask.upload, automatic: automatic);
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
    if (!force && _automaticPaused) return const Res(true);
    if (!force && hasPendingChanges) return _uploadAutomatically();
    _cancelRealtimeUpload();
    Future<Res<bool>> run() =>
        _transferSnapshot(_DataSyncTask.download, automatic: !force);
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
            automatic && (_automaticPaused || !hasPendingChanges)) {
          return Future<Res<bool>>.value(const Res(true));
        }
        return _startTask(task, run);
      },
      onError: (_) {
        _pendingTask = null;
        _pendingTaskType = null;
        if (epoch != _taskEpoch ||
            automatic && (_automaticPaused || !hasPendingChanges)) {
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
    _lastError = null;
    _errorTarget = _target;
    _activeGeneration = _changeGeneration;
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

  void _acknowledgeChanges() {
    if (!hasConfiguration || _activeGeneration != _changeGeneration) return;
    if (_includedAuthorization != _authorizationGeneration) {
      // An authorization rotation after export still needs a follow-up.
      if (_isUploading) {
        appdata.implicitData[_authorizationOnlyKey] = true;
        appdata.implicitData['webdavSyncPending'] = true;
      }
      return;
    }
    _clearAuthorizationOnly();
    appdata.implicitData['webdavSyncPending'] = false;
    _authFollowUp = false;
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

  Future<Res<bool>> _transferSnapshot(
    _DataSyncTask task, {
    required bool automatic,
  }) async {
    if (automatic && _automaticPaused) return const Res(true);
    final debugTransfer = task == _DataSyncTask.upload
        ? debugUploadOverride
        : debugDownloadOverride;
    if (debugTransfer != null) {
      final result = await debugTransfer();
      if (result.success && task == _DataSyncTask.upload) _acknowledgeChanges();
      return result;
    }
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
      final uploading = task == _DataSyncTask.upload;
      List<RemoteEntry> files;
      try {
        files = await store.list(directory, refresh: true);
      } on RemoteStorageException catch (error) {
        if (!error.isNotFound) rethrow;
        if (automatic && _baseline(target) != null) {
          if (!_isTaskCurrent(epoch) || _target != target) {
            return const Res(true);
          }
          return await _pause(target, _missing);
        }
        if (!uploading) {
          return automatic
              ? const Res(true)
              : const Res.error('No data file found');
        }
        if (!_isTaskCurrent(epoch) || _target != target) {
          return const Res(true);
        }
        await store.mkdir(directory);
        files = await store.list(directory, refresh: true);
      }
      if (!_isTaskCurrent(epoch) || _target != target) {
        return const Res(true);
      }
      final latest = _latestSnapshot(files);
      if (automatic) {
        final conflict = _conflict(files, target, latest);
        if (conflict != null) return await _pause(target, conflict);
        final baseline = _baseline(target);
        if (baseline != null) {
          final common = files.singleWhere(
            (file) => !file.isDirectory && file.name == baseline['name'],
          );
          final matches = await _matchesBaseline(
            store,
            directory,
            baseline,
            common,
          );
          if (!_isTaskCurrent(epoch) || _target != target) {
            return const Res(true);
          }
          if (!matches) return await _pause(target, _missing);
        }
        // A check that started clean must not turn into a restore after an edit.
        if (uploading
            ? !hasPendingChanges
            : (latest == null || _baseline(target)?['name'] == latest.name)) {
          return const Res(true);
        }
      }
      if (uploading) {
        return await _uploadToStore(
          store,
          directory,
          target,
          epoch,
          files,
          automatic: automatic,
        );
      }
      if (latest == null) return const Res.error('No data file found');
      return await _downloadFromStore(
        store,
        directory,
        target,
        epoch,
        files,
        latest,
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
    List<RemoteEntry> files, {
    required bool automatic,
  }) async {
    File? data;
    final previousVersion = appdata.settings['dataVersion'] as int;
    final names = files
        .where((file) => !file.isDirectory)
        .map((file) => file.name);
    final uploadingVersion = _nextSnapshotVersion(previousVersion, names);
    var committed = false;
    final stopwatch = Stopwatch()..start();
    try {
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
      if (!_isTaskCurrent(epoch) || _target != target) {
        return const Res(true);
      }
      final filename = _snapshotName(uploadingVersion);
      final path = '${normalizeRemoteDirectory(directory)}$filename';
      final digest = await sha256.bind(data.openRead()).first;
      if (!_isTaskCurrent(epoch) || _target != target) {
        return const Res(true);
      }
      if (automatic) {
        // Export can take minutes. Recheck before making any cloud write.
        final current = await store.list(directory, refresh: true);
        if (!_isTaskCurrent(epoch) || _target != target) {
          return const Res(true);
        }
        if (!_sameSnapshots(files, current)) {
          return await _pause(
            target,
            _conflict(current, target, _latestSnapshot(current)) ?? _diverged,
          );
        }
      }
      if (syncStorageAccountsEnabled) {
        RemoteStorageAccounts.instance.checkAuthorizationForExport();
      }
      if (store.account.backend == StorageBackend.webdav) {
        if (store is! ConditionalRemoteFileStore) {
          throw UnsupportedError('WebDAV requires conditional creation');
        }
        await store.uploadCreateOnly(data.path, path);
      } else {
        await store.upload(data.path, path);
      }
      if (!_isTaskCurrent(epoch) || _target != target) {
        return const Res(true);
      }
      final resolving = _automaticPaused;
      final preserve = automatic
          ? (_baseline(target)?['name'] as String?)
          : null;
      late final List<RemoteEntry> after;
      try {
        final readBack = await _readDigest(store, path);
        if (!_isTaskCurrent(epoch) || _target != target) {
          return const Res(true);
        }
        if (readBack != (length, digest.toString()) || length == 0) {
          return await _pause(target, _verification, pending: true);
        }
        after = await store.list(directory, refresh: true);
        if (!_isTaskCurrent(epoch) || _target != target) {
          return const Res(true);
        }
        final uploaded = after
            .where((e) => !e.isDirectory && e.name == filename)
            .singleOrNull;
        // webdav_client reports 0 when PROPFIND omits getcontentlength.
        // The actual downloaded byte count and SHA-256 must always match.
        if (uploaded == null ||
            ((uploaded.size ?? 0) > 0 && uploaded.size != length)) {
          return await _pause(target, _verification, pending: true);
        }
        if (_heads(after, uploaded).length != 1) {
          return await _pause(target, _fork, pending: true);
        }
        // Local counters can be ahead of this target. Another writer may
        // have advanced the old head without overtaking our new counter.
        if (_latestSnapshot(after)?.name != filename ||
            !_sameSnapshots(
              files,
              after.where((entry) => entry.name != filename),
            )) {
          return await _pause(target, _diverged, pending: true);
        }
        await _rememberSnapshot(
          target,
          uploaded,
          digest: readBack.$2,
          size: readBack.$1,
        );
        committed = true;
      } catch (error, stack) {
        Log.error('Upload Data', error, stack);
        if (!_isTaskCurrent(epoch) || _target != target) {
          return const Res(true);
        }
        return await _pause(target, _verification, pending: true);
      }
      // Keep disputed history on manual resolution. Retention cannot undo
      // an already verified transfer, even when the server refuses DELETE.
      if (!resolving && _isTaskCurrent(epoch)) {
        try {
          await _cleanupSnapshots(
            store,
            directory,
            target,
            files,
            after,
            filename,
            epoch,
            preserve: preserve,
          );
        } catch (error) {
          Log.warning('Upload Data', '跳过旧快照清理：$error');
        }
      }
      return const Res(true);
    } finally {
      if (!committed && appdata.settings['dataVersion'] == uploadingVersion) {
        appdata.settings['dataVersion'] = previousVersion;
        await appdata.saveData(false);
      }
      if (data != null) await data.deleteIgnoreError();
    }
  }

  Future<(int, String)> _readDigest(RemoteFileStore store, String path) async {
    final copy = File(
      FilePath.join(App.cachePath, 'verify-${const Uuid().v4()}.venera'),
    );
    try {
      await store.download(path, copy.path);
      return (
        await copy.length(),
        (await sha256.bind(copy.openRead()).first).toString(),
      );
    } finally {
      await copy.deleteIgnoreError();
    }
  }

  static String? _strongTag(RemoteEntry file) {
    final value = file.eTag;
    return value != null && RegExp(r'^"[^"\x00-\x20\x7f]+"$').hasMatch(value)
        ? value
        : null;
  }

  Future<bool> _matchesBaseline(
    RemoteFileStore store,
    String directory,
    Map last,
    RemoteEntry file,
  ) async {
    final size = last['size'];
    final listed = file.size;
    // webdav_client uses zero when PROPFIND omitted getcontentlength.
    if (size is int &&
        listed != null &&
        listed != size &&
        (listed != 0 || store.account.backend != StorageBackend.webdav)) {
      return false;
    }
    final tag = _strongTag(file);
    final digest = last['digest'];
    if (digest is String && tag != null && tag == last['eTag']) return true;
    // A name-only legacy record can be upgraded once. Without a strong
    // validator even an unchanged length and timestamp cannot prove equality.
    final path = '${normalizeRemoteDirectory(directory)}${file.name}';
    late final (int, String) bytes;
    try {
      bytes = await _readDigest(store, path);
    } on RemoteStorageException catch (error) {
      if (error.isNotFound) return false;
      rethrow;
    }
    final (length, hash) = bytes;
    if (length <= 0 ||
        (size is int && size != length) ||
        (digest != null && digest != hash)) {
      return false;
    }
    if ((digest == null || tag != last['eTag'] || size == null) &&
        identical(last, appdata.implicitData['webdavLastBackup']) &&
        last['target'] == _target) {
      final updated = {
        ...last,
        'digest': hash,
        'size': length,
        'identity': _identity(file),
      }..remove('eTag');
      if (tag != null) updated['eTag'] = tag;
      appdata.implicitData['webdavLastBackup'] = updated;
      await appdata.writeImplicitData();
    }
    return true;
  }

  static Map? _baseline(String target) {
    final last = appdata.implicitData['webdavLastBackup'];
    return last is Map && last['target'] == target ? last : null;
  }

  static String _identity(RemoteEntry file) => _snapshotIdentity(
    file.name,
    eTag: file.eTag,
    modifiedAt: file.modifiedAt,
    size: file.size,
  );

  static bool _sameSnapshots(
    Iterable<RemoteEntry> before,
    Iterable<RemoteEntry> after,
  ) {
    List<String> identities(Iterable<RemoteEntry> entries) => [
      for (final entry in entries)
        if (!entry.isDirectory && _snapshotVersion(entry.name) != null)
          jsonEncode([entry.name, entry.eTag, entry.modifiedAt, entry.size]),
    ]..sort();
    return listEquals(identities(before), identities(after));
  }

  static List<String> _heads(List<RemoteEntry> files, RemoteEntry latest) {
    final version = _snapshotVersion(latest.name)!.$2;
    return [
      for (final file in files)
        if (!file.isDirectory && _snapshotVersion(file.name)?.$2 == version)
          _identity(file),
    ]..sort();
  }

  String? _conflict(
    List<RemoteEntry> files,
    String target,
    RemoteEntry? latest,
  ) {
    final last = _baseline(target);
    if (latest == null) return last == null ? null : _missing;
    final heads = _heads(files, latest);
    // An explicit restore acknowledges exactly the forks shown at that point.
    final confirmed = last?['heads'];
    if (heads.length > 1 &&
        (last?['name'] != latest.name ||
            confirmed is! List ||
            !listEquals(confirmed, heads))) {
      return _fork;
    }
    if (last == null) return _noBaseline;
    final common = files
        .where((file) => !file.isDirectory && file.name == last['name'])
        .singleOrNull;
    if (common == null || _snapshotVersion(common.name) == null) {
      return _missing;
    }
    if (last['digest'] == null) {
      if (last['identity'] != null && _identity(common) != last['identity']) {
        return _missing;
      }
      if (!_hasUniqueSnapshotName(common.name) &&
          (last['identity'] == null ||
              (common.eTag?.isNotEmpty != true && common.modifiedAt == null))) {
        return _noBaseline;
      }
    }
    if (latest.name != common.name && hasPendingChanges) return _diverged;
    return null;
  }

  Future<void> _cleanupSnapshots(
    RemoteFileStore store,
    String directory,
    String target,
    List<RemoteEntry> files,
    List<RemoteEntry> after,
    String uploaded,
    int epoch, {
    required String? preserve,
  }) async {
    final previous = appdata.implicitData['webdavLastCleanup'];
    final lastTime = previous is Map && previous['target'] == target
        ? previous['time']
        : null;
    final elapsed = lastTime is int
        ? _now.difference(DateTime.fromMillisecondsSinceEpoch(lastTime))
        : null;
    final names = files
        .where((file) => !file.isDirectory)
        .map((file) => file.name);
    final count =
        names.where((name) => _snapshotVersion(name) != null).length + 1;
    if (elapsed != null &&
        !elapsed.isNegative &&
        elapsed < _cleanupInterval &&
        count < _cleanupSnapshotLimit) {
      return;
    }
    // A clean peer still needs the previous common snapshot to recognize
    // this automatic upload as a remote-only change.
    final obsolete = _snapshotsToPrune(names, uploaded)..remove(preserve);
    if (obsolete.isNotEmpty) {
      // RemoteFileStore.delete has no precondition. Never use it as a fallback.
      if (store.account.backend != StorageBackend.webdav ||
          store is! ConditionalRemoteFileStore) {
        Log.info('Upload Data', '存储后端不支持条件删除，保留旧快照');
        return;
      }
      final plan = <String, String>{};
      for (final name in obsolete) {
        final before = files.where((f) => f.name == name).single;
        final current = after.where((f) => f.name == name).single;
        final tag = _strongTag(before);
        if (current.isDirectory || tag == null || tag != current.eTag) {
          Log.info('Upload Data', '缺少一致的强 ETag，保留旧快照');
          continue;
        }
        plan['${normalizeRemoteDirectory(directory)}$name'] = tag;
      }
      for (final entry in plan.entries) {
        if (!_isTaskCurrent(epoch) || _target != target) return;
        await store.deleteIfMatch(entry.key, entry.value);
      }
    }
    if (!_isTaskCurrent(epoch)) return;
    appdata.implicitData['webdavLastCleanup'] = {
      'target': target,
      'time': _now.millisecondsSinceEpoch,
    };
    await appdata.writeImplicitData();
  }

  Future<Res<bool>> _downloadFromStore(
    RemoteFileStore store,
    String directory,
    String target,
    int epoch,
    List<RemoteEntry> files,
    RemoteEntry file,
  ) async {
    final localFile = File(
      FilePath.join(App.cachePath, 'restore-${const Uuid().v4()}.venera'),
    );
    try {
      await store.download(
        '${normalizeRemoteDirectory(directory)}${file.name}',
        localFile.path,
      );
      if (!_isTaskCurrent(epoch)) return const Res(true);
      final size = await localFile.length();
      if (size == 0 || ((file.size ?? 0) > 0 && file.size != size)) {
        return await _pause(target, _remoteChanged);
      }
      final digest = (await sha256.bind(localFile.openRead()).first).toString();
      final after = await store.list(directory, refresh: true);
      if (!_isTaskCurrent(epoch)) return const Res(true);
      final heads = _heads(files, file);
      if (!_sameSnapshots(files, after)) {
        return await _pause(target, _remoteChanged);
      }
      // Check once after the transfer and again after extraction and account
      // preflight, immediately before closing or changing local data.
      bool current() => _isTaskCurrent(epoch) && _target == target;
      final saved = await drainSnapshotWrites();
      if (!current()) return const Res(true);
      if (_activeGeneration != _changeGeneration || !saved) {
        return await _pause(target, _edited, pending: true);
      }
      try {
        await importAppData(
          localFile,
          checkVersion: true,
          allowSameOrOlderVersion: true,
          canApply: () => current() && _activeGeneration == _changeGeneration,
        );
      } on SnapshotApplyCancelled {
        if (!current()) return const Res(true);
        return await _pause(target, _edited, pending: true);
      }
      if (!current()) return const Res(true);
      _applyingSnapshot = true;
      try {
        HistoryManager().notifyChanges();
        LocalFavoritesManager().notifyChanges();
        ImageFavoriteManager().notifyChanges();
      } finally {
        _applyingSnapshot = false;
      }
      await _rememberSnapshot(
        target,
        file,
        heads: heads,
        digest: digest,
        size: size,
      );
      return const Res(true);
    } finally {
      await localFile.deleteIgnoreError();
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
    if (name.contains('/') ||
        name.contains(r'\') ||
        name.contains('%') ||
        name.contains('?') ||
        name.contains('#')) {
      return null;
    }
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

  static String _storeTarget(RemoteLocation location) {
    final account = RemoteStorageAccounts.instance.account(location.accountId);
    final auth = account?.authorization ?? const <String, dynamic>{};
    // Only include stable addressing fields. Never use passwords, cookies,
    // OAuth access/refresh tokens or authorization revision counters.
    final identity = <String, String>{};
    for (final key in const [
      'url',
      'endpoint',
      'server',
      'base_url',
      'root',
      'root_path',
      'root_folder_id',
      'root_id',
      'drive_id',
      'user',
      'username',
      'user_id',
      'uid',
      'account_id',
      'email',
      'principal',
      'tenant_id',
    ]) {
      final value = auth[key]?.toString().trim();
      if (value == null || value.isEmpty) continue;
      identity[key] = switch (key) {
        'url' ||
        'endpoint' ||
        'server' ||
        'base_url' => normalizeWebDavEndpointUrl(value),
        'root' || 'root_path' => normalizeRemoteDirectory(value),
        _ => value,
      };
    }
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'store',
              location.normalized().toJson(),
              account?.backend.name,
              account?.driver,
              identity,
            ]),
          ),
        )
        .toString();
  }

  void _upgradeLocationKey() {
    final location = _remoteLocation;
    if (location == null || !hasConfiguration) return;
    final implicit = appdata.implicitData;
    if (implicit[_confirmedTargetKey] != null) return;
    // Opening a manual settings page without any previous sync is read-only.
    if (mode == DataSyncMode.manual &&
        implicit['webdavLastBackup'] == null &&
        _pauses.isEmpty &&
        implicit[_authorizationPausedKey] != true) {
      return;
    }
    final old = sha256
        .convert(
          utf8.encode(jsonEncode(['store', location.normalized().toJson()])),
        )
        .toString();
    final last = implicit['webdavLastBackup'];
    final current = _storeTarget(location);
    if (last is Map && last['target'] == old) {
      implicit['webdavLastBackup'] = {...last, 'target': current};
    }
    if (_pauses.containsKey(old)) {
      implicit[_pausesKey] = {..._pauses, current: _pauses[old]}..remove(old);
    } else if (_pauses.isEmpty && implicit[_authorizationPausedKey] == true) {
      implicit[_pausesKey] = {current: _diverged};
    }
    implicit[_confirmedTargetKey] = last is Map && last['target'] != old
        ? last['target']
        : current;
    // The next attempt or configuration save persists the migrated identity.
  }

  Future<void> _rememberSnapshot(
    String target,
    RemoteEntry file, {
    List<String>? heads,
    required String digest,
    required int size,
  }) async {
    final implicit = appdata.implicitData;
    final oldTime = appdata.settings['lastSyncTime'];
    final keys = [
      'webdavLastBackup',
      _confirmedTargetKey,
      _pausesKey,
      _authorizationPausedKey,
      _authorizationOnlyKey,
      'webdavSyncPending',
    ];
    final previous = {
      for (final key in keys)
        if (implicit.containsKey(key)) key: implicit[key],
    };
    try {
      appdata.settings['lastSyncTime'] = _now.millisecondsSinceEpoch;
      await appdata.saveData(false);
      implicit[_confirmedTargetKey] = target;
      implicit['webdavLastBackup'] = {
        'target': target,
        'name': file.name,
        'identity': _identity(file),
        if (heads != null && heads.length > 1) 'heads': heads,
        'digest': digest,
        'size': size,
        'eTag': ?_strongTag(file),
      };
      if (_pauses.containsKey(target)) {
        implicit[_pausesKey] = {..._pauses}..remove(target);
      }
      implicit.remove(_authorizationPausedKey);
      _acknowledgeChanges();
      await appdata.writeImplicitData();
    } catch (_) {
      for (final key in keys) {
        implicit.remove(key);
      }
      implicit.addAll(previous);
      if (_activeGeneration != _changeGeneration ||
          _includedAuthorization != _authorizationGeneration) {
        implicit['webdavSyncPending'] = true;
        if (_activeGeneration != _changeGeneration) {
          implicit.remove(_authorizationOnlyKey);
        }
      }
      appdata.settings['lastSyncTime'] = oldTime;
      rethrow;
    }
  }
}
