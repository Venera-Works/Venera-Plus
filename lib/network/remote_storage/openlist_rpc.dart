import 'dart:async';

import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'models.dart';
import 'remote_file_store.dart';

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
}) {
  final message = error['message'] as String? ?? 'OpenList operation failed';
  final code = error['code']?.toString();
  if ((code == 'operation_failed' || code == null) &&
      driver != null &&
      isOpenListEmptyTokenError(driver, message)) {
    return RemoteStorageException(message, code: 'invalid_token');
  }
  if (driver == 'GoogleDrive') {
    final oauthCode = code == 'operation_failed'
        ? message.split(': ').last
        : code;
    switch (oauthCode) {
      case 'invalid_client':
        return const RemoteStorageException(
          'Google rejected the OAuth client. Check the Client ID and Client Secret.',
          code: 'invalid_client',
        );
      case 'invalid_grant':
        return const RemoteStorageException(
          'Get a new Google Drive refresh token using the same Client ID.',
          code: 'invalid_grant',
        );
    }
    if (code == 'operation_failed' &&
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
    message,
    code: code,
    retryAfter: error['retryAfter']?.toString(),
  );
}

/// Native adapters provide this bridge. All messages deliberately use JSON-safe
/// values so Android/iOS channels and desktop C ABI have the same contract.
class OpenListFileStore implements RemoteFileStore {
  OpenListFileStore(this.account, this._rpc, {this.waitForInitialization});
  @override
  final StorageAccount account;
  final OpenListRpcClient _rpc;
  final Future<void> Function()? waitForInitialization;
  static const _readTimeout = Duration(seconds: 15);
  var _nextTransfer = 0;
  final _activeTasks = <String>{};
  final _submittedTasks = <String>{};
  final _cancelledTasks = <String>{};
  final _nativeCancels = <String, Future<void>>{};
  final _initializationWaits = <String, Completer<void>>{};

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
  Future<void> delete(String path) async =>
      _operation('delete', {'path': path});

  @override
  Future<void> cancel(String taskId) => _requestCancel(taskId);

  @override
  Future<void> cancelAll() async {
    await Future.wait(_activeTasks.toList().map(_requestCancel));
  }

  Future<Map<String, dynamic>> _operation(
    String method,
    Map<String, dynamic> request, {
    bool readOnly = false,
  }) {
    final taskId = _newTaskId();
    _activeTasks.add(taskId);
    final operation = () async {
      try {
        await _waitForInitialization(taskId);
        _throwIfCancelled(taskId);
        _submittedTasks.add(taskId);
        final data = await _data(method, {...request, 'taskId': taskId});
        _throwIfCancelled(taskId);
        return data;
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
      _submittedTasks.add(taskId);
      await _data(method, {...request, 'taskId': taskId});
      _throwIfCancelled(taskId);
      while (true) {
        _throwIfCancelled(taskId);
        final status = await _data('taskStatus', {'taskId': taskId});
        onProgress?.call(
          RemoteTransferProgress(
            taskId: taskId,
            completed: (status['completed'] as num?)?.toInt() ?? 0,
            total: (status['total'] as num?)?.toInt(),
            message: status['message'] as String?,
          ),
        );
        if (status['error'] is Map) throw _error(status['error']);
        if (status['done'] == true) return;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    } finally {
      await _finishTask(taskId);
    }
  }

  String _newTaskId() =>
      '${DateTime.now().microsecondsSinceEpoch}-${_nextTransfer++}';

  Future<void> _waitForInitialization(String taskId) async {
    final initialize = waitForInitialization;
    if (initialize == null) return;
    _throwIfCancelled(taskId);
    // 取消当前操作时立即结束等待，共享初始化继续由内核完成。
    final cancelled = Completer<void>();
    _initializationWaits[taskId] = cancelled;
    try {
      await Future.any([initialize(), cancelled.future]);
    } finally {
      _initializationWaits.remove(taskId);
    }
  }

  Future<void> _requestCancel(String taskId) async {
    if (!_activeTasks.contains(taskId)) return;
    _cancelledTasks.add(taskId);
    _initializationWaits.remove(taskId)?.complete();
    if (!_submittedTasks.contains(taskId)) return;
    await _nativeCancels.putIfAbsent(taskId, () async {
      final response = await _rpc.invoke('cancel', {
        'accountId': account.id,
        'taskId': taskId,
      });
      final error = response['error'];
      if (error is Map) throw _error(error);
    });
  }

  void _throwIfCancelled(String taskId) {
    if (_cancelledTasks.contains(taskId)) {
      throw const RemoteStorageException(
        'OpenList operation cancelled',
        code: 'cancelled',
      );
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
    await _rpc.invoke('releaseTask', {
      'accountId': account.id,
      'taskId': taskId,
    });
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
    if (error is Map) throw _error(error);
    return _map(response['data']);
  }

  RemoteStorageException _error(Map<Object?, Object?> error) =>
      openListRpcError(error, driver: account.driver);
  RemoteEntry _entry(Map<Object?, Object?> item) => RemoteEntry(
    name: item['name'] as String? ?? '',
    path: item['path'] as String? ?? '',
    isDirectory: item['isDirectory'] == true,
    size: (item['size'] as num?)?.toInt(),
    modifiedAt: (item['modifiedAt'] as num?)?.toInt(),
    eTag: item['eTag'] as String?,
  );
}

Map<String, dynamic> _map(Object? value) =>
    value is Map ? value.map((key, item) => MapEntry('$key', item)) : const {};
Map<String, String> _stringMap(Object? value) => value is Map
    ? value.map((key, item) => MapEntry('$key', '$item'))
    : const {};
