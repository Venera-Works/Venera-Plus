import 'dart:async';

import 'models.dart';

class RemoteEntry {
  const RemoteEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.size,
    this.modifiedAt,
    this.eTag,
  });
  final String name;
  final String path;
  final bool isDirectory;
  final int? size;
  final int? modifiedAt;
  final String? eTag;
}

class RemoteTextFile {
  const RemoteTextFile({required this.content, this.eTag, this.modifiedAt});
  final String content;
  final String? eTag;
  final int? modifiedAt;
}

class RemoteWriteResult {
  const RemoteWriteResult({this.eTag, this.modifiedAt});
  final String? eTag;
  final int? modifiedAt;
}

class RemoteLink {
  const RemoteLink({required this.url, this.headers = const {}});
  final String url;
  final Map<String, String> headers;
}

class RemoteTransferProgress {
  const RemoteTransferProgress({
    required this.taskId,
    required this.completed,
    this.total,
    this.message,
  });
  final String taskId;
  final int completed;
  final int? total;
  final String? message;
}

/// Optional atomic operations. A backend must never fall back to overwriting
/// an existing file or deleting an unrelated revision.
abstract interface class ConditionalRemoteFileStore implements RemoteFileStore {
  Future<void> uploadCreateOnly(String localPath, String remotePath);
  Future<void> deleteIfMatch(String path, String strongETag);
}

abstract class RemoteFileStore {
  StorageAccount get account;
  Future<void> test();

  /// refresh 为 true 时刷新服务端目录缓存，返回当前目录内容。
  Future<List<RemoteEntry>> list(String directory, {bool refresh = false});
  Future<RemoteEntry> stat(String path);
  Future<RemoteLink> link(String path, {bool refresh = false});
  Future<RemoteTextFile> readText(String path);
  Future<RemoteWriteResult> writeText(
    String path,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  });
  Future<void> upload(
    String localPath,
    String remotePath, {
    void Function(RemoteTransferProgress progress)? onProgress,
  });
  Future<void> download(
    String remotePath,
    String localPath, {
    void Function(RemoteTransferProgress progress)? onProgress,
  });
  Future<void> mkdir(String path);
  Future<void> delete(String path);
  Future<void> cancel(String taskId);
  Future<void> cancelAll();
}

class RemoteStorageException implements Exception {
  const RemoteStorageException(
    this.message, {
    this.code,
    this.cause,
    this.retryAfter,
    this.retryAt,
    this.structured = false,
  });
  final String message;
  final String? code;
  final Object? cause;
  final String? retryAfter;
  final DateTime? retryAt;
  final bool structured;
  bool get isNotFound =>
      code == 'not_found' ||
      code == '404' ||
      !structured &&
          RegExp(
            r'\b(?:object|file|path)\s+(?:not found|does not exist)\b|'
            r'\b(?:HTTP(?:/\d+(?:\.\d+)?)?(?: status(?: code)?)?|status(?: code)?|code)"?[:=\s]+404\b',
            caseSensitive: false,
          ).hasMatch(message);
  bool get isRateLimited =>
      code == 'rate_limited' ||
      code == '429' ||
      !structured &&
          RegExp(
            r'(?:HTTP|status(?: code)?|code)[:\s]+429\b|too many requests|rate.?limit|'
            r'\berrno"?[:\s]+(?:31034|20012)\b|\bcode"?[:\s]+(?:5113|406)\b|'
            r'throttl|quota.?exceeded|exceed.?max.?concurrency|'
            r'请求(?:过于)?频繁|访问(?:过于)?频繁|操作(?:过于)?频繁|限流|频控',
            caseSensitive: false,
          ).hasMatch(message);
  bool get isAuthorizationFailure =>
      (!structured &&
          const {'unauthorized', 'invalid_token', '401'}.contains(code)) ||
      code == 'invalid_client' ||
      code == 'invalid_grant';
  @override
  String toString() => message;
}
