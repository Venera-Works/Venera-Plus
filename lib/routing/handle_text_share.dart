import 'dart:async';

import 'package:flutter/services.dart';
import 'package:venera_plus/features/search/search.dart';
import 'package:venera_plus/foundation/log.dart';

import 'app_links.dart';

StreamSubscription<dynamic>? _subscription;

void handleTextShare() {
  _subscription ??= const EventChannel('venera/text_share')
      .receiveBroadcastStream()
      .listen(
        (event) {
          if (event is String) {
            queueExternalPage(() => AggregatedSearchPage(keyword: event));
          }
        },
        onError: (Object error, StackTrace stack) =>
            Log.error('Text share', error, stack),
      );
}
