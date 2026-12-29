import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'backend.dart';

const modelPackageLimit = 256 << 20;

// Read the raw central records before any decoder can collapse duplicate
// filenames or inflate data (including the bodies of symbolic links).
class ModelArchive {
  ModelArchive(Uint8List bytes, String engine)
    : this._(bytes, engine, false, officialRoot: '');

  // Only the pinned upstream release can enter the executable extraction path.
  static const windowsPackage = 'waifu2x-ncnn-vulkan-20250915-windows';
  static const windowsLength = 35497352;
  static const windowsDigest =
      '7425be94b94e4c8f37a1e433ac0e0100c43790e2c37418f4b65d8235adfbdc87';
  static const realcuganPackage = 'realcugan-ncnn-vulkan-20220728-windows';
  static const realcuganDigest =
      'c6e08d46c11704b1e3a1ada9ddd591cb5005f52f132136c8633ba25def400e01';
  static const program = 'waifu2x-ncnn-vulkan.exe';
  static const _cunet = 'models-cunet';

  factory ModelArchive.windowsRelease(Uint8List bytes) {
    if (bytes.length != windowsLength ||
        sha256.convert(bytes).toString() != windowsDigest) {
      throw const FormatException('Invalid waifu2x release');
    }
    return ModelArchive._(bytes, 'waifu2x', true, officialRoot: windowsPackage);
  }

  factory ModelArchive.realcuganWindowsRelease(Uint8List bytes) {
    if (sha256.convert(bytes).toString() != realcuganDigest) {
      throw const FormatException('Invalid Real-CUGAN release');
    }
    return ModelArchive._(
      bytes,
      'realcugan',
      true,
      officialRoot: realcuganPackage,
    );
  }

