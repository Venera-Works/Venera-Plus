import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

export 'dart:io';
export 'dart:typed_data';

/// SAF can report a failed or short read as bytes instead of an IO error.
/// Reopen the file on each attempt and never pass incomplete data to callers.
Future<Uint8List> readFileBytesChecked(
  File file, {
  bool requireNonEmpty = false,
  bool synchronousIO = false,
  void Function()? checkStop,
  Future<void>? cancelSignal,
}) async {
  for (var attempt = 0; ; attempt++) {
    checkStop?.call();
    try {
      final expected = synchronousIO ? file.lengthSync() : await file.length();
      final data = synchronousIO
          ? file.readAsBytesSync()
          : await file.readAsBytes();
      checkStop?.call();
      if ((requireNonEmpty && data.isEmpty) ||
          (expected > 0 && data.length != expected)) {
        throw FileSystemException(
          'Incomplete file read: expected $expected bytes, got ${data.length}',
          file.path,
        );
      }
      return data;
    } on FileSystemException catch (error) {
      if (error is PathNotFoundException || attempt >= 2) rethrow;
      final delay = Future<void>.delayed(
        Duration(milliseconds: 150 * (attempt + 1)),
      );
      await (cancelSignal == null ? delay : Future.any([delay, cancelSignal]));
      checkStop?.call();
    }
  }
}

/// 分块复制导入文件。SAF 的长度可能未知，读取以实际 EOF 为准。
/// 调用方已创建目标文件时，可沿用该文件句柄。
Future<void> copyFileBytesChecked(
  File source,
  File destination, {
  bool createDestination = true,
  bool requireNonEmpty = false,
  bool synchronousIO = false,
  void Function()? checkStop,
  void Function(int copied, int total)? onProgress,
}) async {
  final expected = synchronousIO ? source.lengthSync() : await source.length();
  const chunkSize = 1024 * 1024;
  final buffer = Uint8List(
    expected > 0 && expected < chunkSize ? expected : chunkSize,
  );
  Future<int> read(RandomAccessFile input) async =>
      synchronousIO ? input.readIntoSync(buffer) : input.readInto(buffer);
  Future<void> close(RandomAccessFile file) async {
    if (synchronousIO) {
      file.closeSync();
    } else {
      await file.close();
    }
  }

  for (var attempt = 0; ; attempt++) {
    checkStop?.call();
    onProgress?.call(0, expected);
    try {
      final input = synchronousIO ? source.openSync() : await source.open();
      var copied = 0;
      try {
        var count = await read(input);
        if (count == 0 && (requireNonEmpty || expected > 0)) {
          throw FileSystemException('Empty file read', source.path);
        }
        // SAF 要求先建立目标文件，再取得写入句柄。
        if (createDestination) {
          if (synchronousIO) {
            destination.createSync();
          } else {
            await destination.create();
          }
        }
        final output = synchronousIO
            ? destination.openSync(mode: FileMode.write)
            : await destination.open(mode: FileMode.write);
        try {
          while (count > 0) {
            checkStop?.call();
            if (synchronousIO) {
              output.writeFromSync(buffer, 0, count);
            } else {
              await output.writeFrom(buffer, 0, count);
            }
            copied += count;
            onProgress?.call(copied, expected);
            count = await read(input);
          }
          if (expected > 0 && expected != copied) {
            throw FileSystemException(
              'Incomplete file read: expected $expected bytes, got $copied',
              source.path,
            );
          }
          if (synchronousIO) {
            output.flushSync();
          } else {
            await output.flush();
          }
        } finally {
          await close(output);
        }
      } finally {
        await close(input);
      }
      checkStop?.call();
      var written = synchronousIO
          ? destination.lengthSync()
          : await destination.length();
      if (written < 0 || (written == 0 && copied > 0)) {
        final verify = synchronousIO
            ? destination.openSync()
            : await destination.open();
        try {
          written = 0;
          for (
            var count = await read(verify);
            count > 0;
            count = await read(verify)
          ) {
            checkStop?.call();
            written += count;
          }
        } finally {
          await close(verify);
        }
      }
      if (written != copied) {
        throw FileSystemException('Incomplete file copy', destination.path);
      }
      if (expected <= 0 && copied > 0) onProgress?.call(copied, copied);
      return;
    } on FileSystemException {
      if (attempt >= 2) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 150 * (attempt + 1)));
    }
  }
}

