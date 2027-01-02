import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'package:venera_plus/network/webdav.dart'
    show normalizeWebDavEndpointUrl;

import 'organization_plan.dart';

/// 本地追加式记录。中断时只把已经收到成功回执的文件标为完成。
class OrganizationLog {
  OrganizationLog(this.library);
  final RemoteLibrary library;
  late final File _file;

  Directory get _directory {
    final key = sha256.convert(
      utf8.encode(
        jsonEncode([library.accountId, library.id, library.sourceKey]),
      ),
    );
    return Directory('${App.dataPath}/organization/$key');
  }

  Future<void> _append(Map<String, Object?> event) async {
    await _file.writeAsString(
      '${jsonEncode(event)}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  /// 账号可原地编辑。只使用稳定的寻址字段，绝不读取密码、Cookie 或令牌。
  static String accountIdentity(StorageAccount account) {
    final fields = <String, String>{};
    final auth = account.authorization;
    if (account.backend == StorageBackend.webdav) {
      final url = auth['url'];
      if (url is! String) return '';
      final endpoint = Uri.tryParse(normalizeWebDavEndpointUrl(url));
      if (endpoint == null ||
          !const {'http', 'https'}.contains(endpoint.scheme) ||
          endpoint.host.isEmpty) {
        return '';
      }
      // 不使用 URL 中可能嵌入的认证信息、查询参数或片段。
      fields['url'] = '${endpoint.origin}${endpoint.path}';
      fields['user'] = (auth['user'] as String? ?? '').trim();
    } else {
      for (final key in const [
        'root',
        'root_path',
        'root_folder_id',
        'root_id',
        'drive_id',
        'user_id',
        'uid',
        'account_id',
        'tenant_id',
      ]) {
        final raw = auth[key];
        if (raw is! String && raw is! int) continue;
        final value = raw.toString().trim();
        if (value.isEmpty) continue;
        if (key == 'root' || key == 'root_path') {
          if (value.contains('://')) return '';
          try {
            fields[key] = normalizeRemoteDirectory(value);
          } on FormatException {
            return '';
          }
        } else {
          fields[key] = value;
        }
      }
    }
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              account.backend.name,
              account.id,
              account.driver,
              fields,
            ]),
          ),
        )
        .toString();
  }

  Future<void> begin(
    List<String> roots,
    List<OrganizationChange> changes, {
    required StorageAccount account,
  }) async {
    final identity = accountIdentity(account);
    if (account.id != library.accountId) {
      throw StateError('Cannot verify the cloud storage account.'.tl);
    }
    final dir = await _directory.create(recursive: true);
    final time = DateTime.now().microsecondsSinceEpoch;
    _file = await File('${dir.path}/$time.jsonl').create(exclusive: true);
    await _append({
      'time': time,
      'roots': roots,
      'accountIdentity': identity,
      if (changes.every((item) => item.groupId == 'undo')) 'undo': true,
      'changes': {
        for (final item in changes) item.destination: item.source?.path,
      },
    });
  }

  Future<void> createdDirectory(String path) => _append({'created': path});
  Future<void> completed(String path) => _append({'completed': path});
  Future<void> interrupted(
    bool verified,
    String? intermediate,
    MetadataWriteStage? stage,
  ) => _append({
    'state': verified ? 'local' : 'stopped',
    'intermediate': ?intermediate,
    'metadataStage': ?stage?.code,
  });
  Future<void> finish(Iterable<RemoteEntry> files) => _append({
    'state': 'done',
    'versions': {for (final file in files) file.path: fileVersion(file)},
  });

  static String? fileVersion(RemoteEntry file) =>
      file.organizationVersion ?? file.eTag;

  Future<List<File>> files() async {
    final dir = _directory;
    if (!await dir.exists()) return [];
    return dir
        .list(followLinks: false)
        .where((item) => item is File && item.path.endsWith('.jsonl'))
        .cast<File>()
        .toList();
  }
}

typedef OrganizationRecordSummary = ({
  String date,
  String statusKey,
  List<String> roots,
  bool undo,
  bool verified,
  int done,
  int total,
  int length,
  DateTime modified,
});

class OrganizationRecord {
  OrganizationRecord(Map header, this.length, this.modified)
    : time = DateTime.fromMicrosecondsSinceEpoch(header['time'] as int),
      roots = List<String>.from(header['roots'] as List),
      accountIdentity = header['accountIdentity'] as String?,
      changes = Map<String, String?>.from(header['changes'] as Map),
      undo = header['undo'] == true;

  final DateTime time;
  final int length;
  final DateTime modified;
  final List<String> roots;
  final String? accountIdentity;
  final Map<String, String?> changes;
  final bool undo;
  final done = <String>{};
  final directories = <String>{};
  Map<String, String?> versions = {};
  String? state;
  String? intermediate;
  MetadataWriteStage? metadataStage;
  String? undoState;
  bool incomplete = false;

