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
    this.organizationVersion,
    this.organizationBlocked = false,
  });
  final String name;
  final String path;
  final bool isDirectory;
  final int? size;
  final int? modifiedAt;
  final String? eTag;

  /// 由支持整理的内核生成，独立于 HTTP 的条件请求和缓存标识。
  final String? organizationVersion;

  /// 例如 Google Drive 快捷方式。仅保留名称参与冲突检查。
  final bool organizationBlocked;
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

typedef OrganizationCapabilities = ({bool create, bool move});
const noOrganizationCapabilities = (create: false, move: false);
const organizationUnsupported = RemoteStorageException(
  '当前存储不支持安全整理此文件',
  code: 'unsupported',
);

/// 仅允许同账号的服务端移动和排他新建，不能回退到普通上传或删除。
abstract interface class OrganizationRemoteFileStore
    implements RemoteFileStore {
  Future<OrganizationCapabilities> organizationCapabilities();
  Future<void> moveForOrganization(RemoteEntry source, String destination);
  Future<void> createOrganizationText(String path, String content);
}

/// 使用目录 ID 的网盘需要逐级确认唯一父目录，不能复用普通浏览的缓存和快捷方式解析。
abstract interface class OrganizationDirectoryStore implements RemoteFileStore {
  Future<List<RemoteEntry>> listForOrganization(String directory);
  Future<void> mkdirForOrganization(String directory);
}

bool validOrganizationPath(String path) =>
    path.startsWith('/') &&
    !path.contains(RegExp(r'[\\\x00-\x1f\x7f]')) &&
    path
        .split('/')
        .skip(1)
        .every((part) => part.isNotEmpty && part != '.' && part != '..');

extension RemoteFileOrganization on RemoteFileStore {
  Future<List<RemoteEntry>> listForOrganization(String directory) {
    final store = this;
    return store is OrganizationDirectoryStore
        ? store.listForOrganization(directory)
        : store.list(directory, refresh: true);
  }

  Future<void> mkdirForOrganization(String directory) {
    final store = this;
    return store is OrganizationDirectoryStore
        ? store.mkdirForOrganization(directory)
        : store.mkdir(directory);
  }

  Future<OrganizationCapabilities> organizationCapabilities() async {
    final store = this;
    if (store is OrganizationRemoteFileStore) {
      return store.organizationCapabilities();
    }
    return noOrganizationCapabilities;
  }

  /// 预览时还需检查账号的 move 能力，执行时由各后端重新核对源。
  bool canMoveForOrganization(RemoteEntry source) =>
      !source.isDirectory &&
      !source.organizationBlocked &&
      validOrganizationPath(source.path) &&
      source.path.split('/').last == source.name &&
      switch (account.backend) {
        StorageBackend.webdav => RegExp(
          r'^"[^"\x00-\x20\x7f]+"$',
        ).hasMatch(source.eTag ?? ''),
        StorageBackend.openlist =>
          source.organizationVersion?.isNotEmpty == true,
      };

  Future<void> moveForOrganization(
    RemoteEntry source,
    String destination,
  ) async {
    final store = this;
    if (store is! OrganizationRemoteFileStore) throw organizationUnsupported;
    await store.moveForOrganization(source, destination);
  }

  Future<void> createOrganizationText(String path, String content) async {
    final store = this;
    if (store is! OrganizationRemoteFileStore) throw organizationUnsupported;
    await store.createOrganizationText(path, content);
  }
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

enum MetadataWriteStage {
  unknown('unknown', 'The cloud service did not confirm the file change.'),
  upload('upload', 'Metadata upload failed.'),
  verifyUpload('verify_upload', 'Could not verify the uploaded metadata file.'),
  readBack(
    'read_back',
    'Could not confirm the contents of the uploaded metadata file.',
  ),
  rename('rename', 'Could not rename the temporary metadata file.'),
  verifyRename(
    'verify_rename',
    'Could not confirm the final metadata file after renaming.',
  );

  const MetadataWriteStage(this.code, this.message);
  final String code;
  final String message;

  static MetadataWriteStage? parse(Object? code) =>
      values.where((stage) => stage.code == code).firstOrNull;
}

class RemoteStorageException implements Exception {
  const RemoteStorageException(
    this.message, {
    this.code,
    this.cause,
    this.retryAfter,
    this.retryAt,
    this.structured = false,
    this.organizationPath,
    this.metadataStage,
  });
  final String message;
  final String? code;
  final Object? cause;
  final String? retryAfter;
  final DateTime? retryAt;
  final bool structured;
  final String? organizationPath;
  final MetadataWriteStage? metadataStage;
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
