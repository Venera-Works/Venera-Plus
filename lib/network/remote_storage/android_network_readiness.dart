import 'dart:async';

import 'package:flutter/services.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'remote_file_store.dart';

enum _Signal {
  validated,
  routed,
  offline,
  portal,
  suspended,
  unverified,
  unknown,
}

/// Android 的 115 请求共享限时本地检查，不发起探测或重放请求。
class AndroidNetworkReadiness {
  AndroidNetworkReadiness({
    MethodChannel channel = const MethodChannel('venera/openlist'),
    this.budget = const Duration(seconds: 4),
  }) : _channel = channel;

  final MethodChannel _channel;
  final Duration budget;
  Future<void>? _waiting;

  Future<void> wait() => _waiting ??= _check(wait: true).whenComplete(() {
    _waiting = null;
  });

  /// 已占用调度槽时只复查一次，避免等待期间阻塞其他请求。
  Future<void> checkNow() => _check(wait: false);

  Future<void> _check({required bool wait}) async {
    final timer = Stopwatch()..start();
    var signal = _Signal.unknown;
    var stable = 0;
    do {
      try {
        final remaining = budget - timer.elapsed;
        if (remaining <= Duration.zero) break;
        final state = await _channel
            .invokeMapMethod<String, dynamic>('networkState')
            .timeout(
              remaining < const Duration(milliseconds: 500)
                  ? remaining
                  : const Duration(milliseconds: 500),
            );
        signal =
            _Signal.values
                .where((s) => s.name == state?['signal'])
                .firstOrNull ??
            _Signal.unknown;
        stable = state?['stableMs'] is int ? state!['stableMs'] as int : 0;
      } on PlatformException {
        return;
      } on MissingPluginException {
        return;
      } on TimeoutException {
        return;
      }
      // 系统无法提供状态时沿用原有请求逻辑，明确未就绪时才等待。
      if (signal == _Signal.unknown) return;
      final ready =
          signal == _Signal.validated && stable >= 350 ||
          signal == _Signal.routed && stable >= 2500;
      if (ready) {
        return;
      }
      final remaining = budget - timer.elapsed;
      if (!wait || remaining <= Duration.zero) break;
      await Future<void>.delayed(
        remaining < const Duration(milliseconds: 200)
            ? remaining
            : const Duration(milliseconds: 200),
      );
    } while (timer.elapsed < budget);
    throw RemoteStorageException(
      'Waiting for network'.tl,
      code: 'network_unavailable',
      structured: true,
    );
  }
}
