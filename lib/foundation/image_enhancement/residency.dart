import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, ValueListenable;
import 'package:flutter/scheduler.dart';

import 'backend.dart';

typedef AiIdentity = (EnhancementMode, String, String, int, ComicPreset);
typedef CachedAi = ({
  AiIdentity identity,
  String key,
  Dimensions size,
  bool requireOpaque,
});

/// Metadata belongs to one processed stream, never a URL or a page number.
/// It may survive source eviction without retaining the stream or its pixels.
class SourceFrame {
  ui.Size? sourceSize;
  CachedAi? cached;
  WeakReference<Uint8List>? input;
}

/// Provider keys in Flutter's cache may outlive the reader. A ticket never
/// retains the reader and cannot publish after its generation has ended.
class SourceTicket {
  SourceTicket(ReaderSources pool)
    : _pool = WeakReference(pool),
      _generation = pool.generation;
  final WeakReference<ReaderSources> _pool;
  final int _generation;
  bool _revoked = false;
  void revoke(Object key) {
    pool?._remove(key);
    _revoked = true;
  }

  ReaderSources? get pool {
    if (_revoked) return null;
    final value = _pool.target;
    return value != null && !value.closed && value.generation == _generation
        ? value
        : null;
  }
}

class ReaderSources {
  ReaderSources({this.maxBytes = 24 << 20, this.maxCount = 6});
  final int maxBytes;
  final int maxCount;
  int generation = 0;
  bool closed = false;
  final _data = <Object, Uint8List>{};
  final _frames = <Object, SourceFrame>{};
  SourceFrame? frameOf(Object key) => _frames[key];
  void Function()? onCapacity;
  void _remove(Object key) {
    _data.remove(key);
    _frames.remove(key);
  }

  Set<Object> visible = {};
  // ByteBuffer equality compares the backing storage, including typed views.
  final _pins = <ByteBuffer, int>{};
  Set<ByteBuffer> get _buffers => {
    ..._pins.keys,
    for (final value in _data.values) value.buffer,
  };
  int get count => _buffers.length;
  int get bytes => _buffers.fold<int>(0, (n, b) => n + b.lengthInBytes);
  int get pinnedCount => _pins.length;
  void Function(Object key)? onAvailable;
  SourceTicket get ticket => SourceTicket(this);

  // Read-only eligibility for retries. Probing a waiting page must not evict
  // another visible input while the viewport is still being collected.
  bool canPin(Uint8List value) {
    final mandatory = {..._pins.keys, value.buffer};
    return !closed &&
        mandatory.length <= maxCount &&
        mandatory.fold<int>(0, (n, b) => n + b.lengthInBytes) <= maxBytes;
  }

  bool _admit(
    Uint8List value, {
    bool protectVisible = false,
    bool standby = false,
  }) {
    // 阅读途中首次开启增强时需要当前原图。关闭时只保留小额压缩数据，
    // 不为预加载扩大预算，也不复制底层缓冲区。
    final budget = standby ? maxBytes.clamp(0, 4 << 20) : maxBytes;
    if (value.buffer.lengthInBytes > budget || !canPin(value)) return false;
    final buffer = value.buffer;
    while (!_buffers.contains(buffer) &&
        (count >= maxCount || bytes + buffer.lengthInBytes > budget)) {
      // 关闭增强时预加载只能占用余量，由实际显示的页面决定淘汰顺序。
      if (standby && protectVisible) return false;
      final candidates = _data.keys.where(
        (key) => !_pins.containsKey(_data[key]!.buffer),
      );
      final protected = {
        for (final key in visible)
          if (_data[key] != null) _data[key]!.buffer,
      };
      final victim =
          candidates
              .where((key) => !protected.contains(_data[key]!.buffer))
              .firstOrNull ??
          (protectVisible ? null : candidates.firstOrNull);
      if (victim == null) return false;
      final removed = _data[victim]!.buffer;
      _data.removeWhere((_, b) => b.buffer == removed);
      _frames.removeWhere((k, _) => !_data.containsKey(k));
    }
    return true;
  }

  bool put(
    Object key,
    Uint8List value, {
    bool speculative = false,
    bool standby = false,
    SourceFrame? frame,
  }) {
    final previous = _data[key];
    if (identical(previous, value) &&
        (frame == null || identical(frame, _frames[key]))) {
      if (standby && !speculative) read(key);
      return true;
    }
    _remove(key);
    final protectVisible = speculative;
    if (!_admit(value, protectVisible: protectVisible, standby: standby)) {
      return false;
    }
    // Aliases cost no extra buffer, but must not grow the key map forever.
    if (_data.length >= maxCount) {
      if (standby && speculative) return false;
      final victim =
          _data.keys.where((k) => !visible.contains(k)).firstOrNull ??
          (protectVisible ? null : _data.keys.first);
      if (victim == null) return false;
      _remove(victim);
    }
    _data[key] = value;
    if (frame != null) _frames[key] = frame;
    onAvailable?.call(key);
    return true;
  }

  SourceLease? pin(Uint8List value) {
    if (!_admit(value)) return null;
    _pins.update(value.buffer, (n) => n + 1, ifAbsent: () => 1);
    return SourceLease._(this, value);
  }

  void _unpin(ByteBuffer buffer) {
    final refs = _pins[buffer]!;
    if (refs == 1) {
      _pins.remove(buffer);
      onCapacity?.call();
    } else {
      _pins[buffer] = refs - 1;
    }
  }

  Uint8List? read(Object key) {
    final value = _data.remove(key);
    if (value != null) _data[key] = value;
    return value;
  }

  void trim() {
    _data.removeWhere((key, _) => !visible.contains(key));
    _frames.removeWhere((key, _) => !_data.containsKey(key));
  }

