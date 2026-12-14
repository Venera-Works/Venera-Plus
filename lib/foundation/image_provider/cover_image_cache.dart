import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

const _coverCacheWidths = <int>[320, 480, 640];

int comicCoverCacheWidth(double devicePixelRatio) {
  const maxCoverWidth = 160.0;
  final physicalWidth = maxCoverWidth * devicePixelRatio;
  return _coverCacheWidths.firstWhere(
    (width) => width >= physicalWidth,
    orElse: () => _coverCacheWidths.last,
  );
}

Future<void> evictComicCover(ImageProvider provider) async {
  final ImageCache cache;
  try {
    cache = PaintingBinding.instance.imageCache;
  } on FlutterError {
    // 无头运行没有待清理的图片缓存。
    return;
  }
  await Future.wait([
    provider.evict(cache: cache),
    for (final width in _coverCacheWidths)
      ResizeImage(provider, width: width).evict(cache: cache),
  ]);
}
