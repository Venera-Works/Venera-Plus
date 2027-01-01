import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/appdata_sync_policy.dart';
import 'package:venera_plus/foundation/sync_records.dart' show syncValuesEqual;
import 'package:venera_plus/foundation/translations.dart';

import 'android_network_readiness.dart';
import 'models.dart';
import 'openlist_authorization.dart';
import 'openlist_rpc.dart';
import 'remote_file_store.dart';
import 'remote_read_scheduler.dart';
import 'webdav_file_store.dart';
import '../webdav.dart';

const remoteStorageAccountsSetting = 'remoteStorageAccounts';
const remoteLibrariesSetting = 'remoteLibraries';
const _open115LimitRate = 2.0;

typedef OpenListBinding = ({int version, bool changing, bool retry});

class RemoteReadPolicy {
  const RemoteReadPolicy({
    required this.maxConcurrent,
    required this.minInterval,
    required this.backgroundMinInterval,
    this.cooldownSteps = const [
      Duration(seconds: 30),
      Duration(minutes: 2),
      Duration(minutes: 5),
      Duration(minutes: 15),
    ],
  });

  final int maxConcurrent;
  final Duration minInterval;
  final Duration backgroundMinInterval;
  final List<Duration> cooldownSteps;
}

class RemoteStorageAccounts with ChangeNotifier {
  @visibleForTesting
  WebDavFileStore Function(StorageAccount account)? debugWebDavStoreFactory;

  RemoteStorageAccounts({
    OpenListRpcClient? openListRpc,
    AndroidNetworkReadiness? networkReadiness,
  }) : _openListRpc = openListRpc,
       _networkReadiness =
           networkReadiness ??
           (App.isAndroid ? AndroidNetworkReadiness() : null);
  final AndroidNetworkReadiness? _networkReadiness;
  bool _gated(StorageAccount value) =>
      _networkReadiness != null &&
      value.backend == StorageBackend.openlist &&
      value.driver == '115 Open';

  Future<T> _dispatch115<T>(
    StorageAccount value,
    Future<T> Function() send,
  ) async {
    final scheduler = readSchedulerFor(value);
    if (!scheduler.isExecuting) {
      try {
        return await scheduler.run(send);
      } on RemoteStorageException catch (error) {
        // 直接调用已离开调度区，传递已记录的截止时间，避免外层重复计入冷却。
        final until = scheduler.cooldownUntil;
        if (!error.isRateLimited || error.retryAt != null || until == null) {
          rethrow;
        }
        throw RemoteStorageException(
          error.message,
          code: error.code,
          cause: error.cause,
          retryAfter: error.retryAfter,
          retryAt: until,
          structured: error.structured,
        );
      }
    }
    // 目录及分段读取已占用调度槽，避免嵌套排队。
    await _networkReadiness!.checkNow();
    scheduler.throwIfCoolingDown();
    return send();
  }

  static final instance = RemoteStorageAccounts();
  OpenListRpcClient? _openListRpc;
  Future<void>? _initialization;
  bool _openListReady = false;
  bool _protocol = false;
  Map<Object?, Object?> _organizationDrivers = const {};
  final _revisions = <String, int>{};
  final _lifetimes = <String, int>{};
  final _tasks = <String, OpenListTasks>{};
  final _afterSession = <String>{};
  bool _closing = false;
  int _session = 0;
  final _ambiguous = <String>{};
  final _retired = <String>{};

  void _retire(String id) {
    _lifetimes[id] = (_lifetimes[id] ?? 0) + 1;
    _retired.add(id);
  }

  void _forgetDeleted(String id) {
    _revisions.remove(id);
    _requested.remove(id);
    _unpersisted.remove(id);
    _observations.remove(id);
    _readbacks.remove(id);
    _recoveries.remove(id);
    _ambiguous.remove(id);
    _operationTimes.remove(id);
    _afterSession.remove(id);
    final tasks = _tasks.remove(id);
    if (tasks?.busy == true) {
      tasks!.cancelOutstanding();
    } else {
      tasks?.close();
    }
  }

  final _requested = <String, int>{};
  final _unpersisted = <String>{};
  final _readbacks = <String, Future<void>>{};
  final _observations = <String, int>{};
  int _querySequence = 0;
  final _recoveries = <String, Future<bool>>{};
  bool Function(StorageAccount)? canCheckAuthorization;
  Future<StorageAccount?> Function(StorageAccount)? readLatestAuthorization;
  bool _rotationPending = false;
  VoidCallback? _onAuthorizationChanged;
  set onAuthorizationChanged(VoidCallback? callback) {
    _onAuthorizationChanged = callback;
    if (callback != null && _rotationPending) {
      _rotationPending = false;
      callback();
    }
  }

  void _notifyRotation() {
    final callback = _onAuthorizationChanged;
    if (callback == null) {
      _rotationPending = true;
    } else {
      callback();
    }
  }

  void _resetProtocol() {
    _session++;
    _tasks.removeWhere((id, group) {
      if (!group.busy) {
        group.close();
        return true;
      }
      _afterSession.add(id);
      group.cancelOutstanding();
      return false;
    });
    _protocol = false;
    _organizationDrivers = const {};
    _rotationPending = false;
    _revisions.clear();
    _ambiguous.clear();
    _retired.clear();
    _requested.clear();
    _unpersisted.clear();
    _readbacks.clear();
    _observations.clear();
    _recoveries.clear();
    _operationTimes.clear();
  }

  void _initialized(Map<String, dynamic> response) {
    _throwRpcError(response);
    final data = response['data'];
    _protocol =
        data is Map &&
        data['auth_protocol'] is int &&
        data['auth_protocol'] == 1;
    _organizationDrivers =
        _protocol &&
            data is Map &&
            data['organization_protocol'] is int &&
            data['organization_protocol'] == 1 &&
            data['organization_drivers'] is Map
        ? data['organization_drivers'] as Map
        : const {};
  }

  Future<void>? _proxyUpdate;
  String? _dataDir;
  String? _proxy;
  Future<String?> Function()? _proxyResolver;
  final _uuid = const Uuid();
  final _activeStores = <String, Set<RemoteFileStore>>{};
  final _readSchedulers = <String, RemoteReadScheduler>{};
  final _operationTimes = <String, _OperationTimes>{};
  final _pendingNativeWrites = <String, Future<void>>{};
  final _openListBindings = <String, ({int version, int writes, bool retry})>{};
  final _openListBindingChanges = ChangeNotifier();

  Listenable get openListBindingChanges => _openListBindingChanges;

  OpenListBinding openListBinding(String id) {
    final binding = _openListBindings[id];
    return (
      version: binding?.version ?? 0,
      changing: (binding?.writes ?? 0) > 0,
      retry: binding?.retry ?? false,
    );
  }

  void _updateOpenListBindings(
    Set<String> ids, {
    required bool starting,
    bool? retry,
  }) {
    if (ids.isEmpty) return;
    for (final id in ids) {
      if (starting) _operationTimes.remove(id);
      final previous = _openListBindings[id];
      final writes = (previous?.writes ?? 0) + (starting ? 1 : -1);
      _openListBindings[id] = (
        version: (previous?.version ?? 0) + 1,
        writes: writes,
        retry: retry ?? previous?.retry ?? false,
      );
    }
    _openListBindingChanges.notifyListeners();
  }

  RemoteReadPolicy readPolicyFor(StorageAccount account) {
    if (account.backend == StorageBackend.webdav) {
      return const RemoteReadPolicy(
        maxConcurrent: 8,
        minInterval: Duration.zero,
        backgroundMinInterval: Duration.zero,
        cooldownSteps: [
          Duration(seconds: 10),
          Duration(seconds: 30),
          Duration(minutes: 2),
          Duration(minutes: 5),
        ],
      );
    }
    return switch (account.driver) {
      '115 Open' => const RemoteReadPolicy(
        maxConcurrent: 3,
        minInterval: Duration(milliseconds: 250),
        backgroundMinInterval: Duration(milliseconds: 500),
        cooldownSteps: [
          Duration(seconds: 60),
          Duration(minutes: 3),
          Duration(minutes: 10),
          Duration(minutes: 15),
        ],
      ),
      'BaiduNetdisk' => const RemoteReadPolicy(
        maxConcurrent: 3,
        minInterval: Duration(milliseconds: 200),
        backgroundMinInterval: Duration(milliseconds: 350),
      ),
      '123 Open' => const RemoteReadPolicy(
        maxConcurrent: 3,
        minInterval: Duration(milliseconds: 200),
        backgroundMinInterval: Duration(milliseconds: 300),
      ),
      'Quark' => const RemoteReadPolicy(
        maxConcurrent: 3,
        minInterval: Duration(milliseconds: 100),
        backgroundMinInterval: Duration(milliseconds: 180),
      ),
      'Onedrive' || 'GoogleDrive' => const RemoteReadPolicy(
        maxConcurrent: 4,
        minInterval: Duration(milliseconds: 80),
        backgroundMinInterval: Duration(milliseconds: 120),
      ),
      _ => const RemoteReadPolicy(
        maxConcurrent: 4,
        minInterval: Duration(milliseconds: 150),
        backgroundMinInterval: Duration(milliseconds: 200),
      ),
    };
  }

  RemoteReadScheduler readSchedulerFor(StorageAccount account) =>
      _readSchedulers.putIfAbsent('${App.dataPath}:${account.id}', () {
        final raw = appdata.implicitData['remoteStorageCooldowns'];
        final until = raw is Map ? raw[account.id] : null;
        final policy = readPolicyFor(account);
        return RemoteReadScheduler(
          beforeDispatch: _gated(account) ? _networkReadiness!.wait : null,
          maxConcurrent: policy.maxConcurrent,
          minInterval: policy.minInterval,
          backgroundMinInterval: policy.backgroundMinInterval,
          cooldownSteps: policy.cooldownSteps,
          rateLimitDelay: const Duration(minutes: 15),
          failDuringCooldown: true,
          cooldownUntil: until is int
              ? DateTime.fromMillisecondsSinceEpoch(until)
              : null,
          onCooldown: (deadline) async {
            final current = appdata.implicitData['remoteStorageCooldowns'];
            appdata.implicitData['remoteStorageCooldowns'] = {
              if (current is Map) ...current,
              account.id: deadline.millisecondsSinceEpoch,
            };
            await appdata.writeImplicitData();
          },
        );
      });

  void configureOpenList(
    OpenListRpcClient rpc, {
    String? dataDir,
    String? proxy,
    Future<String?> Function()? proxyResolver,
  }) {
    if (!identical(_openListRpc, rpc)) {
      _resetProtocol();
      _initialization = null;
      _openListReady = false;
    }
    _openListRpc = rpc;
    _dataDir = dataDir;
    _proxy = proxy;
    _proxyResolver = proxyResolver;
  }

  /// 后台启动和网盘操作共享初始化，并在操作前应用当前代理。
  Future<void> ensureInitialized() async {
    final dataDir = _dataDir;
    if (dataDir == null) return;
    final pending = _initialization;
    if (pending == null) {
      final resolver = _proxyResolver;
      final proxy = resolver == null ? _proxy : await resolver();
      await (_initialization ?? initialize(dataDir: dataDir, proxy: proxy));
    } else {
      await pending;
    }
    await _updateProxy();
  }

  Future<void> initialize({required String dataDir, String? proxy}) {
    final rpc = _openListRpc;
    if (rpc == null) return Future.value();
    _dataDir = dataDir;
    _proxy = proxy;
    final session = _session;
    return _initialization ??= _initialize(rpc, dataDir, proxy).catchError((
      Object error,
    ) {
      if (session == _session) _initialization = null;
      throw error;
    });
  }

  Future<void> _initialize(
    OpenListRpcClient rpc,
    String dataDir,
    String? proxy,
  ) async {
    final session = _session;
    final response = await rpc.invoke('initialize', {
      'dataDir': dataDir,
      if (proxy != null && proxy.isNotEmpty)
        'proxy': proxy.contains('://') ? proxy : 'http://$proxy',
    });
    if (session != _session) throw _retiredAccount;
    _initialized(response);
    await _refreshNativeAccounts();
    if (session == _session) _openListReady = true;
  }

  Future<void> _updateProxy() async {
    final rpc = _openListRpc;
    final dataDir = _dataDir;
    final resolve = _proxyResolver;
    if (rpc == null || dataDir == null || resolve == null) return;
    while (_proxyUpdate != null) {
      await _proxyUpdate;
    }
    final update = () async {
      // 初始化和上一轮代理更新可能已耗时，取实际提交请求前的配置。
      final proxy = await resolve();
      if (_proxy == proxy) return;
      _initialized(
        await rpc.invoke('initialize', {
          'dataDir': dataDir,
          if (proxy != null && proxy.isNotEmpty)
            'proxy': proxy.contains('://') ? proxy : 'http://$proxy',
        }),
      );
      _proxy = proxy;
    }();
    _proxyUpdate = update;
    try {
      await update;
    } finally {
      _proxyUpdate = null;
    }
  }

  List<StorageAccount> get accounts => _readAccounts();
  List<RemoteLibrary> get libraries => _readLibraries();
  List<RemoteLibrary> get mountableLibraries =>
      _readLibraries(mountableOnly: true);
  bool isNameInUse(String name, {String? excludingId}) => accounts.any(
    (account) =>
        account.id != excludingId &&
        _accountNameKey(account.name) == _accountNameKey(name),
  );
  String availableName(String name) => _availableAccountName(name, accounts);
  StorageAccount? account(String id) {
    for (final value in accounts) {
      if (value.id == id) return value;
    }
    return null;
  }

  Future<void> migrateLegacyWebDavLocations() async {
    final values = accounts;
    final legacyLibraryAccounts = libraries
        .where((library) => library.accountId.startsWith('legacy-'))
        .map((library) => library.accountId)
        .toSet();
    var changed = false;
    for (final (setting, locationKey, directory) in [
      ('webdav', 'syncRemoteLocation', '/VeneraPlus/'),
      (
        'backupWebdav',
        'backupRemoteLocation',
        appdata.settings['backupWebdavPath'] as String? ?? '/venera_backup/',
      ),
    ]) {
      final previousLocation = appdata.settings[locationKey];
      if (previousLocation is Map &&
          values.any((value) => value.id == previousLocation['accountId'])) {
        continue;
      }
      final raw = appdata.settings[setting];
      if (raw is! List ||
          raw.length != 3 ||
          raw.any((item) => item is! String)) {
        continue;
      }
      final endpoint = WebDavEndpoint(
        url: raw[0] as String,
        user: raw[1] as String,
        password: setting == 'backupWebdav'
            ? (raw[2] as String).trim()
            : raw[2] as String,
      );
      if (!endpoint.isValid) continue;
      StorageAccount? selected;
      for (final value in values.where(
        (a) => a.backend == StorageBackend.webdav,
      )) {
        if (setting == 'webdav' && legacyLibraryAccounts.contains(value.id)) {
          continue;
        }
        final existing = WebDavEndpoint(
          url: value.authorization['url'] as String? ?? '',
          user: value.authorization['user'] as String? ?? '',
          password: value.authorization['password'] as String? ?? '',
        );
        if (existing.url == endpoint.url &&
            existing.user == endpoint.user &&
            existing.password == endpoint.password) {
          selected = value;
          break;
        }
      }
      selected ??= StorageAccount(
        id:
            previousLocation is Map &&
                previousLocation['accountId'] is String &&
                (previousLocation['accountId'] as String).isNotEmpty
            ? previousLocation['accountId'] as String
            : _uuid.v4(),
        backend: StorageBackend.webdav,
        driver: 'webdav',
        name: setting == 'webdav' ? 'WebDAV同步' : 'WebDAV',
        authorization: {
          'url': endpoint.url,
          'user': endpoint.user,
          'password': endpoint.password,
        },
      );
      if (!values.any((a) => a.id == selected!.id)) values.add(selected);
      appdata.settings[locationKey] = RemoteLocation(
        accountId: selected.id,
        directory:
            previousLocation is Map && previousLocation['directory'] is String
            ? previousLocation['directory'] as String
            : directory,
      ).toJson();
      appdata.settings[setting] = const [];
      changed = true;
    }
    if (appdata.settings['legacyWebDavAccountNamesMigrated'] != true) {
      final syncLocation = appdata.settings['syncRemoteLocation'];
      for (var index = 0; index < values.length; index++) {
        final value = values[index];
        if (value.backend != StorageBackend.webdav || value.name != 'WebDAV') {
          continue;
        }
        final isLibrary = legacyLibraryAccounts.contains(value.id);
        final isSync =
            syncLocation is Map && syncLocation['accountId'] == value.id;
        if (!isLibrary && !isSync) continue;
        values[index] = value.copyWith(
          name: isLibrary ? 'WebDAV漫画库' : 'WebDAV同步',
        );
        if (isLibrary && isSync) {
          // The previous migration reused the library account for sync. Keep
          // the library identity and give the sync destination its own account.
          final syncAccount = StorageAccount(
            id: _uuid.v4(),
            backend: value.backend,
            driver: value.driver,
            name: 'WebDAV同步',
            authorization: value.authorization,
            status: value.status,
            statusMessage: value.statusMessage,
          );
          values.add(syncAccount);
          appdata.settings['syncRemoteLocation'] = {
            ...syncLocation,
            'accountId': syncAccount.id,
          };
        }
      }
      appdata.settings['legacyWebDavAccountNamesMigrated'] = true;
      changed = true;
    }
    if (!changed) return;
    appdata.settings[remoteStorageAccountsSetting] = values
        .map((value) => value.toJson())
        .toList();
    await appdata.saveData(false);
    notifyListeners();
  }

  Future<StorageAccount> save(StorageAccount value) =>
      saveAccount(value, sync: true);