  void clear() {
    generation++;
    _data.clear();
    _frames.clear();
    visible = {};
  }

  void dispose() {
    closed = true;
    onAvailable = null;
    onCapacity = null;
    clear();
  }
}

class SourceLease {
  SourceLease._(this._pool, this._bytes);
  final ReaderSources _pool;
  Uint8List? _bytes;
  Uint8List get bytes => _bytes!;
  void release() {
    final value = _bytes;
    if (value == null) return;
    _bytes = null;
    _pool._unpin(value.buffer);
  }
}

class _TextureOwner {
  _TextureOwner(this.key, this.entry, this.evict);
  final String key;
  final _Texture entry;
  final void Function() evict;
}

class _Texture {
  _Texture(this.size);
  final int size;
  final owners = <Object, _TextureOwner>{};
  late final Future<ui.Image> ready;
  ui.Image? image;
}

class ReaderTextures {
  ReaderTextures({this.budget, this.decoder});
  final int Function()? budget;
  final Future<ui.Image> Function(Uint8List)? decoder;
  int get maxBytes =>
      budget?.call() ??
      PaintingBinding.instance.imageCache.maximumSizeBytes ~/ 4;
  final _data = <String, _Texture>{};
  final _owners = <Object, _TextureOwner>{};
  Set<Object> visible = {};
  final hidden = <Object>{};
  int get bytes => _data.values.fold<int>(0, (n, t) => n + t.size);
  bool _closed = false;
  void Function()? onCapacity;
  bool fits(String key, Dimensions size) =>
      _data.containsKey(key) ||
      _data.values
                  .where((t) => !_reclaimable(t))
                  .fold<int>(0, (n, t) => n + t.size) +
              size.width * size.height * 4 <=
          maxBytes;

  static Future<ui.Image> _decode(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      return (await codec.getNextFrame()).image;
    } finally {
      codec.dispose();
    }
  }

  void _drop(String key) {
    final entry = _data.remove(key);
    if (entry == null) return;
    final previous = entry.owners.entries.toList();
    entry.owners.clear();
    entry.image?.dispose();
    for (final item in previous) {
      final binding = item.value;
      if (!identical(_owners[item.key], binding) ||
          !identical(binding.entry, entry)) {
        continue;
      }
      _owners.remove(item.key);
      hidden.remove(item.key);
      binding.evict();
    }
    onCapacity?.call();
  }

  void release(Object owner) {
    hidden.remove(owner);
    final binding = _owners.remove(owner);
    if (binding == null || !identical(_data[binding.key], binding.entry)) {
      return;
    }
    final entry = binding.entry;
    if (!identical(entry.owners[owner], binding)) return;
    entry.owners.remove(owner);
    if (entry.owners.isEmpty) _drop(binding.key);
  }

  bool _reclaimable(_Texture t) =>
      t.owners.keys.every((o) => !visible.contains(o) || hidden.contains(o));
  void trim({bool pressure = false}) {
    for (final key in _data.keys.toList()) {
      if ((pressure || bytes > maxBytes) && _reclaimable(_data[key]!)) {
        _drop(key);
      }
    }
    while (bytes > maxBytes && _data.isNotEmpty) {
      _drop(_data.keys.first);
    }
  }

  Future<ui.Image> acquire(
    String key,
    Uint8List data,
    Dimensions size,
    Object owner,
    void Function() evict, {
    bool protectVisible = false,
  }) async {
    if (_closed) throw EnhancementIssue.canceled;
    final cost = size.width * size.height * 4;
    if (cost > maxBytes || (protectVisible && !fits(key, size))) {
      throw EnhancementIssue.texture;
    }
    release(owner);
    if (!_data.containsKey(key)) {
      while (bytes + cost > maxBytes) {
        final victim = _data.keys.firstWhere(
          (id) => _reclaimable(_data[id]!),
          orElse: () => _data.keys.first,
        );
        _drop(victim);
      }
      final entry = _Texture(cost);
      _data[key] = entry;
      entry.ready = Future<ui.Image>.sync(() => (decoder ?? _decode)(data))
          .then((image) {
            if (!identical(_data[key], entry) ||
                image.width != size.width ||
                image.height != size.height ||
                cost > maxBytes) {
              image.dispose();
              throw EnhancementIssue.output;
            }
            entry.image = image;
            return image;
          });
    }
    final entry = _data[key]!;
    final binding = _TextureOwner(key, entry, evict);
    _owners[owner] = binding;
    entry.owners[owner] = binding;
    bool current() =>
        identical(_data[key], entry) &&
        identical(_owners[owner], binding) &&
        identical(entry.owners[owner], binding);
    try {
      final image = await entry.ready;
      if (!current()) {
        throw EnhancementIssue.canceled;
      }
      return image.clone();
    } catch (_) {
      if (current()) release(owner);
      rethrow;
    }
  }

  void dispose() {
    _closed = true;
    onCapacity = null;
    for (final key in _data.keys.toList()) {
      _drop(key);
    }
    visible = {};
  }
}

/// Defer cross-subtree updates until layout is complete. Rendering uses the
/// new value synchronously, and subsequent updates supersede queued events.
class FrameValue<T> extends ChangeNotifier implements ValueListenable<T> {
  FrameValue(this._value);
  T _value;
  int _revision = 0;
  bool _disposed = false;
  @override
  T get value => _value;
  set value(T next) {
    if (_disposed || next == _value) return;
    _value = next;
    final revision = ++_revision;
    final binding = SchedulerBinding.instance;
    if (binding.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      binding.addPostFrameCallback((_) {
        if (!_disposed && revision == _revision) notifyListeners();
      });
    } else {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