  ModelArchive._(
    this.bytes,
    String engine,
    bool official, {
    required String officialRoot,
  }) : data = ByteData.sublistView(bytes) {
    final requiredFiles = <String>{
      if (official && engine == 'waifu2x') ...[
        program,
        'vcomp140.dll',
        'LICENSE',
        for (final preset in ComicPreset.values)
          for (final extension in ['param', 'bin'])
            '$_cunet/${modelWeight(engine, _cunet, preset).stem}.$extension',
      ],
      if (official && engine == 'realcugan') ...[
        'realcugan-ncnn-vulkan.exe',
        for (final family in ['models-se', 'models-pro', 'models-nose'])
          for (final stem in _realStems(family)) family + '/' + stem,
      ],
    };
    if (!modelFamilies.containsKey(engine)) throw EnhancementIssue.family;
    if (bytes.length > modelPackageLimit) _invalid();
    var end = bytes.length - 22;
    while (end >= 0 &&
        bytes.length - end <= 65557 &&
        (_u32(end) != 0x06054b50 ||
            end + 22 + _u16(end + 20) != bytes.length)) {
      end--;
    }
    if (end < 0 || bytes.length - end > 65557 || _u32(end + 4) != 0) _invalid();
    final count = _u16(end + 10);
    var at = _u32(end + 16);
    final central = at;
    if (count == 0 ||
        count > 256 ||
        count != _u16(end + 8) ||
        at + _u32(end + 12) != end) {
      _invalid();
    }
    var total = 0;
    final seen = <String>{};
    final ranges = <(int, int)>[];
    String? folder;
    for (var i = 0; i < count; i++) {
      if (at + 46 > end || _u32(at) != 0x02014b50) _invalid();
      final flags = _u16(at + 8);
      final method = _u16(at + 10);
      final compressed = _u32(at + 20);
      final length = _u32(at + 24);
      final n = _u16(at + 28);
      final next = at + 46 + n + _u16(at + 30) + _u16(at + 32);
      final attr = _u32(at + 38);
      final kind = (attr >> 16) & 0xf000;
      final local = _u32(at + 42);
      total += length;
      if (next > end ||
          n == 0 ||
          n > 1024 ||
          total > modelPackageLimit ||
          (flags & 0x2041) != 0 ||
          (method != 0 && method != 8) ||
          _u16(at + 34) != 0 ||
          local + 30 > central ||
          _u32(local) != 0x04034b50 ||
          _u16(local + 8) != method ||
          _u16(local + 6) != flags ||
          _u16(local + 26) != n) {
        _invalid();
      }
      final start = local + 30 + n + _u16(local + 28);
      if (start + compressed > central ||
          ranges.any((r) => local < r.$2 && start + compressed > r.$1)) {
        _invalid();
      }
      ranges.add((local, start + compressed));
      final name = utf8.decode(bytes.sublist(at + 46, at + 46 + n));
      if (utf8.decode(bytes.sublist(local + 30, local + 30 + n)) != name) {
        _invalid();
      }
      final dir = name.endsWith('/');
      if ((kind != 0 && kind != (dir ? 0x4000 : 0x8000)) ||
          (attr & 0x448) != 0 ||
          (!dir && (attr & 16) != 0) ||
          (dir && length != 0)) {
        _invalid();
      }
      final path = dir ? name.substring(0, name.length - 1) : name;
      final parts = path.split('/');
      if (!seen.add(path.toLowerCase()) ||
          parts.any(
            (s) =>
                s.isEmpty ||
                s == '.' ||
                s == '..' ||
                s.endsWith('.') ||
                s.endsWith(' ') ||
                RegExp(r'[\\:\x00-\x1f\x7f]').hasMatch(s),
          )) {
        _invalid();
      }
      if (official) {
        if (parts.first != officialRoot) _invalid();
        final relative = parts.skip(1).join('/');
        if (!dir && requiredFiles.remove(relative)) {
          if (length == 0) _invalid();
          _files.add((
            name: relative,
            start: start,
            end: start + compressed,
            length: length,
            crc: _u32(at + 16),
            method: method,
          ));
        }
        at = next;
        continue;
      }
      for (var j = 0; j < parts.length; j++) {
        if (!modelFamilies.values.any(
          (families) => families.contains(parts[j]),
        )) {
          continue;
        }
        final prefix = parts.take(j + 1).join('/');
        if (!modelFamilies[engine]!.contains(parts[j]) ||
            (folder != null && prefix != folder)) {
          throw EnhancementIssue.family;
        }
        folder = prefix;
      }
      if (!dir) {
        final leaf = parts.last;
        if (folder == null ||
            parts.take(parts.length - 1).join('/') != folder) {
          throw EnhancementIssue.family;
        }
        if (length == 0 ||
            !RegExp(r'^[a-zA-Z0-9_.+-]+\.(bin|param)$').hasMatch(leaf) ||
            RegExp(
              r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])\.',
              caseSensitive: false,
            ).hasMatch(leaf)) {
          _invalid();
        }
        _files.add((
          name: leaf,
          start: start,
          end: start + compressed,
          length: length,
          crc: _u32(at + 16),
          method: method,
        ));
      }
      at = next;
    }
    if (official) {
      if (at != end || requiredFiles.isNotEmpty) _invalid();
      family = _cunet;
      return;
    }
    if (at != end || _files.isEmpty || folder == null) _invalid();
    family = folder.split('/').last;
  }

  final Uint8List bytes;
  final ByteData data;
  late final String family;
  final _files =
      <({String name, int start, int end, int length, int crc, int method})>[];
  int _u16(int offset) => data.getUint16(offset, Endian.little);
  int _u32(int offset) => data.getUint32(offset, Endian.little);
  Never _invalid() =>
      throw const FormatException('Invalid or oversized model ZIP');

  static Set<String> _realStems(String family) {
    final presets = switch (family) {
      'models-se' => ComicPreset.values,
      'models-pro' => [ComicPreset.mangaLine, ComicPreset.colorWebtoon],
      'models-nose' => [ComicPreset.mangaLine],
      _ => const <ComicPreset>[],
    };
    return {
      for (final preset in presets)
        for (final extension in ['param', 'bin'])
          modelWeight('realcugan', family, preset).stem + '.' + extension,
    };
  }

  void extract(Directory folder) {
    folder.createSync();
    for (final entry in _files) {
      final file = File(p.joinAll([folder.path, ...entry.name.split('/')]));
      file.parent.createSync();
      final out = file.openSync(mode: FileMode.write);
      try {
        final sink = _WeightSink(out, entry.length);
        final input = entry.method == 8
            ? ZLibDecoder(raw: true).startChunkedConversion(sink)
            : sink;
        for (var i = entry.start; i < entry.end; i += 4096) {
          input.add(
            Uint8List.sublistView(bytes, i, (i + 4096).clamp(i, entry.end)),
          );
        }
        input.close();
        if (sink.written != entry.length || sink.crc != entry.crc) _invalid();
      } finally {
        out.closeSync();
      }
    }
  }
}

class _WeightSink implements Sink<List<int>> {
  _WeightSink(this.file, this.expected);
  final RandomAccessFile file;
  final int expected;
  int written = 0;
  int crc = 0;
  @override
  void add(List<int> data) {
    written += data.length;
    if (written > expected) {
      throw const FormatException('Inflated model exceeds size');
    }
    crc = getCrc32(data, crc);
    file.writeFromSync(data);
  }

  @override
  void close() {}
}