  Future<StorageAccount> saveAccount(
    StorageAccount value, {
    required bool sync,
  }) async {
    value = value.copyWith(name: value.name.trim());
    if (isNameInUse(value.name, excludingId: value.id)) {
      throw ArgumentError('An account with this name already exists.');
    }
    var account = value.id.isEmpty
        ? StorageAccount(
            id: _uuid.v4(),
            backend: value.backend,
            driver: value.driver,
            name: value.name,
            oauthCallbackUrl: value.oauthCallbackUrl,
            authorization: value.authorization,
            status: value.status,
            statusMessage: value.statusMessage,
          )
        : value;
    var previous = this.account(account.id);
    final versioned = _isTokenAccount(account);
    final editingVersion = openListBinding(account.id).version;
    final replacesQuarkOpen =
        previous?.backend == StorageBackend.openlist &&
        account.backend == StorageBackend.openlist &&
        previous?.driver == 'QuarkOpen' &&
        account.driver == 'Quark';
    if (previous?.authUnconfirmed == true &&
        _isTokenAccount(account) &&
        _grant(account.driver, previous!.authorization)?.refresh ==
            _grant(account.driver, account.authorization)?.refresh &&
        !_matchesGrant(previous, account.authorization)) {
      throw _uncertain;
    }
    if (previous != null &&
        (previous.backend != account.backend ||
            previous.driver != account.driver) &&
        !replacesQuarkOpen) {
      throw ArgumentError(
        'Storage account backend and driver cannot be changed',
      );
    }

    RemoteStorageException? initializationError;
    if (account.backend == StorageBackend.openlist && _openListRpc != null) {
      try {
        await ensureInitialized();
      } on RemoteStorageException catch (error) {
        initializationError = error;
      }
    }
    // 新登录由应用分配 ID。离线加载已有 ID 的旧记录不代表一次新登录。
    if (versioned &&
        (previous != null ||
            value.id.isEmpty ||
            _openListRpc != null ||
            account.status == StorageAuthorizationStatus.valid)) {
      account = _versionForSave(account, previous, protocol: _protocol);
    }
    var refreshedDuringEdit = false;
    if (previous != null &&
        previous.backend == StorageBackend.openlist &&
        initializationError == null &&
        !openListBinding(account.id).retry) {
      final unchanged = syncValuesEqual(
        previous.authorization,
        account.authorization,
      );
      final sameGrant =
          versioned &&
          _grant(account.driver, previous.authorization) ==
              _grant(account.driver, account.authorization);
      if ((_protocol && versioned) ||
          (account.driver == '123 Open' && _openListReady) ||
          unchanged ||
          sameGrant ||
          (versioned &&
              _operationTimes[account.id]?.earliest != null &&
              _grant(account.driver, previous.authorization) != null)) {
        await _refreshNativeAccounts(exportOnly: _protocol);
      }
      final refreshed = this.account(account.id);
      refreshedDuringEdit =
          refreshed != null &&
          !syncValuesEqual(previous.authorization, refreshed.authorization);
      if (versioned && !sameGrant && refreshedDuringEdit) {
        throw const RemoteStorageException(
          'Storage account changed',
          code: 'cancelled',
        );
      }
      if (refreshed != null &&
          (unchanged || (sameGrant && refreshedDuringEdit))) {
        previous = refreshed;
        account = refreshed.copyWith(
          name: account.name,
          oauthCallbackUrl: account.oauthCallbackUrl,
        );
      }
    }
    if (versioned &&
        (editingVersion != openListBinding(account.id).version ||
            openListBinding(account.id).changing)) {
      throw const RemoteStorageException(
        'Storage account changed',
        code: 'cancelled',
      );
    }
    if (_protocol &&
        account.driver == 'Quark' &&
        previous?.authorization['cookie'] != account.authorization['cookie']) {
      final history = previous == null
          ? null
          : authorizationHistory(previous.authorization);
      account = account.copyWith(
        authorization: {
          ...account.authorization,
          'auth_version': _uuid.v4(),
          'auth_parents': <String>[
            if (history != null) ...[
              history.version,
              ...history.parents.take(7),
            ],
          ],
          'token_updated_at': DateTime.now().millisecondsSinceEpoch,
        },
      );
    }
    final expectedRevision = _revisions[account.id] ?? 0;
    final changed =
        previous != null &&
        (previous.driver != account.driver ||
            previous.backend != account.backend ||
            !syncValuesEqual(previous.authorization, account.authorization));
    final notifySync =
        sync &&
        appdata.isSettingSyncAllowed(remoteStorageAccountsSetting) &&
        (previous == null ||
            changed ||
            previous.name != account.name ||
            previous.oauthCallbackUrl != account.oauthCallbackUrl);
    final bindings =
        account.backend == StorageBackend.openlist &&
            (previous == null || changed || openListBinding(account.id).retry)
        ? {account.id}
        : const <String>{};
    _updateOpenListBindings(bindings, starting: true);
    var saved = false;
    var conflicted = false;
    try {
      if (changed) {
        await _cancelStores(account.id);
        if (versioned &&
            !syncValuesEqual(
              this.account(account.id)?.authorization,
              previous.authorization,
            )) {
          throw const RemoteStorageException(
            'Storage account changed',
            code: 'cancelled',
          );
        }
      }
      if ((versioned || account.driver == 'Quark') &&
          (bindings.isNotEmpty ||
              (refreshedDuringEdit &&
                  _tokenUpdatedAt(account.authorization) == 0))) {
        if (bindings.isNotEmpty &&
            openListBinding(account.id).version != editingVersion + 1) {
          throw const RemoteStorageException(
            'Storage account changed',
            code: 'cancelled',
          );
        }
        // 与本机凭据一起落盘。即使初始化或保存失败，重启也不能用旧挂载覆盖它。
        _writePendingNativeAccounts(
          _pendingNativeAccounts..putIfAbsent(account.id, () => {}),
          migrated: {
            if (changed || previous == null)
              account.id: {
                if (_protocol && initializationError == null)
                  'expected': expectedRevision,
                'manual': true,
                if (account.driver == 'Quark' && _protocol)
                  'cookieVersion': account.authorization['auth_version'],
              },
          },
        );
      }
      if (changed || previous == null) {
        _ambiguous.remove(account.id);
        _retired.remove(account.id);
      }
      if (previous == null) {
        appdata.settings[remoteStorageAccountsSetting] = [
          for (final item in accounts) item.toJson(),
          account.toJson(),
        ];
      } else {
        _replaceAccount(account);
      }
      await appdata.saveData(false);
      final rpc = _openListRpc;
      if (account.backend == StorageBackend.openlist && rpc != null) {
        try {
          if (initializationError != null) throw initializationError;
          if (_pendingNativeAccounts.containsKey(account.id)) {
            // 改名只保存本机资料。首次测试或读取先从独立同步通道核对授权。
            if (changed ||
                previous == null ||
                !_isVersionAlignment(_pendingData[account.id])) {
              await _registerPendingNativeAccount(rpc, account.id);
            }
          } else if (!versioned) {
            await _saveNativeAccount(rpc, account);
          }
        } on RemoteStorageException catch (error) {
          if (error.code == 'auth_conflict') {
            if (previous != null &&
                openListBinding(account.id).version ==
                    editingVersion + bindings.length &&
                syncValuesEqual(
                  this.account(account.id)?.authorization,
                  account.authorization,
                )) {
              _replaceAccount(previous);
              _writePendingNativeAccounts(
                _pendingNativeAccounts..remove(account.id),
              );
              await appdata.saveData(false);
              saved = true;
              conflicted = true;
            }
            rethrow;
          }
          if (versioned &&
              (this.account(account.id) == null ||
                  openListBinding(account.id).version !=
                      editingVersion + bindings.length)) {
            rethrow;
          }
          final pending = (this.account(account.id) ?? account).copyWith(
            status: error.isAuthorizationFailure
                ? StorageAuthorizationStatus.invalid
                : StorageAuthorizationStatus.unknown,
            statusMessage: error.message,
          );
          await updateStatus(pending);
          if (notifySync) appdata.notifySettingsChanged();
          return pending;
        }
      }
      saved = rpc != null || !openListBinding(account.id).retry;
      if (notifySync) appdata.notifySettingsChanged();
      notifyListeners();
      // 仅返回这次保存的错误，历史状态留到连接测试完成后再更新。
      final result = this.account(account.id) ?? account;
      return versioned &&
              value.statusMessage == null &&
              result.statusMessage != null
          ? result.copyWith(clearStatusMessage: true)
          : result;
    } finally {
      _updateOpenListBindings(bindings, starting: false, retry: !saved);
      if (conflicted) {
        await _observe(account.id, null, 'auth_conflict');
      }
    }
  }

  Future<void> remove(String id) async {
    final previous = account(id);
    if (previous?.backend == StorageBackend.openlist) {
      try {
        await ensureInitialized();
      } on RemoteStorageException {
        // Local removal remains possible when the native core is unavailable.
      }
    }
    final bindings = previous?.backend == StorageBackend.openlist
        ? {id}
        : const <String>{};
    _updateOpenListBindings(bindings, starting: true);
    try {
      await _cancelStores(id);
      _readSchedulers.remove('${App.dataPath}:$id');
      _retire(id);
      final rpc = _openListRpc;
      if (previous?.backend == StorageBackend.openlist && rpc != null) {
        await _deleteNativeAccount(rpc, id);
      }
      final pending = _pendingNativeAccounts;
      if (pending.remove(id) != null) _writePendingNativeAccounts(pending);
      final current = accounts;
      var changed = current.any((item) => item.id == id);
      appdata.settings[remoteStorageAccountsSetting] = current
          .where((item) => item.id != id)
          .map((item) => item.toJson())
          .toList();
      for (final key in const ['syncRemoteLocation', 'backupRemoteLocation']) {
        final value = appdata.settings[key];
        if (value is Map && value['accountId'] == id) {
          appdata.settings[key] = null;
          changed = true;
        }
      }
      await appdata.saveData(false);
      if (changed &&
          appdata.isSettingSyncAllowed(remoteStorageAccountsSetting)) {
        appdata.notifySettingsChanged();
      }
      notifyListeners();
    } finally {
      _updateOpenListBindings(bindings, starting: false);
    }
  }

  RemoteFileStore storeFor(
    String accountId, {
    bool optimizeWebDavTransfers = false,
  }) {
    final value = account(accountId);
    if (value == null) {
      throw ArgumentError.value(
        accountId,
        'accountId',
        'Unknown storage account',
      );
    }
    final store = open(value, optimizeWebDavTransfers: optimizeWebDavTransfers);
    (_activeStores[accountId] ??= {}).add(store);
    return store;
  }

  void release(RemoteFileStore store) {
    _activeStores[store.account.id]?.remove(store);
    if (store is _StatusTrackingStore) store.close();
  }

  /// Stops outstanding transfers and releases native OpenList drivers. The
  /// account manager remains reusable if this process later initializes again.
  Future<void> close() async {
    _closing = true;
    _openListReady = false;
    _operationTimes.clear();
    final stores = _activeStores.values.expand((items) => items).toList();
    _activeStores.clear();
    try {
      await Future.wait(stores.map((store) => store.cancelAll()));
      await Future.wait(
        _tasks.values.map((tasks) => tasks.drain(const Duration(seconds: 10))),
      );
    } finally {
      final rpc = _openListRpc;
      try {
        try {
          await _initialization;
          await _proxyUpdate;
        } on RemoteStorageException {
          // A failed initialization still needs its native resources closed.
        }
        if (rpc != null) _throwRpcError(await rpc.invoke('close', const {}));
      } finally {
        _resetProtocol();
        _initialization = null;
        _openListReady = false;
        _closing = false;
        _dataDir = null;
        _proxy = null;
      }
    }
  }

  Future<void> updateStatus(StorageAccount value) async {
    final current = account(value.id);
    if (current == null ||
        current.authUnconfirmed ||
        current.driver != value.driver ||
        !syncValuesEqual(current.authorization, value.authorization)) {
      return;
    }
    final updated = current.copyWith(
      status: value.status,
      statusMessage: value.statusMessage,
      clearStatusMessage: value.statusMessage == null,
    );
    appdata.settings[remoteStorageAccountsSetting] = [
      ...accounts
          .where((item) => item.id != updated.id)
          .map((item) => item.toJson()),
      updated.toJson(),
    ];
    await appdata.saveData(false);
    notifyListeners();
  }

  RemoteFileStore open(
    StorageAccount account, {
    bool optimizeWebDavTransfers = false,
  }) {
    final lifetime = _lifetimes[account.id] ?? 0;
    final managed = this.account(account.id) != null;
    final session = _session;
    final rpc = _openListRpc;
    bool active() =>
        session == _session &&
        lifetime == (_lifetimes[account.id] ?? 0) &&
        identical(rpc, _openListRpc) &&
        !_retired.contains(account.id);
    void checkBinding() {
      if (_closing ||
          !active() ||
          openListBinding(account.id).changing ||
          (managed && this.account(account.id) == null)) {
        throw _retiredAccount;
      }
    }

    final delegate = switch (account.backend) {
      StorageBackend.webdav =>
        debugWebDavStoreFactory?.call(account) ??
            WebDavFileStore(
              account,
              optimizeTransfers: optimizeWebDavTransfers,
            ),
      StorageBackend.openlist => OpenListFileStore(
        account,
        _usesAppVersion(account) && _openListRpc != null
            ? _ObservedRpc(_openListRpc!, () {
                if (_protocol ||
                    openListBinding(account.id).changing ||
                    _pendingNativeAccounts.containsKey(account.id)) {
                  return null;
                }
                return _operationTimes.putIfAbsent(
                  account.id,
                  _OperationTimes.new,
                );
              })
            : _openListRpc ?? _UnavailableOpenListRpc(),
        dispatch: _gated(account)
            ? (send) => _dispatch115(account, send)
            : null,
        tasks: _tasks.putIfAbsent(account.id, OpenListTasks.new),
        prepareAccount: (readOnly) =>
            _ensureAccountInitialized(account.id, readOnly, checkBinding),
        checkBinding: () {
          checkBinding();
          if (this.account(account.id)?.authUnconfirmed == true) {
            throw _uncertain;
          }
        },
        hasAuthProtocol: () => _protocol,
        organizationSupport: () async {
          checkBinding();
          await ensureInitialized();
          checkBinding();
          final supported = _organizationDrivers[account.driver];
          if (supported is! Map ||
              openListOrganizationIdDrivers.contains(account.driver) &&
                  supported['idDirectories'] != true) {
            return noOrganizationCapabilities;
          }
          return (
            create: supported['create'] == true,
            move: supported['move'] == true,
          );
        },
        onAuthResult: (revision, code) async {
          if (!active()) return;
          if (!_protocol &&
              code == 'cancelled' &&
              managed &&
              !_pendingNativeAccounts.containsKey(account.id)) {
            await _refreshNativeAccounts(exportOnly: true, only: account.id);
          } else {
            await _observe(account.id, revision, code);
          }
        },
        canCheckBaidu: () => active() && _canCheckBaidu(account.id),
        checkBaidu: () => _recoverBaidu(account.id),
      ),
    };
    return _StatusTrackingStore(
      delegate,
      () => openListBinding(account.id).version,
      (value, version, error) async {
        if (active()) await _recordResult(value, version, error);
      },
      readSchedulerFor(account),
      checkBinding,
    );
  }

  Future<void> _recordResult(
    StorageAccount account,
    int version,
    Object? error,
  ) async {
    final binding = openListBinding(account.id);
    if (binding.version != version || binding.changing) return;
    final current = this.account(account.id);
    if (current == null || current.authUnconfirmed) return;
    StorageAccount? updated;
    if (error == null &&
        !_unpersisted.contains(account.id) &&
        (_invalidGrant(current) ||
            (current.statusMessage != null && _usesAppVersion(current)))) {
      updated = current.copyWith(
        status: StorageAuthorizationStatus.valid,
        clearStatusMessage: true,
      );
    } else if (error is RemoteStorageException &&
        error.isAuthorizationFailure) {
      updated = current.copyWith(
        status: StorageAuthorizationStatus.invalid,
        statusMessage: error.message,
      );
    }
    if (updated != null) await updateStatus(updated);
  }

  Future<void> _cancelStores(String accountId) async {
    final stores =
        _activeStores.remove(accountId)?.toList() ?? const <RemoteFileStore>[];
    await Future.wait(stores.map((store) => store.cancelAll()));
  }

  Future<void> _deleteNativeAccount(OpenListRpcClient rpc, String id) async {
    try {
      await _pendingNativeWrites[id];
    } on RemoteStorageException {
      // 即使应用待更新授权失败，仍可删除网盘账号。
    }
    try {
      _throwRpcError(await rpc.invoke('cancelAccount', {'accountId': id}));
      final lifetime = _lifetimes[id];
      _throwRpcError(await rpc.invoke('deleteAccount', {'id': id}));
      if (lifetime == _lifetimes[id]) _forgetDeleted(id);
    } catch (_) {}
  }

  bool _canCheckBaidu(String id) {
    final local = account(id);
    return _protocol &&
        local != null &&
        local.driver == 'BaiduNetdisk' &&
        !openListBinding(id).changing &&
        !_unpersisted.contains(id) &&
        canCheckAuthorization?.call(local) == true;
  }

  Future<bool> _recoverBaidu(String id) {
    final lifetime = _lifetimes[id];
    final session = _session;
    return _recoveries[id] ??= _readBaiduAuthorization(id).whenComplete(() {
      if (session == _session && lifetime == _lifetimes[id]) {
        _recoveries.remove(id);
      }
    });
  }

  Future<bool> _readBaiduAuthorization(String id) async {
    if (!_canCheckBaidu(id)) throw _conflict;
    final local = account(id)!;
    final binding = openListBinding(id);
    final revision = _revisions[id] ?? 0;
    final session = _session;
    final prior = _pendingData[id];
    final candidate = await readLatestAuthorization?.call(local);
    final latest = account(id);
    if (session != _session ||
        latest?.authUnconfirmed != local.authUnconfirmed ||
        latest?.authExchangeId != local.authExchangeId ||
        latest?.authExchangeSettled != local.authExchangeSettled ||
        !syncValuesEqual(prior, _pendingData[id]) ||
        !_canCheckBaidu(id) ||
        openListBinding(id) != binding ||
        !syncValuesEqual(account(id)?.authorization, local.authorization) ||
        revision != (_revisions[id] ?? 0)) {
      throw _conflict;
    }
    if (candidate != null) {
      final evidence = mergeExchangeEvidence(local, candidate);
      if (evidence != null) {
        _observations[id] = ++_querySequence;
        _replaceAccount(evidence);
        _clearLocalObservation(id);
        await appdata.saveData(false);
        if (evidence.authUnconfirmed) throw _uncertain;
        if (local.authUnconfirmed && !_revisions.containsKey(id)) {
          _writePendingNativeAccounts(
            _pendingNativeAccounts..putIfAbsent(id, () => {}),
          );
          await appdata.saveData(false);
        }
        return local.authUnconfirmed;
      }
    }
    if (candidate == null ||
        candidate.id != id ||
        candidate.driver != local.driver ||
        candidate.backend != local.backend ||
        !_preferImported(local, candidate)) {
      return false;
    }
    final current = local.authorization;
    final next = candidate.authorization;
    final before = _grant(local.driver, current);
    final after = _grant(local.driver, next);
    final successor = compareAuthorizationHistory(current, next) == 1;
    if (before == null ||
        after == null ||
        before == after ||
        before.client != after.client ||
        _tokenUpdatedAt(next) == 0 ||
        (!successor &&
            (_tokenUpdatedAt(next) <= _tokenUpdatedAt(current) ||
                (current.containsKey('auth_version') &&
                    next.containsKey('auth_version'))))) {
      return false;
    }
    if (_isVersionAlignment(prior) && !successor) {
      // 更晚的旧快照不能证明旧令牌是否仍可兑换，也不能取代已有版本。
      throw _conflict;
    }
    // 快照只能提供凭据，不能改变本机目录、刷新地址、回调和客户端配置。
    final auth = Map<String, dynamic>.of(current)
      ..remove('RefreshToken')
      ..remove('access_token')
      ..remove('AccessToken')
      ..remove('auth_version')
      ..remove('auth_parents')
      ..['refresh_token'] = after.refresh;
    if (after.access.isNotEmpty &&
        (before.refresh == after.refresh || before.access != after.access)) {
      auth['AccessToken'] = after.access;
    }
    for (final key in [
      'auth_version',
      'auth_parents',
      'token_updated_at',
      'access_token_expires_at',
    ]) {
      auth.remove(key);
      if (next.containsKey(key)) auth[key] = next[key];
    }
    final target = local.copyWith(
      authorization: auth,
      status: StorageAuthorizationStatus.unknown,
      authUnconfirmed: false,
      authExchangeId: candidate.authExchangeId,
      authExchangeSettled: candidate.authExchangeSettled,
      clearStatusMessage: true,
    );
    if (_pendingNativeAccounts.containsKey(id) ||
        local.authUnconfirmed ||
        _ambiguous.contains(id)) {
      // 只暂存可信后继。由同一条待注册路径先排空旧别名，再做条件写。
      final aliases = _pendingNativeAccounts[id] ?? <String>{};
      _replaceAccount(target);
      _ambiguous.remove(id);
      appdata.settings[appdataPendingOpenListAccountsKey] = {
        ..._pendingData,
        id: {
          if (_isVersionAlignment(prior)) ..._alignmentIntent(local, prior),
          'aliases': aliases.toList(),
          'expected': revision,
        },
      };
      await appdata.saveData(false);
      return true;
    }
    final rpc = _openListRpc!;
    _NativeMount? saved;
    try {
      saved = await _saveNativeAccount(
        rpc,
        target,
        expected: revision,
        mounted: true,
      );
    } on RemoteStorageException catch (error) {
      if (openListBinding(id) == binding && _needsAuthCheck(error.code)) {
        await _observe(id, null, error.code);
      }
      rethrow;
    }
    if (saved == null ||
        session != _session ||
        openListBinding(id) != binding ||
        !syncValuesEqual(account(id)?.authorization, current) ||
        saved.revision < (_revisions[id] ?? 0) ||
        saved.revision < (_requested[id] ?? 0)) {
      throw _conflict;
    }
    final result = _fromMount(target, saved, receipt: true);
    if (result == null) throw _conflict;
    _revisions[id] = saved.revision;
    _trackPersistence(id, saved);
    if (result.authUnconfirmed) _saveLocalObservation(result);
    _replaceAccount(result);
    await appdata.saveData(false);
    if (saved.unconfirmed ||
        !saved.persisted ||
        !saved.usable ||
        saved.invalid ||
        saved.state != 'ready' ||
        saved.error != null) {
      throw saved.failure;
    }
    if (!_matchesGrant(target, saved.addition)) _notifyRotation();
    return true;
  }

