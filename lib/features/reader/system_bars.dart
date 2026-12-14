import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:venera_plus/foundation/log.dart';

import 'orientation.dart' show loadReaderAndroidSdkInt;

class ReaderSystemBarsNavigatorObserver extends NavigatorObserver {
  final _routes = <Route<dynamic>>[];

  PageRoute<dynamic>? get _topPage =>
      _routes.reversed.whereType<PageRoute<dynamic>>().firstOrNull;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.add(route);
    unawaited(
      ReaderSystemBarsController._updateOwner(deferShow: route is PageRoute),
    );
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _remove(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _remove(route);

  void _remove(Route<dynamic> route) {
    _routes.remove(route);
    unawaited(ReaderSystemBarsController._updateOwner());
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final index = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (index >= 0) {
      if (newRoute == null) {
        _routes.removeAt(index);
      } else {
        _routes[index] = newRoute;
      }
    } else if (newRoute != null) {
      _routes.add(newRoute);
    }
    unawaited(
      ReaderSystemBarsController._updateOwner(deferShow: newRoute is PageRoute),
    );
  }
}

class ReaderSystemBarsController {
  ReaderSystemBarsController({
    required this.shouldHide,
    Future<int?> Function() readSdkInt = loadReaderAndroidSdkInt,
  }) : _readSdkInt = readSdkInt;

  final bool Function() shouldHide;
  final Future<int?> Function() _readSdkInt;

  static const _channel = MethodChannel('venera/method_channel');
  static final _readers = <ReaderSystemBarsController>[];
  static ReaderSystemBarsController? _owner;
  static Future<void>? _pending;
  static Object? _deferredShow;
  static bool _flutterImmersiveOnAndroid = false;

  final _useAndroidChannel = defaultTargetPlatform == TargetPlatform.android;
  final _pageRoutes = <PageRoute<dynamic>>[];
  bool? _requestedHidden;
  bool _foreground = true;
  bool _imeVisible = false;
  Timer? _imeDeadline;
  Timer? _imeRestore;

  Future<void> attach(ModalRoute<dynamic>? route) {
    _pageRoutes.clear();
    // 内层阅读器同时受自身路由和外层整页路由（如应用锁）覆盖。
    for (var page = route; page != null;) {
      if (page is PageRoute<dynamic>) _pageRoutes.add(page);
      final navigator = page.navigator;
      page = navigator == null ? null : ModalRoute.of(navigator.context);
    }
    if (!_readers.contains(this)) _readers.add(this);
    return _updateOwner();
  }

  bool get _isVisible => _pageRoutes.every((page) {
    final navigator = page.navigator;
    if (navigator == null) return false;
    final observer = navigator.widget.observers
        .whereType<ReaderSystemBarsNavigatorObserver>()
        .firstOrNull;
    return observer == null || identical(observer._topPage, page);
  });

  static Future<void> _updateOwner({bool deferShow = false}) {
    final next = _readers.reversed
        .where((reader) => reader._isVisible)
        .firstOrNull;
    final previous = _owner;
    if (identical(previous, next)) return _pending ?? Future.value();
    previous?._cancelImeRestore();
    _owner = next;
    _deferredShow = null;
    if (next == null) {
      final reader = previous!;
      return deferShow
          ? reader._showSystemBarsAfterFrame()
          : reader._applyCurrentReader();
    }
    next._requestedHidden = null;
    return next.update();
  }

  Future<void> _showSystemBarsAfterFrame() {
    final confirmation = _deferredShow = Object();
    final binding = WidgetsBinding.instance;
    // 新阅读器可能在同一帧构建时接管。
    binding.addPostFrameCallback((_) {
      if (identical(_deferredShow, confirmation)) {
        unawaited(_applyCurrentReader(showConfirmation: confirmation));
      }
    });
    binding.ensureVisualUpdate();
    return _pending ?? Future.value();
  }

  Future<void> update() {
    final hidden = shouldHide();
    if (!hidden) _cancelImeRestore();
    if (!identical(_owner, this) || _requestedHidden == hidden) {
      return _pending ?? Future.value();
    }
    _requestedHidden = hidden;
    if (hidden) _armImeRestore();
    return _applyCurrentReader();
  }

  void setForeground(bool foreground) {
    _foreground = foreground;
    if (!foreground) _cancelImeRestore();
  }

  bool get _canRestoreImmersive =>
      _useAndroidChannel &&
      identical(_owner, this) &&
      _foreground &&
      !_imeVisible &&
      shouldHide();

  void imeVisibilityChanged(bool visible) {
    if (_imeVisible == visible) return;
    _imeVisible = visible;
    _imeDeadline?.cancel();
    _imeDeadline = null;
    _cancelImeRestore();
    if (visible || !_useAndroidChannel) return;
    // 保留收键盘时的截止点，允许限制期内的新隐藏意图沿用这一截止点。
    late final Timer deadline;
    deadline = Timer(const Duration(seconds: 1), () {
      _imeDeadline = null;
      if (identical(_imeRestore, deadline)) {
        unawaited(_applyCurrentReader(imeRestore: deadline));
      }
    });
    _imeDeadline = deadline;
    _armImeRestore();
  }

  void _armImeRestore() {
    if (_imeDeadline case final deadline? when _canRestoreImmersive) {
      _imeRestore = deadline;
    }
  }

  void _cancelImeRestore() => _imeRestore = null;

  Future<void> dispose() {
    _imeDeadline?.cancel();
    _imeDeadline = null;
    _cancelImeRestore();
    _readers.remove(this);
    return _updateOwner();
  }

  Future<void> _applyCurrentReader({
    Timer? imeRestore,
    Object? showConfirmation,
  }) {
    final previous = _pending;
    final request =
        () async {
          await previous;
          if (!identical(_deferredShow, showConfirmation)) return;
          _deferredShow = null;
          if (imeRestore != null) {
            if (!identical(_imeRestore, imeRestore)) return;
            _imeRestore = null;
            if (!_canRestoreImmersive) return;
          }
          // 等待上一条系统栏请求后，按此时的顶层阅读器状态应用。
          final reader = _owner;
          await (reader ?? this)._apply(reader?.shouldHide() ?? false);
        }().catchError((Object error, StackTrace stack) {
          Log.warning('Reader system bars', '$error\n$stack');
        });
    _pending = request;
    return request.whenComplete(() {
      if (identical(_pending, request)) _pending = null;
    });
  }

  Future<void> _apply(bool hidden) async {
    if (_useAndroidChannel) {
      try {
        await _channel.invokeMethod<void>('setReaderSystemBarsHidden', {
          'hidden': hidden,
        });
        // 原生显栏后也恢复 Flutter 的缓存，避免其在恢复前台时重新应用沉浸模式。
        if (hidden || !_flutterImmersiveOnAndroid) return;
      } on MissingPluginException {
        // 测试或原生通道缺失时沿用 Flutter 的系统栏控制。
      } on PlatformException catch (error) {
        Log.warning('Reader system bars', error.toString());
      }
    }
    if (!hidden && _useAndroidChannel && (await _readSdkInt() ?? 29) < 29) {
      // Flutter 的 edgeToEdge 从 API 29 起才会更新系统栏缓存。
      await SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.manual,
        overlays: SystemUiOverlay.values,
      );
    } else {
      await SystemChrome.setEnabledSystemUIMode(
        hidden ? SystemUiMode.immersive : SystemUiMode.edgeToEdge,
      );
    }
    if (_useAndroidChannel) _flutterImmersiveOnAndroid = hidden;
  }
}
