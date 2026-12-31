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

/// A shared, bounded local check before an Android 115 operation can start.
/// It never issues a remote probe, refreshes a token or retries a submitted RPC.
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

  /// A scheduled operation may have spent time checking local credentials.
  /// If its route disappeared, do not sleep inside a reserved scheduler slot.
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
      } catch (_) {
        signal = _Signal.unknown;
        stable = 0;
      }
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
