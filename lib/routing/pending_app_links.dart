import 'dart:async';
import 'dart:collection';

/// 解锁且导航就绪后按接收顺序处理外部导航。
/// 返回 false 的事件保留到下一次就绪通知。
class PendingAppLinks {
  PendingAppLinks(this.open, this.onError);

  final FutureOr<bool> Function(Uri) open;
  final void Function(Object, StackTrace) onError;
  final _pending = Queue<FutureOr<bool> Function()>();
  bool _ready = false;
  bool _unlocked = true;
  bool _opening = false;
  int _readinessVersion = 0;

  void add(Uri uri) => enqueue(() => open(uri));

  void enqueue(FutureOr<bool> Function() action) {
    _pending.add(action);
    unawaited(_drain());
  }

  void setReady(bool ready) {
    _ready = ready;
    _readinessVersion++;
    if (ready) unawaited(_drain());
  }

  void setUnlocked(bool unlocked) {
    if (_unlocked == unlocked) return;
    _unlocked = unlocked;
    _readinessVersion++;
    if (unlocked) unawaited(_drain());
  }

  Future<void> _drain() async {
    if (_opening) return;
    _opening = true;
    try {
      while (_ready && _unlocked && _pending.isNotEmpty) {
        final readinessVersion = _readinessVersion;
        try {
          if (!await _pending.first()) {
            // 异步处理期间可能已重新挂载或解锁，保留较新的状态。
            if (readinessVersion == _readinessVersion) _ready = false;
            continue;
          }
        } catch (error, stack) {
          onError(error, stack);
        }
        _pending.removeFirst();
      }
    } finally {
      _opening = false;
    }
  }
}

/// 仅从已知图库路径中提取页码，其他链接的漫画 ID 和路径保持原样。
({Uri uri, int? page}) comicLinkTarget(Uri uri) {
  final parts = uri.pathSegments.toList();
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  final host = uri.host.toLowerCase();
  final knownPage =
      parts.isNotEmpty &&
      parts.first == 'g' &&
      ((host == 'nhentai.net' && parts.length == 3) ||
          ((host == 'e-hentai.org' || host == 'exhentai.org') &&
              parts.length == 4 &&
              parts[2].isNotEmpty));
  if (!knownPage) return (uri: uri, page: null);
  final id = int.tryParse(parts[1]);
  final page = int.tryParse(parts.last);
  if (id == null || id < 1 || page == null || page < 1) {
    return (uri: uri, page: null);
  }
  return (
    uri: uri.replace(pathSegments: [...parts.take(parts.length - 1), '']),
    page: page,
  );
}
