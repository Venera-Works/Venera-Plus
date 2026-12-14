import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:venera_plus/foundation/log.dart';

class ReaderSystemBarsController {
  static const _channel = MethodChannel('venera/method_channel');
  static final _activeReaders = <ReaderSystemBarsController>[];
  static Future<void>? _pending;

  final _useAndroidChannel = defaultTargetPlatform == TargetPlatform.android;
  bool _hidden = false;

  Future<void> enter({required bool hidden}) {
    _hidden = hidden;
    _activeReaders.add(this);
    return _applyCurrentReader();
  }

  Future<void> setHidden(bool hidden) {
    if (_hidden == hidden) return _pending ?? Future.value();
    _hidden = hidden;
    return identical(_activeReaders.lastOrNull, this)
        ? _applyCurrentReader()
        : _pending ?? Future.value();
  }

  Future<void> dispose() {
    final wasActive = identical(_activeReaders.lastOrNull, this);
    _activeReaders.remove(this);
    return wasActive ? _applyCurrentReader() : _pending ?? Future.value();
  }

  Future<void> _applyCurrentReader() {
    final previous = _pending;
    final request =
        () async {
          await previous;
          // 等待上一条系统栏请求后，按此时的顶层阅读器状态应用。
          final reader = _activeReaders.lastOrNull;
          await (reader ?? this)._apply(reader?._hidden ?? false);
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
        return;
      } on MissingPluginException {
        // 测试或原生通道缺失时沿用 Flutter 的系统栏控制。
      } on PlatformException catch (error) {
        Log.warning('Reader system bars', error.toString());
      }
    }
    await SystemChrome.setEnabledSystemUIMode(
      hidden ? SystemUiMode.immersive : SystemUiMode.edgeToEdge,
    );
  }
}
