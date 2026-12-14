import 'dart:async';

final class StaleThumbnailRequest extends StateError {
  StaleThumbnailRequest() : super('Thumbnail changed during loading');
}

final class ThumbnailCacheVersion {
  const ThumbnailCacheVersion._(this.number, this._update);

  static const _initial = ThumbnailCacheVersion._(0, null);
  static final _versions = <(String?, String), ThumbnailCacheVersion>{};
  static int _nextVersion = 0;

  static ThumbnailCacheVersion of(String url, String? sourceKey) =>
      _versions[(sourceKey, url)] ?? _initial;

  static String diskKey(String url, String? sourceKey, String? cid) =>
      '$url@$sourceKey${cid == null ? '' : '@$cid'}';

  final int number;
  final Completer<void>? _update;

  Future<void>? get pendingUpdate =>
      _update?.isCompleted == false ? _update!.future : null;

  bool isCurrent(String url, String? sourceKey) =>
      identical(this, of(url, sourceKey));

  void ensureCurrent(String url, String? sourceKey) {
    if (!isCurrent(url, sourceKey)) throw StaleThumbnailRequest();
  }
}

/// 在远端文件可能变化期间，阻止新版本从旧磁盘缓存读取。
final class ThumbnailCacheUpdate {
  ThumbnailCacheUpdate(this.sourceKey);

  final String sourceKey;
  final _finished = Completer<void>();
  late final _version = ThumbnailCacheVersion._(
    ++ThumbnailCacheVersion._nextVersion,
    _finished,
  );
  final _previous = <String, ThumbnailCacheVersion>{};

  Iterable<MapEntry<String, ThumbnailCacheVersion>> get previousVersions =>
      _previous.entries;

  void include(Iterable<String> paths) {
    for (final path in paths) {
      if (path.trim().isEmpty || _previous.containsKey(path)) continue;
      _previous[path] = ThumbnailCacheVersion.of(path, sourceKey);
      ThumbnailCacheVersion._versions[(sourceKey, path)] = _version;
    }
  }

  bool owns(String path) => _version.isCurrent(path, sourceKey);

  /// 远端确认未发生变更时，仅为仍由本次更新持有的路径恢复旧版本并解除等待。
  void rollback() {
    for (final entry in _previous.entries) {
      final path = entry.key;
      if (!owns(path)) continue;
      if (identical(entry.value, ThumbnailCacheVersion._initial)) {
        ThumbnailCacheVersion._versions.remove((sourceKey, path));
      } else {
        ThumbnailCacheVersion._versions[(sourceKey, path)] = entry.value;
      }
    }
    finish();
  }

  void finish() {
    if (!_finished.isCompleted) _finished.complete();
  }
}