  bool _trackPersistence(String id, _NativeMount mount) {
    if (mount.persisted) return _unpersisted.remove(id);
    _unpersisted.add(id);
    return false;
  }

  Future<void> _observe(String id, int? revision, String? code) async {
    if (!_protocol ||
        openListBinding(id).changing ||
        _pendingNativeAccounts.containsKey(id)) {
      return;
    }
    if (revision != null && revision < (_revisions[id] ?? 0)) {
      if (code == 'invalid_grant' || code == 'invalid_client') throw _conflict;
      return;
    }
    final observedBinding = openListBinding(id);
    final lifetime = _lifetimes[id];
    final session = _session;
    if (code == 'auth_persist_failed') _unpersisted.add(id);
    if (code == 'auth_refresh_uncertain') {
      final current = account(id);
      if (current != null && !current.authUnconfirmed) {
        _observations[id] = ++_querySequence;
        _saveLocalObservation(current);
        _replaceAccount(
          current.copyWith(
            authExchangeId: '',
            authUnconfirmed: true,
            status: StorageAuthorizationStatus.unknown,
          ),
        );
        await appdata.saveData(false);
      }
    }
    if (session != _session ||
        _lifetimes[id] != lifetime ||
        openListBinding(id) != observedBinding) {
      return;
    }
    if (revision != null && revision > (_requested[id] ?? 0)) {
      _requested[id] = revision;
    }
    if ((_requested[id] ?? 0) <= (_revisions[id] ?? 0) &&
        !_unpersisted.contains(id) &&
        !_needsAuthCheck(code) &&
        code != 'cancelled' &&
        account(id)?.authUnconfirmed != true) {
      return;
    }
    // 并发操作只共享读回，不等待发起这些操作的同步任务。
    // 同序号也可能刚刚结清。先前发出的查询不能替代这次终态核验。
    if (_needsAuthCheck(code) || code == 'cancelled') {
      await _readbacks[id];
      if (session != _session ||
          _lifetimes[id] != lifetime ||
          openListBinding(id) != observedBinding) {
        return;
      }
    }
    await (_readbacks[id] ??= _readChanged(id).whenComplete(() {
      if (session == _session && _lifetimes[id] == lifetime) {
        _readbacks.remove(id);
      }
    }));
    if (revision != null &&
        revision < (_revisions[id] ?? 0) &&
        (code == 'invalid_grant' || code == 'invalid_client')) {
      throw _conflict;
    }
  }

  Future<void> _readChanged(String id) async {
    while (true) {
      final target = _requested[id];
      try {
        await _refreshNativeAccounts(exportOnly: true, only: id);
      } on RemoteStorageException {
        // 下一次操作或导出重试读回。不能让已完成的写操作被重放。
        return;
      }
      if (target == _requested[id] ||
          (_requested[id] ?? 0) <= (_revisions[id] ?? 0)) {
        return;
      }
    }
  }

  /// 快照使用本机授权，并在内核就绪时读取它已保存的最新令牌。
  Future<List<Map<String, dynamic>>> beforeExportSettings({
    bool forImport = false,
  }) async {
    for (final tasks in _tasks.values) {
      tasks.resumeChecks();
    }
    if (_openListReady &&
        accounts.any((item) => item.backend == StorageBackend.openlist)) {
      try {
        await _refreshNativeAccounts(exportOnly: true);
      } on RemoteStorageException {
        if (_protocol && !forImport) rethrow;
        // 旧协议读取失败时使用本机已有授权。
      }
    }
    if (!forImport) checkAuthorizationForExport();
    return accounts.map((item) => item.toJson()).toList();
  }

  void checkAuthorizationForExport() {
    if (accounts.any(
      (value) =>
          _tasks[value.id]?.needsConfirmation == true ||
          (_pendingNativeAccounts[value.id]?.any(
                (id) => _tasks[id]?.busy == true,
              ) ??
              false),
    )) {
      throw _uncertain;
    }
    if (!_protocol) return;
    for (final value in accounts) {
      final id = value.id;
      final pending = _pendingData[id];
      final unsaved =
          (!_openListReady && _isTokenAccount(value)) ||
          _pendingNativeWrites.containsKey(id) ||
          _recoveries.containsKey(id) ||
          _unpersisted.contains(id) ||
          (_requested[id] ?? 0) > (_revisions[id] ?? 0) ||
          (pending is Map && pending['manual'] == true);
      if (!unsaved && !_ambiguous.contains(id)) continue;
      // 只展示已知驱动，账号名称、ID 和内核返回的原文可能含有私人信息。
      final provider = openListSupportedDrivers.contains(value.driver)
          ? value.driver.tl
          : 'OpenList';
      throw RemoteStorageException(
        unsaved
            ? 'Could not save @provider authorization. Try syncing again later.'
                  .tlParams({'provider': provider})
            : '@provider authorization versions conflict. Check the account before syncing.'
                  .tlParams({'provider': provider}),
        code: unsaved ? 'auth_persist_failed' : 'auth_conflict',
        structured: true,
      );
    }
  }

  Future<Map<String, _NativeMount>?> _readNativeMounts() async {
    final rpc = _openListRpc;
    if (rpc == null) return null;
    final pending = _pendingNativeAccounts;
    final drivers = {
      for (final item in accounts)
        for (final id in [item.id, ...?pending[item.id]]) id: item.driver,
    };
    final response = await rpc.invoke('accounts', const {});
    _throwRpcError(response);
    final data = response['data'];
    if (data is! Map || data['accounts'] is! List) {
      if (_protocol) throw _unconfirmed;
      return null;
    }
    final additions = <String, _NativeMount>{};
    for (final item in data['accounts'] as List) {
      if (_protocol &&
          (item is! Map ||
              item['id'] is! String ||
              item['addition'] is! Map ||
              additions.containsKey(item['id']))) {
        throw _unconfirmed;
      }
      if (item is Map && item['id'] is String && item['addition'] is Map) {
        final id = item['id'] as String;
        final driver = item['driver'];
        if (driver != null &&
            drivers.containsKey(id) &&
            driver != drivers[id]) {
          if (_isVersionAlignment(_pendingData[id]) ||
              pending.values.any((ids) => ids.contains(id))) {
            throw _conflict;
          }
          continue;
        }
        additions[id] = _NativeMount(item, protocol: _protocol);
      }
    }
    return additions;
  }

  Future<void> _refreshNativeAccounts({
    bool exportOnly = false,
    String? only,
  }) async {
    final rpc = _openListRpc;
    if (rpc == null) return;
    // 查询期间可能完成导入、注册或另一次读回。只接受发起查询时已经稳定的同一组授权。
    final session = _session;
    final sequence = ++_querySequence;
    final pendingAtStart = _pendingNativeAccounts;
    final sources = {
      for (final item in accounts)
        if (item.backend == StorageBackend.openlist &&
            (only == null || only == item.id) &&
            (_protocol || !pendingAtStart.containsKey(item.id)))
          item.id: (
            account: item,
            binding: openListBinding(item.id),
            time: _operationTimes[item.id]?.snapshot(),
          ),
    };
    final additions = await _readNativeMounts();
    if (additions == null ||
        session != _session ||
        !identical(rpc, _openListRpc)) {
      return;
    }
    final pending = _pendingNativeAccounts;
    final alignments = <String, Map>{};
    var rotated = false;
    final updated = accounts.map((item) {
      final source = sources[item.id];
      final binding = openListBinding(item.id);
      if (source == null ||
          binding != source.binding ||
          binding.changing ||
          (_pendingNativeWrites.containsKey(item.id) && _protocol) ||
          (!_protocol && (binding.retry || pending.containsKey(item.id))) ||
          (source.time?.earliest == null &&
              _operationTimes[item.id]?.earliest != null) ||
          ((source.account.authUnconfirmed != item.authUnconfirmed ||
                  source.account.authExchangeId != item.authExchangeId) &&
              sequence <= (_observations[item.id] ?? 0)) ||
          !syncValuesEqual(source.account.authorization, item.authorization)) {
        return item;
      }
      final mount = additions[item.id];
      final addition = mount?.addition;
      if (_protocol && _isTokenAccount(item)) {
        final id = item.id;
        final attempt = _pendingData[id];
        final aligning = _isVersionAlignment(attempt);
        if (aligning && !item.authUnconfirmed) {
          // 别名可能是本机唯一实际挂载。即使目标 ID 尚不存在，也需在导出前核对。
          for (final alias in pending[id] ?? const <String>{}) {
            final other = additions[alias];
            if (other == null) continue;
            if (!_matchesAlignmentSource(item, other, attempt)) {
              if (!other.persisted) _unpersisted.add(id);
              _ambiguous.add(id);
              return item;
            }
          }
        }
        if (mount == null) {
          if (aligning && !item.authUnconfirmed) {
            if (attempt['allowCreate'] == true && !_revisions.containsKey(id)) {
              _ambiguous.remove(id);
            } else {
              _ambiguous.add(id);
            }
          }
          if (!item.authUnconfirmed &&
              !_revisions.containsKey(id) &&
              !exportOnly) {
            pending.putIfAbsent(id, () => {});
          }
          return item;
        }
        if (mount.revision < (_revisions[id] ?? 0) ||
            mount.revision < (_requested[id] ?? 0) ||
            (mount.revision == _revisions[id] &&
                sequence < (_observations[id] ?? 0))) {
          return item;
        }
        _observations[id] = sequence;
        final wasPending = pending.containsKey(id);
        final manual = attempt is Map && attempt['manual'] == true;
        final expected = attempt is Map ? attempt['expected'] : null;
        final legacySource = !mount.addition.containsKey('auth_version');
        final matchesSource =
            (aligning || !wasPending && legacySource) &&
            _matchesAlignmentSource(item, mount, attempt);
        if (aligning &&
            mount.persisted &&
            !item.authUnconfirmed &&
            !matchesSource) {
          _ambiguous.add(id);
          return item;
        }
        // 导出只登记本机意图。重复观察和重启必须重新核对挂载，不能将该意图
        // 当成手动换绑许可，也不把补齐历史视为一次令牌轮换。
        if (legacySource &&
            matchesSource &&
            !binding.retry &&
            !_recoveries.containsKey(id)) {
          _revisions[id] = mount.revision;
          _ambiguous.remove(id);
          if (!wasPending) {
            _trackPersistence(id, mount);
            pending[id] = {};
            alignments[id] = _alignmentIntent(item);
          }
          return item;
        }
        if (wasPending &&
            manual &&
            mount.revision == expected &&
            compareAuthorizationHistory(item.authorization, mount.addition) !=
                1 &&
            !_matchesGrant(item, mount.addition)) {
          return item;
        }
        final legacy =
            !wasPending &&
            !binding.retry &&
            !item.authUnconfirmed &&
            !_revisions.containsKey(id) &&
            mount.revision == 0 &&
            mount.persisted &&
            !mount.unconfirmed &&
            mount.error == null &&
            mount.usable &&
            !item.authorization.containsKey('auth_version') &&
            !mount.addition.containsKey('auth_version') &&
            _tokenUpdatedAt(mount.addition) == 0 &&
            _usesAppVersion(item) &&
            _grant(item.driver, item.authorization) != null;
        final localObservation =
            attempt is Map &&
            attempt['localObservation'] == _observationKey(item);
        final result =
            _fromMount(
              item,
              mount,
              legacy: legacy,
              localObservation: localObservation,
            ) ??
            _recoverInterruptedLegacyWrite(item, id, mount, attempt);
        if (result == null) {
          // 无法确定来源时禁止自动反写。只有可验证的后代或已落盘的明确意图允许注册。
          final history = compareAuthorizationHistory(
            mount.addition,
            item.authorization,
          );
          if ((!wasPending || aligning && matchesSource) &&
              !mount.unconfirmed &&
              !item.authUnconfirmed &&
              history == 1) {
            pending.putIfAbsent(id, () => {});
            _ambiguous.remove(id);
          } else if (!wasPending || aligning) {
            _ambiguous.add(id);
          }
          _revisions[id] = mount.revision;
          if (!mount.persisted) _unpersisted.add(id);
          return item;
        }
        _revisions[id] = mount.revision;
        _ambiguous.remove(id);
        if (result.authUnconfirmed &&
            (!item.authUnconfirmed || localObservation)) {
          _saveLocalObservation(result);
        } else if (!result.authUnconfirmed && localObservation) {
          _clearLocalObservation(id);
        }
        final persistedNow = _trackPersistence(id, mount);
        if (aligning &&
            mount.persisted &&
            pending[id]!.isNotEmpty &&
            !_matchesGrant(item, result.authorization)) {
          alignments[id] = _alignmentIntent(item, attempt);
        }
        if (!mount.persisted && !mount.unconfirmed) {
          final recovery = _committedBase(result, mount);
          if (recovery != null) {
            pending.putIfAbsent(id, () => {});
            _recordRecovery(id, recovery, pending[id]!);
          }
        }
        // _fromMount 也会原样返回尚未结清的本机记录，旧 ready 不能证明补版完成。
        final aligned =
            aligning &&
            matchesSource &&
            !legacySource &&
            !result.authUnconfirmed;
        final updateRate = mount.needsRateUpdate(item);
        if (wasPending &&
            (aligned ||
                manual ||
                attempt is Map &&
                    (attempt['successor'] != null ||
                        attempt['uncertain'] == true)) &&
            !mount.unconfirmed &&
            mount.persisted &&
            mount.usable &&
            mount.state == 'ready' &&
            mount.error == null &&
            !updateRate &&
            pending[id]!.isEmpty) {
          pending.remove(id);
          if (!aligning) rotated = true;
        }
        if (mount.persisted &&
            !mount.unconfirmed &&
            ((persistedNow && !aligning) ||
                (result.authExchangeSettled &&
                    (!item.authExchangeSettled ||
                        item.authExchangeId != result.authExchangeId)) ||
                (item.authUnconfirmed && !result.authUnconfirmed) ||
                !_matchesGrant(item, mount.addition))) {
          rotated = true;
        }
        if (!wasPending &&
            !mount.unconfirmed &&
            !item.authUnconfirmed &&
            mount.persisted &&
            (!mount.usable || (mount.state == 'ready' && updateRate)) &&
            !mount.invalid &&
            mount.error == null) {
          pending[id] = {};
        }
        return result;
      }
      if (_protocol && mount != null) {
        if (mount.revision < (_revisions[item.id] ?? 0)) return item;
        _revisions[item.id] = mount.revision;
      }
      if (item.driver == 'Quark' && mount != null) {
        final cookie = mount.addition['cookie'] ?? mount.addition['Cookie'];
        final persistedNow = _trackPersistence(item.id, mount);
        if (pending.containsKey(item.id) && _protocol) {
          final intent = _pendingData[item.id];
          if (intent is Map && intent['manual'] == true) {
            final confirmed = _confirmedCookie(item, mount, intent);
            if (confirmed != null && pending[item.id]!.isEmpty) {
              pending.remove(item.id);
              rotated = true;
              return confirmed;
            }
          }
          return item;
        }
        if (pending.containsKey(item.id) ||
            mount.unconfirmed ||
            cookie is! String ||
            cookie.trim().isEmpty) {
          return item;
        }
        if (mount.persisted &&
            (persistedNow || cookie != item.authorization['cookie'])) {
          rotated = true;
        }
        return item.copyWith(
          authorization: {
            ...item.authorization,
            if (_protocol) ...mount.addition,
            'cookie': cookie,
          },
        );
      }
      if (pending.containsKey(item.id) || item.authUnconfirmed) return item;
      if (addition == null ||
          (item.driver == '123 Open' &&
              _tokenUpdatedAt(item.authorization) >
                  _tokenUpdatedAt(addition))) {
        if (!exportOnly) pending[item.id] = {};
        return item;
      }
      final refreshed = applyNativeAuthorization(
        item,
        addition,
        observedAt: source.time?.earliest,
      );
      source.time?.consume();
      if (_isTokenAccount(item) &&
          !_matchesGrant(item, refreshed.authorization) &&
          !syncValuesEqual(refreshed.authorization, item.authorization)) {
        rotated = true;
      }
      if (_usesAppVersion(item) &&
          (mount?.usable == false ||
              (identical(refreshed, item) &&
                  _grant(item.driver, item.authorization) !=
                      _grant(item.driver, addition)))) {
        pending[item.id] = {};
      }
      return refreshed;
    }).toList();
    appdata.settings[remoteStorageAccountsSetting] = updated
        .map((item) => item.toJson())
        .toList();
    _writePendingNativeAccounts(pending, migrated: alignments);
    await appdata.saveData(false);
    if (rotated) _notifyRotation();
    if (exportOnly) return;
    final localIds = {
      ...accounts.map((item) => item.id),
      ..._pendingNativeAccounts.values.expand((ids) => ids),
    };
    for (final nativeId in additions.keys.where(
      (id) => !localIds.contains(id),
    )) {
      try {
        if (account(nativeId) != null ||
            _pendingNativeAccounts.values.any(
              (ids) => ids.contains(nativeId),
            )) {
          continue;
        }
        final lifetime = _lifetimes[nativeId];
        _throwRpcError(await rpc.invoke('deleteAccount', {'id': nativeId}));
        if (lifetime == _lifetimes[nativeId] && account(nativeId) == null) {
          _forgetDeleted(nativeId);
        }
      } catch (_) {}
    }
  }

