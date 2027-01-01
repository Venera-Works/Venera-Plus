import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/image_provider/base_image_provider.dart';

class AnimatedImage extends StatefulWidget {
  /// show animation when loading is complete.
  AnimatedImage({
    required ImageProvider image,
    super.key,
    double scale = 1.0,
    this.semanticLabel,
    this.excludeFromSemantics = false,
    this.width,
    this.height,
    this.color,
    this.opacity,
    this.colorBlendMode,
    this.fit,
    this.alignment = Alignment.center,
    this.repeat = ImageRepeat.noRepeat,
    this.centerSlice,
    this.matchTextDirection = false,
    this.gaplessPlayback = false,
    this.filterQuality = FilterQuality.medium,
    this.isAntiAlias = false,
    this.part,
    this.onError,
    this.onFirstFrame,
    Map<String, String>? headers,
    int? cacheWidth,
    int? cacheHeight,
  }) : image = cacheWidth == null && cacheHeight == null
           ? image
           : CancellableResizeImage(
               image,
               width: cacheWidth,
               height: cacheHeight,
             ),
       assert(cacheWidth == null || cacheWidth > 0),
       assert(cacheHeight == null || cacheHeight > 0);

  final ImageProvider image;

  final String? semanticLabel;

  final bool excludeFromSemantics;

  final double? width;

  final double? height;

  final bool gaplessPlayback;

  final bool matchTextDirection;

  final Rect? centerSlice;

  final ImageRepeat repeat;

  final AlignmentGeometry alignment;

  final BoxFit? fit;

  final BlendMode? colorBlendMode;

  final FilterQuality filterQuality;

  final Animation<double>? opacity;

  final Color? color;

  final bool isAntiAlias;

  final ImagePart? part;

  final Function? onError;

  /// 接收首帧，加载后才订阅则接收当前帧。仅供同步读取，图像由组件释放。
  final ValueChanged<ui.Image>? onFirstFrame;

  static void clear() => _AnimatedImageState.clear();

  @override
  State<AnimatedImage> createState() => _AnimatedImageState();
}

// Scroll-aware resolution can bind the completer after the widget detaches.
// Remember only the guard flag, never a widget listener or keep-alive handle.
class _GuardedImageStream extends ImageStream {
  bool _detached = false;

  void guardErrors() {
    if (_detached) return;
    _detached = true;
    completer?.addEphemeralErrorListener(_AnimatedImageState._onDetachedError);
  }

  @override
  void setCompleter(ImageStreamCompleter value) {
    if (_detached) {
      value.addEphemeralErrorListener(_AnimatedImageState._onDetachedError);
    }
    super.setCompleter(value);
  }
}

class _ScrollAwareProvider extends ScrollAwareImageProvider<Object> {
  const _ScrollAwareProvider({
    required super.context,
    required super.imageProvider,
  });

  @override
  ImageStream createStream(ImageConfiguration configuration) =>
      _GuardedImageStream();

  @override
  void resolveStreamForKey(
    ImageConfiguration configuration,
    ImageStream stream,
    Object key,
    ImageErrorListener handleError,
  ) {
    // ScrollAwareImageProvider re-enters this method after a deferred frame.
    // Skip stale work before even looking up the key in the image cache.
    if (stream is _GuardedImageStream &&
        stream._detached &&
        stream.completer == null) {
      return;
    }
    super.resolveStreamForKey(configuration, stream, key, handleError);
  }
}

