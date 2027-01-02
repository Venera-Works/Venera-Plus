import 'dart:async';
import 'dart:convert';

import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'models.dart';
import 'remote_file_store.dart';

const openListOrganizationIdDrivers = {
  '115 Open',
  '123 Open',
  'Quark',
  'GoogleDrive',
};

abstract class OpenListRpcClient {
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  );
}

// beta.9 的在线刷新接口在没有返回 OAuth 错误码时使用这一条固定错误。
bool isOpenListEmptyTokenError(String driver, String? message) =>
    const {'BaiduNetdisk', 'Onedrive', 'GoogleDrive'}.contains(driver) &&
    message != null &&
    RegExp(
      r'^(?:(?:failed init storage(?: but storage is already created)?|'
      r'failed get dir|failed to list objs|failed get root obj|failed to get obj|'
      r'failed to get file|failed get link|failed to get object): )*'
      r'empty token returned from official API, '
      r'a wrong refresh token may have been used$',
    ).hasMatch(message.trim());

RemoteStorageException openListRpcError(
  Map<Object?, Object?> error, {
  String? driver,
  bool structured = false,
}) {
  final message = error['message'] as String? ?? 'OpenList operation failed';
  final code = error['code']?.toString();
  structured =
      structured || code?.startsWith('auth_') == true || code == 'rate_limited';
  if (!structured &&
      (code == 'operation_failed' || code == null) &&
      driver != null &&
      isOpenListEmptyTokenError(driver, message)) {
    return RemoteStorageException(message, code: 'invalid_token');
  }
  if (driver == 'GoogleDrive') {
    final oauthCode = !structured && code == 'operation_failed'
        ? message.split(': ').last
        : code;
    switch (oauthCode) {
      case 'invalid_client':
        return RemoteStorageException(
          'Google rejected the OAuth client. Check the Client ID and Client Secret.',
          code: 'invalid_client',
          structured: structured,
          retryAfter: error['retryAfter']?.toString(),
        );
      case 'invalid_grant':
        return RemoteStorageException(
          'Get a new Google Drive refresh token using the same Client ID.',
          code: 'invalid_grant',
          structured: structured,
          retryAfter: error['retryAfter']?.toString(),
        );
    }
    if (!structured &&
        code == 'operation_failed' &&
        RegExp(
          r'\b(?:Get|Post) "https://(?:www\.googleapis\.com|oauth2\.googleapis\.com)/[^"]+": ',
        ).hasMatch(message)) {
      return const RemoteStorageException(
        'Could not reach Google Drive. Check your connection and try again.',
        code: 'operation_failed',
      );
    }
  }
  return RemoteStorageException(
    switch (code) {
      'conflict' =>
        'More than one item matches this path or the destination already exists.'
            .tl,
      'source_changed' =>
        'The source has changed. Scan the directory again.'.tl,
      'organization_unconfirmed' =>
        'The cloud service did not confirm the file change.'.tl,
      'auth_conflict' => 'Storage account changed',
      'auth_persist_failed' =>
        'Could not persist storage authorization. Try again before syncing.',
      'auth_refresh_uncertain' =>
        'Storage authorization refresh could not be confirmed.',
      'auth_service_error' =>
        'The storage authorization service is unavailable.',
      _ => message,
    },
    structured: structured,
    code: code,
    // 仅旧协议省略该字段，不能把新内核返回的未知阶段当成旧协议继续写入。
    metadataStage: error.containsKey('organizationStage')
        ? MetadataWriteStage.parse(error['organizationStage']) ??
              MetadataWriteStage.unknown
        : null,
    organizationPath: switch (error['organizationPath']) {
      final String path when validOrganizationPath(path) => path,
      _ => null,
    },
    retryAfter: error['retryAfter']?.toString(),
  );
}

/// 按账号跟踪已提交到内核的操作。前台取消、释放页面均不代表内核已结束。
class OpenListTasks {
  final _pending = <String, Completer<void>>{};
  final _cancelled = <String>{};
  final _stops = <String, Future<void> Function()>{};
  final _checks = <String, Future<void> Function()>{};
  bool closed = false;