  /// Capture before importing app-data because importing settings may replace
  /// the current value before credentials are merged.
  List<StorageAccount> captureLocalAccounts() => List.unmodifiable(accounts);

  Map get _pendingData {
    final raw = appdata.settings[appdataPendingOpenListAccountsKey];
    return raw is Map ? raw : const {};
  }

  Map<String, Set<String>> get _pendingNativeAccounts {
    final pending = <String, Set<String>>{};
    for (final entry in _pendingData.entries) {
      final raw = entry.value;
      final aliases = raw is Map ? raw['aliases'] : raw;
      if (entry.key is String && aliases is List) {
        pending[entry.key as String] = aliases.whereType<String>().toSet();
      }
    }
    return pending;
  }

  // 与本机账号同一次写入，沿用不参与同步的待注册设置。仅有观察记录时没有 aliases，
  // 因而不会触发注册。没有本机证据的未确认状态一律按外部保护处理。
  String _observationKey(StorageAccount value) => _digest(
    jsonEncode([
      value.id,
      value.driver,
      value.authorization['auth_version'],
      _grant(value.driver, value.authorization)?.refresh,
    ]),
  );

  void _saveLocalObservation(StorageAccount value) {
    final row = _pendingData[value.id];
    appdata.settings[appdataPendingOpenListAccountsKey] = {
      ..._pendingData,
      value.id: {
        if (row is Map) ...row,
        if (row is List) 'aliases': row,
        'localObservation': _observationKey(value),
      },
    };
  }

  void _clearLocalObservation(String id) {
    final row = _pendingData[id];
    if (row is! Map || !row.containsKey('localObservation')) return;
    final data = Map.of(_pendingData);
    final rest = Map.of(row)..remove('localObservation');
    if (rest.isEmpty) {
      data.remove(id);
    } else {
      data[id] = rest;
    }
    if (data.isEmpty) {
      appdata.settings.remove(appdataPendingOpenListAccountsKey);
    } else {
      appdata.settings[appdataPendingOpenListAccountsKey] = data;
    }
  }

  void _writePendingNativeAccounts(
    Map<String, Set<String>> pending, {
    Map<String, Map> migrated = const {},
  }) {
    final raw = _pendingData;
    final observations = {
      for (final entry in raw.entries)
        if (entry.value is Map &&
            entry.value['localObservation'] != null &&
            !pending.containsKey(entry.key) &&
            account(entry.key)?.authUnconfirmed == true)
          entry.key: {'localObservation': entry.value['localObservation']},
    };
    if (pending.isEmpty && observations.isEmpty) {
      appdata.settings.remove(appdataPendingOpenListAccountsKey);
      return;
    }
    appdata.settings[appdataPendingOpenListAccountsKey] = {
      ...observations,
      for (final entry in pending.entries)
        entry.key: switch (migrated[entry.key] ?? raw[entry.key]) {
          final Map attempt => {...attempt, 'aliases': entry.value.toList()},
          _ => entry.value.toList(),
        },
    };
  }

  Future<_NativeMount?> _saveNativeAccount(
    OpenListRpcClient rpc,
    StorageAccount value, {
    int? expected,
    bool mounted = false,
  }) async {
    final id = value.id;
    if (value.authUnconfirmed ||
        account(id)?.authUnconfirmed == true &&
            _matchesGrant(value, account(id)!.authorization)) {
      throw _uncertain;
    }
    final lifetime = _lifetimes[id];
    final raw = value.authorization;
    final addition = !_protocol && _usesAppVersion(value)
        ? _nativeGrant(value)
        : Map<String, dynamic>.of(raw);
    addition
      ..remove('auth_revision')
      ..remove('auth_unconfirmed')
      ..remove('auth_exchange_id')
      ..remove('auth_exchange_settled')
      ..remove('committed_auth_revision')
      ..remove('committed_auth_version');
    if (_protocol &&
        value.driver == '115 Open' &&
        (addition['limit_rate'] == null || addition['limit_rate'] == 1)) {
      addition['limit_rate'] = _open115LimitRate;
    }
    if (_protocol &&
        value.driver == 'BaiduNetdisk' &&
        _isVersionAlignment(_pendingData[id])) {
      // Core 只为缺失字段回填别名。把已校验的值写到规范字段，保留其他驱动配置。
      final grant = _grant(value.driver, raw);
      if (grant == null) throw _conflict;
      addition
        ..remove('RefreshToken')
        ..remove('access_token')
        ..['refresh_token'] = grant.refresh;
      if (grant.access.isNotEmpty) addition['AccessToken'] = grant.access;
    }
    if (mounted &&
        value.driver == '123 Open' &&
        (raw['RefreshToken'] ?? raw['refresh_token'] ?? '') != '' &&
        (raw['AccessToken'] ?? raw['access_token'] ?? '') == '') {
      addition
        ..remove('access_token')
        ..['AccessToken'] = ''
        ..['access_token_expires_at'] = 0;
    }
    final session = _session;
    final binding = openListBinding(id).version;
    final prior = account(id);
    final revision = _revisions[id];
    Future<Map<String, dynamic>> submit() {
      if (_gated(value)) {
        final current = account(id);
        if (session != _session ||
            binding != openListBinding(id).version ||
            lifetime != _lifetimes[id] ||
            !identical(rpc, _openListRpc) ||
            revision != _revisions[id] ||
            prior?.authUnconfirmed != current?.authUnconfirmed ||
            !syncValuesEqual(prior?.authorization, current?.authorization)) {
          throw _retiredAccount;
        }
      }
      return rpc.invoke('saveAccount', {
        'id': id,
        'driver': value.driver,
        'name': value.name,
        'addition': addition,
        if (_protocol) 'expected_auth_revision': expected ?? revision ?? 0,
      });
    }

    final response = _gated(value)
        ? await _dispatch115(value, submit)
        : await submit();
    if (lifetime != _lifetimes[id] || !identical(rpc, _openListRpc)) {
      throw _retiredAccount;
    }
    final error = response['error'];
    if (error is Map) {
      if (_protocol && error['code'] == 'auth_persist_failed') {
        _unpersisted.add(id);
      }
      throw openListRpcError(
        error,
        driver: value.driver,
        structured: _protocol,
      );
    }
    if (!_protocol) return null;
    final row = response['data'];
    if (row is! Map ||
        row['addition'] is! Map ||
        (row['id'] != null && row['id'] != id) ||
        (row['driver'] != null && row['driver'] != value.driver)) {
      throw _unconfirmed;
    }
    final mount = _NativeMount(row, protocol: true);
    if (mount.revision < (expected ?? _revisions[id] ?? 0) ||
        (mount.revision == 0 && _isTokenAccount(value))) {
      throw _conflict;
    }
    if (!_isTokenAccount(value)) {
      _revisions[id] = mount.revision;
      _trackPersistence(id, mount);
      if (!mount.persisted ||
          !mount.usable ||
          mount.invalid ||
          mount.unconfirmed) {
        throw mount.failure;
      }
    }
    return mount;
  }

  // 升级时 beta.9 可能已轮换且尚未返回。仅在待写摘要、来源、旧凭据排除项
  // 均吻合时接续原有确认，不使用升级后的发现时间。
  StorageAccount? _recoverInterruptedLegacyWrite(
    StorageAccount value,
    String source,
    _NativeMount mount,
    Object? prior,
  ) {
    if (!_usesAppVersion(value) ||
        prior is! Map ||
        prior['at'] is! int ||
        prior['old'] is! List ||
        (prior['source'] ?? value.id) != source ||
        prior['version'] != _tokenUpdatedAt(value.authorization) ||
        _tokenUpdatedAt(mount.addition) > 0 ||
        mount.addition.containsKey('auth_version')) {
      return null;
    }
    final expected = _grant(value.driver, value.authorization);
    final actual = _grant(value.driver, mount.addition);
    if (expected == null ||
        actual == null ||
        prior['target'] != _grantFingerprint(value.driver, expected)) {
      return null;
    }
    final old = prior['old'] as List;
    if (old.contains(_grantFingerprint(value.driver, actual)) ||
        (actual.refresh != expected.refresh &&
            old.contains(_digest(actual.refresh))) ||
        (actual.access.isNotEmpty && old.contains(_digest(actual.access))) ||
        !_isNativeRotation(value, expected, actual, mount.addition)) {
      return null;
    }
    return applyNativeAuthorization(
      value,
      mount.addition,
      observedAt: prior['at'] as int,
    );
  }

  // 只记录内核实际提交的中间版本。设备重启后必须同时核对版本和序号。
  Map<String, dynamic>? _committedBase(
    StorageAccount successor,
    _NativeMount mount,
  ) {
    final revision = mount.committedRevision;
    final version = mount.committedVersion;
    final history = authorizationHistory(successor.authorization);
    if (mount.persisted ||
        mount.unconfirmed ||
        revision == null ||
        revision <= 0 ||
        revision >= mount.revision ||
        version == null ||
        version.isEmpty ||
        history == null ||
        !history.parents.contains(version) ||
        history.version != mount.addition['auth_version'] ||
        !_matchesGrant(successor, mount.addition)) {
      return null;
    }
    return {
      'committedRevision': revision,
      'committedVersion': version,
      'successor': history.version,
    };
  }

  void _recordRecovery(
    String id,
    Map<String, dynamic> recovery,
    Set<String> aliases,
  ) {
    final prior = _pendingData[id];
    appdata.settings[appdataPendingOpenListAccountsKey] = {
      ..._pendingData,
      id: {
        if (prior is Map) ...prior,
        ...recovery,
        'aliases': aliases.toList(),
      },
    };
  }

  Future<void> _quiesceAliases(
    OpenListRpcClient rpc,
    String id,
    Set<String> aliases,
    bool Function() superseded,
  ) async {
    for (final alias in aliases) {
      if (alias == id ||
          account(alias) != null ||
          !await appdata.waitForQueuedDataSaves()) {
        throw _conflict;
      }
      await _cancelStores(alias);
      _tasks[alias]?.cancelOutstanding();
      try {
        await _pendingNativeWrites[alias];
      } on RemoteStorageException {
        // 最终状态以下面排空后的账户查询为准。
      }
      if (superseded() ||
          account(alias) != null ||
          _pendingNativeAccounts[id]?.contains(alias) != true) {
        throw _conflict;
      }
      if (!_protocol) {
        final tasks = _tasks[alias];
        if (tasks != null && !await tasks.drain(const Duration(seconds: 10))) {
          throw _uncertain;
        }
        if (superseded() || account(alias) != null) throw _conflict;
        continue;
      }
      final response = await rpc.invoke('quiesceAccount', {'accountId': alias});
      _throwRpcError(response);
      final data = response['data'];
      if (data is! Map ||
          data['quiesced'] != true ||
          superseded() ||
          account(alias) != null) {
        throw _unconfirmed;
      }
      final tasks = _tasks[alias];
      if (tasks != null && !await tasks.drain(const Duration(seconds: 10))) {
        throw _uncertain;
      }
    }
  }

  /// 持久化条件写的基线，直到回执或重启后的同一版本证明保存完成。
  Future<StorageAccount?> _registerProtocol(
    OpenListRpcClient rpc,
    StorageAccount value,
    Set<String> aliases,
    bool Function() superseded,
  ) async {
    final id = value.id;
    final mounts = await _readNativeMounts();
    if (superseded()) return null;
    if (mounts == null) throw _unconfirmed;
    final prior = _pendingData[id];
    final manual = prior is Map && prior['manual'] == true;
    var base = prior is Map ? prior['expected'] : null;
    final current = mounts[id];
    final aligning = _isVersionAlignment(prior);
    final revision = current?.revision ?? 0;
    if (revision < (_revisions[id] ?? 0) || revision < (_requested[id] ?? 0)) {
      throw _conflict;
    }
    // 崩溃时数据库可能仍是发出兑换前的未确认 A。仅允许不同刷新令牌的
    // 已救回后继 B 以确切 A 为条件写入，绝不重新发出 A。
    final repairing = prior is Map && prior['successor'] != null;
    final matchesCommit =
        repairing &&
        current != null &&
        current.persisted &&
        prior['successor'] == value.authorization['auth_version'] &&
        prior['committedRevision'] == revision &&
        (current.committedRevision == null ||
            current.committedRevision == revision) &&
        (current.committedVersion == null ||
            current.committedVersion == prior['committedVersion']) &&
        prior['committedVersion'] == current.addition['auth_version'] &&
        compareAuthorizationHistory(current.addition, value.authorization) == 1;
    if (matchesCommit) {
      if (!_differentRefresh(value, current)) throw _uncertain;
      base = revision;
    }
    var target = value;
    for (final source in [id, ...aliases]) {
      if (source != id && account(source) != null) throw _conflict;
      final mount = mounts[source];
      if (mount == null) continue;
      if (!mount.persisted) {
        _unpersisted.add(id);
        throw mount.failure;
      }
      if (aligning) {
        if (!_matchesAlignmentSource(value, mount, prior)) {
          if (mount.unconfirmed) throw _uncertain;
          if (mount.invalid) throw mount.failure;
          throw _conflict;
        }
        // 旧挂载只能证明原凭据，不参与覆盖预检时已取得的后继。
        if (!mount.addition.containsKey('auth_version')) continue;
      }
      final order = compareAuthorizationHistory(
        target.authorization,
        mount.addition,
      );
      if (mount.unconfirmed &&
          (!_differentRefresh(target, mount) || (order != -1 && !manual))) {
        if (source == id && _matchesGrant(target, mount.addition)) {
          _replaceAccount(
            target.copyWith(
              authUnconfirmed: true,
              status: StorageAuthorizationStatus.unknown,
            ),
          );
          await appdata.saveData(false);
        }
        throw _uncertain;
      }
      // 已验证为不同刷新凭据的后继或手工换绑，不能再从未确认挂载选回旧授权。
      if (mount.unconfirmed) continue;
      final matched =
          _fromMount(target, mount) ??
          _recoverInterruptedLegacyWrite(target, source, mount, prior);
      // 旧别名和当前挂载都不可被祖先、同版异凭据或分叉覆盖。
      if (order == 1 && matched == null) throw _conflict;
      if (order == 0 &&
          (target.authorization['auth_version'] !=
                  mount.addition['auth_version'] ||
              !_matchesGrant(target, mount.addition))) {
        throw _conflict;
      }
      if (source != id &&
          !manual &&
          matched == null &&
          order == null &&
          (target.authorization.containsKey('auth_version') ||
              mount.addition.containsKey('auth_version')) &&
          !_matchesGrant(target, mount.addition)) {
        throw _conflict;
      }
      if (matched != null &&
          (order == 1 ||
              !manual ||
              revision != base ||
              _matchesGrant(value, mount.addition))) {
        target = matched;
      }
    }
    for (final source in [id, ...aliases]) {
      final mount = mounts[source];
      if (mount != null &&
          compareAuthorizationHistory(target.authorization, mount.addition) ==
              1) {
        throw _conflict;
      }
    }
    final confirmed =
        current != null &&
        _matchesGrant(target, current.addition) &&
        _fromMount(target, current) != null;
    final updateRate = confirmed && current.needsRateUpdate(target);
    if (confirmed &&
        current.usable &&
        !current.unconfirmed &&
        current.state == 'ready' &&
        current.error == null &&
        !updateRate) {
      _revisions[id] = revision;
      _trackPersistence(id, current);
      return target;
    }
    if (confirmed &&
        (current.invalid || current.error == 'auth_refresh_uncertain')) {
      if (!syncValuesEqual(value.authorization, target.authorization)) {
        _replaceAccount(target);
        await appdata.saveData(false);
      }
      throw current.failure;
    }
    // 只有导入时尚未知晓挂载的目标才允许新建。已确认同版但挂载中断时，
    // 下方按当前序号重新挂载，不复用补版前的零序号。
    if (aligning &&
        current == null &&
        (prior['allowCreate'] != true || _revisions.containsKey(id))) {
      throw _conflict;
    }
    if (base is int && base != revision && !confirmed) throw _conflict;
    if (repairing && !confirmed && !matchesCommit) throw _conflict;
    if (target.authUnconfirmed) throw _uncertain;
    if (prior is Map &&
        prior['uncertain'] == true &&
        !(confirmed &&
            target.authExchangeSettled &&
            current.settled &&
            current.exchangeId == target.authExchangeId)) {
      throw openListRpcError({
        'code': 'auth_refresh_uncertain',
      }, structured: true);
    }
    // 旧别名上的刷新也必须先落到本机，不能在重启后再次消耗旧令牌。
    if (!syncValuesEqual(target.authorization, value.authorization)) {
      if (aligning) {
        appdata.settings[appdataPendingOpenListAccountsKey] = {
          ..._pendingData,
          id: _alignmentIntent(value, prior),
        };
      }
      _replaceAccount(target);
      await appdata.saveData(false);
      if (!aligning || !_matchesGrant(value, target.authorization)) {
        _notifyRotation();
      }
      return null;
    }
    final attempt = {
      if (repairing) ...prior,
      if (aligning) ..._alignmentIntent(value, prior),
      'aliases': aliases.toList(),
      'expected': revision,
      if (manual) 'manual': true,
    };
    appdata.settings[appdataPendingOpenListAccountsKey] = {
      ..._pendingData,
      id: attempt,
    };
    await appdata.saveData(false);
    if (superseded() || aliases.any((alias) => account(alias) != null)) {
      throw _conflict;
    }
    _NativeMount? receipt;
    try {
      // 仅升级限速时沿用原挂载的目录、分页和排序，凭据及版本只取已核对的目标。
      final registration = updateRate
          ? target.copyWith(
              authorization: {
                ...target.authorization,
                for (final key in const [
                  'root_folder_id',
                  'page_size',
                  'order_by',
                  'order_direction',
                ])
                  if (current.addition.containsKey(key))
                    key: current.addition[key],
              },
            )
          : target;
      receipt = await _saveNativeAccount(
        rpc,
        registration,
        expected: revision,
        mounted: current != null,
      );
    } on RemoteStorageException catch (error) {
      if (superseded()) return null;
      final failureBinding = openListBinding(id);
      if (error.code == 'auth_refresh_uncertain') {
        _saveLocalObservation(target);
        _replaceAccount(
          target.copyWith(
            authExchangeId: '',
            authUnconfirmed: true,
            status: StorageAuthorizationStatus.unknown,
          ),
        );
        appdata.settings[appdataPendingOpenListAccountsKey] = {
          ..._pendingData,
          id: {
            ...attempt,
            'uncertain': true,
            'localObservation': _observationKey(target),
          },
        };
        await appdata.saveData(false);
      }
      if ((_needsAuthCheck(error.code) && error.code != 'auth_conflict') ||
          (aligning && error.code == 'operation_failed')) {
        final latest = (await _readNativeMounts())?[id];
        if (openListBinding(id) == failureBinding &&
            (!aligning ||
                error.code == 'auth_refresh_uncertain' ||
                !superseded()) &&
            latest != null &&
            latest.revision >= revision &&
            syncValuesEqual(account(id)?.authorization, target.authorization) &&
            setEquals(_pendingNativeAccounts[id], aliases)) {
          final recovered = _fromMount(target, latest);
          if (recovered != null &&
              (!aligning ||
                  !latest.persisted ||
                  latest.unconfirmed ||
                  latest.invalid ||
                  _matchesAlignmentSource(target, latest, prior))) {
            final recovery = _committedBase(recovered, latest);
            if (recovery != null) _recordRecovery(id, recovery, aliases);
            final committed = aligning && latest.hasCommittedAuthorization;
            if (committed &&
                latest.usable &&
                latest.state == 'ready' &&
                latest.error == null &&
                aliases.isEmpty) {
              _writePendingNativeAccounts(_pendingNativeAccounts..remove(id));
            }
            _revisions[id] = latest.revision;
            _trackPersistence(id, latest);
            if (recovered.authUnconfirmed) _saveLocalObservation(recovered);
            _replaceAccount(recovered);
            await appdata.saveData(false);
            // 保存报错后 accounts 可能刚好提交了真实轮换。此时已替换本机凭据，
            // 下一轮读回将只看到同版，必须在这里通知一次。
            if (committed &&
                compareAuthorizationHistory(
                      target.authorization,
                      latest.addition,
                    ) ==
                    1 &&
                !_matchesGrant(target, recovered.authorization)) {
              _notifyRotation();
            }
          }
        }
      }
      rethrow;
    }
    if (superseded()) return null;
    if (receipt == null) throw _unconfirmed;
    // 补版本的同版回执不能用挂载时间改写原授权时间；真实后继仍按版本链采纳。
    final saved = _fromMount(
      target,
      receipt,
      receipt: !aligning && !updateRate,
    );
    if (saved == null ||
        receipt.revision < (_revisions[id] ?? 0) ||
        receipt.revision < (_requested[id] ?? 0)) {
      throw _conflict;
    }
    _revisions[id] = receipt.revision;
    _trackPersistence(id, receipt);
    if (receipt.unconfirmed ||
        !receipt.persisted ||
        !receipt.usable ||
        receipt.invalid ||
        receipt.state != 'ready' ||
        receipt.error != null) {
      final recovery = _committedBase(saved, receipt);
      if (recovery != null) _recordRecovery(id, recovery, aliases);
      if (saved.authUnconfirmed) _saveLocalObservation(saved);
      _replaceAccount(saved);
      await appdata.saveData(false);
      if (!manual &&
          !receipt.unconfirmed &&
          receipt.persisted &&
          (!aligning ||
              receipt.hasCommittedAuthorization &&
                  _matchesAlignmentSource(target, receipt, prior)) &&
          !_matchesGrant(value, saved.authorization)) {
        _notifyRotation();
      }
      throw receipt.failure;
    }
    return saved;
  }

