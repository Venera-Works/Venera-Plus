import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/window_frame.dart';
import 'package:venera_plus/features/sync/app_data_transfer.dart';
import 'package:venera_plus/features/sync/comic_backup.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/app_exit.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/appdata_sync_policy.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/network/webdav.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'package:webdav_client/webdav_client.dart' as dav;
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
  static const _realtimeDelay = Duration(seconds: 5);
  static const _realtimeMaxWait = Duration(seconds: 30);
  static const _readingDelay = Duration(seconds: 30);
  static const _readingInterval = Duration(minutes: 2);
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
    configureHistoryDataPendingHandler(
      onReadingChanged,
      committedHandler: onDataChanged,
    );
    LocalFavoritesManager().addListener(onDataChanged);
    ComicSourceManager().syncChanges.addListener(onDataChanged);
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
  static const _initialChanged =
      'Sync data changed during setup. Save again to retry.';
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
    final conflict = _conflictPauseReason;
    if (conflict != null) return conflict;
    if (appdata.implicitData[_confirmedTargetKey] == '' && hasConfiguration) {
      return 'Confirm the restored sync location before syncing automatically.'
          .tl;
    }
    return null;
  }

  String? get _conflictPauseReason {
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

  void onDataChanged() => _markLocalChange(reading: false);

  void onReadingChanged() => _markLocalChange(reading: true);

  void _markLocalChange({required bool reading}) {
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
    _markPending(reading: reading);
  }

  void _markPending({bool reading = false}) {
    if (!hasPendingChanges) {
      appdata.implicitData['webdavSyncPending'] = true;
      appdata.writeImplicitData();
    }
    if (!_configuring && !_canUploadRealtime) return;
    final now = _now;
    if (reading) {
      _readingChanges = (first: _readingChanges?.first ?? now, last: now);
    } else {
      _otherChanges = (first: _otherChanges?.first ?? now, last: now);
    }
    _scheduleRealtimeUpload();
  }

  bool get _canUploadRealtime =>
      !_disposed &&
      !_configuring &&
      mode == DataSyncMode.realtime &&
      hasConfiguration &&
      !_automaticPaused;

  void _scheduleRealtimeUpload() {
    if (!_canUploadRealtime || _activeTask != null) return;
    final now = _now;
    Duration remaining(DateTime time, Duration delay) {
      final elapsed = now.difference(time);
      return delay - (elapsed.isNegative ? Duration.zero : elapsed);
    }

    Duration earlier(Duration a, Duration b) => a < b ? a : b;

    // 两类修改分别计时，翻页不能重置收藏、设置等普通修改的截止时间。
    Duration? delay;
    if (_readingChanges case final reading?) {
      delay = earlier(
        remaining(reading.last, _readingDelay),
        remaining(reading.first, _readingInterval),
      );
      if (_lastReadingUpload case final last?) {
        final cooldown = remaining(last, _readingInterval);
        if (cooldown > delay) delay = cooldown;
      }
    }
    if (_otherChanges case final other?) {
      final ordinaryDelay = earlier(
        remaining(other.last, _realtimeDelay),
        remaining(other.first, _realtimeMaxWait),
      );
      delay = delay == null ? ordinaryDelay : earlier(delay, ordinaryDelay);
    }
    delay ??= _realtimeDelay;
    if (isAppDataImporting && delay < _realtimeDelay) delay = _realtimeDelay;
    _realtimeTimer?.cancel();
    _realtimeTimer = Timer(delay.isNegative ? Duration.zero : delay, () {
      _realtimeTimer = null;
      unawaited(flushRealtimeUpload());
    });
  }

  /// 阅读结束或应用进入后台时，合并当前待传修改，保留自动同步的冲突保护。
  Future<void> flushRealtimeUpload() async {
    if (!_canUploadRealtime || !hasPendingChanges) return;
    if (_isDownloading) {
      await _waitForTask(_DataSyncTask.download);
      if (!_canUploadRealtime || !hasPendingChanges) return;
    }
    if (isAppDataImporting) {
      _scheduleRealtimeUpload();
      return;
    }
    await _uploadAutomatically();
  }

  void _cancelRealtimeUpload() {
    _realtimeTimer?.cancel();
    _realtimeTimer = null;
    _readingChanges = null;
    _otherChanges = null;
  }

  static DataSyncMode get mode =>
      DataSyncMode.values.byName(appdataSyncMode(appdata.implicitData));

  static const intervalOptions = appdataSyncIntervalOptions;

  static int get intervalMinutes =>
      appdataSyncIntervalMinutes(appdata.implicitData);

  bool get hasConfiguration {
    final location = _remoteLocation;
    return location != null
        ? RemoteStorageAccounts.instance.account(location.accountId) != null
        : _validateConfig()?.isValid == true;
  }

  RemoteLocation? get _remoteLocation =>
      parseAppDataRemoteLocation(appdata.settings[_remoteLocationSetting]);

  bool get hasPendingChanges =>
      appdata.implicitData['webdavSyncPending'] == true;

  Timer? _scheduleTimer;
  Timer? _realtimeTimer;
  Future<void>? _automaticSyncCheck;
  ({DateTime first, DateTime last})? _readingChanges;
  ({DateTime first, DateTime last})? _otherChanges;
  DateTime? _lastReadingUpload;
  bool _disposed = false;
  bool _configuring = false;
  ({String mode, int minutes})? _draftSchedule;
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
      // 等待本地保存期间产生的新编辑已有各自的实时上传期限。
      if (_realtimeTimer != null) return;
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

  /// 本地恢复与同步传输共用导入目录，恢复完成前暂停调度。
  Future<bool> importLocalBackup(File file) async {
    if (_disposed ||
        _configuring ||
        _activeTask != null ||
        _pendingTask != null ||
        isAppDataImporting) {
      return false;
    }
    _configuring = true;
    final epoch = ++_taskEpoch;
    _scheduleTimer?.cancel();
    _cancelRealtimeUpload();
    final previousTarget = _target;
    try {
      await ComicBackupManager.cancelActiveTasks();
      if (!_isTaskCurrent(epoch)) return false;
      await importAppData(
        file,
        restoreSyncPreferences: true,
        canApply: () => _isTaskCurrent(epoch),
        onSyncPreferencesRestored: () async {
          final implicit = appdata.implicitData;
          if (_target != previousTarget) {
            implicit.remove('webdavLastBackup');
            implicit.remove('webdavLastCleanup');
            implicit.remove('webdavSyncLastAttempt');
            // 明确记录未确认，避免下次启动把恢复的位置当成旧版已确认配置。
            implicit[_confirmedTargetKey] = '';
            _clearAuthorizationOnly();
            appdata.settings['lastSyncTime'] = 0;
            await appdata.saveData(false);
          }
          implicit.remove(_authorizationOnlyKey);
          implicit['webdavSyncPending'] = hasConfiguration;
        },
      );
      _changeGeneration++;
      _lastReadingUpload = null;
      _authFollowUp = false;
      return true;
    } finally {
      _resumeAfterConfiguration();
    }
  }

  void _resumeAfterConfiguration() {
    _configuring = false;
    if (_disposed) return;
    _lastRealtimeCheck = _now;
    if (mode == DataSyncMode.scheduled) {
      checkForAutomaticSync();
    } else if (hasPendingChanges) {
      _scheduleRealtimeUpload();
    }
    notifyListeners();
  }

  /// Save a draft only after its initial transfer succeeds. Automatic work is
  /// suspended while validating it, and existing transfers finish first.
  Future<Res<bool>> configure({
    required List<String> config,
    required String excludedFields,
    required DataSyncMode syncMode,
    required int minutes,
    bool? initialUpload,
    Future<bool?> Function()? chooseInitialUpload,
    RemoteLocation? remoteLocation,
  }) async {
    if (_configuring || isAppDataImporting) {
      return const Res.error('Sync configuration is busy');
    }
    const cancelled = 'Sync configuration was cancelled';
    if (_disposed) return const Res.error(cancelled);
    _configuring = true;
    _scheduleTimer?.cancel();
    _cancelRealtimeUpload();
    _lastReadingUpload = null;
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
    final previousMode = mode;
    final previousInterval = intervalMinutes;
    final previousTarget = _target;
    final previousAuthorization = _authorizationGeneration;
    final previousDataWriteGeneration = appdata.dataWriteGeneration;
    VoidCallback? releasePreservedSettings;
    var implicitDraftQueued = false;
    var finalCommitStarted = false;
    var committed = false;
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
      final configured = config.isNotEmpty || remoteLocation != null;
      if (configured && !hasConfiguration) {
        return const Res.error('Invalid storage configuration');
      }
      final selected = configured ? syncMode : DataSyncMode.manual;
      final interval = intervalOptions.contains(minutes) ? minutes : 30;
      final target = _target;
      final initial =
          selected != DataSyncMode.manual &&
          (initialUpload != null ||
              previousMode == DataSyncMode.manual ||
              previousTarget != target ||
              (remoteLocation != null && needsInitialTransfer(remoteLocation)));
      if (initial) {
        // 首次上传使用本次选择的计划，传输成功后才写入本机。
        _draftSchedule = (mode: selected.name, minutes: interval);
        final result = await _initialTransfer(
          initialUpload,
          chooseInitialUpload,
        );
        if (result.error || !result.data) return result;
        if (target != _target) return const Res.error(_initialChanged);
      }
      if (!_isTaskCurrent(epoch)) return const Res.error(cancelled);
      appdata.implicitData[_confirmedTargetKey] = target;
      appdata.implicitData['webdavSyncMode'] = selected.name;
      appdata.implicitData['webdavAutoSync'] = selected != DataSyncMode.manual;
      appdata.implicitData['webdavSyncIntervalMinutes'] = interval;
      appdata.implicitData['webdavSyncLastAttempt'] =
          _now.millisecondsSinceEpoch;
      if (!configured) {
        _clearAuthorizationOnly();
        appdata.implicitData['webdavSyncPending'] = false;
      } else if (!initial &&
          isAppDataSyncDomainEnabled(appdata.implicitData, 'setting') &&
          ((previousTarget != target &&
                  appdata.isSettingSyncAllowed(_remoteLocationSetting)) ||
              (previousMode != selected &&
                  appdata.isSettingSyncAllowed('webdavSyncMode')) ||
              (previousInterval != interval &&
                  appdata.isSettingSyncAllowed('webdavSyncIntervalMinutes')))) {
        appdata.implicitData.remove(_authorizationOnlyKey);
        appdata.implicitData['webdavSyncPending'] = true;
      }
      implicitDraftQueued = true;
      await appdata.writeImplicitData();
      finalCommitStarted = true;
      await appdata.commitPreservedSettings(() {
        if (!_isTaskCurrent(epoch)) throw StateError(cancelled);
        if (target != _target) throw StateError(_initialChanged);
      });
      committed = true;
      return const Res(true);
    } catch (error, stack) {
      Log.error('Data Sync', error, stack);
      return Res.error(error.toString());
    } finally {
      _draftSchedule = null;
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
        _resumeAfterConfiguration();
      }
    }
  }

  /// 显式指定方向的调用保留原语义。设置页仅在探测到已有快照时询问方向。
  Future<Res<bool>> _initialTransfer(
    bool? initialUpload,
    Future<bool?> Function()? chooseInitialUpload,
  ) async {
    if (initialUpload != null) {
      final task = initialUpload
          ? _DataSyncTask.upload
          : _DataSyncTask.download;
      return _startTask(task, () => _transferSnapshot(task, automatic: false));
    }
    final epoch = _taskEpoch;
    final generation = _changeGeneration;
    final target = _target!;
    final location = _remoteLocation;
    final directory = location?.directory ?? _remoteDirectory;
    final store = location == null
        ? _legacyStore(_validateConfig()!)
        : RemoteStorageAccounts.instance.storeFor(
            location.accountId,
            optimizeWebDavTransfers: true,
          );
    _activeStore = store;
    bool current() => _isTaskCurrent(epoch) && _target == target;
    try {
      final listed = await _listSnapshots(store, directory);
      if (!current()) return const Res.error(_initialChanged);
      var files = listed ?? const <RemoteEntry>[];
      final latest = _latestSnapshot(files);
      if (latest == null) {
        final pause = _conflictPauseReason;
        if (pause != null) return Res.error(pause);
        if (_baseline(target) != null) return const Res.error(_missing);
        if (listed == null) {
          await store.mkdir(directory);
          if (!current()) return const Res.error(_initialChanged);
          files = await store.list(directory, refresh: true);
          if (!current() || _latestSnapshot(files) != null) {
            return const Res.error(_initialChanged);
          }
        }
      } else if (_heads(files, latest).length != 1) {
        return const Res.error(_fork);
      }
      final upload = latest == null ? true : await chooseInitialUpload?.call();
      if (upload == null) return const Res(false);
      if (!current() || (latest != null && generation != _changeGeneration)) {
        return const Res.error(_initialChanged);
      }
      final task = upload ? _DataSyncTask.upload : _DataSyncTask.download;
      return await _startTask(task, () async {
        // 上传在导出完成后再次检查。下载在还原前检查，避免覆盖选择期间的变更。
        if (latest != null) {
          final after = await store.list(directory, refresh: true);
          if (!current() ||
              generation != _changeGeneration ||
              !_sameSnapshots(files, after)) {
            return const Res.error(_initialChanged);
          }
        }
        final override = upload ? debugUploadOverride : debugDownloadOverride;
        if (override != null) {
          final result = await override();
          if (result.success && upload) _acknowledgeChanges();
          return result;
        }
        if (upload) {
          return _uploadToStore(
            store,
            directory,
            target,
            epoch,
            files,
            automatic: false,
            parent: null,
          );
        }
        return _downloadFromStore(
          store,
          directory,
          target,
          epoch,
          files,
          latest,
        );
      });
    } finally {
      if (identical(_activeStore, store)) _activeStore = null;
      if (store is WebDavFileStore) store.close();
      RemoteStorageAccounts.instance.release(store);
    }
  }

  Completer<void>? _forceShutdown;

  bool _handleWindowClose() {
    if (_isUploading ||
        _forceShutdown != null ||
        (_canUploadRealtime && hasPendingChanges)) {
      _showWindowCloseDialog();
      return false;
    }
    return true;
  }

  void _showWindowCloseDialog() async {
    if (_forceShutdown != null) return;
    final shutDown = _forceShutdown = Completer<void>();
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
      // 实时模式由退出准备流程先结束阅读会话，再等待含最终时长的快照。
      if (!_canUploadRealtime) {
        await Future.any([_waitForTask(_DataSyncTask.upload), shutDown.future]);
      }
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
      _forceShutdown = null;
    }
  }

  Future<void> waitForUploadBeforeExit() async {
    final force = _forceShutdown;
    if (force?.isCompleted == true) return;
    await Future.any([
      _waitForUploadBeforeClose(),
      if (force != null) force.future,
    ]);
  }

  Future<void> _waitForUploadBeforeClose() async {
    do {
      await flushRealtimeUpload();
      await _waitForTask(_DataSyncTask.upload);
    } while (_canUploadRealtime &&
        hasPendingChanges &&
        !isAppDataImporting &&
        !_authFollowUp &&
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
    ComicSourceManager().syncChanges.removeListener(onDataChanged);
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
    if (_configuring) return const Res.error('Sync configuration is busy');
    if (automatic && _automaticPaused) return const Res(true);
    Future<Res<bool>> run() =>
        _transferSnapshot(_DataSyncTask.upload, automatic: automatic);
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
    if (_configuring) return const Res.error('Sync configuration is busy');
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
            automatic && (!_canUploadRealtime || !hasPendingChanges)) {
          return Future<Res<bool>>.value(const Res(true));
        }
        return _startTask(task, run);
      },
      onError: (_) {
        _pendingTask = null;
        _pendingTaskType = null;
        if (epoch != _taskEpoch ||
            automatic && (!_canUploadRealtime || !hasPendingChanges)) {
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
    if (task == _DataSyncTask.upload) {
      if (_readingChanges != null) _lastReadingUpload = _now;
      _cancelRealtimeUpload();
    }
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

  Future<File> _exportSnapshot(
    String name,
    List<Map<String, String>> ancestors,
  ) {
    return debugSnapshotProducer?.call() ??
        exportSyncSnapshot(
          configuring: _configuring,
          syncMode: _draftSchedule?.mode,
          syncIntervalMinutes: _draftSchedule?.minutes,
          lineage: {'schema': 1, 'name': name, 'ancestors': ancestors},
          authorizationCaptured: () {
            _includedAuthorization = _authorizationGeneration;
          },
        );
  }

  bool _isTaskCurrent(int epoch) => !_disposed && epoch == _taskEpoch;

  Future<List<RemoteEntry>?> _listSnapshots(
    RemoteFileStore store,
    String directory,
  ) async {
    try {
      return await store.list(directory, refresh: true);
    } on RemoteStorageException catch (error) {
      if (!error.isNotFound) rethrow;
      return null;
    }
  }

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
      final baseline = _baseline(target);
      var files = await _listSnapshots(store, directory);
      if (automatic &&
          baseline != null &&
          (files == null ||
              !files.any((file) => file.name == baseline['name']))) {
        // 部分网盘在短时间内可能返回旧目录、空列表或暂时的 404。
        if (!_isTaskCurrent(epoch) || _target != target) return const Res(true);
        files = await _listSnapshots(store, directory);
      }
      if (!_isTaskCurrent(epoch) || _target != target) return const Res(true);
      if (files == null) {
        if (automatic && baseline != null) {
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
      Map? parent;
      if (automatic) {
        final conflict = _conflict(files, target, latest);
        if (conflict == _missing &&
            !uploading &&
            !hasPendingChanges &&
            baseline != null &&
            latest != null &&
            !files.any((file) => file.name == baseline['name']) &&
            _canRecoverBaseline(baseline, files, latest)) {
          return await _downloadFromStore(
            store,
            directory,
            target,
            epoch,
            files,
            latest,
            requiredAncestor: baseline,
          );
        }
        if (conflict == _diverged &&
            uploading &&
            !_authorizationOnly &&
            baseline != null &&
            latest != null &&
            _canRecoverBaseline(baseline, files, latest)) {
          parent = await _mergeRemotePreferences(
            store,
            directory,
            target,
            epoch,
            files,
            baseline,
            latest,
          );
          if (!_isTaskCurrent(epoch) || _target != target) {
            return const Res(true);
          }
          if (parent == null) return await _pause(target, _diverged);
        } else if (conflict != null) {
          return await _pause(target, conflict);
        } else if (baseline != null) {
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
          if (common.name == latest?.name &&
              _heads(files, common).length == 1) {
            parent = _baseline(target);
          }
        }
        // A check that started clean must not turn into a restore after an edit.
        if (uploading
            ? !hasPendingChanges
            : (latest == null || _baseline(target)?['name'] == latest.name)) {
          return const Res(true);
        }
      } else if (uploading &&
          !_configuring &&
          !_automaticPaused &&
          baseline != null &&
          baseline['digest'] is String &&
          latest != null &&
          latest.name == baseline['name'] &&
          _heads(files, latest).length == 1) {
        // 手动覆盖可以独立成链，只有确认同一目标的唯一最新快照后才能延续。
        if (await _matchesBaseline(store, directory, baseline, latest)) {
          parent = baseline;
        }
        if (!_isTaskCurrent(epoch) || _target != target) return const Res(true);
      }
      if (uploading) {
        return await _uploadToStore(
          store,
          directory,
          target,
          epoch,
          files,
          automatic: automatic,
          parent: parent,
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
    required Map? parent,
  }) async {
    File? data;
    final previousVersion = appdata.settings['dataVersion'] as int;
    final names = files
        .where((file) => !file.isDirectory)
        .map((file) => file.name);
    final uploadingVersion = _nextSnapshotVersion(previousVersion, names);
    final filename = _snapshotName(uploadingVersion);
    final ancestors = _extendLineage(parent, uploadingVersion);
    var committed = false;
    final stopwatch = Stopwatch()..start();
    try {
      appdata.settings['dataVersion'] = uploadingVersion;
      await appdata.saveData(false);
      stopwatch.reset();
      _includedAuthorization = _authorizationGeneration;
      data = await _exportSnapshot(filename, ancestors);
      final length = await data.length();
      Log.info(
        'Upload Data',
        '生成快照耗时 ${stopwatch.elapsedMilliseconds} ms，大小 $length 字节',
      );
      if (!_isTaskCurrent(epoch) || _target != target) {
        return const Res(true);
      }
      final path = '${normalizeRemoteDirectory(directory)}$filename';
      final digest = await sha256.bind(data.openRead()).first;
      if (!_isTaskCurrent(epoch) || _target != target) {
        return const Res(true);
      }
      if (automatic || _configuring) {
        // Export can take minutes. Recheck before making any cloud write.
        final current = await store.list(directory, refresh: true);
        if (!_isTaskCurrent(epoch) || _target != target) {
          return const Res(true);
        }
        if (!_sameSnapshots(files, current)) {
          if (_configuring) return const Res.error(_initialChanged);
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
      final resolving =
          _automaticPaused ||
          (!automatic && _baseline(target) != null && parent == null);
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
          ancestors: ancestors,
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

  static const _ancestorLimit = 128;
  static final _snapshotDigest = RegExp(r'^[0-9a-f]{64}$');

  // 只接受完整且版本严格递减的链，避免截断到看似可用的某条记录。
  static List<Map<String, String>> _validatedAncestors(
    Object? value,
    int version,
  ) {
    if (value is! List || value.length > _ancestorLimit) return const [];
    final ancestors = <Map<String, String>>[];
    for (final entry in value) {
      if (entry is! Map) return const [];
      final name = entry['name'];
      final digest = entry['digest'];
      if (name is! String ||
          name.length > 512 ||
          digest is! String ||
          !_snapshotDigest.hasMatch(digest)) {
        return const [];
      }
      final previous = _snapshotVersion(name)?.$2;
      if (previous == null || previous >= version) return const [];
      ancestors.add({'name': name, 'digest': digest});
      version = previous;
    }
    return ancestors;
  }

  static List<Map<String, String>> _extendLineage(Map? parent, int version) {
    if (parent == null) return const [];
    final history = parent['ancestors'];
    return _validatedAncestors([
      {'name': parent['name'], 'digest': parent['digest']},
      if (history is List) ...history.take(_ancestorLimit - 1),
    ], version);
  }

  static bool _canRecoverBaseline(
    Map baseline,
    List<RemoteEntry> files,
    RemoteEntry latest,
  ) {
    final name = baseline['name'];
    final digest = baseline['digest'];
    if (!_hasUniqueSnapshotName(latest.name) ||
        name is! String ||
        digest is! String ||
        !_snapshotDigest.hasMatch(digest)) {
      return false;
    }
    final version = _snapshotVersion(name)?.$2;
    if (version == null ||
        appdata.settings['dataVersion'] != version ||
        _snapshotVersion(latest.name)!.$2 <= version) {
      return false;
    }
    // 基线同版的其他文件或其后任何可见分叉均需手动确认。
    final seen = <int>{version};
    for (final file in files) {
      if (file.isDirectory || file.name == name) continue;
      final remote = _snapshotVersion(file.name)?.$2;
      if (remote != null && remote >= version && !seen.add(remote)) {
        return false;
      }
    }
    return true;
  }

  static List<Map<String, String>> _snapshotAncestors(
    Object? manifest,
    String name,
    int? version,
  ) {
    if (manifest is! Map ||
        manifest['schema'] != 1 ||
        manifest['name'] != name ||
        version == null ||
        version != _snapshotVersion(name)?.$2) {
      return const [];
    }
    return _validatedAncestors(manifest['ancestors'], version);
  }

  static bool _inheritsBaseline(
    List<Map<String, String>> ancestors,
    Map baseline,
    List<RemoteEntry> files,
    RemoteEntry latest,
  ) {
    final index = ancestors.indexWhere(
      (entry) =>
          entry['name'] == baseline['name'] &&
          entry['digest'] == baseline['digest'],
    );
    if (index < 0) return false;
    // 排除共同版本之后仍可见、但未被当前快照继承的其他分支。
    final baseVersion = _snapshotVersion(ancestors[index]['name']!)!.$2;
    final inherited = ancestors
        .take(index)
        .map((entry) => entry['name'])
        .toSet();
    for (final other in files) {
      if (other.isDirectory || other.name == latest.name) continue;
      final version = _snapshotVersion(other.name)?.$2;
      if (version != null &&
          version > baseVersion &&
          !inherited.contains(other.name)) {
        return false;
      }
    }
    return true;
  }

  /// 仅在两端都有修改时读取共同快照。云端只改了独立偏好时保留本机其他数据，
  /// 将未冲突的字段并入本次上传。无法证明安全时仍由用户选择同步方向。
  Future<Map?> _mergeRemotePreferences(
    RemoteFileStore store,
    String directory,
    String target,
    int epoch,
    List<RemoteEntry> files,
    Map baseline,
    RemoteEntry latest,
  ) async {
    final baseName = baseline['name'] as String;
    final baseVersion = _snapshotVersion(baseName)!.$2;
    final newVersion = _snapshotVersion(latest.name)!.$2;
    bool current() =>
        _isTaskCurrent(epoch) &&
        _target == target &&
        identical(_baseline(target), baseline) &&
        hasPendingChanges &&
        appdata.settings['dataVersion'] == baseVersion &&
        _activeGeneration == _changeGeneration &&
        _includedAuthorization == _authorizationGeneration;
    if (!current()) return null;
    final path = normalizeRemoteDirectory(directory);
    final id = const Uuid().v4();
    final base = File(FilePath.join(App.cachePath, 'base-$id.venera'));
    final peer = File(FilePath.join(App.cachePath, 'peer-$id.venera'));
    try {
      await store.download('$path$baseName', base.path);
      if (!current() ||
          (await sha256.bind(base.openRead()).first).toString() !=
              baseline['digest']) {
        return null;
      }
      await store.download('$path${latest.name}', peer.path);
      if (!current() ||
          ((latest.size ?? 0) > 0 && await peer.length() != latest.size)) {
        return null;
      }
      final result = await readSnapshotPreferenceChanges(
        base.path,
        peer.path,
        baseVersion,
        newVersion,
      );
      if (result == null) return null;
      final ancestors = _snapshotAncestors(
        result.lineage,
        latest.name,
        newVersion,
      );
      if (!_inheritsBaseline(ancestors, baseline, files, latest)) return null;
      final digest = (await sha256.bind(peer.openRead()).first).toString();
      final after = await store.list(directory, refresh: true);
      if (!_sameSnapshots(files, after) ||
          !await drainSnapshotWrites() ||
          !current()) {
        return null;
      }
      final local = appdata.exportSyncSettings();
      for (final entry in result.changes.entries) {
        final value = local[entry.key];
        if (value != entry.value.$1 && value != entry.value.$2) return null;
      }
      for (final entry in result.changes.entries) {
        appdata.applySyncSetting(entry.key, entry.value.$2);
      }
      return {'name': latest.name, 'digest': digest, 'ancestors': ancestors};
    } finally {
      await base.deleteIgnoreError();
      await peer.deleteIgnoreError();
    }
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
    RemoteEntry file, {
    Map? requiredAncestor,
  }) async {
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
      bool unchanged() =>
          _activeGeneration == _changeGeneration &&
          (requiredAncestor == null ||
              (!hasPendingChanges &&
                  _includedAuthorization == _authorizationGeneration &&
                  appdata.settings['dataVersion'] ==
                      _snapshotVersion(requiredAncestor['name'])!.$2 &&
                  identical(_baseline(target), requiredAncestor)));
      final saved = await drainSnapshotWrites();
      if (!current()) return const Res(true);
      if (!unchanged() || !saved) {
        return await _pause(target, _edited, pending: true);
      }
      List<Map<String, String>> ancestors = const [];
      var lineageVerified = requiredAncestor == null;
      try {
        await importAppData(
          localFile,
          checkVersion: true,
          allowSameOrOlderVersion: true,
          canApply: () => current() && unchanged(),
          onSnapshotLineage: (manifest, version) {
            ancestors = _snapshotAncestors(manifest, file.name, version);
            if (requiredAncestor == null) return;
            if (!_inheritsBaseline(ancestors, requiredAncestor, files, file)) {
              throw const SnapshotApplyCancelled();
            }
            lineageVerified = true;
          },
        );
      } on SnapshotApplyCancelled {
        if (!current()) return const Res(true);
        if (!lineageVerified) return await _pause(target, _missing);
        return await _pause(target, _edited, pending: true);
      } catch (_) {
        if (lineageVerified) rethrow;
        if (!current()) return const Res(true);
        return await _pause(target, _missing);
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
        ancestors: ancestors,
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
    // 不按日期合并。同一版本出现多份时无法判断分支归属，整组保留。
    final byVersion = <int, List<String>>{};
    for (final name in names.followedBy([uploaded])) {
      final version = _snapshotVersion(name)?.$2;
      if (version != null) (byVersion[version] ??= []).add(name);
    }
    final versions = byVersion.keys.toList()..sort((a, b) => b.compareTo(a));
    return [
      for (final version in versions.skip(10))
        if (byVersion[version]!.length == 1) byVersion[version]!.single,
    ];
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
    required List<Map<String, String>> ancestors,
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
        if (ancestors.isNotEmpty) 'ancestors': ancestors,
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
