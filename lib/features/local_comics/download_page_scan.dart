import 'dart:io';

import 'package:flutter_saf/flutter_saf.dart';
import 'package:path/path.dart' as p;
import 'package:venera_plus/features/comic_storage/comic_storage.dart'
    show isComicImageFileName;

final _pageFileName = RegExp(r'^([0-9]+)\.[a-zA-Z]+$');

/// 返回各章磁盘上已有的零基页号。无章节漫画使用漫画根目录。
/// 清除已确认的空页和任务中断留下的未写完文件，读取错误交给下载任务处理。
Future<Map<String, Set<int>>?> scanDownloadedPages(
  String outputPath,
  Map<String, ({String? directoryName, int pageCount})> chapters, {
  required bool Function() isCurrentRun,
  required int? Function(String path) pendingWriteLength,
  bool cleanIncompleteFiles = true,
  void Function(String path, int length)? onPageLength,
}) async {
  if (!isCurrentRun()) return null;
  if (chapters.isEmpty) return {};

  final isSaf = outputPath.startsWith('android://');
  final safRoot = isSaf
      ? await _listSafRoot(outputPath, isCurrentRun)
      : const <FileSystemEntity>[];
  final safEntries = <String, FileSystemEntity>{};
  for (final entry in safRoot) {
    safEntries.putIfAbsent(p.posix.basename(entry.path), () => entry);
  }

  final result = <String, Set<int>>{};
  for (final entry in chapters.entries) {
    if (!isCurrentRun()) return null;
    final (directoryName: name, :pageCount) = entry.value;
    final pages = result[entry.key] = <int>{};
    if (pageCount == 0) continue;

    final List<FileSystemEntity> files;
    if (isSaf) {
      files = name == null ? safRoot : await _listSafChapter(safEntries[name]);
    } else {
      final directory = name == null ? outputPath : p.join(outputPath, name);
      files = await _listNativeDirectory(directory);
    }
    for (final file in files.whereType<File>()) {
      if (!isCurrentRun()) return null;
      final name = p.basename(file.path);
      final match = _pageFileName.firstMatch(name);
      if (match == null || !isComicImageFileName(name)) continue;
      final page = int.tryParse(match.group(1)!, radix: 10);
      if (page == null || page >= pageCount) continue;
      final length = await _pageLength(
        file,
        pendingWriteLength(file.path),
        requireExactLength: onPageLength != null,
      );
      if (!isCurrentRun()) return null;
      if (length != null) {
        pages.add(page);
        onPageLength?.call(file.path, length);
      } else if (cleanIncompleteFiles) {
        // 清掉已确认的空页，补页可以沿用归属规则创建新文件。
        await file.delete();
      }
    }
  }
  return isCurrentRun() ? result : null;
}

Future<List<FileSystemEntity>> _listNativeDirectory(String path) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type != FileSystemEntityType.directory &&
      type != FileSystemEntityType.notFound) {
    throw FileSystemException('Invalid download directory', path);
  }
  try {
    return await Directory(path).list(followLinks: false).toList();
  } on FileSystemException catch (error) {
    final code = error.osError?.errorCode;
    // Unix 的 ENOENT 和 Windows 的文件或路径不存在错误。
    if (code == 2 || (Platform.isWindows && code == 3)) return const [];
    rethrow;
  }
}

Future<List<FileSystemEntity>> _listSafRoot(
  String path,
  bool Function() isCurrentRun,
) async {
  final root = await AndroidDirectory.fromPath(path);
  if (!isCurrentRun()) return const [];
  if (root == null) throw FileSystemException('Invalid SAF directory', path);
  try {
    return await root.list().toList();
  } on FileSystemException {
    if (!isCurrentRun()) return const [];
    // 路径解析会把权限错误和不存在都报成无效句柄，须通过父目录确认。
    final parent = await AndroidDirectory.fromPath(p.posix.dirname(path));
    if (!isCurrentRun()) return const [];
    if (parent == null) rethrow;
    final entries = await parent.list().toList();
    final name = p.posix.basename(path);
    if (entries.any((entry) => p.posix.basename(entry.path) == name)) rethrow;
    return const [];
  }
}

Future<List<FileSystemEntity>> _listSafChapter(FileSystemEntity? entry) async {
  if (entry == null) return const [];
  if (entry is! Directory) {
    throw FileSystemException(
      'Download chapter is not a directory',
      entry.path,
    );
  }
  return entry.list().toList();
}

Future<int?> _pageLength(
  File file,
  int? expectedLength, {
  required bool requireExactLength,
}) async {
  var length = await file.length();
  if (length <= 0 && file is AndroidFile) {
    // SAF 可能不提供大小。落盘凭据需要实际长度，普通扫描只确认非空。
    if (expectedLength != null || requireExactLength) {
      length = (await file.readAsBytes()).length;
    } else {
      final reader = await file.open();
      try {
        return (await reader.read(1)).isNotEmpty ? 0 : null;
      } finally {
        await reader.close();
      }
    }
  }
  return length > 0 && (expectedLength == null || length == expectedLength)
      ? length
      : null;
}