  void _replaceAccount(StorageAccount value) {
    appdata.settings[remoteStorageAccountsSetting] = [
      for (final item in accounts)
        (item.id == value.id ? value : item).toJson(),
    ];
  }

  Future<bool> _ensureAccountInitialized(
    String id,
    bool readOnly,
    void Function() checkBinding,
  ) async {
    checkBinding();
    await ensureInitialized();
    checkBinding();
    final tasks = _tasks[id];
    if (tasks != null && tasks.needsConfirmation) {
      tasks.resumeChecks();
      throw _uncertain;
    }
    if (_afterSession.contains(id)) {
      if (tasks?.busy == true) throw _uncertain;
      await _refreshNativeAccounts(exportOnly: true, only: id);
      checkBinding();
      _afterSession.remove(id);
    }
    var checked = false;
    final existing = _recoveries[id];
    if (existing != null) {
      await existing;
      checked = true;
    }
    if (_protocol &&
        (account(id)?.authUnconfirmed == true || _unpersisted.contains(id))) {
      await _refreshNativeAccounts(exportOnly: true, only: id);
      checkBinding();
    }
    if (!checked &&
        readOnly &&
        _canCheckBaidu(id) &&
        (_pendingNativeAccounts.containsKey(id) ||
            account(id)?.authUnconfirmed == true ||
            account(id)?.authorizationIsKnownInvalid == true ||
            _ambiguous.contains(id))) {
      await _recoverBaidu(id);
      checked = true;
      checkBinding();
    }
    if (_ambiguous.contains(id)) throw _conflict;
    if (_unpersisted.contains(id) && !_pendingNativeAccounts.containsKey(id)) {
      throw openListRpcError({'code': 'auth_persist_failed'}, structured: true);
    }
    if (account(id)?.authUnconfirmed == true) throw _uncertain;
    final rpc = _openListRpc;
    if (rpc != null &&
        (_pendingNativeAccounts.containsKey(id) ||
            _pendingNativeWrites.containsKey(id))) {
      await _registerPendingNativeAccount(rpc, id);
    }
    checkBinding();
    return checked;
  }

  Future<void> _registerPendingNativeAccount(OpenListRpcClient rpc, String id) {
    return _pendingNativeWrites[id] ??= _applyPendingNativeAccount(rpc, id)
        .whenComplete(() {
          _pendingNativeWrites.remove(id);
        });
  }

  Future<(Map<String, dynamic>, int)?> _registerGrant(
    OpenListRpcClient rpc,
    StorageAccount value,
    _Grant expected,
    Set<String> pendingAliases,
    bool Function() superseded,
  ) async {
    final id = value.id;
    // 迁移时旧 ID 的注册可能尚在返回。等写入结束后再判断它是否已经轮换。
    final prior = _pendingData[id];
    final source = prior is Map && prior['source'] is String
        ? prior['source'] as String
        : id;
    if (source != id &&
        pendingAliases.contains(source) &&
        account(source) == null) {
      await _pendingNativeWrites[source];
      if (superseded()) return null;
    }
    final before = await _readNativeMounts();
    if (superseded()) return null;
    if (before == null) throw _unconfirmed;
    final target = _grantFingerprint(value.driver, expected);
    if (prior is Map && prior['activeAliases'] is Map) {
      final active = prior['activeAliases'] as Map;
      for (final alias in pendingAliases) {
        final entry = active[alias];
        if (entry is! Map) continue;
        final raw = before[alias]?.addition;
        final actual = raw == null ? null : _grant(value.driver, raw);
        if (raw == null || actual == null) throw _unconfirmed;
        if (entry['original'] == _grantFingerprint(value.driver, actual)) {
          continue;
        }
        if (entry['original'] != target ||
            !_isNativeRotation(value, expected, actual, raw)) {
          throw _conflict;
        }
        final recovered = applyNativeAuthorization(
          value,
          raw,
          observedAt: entry['at'] as int?,
        );
        _replaceAccount(recovered);
        appdata.settings[appdataPendingOpenListAccountsKey] = {
          ..._pendingData,
          id: {...prior, 'activeAliases': Map.of(active)..remove(alias)},
        };
        await appdata.saveData(false);
        _notifyRotation();
        return null;
      }
    }
    final version = _tokenUpdatedAt(value.authorization);
    final resumed =
        prior is Map &&
        prior['target'] == target &&
        prior['version'] == version &&
        prior['at'] is int &&
        prior['old'] is List;
    // 写入、驱动刷新、返回 RPC 是三个不同的时点。重启先核对已落盘的授权，
    // 不用旧刷新令牌再次登录。只在设备专用记录中保存摘要，不复制凭据。
    final old = resumed
        ? (prior['old'] as List).whereType<String>().toSet()
        : <String>{};
    bool confirmed(Map<String, dynamic>? raw) {
      if (raw == null) return false;
      final actual = _grant(value.driver, raw);
      if (actual == null) return false;
      if (value.driver == 'BaiduNetdisk' &&
          actual.access.isNotEmpty &&
          old.contains(_digest(actual.access))) {
        return false;
      }
      if (actual == expected) return true;
      if (old.contains(_grantFingerprint(value.driver, actual)) ||
          (actual.refresh != expected.refresh &&
              old.contains(_digest(actual.refresh)))) {
        return false;
      }
      return _isNativeRotation(value, expected, actual, raw);
    }

    if (resumed) {
      final mount = before[source];
      if ((source == id ||
              (pendingAliases.contains(source) && account(source) == null)) &&
          mount != null &&
          confirmed(mount.addition)) {
        final at = prior['at'] as int;
        if (source == id && mount.usable) return (mount.addition, at);
        // 旧 ID 或失败挂载上的轮换已经生效。先提交新凭据，仍保留待挂载和别名，
        // 即使下次写入中断也只会用新凭据重试。
        final recovered = applyNativeAuthorization(
          account(id)!,
          mount.addition,
          observedAt: at,
        );
        if (!syncValuesEqual(recovered.authorization, value.authorization)) {
          appdata.settings[remoteStorageAccountsSetting] = [
            for (final item in accounts)
              (item.id == id ? recovered : item).toJson(),
          ];
          appdata.settings[appdataPendingOpenListAccountsKey] = {
            ..._pendingData,
            id: pendingAliases.toList(),
          };
          await appdata.saveData(false);
          return null;
        }
      }
    }
    for (final sourceId in [id, ...pendingAliases]) {
      final raw = before[sourceId]?.addition;
      if (raw == null) continue;
      final priorGrant = _grant(value.driver, raw);
      if (priorGrant != null) {
        old.add(_grantFingerprint(value.driver, priorGrant));
        old.add(_digest(priorGrant.refresh));
      }
      final access = raw['AccessToken'] ?? raw['access_token'];
      if (value.driver == 'BaiduNetdisk' &&
          access is String &&
          access.isNotEmpty &&
          priorGrant?.refresh != expected.refresh) {
        old.add(_digest(access));
      }
    }
    final observedAt = DateTime.now().millisecondsSinceEpoch;
    appdata.settings[appdataPendingOpenListAccountsKey] = {
      ..._pendingData,
      id: {
        'aliases': pendingAliases.toList(),
        'source': id,
        'target': target,
        'version': version,
        'at': observedAt,
        'old': old.toList(),
      },
    };
    await appdata.saveData(false);
    if (superseded()) return null;
    await _saveNativeAccount(rpc, value);
    final mount = (await _readNativeMounts())?[id];
    if (mount == null || !mount.usable || !confirmed(mount.addition)) {
      throw _unconfirmed;
    }
    return (mount.addition, observedAt);
  }

  StorageAccount? _confirmedCookie(
    StorageAccount item,
    _NativeMount mount,
    Map intent,
  ) {
    if (!mount.persisted ||
        !mount.usable ||
        mount.unconfirmed ||
        mount.error != null ||
        mount.state != 'ready') {
      return null;
    }
    final cookie = mount.addition['cookie'];
    if (cookie is! String || cookie.trim().isEmpty) return null;
    final expected = intent['expected'];
    final version = intent['cookieVersion'];
    if (cookie != item.authorization['cookie'] &&
        (expected is! int ||
            mount.revision <= expected ||
            version == null ||
            item.authorization['auth_version'] != version ||
            compareAuthorizationHistory(item.authorization, mount.addition) !=
                1)) {
      return null;
    }
    return item.copyWith(
      authorization: mount.addition,
      clearStatusMessage: true,
    );
  }

  Future<void> _applyPendingNativeAccount(
    OpenListRpcClient rpc,
    String id,
  ) async {
    final quiesced = <String>{};
    final session = _session;
    while (true) {
      if (session != _session) throw _retiredAccount;
      final pendingAliases = _pendingNativeAccounts[id];
      final value = account(id);
      if (pendingAliases == null || value == null) return;
      if (_retired.contains(id)) throw _retiredAccount;
      if (value.authUnconfirmed) throw _uncertain;
      final lifetime = _lifetimes[id];
      _operationTimes.remove(id);

      bool superseded() {
        final current = account(id);
        return session != _session ||
            current == null ||
            lifetime != _lifetimes[id] ||
            current.authUnconfirmed != value.authUnconfirmed ||
            current.name != value.name ||
            !syncValuesEqual(current.authorization, value.authorization) ||
            !setEquals(_pendingNativeAccounts[id], pendingAliases);
      }

      final expected = _usesAppVersion(value)
          ? _grant(value.driver, value.authorization)
          : null;
      var registered = value;
      StorageAccount? receipt;
      final prior = _pendingData[id];
      final manual = prior is Map && prior['manual'] == true;
      final retryPersistence = _unpersisted.contains(id);
      var mounted = false;
      Map<String, dynamic>? addition;
      int? observedAt;
      try {
        if (pendingAliases.isNotEmpty) {
          final remaining = pendingAliases.difference(quiesced);
          await _quiesceAliases(rpc, id, remaining, superseded);
          quiesced.addAll(remaining);
          if (value.driver == 'Quark') {
            final mounts = await _readNativeMounts();
            if (mounts == null || superseded()) throw _conflict;
            for (final alias in pendingAliases) {
              final old = mounts[alias];
              if (old == null) continue;
              if (!old.persisted || old.unconfirmed) throw old.failure;
              final cookie = old.addition['cookie'];
              if (!manual && cookie is String && cookie.isNotEmpty) {
                registered = registered.copyWith(
                  authorization: {
                    ...registered.authorization,
                    'cookie': cookie,
                  },
                );
              }
            }
          }
        }
        if (_protocol && manual && value.driver == 'Quark') {
          final current = (await _readNativeMounts())?[id];
          if (superseded()) continue;
          final base = prior['expected'];
          if (current != null) {
            receipt = _confirmedCookie(value, current, prior);
            if (receipt != null) {
              _revisions[id] = current.revision;
              _trackPersistence(id, current);
            } else if (!current.persisted ||
                current.unconfirmed ||
                base != current.revision) {
              throw _conflict;
            }
          } else if (base != null && base != 0) {
            throw _conflict;
          }
          if (receipt == null) {
            final saved = await _saveNativeAccount(
              rpc,
              value,
              expected: base as int?,
            );
            receipt = saved == null
                ? null
                : _confirmedCookie(value, saved, prior);
            if (receipt == null) throw _unconfirmed;
          }
        } else if (_protocol && _isTokenAccount(value)) {
          receipt = await _registerProtocol(
            rpc,
            value,
            pendingAliases,
            superseded,
          );
          if (receipt == null) continue;
        } else if (expected != null) {
          final result = await _registerGrant(
            rpc,
            value,
            expected,
            pendingAliases,
            superseded,
          );
          if (result == null) continue;
          (addition, observedAt) = result;
        } else {
          // 仅 123 的内核版本可参与择新。
          if (value.driver == '123 Open' && !openListBinding(id).retry) {
            final additions = await _readNativeMounts();
            mounted = additions?[id] != null;
            for (final sourceId in [id, ...pendingAliases]) {
              final latest = additions?[sourceId]?.addition;
              if (latest != null &&
                  _tokenUpdatedAt(latest) >
                      _tokenUpdatedAt(registered.authorization)) {
                registered = applyNativeAuthorization(registered, latest);
              }
            }
          }
          if (superseded()) continue;
          final savedMount = await _saveNativeAccount(
            rpc,
            registered,
            mounted: mounted || manual,
          );
          final mount = savedMount ?? (await _readNativeMounts())?[id];
          if (mount == null || !mount.usable) throw _unconfirmed;
          addition = mount.addition;
        }
      } on RemoteStorageException {
        // 新协议可能已将失败回执中的轮换写回。不能把自己的更新视作新请求再次提交。
        if (!_protocol && superseded()) continue;
        rethrow;
      }
      if (superseded()) continue;
      if (pendingAliases.any((alias) => account(alias) != null)) {
        throw _conflict;
      }
      final updated =
          receipt ??
          applyNativeAuthorization(
            account(id)!,
            addition!,
            observedAt: observedAt,
          );
      appdata.settings[remoteStorageAccountsSetting] = [
        for (final item in accounts) (item.id == id ? updated : item).toJson(),
      ];
      final attempt = _pendingData[id];
      _writePendingNativeAccounts(_pendingNativeAccounts..remove(id));
      try {
        await appdata.saveData(false);
      } catch (_) {
        if (!_pendingNativeAccounts.containsKey(id) && account(id) != null) {
          appdata.settings[appdataPendingOpenListAccountsKey] = {
            ..._pendingData,
            id: attempt,
          };
        }
        rethrow;
      }
      if (_isTokenAccount(value) &&
          ((_protocol && manual) ||
              (prior is Map && prior['successor'] != null) ||
              (retryPersistence && !_isVersionAlignment(prior)) ||
              !_matchesGrant(value, updated.authorization))) {
        _notifyRotation();
      }
      final binding = _openListBindings[id];
      if (binding != null &&
          binding.retry &&
          binding.writes == 0 &&
          !_pendingNativeAccounts.containsKey(id)) {
        _openListBindings[id] = (
          version: binding.version,
          writes: 0,
          retry: false,
        );
        _openListBindingChanges.notifyListeners();
      }
      notifyListeners();
      for (final alias in pendingAliases) {
        if (account(alias) != null) continue;
        try {
          await _cancelStores(alias);
          if (account(alias) == null &&
              account(id) != null &&
              lifetime == _lifetimes[id]) {
            final aliasLifetime = _lifetimes[alias];
            _throwRpcError(await rpc.invoke('deleteAccount', {'id': alias}));
            if (aliasLifetime == _lifetimes[alias] && account(alias) == null) {
              _forgetDeleted(alias);
            }
          }
        } on RemoteStorageException {
          // 未能清理的旧挂载在下次初始化时重试。
        }
      }
    }
  }