class FilePath {
  const FilePath._();

  static String join(
    String path1,
    String path2, [
    String? path3,
    String? path4,
    String? path5,
  ]) {
    return p.join(path1, path2, path3, path4, path5);
  }
}

extension FileSystemEntityExt on FileSystemEntity {
  /// Get the base name of the file or directory.
  String get name {
    return p.basename(path);
  }

  /// Delete the file or directory and ignore errors.
  Future<void> deleteIgnoreError({bool recursive = false}) async {
    try {
      await delete(recursive: recursive);
    } catch (e) {
      // ignore
    }
  }

  /// Delete the file or directory if it exists.
  Future<void> deleteIfExists({bool recursive = false}) async {
    if (existsSync()) {
      await delete(recursive: recursive);
    }
  }

  /// Delete the file or directory if it exists.
  void deleteIfExistsSync({bool recursive = false}) {
    if (existsSync()) {
      deleteSync(recursive: recursive);
    }
  }
}

extension FileExtension on File {
  /// Get the file extension, not including the dot.
  String get extension => path.split('.').last;

  /// Copy the file to the specified path using memory.
  ///
  /// This method prevents errors caused by files from different file systems.
  Future<void> copyMem(String newPath) async {
    var newFile = File(newPath);
    // Stream is not usable since [AndroidFile] does not support [openRead].
    final data = await readFileBytesChecked(this);
    await newFile.writeAsBytes(data, flush: true);
    if (await newFile.length() != data.length) {
      throw FileSystemException('Incomplete file copy', newPath);
    }
  }

  /// Get the base name of the file without the extension.
  String get basenameWithoutExt {
    return p.basenameWithoutExtension(path);
  }
}

extension DirectoryExtension on Directory {
  /// Calculate the size of the directory.
  Future<int> get size async {
    if (!existsSync()) return 0;
    int total = 0;
    for (var f in listSync(recursive: true)) {
      if (f is File) {
        total += await f.length();
      }
    }
    return total;
  }

  /// Change the base name of the directory.
  Directory renameX(String newName) {
    newName = sanitizeFileName(newName);
    return renameSync(_replaceLast(path, name, newName));
  }

  File joinFile(String name) {
    return File(FilePath.join(path, name));
  }

  /// Delete the contents of the directory.
  void deleteContentsSync({recursive = true}) {
    if (!existsSync()) return;
    for (var f in listSync()) {
      f.deleteIfExistsSync(recursive: recursive);
    }
  }

  /// Delete the contents of the directory.
  Future<void> deleteContents({recursive = true}) async {
    if (!existsSync()) return;
    for (var f in listSync()) {
      await f.deleteIfExists(recursive: recursive);
    }
  }

  /// Create the directory. If the directory already exists, delete it first.
  void forceCreateSync() {
    if (existsSync()) {
      deleteSync(recursive: true);
    }
    createSync(recursive: true);
  }
}

String _replaceLast(String value, String from, String to) {
  if (value.isEmpty || from.isEmpty) {
    return value;
  }

  final lastIndex = value.lastIndexOf(from);
  if (lastIndex == -1) {
    return value;
  }

  final before = value.substring(0, lastIndex);
  final after = value.substring(lastIndex + from.length);
  return '$before$to$after';
}

/// Soft upper bound for the sanitized title portion of a filename, in characters.
const maxSanitizedFileNameLength = 80;