  bool get needsConfirmation => _cancelled.isNotEmpty;
  bool get busy => _pending.isNotEmpty;

  void start(String id, Future<void> Function() stop) {
    if (closed) {
      throw const RemoteStorageException(
        'Storage account changed',
        code: 'cancelled',
      );
    }
    _pending[id] = Completer<void>();
    _stops[id] = stop;
  }

  // 已提交的任务属于原 RPC。实例切换只取消前台，保留原完成信号。
  void cancelOutstanding() {
    for (final stop in _stops.values.toList()) {
      unawaited(stop().catchError((Object _) {}));
    }
  }

  void defer(String id, Future<void> Function() check) {
    if (!_pending.containsKey(id)) return;
    _cancelled.add(id);
    _checks[id] = check;
  }

  void resumeChecks() {
    for (final id in _checks.keys.toList()) {
      final check = _checks.remove(id)!;
      unawaited(check().catchError((Object _) => defer(id, check)));
    }
  }

  void cancel(String id) {
    if (_pending.containsKey(id)) _cancelled.add(id);
  }

  void finish(String id) {
    _cancelled.remove(id);
    _checks.remove(id);
    _stops.remove(id);
    _pending.remove(id)?.complete();
  }

  Future<bool> drain(Duration limit) async {
    resumeChecks();
    try {
      await Future.wait(
        _pending.values.map((task) => task.future),
      ).timeout(limit);
      return !closed && !busy;
    } on TimeoutException {
      return false;
    }
  }

  void close() {
    closed = true;
    for (final task in _pending.values) {
      task.complete();
    }
    _pending.clear();
    _checks.clear();
    _stops.clear();
  }
}

