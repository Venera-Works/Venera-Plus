import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, ValueListenable;
import 'package:flutter/scheduler.dart';

import 'backend.dart';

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
    pool?._data.remove(key);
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
  SourceTicket get ticket => SourceTicket(this);

  bool _admit(Uint8List value) {
    final buffer = value.buffer;
    if (closed || maxCount < 1 || buffer.lengthInBytes > maxBytes) return false;
    final mandatory = {..._pins.keys, buffer};
    if (mandatory.length > maxCount ||
        mandatory.fold<int>(0, (n, b) => n + b.lengthInBytes) > maxBytes) {
      return false;
    }
    while (!_buffers.contains(buffer) &&
        (count >= maxCount || bytes + buffer.lengthInBytes > maxBytes)) {
      final candidates = _data.keys.where(
        (key) => !_pins.containsKey(_data[key]!.buffer),
      );
      final victim =
          candidates.where((key) => !visible.contains(key)).firstOrNull ??
          candidates.firstOrNull;
      if (victim == null) return false;
      final removed = _data[victim]!.buffer;
      _data.removeWhere((_, b) => b.buffer == removed);
    }
    return true;
  }

  bool put(Object key, Uint8List value) {
    _data.remove(key);
    if (!_admit(value)) return false;
    // Aliases cost no extra buffer, but must not grow the key map forever.
    if (_data.length >= maxCount) {
      final victim =
          _data.keys.where((k) => !visible.contains(k)).firstOrNull ??
          _data.keys.first;
      _data.remove(victim);
    }
    _data[key] = value;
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
    } else {
      _pins[buffer] = refs - 1;
    }
  }

  Uint8List? read(Object key) {
    final value = _data.remove(key);
    if (value != null) _data[key] = value;
    return value;
  }

  void trim() => _data.removeWhere((key, _) => !visible.contains(key));
  void clear() {
    generation++;
    _data.clear();
    visible = {};
  }

  void dispose() {
    closed = true;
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
    void Function() evict,
  ) async {
    if (_closed) throw EnhancementIssue.canceled;
    final cost = size.width * size.height * 4;
    if (cost > maxBytes) throw EnhancementIssue.texture;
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