/// 原件和同名旁车以单个文件名定位，不能包含上级目录或路径前缀。
void validateFileNameComponent(String name) {
  if (name.trim().isEmpty ||
      name == '.' ||
      name == '..' ||
      name.contains('/') ||
      name.contains('\\') ||
      name.contains('\u0000') ||
      (Platform.isWindows && name.contains(':'))) {
    throw FormatException('Invalid file name', name);
  }
}

/// Hard upper bound for an exported filename, in UTF-8 bytes.
///
/// APFS (iOS/macOS) caps a single path component at 255 UTF-8 bytes. 230 leaves
/// a small margin for platform / sync layers that prepend metadata.
const maxExportFileNameUtf8Bytes = 230;

const _defaultFallback = 'file';

/// Path-illegal characters shared by [sanitizeFileName] and
/// [sanitizeFileNameWithSuffix].
final _invalidFileNameChars = RegExp(r'[<>:"/\\|?*]');

/// Replace invalid characters with a space (matches [sanitizeFileName]).
String _replaceInvalidChars(String value) =>
    value.replaceAll(_invalidFileNameChars, ' ');

/// Sanitize the file name. Remove invalid characters and trim the file name.
String sanitizeFileName(String fileName, {String? dir, int? maxLength}) {
  while (fileName.endsWith('.')) {
    fileName = fileName.substring(0, fileName.length - 1);
  }
  var length = maxLength ?? 255;
  if (dir != null) {
    if (!dir.endsWith('/') && !dir.endsWith('\\')) {
      dir = "$dir/";
    }
    length -= dir.length;
  }
  var trimmedFileName = _replaceInvalidChars(fileName).trim();
  if (trimmedFileName.isEmpty) {
    throw Exception('Invalid File Name: Empty length.');
  }
  if (length <= 0) {
    throw Exception('Invalid File Name: Max length is less than 0.');
  }
  if (trimmedFileName.length > length) {
    trimmedFileName = trimmedFileName.substring(0, length);
  }
  return trimmedFileName;
}

/// Truncate `value` to fit within `maxBytes` UTF-8 bytes, aligned on Unicode
/// code points. Byte-faithful: trailing whitespace is preserved.
///
/// Note: iteration is by code point (rune), not by grapheme cluster, so NFD
/// composed forms (e.g. Japanese `し` + `゙` = `じ`) may split at the boundary,
/// leaving an orphan combining mark. Production input is typically NFC so this
/// is rare in practice; switch to `package:characters` if strict grapheme
/// alignment is needed.
String _truncateUtf8(String value, int maxBytes) {
  if (maxBytes <= 0) return '';
  var usedBytes = 0;
  final buffer = StringBuffer();
  for (final rune in value.runes) {
    final char = String.fromCharCode(rune);
    final charBytes = utf8.encode(char).length;
    if (usedBytes + charBytes > maxBytes) break;
    buffer.write(char);
    usedBytes += charBytes;
  }
  return buffer.toString();
}