/// Native adapters provide this bridge. All messages deliberately use JSON-safe
/// values so Android/iOS channels and desktop C ABI have the same contract.
class OpenListFileStore
    implements OrganizationRemoteFileStore, OrganizationDirectoryStore {
  OpenListFileStore(
    this.account,
    this._rpc, {
    this.waitForInitialization,
    this.tasks,
    this.prepareAccount,
    this.dispatch,
    this.checkBinding,
    this.hasAuthProtocol,
    this.organizationSupport,
    this.onAuthResult,
    this.canCheckBaidu,
    this.checkBaidu,
  });
  final Future<Map<String, dynamic>> Function(
    Future<Map<String, dynamic>> Function() send,
  )?
  dispatch;
  final OpenListTasks? tasks;

  Future<Map<String, dynamic>> _dispatchTask(
    String taskId,
    Future<Map<String, dynamic>> Function() send,
  ) async {
    final schedule = dispatch;
    if (schedule == null) return send();
    final cancelled = Completer<void>();
    _initializationWaits[taskId] = cancelled;
    try {
      return await Future.any<Map<String, dynamic>>([
        schedule(() {
          _initializationWaits.remove(taskId);
          if (cancelled.isCompleted || !_activeTasks.contains(taskId)) {
            throw _cancelledError;
          }
          _throwIfCancelled(taskId);
          return send();
        }),
        cancelled.future.then((_) => throw _cancelledError),
      ]);
    } finally {
      _initializationWaits.remove(taskId);
    }
  }

  final Future<bool> Function(bool readOnly)? prepareAccount;
  final void Function()? checkBinding;
  final bool Function()? hasAuthProtocol;
  final Future<OrganizationCapabilities> Function()? organizationSupport;
  final Future<void> Function(int? revision, String? code)? onAuthResult;
  final bool Function()? canCheckBaidu;
  final Future<bool> Function()? checkBaidu;
  @override
  final StorageAccount account;
  final OpenListRpcClient _rpc;
  final Future<void> Function()? waitForInitialization;
  static const _readTimeout = Duration(seconds: 15);
  static var _nextTransfer = 0;
  final _activeTasks = <String>{};
  final _submittedTasks = <String>{};
  final _cancelledTasks = <String>{};
  final _nativeCancels = <String, Future<void>>{};
  final _initializationWaits = <String, Completer<void>>{};
  final _transferCancels = <String, Completer<void>>{};
  int _cancelGeneration = 0;

  @override
  Future<void> test() async => _operation('test', const {}, readOnly: true);

  @override
  Future<List<RemoteEntry>> list(
    String directory, {
    bool refresh = false,
  }) async {
    final value = await _operation('list', {
      'path': normalizeRemoteDirectory(directory),
      'refresh': refresh,
    }, readOnly: true);
    final entries = value['entries'] as List? ?? const [];
    return entries.whereType<Map>().map((item) => _entry(item)).toList();
  }

  @override
  Future<RemoteEntry> stat(String path) async =>
      _entry(await _operation('stat', {'path': path}, readOnly: true));

  @override
  Future<RemoteLink> link(String path, {bool refresh = false}) async {
    final value = await _operation('link', {
      'path': path,
      'refresh': refresh,
    }, readOnly: true);
    return RemoteLink(
      url: value['url'] as String? ?? '',
      headers: _stringMap(value['headers']),
    );
  }

  @override
  Future<RemoteTextFile> readText(String path) async {
    final value = await _operation('readText', {'path': path}, readOnly: true);
    return RemoteTextFile(
      content: value['content'] as String? ?? '',
      eTag: value['eTag'] as String?,
      modifiedAt: (value['modifiedAt'] as num?)?.toInt(),
    );
  }

  @override
  Future<RemoteWriteResult> writeText(
    String path,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  }) async {
    final request = <String, dynamic>{
      'path': path,
      'content': content,
      'createOnly': createOnly,
    };
    if (ifMatch != null) {
      request['ifMatch'] = ifMatch;
    }
    if (ifUnmodifiedSince != null) {
      request['ifUnmodifiedSince'] = ifUnmodifiedSince;
    }
    final value = await _operation('writeText', request);
    return RemoteWriteResult(
      eTag: value['eTag'] as String?,
      modifiedAt: (value['modifiedAt'] as num?)?.toInt(),
    );
  }

  @override
  Future<void> upload(
    String localPath,
    String remotePath, {
    void Function(RemoteTransferProgress progress)? onProgress,
  }) => _transfer('upload', {
    'localPath': localPath,
    'path': remotePath,
  }, onProgress);

  @override
  Future<void> download(
    String remotePath,
    String localPath, {
    void Function(RemoteTransferProgress progress)? onProgress,
  }) => _transfer('download', {
    'path': remotePath,
    'localPath': localPath,
  }, onProgress);

  @override
  Future<void> mkdir(String path) async =>
      _operation('mkdir', {'path': normalizeRemoteDirectory(path)});

  @override
  Future<OrganizationCapabilities> organizationCapabilities() async =>
      await organizationSupport?.call() ?? noOrganizationCapabilities;

  @override
  Future<List<RemoteEntry>> listForOrganization(String directory) async {
    if (!openListOrganizationIdDrivers.contains(account.driver) ||
        await organizationCapabilities() == noOrganizationCapabilities) {
      return list(directory, refresh: true);
    }
    final result = await _operation('listForOrganization', {
      'organization_protocol': 1,
      'path': normalizeRemoteDirectory(directory),
    }, readOnly: true);
    final entries = result['entries'];
    if (entries is! List ||
        entries.any(
          (entry) => entry is! Map || entry['isDirectory'] is! bool,
        )) {
      throw const RemoteStorageException(
        'Incomplete organization listing',
        code: 'invalid_response',
      );
    }
    return entries.cast<Map>().map(_entry).toList();
  }

  @override
  Future<void> mkdirForOrganization(String directory) async {
    if (!openListOrganizationIdDrivers.contains(account.driver)) {
      return mkdir(directory);
    }
    final path = directory.endsWith('/')
        ? directory.substring(0, directory.length - 1)
        : directory;
    if (!validOrganizationPath(path) ||
        await organizationCapabilities() == noOrganizationCapabilities) {
      throw organizationUnsupported;
    }
    final response = await _operation('mkdirForOrganization', {
      'organization_protocol': 1,
      'path': path,
    });
    if (response['created'] != true) throw organizationUnsupported;
  }

  @override
  Future<void> moveForOrganization(
    RemoteEntry source,
    String destination,
  ) async {
    final generation = _cancelGeneration;
    if (!canMoveForOrganization(source) ||
        !validOrganizationPath(destination) ||
        source.path == destination ||
        !(await organizationCapabilities()).move) {
      throw organizationUnsupported;
    }
    if (generation != _cancelGeneration) throw _cancelledError;
    final result = await _operation('moveForOrganization', {
      'organization_protocol': 1,
      'path': source.path,
      'sourceVersion': source.organizationVersion,
      'destination': destination,
    });
    if (result['moved'] != true) throw organizationUnsupported;
  }

  @override
  Future<void> createOrganizationText(String path, String content) async {
    final generation = _cancelGeneration;
    final capabilities = await organizationCapabilities();
    if (!validOrganizationPath(path) || !capabilities.create) {
      throw organizationUnsupported;
    }
    if (generation != _cancelGeneration) throw _cancelledError;
    try {
      final result = await _operation('createOrganizationText', {
        'organization_protocol': 1,
        'path': path,
        'content': content,
      });
      if (result['created'] != true) throw organizationUnsupported;
    } on RemoteStorageException catch (error) {
      // beta.15 不区分确认失败的阶段。只接续本次回执给出的同目录临时文件，
      // 不扫描历史遗留文件，也不重放带有明确失败阶段的新内核操作。
      final temporary = error.organizationPath;
      final directory = path.substring(0, path.lastIndexOf('/') + 1);
      if (account.driver != 'Quark' ||
          !capabilities.move ||
          error.code != 'organization_unconfirmed' ||
          error.metadataStage != null ||
          temporary == null ||
          !temporary.startsWith(directory) ||
          !RegExp(
            r'^venera-organize-[A-Z2-7]{26}\.tmp\.json$',
          ).hasMatch(temporary.substring(directory.length)) ||
          !(path == '${directory}metadata.json' ||
              path.endsWith('.metadata.json'))) {
        rethrow;
      }
      await _finishQuarkMetadata(
        directory,
        temporary,
        path,
        content,
        generation,
      );
    }
  }

  Future<void> _finishQuarkMetadata(
    String directory,
    String temporary,
    String path,
    String content,
    int generation,
  ) async {
    var stage = MetadataWriteStage.verifyUpload;
    void checkActive() {
      if (generation != _cancelGeneration || tasks?.closed == true) {
        throw _cancelledError;
      }
      checkBinding?.call();
    }

    const unconfirmed = RemoteStorageException(
      'The cloud service did not confirm the file change.',
      code: 'organization_unconfirmed',
    );
    try {
      final size = utf8.encode(content).length;
      if (size == 0 || size > 1 << 20) throw unconfirmed;
      final targetName = path.substring(directory.length).toLowerCase();
      final temporaryName = temporary.substring(directory.length).toLowerCase();
      for (final delay in const [250, 500, 1000]) {
        checkActive();
        await Future<void>.delayed(Duration(milliseconds: delay));
        checkActive();
        final entries = await listForOrganization(directory);
        checkActive();
        final matches = entries.where(
          (entry) => entry.name.toLowerCase() == temporaryName,
        );
        if (entries.any((entry) => entry.name.toLowerCase() == targetName) ||
            matches.length > 1) {
          throw const RemoteStorageException(
            'More than one item matches this path or the destination already exists.',
            code: 'conflict',
          );
        }
        final source = matches.firstOrNull;
        if (source == null) continue;
        if (source.path != temporary ||
            source.size != size ||
            !canMoveForOrganization(source)) {
          throw unconfirmed;
        }
        stage = MetadataWriteStage.readBack;
        final actual = await readText(temporary);
        checkActive();
        if (actual.content != content) throw unconfirmed;
        // 内核在改名前重新列目录，并核对源版本和目标是否被占用。
        stage = MetadataWriteStage.rename;
        await moveForOrganization(source, path);
        return;
      }
      throw unconfirmed;
    } on RemoteStorageException catch (error) {
      throw RemoteStorageException(
        error.message.tl,
        code: error.code,
        cause: error,
        structured: error.structured,
        retryAfter: error.retryAfter,
        retryAt: error.retryAt,
        organizationPath: temporary,
        metadataStage:
            stage == MetadataWriteStage.rename &&
                error.code == 'organization_unconfirmed'
            ? MetadataWriteStage.verifyRename
            : stage,
      );
    }
  }

  @override
  Future<void> delete(String path) async =>
      _operation('delete', {'path': path});

  @override
  Future<void> cancel(String taskId) => _requestCancel(taskId);

  @override
  Future<void> cancelAll() async {
    _cancelGeneration++;
    await Future.wait(_activeTasks.toList().map(_requestCancel));
  }

  Future<Map<String, dynamic>> _operation(
    String method,
    Map<String, dynamic> request, {
    bool readOnly = false,
  }) {
    var taskId = _newTaskId();
    _activeTasks.add(taskId);
    final operation = () async {
      try {
        final checked = await _waitForInitialization(
          taskId,
          readOnly: readOnly,
        );
        _throwIfCancelled(taskId);
        final check = !checked && readOnly && (canCheckBaidu?.call() ?? false);
        Future<Map<String, dynamic>> submit(bool defer) =>
            _dispatchTask(taskId, () async {
              checkBinding?.call();
              final submitted = taskId;
              tasks?.start(submitted, () => _requestCancel(submitted));
              _submittedTasks.add(taskId);
              final data = await _data(method, {
                ...request,
                'taskId': taskId,
                if (defer) 'defer_baidu_refresh': true,
              });
              _throwIfCancelled(taskId);
              return data;
            });

        try {
          return await submit(check);
        } on RemoteStorageException catch (error) {
          final required = error.code == 'auth_refresh_required';
          if (!check || (!required && !error.isAuthorizationFailure)) rethrow;
          _throwIfCancelled(taskId);
          final bool changed;
          try {
            changed = await checkBaidu!();
          } on RemoteStorageException catch (recoveryError) {
            // 独立通道读取失败时，保留原请求已经明确的授权拒绝。
            if (!required && recoveryError.code == 'auth_service_error') {
              throw error;
            }
            rethrow;
          }
          _throwIfCancelled(taskId);
          if (!required && !changed) rethrow;
          // 释放首次请求再重试，取消、超时及释放均跟随当前任务。
          final first = taskId;
          taskId = _newTaskId();
          _activeTasks.add(taskId);
          await _finishTask(first);
          _throwIfCancelled(taskId);
          return await submit(false);
        }
      } finally {
        await _finishTask(taskId);
      }
    }();
    if (!readOnly) return operation;
    return operation.timeout(
      _readTimeout,
      onTimeout: () {
        unawaited(
          _requestCancel(taskId).catchError((Object _) {
            Log.warning('OpenList', '取消超时的读取请求失败');
          }),
        );
        throw RemoteStorageException(
          'Cloud storage request timed out. Check your connection and try again.'
              .tl,
          code: 'timeout',
        );
      },
    );
  }

  Future<void> _transfer(
    String method,
    Map<String, dynamic> request,
    void Function(RemoteTransferProgress)? onProgress,
  ) async {
    final taskId = _newTaskId();
    _activeTasks.add(taskId);
    try {
      onProgress?.call(RemoteTransferProgress(taskId: taskId, completed: 0));
      await _waitForInitialization(taskId);
      _throwIfCancelled(taskId);
      final submitted = _dispatchTask(taskId, () {
        checkBinding?.call();
        tasks?.start(taskId, () => _requestCancel(taskId));
        _submittedTasks.add(taskId);
        return _data(method, {...request, 'taskId': taskId});
      });
      final cancelled = Completer<void>();
      _transferCancels[taskId] = cancelled;
      final terminal = _pollTransfer(taskId, submitted, onProgress);
      try {
        await Future.any([terminal, cancelled.future]);
        _throwIfCancelled(taskId);
      } finally {
        _transferCancels.remove(taskId);
        if (_submittedTasks.contains(taskId) &&
            (_cancelledTasks.contains(taskId) ||
                _unresolved.contains(taskId))) {
          tasks?.cancel(taskId);
          _draining.add(taskId);
          unawaited(_drainCancelled(taskId, terminal));
        }
      }
    } finally {
      if (!_draining.contains(taskId)) await _finishTask(taskId);
    }
  }

  final _draining = <String>{};
  final _unresolved = <String>{};

  Future<void> _drainCancelled(String taskId, Future<void> terminal) async {
    try {
      // 终态可能在取消很久后到达。等待方自行限时，不截断这个完成信号。
      await terminal;
    } catch (_) {
      // 提交或终态读取失败时，释放回执仍需证明任务已结束。
    } finally {
      try {
        if (tasks?.closed != true) {
          await onAuthResult?.call(null, 'cancelled');
          if (_unresolved.remove(taskId)) {
            // 后台预算用尽后仅在下次使用或排空时核对，不能提前释放。
            tasks?.defer(taskId, () => _checkTerminal(taskId));
          } else {
            await _finishTask(taskId);
          }
        }
      } catch (_) {
        if (_submittedTasks.contains(taskId)) {
          tasks?.defer(taskId, () => _checkTerminal(taskId));
        }
        Log.warning('OpenList', '任务尚未确认结束，保留账号保护');
      } finally {
        _draining.remove(taskId);
      }
    }
  }

  Future<void> _checkTerminal(String taskId) async {
    final status = await _data('taskStatus', {'taskId': taskId});
    if (status['done'] != true) {
      tasks?.defer(taskId, () => _checkTerminal(taskId));
      return;
    }
    await onAuthResult?.call(null, 'cancelled');
    await _finishTask(taskId);
  }

  Future<void> _pollTransfer(
    String taskId,
    Future<Map<String, dynamic>> submitted,
    void Function(RemoteTransferProgress)? onProgress,
  ) async {
    await submitted;
    var cancelledChecks = 0;
    while (_submittedTasks.contains(taskId) && tasks?.closed != true) {
      final Map<String, dynamic> status;
      try {
        status = await _data('taskStatus', {'taskId': taskId});
      } catch (_) {
        if (!_cancelledTasks.contains(taskId)) {
          // 查询失败不能证明传输已经结束。保留任务，仅在后续核对时重查状态。
          _unresolved.add(taskId);
          rethrow;
        }
        if (++cancelledChecks >= 24) {
          _unresolved.add(taskId);
          return;
        }
        await Future<void>.delayed(const Duration(seconds: 5));
        continue;
      }
      if (tasks?.closed == true) throw _cancelledError;
      if (!_submittedTasks.contains(taskId)) return;
      if (!_cancelledTasks.contains(taskId)) {
        onProgress?.call(
          RemoteTransferProgress(
            taskId: taskId,
            completed: (status['completed'] as num?)?.toInt() ?? 0,
            total: (status['total'] as num?)?.toInt(),
            message: status['message'] as String?,
          ),
        );
      }
      if (status['error'] is Map && !_cancelledTasks.contains(taskId)) {
        if (status['done'] != true) _unresolved.add(taskId);
        throw _error(status['error']);
      }
      if (status['done'] == true) return;
      if (_cancelledTasks.contains(taskId)) {
        if (++cancelledChecks >= 24) {
          _unresolved.add(taskId);
          return;
        }
        await Future<void>.delayed(
          Duration(milliseconds: (200 << cancelledChecks.clamp(0, 5))),
        );
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    if (tasks?.closed == true) throw _cancelledError;
  }

  String _newTaskId() =>
      '${DateTime.now().microsecondsSinceEpoch}-${_nextTransfer++}';

  Future<bool> _waitForInitialization(
    String taskId, {
    bool readOnly = false,
  }) async {
    final initialize = waitForInitialization;
    final prepare = prepareAccount;
    if (initialize == null && prepare == null) return false;
    _throwIfCancelled(taskId);
    // 取消当前操作时立即结束等待，共享初始化继续由内核完成。
    final cancelled = Completer<void>();
    _initializationWaits[taskId] = cancelled;
    try {
      return await Future.any<bool>([
        prepare?.call(readOnly) ?? initialize!().then((_) => false),
        cancelled.future.then((_) => false),
      ]);
    } finally {
      _initializationWaits.remove(taskId);
    }
  }

  Future<void> _requestCancel(String taskId) async {
    if (!_activeTasks.contains(taskId)) return;
    if (!_cancelledTasks.add(taskId)) return;
    tasks?.cancel(taskId);
    final transfer = _transferCancels[taskId];
    if (transfer != null) Timer.run(transfer.complete);
    _initializationWaits.remove(taskId)?.complete();
    if (!_submittedTasks.contains(taskId)) return;
    await _nativeCancels.putIfAbsent(taskId, () async {
      final response = await _rpc
          .invoke('cancel', {'accountId': account.id, 'taskId': taskId})
          .timeout(_readTimeout);
      final error = response['error'];
      if (error is Map) throw _error(error);
    });
  }

  static const _cancelledError = RemoteStorageException(
    'OpenList operation cancelled',
    code: 'cancelled',
  );

  void _throwIfCancelled(String taskId) {
    if (tasks?.closed == true || _cancelledTasks.contains(taskId)) {
      throw _cancelledError;
    }
  }

  Future<void> _finishTask(String taskId) async {
    _activeTasks.remove(taskId);
    _cancelledTasks.remove(taskId);
    if (!_submittedTasks.remove(taskId)) return;
    // 取消和释放顺序固定，避免晚到的取消在内核留下未使用的任务 ID。
    await _nativeCancels
        .remove(taskId)
        ?.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    if (tasks?.closed == true) return;
    await _releaseTask(taskId);
  }

  Future<void> _releaseTask(String taskId) async {
    try {
      final released = await _rpc.invoke('releaseTask', {
        'accountId': account.id,
        'taskId': taskId,
      });
      if (released['error'] is Map) {
        tasks?.defer(taskId, () => _releaseTask(taskId));
        return;
      }
      tasks?.finish(taskId);
    } catch (_) {
      tasks?.defer(taskId, () => _releaseTask(taskId));
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _data(
    String method,
    Map<String, dynamic> request,
  ) async {
    final response = await _rpc.invoke(method, {
      'accountId': account.id,
      ...request,
    });
    final error = response['error'];
    final data = _map(response['data']);
    final failure = error ?? data['error'];
    if (hasAuthProtocol?.call() == true) {
      final revision =
          data['auth_revision'] ??
          (failure is Map ? failure['auth_revision'] : null);
      await onAuthResult?.call(
        revision is int ? revision : null,
        failure is Map ? failure['code']?.toString() : null,
      );
    }
    if (error is Map) throw _error(error);
    return data;
  }

  RemoteStorageException _error(Map<Object?, Object?> error) =>
      openListRpcError(
        error,
        driver: account.driver,
        structured: hasAuthProtocol?.call() == true,
      );
  RemoteEntry _entry(Map<Object?, Object?> item) => RemoteEntry(
    name: item['name'] as String? ?? '',
    path: item['path'] as String? ?? '',
    isDirectory: item['isDirectory'] == true,
    size: (item['size'] as num?)?.toInt(),
    modifiedAt: (item['modifiedAt'] as num?)?.toInt(),
    eTag: item['eTag'] as String?,
    organizationVersion: item['organizationVersion'] as String?,
    organizationBlocked: item['organizationBlocked'] == true,
  );
}

Map<String, dynamic> _map(Object? value) =>
    value is Map ? value.map((key, item) => MapEntry('$key', item)) : const {};
Map<String, String> _stringMap(Object? value) => value is Map
    ? value.map((key, item) => MapEntry('$key', '$item'))
    : const {};
