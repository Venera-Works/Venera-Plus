import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class VolumeListener {
  static const channel = EventChannel('venera/volume');

  void Function()? onUp;

  void Function()? onDown;

  void Function()? onBack;

  final bool longPressUpBack;

  VolumeListener({
    this.onUp,
    this.onDown,
    this.onBack,
    this.longPressUpBack = false,
  });

  StreamSubscription<dynamic>? stream;

  void listen() {
    stream ??= channel
        .receiveBroadcastStream(
          longPressUpBack ? const {'longPressUpBack': true} : null,
        )
        .listen(
          onEvent,
          onError: (Object error) {
            debugPrint('Volume key listener failed: $error');
          },
        );
  }

  void onEvent(dynamic event) {
    if (event == 1) {
      onUp?.call();
    } else if (event == 2) {
      onDown?.call();
    } else if (event == 3 && longPressUpBack) {
      onBack?.call();
    }
  }

  Future<void> cancel() async {
    final previous = stream;
    stream = null;
    await previous?.cancel();
  }
}