  /// 合并并保存本机授权，在使用对应网盘时将变更应用到内核。
  /// [idAliases] 仅在成功后返回快照中可确认身份的账号到本机 ID 的映射。
  /// 位置由调用方在合并后应用，缺失或冲突的归档引用沿用本机账号。
  Future<void> mergeImportedSettings(
    Object? raw, {
    List<StorageAccount>? localBeforeImport,
    Object? librariesBeforeImport,
    Map<String, String>? idAliases,
    bool preserveSyncAccountId = false,
    bool preserveBackupAccount = false,
    String? importedBackupAccountId,
  }) async {
    idAliases?.clear();
    if (raw is! List) return;
    final incoming = raw
        .whereType<Map>()
        .map((item) {
          final account = StorageAccount.fromJson(item);
          for (final key in [
            'auth_revision',
            'committed_auth_revision',
            'committed_auth_version',
            'auth_unconfirmed',
            'auth_exchange_id',
            'auth_exchange_settled',
          ]) {
            if (account.authorization.containsKey(key)) {
              account.authorization.remove(key);
            }
          }
          return account;
        })
        .where((item) => item.isConfigured)
        .toList();
    final local = localBeforeImport ?? accounts;
    final syncId = parseAppDataRemoteLocation(
      appdata.settings['syncRemoteLocation'],
    )?.accountId;
    final backupId = parseAppDataRemoteLocation(
      appdata.settings['backupRemoteLocation'],
    )?.accountId;
    final aliases = <String, String>{};
    final rejectedIds = <String>{};
    List<StorageAccount> merge({required bool keepBackup}) {
      aliases.clear();
      rejectedIds.clear();
      final result = mergeRemoteStorageAccounts(
        local,
        incoming,
        idAliases: aliases,
        replaceUnmatchedLocal: true,
        preservedLocalIds: {
          ?syncId,
          if (keepBackup && backupId != null) backupId,
        },
        pinnedLocalId: preserveSyncAccountId ? syncId : null,
      );
      // 同 ID 也可能因驱动或 WebDAV 端点冲突而仅保留了本机账号。
      // 这类 ID 仍能供本机引用，但不能用来解析快照中的位置。
      for (final remote in incoming) {
        final id = aliases[remote.id];
        final target = id == null ? null : _accountById(result, id);
        if (target == null ||
            target.backend != remote.backend ||
            target.driver != remote.driver ||
            (remote.backend == StorageBackend.webdav &&
                (remote.authorization['url'] == null ||
                    !_sameWebDavEndpoint(target, remote))) ||
            (preserveSyncAccountId &&
                target.id == syncId &&
                !_sameSyncAccount(target, remote))) {
          rejectedIds.add(remote.id);
        }
      }
      return result;
    }

    var merged = merge(keepBackup: preserveBackupAccount);
    if (!preserveBackupAccount &&
        backupId != null &&
        importedBackupAccountId != null &&
        (!incoming.any((item) => item.id == importedBackupAccountId) ||
            rejectedIds.contains(importedBackupAccountId)) &&
        !aliases.containsKey(backupId)) {
      merged = merge(keepBackup: true);
    }
    final mergedIds = merged.map((item) => item.id).toSet();
    final importedLibraries = appdata.settings[remoteLibrariesSetting];
    if (idAliases != null &&
        importedLibraries is List &&
        !syncValuesEqual(importedLibraries, librariesBeforeImport)) {
      // 缺少对应账号的库不能借用仅在本机存在的同 ID 账号。
      final incomingIds = incoming.map((item) => item.id).toSet();
      for (final row in importedLibraries.whereType<Map>()) {
        final id = row['accountId'];
        if (id is String &&
            aliases.containsKey(id) &&
            !incomingIds.contains(id)) {
          rejectedIds.add(id);
        }
      }
    }
    final protectedIds = {
      for (final item in local)
        if (mergedIds.contains(item.id) &&
            (rejectedIds.contains(item.id) ||
                incoming.any(
                  (other) =>
                      (rejectedIds.contains(other.id) &&
                          other.driver == item.driver &&
                          _accountNameKey(other.name) ==
                              _accountNameKey(item.name)) ||
                      (other.id == item.id && other.authUnconfirmed),
                )))
          item.id,
    };
    final removed = local
        .where(
          (item) =>
              !mergedIds.contains(item.id) && !aliases.containsKey(item.id),
        )
        .toList();
    final removedIds = removed.map((item) => item.id).toSet();
    final remapped = aliases.entries.where(
      (entry) =>
          entry.key != entry.value &&
          !(preserveSyncAccountId && entry.value == syncId),
    );
    final replacedIds = remapped.map((entry) => entry.value).toSet();
    final openListAccounts = merged.where(
      (item) => item.backend == StorageBackend.openlist,
    );
    final openListIds = openListAccounts.map((item) => item.id).toSet();
    final changedBindings = <String>{};
    for (final value in openListAccounts) {
      final existing = _accountById(local, value.id);
      if (existing == null ||
          existing.authExchangeId != value.authExchangeId ||
          existing.authExchangeSettled != value.authExchangeSettled ||
          existing.driver != value.driver ||
          existing.authUnconfirmed != value.authUnconfirmed ||
          (value.authUnconfirmed &&
              incoming.any(
                (remote) =>
                    remote.id == value.id &&
                    remote.authUnconfirmed &&
                    mergeExchangeEvidence(value, remote) != null,
              )) ||
          replacedIds.contains(value.id) ||
          !syncValuesEqual(existing.authorization, value.authorization)) {
        changedBindings.add(value.id);
      }
    }
    final bindings = {
      ...changedBindings,
      for (final item in removed)
        if (item.backend == StorageBackend.openlist) item.id,
      for (final entry in remapped)
        if (_accountById(local, entry.key)?.backend == StorageBackend.openlist)
          entry.key,
    };
    // 回滚只复原本次导入触及的绑定和设置，生命周期始终前进。
    final previousTimes = {for (final id in bindings) id: _operationTimes[id]};
    final wasRetired = _retired.intersection(bindings);
    final wasAmbiguous = _ambiguous.intersection(bindings);
    const keys = [
      remoteStorageAccountsSetting,
      appdataPendingOpenListAccountsKey,
      remoteLibrariesSetting,
      'syncRemoteLocation',
      'backupRemoteLocation',
    ];
    final before = {
      for (final key in keys)
        if (appdata.settings.containsKey(key)) key: appdata.settings[key],
    };
    final written = <String, Object?>{};
    final busyAliases = {
      for (final entry in remapped)
        if (!_protocol &&
            (_tasks[entry.key]?.busy == true ||
                _operationTimes[entry.key]?.earliest != null))
          entry.key: _operationTimes[entry.key]?.earliest,
    };
    _updateOpenListBindings(bindings, starting: true);
    final epochs = {for (final id in bindings) id: openListBinding(id).version};
    var committed = false;
    try {
      for (final entry in remapped) {
        if (_accountById(local, entry.key) != null) {
          _retire(entry.key);
          await _cancelStores(entry.key);
        }
      }
      for (final item in removed) {
        _retire(item.id);
        await _cancelStores(item.id);
      }
      final pending = _pendingNativeAccounts;
      final migrated = <String, Map>{};
      final removedNativeIds = {
        for (final item in removed)
          if (item.backend == StorageBackend.openlist) ...{
            item.id,
            ...?pending[item.id],
          },
      };
      for (final id in changedBindings) {
        _retired.remove(id);
        _ambiguous.remove(id);
        final target = _accountById(merged, id)!;
        final existing = _accountById(local, id);
        if (target.authUnconfirmed) _clearLocalObservation(id);
        // 导入可能早于首次 accounts 返回，或把原本机 ID 合并成别名。
        // 先保留复核意图，是否需要新建挂载只能由后续内核查询确定。
        if (target.driver == 'BaiduNetdisk' && !target.authUnconfirmed) {
          final source =
              existing ??
              local.where((old) => aliases[old.id] == id).firstOrNull;
          if (source != null && source.driver == target.driver) {
            final prior = _pendingData[source.id];
            final aligning = _isVersionAlignment(prior);
            final before = _grant(source.driver, source.authorization);
            final after = _grant(target.driver, target.authorization);
            final sameTokens =
                before != null &&
                after != null &&
                before.refresh == after.refresh &&
                before.access == after.access;
            // 初始化完成前也要把可信后继与原挂载摘要一起落盘。
            if (aligning &&
                (before == null ||
                    after == null ||
                    before.client != after.client ||
                    (source.authorization['auth_version'] !=
                                target.authorization['auth_version'] ||
                            !sameTokens) &&
                        compareAuthorizationHistory(
                              source.authorization,
                              target.authorization,
                            ) !=
                            1)) {
              throw _conflict;
            }
            if (aligning ||
                (sameTokens &&
                    authorizationHistory(target.authorization) != null &&
                    (prior == null || prior is List) &&
                    (replacedIds.contains(id) ||
                        (_revisions[id] ?? 0) == 0 ||
                        !source.authorization.containsKey('auth_version')))) {
              pending.putIfAbsent(id, () => {});
              final changingId = source.id != id;
              migrated[id] = {
                ..._alignmentIntent(source, prior is Map ? prior : null),
                if (changingId || !aligning) ...{
                  'allowCreate': !_revisions.containsKey(id),
                  'expected': _revisions[id] ?? 0,
                },
              };
              continue;
            }
          }
        }
        if (existing != null &&
            !replacedIds.contains(id) &&
            _matchesGrant(existing, target.authorization) &&
            (target.authUnconfirmed || _revisions.containsKey(id))) {
          continue;
        }
        // 首次导入的未确认账号只保留身份和引用，不登记自动挂载意图。
        if (_accountById(merged, id)?.authUnconfirmed == true &&
            !replacedIds.contains(id)) {
          pending.remove(id);
          continue;
        }
        pending.putIfAbsent(id, () => {});
        if (_protocol ||
            _pendingData[id] is Map && _pendingData[id]['uncertain'] == true) {
          migrated[id] = {
            if (_revisions[id] != null) 'expected': _revisions[id],
          };
        }
      }
      for (final entry in remapped) {
        if (openListIds.contains(entry.value)) {
          final prior = _pendingData[entry.key];
          if (prior is Map) {
            final target = _accountById(merged, entry.value)!;
            final grant = _usesAppVersion(target)
                ? _grant(target.driver, target.authorization)
                : null;
            if (grant != null &&
                prior['target'] == _grantFingerprint(target.driver, grant) &&
                prior['version'] == _tokenUpdatedAt(target.authorization)) {
              migrated[entry.value] = {
                ...prior,
                'source': prior['source'] ?? entry.key,
              };
            }
          }
          final original = _accountById(local, entry.key);
          if (original != null &&
              _usesAppVersion(original) &&
              busyAliases.containsKey(entry.key)) {
            final grant = _grant(original.driver, original.authorization);
            final priorTarget = migrated[entry.value] ?? {};
            migrated[entry.value] = {
              ...priorTarget,
              'activeAliases': {
                if (priorTarget['activeAliases'] is Map)
                  ...priorTarget['activeAliases'] as Map,
                entry.key: {
                  'original': grant == null
                      ? null
                      : _grantFingerprint(original.driver, grant),
                  'at': busyAliases[entry.key],
                },
              },
            };
          }
          final oldAliases = pending.remove(entry.key);
          pending[entry.value]!.addAll({entry.key, ...?oldAliases});
        }
      }
      pending.removeWhere((id, _) => !openListIds.contains(id));
      removedNativeIds
        ..removeAll(openListIds)
        ..removeAll(pending.values.expand((ids) => ids));
      if ((protectedIds.isNotEmpty || rejectedIds.isNotEmpty) &&
          importedLibraries is List) {
        final keep = [
          if (librariesBeforeImport is List)
            for (final row in librariesBeforeImport.whereType<Map>())
              if (protectedIds.contains(row['accountId'])) row,
        ];
        appdata.settings[remoteLibrariesSetting] = [
          ...keep,
          for (final row in importedLibraries.whereType<Map>())
            if (!rejectedIds.contains(row['accountId']) &&
                !keep.any((old) => old['id'] == row['id']))
              row,
        ];
      }
      _remapAccountReferences(aliases);
      final backupLocation = appdata.settings['backupRemoteLocation'];
      if (backupLocation is Map &&
          removedIds.contains(backupLocation['accountId'])) {
        appdata.settings['backupRemoteLocation'] = null;
      }
      appdata.settings[remoteStorageAccountsSetting] = merged
          .map((item) => item.toJson())
          .toList();
      _writePendingNativeAccounts(pending, migrated: migrated);
      for (final key in keys) {
        written[key] = appdata.settings[key];
      }
      await appdata.saveData(false);
      committed = true;
      for (final item in removed) {
        _readSchedulers.remove('${App.dataPath}:${item.id}');
      }

      final rpc = _openListRpc;
      if (_openListReady && rpc != null) {
        for (final id in removedNativeIds) {
          await _deleteNativeAccount(rpc, id);
        }
      }
      idAliases?.addAll({
        for (final remote in incoming)
          if (!rejectedIds.contains(remote.id)) remote.id: aliases[remote.id]!,
      });
      notifyListeners();
    } finally {
      if (!committed) {
        for (final key in written.keys) {
          if (!identical(appdata.settings[key], written[key])) continue;
          if (before.containsKey(key)) {
            appdata.settings[key] = before[key];
          } else {
            appdata.settings.remove(key);
          }
        }
        for (final id in bindings) {
          if (epochs[id] != openListBinding(id).version) continue;
          _retire(id);
          if (!wasRetired.contains(id)) _retired.remove(id);
          if (wasAmbiguous.contains(id)) _ambiguous.add(id);
          final times = previousTimes[id];
          if (times != null) _operationTimes.putIfAbsent(id, () => times);
          _recoveries.remove(id);
          _readbacks.remove(id);
        }
      }
      _updateOpenListBindings(
        bindings,
        starting: false,
        retry: committed ? false : null,
      );
    }
  }

  /// 外层导入恢复旧设置后，仅重新启用这次实际恢复的账号，不复用已取消的 store。
  void restoreImportedBindings(List<StorageAccount> previous) {
    for (final item in previous) {
      final id = item.id;
      if (!_retired.contains(id) ||
          openListBinding(id).changing ||
          !syncValuesEqual(account(id)?.toJson(), item.toJson())) {
        continue;
      }
      _retired.remove(id);
      _recoveries.remove(id);
      _readbacks.remove(id);
      if (_openListReady &&
          !_revisions.containsKey(id) &&
          item.backend == StorageBackend.openlist &&
          !item.authUnconfirmed) {
        _writePendingNativeAccounts(
          _pendingNativeAccounts..putIfAbsent(id, () => {}),
        );
      }
    }
  }

  void _remapAccountReferences(Map<String, String> aliases) {
    for (final key in const ['syncRemoteLocation', 'backupRemoteLocation']) {
      final location = appdata.settings[key];
      if (location is Map && aliases.containsKey(location['accountId'])) {
        appdata.settings[key] = {
          ...location,
          'accountId': aliases[location['accountId']],
        };
      }
    }
    final libraries = appdata.settings[remoteLibrariesSetting];
    if (libraries is List) {
      appdata.settings[remoteLibrariesSetting] = [
        for (final library in libraries)
          if (library is Map && aliases.containsKey(library['accountId']))
            {...library, 'accountId': aliases[library['accountId']]}
          else
            library,
      ];
    }
  }

  Future<RemoteLibrary> saveLibrary(
    RemoteLibrary value, {
    bool sync = true,
  }) async {
    final id = value.id.isEmpty ? _uuid.v4() : value.id;
    final library = RemoteLibrary(
      id: id,
      sourceKey: value.sourceKey.isEmpty
          ? 'remote_library_$id'
          : value.sourceKey,
      accountId: value.accountId,
      directories: value.directories,
      name: value.name,
      autoRefresh: value.autoRefresh,
      refreshIntervalMinutes: value.refreshIntervalMinutes,
    ).normalized();
    if (!library.isMountable) {
      throw ArgumentError(
        'A comic library needs an id, source key, account and directory',
      );
    }
    await _updateLibrary(id, library, sync: sync);
    return library;
  }

  Future<void> removeLibrary(String id) => _updateLibrary(id, null, sync: true);

  Future<void> _updateLibrary(
    String id,
    RemoteLibrary? value, {
    required bool sync,
  }) async {
    final raw = appdata.settings[remoteLibrariesSetting];
    if (raw != null && raw is! List) {
      throw const FormatException('Invalid remote library settings');
    }
    // 只编辑可挂载的同 ID 记录，原样保留异常项、迁移引用及其他库的未知字段。
    final result = <Object?>[];
    var matched = false;
    for (final row in raw as List? ?? const []) {
      final current = row is Map && row['id'] == id
          ? RemoteLibrary.tryRead(row)
          : null;
      if (current == null || !current.isMountable) {
        result.add(row);
        continue;
      }
      if (!matched && value != null) {
        final json = value.toJson();
        if (syncValuesEqual(current.toJson(), json)) return;
        result.add(json);
      }
      matched = true;
    }
    if (!matched) {
      if (value == null) return;
      result.add(value.toJson());
    }
    appdata.settings[remoteLibrariesSetting] = result;
    await appdata.saveData(false);
    if (sync) appdata.notifySettingsChanged();
    notifyListeners();
  }

  List<StorageAccount> _readAccounts() => _readList(
    appdata.settings[remoteStorageAccountsSetting],
    StorageAccount.fromJson,
  );
  List<RemoteLibrary> _readLibraries({bool mountableOnly = false}) {
    final raw = appdata.settings[remoteLibrariesSetting];
    if (raw is! List) return const [];
    final seen = <String>{};
    return [
      for (final row in raw)
        if (RemoteLibrary.tryRead(row) case final library?)
          if (!mountableOnly || library.isMountable && seen.add(library.id))
            library,
    ];
  }
}

// beta.9 的四个驱动不保存授权时间，123 另有内核时间。
bool _isTokenAccount(StorageAccount account) =>
    _usesAppVersion(account) ||
    (account.backend == StorageBackend.openlist &&
        account.driver == '123 Open');

bool _usesAppVersion(StorageAccount account) =>
    account.backend == StorageBackend.openlist &&
    const {
      'BaiduNetdisk',
      '115 Open',
      'Onedrive',
      'GoogleDrive',
    }.contains(account.driver);

Map<String, dynamic> _nativeGrant(StorageAccount account) {
  final auth = normalizeOpenListAuthorization(
    account.authorization,
    driver: account.driver,
  )..remove('token_updated_at');
  if (!account.authorization.containsKey('use_online_api')) {
    auth.remove('use_online_api');
  }
  // UpdateStorage 在旧驱动上反序列化，缺字段会留下旧账号的访问令牌。
  if (account.driver == 'BaiduNetdisk') auth['AccessToken'] ??= '';
  auth
    ..remove('auth_version')
    ..remove('auth_parents');
  return auth;
}

const _unconfirmed = RemoteStorageException(
  'Storage authorization was not updated',
);

String _digest(String value) => sha256.convert(utf8.encode(value)).toString();

String _grantFingerprint(String driver, _Grant grant) => _digest(
  jsonEncode([
    driver,
    grant.refresh,
    grant.access,
    grant.client.online,
    grant.client.id,
    grant.client.secret,
  ]),
);

/// Core 成功回执使用空字符串，旧桥接也可能省略该字段或返回 null。
String? openListRefreshErrorCode(Map<Object?, Object?> row) {
  final code = row['refresh_error_code']?.toString().trim();
  return code == null || code.isEmpty ? null : code;
}

String _exchangeId(Map row) => row['auth_exchange_id'] is String
    ? (row['auth_exchange_id'] as String).trim()
    : '';

class _NativeMount {
  _NativeMount(Map row, {required bool protocol})
    : driver = row['driver'] is String ? row['driver'] as String : null,
      addition = Map<String, dynamic>.from(row['addition'] as Map)
        ..remove('auth_revision'),
      disabled = row['disabled'] == true,
      usable =
          row['disabled'] != true &&
          (!row.containsKey('status') || row['status'] == 'work'),
      revision = protocol && row['auth_revision'] is int
          ? row['auth_revision'] as int
          : 0,
      persisted = !protocol || row['persisted'] == true,
      state = row['auth_state']?.toString(),
      exchangeId = _exchangeId(row),
      settled =
          row['auth_exchange_settled'] == true && _exchangeId(row).isNotEmpty,
      unconfirmed =
          row['auth_unconfirmed'] == true ||
          openListRefreshErrorCode(row) == 'auth_refresh_uncertain',
      committedRevision = row['committed_auth_revision'] is int
          ? row['committed_auth_revision'] as int
          : null,
      committedVersion = row['committed_auth_version'] as String?,
      error = openListRefreshErrorCode(row) {
    if (protocol &&
        (row['auth_revision'] is! int ||
            revision < 0 ||
            row['persisted'] is! bool ||
            row['disabled'] is! bool ||
            row['status'] is! String ||
            !const {
              'ready',
              'invalid',
              'pending',
              'unknown',
            }.contains(state))) {
      throw _unconfirmed;
    }
  }
  final String? driver;
  final Map<String, dynamic> addition;
  final bool disabled;
  final bool usable;
  final int revision;
  final bool persisted;
  final bool unconfirmed;
  final String exchangeId;
  final bool settled;
  final int? committedRevision;
  final String? committedVersion;
  final String? state;
  final String? error;

  // 仅迁移内核明确返回的旧默认值，不因缺少字段而重挂已有账号。
  bool needsRateUpdate(StorageAccount account) =>
      account.driver == '115 Open' && addition['limit_rate'] == 1;