class _AnimatedImageState extends State<AnimatedImage>
    with WidgetsBindingObserver {
  _GuardedImageStream? _imageStream;
  ImageInfo? _imageInfo;
  ImageChunkEvent? _loadingProgress;
  bool _isListeningToStream = false;
  late bool _invertColors;
  int? _frameNumber;
  bool _wasSynchronouslyLoaded = false;
  late DisposableBuildContext<State<AnimatedImage>> _scrollAwareContext;
  Object? _lastException;
  ImageStreamCompleterHandle? _completerHandle;

  static final Map<int, Size> _cache = {};

  static void clear() => _cache.clear();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollAwareContext = DisposableBuildContext<State<AnimatedImage>>(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopListeningToStream();
    _completerHandle?.dispose();
    _scrollAwareContext.dispose();
    _replaceImage(info: null);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    _updateInvertColors();
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    if (tickerEnabled || _imageInfo != null) _resolveImage();

    if (tickerEnabled) {
      _listenToStream();
    } else {
      _stopListeningToStream(keepStreamAlive: _imageInfo != null);
      if (_imageInfo == null) _imageStream = null;
    }

    super.didChangeDependencies();
  }

  @override
  void didUpdateWidget(AnimatedImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.image == oldWidget.image) {
      if (widget.onFirstFrame != null &&
          oldWidget.onFirstFrame == null &&
          _imageInfo != null &&
          _frameNumber != null) {
        widget.onFirstFrame!(_imageInfo!.image);
      }
      return;
    }
    if (TickerMode.valuesOf(context).enabled) {
      _resolveImage();
      return;
    }

    _stopListeningToStream();
    _completerHandle?.dispose();
    _completerHandle = null;
    _imageStream = null;
    _lastException = null;
    if (!widget.gaplessPlayback) {
      setState(() => _replaceImage(info: null));
    }
  }

  @override
  void didChangeAccessibilityFeatures() {
    super.didChangeAccessibilityFeatures();
    setState(() {
      _updateInvertColors();
    });
  }

  @override
  void reassemble() {
    if (TickerMode.valuesOf(context).enabled) {
      _resolveImage();
    }
    super.reassemble();
  }

  void _updateInvertColors() {
    _invertColors =
        MediaQuery.maybeInvertColorsOf(context) ??
        SemanticsBinding.instance.accessibilityFeatures.invertColors;
  }

  void _resolveImage() {
    final provider = _ScrollAwareProvider(
      context: _scrollAwareContext,
      imageProvider: widget.image,
    );
    final ImageStream newStream = provider.resolve(
      createLocalImageConfiguration(
        context,
        size: widget.width != null && widget.height != null
            ? Size(widget.width!, widget.height!)
            : null,
      ),
    );
    _updateSourceStream(newStream as _GuardedImageStream);
  }

  ImageStreamListener? _imageStreamListener;

  ImageStreamListener _getListener({bool recreateListener = false}) {
    if (_imageStreamListener == null || recreateListener) {
      _lastException = null;
      _imageStreamListener = ImageStreamListener(
        _handleImageFrame,
        onChunk: _handleImageChunk,
        onError: (Object error, StackTrace? stackTrace) {
          // 图片加错错误回调
          widget.onError?.call(error, stackTrace);
          setState(() {
            _lastException = error;
          });
        },
      );
    }
    return _imageStreamListener!;
  }

  void _handleImageFrame(ImageInfo imageInfo, bool synchronousCall) {
    setState(() {
      _replaceImage(info: imageInfo);
      _loadingProgress = null;
      _lastException = null;
      _frameNumber = _frameNumber == null ? 0 : _frameNumber! + 1;
      _wasSynchronouslyLoaded = _wasSynchronouslyLoaded | synchronousCall;
    });
    if (_frameNumber == 0) widget.onFirstFrame?.call(imageInfo.image);
  }

  void _handleImageChunk(ImageChunkEvent event) {
    setState(() {
      _loadingProgress = event;
      _lastException = null;
    });
  }

  void _replaceImage({required ImageInfo? info}) {
    final ImageInfo? oldImageInfo = _imageInfo;
    SchedulerBinding.instance.addPostFrameCallback(
      (_) => oldImageInfo?.dispose(),
    );
    _imageInfo = info;
  }

  // Updates _imageStream to newStream, and moves the stream listener
  // registration from the old stream to the new stream (if a listener was
  // registered).
  void _updateSourceStream(_GuardedImageStream newStream) {
    if (_imageStream?.key == newStream.key) {
      return;
    }

    if (_isListeningToStream) {
      _detachListener();
    } else {
      _completerHandle?.dispose();
      _completerHandle = null;
      if (!TickerMode.valuesOf(context).enabled) {
        newStream.guardErrors();
      }
    }

    setState(() {
      if (!widget.gaplessPlayback) _replaceImage(info: null);
      _lastException = null;
      _loadingProgress = null;
      _frameNumber = null;
      _wasSynchronouslyLoaded = false;
    });

    _imageStream = newStream;
    if (_isListeningToStream) {
      newStream.addListener(_getListener());
    }
  }

  void _listenToStream() {
    final stream = _imageStream;
    if (_isListeningToStream || stream == null) {
      return;
    }

    stream.addListener(_getListener());
    _completerHandle?.dispose();
    _completerHandle = null;

    _isListeningToStream = true;
  }

  /// Stops listening to the image stream, if this state object has attached a
  /// listener.
  ///
  /// If the listener from this state is the last listener on the stream, the
  /// stream will be disposed. To keep the stream alive, set `keepStreamAlive`
  /// to true, which create [ImageStreamCompleterHandle] to keep the completer
  /// alive and is compatible with the [TickerMode] being off.
  void _stopListeningToStream({bool keepStreamAlive = false}) {
    final stream = _imageStream;
    if (!_isListeningToStream || stream == null) {
      return;
    }

    if (keepStreamAlive) {
      _completerHandle ??= stream.completer?.keepAlive();
    }

    _detachListener();
    _isListeningToStream = false;
  }

  // A cache or another consumer may keep the pending stream alive. Do not
  // retain this State or suppress errors for listeners still on screen.
  static void _onDetachedError(Object error, StackTrace? stackTrace) {}

  void _detachListener() {
    final stream = _imageStream!;
    stream.guardErrors();
    stream.removeListener(_getListener());
  }

  @override
  Widget build(BuildContext context) {
    Widget result;

    if (_imageInfo != null) {
      if (widget.part != null) {
        result = CustomPaint(
          isComplex: true,
          painter: ImagePainter(
            image: _imageInfo!.image,
            part: widget.part!,
            fit: widget.fit ?? BoxFit.cover,
          ),
          child: SizedBox(width: widget.width, height: widget.height),
        );
      } else {
        result = RawImage(
          image: _imageInfo?.image,
          width: widget.width,
          height: widget.height,
          debugImageLabel: _imageInfo?.debugLabel,
          scale: _imageInfo?.scale ?? 1.0,
          color: widget.color,
          opacity: widget.opacity,
          colorBlendMode: widget.colorBlendMode,
          fit: widget.fit ?? BoxFit.cover,
          alignment: widget.alignment,
          repeat: widget.repeat,
          centerSlice: widget.centerSlice,
          matchTextDirection: widget.matchTextDirection,
          invertColors: _invertColors,
          isAntiAlias: widget.isAntiAlias,
          filterQuality: widget.filterQuality,
        );
      }
    } else if (_lastException != null) {
      result = const Center(child: Icon(Icons.error));

      if (!widget.excludeFromSemantics) {
        result = Semantics(
          container: widget.semanticLabel != null,
          image: true,
          label: widget.semanticLabel ?? '',
          child: result,
        );
      }
    } else {
      result = const Center();
    }

    return AnimatedSwitcher(
      duration: AnimationPolicy.durationOf(
        context,
        const Duration(milliseconds: 200),
      ),
      child: result,
    );
  }

  @override
  void debugFillProperties(DiagnosticPropertiesBuilder description) {
    super.debugFillProperties(description);
    description.add(DiagnosticsProperty<ImageStream>('stream', _imageStream));
    description.add(DiagnosticsProperty<ImageInfo>('pixels', _imageInfo));
    description.add(
      DiagnosticsProperty<ImageChunkEvent>('loadingProgress', _loadingProgress),
    );
    description.add(DiagnosticsProperty<int>('frameNumber', _frameNumber));
    description.add(
      DiagnosticsProperty<bool>(
        'wasSynchronouslyLoaded',
        _wasSynchronouslyLoaded,
      ),
    );
  }
}

class ImagePart {
  final double? x1;
  final double? y1;
  final double? x2;
  final double? y2;

  const ImagePart({this.x1, this.y1, this.x2, this.y2});
}

class ImagePainter extends CustomPainter {
  final ui.Image image;

  final ImagePart part;

  final BoxFit fit;

  /// Render a part of the image.
  const ImagePainter({
    required this.image,
    this.part = const ImagePart(),
    this.fit = BoxFit.cover,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final Rect src = Rect.fromPoints(
      Offset(part.x1 ?? 0, part.y1 ?? 0),
      Offset(
        part.x2 ?? image.width.toDouble(),
        part.y2 ?? image.height.toDouble(),
      ),
    );
    var fitted = applyBoxFit(
      fit,
      Size(src.width, src.height),
      size,
    ).destination;
    var dst = Alignment.center.inscribe(fitted, Offset.zero & size);
    canvas.drawImageRect(image, src, dst, Paint());
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) {
    return oldDelegate is! ImagePainter ||
        oldDelegate.image != image ||
        oldDelegate.part.x1 != part.x1 ||
        oldDelegate.part.y1 != part.y1 ||
        oldDelegate.part.x2 != part.x2 ||
        oldDelegate.part.y2 != part.y2;
  }
}
