import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/appdata_sync_policy.dart';

import 'models.dart';
import 'openlist_authorization.dart';
import 'openlist_rpc.dart';
import 'remote_file_store.dart';
import 'remote_read_scheduler.dart';
import 'webdav_file_store.dart';
import '../webdav.dart';

const remoteStorageAccountsSetting = 'remoteStorageAccounts';
const remoteLibrariesSetting = 'remoteLibraries';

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
  RemoteStorageAccounts({OpenListRpcClient? openListRpc})
    : _openListRpc = openListRpc;
  static final instance = RemoteStorageAccounts();
  OpenListRpcClient? _openListRpc;
  Future<void>? _initialization;
  bool _openListReady = false;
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
        maxConcurrent: 2,
        minInterval: Duration(milliseconds: 500),
        backgroundMinInterval: Duration(milliseconds: 800),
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
    if (!identical(_openListRpc, rpc)) _operationTimes.clear();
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
    return _initialization ??= _initialize(rpc, dataDir, proxy).catchError((
      Object error,
    ) {
      _initialization = null;
      throw error;
    });
  }

  Future<void> _initialize(
    OpenListRpcClient rpc,
    String dataDir,
    String? proxy,
  ) async {
    _throwRpcError(
      await rpc.invoke('initialize', {
        'dataDir': dataDir,
        if (proxy != null && proxy.isNotEmpty)
          'proxy': proxy.contains('://') ? proxy : 'http://$proxy',
      }),
    );
    await _refreshNativeAccounts();
    _openListReady = true;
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
      _throwRpcError(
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

  Future<StorageAccount> save(StorageAccount value) async {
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
    final versioned = _usesAppVersion(account);
    final editingVersion = openListBinding(account.id).version;
    final replacesQuarkOpen =
        previous?.backend == StorageBackend.openlist &&
        account.backend == StorageBackend.openlist &&
        previous?.driver == 'QuarkOpen' &&
        account.driver == 'Quark';
    if (previous != null &&
        (previous.backend != account.backend ||
            previous.driver != account.driver) &&
        !replacesQuarkOpen) {
      throw ArgumentError(
        'Storage account backend and driver cannot be changed',
      );
    }
    // 新登录由应用分配 ID。离线加载已有 ID 的旧记录不代表一次新登录。
    if (versioned &&
        (previous != null ||
            value.id.isEmpty ||
            _openListRpc != null ||
            account.status == StorageAuthorizationStatus.valid)) {
      account = _versionForSave(account, previous);
    }
    RemoteStorageException? initializationError;
    if (account.backend == StorageBackend.openlist && _openListRpc != null) {
      try {
        await ensureInitialized();
      } on RemoteStorageException catch (error) {
        initializationError = error;
      }
    }
    var refreshedDuringEdit = false;
    if (previous != null &&
        previous.backend == StorageBackend.openlist &&
        initializationError == null &&
        !openListBinding(account.id).retry) {
      final unchanged = mapEquals(
        previous.authorization,
        account.authorization,
      );
      final sameGrant =
          versioned &&
          _grant(account.driver, previous.authorization) ==
              _grant(account.driver, account.authorization);
      if (unchanged ||
          sameGrant ||
          (versioned &&
              _operationTimes[account.id]?.earliest != null &&
              _grant(account.driver, previous.authorization) != null)) {
        await _refreshNativeAccounts();
      }
      final refreshed = this.account(account.id);
      refreshedDuringEdit =
          refreshed != null &&
          !mapEquals(previous.authorization, refreshed.authorization);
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
    if (versioned && editingVersion != openListBinding(account.id).version) {
      throw const RemoteStorageException(
        'Storage account changed',
        code: 'cancelled',
      );
    }
    final changed =
        previous != null &&
        (previous.driver != account.driver ||
            previous.backend != account.backend ||
            !mapEquals(previous.authorization, account.authorization));
    final bindings =
        account.backend == StorageBackend.openlist &&
            (previous == null || changed || openListBinding(account.id).retry)
        ? {account.id}
        : const <String>{};
    _updateOpenListBindings(bindings, starting: true);
    var saved = false;
    try {
      if (changed) {
        await _cancelStores(account.id);
        if (versioned &&
            !mapEquals(
              this.account(account.id)?.authorization,
              previous.authorization,
            )) {
          throw const RemoteStorageException(
            'Storage account changed',
            code: 'cancelled',
          );
        }
      }
      if (versioned &&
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
        );
      }
      final values = accounts.where((item) => item.id != account.id).toList()
        ..add(account);
      appdata.settings[remoteStorageAccountsSetting] = values
          .map((item) => item.toJson())
          .toList();
      await appdata.saveData();
      final rpc = _openListRpc;
      if (account.backend == StorageBackend.openlist && rpc != null) {
        try {
          if (initializationError != null) throw initializationError;
          if (_pendingNativeAccounts.containsKey(account.id)) {
            await _registerPendingNativeAccount(rpc, account.id);
          } else if (!versioned) {
            await _saveNativeAccount(rpc, account);
          }
        } on RemoteStorageException catch (error) {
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
          return pending;
        }
      }
      saved = rpc != null || !openListBinding(account.id).retry;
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
      final rpc = _openListRpc;
      if (previous?.backend == StorageBackend.openlist && rpc != null) {
        await _deleteNativeAccount(rpc, id);
      }
      final pending = _pendingNativeAccounts;
      if (pending.remove(id) != null) _writePendingNativeAccounts(pending);
      appdata.settings[remoteStorageAccountsSetting] = accounts
          .where((item) => item.id != id)
          .map((item) => item.toJson())
          .toList();
      for (final key in const ['syncRemoteLocation', 'backupRemoteLocation']) {
        final value = appdata.settings[key];
        if (value is Map && value['accountId'] == id) {
          appdata.settings[key] = null;
        }
      }
      await appdata.saveData();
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
    _openListReady = false;
    _operationTimes.clear();
    final stores = _activeStores.values.expand((items) => items).toList();
    _activeStores.clear();
    try {
      await Future.wait(stores.map((store) => store.cancelAll()));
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
        _initialization = null;
        _openListReady = false;
        _dataDir = null;
        _proxy = null;
      }
    }
  }

  Future<void> updateStatus(StorageAccount value) async {
    final current = account(value.id);
    if (current == null ||
        current.driver != value.driver ||
        !mapEquals(current.authorization, value.authorization)) {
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
    final delegate = switch (account.backend) {
      StorageBackend.webdav => WebDavFileStore(
        account,
        optimizeTransfers: optimizeWebDavTransfers,
      ),
      StorageBackend.openlist => OpenListFileStore(
        account,
        _usesAppVersion(account) && _openListRpc != null
            ? _ObservedRpc(_openListRpc!, () {
                if (openListBinding(account.id).changing ||
                    _pendingData.containsKey(account.id)) {
                  return null;
                }
                return _operationTimes.putIfAbsent(
                  account.id,
                  _OperationTimes.new,
                );
              })
            : _openListRpc ?? _UnavailableOpenListRpc(),
        waitForInitialization: () => _ensureAccountInitialized(account.id),
      ),
    };
    return _StatusTrackingStore(
      delegate,
      () => openListBinding(account.id).version,
      _recordResult,
      readSchedulerFor(account),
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
    if (current == null) return;
    StorageAccount? updated;
    if (error == null &&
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
      _throwRpcError(await rpc.invoke('deleteAccount', {'id': id}));
    } catch (_) {}
  }

  /// 快照使用本机授权，并在内核就绪时读取它已保存的最新令牌。
  Future<List<Map<String, dynamic>>> beforeExportSettings() async {
    if (_openListReady &&
        accounts.any((item) => item.backend == StorageBackend.openlist)) {
      try {
        await _refreshNativeAccounts(exportOnly: true);
      } on RemoteStorageException {
        // 读取失败时使用本机已有授权。
      }
    }
    return accounts.map((item) => item.toJson()).toList();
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
    if (data is! Map || data['accounts'] is! List) return null;
    final additions = <String, _NativeMount>{};
    for (final item in data['accounts'] as List) {
      if (item is Map && item['id'] is String && item['addition'] is Map) {
        final id = item['id'] as String;
        final driver = item['driver'];
        if (driver != null &&
            drivers.containsKey(id) &&
            driver != drivers[id]) {
          continue;
        }
        additions[id] = (
          addition: Map<String, dynamic>.from(item['addition'] as Map),
          // 旧桥接没有状态字段。beta.9 在驱动初始化失败时也会保存令牌。
          usable:
              item['disabled'] != true &&
              (!item.containsKey('status') || item['status'] == 'work'),
        );
      }
    }
    return additions;
  }

  Future<void> _refreshNativeAccounts({bool exportOnly = false}) async {
    final rpc = _openListRpc;
    if (rpc == null) return;
    // 查询期间可能完成导入、注册或另一次读回。只接受发起查询时已经稳定的同一组授权。
    final pendingAtStart = _pendingNativeAccounts;
    final sources = {
      for (final item in accounts)
        if (item.backend == StorageBackend.openlist &&
            !pendingAtStart.containsKey(item.id))
          item.id: (
            account: item,
            binding: openListBinding(item.id),
            time: _operationTimes[item.id]?.snapshot(),
          ),
    };
    final additions = await _readNativeMounts();
    if (additions == null || !identical(rpc, _openListRpc)) return;
    final pending = _pendingNativeAccounts;
    final updated = accounts.map((item) {
      final source = sources[item.id];
      final binding = openListBinding(item.id);
      if (source == null ||
          binding != source.binding ||
          binding.changing ||
          binding.retry ||
          pending.containsKey(item.id) ||
          (source.time?.earliest == null &&
              _operationTimes[item.id]?.earliest != null) ||
          !mapEquals(source.account.authorization, item.authorization)) {
        return item;
      }
      final mount = additions[item.id];
      final addition = mount?.addition;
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
      if (_usesAppVersion(item) &&
          (mount?.usable == false ||
              (identical(refreshed, item) &&
                  _grant(item.driver, item.authorization) !=
                      _grant(item.driver, addition)))) {
        pending[item.id] = {};
      }
      return refreshed;
    }).toList();
    _writePendingNativeAccounts(pending);
    appdata.settings[remoteStorageAccountsSetting] = updated
        .map((item) => item.toJson())
        .toList();
    await appdata.saveData(false);
    if (exportOnly) return;
    final localIds = {
      ...accounts.map((item) => item.id),
      ..._pendingNativeAccounts.values.expand((ids) => ids),
    };
    for (final nativeId in additions.keys.where(
      (id) => !localIds.contains(id),
    )) {
      try {
        await rpc.invoke('deleteAccount', {'id': nativeId});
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

  void _writePendingNativeAccounts(
    Map<String, Set<String>> pending, {
    Map<String, Map> migrated = const {},
  }) {
    if (pending.isEmpty) {
      appdata.settings.remove(appdataPendingOpenListAccountsKey);
      return;
    }
    final raw = _pendingData;
    appdata.settings[appdataPendingOpenListAccountsKey] = {
      for (final entry in pending.entries)
        entry.key: switch (migrated[entry.key] ?? raw[entry.key]) {
          final Map attempt => {...attempt, 'aliases': entry.value.toList()},
          _ => entry.value.toList(),
        },
    };
  }

  Future<void> _saveNativeAccount(
    OpenListRpcClient rpc,
    StorageAccount account,
  ) async {
    _throwRpcError(
      await rpc.invoke('saveAccount', {
        'id': account.id,
        'driver': account.driver,
        'name': account.name,
        'addition': _usesAppVersion(account)
            ? _nativeGrant(account)
            : account.authorization,
      }),
      driver: account.driver,
    );
  }

  Future<void> _ensureAccountInitialized(String id) async {
    await ensureInitialized();
    final rpc = _openListRpc;
    if (rpc != null &&
        (_pendingData.containsKey(id) ||
            _pendingNativeWrites.containsKey(id))) {
      await _registerPendingNativeAccount(rpc, id);
    }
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
        if (!mapEquals(recovered.authorization, value.authorization)) {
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

  Future<void> _applyPendingNativeAccount(
    OpenListRpcClient rpc,
    String id,
  ) async {
    while (true) {
      final pendingAliases = _pendingNativeAccounts[id];
      final value = account(id);
      if (pendingAliases == null || value == null) return;
      _operationTimes.remove(id);

      bool superseded() {
        final current = account(id);
        return current == null ||
            current.name != value.name ||
            !mapEquals(current.authorization, value.authorization) ||
            !setEquals(_pendingNativeAccounts[id], pendingAliases);
      }

      final expected = _usesAppVersion(value)
          ? _grant(value.driver, value.authorization)
          : null;
      var registered = value;
      Map<String, dynamic>? addition;
      int? observedAt;
      try {
        if (expected != null) {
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
          await _saveNativeAccount(rpc, registered);
          final mount = (await _readNativeMounts())?[id];
          if (mount == null || !mount.usable) throw _unconfirmed;
          addition = mount.addition;
        }
      } on RemoteStorageException {
        if (superseded()) continue;
        rethrow;
      }
      if (superseded()) continue;
      final updated = applyNativeAuthorization(
        account(id)!,
        addition,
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
        if (!_pendingData.containsKey(id) && account(id) != null) {
          appdata.settings[appdataPendingOpenListAccountsKey] = {
            ..._pendingData,
            id: attempt,
          };
        }
        rethrow;
      }
      final binding = _openListBindings[id];
      if (binding != null &&
          binding.retry &&
          binding.writes == 0 &&
          !_pendingData.containsKey(id)) {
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
          if (account(alias) == null) {
            await rpc.invoke('deleteAccount', {'id': alias});
          }
        } on RemoteStorageException {
          // 未能清理的旧挂载在下次初始化时重试。
        }
      }
    }
  }

  /// 合并并保存本机授权，在使用对应网盘时将变更应用到内核。
  Future<void> mergeImportedSettings(
    Object? raw, {
    List<StorageAccount>? localBeforeImport,
  }) async {
    if (raw is! List) return;
    final incoming = raw
        .whereType<Map>()
        .map((item) => StorageAccount.fromJson(item))
        .where((item) => item.isConfigured)
        .toList();
    final local = localBeforeImport ?? accounts;
    final aliases = <String, String>{};
    final merged = mergeRemoteStorageAccounts(
      local,
      incoming,
      idAliases: aliases,
      replaceUnmatchedLocal: true,
      preservedLocalIds: _syncLocationAccountIds(),
    );
    final mergedIds = merged.map((item) => item.id).toSet();
    final removed = local
        .where(
          (item) =>
              !mergedIds.contains(item.id) && !aliases.containsKey(item.id),
        )
        .toList();
    final removedIds = removed.map((item) => item.id).toSet();
    final remapped = aliases.entries.where((entry) => entry.key != entry.value);
    final replacedIds = remapped.map((entry) => entry.value).toSet();
    final openListAccounts = merged.where(
      (item) => item.backend == StorageBackend.openlist,
    );
    final openListIds = openListAccounts.map((item) => item.id).toSet();
    final changedBindings = <String>{};
    for (final value in openListAccounts) {
      final existing = _accountById(local, value.id);
      if (existing == null ||
          existing.driver != value.driver ||
          replacedIds.contains(value.id) ||
          !mapEquals(existing.authorization, value.authorization)) {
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
    _updateOpenListBindings(bindings, starting: true);
    var committed = false;
    try {
      for (final entry in remapped) {
        if (!openListIds.contains(entry.value)) await _cancelStores(entry.key);
      }
      for (final item in removed) {
        await _cancelStores(item.id);
        _readSchedulers.remove('${App.dataPath}:${item.id}');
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
        pending.putIfAbsent(id, () => {});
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
          final oldAliases = pending.remove(entry.key);
          pending[entry.value]!.addAll({entry.key, ...?oldAliases});
        }
      }
      pending.removeWhere((id, _) => !openListIds.contains(id));
      removedNativeIds
        ..removeAll(openListIds)
        ..removeAll(pending.values.expand((ids) => ids));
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
      await appdata.saveData(false);
      committed = true;

      final rpc = _openListRpc;
      if (_openListReady && rpc != null) {
        for (final id in removedNativeIds) {
          await _deleteNativeAccount(rpc, id);
        }
      }
      notifyListeners();
    } finally {
      _updateOpenListBindings(
        bindings,
        starting: false,
        retry: committed ? false : null,
      );
    }
  }

  Set<String> _syncLocationAccountIds() {
    final location = appdata.settings['syncRemoteLocation'];
    final id = location is Map ? location['accountId'] : null;
    return id is String && id.isNotEmpty ? {id} : const {};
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

  Future<RemoteLibrary> saveLibrary(RemoteLibrary value) async {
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
    final values = libraries.where((item) => item.id != library.id).toList()
      ..add(library);
    appdata.settings[remoteLibrariesSetting] = values
        .map((item) => item.toJson())
        .toList();
    await appdata.saveData(false);
    notifyListeners();
    return library;
  }

  Future<void> removeLibrary(String id) async {
    appdata.settings[remoteLibrariesSetting] = libraries
        .where((item) => item.id != id)
        .map((item) => item.toJson())
        .toList();
    await appdata.saveData(false);
    notifyListeners();
  }

  List<StorageAccount> _readAccounts() => _readList(
    appdata.settings[remoteStorageAccountsSetting],
    StorageAccount.fromJson,
  );
  List<RemoteLibrary> _readLibraries() => _readList(
    appdata.settings[remoteLibrariesSetting],
    RemoteLibrary.fromJson,
  );
}

// 这四个驱动不会持久化 token_updated_at。应用快照记录版本，内核只接收驱动字段。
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

typedef _NativeMount = ({Map<String, dynamic> addition, bool usable});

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
      ..remove('AccessToken')
      ..remove('access_token'),
  );
}

StorageAccount _versionForSave(
  StorageAccount account,
  StorageAccount? previous,
) {
  final auth = Map<String, dynamic>.of(account.authorization)
    ..remove('token_updated_at');
  final next = _grant(account.driver, auth);
  final old = previous == null
      ? null
      : _grant(account.driver, previous.authorization);
  final version = previous == null
      ? 0
      : _tokenUpdatedAt(previous.authorization);
  if (next != null && next != old && !account.authorizationIsKnownInvalid) {
    auth['token_updated_at'] = _nextVersion(version);
  } else if (version > 0 && next == old) {
    auth['token_updated_at'] = version;
  }
  final result = account.copyWith(authorization: auth);
  return account.driver == 'BaiduNetdisk' && previous != null
      ? _withoutReusedAccess(result, previous)
      : result;
}

bool _invalidGrant(StorageAccount account) =>
    account.authorizationIsKnownInvalid ||
    (account.status == StorageAuthorizationStatus.unknown &&
        isOpenListEmptyTokenError(account.driver, account.statusMessage));

bool _preferImported(StorageAccount local, StorageAccount incoming) {
  if (incoming.authorizationIsKnownInvalid) return false;
  final current = local.authorization;
  final next = incoming.authorization;
  final version = _tokenUpdatedAt(next).compareTo(_tokenUpdatedAt(current));
  if (local.driver == '123 Open') {
    return _hasActualAuthorization(next) &&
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

/// 按 ID 或相同服务中的唯一名称合并。授权、回调和状态始终取自同一份账号。
List<StorageAccount> mergeRemoteStorageAccounts(
  Iterable<StorageAccount> local,
  Iterable<StorageAccount> incoming, {
  Map<String, String>? idAliases,
  bool replaceUnmatchedLocal = false,
  Set<String> preservedLocalIds = const {},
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
            item.driver == value.driver,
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
              mapEquals(item.authorization, value.authorization),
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
    if (existing.backend != value.backend || existing.driver != value.driver) {
      continue;
    }
    // Both devices select the same survivor even when they import in reverse order.
    final id = existing.id.compareTo(value.id) <= 0 ? existing.id : value.id;
    for (final entry in aliases.entries.toList()) {
      if (entry.value == existing.id) aliases[entry.key] = id;
    }
    aliases[existing.id] = id;
    aliases[value.id] = id;
    if (_preferImported(existing, value)) {
      final selected = value.copyWith(id: id, name: value.name.trim());
      merged[index] = value.driver == 'BaiduNetdisk'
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

class _StatusTrackingStore implements RemoteFileStore {
  _StatusTrackingStore(
    this._delegate,
    this._version,
    this._record,
    this._scheduler,
  );
  final RemoteFileStore _delegate;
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