  bool get invalid =>
      (state == 'invalid' && error == null) ||
      error == 'invalid_grant' ||
      error == 'invalid_client';

  // 挂载探测超时或被限流时，授权本身仍可能已经提交。
  bool get hasCommittedAuthorization =>
      persisted &&
      !disabled &&
      !unconfirmed &&
      !invalid &&
      revision > 0 &&
      authorizationHistory(addition) != null &&
      (state == 'ready' || state == 'unknown') &&
      (error == null ||
          error == 'rate_limited' ||
          error == 'auth_service_error' ||
          error == 'operation_failed');

  RemoteStorageException get failure {
    // 旧内核可能同时记录 115 服务错误和刷新未确认，此时不能重用原刷新令牌。
    if (persisted &&
        driver == '115 Open' &&
        unconfirmed &&
        error == 'auth_service_error') {
      return _uncertain;
    }
    return openListRpcError({
      'code': !persisted
          ? 'auth_persist_failed'
          : error ??
                (unconfirmed
                    ? 'auth_refresh_uncertain'
                    : invalid
                    ? 'invalid_grant'
                    : 'operation_failed'),
      'message': 'Storage authorization was not updated',
    }, structured: true);
  }
}

bool _needsAuthCheck(String? code) => const {
  'rate_limited',
  'auth_conflict',
  'auth_persist_failed',
  'auth_refresh_uncertain',
  'auth_service_error',
  'invalid_grant',
  'invalid_client',
}.contains(code);

const _uncertain = RemoteStorageException(
  'Storage authorization refresh could not be confirmed.',
  code: 'auth_refresh_uncertain',
  structured: true,
);
const _retiredAccount = RemoteStorageException(
  'Storage account changed',
  code: 'cancelled',
);

const _conflict = RemoteStorageException(
  'Storage account changed',
  code: 'auth_conflict',
  structured: true,
);

bool _differentRefresh(StorageAccount successor, _NativeMount source) {
  final before = _grant(successor.driver, source.addition);
  final after = _grant(successor.driver, successor.authorization);
  return before != null &&
      after != null &&
      before.client == after.client &&
      before.refresh.isNotEmpty &&
      after.refresh.isNotEmpty &&
      before.refresh != after.refresh;
}

bool _matchesGrant(StorageAccount value, Map<String, dynamic> raw) {
  if (!_isTokenAccount(value)) {
    return value.authorization['cookie'] == raw['cookie'];
  }
  final expected = _grant(value.driver, value.authorization);
  return expected != null && expected == _grant(value.driver, raw);
}

// 在第一次登记时固定旧挂载的凭据摘要。后继替换本机授权时沿用同一来源，
// 兼容早期只有 alignVersion 的本机记录，且不复制令牌到待注册设置。
Map _alignmentIntent(StorageAccount source, [Map? prior]) {
  final original = _grant(source.driver, source.authorization);
  if (original == null) throw _conflict;
  return {
    'expected': 0,
    ...?prior,
    'alignVersion': true,
    'legacyGrant':
        prior?['legacyGrant'] ?? _grantFingerprint(source.driver, original),
  };
}

bool _isVersionAlignment(Object? attempt) =>
    attempt is Map &&
    attempt['alignVersion'] == true &&
    attempt['aliases'] is List &&
    attempt['manual'] != true &&
    attempt['uncertain'] != true &&
    attempt['successor'] == null;

// 有历史的挂载按客户端与版本链核对。只有完全没有历史的旧百度挂载
// 才要求明确的在线接口、两枚非空令牌和零序号。
bool _matchesAlignmentSource(
  StorageAccount local,
  _NativeMount mount,
  Object? attempt,
) {
  final auth = local.authorization;
  final raw = mount.addition;
  final endpoint = auth['api_url_address'];
  if (local.driver != 'BaiduNetdisk' ||
      mount.driver != local.driver ||
      _invalidGrant(local) ||
      local.authUnconfirmed ||
      authorizationHistory(auth) == null ||
      _tokenUpdatedAt(auth) == 0 ||
      mount.disabled ||
      mount.invalid ||
      mount.unconfirmed ||
      !mount.persisted ||
      (endpoint ?? '') != (raw['api_url_address'] ?? '')) {
    return false;
  }
  // _grant 对在线刷新会忽略自建密钥，补写版本时仍要求两侧客户端字段相符。
  for (final key in const [
    'client_id',
    'ClientID',
    'client_uid',
    'client_secret',
    'ClientSecret',
    'client_key',
  ]) {
    if ((auth[key] ?? '') != (raw[key] ?? '')) return false;
  }
  final actual = _grant(local.driver, raw);
  if (actual == null ||
      (raw.containsKey('refresh_token') &&
          raw['refresh_token'] != actual.refresh) ||
      (raw.containsKey('AccessToken') && raw['AccessToken'] != actual.access)) {
    return false;
  }
  // 同版或可信后继已经落盘，挂载有可能尚未完成。仍须按实际序号恢复，
  // 不能将带有历史的记录当成旧版，也不允许分叉覆盖。
  if (raw.containsKey('auth_version')) {
    return mount.hasCommittedAuthorization &&
        actual.client == _grant(local.driver, auth)?.client &&
        (_fromMount(local, mount) != null ||
            compareAuthorizationHistory(auth, raw) == -1);
  }
  final previous = attempt is Map ? attempt['legacyGrant'] : null;
  return mount.revision == 0 &&
      auth['use_online_api'] == true &&
      raw['use_online_api'] == true &&
      endpoint is String &&
      endpoint.trim().isNotEmpty &&
      mount.usable &&
      mount.state == 'ready' &&
      mount.error == null &&
      mount.exchangeId.isEmpty &&
      (mount.committedRevision ?? 0) == 0 &&
      (mount.committedVersion ?? '').isEmpty &&
      !raw.containsKey('auth_parents') &&
      !raw.containsKey('token_updated_at') &&
      actual.access.trim().isNotEmpty &&
      (local.authExchangeId.isEmpty ||
          local.authExchangeSettled && _isVersionAlignment(attempt)) &&
      (previous == null
          ? actual == _grant(local.driver, auth)
          : previous == _grantFingerprint(local.driver, actual));
}

// 新协议只接受内核报告的实际时间。缓存中的旧挂载、分叉和换绑不能被当作刷新。
StorageAccount? _fromMount(
  StorageAccount local,
  _NativeMount mount, {
  bool receipt = false,
  bool legacy = false,
  bool localObservation = false,
}) {
  final raw = mount.addition;
  final prior = local.authorization;
  final actual = _grant(local.driver, raw);
  final previous = _grant(local.driver, prior);
  if (actual == null ||
      (previous != null && actual.client != previous.client) ||
      (local.driver == 'GoogleDrive' &&
          prior['use_online_api'] == false &&
          actual.client.online)) {
    return null;
  }
  final order = compareAuthorizationHistory(prior, raw);
  final sameVersion = prior['auth_version'] == raw['auth_version'];
  final changed = previous != actual;
  final sameRefresh =
      previous != null &&
      actual.refresh == previous.refresh &&
      actual.refresh.isNotEmpty;
  final sameExchange =
      local.authExchangeId.isNotEmpty &&
      local.authExchangeId == mount.exchangeId;
  if (local.authUnconfirmed && sameRefresh) {
    // 旧 ready 无法证明另一设备的兑换未消耗。原设备明确结束，或相同兑换结清才可恢复。
    final locallyFinished =
        localObservation &&
        local.authExchangeId.isEmpty &&
        (mount.state == 'ready' ||
            mount.error == 'rate_limited' ||
            mount.error == 'auth_service_error');
    if (!mount.persisted ||
        (mount.unconfirmed && !localObservation) ||
        (!mount.unconfirmed &&
            !(sameExchange && mount.settled) &&
            !locallyFinished)) {
      return local;
    }
  }
  if (sameRefresh &&
      sameExchange &&
      local.authExchangeSettled &&
      mount.unconfirmed) {
    return local;
  }
  if (local.authUnconfirmed &&
      !sameRefresh &&
      order != 1 &&
      !receipt &&
      prior.containsKey('auth_version')) {
    return null;
  }
  if (changed) {
    if (legacy &&
        previous != null &&
        _isNativeRotation(local, previous, actual, raw)) {
      return applyNativeAuthorization(local, raw);
    }
    final upgradedSuccessor =
        previous != null &&
        !prior.containsKey('auth_version') &&
        !mount.persisted &&
        mount.committedVersion != null &&
        mount.committedVersion!.isNotEmpty &&
        mount.committedRevision != null &&
        mount.committedRevision! > 0 &&
        mount.revision > mount.committedRevision! &&
        authorizationHistory(raw)?.parents.contains(mount.committedVersion) ==
            true &&
        _differentRefresh(local, mount);
    if (order == -1 ||
        order == 0 ||
        _tokenUpdatedAt(raw) == 0 ||
        (order == null &&
            !upgradedSuccessor &&
            (prior.containsKey('auth_version') ||
                (!receipt &&
                    _tokenUpdatedAt(raw) <= _tokenUpdatedAt(prior)))) ||
        (local.driver != '115 Open' &&
            previous != null &&
            previous.refresh != actual.refresh &&
            previous.access.isNotEmpty &&
            previous.access == actual.access)) {
      return null;
    }
  } else if (!sameVersion && prior.containsKey('auth_version') && order != 1) {
    return null;
  }
  final adopt =
      changed ||
      (receipt && sameVersion && _tokenUpdatedAt(raw) > 0) ||
      order == 1 ||
      (prior['auth_version'] == null && authorizationHistory(raw) != null) ||
      (!prior.containsKey('token_updated_at') && _tokenUpdatedAt(raw) > 0);
  final invalid = mount.invalid;
  final settled = mount.persisted && !mount.unconfirmed && mount.settled;
  final preserveSettlement =
      sameRefresh &&
      local.authExchangeSettled &&
      !mount.unconfirmed &&
      !settled;
  final recovered =
      !mount.unconfirmed &&
      (changed ||
          (mount.state == 'ready' && mount.usable && mount.error == null));
  final updatedRate =
      local.driver == '115 Open' &&
      prior['limit_rate'] == 1 &&
      raw['limit_rate'] == _open115LimitRate &&
      mount.persisted &&
      recovered;
  return local.copyWith(
    authorization: !adopt
        ? updatedRate
              ? {...prior, 'limit_rate': _open115LimitRate}
              : prior
        : !changed && _tokenUpdatedAt(raw) == 0 && _tokenUpdatedAt(prior) > 0
        ? {...raw, 'token_updated_at': prior['token_updated_at']}
        : raw,
    authUnconfirmed: mount.unconfirmed,
    authExchangeId: preserveSettlement
        ? local.authExchangeId
        : mount.exchangeId,
    authExchangeSettled: preserveSettlement || settled,
    status: mount.unconfirmed
        ? StorageAuthorizationStatus.unknown
        : invalid
        ? StorageAuthorizationStatus.invalid
        : recovered && local.authorizationIsKnownInvalid
        ? StorageAuthorizationStatus.unknown
        : local.status,
    statusMessage:
        mount.unconfirmed || invalid || !mount.persisted || mount.error != null
        ? mount.failure.message
        : null,
    clearStatusMessage:
        !mount.unconfirmed &&
        !invalid &&
        mount.persisted &&
        mount.error == null &&
        recovered,
  );
}

typedef _Grant = ({
  String refresh,
  String access,
  ({bool online, String id, String secret}) client,
});

// 只比较驱动真正保存的凭据。目录、分页、回调字段和内存访问令牌不代表轮换。
_Grant? _grant(String driver, Map<String, dynamic> raw) {
  for (final (snake, pascal) in const [
    ('refresh_token', 'RefreshToken'),
    ('access_token', 'AccessToken'),
    ('client_id', 'ClientID'),
    ('client_secret', 'ClientSecret'),
  ]) {
    if (raw[snake] != null &&
        raw[snake] != '' &&
        raw[pascal] != null &&
        raw[pascal] != '' &&
        raw[snake] != raw[pascal]) {
      return null;
    }
  }
  final provider = raw['driver_txt'] ?? raw['driver'];
  if (provider != null &&
      provider != '' &&
      provider != driver &&
      provider != openListLoginDrivers[driver]) {
    return null;
  }
  final auth = normalizeOpenListAuthorization(raw, driver: driver);
  if (driver == '123 Open') {
    final refresh = auth['RefreshToken'] ?? '';
    final access = auth['AccessToken'] ?? '';
    final id = auth['ClientID'] ?? '';
    final secret = auth['ClientSecret'] ?? '';
    if (refresh is! String ||
        access is! String ||
        id is! String ||
        secret is! String ||
        id.trim().isEmpty != secret.trim().isEmpty ||
        (refresh.trim().isEmpty && id.trim().isEmpty)) {
      return null;
    }
    return (
      refresh: refresh,
      access: access,
      client: (online: id.isEmpty, id: id, secret: secret),
    );
  }
  final refresh = auth['refresh_token'];
  if (refresh is! String || refresh.trim().isEmpty) return null;
  final access = switch (driver) {
    'BaiduNetdisk' => auth['AccessToken'] ?? '',
    '115 Open' => auth['access_token'],
    _ => '',
  };
  if (access is! String || (driver == '115 Open' && access.trim().isEmpty)) {
    return null;
  }
  final online = driver == '115 Open' ? true : auth['use_online_api'] ?? true;
  final id = auth['client_id'] ?? '';
  final secret = auth['client_secret'] ?? '';
  if (online is! bool || id is! String || secret is! String) return null;
  if (driver != '115 Open' &&
      (online
          ? auth['api_url_address'] == '' ||
                (driver == 'GoogleDrive' &&
                    (id.isNotEmpty || secret.isNotEmpty) &&
                    !(raw['use_online_api'] == true &&
                        raw['api_url_address'] ==
                            'https://api.oplist.org/googleui/renewapi'))
          : id.trim().isEmpty || secret.trim().isEmpty)) {
    return null;
  }
  return (
    refresh: refresh,
    access: access,
    client: (
      online: online,
      id: online ? '' : id,
      secret: online ? '' : secret,
    ),
  );
}

int _nextVersion(int previous, [int? at]) {
  final now = at ?? DateTime.now().millisecondsSinceEpoch;
  return now > previous ? now : previous + 1;
}

// 编辑器和旧版快照可能在更换刷新令牌时仍带着前一组隐藏的访问令牌。
StorageAccount _withoutReusedAccess(
  StorageAccount value,
  StorageAccount previous,
) {
  final old = _grant(previous.driver, previous.authorization);
  final next = _grant(value.driver, value.authorization);
  if (old == null ||
      next == null ||
      old.refresh == next.refresh ||
      old.access.isEmpty ||
      old.access != next.access) {
    return value;
  }
  return value.copyWith(
    authorization: Map.of(value.authorization)
      ..addAll({if (value.driver == '123 Open') 'access_token_expires_at': 0})
      ..remove('AccessToken')
      ..remove('access_token'),
  );
}

StorageAccount _versionForSave(
  StorageAccount account,
  StorageAccount? previous, {
  bool protocol = false,
}) {
  final auth = Map<String, dynamic>.of(account.authorization)
    ..remove('auth_revision')
    ..remove('auth_version')
    ..remove('auth_parents')
    ..remove('token_updated_at');
  final next = _grant(account.driver, auth);
  final old = previous == null
      ? null
      : _grant(account.driver, previous.authorization);
  final version = previous == null
      ? 0
      : _tokenUpdatedAt(previous.authorization);
  if (next != null && next != old && !account.authorizationIsKnownInvalid) {
    if (protocol) {
      final history = previous == null
          ? null
          : authorizationHistory(previous.authorization);
      auth['auth_version'] = const Uuid().v4();
      auth['auth_parents'] = <String>[
        if (history != null) ...[history.version, ...history.parents.take(7)],
      ];
      auth['token_updated_at'] = DateTime.now().millisecondsSinceEpoch;
    } else {
      auth['token_updated_at'] = _nextVersion(version);
    }
  } else if (previous != null && next == old) {
    for (final key in ['auth_version', 'auth_parents', 'token_updated_at']) {
      if (previous.authorization.containsKey(key)) {
        auth[key] = previous.authorization[key];
      }
    }
  }
  final result = account.copyWith(
    authorization: auth,
    authUnconfirmed:
        previous?.authUnconfirmed == true && old?.refresh == next?.refresh,
    authExchangeId:
        old == next ||
            previous?.authUnconfirmed == true && old?.refresh == next?.refresh
        ? previous?.authExchangeId ?? ''
        : '',
    authExchangeSettled: old == next && previous?.authExchangeSettled == true,
  );
  return (account.driver == 'BaiduNetdisk' || account.driver == '123 Open') &&
          previous != null
      ? _withoutReusedAccess(result, previous)
      : result;
}

bool _invalidGrant(StorageAccount account) =>
    account.authorizationIsKnownInvalid ||
    (account.status == StorageAuthorizationStatus.unknown &&
        isOpenListEmptyTokenError(account.driver, account.statusMessage));

/// 只移植同一账号、同一刷新凭据的兑换状态，不替换访问令牌或账号配置。
StorageAccount? mergeExchangeEvidence(
  StorageAccount local,
  StorageAccount remote,
) {
  if (!_isTokenAccount(local) ||
      local.id != remote.id ||
      local.backend != remote.backend ||
      local.driver != remote.driver) {
    return null;
  }
  final a = _grant(local.driver, local.authorization);
  final b = _grant(remote.driver, remote.authorization);
  if (a == null ||
      b == null ||
      a.client != b.client ||
      a.refresh.isEmpty ||
      a.refresh != b.refresh) {
    return null;
  }
  final same =
      local.authExchangeId.isNotEmpty &&
      local.authExchangeId == remote.authExchangeId;
  if (remote.authUnconfirmed) {
    if (same && local.authExchangeSettled) return local;
    if (local.authUnconfirmed && local.authExchangeId.isNotEmpty && !same) {
      return local;
    }
    return local.copyWith(
      authUnconfirmed: true,
      authExchangeId: remote.authExchangeId,
      authExchangeSettled: false,
      status: StorageAuthorizationStatus.unknown,
      statusMessage: _uncertain.message,
    );
  }
  if (same &&
      remote.authExchangeSettled &&
      !remote.authorizationIsKnownInvalid) {
    return local.copyWith(
      authUnconfirmed: false,
      authExchangeSettled: true,
      clearStatusMessage: true,
    );
  }
  return null;
}