  // 列表只跨 isolate 返回摘要。完整路径、文件版本和中间状态仅详情页持有。
  static Future<OrganizationRecordSummary> summary(String path) =>
      Isolate.run(() async {
        final record = await _read(path);
        return (
          date: record.date,
          statusKey: record.statusKey,
          roots: record.roots,
          undo: record.undo,
          verified: record.verified && !record.undoUncertain,
          done: record.done.length,
          total: record.changes.length,
          length: record.length,
          modified: record.modified,
        );
      });

  static Future<OrganizationRecord> read(String path) =>
      Isolate.run(() => _read(path));

  // 末行可能只写入半个 UTF-8 字符。仅解码换行之前的完整事件。
  static Future<OrganizationRecord> _read(String path) async {
    final file = File(path);
    final stat = await file.stat();
    final bytes = await file.readAsBytes();
    final end = bytes.lastIndexOf(10) + 1;
    final lines = const LineSplitter().convert(
      utf8.decoder.convert(bytes, 0, end),
    );
    final record = OrganizationRecord(
      jsonDecode(lines.first) as Map,
      bytes.length,
      stat.modified,
    );
    record.incomplete = end != bytes.length;
    for (final line in lines.skip(1)) {
      try {
        final data = jsonDecode(line);
        if (data is Map && record._event(data)) continue;
      } on FormatException {
        // 无法确认后续事件是否完整。
      }
      record.incomplete = true;
      break;
    }
    return record;
  }

  bool _event(Map data) {
    if (state != null) {
      if (state != 'done' || undo) return false;
      final next = data['undoState'];
      if (undoState == null && next == 'pending') {
        undoState = 'pending';
        return true;
      }
      if (undoState == 'pending' &&
          (next == 'done' || next == 'stopped' || next == 'canceled')) {
        undoState = next == 'canceled' ? null : next as String;
        return true;
      }
      return false;
    }
    if (data['created'] case final String path) {
      return directories.add(path);
    }
    if (data['completed'] case final String path) {
      return changes.containsKey(path) && done.add(path);
    }
    if (data['state'] == 'done') {
      final map = data['versions'];
      if (map is! Map || map.values.any((v) => v != null && v is! String)) {
        return false;
      }
      versions = Map<String, String?>.from(map);
      state = 'done';
      return true;
    }
    if (data['state'] == 'local' || data['state'] == 'stopped') {
      if (data['intermediate'] case final String path) intermediate = path;
      metadataStage = MetadataWriteStage.parse(data['metadataStage']);
      state = data['state'] as String;
      return true;
    }
    return false;
  }

  String get date => time.toString().split('.').first;

  bool get verified =>
      !incomplete && state == 'done' && done.length == changes.length;

  bool get undoUncertain => undoState == 'pending' || undoState == 'stopped';

  String get statusKey {
    if (incomplete) return 'Incomplete log. Check the remote files.';
    if (undoUncertain) return 'Undo interrupted. Check the undo batch.';
    if (undoState == 'done') return 'Undone';
    if (state == 'local') return 'Check local records';
    if (!verified) return 'Interrupted. Check the remote files.';
    return undo ? 'Undo verified' : 'Verified';
  }

  String get status => statusKey.tl;

  String? blockedReason(RemoteLibrary library) {
    if (!verified || undoState != null) return status;
    if (undo) return 'An undo batch cannot be undone again.'.tl;
    if (changes.values.contains(null)) {
      return 'Only move-only batches can be undone. Metadata is kept.'.tl;
    }
    if (changes.isEmpty ||
        changes.keys.any((path) => versions[path]?.isNotEmpty != true)) {
      return 'Cannot undo without a recorded version for each file.'.tl;
    }
    final folder = library is OrganizationFolder;
    final account = RemoteStorageAccounts.instance.account(library.accountId);
    // 旧版书库日志按账号 ID、库 ID 和源标识分区，OpenList 还会逐个核对内核版本。
    // WebDAV 地址和用户可以原地更换，不同服务上的 ETag 不能作为账号依据。
    final legacyLibrary =
        accountIdentity == null &&
        !folder &&
        account?.backend == StorageBackend.openlist;
    if (!legacyLibrary) {
      if (accountIdentity == null || accountIdentity!.isEmpty) {
        return 'This record has no account identity. Undo is unavailable.'.tl;
      }
      if (account == null ||
          OrganizationLog.accountIdentity(account) != accountIdentity) {
        return 'Cannot undo. The original storage account changed or is unavailable.'
            .tl;
      }
    }
    if (roots.isEmpty ||
        folder && roots.length != 1 ||
        roots.any(
          (root) =>
              root != '/' &&
                  (!root.endsWith('/') ||
                      !validOrganizationPath(
                        root.substring(0, root.length - 1),
                      )) ||
              !folder && !library.directories.any(root.startsWith),
        ) ||
        changes.entries.any(
          (entry) =>
              !validOrganizationPath(entry.key) ||
              !validOrganizationPath(entry.value!) ||
              !roots.any(
                (root) =>
                    entry.key.startsWith(root) && entry.value!.startsWith(root),
              ),
        )) {
      return 'Cannot undo. The original folder is unavailable or invalid.'.tl;
    }
    return null;
  }
}
