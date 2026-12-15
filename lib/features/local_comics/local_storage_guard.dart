import 'dart:async';

class LocalComicStorageBusy implements Exception {
  const LocalComicStorageBusy(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Keeps background PDF writes out of storage migration and library recovery.
/// Normal reading remains available throughout these operations.
class LocalComicStorageGuard {
  static final instance = LocalComicStorageGuard();

  int _imports = 0;
  Completer<void>? _exclusive;
  // 数据库已切换而路径或下载队列尚未发布时，持久阻止导入和各类下载启动。
  bool publicationPending = false;
  bool get isExclusive => _exclusive != null || publicationPending;

  void requirePublished() {
    if (publicationPending) {
      throw const LocalComicStorageBusy(
        'Finish the storage switch or restore the old folder in Storage settings before writing.',
      );
    }
  }

  Future<T> runImport<T>(Future<T> Function() action) async {
    while (_exclusive != null) {
      await _exclusive!.future;
    }
    requirePublished();
    _imports++;
    try {
      return await action();
    } finally {
      _imports--;
    }
  }

  Future<T> runExclusive<T>(
    Future<T> Function() action, {
    void Function()? onRelease,
    bool recoveringStorage = false,
  }) async {
    if (!recoveringStorage) requirePublished();
    if (_imports > 0) {
      throw const LocalComicStorageBusy(
        'Wait for PDF imports to finish or cancel them before changing the local library.',
      );
    }
    if (_exclusive != null) {
      throw const LocalComicStorageBusy(
        'Local comic storage is busy. Try again later.',
      );
    }
    final done = _exclusive = Completer<void>();
    try {
      return await action();
    } finally {
      _exclusive = null;
      done.complete();
      onRelease?.call();
    }
  }
}