bool _preferImported(StorageAccount local, StorageAccount incoming) {
  if (incoming.authorizationIsKnownInvalid || incoming.authUnconfirmed) {
    return false;
  }
  final current = local.authorization;
  final next = incoming.authorization;
  final history = compareAuthorizationHistory(current, next);
  if (_isTokenAccount(local)) {
    if (local.authUnconfirmed) {
      final a = _grant(local.driver, current);
      final b = _grant(incoming.driver, next);
      if (history != 1 ||
          a == null ||
          b == null ||
          a.refresh == b.refresh ||
          a.client != b.client) {
        return false;
      }
    }
    if (history == 0 || history == -1) return false;
    if (history == 1 && _tokenUpdatedAt(next) == 0) return false;
    if (history == null &&
        (current.containsKey('auth_version') ||
            next.containsKey('auth_version'))) {
      // 同名归并只统一 ID。不同授权链不能凭名称证明属于同一用户。
      if (local.id != incoming.id || _tokenUpdatedAt(next) == 0) return false;
      if (current.containsKey('auth_version') &&
          next.containsKey('auth_version') &&
          _grant(local.driver, current)?.client !=
              _grant(local.driver, next)?.client) {
        return false;
      }
    }
  }
  final version =
      history ?? _tokenUpdatedAt(next).compareTo(_tokenUpdatedAt(current));
  if (local.driver == '123 Open') {
    return _grant(local.driver, next) != null &&
        _hasActualAuthorization(next) &&
        (version > 0 ||
            (version == 0 &&
                local.authorizationIsKnownInvalid &&
                _authorizationTokensChanged(current, next)));
  }
  if (!_usesAppVersion(local)) return local.authorizationIsKnownInvalid;
  final candidate = _grant(local.driver, next);
  if (candidate == null || _invalidGrant(incoming) || version < 0) return false;
  final existing = _grant(local.driver, current);
  // 自建 Google 客户端不能被缺少客户端信息的旧公共授权替换。
  if (local.driver == 'GoogleDrive' &&
      current['use_online_api'] == false &&
      candidate.client.online) {
    return false;
  }
  final failed = _invalidGrant(local);
  if (failed &&
      (existing == candidate ||
          (isOpenListEmptyTokenError(local.driver, local.statusMessage) &&
              existing?.refresh == candidate.refresh))) {
    return false;
  }
  // 旧快照没有版本，只在本机授权失效或缺失时接受另一组授权。
  return version > 0 || failed || existing == null;
}

bool _sameWebDavEndpoint(StorageAccount local, StorageAccount remote) {
  if (local.backend != StorageBackend.webdav) return true;
  final a = local.authorization;
  final b = remote.authorization;
  final url = a['url'];
  final otherUrl = b['url'];
  if (url == null && otherUrl == null) return true;
  final user = a['user'] ?? '';
  final otherUser = b['user'] ?? '';
  return url is String &&
      otherUrl is String &&
      url.trim().isNotEmpty &&
      normalizeWebDavEndpointUrl(url) == normalizeWebDavEndpointUrl(otherUrl) &&
      user is String &&
      otherUser is String &&
      user.trim() == otherUser.trim();
}

bool _sameSyncAccount(StorageAccount local, StorageAccount remote) {
  if (local.backend == StorageBackend.webdav) {
    return _sameWebDavEndpoint(local, remote);
  }
  final current = local.authorization;
  final incoming = remote.authorization;
  if (syncValuesEqual(current, incoming)) return true;
  if (!_isTokenAccount(local)) {
    final cookie = current['cookie'];
    return cookie is String &&
        cookie.isNotEmpty &&
        cookie == incoming['cookie'];
  }
  final a = _grant(local.driver, current);
  final b = _grant(remote.driver, incoming);
  return a != null &&
      b != null &&
      a.client == b.client &&
      (a.refresh == b.refresh ||
          const {
            -1,
            1,
          }.contains(compareAuthorizationHistory(current, incoming)));
}

/// 按 ID 或相同服务中的唯一名称合并。授权、回调和状态始终取自同一份账号。
List<StorageAccount> mergeRemoteStorageAccounts(
  Iterable<StorageAccount> local,
  Iterable<StorageAccount> incoming, {
  Map<String, String>? idAliases,
  bool replaceUnmatchedLocal = false,
  Set<String> preservedLocalIds = const {},
  String? pinnedLocalId,
}) {
  final incomingAccounts = incoming.toList();
  final matchedIds = incomingAccounts.map((item) => item.id).toSet()
    ..retainAll(local.map((item) => item.id));
  final effectiveLocal = replaceUnmatchedLocal
      ? _filterRetainedLocalAccounts(
          local,
          incomingAccounts,
          matchedIds,
          preservedLocalIds,
        )
      : local;
  final merged = <StorageAccount>[];
  final aliases = idAliases ?? <String, String>{};
  // 先锁定两侧同 ID 的配对，再按快照改名后的结果处理其余账号。
  final paired = incomingAccounts.where((item) => matchedIds.contains(item.id));
  for (final value in [
    ...effectiveLocal,
    ...paired,
    ...incomingAccounts.where((item) => !matchedIds.contains(item.id)),
  ]) {
    var index = merged.indexWhere(
      (item) => item.id == (aliases[value.id] ?? value.id),
    );
    if (index < 0 &&
        !matchedIds.contains(value.id) &&
        value.name.trim().isNotEmpty) {
      index = merged.indexWhere(
        (item) =>
            !matchedIds.contains(item.id) &&
            _accountNameKey(item.name) == _accountNameKey(value.name) &&
            item.backend == value.backend &&
            item.driver == value.driver &&
            _sameWebDavEndpoint(item, value) &&
            (item.id != pinnedLocalId || _sameSyncAccount(item, value)),
      );
    }
    if (index < 0) {
      // 旧快照可能同时携带归并前的别名与现 ID。仅消除同名同凭据的重复副本，
      // 不允许重复项参与已配对账号的授权择新或改变其 ID。
      if (incomingAccounts.contains(value) && value.name.trim().isNotEmpty) {
        final duplicate = merged.indexWhere(
          (item) =>
              matchedIds.contains(item.id) &&
              item.backend == value.backend &&
              item.driver == value.driver &&
              _accountNameKey(item.name) == _accountNameKey(value.name) &&
              syncValuesEqual(item.authorization, value.authorization),
        );
        if (duplicate >= 0) {
          aliases[value.id] = merged[duplicate].id;
          continue;
        }
      }
      merged.add(value.copyWith(name: value.name.trim()));
      aliases[value.id] = value.id;
      continue;
    }
    final existing = merged[index];
    if (existing.id == pinnedLocalId) {
      // 云端下载期间继续使用当前连接，避免归并别名时退役正在读取的挂载。
      if (existing.backend == value.backend &&
          existing.driver == value.driver &&
          _sameSyncAccount(existing, value)) {
        aliases[value.id] = existing.id;
        merged[index] = existing.copyWith(name: value.name.trim());
      }
      continue;
    }
    if (existing.backend == StorageBackend.openlist &&
        value.backend == existing.backend &&
        existing.driver == 'QuarkOpen' &&
        value.driver == 'Quark' &&
        !value.authorizationIsKnownInvalid &&
        value.authorization['cookie'] is String &&
        (value.authorization['cookie'] as String).trim().isNotEmpty) {
      merged[index] = value.copyWith(name: value.name.trim());
      continue;
    }
    if (existing.backend != value.backend ||
        existing.driver != value.driver ||
        !_sameWebDavEndpoint(existing, value)) {
      continue;
    }
    if (existing.id != value.id &&
        _isTokenAccount(existing) &&
        (value.authUnconfirmed || existing.authUnconfirmed) &&
        compareAuthorizationHistory(
              existing.authorization,
              value.authorization,
            ) !=
            1) {
      continue;
    }
    if (existing.id != value.id &&
        _isTokenAccount(existing) &&
        (existing.authorization.containsKey('auth_version') ||
            value.authorization.containsKey('auth_version')) &&
        !_matchesGrant(existing, value.authorization) &&
        !const {-1, 1}.contains(
          compareAuthorizationHistory(
            existing.authorization,
            value.authorization,
          ),
        )) {
      // 同名不能证明身份。保持本机 ID，重复导入也不能变成按 ID 换绑。
      continue;
    }
    // Both devices select the same survivor even when they import in reverse order.
    final id = existing.id.compareTo(value.id) <= 0 ? existing.id : value.id;
    for (final entry in aliases.entries.toList()) {
      if (entry.value == existing.id) aliases[entry.key] = id;
    }
    aliases[existing.id] = id;
    aliases[value.id] = id;
    final evidence = mergeExchangeEvidence(existing, value);
    if (evidence != null) {
      merged[index] = evidence;
    } else if (_preferImported(existing, value)) {
      final selected = value.copyWith(id: id, name: value.name.trim());
      merged[index] =
          value.driver == 'BaiduNetdisk' || value.driver == '123 Open'
          ? _withoutReusedAccess(selected, existing)
          : selected;
    } else {
      merged[index] = existing.copyWith(id: id, name: value.name.trim());
    }
  }
  final named = <StorageAccount>[];
  for (final value in merged) {
    named.add(value.copyWith(name: _availableAccountName(value.name, named)));
  }
  return named;
}

Iterable<StorageAccount> _filterRetainedLocalAccounts(
  Iterable<StorageAccount> local,
  List<StorageAccount> incoming,
  Set<String> idMatchedIncomingIds,
  Set<String> preservedLocalIds,
) {
  // 按 ID 匹配的账号可能改成刚删除的账号的名称。
  final unmatchedIncoming = incoming.where(
    (item) => !idMatchedIncomingIds.contains(item.id),
  );
  return local.where((item) {
    return preservedLocalIds.contains(item.id) ||
        idMatchedIncomingIds.contains(item.id) ||
        (item.name.trim().isNotEmpty &&
            unmatchedIncoming.any(
              (remote) =>
                  _accountNameKey(remote.name) == _accountNameKey(item.name) &&
                  remote.backend == item.backend &&
                  remote.driver == item.driver,
            ));
  });
}

String _accountNameKey(String name) => name.trim().toLowerCase();

String _availableAccountName(
  String preferredName,
  List<StorageAccount> values,
) {
  final name = preferredName.trim();
  bool used(String candidate) => values.any(
    (value) => _accountNameKey(value.name) == _accountNameKey(candidate),
  );
  if (!used(name)) return name;
  var number = 2;
  while (used('$name ($number)')) {
    number++;
  }
  return '$name ($number)';
}

StorageAccount? _accountById(Iterable<StorageAccount> values, String id) {
  for (final value in values) {
    if (value.id == id) return value;
  }
  return null;
}

List<T> _readList<T>(
  Object? raw,
  T Function(Map<Object?, Object?> value) converter,
) {
  if (raw is! List) return <T>[];
  final values = <T>[];
  for (final item in raw) {
    if (item is Map) values.add(converter(item));
  }
  return values;
}

bool _hasActualAuthorization(Map<String, dynamic> value) {
  for (final key in const [
    'access_token',
    'refresh_token',
    'AccessToken',
    'RefreshToken',
  ]) {
    if (value[key] case final String token when token.trim().isNotEmpty) {
      return true;
    }
  }
  return false;
}

bool _isNativeRotation(
  StorageAccount account,
  _Grant? previous,
  _Grant? next,
  Map<String, dynamic> addition,
) {
  final nativeVersion = _tokenUpdatedAt(addition);
  if (next == null ||
      next == previous ||
      (nativeVersion > 0 &&
          nativeVersion < _tokenUpdatedAt(account.authorization)) ||
      (previous != null && previous.client != next.client)) {
    return false;
  }
  return switch (account.driver) {
    // 自建客户端只刷新内存中的访问令牌，不能接受旧公共挂载的刷新令牌。
    'GoogleDrive' =>
      next.client.online && account.authorization['use_online_api'] != false,
    'BaiduNetdisk' =>
      (previous?.access ?? '').isEmpty ||
          (next.access.isNotEmpty &&
              (next.refresh == previous?.refresh ||
                  next.access != previous?.access)),
    _ => true,
  };
}

StorageAccount applyNativeAuthorization(
  StorageAccount account,
  Map<String, dynamic> authorization, {
  int? observedAt,
}) {
  if (_usesAppVersion(account)) {
    final previous = _grant(account.driver, account.authorization);
    final next = _grant(account.driver, authorization);
    if (!_isNativeRotation(account, previous, next, authorization)) {
      return account;
    }
    // 冷启动发现未导出的轮换时，只沿用原有版本下界，不能用发现时间压过其他设备。
    final prior = _tokenUpdatedAt(account.authorization);
    final version = observedAt == null
        ? prior
        : _nextVersion(prior, observedAt);
    final invalid = _invalidGrant(account);
    final rotated = Map.of(authorization)..remove('token_updated_at');
    if (version > 0) rotated['token_updated_at'] = version;
    return account.copyWith(
      authorization: rotated,
      status: invalid ? StorageAuthorizationStatus.unknown : account.status,
      clearStatusMessage: invalid,
    );
  }
  if (account.driver == '123 Open' &&
      _tokenUpdatedAt(account.authorization) > _tokenUpdatedAt(authorization)) {
    return account;
  }
  final rotated =
      _hasActualAuthorization(authorization) &&
      _authorizationTokensChanged(account.authorization, authorization);
  return account.copyWith(
    authorization: authorization,
    status: rotated && account.authorizationIsKnownInvalid
        ? StorageAuthorizationStatus.unknown
        : account.status,
    clearStatusMessage: rotated && account.authorizationIsKnownInvalid,
  );
}

int _tokenUpdatedAt(Map<String, dynamic> authorization) {
  final value = authorization['token_updated_at'];
  return value is num && value > 0 && value <= 8640000000000000
      ? value.toInt()
      : 0;
}

bool _authorizationTokensChanged(
  Map<String, dynamic> previous,
  Map<String, dynamic> current,
) {
  for (final key in const [
    'access_token',
    'refresh_token',
    'AccessToken',
    'RefreshToken',
  ]) {
    final next = current[key];
    if (next is String && next.isNotEmpty && next != previous[key]) {
      return true;
    }
  }
  return false;
}

// 仅在实际提交到内核后计时。初始化和待注册写入有各自的确认边界。
class _ObservedRpc implements OpenListRpcClient {
  _ObservedRpc(this.delegate, this.times);
  final OpenListRpcClient delegate;
  final _OperationTimes? Function() times;
  final _tasks = <String, VoidCallback>{};

  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) {
    final task = request['taskId'];
    if (task is String) {
      if (method == 'releaseTask') {
        _tasks.remove(task)?.call();
      } else if (method != 'cancel' && method != 'taskStatus') {
        final batch = times();
        if (batch != null) {
          _tasks[task] = batch.start();
        }
      }
    }
    return delegate.invoke(method, request);
  }
}

// 每轮查询只消费开始前已完成的批次。尚在途的请求也可能已轮换令牌，
// 因此参与本轮时间下界，结束后再进入下一批。普通访问不会推进已有下界。
class _OperationTimes {
  final _active = <Object, int>{};
  final _finished = <int, int>{};
  int _batch = 0;

  VoidCallback start() {
    final task = Object();
    _active[task] = DateTime.now().millisecondsSinceEpoch;
    return () {
      final start = _active.remove(task)!;
      final earliest = _finished[_batch];
      if (earliest == null || start < earliest) _finished[_batch] = start;
    };
  }

  int? get earliest {
    int? result;
    for (final time in _active.values.followedBy(_finished.values)) {
      if (result == null || time < result) result = time;
    }
    return result;
  }

  ({int? earliest, void Function() consume}) snapshot() {
    final end = _batch++;
    return (
      earliest: earliest,
      consume: () => _finished.removeWhere((key, _) => key <= end),
    );
  }
}

class _StatusTrackingStore
    implements
        ConditionalRemoteFileStore,
        OrganizationRemoteFileStore,
        OrganizationDirectoryStore {
  _StatusTrackingStore(
    this._delegate,
    this._version,
    this._record,
    this._scheduler,
    this._checkBinding,
  );
  final RemoteFileStore _delegate;
  final void Function() _checkBinding;
  final int Function() _version;
  final Future<void> Function(
    StorageAccount account,
    int version,
    Object? error,
  )
  _record;
  final RemoteReadScheduler _scheduler;

  void close() {
    final delegate = _delegate;
    if (delegate is WebDavFileStore) delegate.close();
  }

  @override
  StorageAccount get account => _delegate.account;
  Future<T> _run<T>(Future<T> Function() operation) async {
    _scheduler.throwIfCoolingDown();
    final version = _version();
    try {
      final value = await operation();
      await _record(account, version, null);
      return value;
    } catch (error) {
      await _scheduler.recordFailure(error);
      await _record(account, version, error);
      rethrow;
    }
  }

  @override
  Future<void> test() => _run(_delegate.test);
  @override
  Future<List<RemoteEntry>> list(String directory, {bool refresh = false}) =>
      _run(() => _delegate.list(directory, refresh: refresh));
  @override
  Future<RemoteEntry> stat(String path) => _run(() => _delegate.stat(path));
  @override
  Future<RemoteLink> link(String path, {bool refresh = false}) =>
      _run(() => _delegate.link(path, refresh: refresh));
  @override
  Future<RemoteTextFile> readText(String path) =>
      _run(() => _delegate.readText(path));
  @override
  Future<RemoteWriteResult> writeText(
    String path,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  }) => _run(
    () => _delegate.writeText(
      path,
      content,
      createOnly: createOnly,
      ifMatch: ifMatch,
      ifUnmodifiedSince: ifUnmodifiedSince,
    ),
  );
  @override
  Future<void> upload(
    String localPath,
    String remotePath, {
    void Function(RemoteTransferProgress progress)? onProgress,
  }) => _run(
    () => _delegate.upload(localPath, remotePath, onProgress: onProgress),
  );
  @override
  Future<void> download(
    String remotePath,
    String localPath, {
    void Function(RemoteTransferProgress progress)? onProgress,
  }) => _run(
    () => _delegate.download(remotePath, localPath, onProgress: onProgress),
  );
  ConditionalRemoteFileStore get _conditional {
    final store = _delegate;
    if (store is ConditionalRemoteFileStore) return store;
    throw UnsupportedError('Storage does not support conditional operations');
  }

  @override
  Future<void> uploadCreateOnly(String localPath, String remotePath) =>
      _run(() => _conditional.uploadCreateOnly(localPath, remotePath));

  @override
  Future<void> deleteIfMatch(String path, String strongETag) =>
      _run(() => _conditional.deleteIfMatch(path, strongETag));

  // 本地读取内核声明的能力不能据此把失效的授权标记为有效。
  @override
  Future<OrganizationCapabilities> organizationCapabilities() =>
      _delegate.organizationCapabilities();

  @override
  Future<List<RemoteEntry>> listForOrganization(String directory) =>
      _run(() => _delegate.listForOrganization(directory));

  @override
  Future<void> mkdirForOrganization(String directory) =>
      _organize(() => _delegate.mkdirForOrganization(directory));

  Future<void> _organize(Future<void> Function() operation) {
    Future<void> send() {
      _checkBinding();
      return _run(operation);
    }

    return _scheduler.isExecuting ? send() : _scheduler.run(send);
  }

  @override
  Future<void> moveForOrganization(RemoteEntry source, String destination) =>
      _organize(() => _delegate.moveForOrganization(source, destination));

  @override
  Future<void> createOrganizationText(String path, String content) =>
      _organize(() => _delegate.createOrganizationText(path, content));

  @override
  Future<void> mkdir(String path) => _run(() => _delegate.mkdir(path));
  @override
  Future<void> delete(String path) => _run(() => _delegate.delete(path));
  @override
  Future<void> cancel(String taskId) => _delegate.cancel(taskId);
  @override
  Future<void> cancelAll() => _delegate.cancelAll();
}

class _UnavailableOpenListRpc implements OpenListRpcClient {
  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async => {
    'error': {
      'code': 'unavailable',
      'message': 'OpenList native core is unavailable',
    },
  };
}

void _throwRpcError(Map<String, dynamic> response, {String? driver}) {
  final error = response['error'];
  if (error is Map) {
    throw openListRpcError(error, driver: driver);
  }
}