/// Build an export filename of the form `{title}{middle}{extension}`.
///
/// - Invalid path characters in [middle] and [extension] are replaced with
///   spaces. The chapter title contained in [middle] is user-controlled data
///   and may contain `/`, `:`, `*`, etc.
/// - [extension] is preserved whenever possible: if [middle] + [extension] fits
///   within [maxUtf8Bytes] the extension is appended verbatim (modulo invalid
///   chars). If they together overflow [maxUtf8Bytes] the title is dropped and
///   only [middle] is byte-truncated; [extension] is still appended in full. If
///   [extension] alone overflows [maxUtf8Bytes] (pathological) it is truncated.
/// - The title is capped at [maxSanitizedFileNameLength] characters (soft) and
///   further by the remaining UTF-8 byte budget (hard).
/// - When the title sanitizes to empty, [fallback] is used; if [fallback] also
///   sanitizes to empty the literal `'file'` is used. The function never throws.
String sanitizeFileNameWithSuffix(
  String fileName, {
  String middle = '',
  required String extension,
  int maxUtf8Bytes = maxExportFileNameUtf8Bytes,
  String fallback = _defaultFallback,
}) {
  final cleanMiddle = _replaceInvalidChars(middle);
  final cleanExtension = _replaceInvalidChars(extension);
  final extensionBytes = utf8.encode(cleanExtension).length;

  if (extensionBytes >= maxUtf8Bytes) {
    return _truncateUtf8(cleanExtension, maxUtf8Bytes);
  }

  final middleBytes = utf8.encode(cleanMiddle).length;
  if (middleBytes + extensionBytes >= maxUtf8Bytes) {
    final middleBudget = maxUtf8Bytes - extensionBytes;
    return '${_truncateUtf8(cleanMiddle, middleBudget)}$cleanExtension';
  }

  final titleBudget = maxUtf8Bytes - middleBytes - extensionBytes;

  String trySanitize(String input) {
    try {
      return sanitizeFileName(input, maxLength: maxSanitizedFileNameLength);
    } catch (_) {
      return '';
    }
  }

  var title = _truncateUtf8(trySanitize(fileName), titleBudget).trimRight();
  if (title.isEmpty) {
    title = _truncateUtf8(trySanitize(fallback), titleBudget).trimRight();
  }
  if (title.isEmpty) {
    title = _truncateUtf8(_defaultFallback, titleBudget);
  }
  return '$title$cleanMiddle$cleanExtension';
}

/// Copy the **contents** of the source directory to the destination directory.
Future<void> copyDirectory(
  Directory source,
  Directory destination, {
  bool Function(File)? requireNonEmpty,
}) async {
  if (!destination.existsSync()) {
    destination.createSync();
  }
  List<FileSystemEntity> contents = source.listSync(followLinks: false);
  for (FileSystemEntity content in contents) {
    if (FileSystemEntity.typeSync(content.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw FileSystemException(
        'Refusing to copy a symbolic link',
        content.path,
      );
    }
    if (content.name.isEmpty ||
        content.name == '.' ||
        content.name == '..' ||
        content.name.contains('/') ||
        content.name.contains('\\')) {
      throw FileSystemException('Invalid directory entry name', content.path);
    }
    String newPath = FilePath.join(destination.path, content.name);

    if (content is File) {
      final target = File(newPath);
      final nonEmpty = requireNonEmpty?.call(content) ?? false;
      // 迁库和恢复复制到各自新建的目录。覆盖已有文件时先完成读取。
      if (target.existsSync()) {
        final data = await readFileBytesChecked(
          content,
          requireNonEmpty: nonEmpty,
          synchronousIO: true,
        );
        target.writeAsBytesSync(data, flush: true);
        if (target.lengthSync() != data.length) {
          throw FileSystemException('Incomplete file copy', newPath);
        }
      } else {
        await copyFileBytesChecked(
          content,
          target,
          requireNonEmpty: nonEmpty,
          synchronousIO: true,
        );
      }
    } else if (content is Directory) {
      Directory newDirectory = Directory(newPath);
      newDirectory.createSync();
      await copyDirectory(
        content.absolute,
        newDirectory.absolute,
        requireNonEmpty: requireNonEmpty,
      );
    }
  }
}

String findValidDirectoryName(String path, String directory) {
  var name = sanitizeFileName(directory);
  var dir = Directory("$path/$name");
  var i = 1;
  while (dir.existsSync() && dir.listSync().isNotEmpty) {
    name = sanitizeFileName("$directory($i)");
    dir = Directory("$path/$name");
    i++;
  }
  return name;
}

String bytesToReadableString(int bytes) {
  if (bytes < 1024) {
    return "$bytes B";
  } else if (bytes < 1024 * 1024) {
    return "${(bytes / 1024).toStringAsFixed(2)} KB";
  } else if (bytes < 1024 * 1024 * 1024) {
    return "${(bytes / 1024 / 1024).toStringAsFixed(2)} MB";
  } else {
    return "${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB";
  }
}
