import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:typed_data';
import 'package:venera_plus/foundation/image_enhancement/residency.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/scheduler.dart';
import 'package:venera_plus/foundation/image_enhancement/models.dart';
import 'reader_page.dart';
import 'package:venera_plus/foundation/reader_diagnostics.dart';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:photo_view/photo_view.dart';
import 'package:venera_plus/features/reader/gesture.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/global_state.dart';
import 'package:venera_plus/foundation/image_provider/reader_image.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/features/reader/gallery_page_plan.dart';
import 'auto_reading.dart';

class _ComparisonClip extends CustomClipper<Rect> {
  const _ComparisonClip(this.content, this.fraction, this.original);
  final Rect content;
  final double fraction;
  final bool original;
  @override
  Rect getClip(Size size) {
    final x = content.left + content.width * fraction;
    return original
        ? Rect.fromLTRB(content.left, content.top, x, content.bottom)
        : Rect.fromLTRB(x, content.top, content.right, content.bottom);
  }

  @override
  bool shouldReclip(_ComparisonClip oldClipper) =>
      oldClipper.content != content ||
      oldClipper.fraction != fraction ||
      oldClipper.original != original;
}

class ComicImage extends StatefulWidget {
  /// Modified from flutter Image
  ComicImage({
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
    this.splitWideImage = false,
    this.splitWideImageInvert = false,
    this.wideImagePart,
    this.onImageSize,
    this.onSourceImageSize,
    Map<String, String>? headers,
    int? cacheWidth,
    int? cacheHeight,
    this.onInit,
    this.onDispose,
    this.onLoadSettled,
    this.onRetry,
    this.zoomController,
    this.showDimensions = false,
  }) : image = ResizeImage.resizeIfNeeded(cacheWidth, cacheHeight, image),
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

  final bool splitWideImage;

  final bool splitWideImageInvert;
  final GalleryImagePart? wideImagePart;

  final void Function(Size size)? onImageSize;
  final void Function(Size size)? onSourceImageSize;

  final void Function(State<ComicImage> state)? onInit;

  final void Function(State<ComicImage> state)? onDispose;

  /// 图片加载得到首帧或失败时调用。
  final VoidCallback? onLoadSettled;

  final VoidCallback? onRetry;

  final PhotoViewController? zoomController;
  final bool showDimensions;

  static void clear() => ComicImageState.clear();

  static Size? getCachedImageSize(ImageProvider provider) =>
      ComicImageState._cachedImageSize(provider);

  static Size? getCachedSourceImageSize(ImageProvider provider) =>
      ComicImageState._cachedImageSizes(provider)?.source;

  @visibleForTesting
  static const imageSizeCacheCapacity = 128;

  @visibleForTesting
  static void debugCacheImageSize(ImageProvider provider, Size size) =>
      ComicImageState._recordImageSize(provider, size);

  @override
  State<ComicImage> createState() => ComicImageState();
}

bool shouldSplitWideImage(Size imageSize) => imageSize.width > imageSize.height;

bool isHighResolutionPage(Size source) =>
    source.longestSide >= 1600 && source.width * source.height >= 1500000;

@visibleForTesting
Size splitWideImageDisplaySize(Size imageSize) {
  if (!shouldSplitWideImage(imageSize)) {
    return imageSize;
  }
  return Size(imageSize.width / 2, imageSize.height * 2);
}

@visibleForTesting
List<Rect> splitWideImageSourceRects(Size imageSize, {required bool invert}) {
  final halfWidth = imageSize.width / 2;
  final left = Rect.fromLTWH(0, 0, halfWidth, imageSize.height);
  final right = Rect.fromLTWH(
    imageSize.width - halfWidth,
    0,
    halfWidth,
    imageSize.height,
  );
  return invert ? [left, right] : [right, left];
}

@visibleForTesting
Rect wideImagePartSourceRect(Size imageSize, GalleryImagePart part) {
  final halfWidth = imageSize.width / 2;
  switch (part) {
    case GalleryImagePart.left:
      return Rect.fromLTWH(0, 0, halfWidth, imageSize.height);
    case GalleryImagePart.right:
      return Rect.fromLTWH(
        imageSize.width - halfWidth,
        0,
        halfWidth,
        imageSize.height,
      );
    case GalleryImagePart.full:
      return Rect.fromLTWH(0, 0, imageSize.width, imageSize.height);
  }
}

@visibleForTesting
Size wideImagePartDisplaySize(Size imageSize, GalleryImagePart? part) {
  if (part == null ||
      part == GalleryImagePart.full ||
      !shouldSplitWideImage(imageSize)) {
    return imageSize;
  }
  return Size(imageSize.width / 2, imageSize.height);
}

@visibleForTesting
bool shouldNotifyImageSize({
  required Size? lastReportedSize,
  required Object? lastReportedKey,
  required Size currentSize,
  required Object currentKey,
}) {
  return lastReportedKey != currentKey || lastReportedSize != currentSize;
}

typedef EnhancementSlot = ({
  int? chapter,
  String eid,
  int page,
  GalleryImagePart part,
});

class ComicImageState extends State<ComicImage> with WidgetsBindingObserver {
  ReaderDiagnosticSpan? _displaySpan;
  ImageStream? _imageStream;
  ImageInfo? _imageInfo;
  ImageChunkEvent? _loadingProgress;
  ImageChunkEvent? _pendingProgress;
  int? _pendingProgressFrameCallbackId;
  bool _isListeningToStream = false;
  late bool _invertColors;
  int? _frameNumber;
  bool _wasSynchronouslyLoaded = false;
  late DisposableBuildContext<State<ComicImage>> _scrollAwareContext;
  Object? _lastException;
  ImageStreamCompleterHandle? _completerHandle;
  Size? _lastReportedSize;
  Object? _lastReportedImageKey;
  Size? _layoutSize;
  Size? _sourceSize;
  ImageProvider? _resolvedImage;

  ReaderState? _reader;
  bool _active = true;
  bool get activeForEnhancement => mounted && _active;
  bool get hasSettledBase => _layoutSize != null && readyForAutoReading;
  EnhancementSlot? get slot {
    if (!activeForEnhancement) return null;
    final provider = widget.image;
    if (provider is! ReaderImageProvider) return null;
    return (
      chapter: provider.chapter,
      eid: provider.eid,
      page: provider.page,
      part: widget.wideImagePart ?? GalleryImagePart.full,
    );
  }

  ReaderImageProvider? _reloadedBase;
  ImageProvider get _baseImage => _reloadedBase ?? widget.image;

  Object get sourceIdentity {
    final provider = _baseImage;
    return provider is ReaderImageProvider ? provider.sourceIdentity : provider;
  }

  final _fallbackSources = ReaderSources();
  final _fallbackTextures = ReaderTextures();
  ReaderSources get _sources {
    final provider = widget.image;
    return _reader?.enhancementSources ??
        (provider is ReaderImageProvider
            ? provider.sourceTicket?.pool
            : null) ??
        _fallbackSources;
  }

  ReaderTextures get _textures =>
      _reader?.enhancementTextures ?? _fallbackTextures;
  SourceFrame? _frame;
  SourceFrame? get sourceFrame => _frame;
  Uint8List? get _processed {
    final frame = _sources.frameOf(sourceIdentity);
    if (frame != null && !identical(frame, _frame)) return null;
    return _sources.read(sourceIdentity);
  }

  bool _needsTexture = false;
  SourceLease? _preparing;

  bool get canRetrySource {
    final bytes = _processed ?? _frame?.input?.target;
    return bytes != null && _sources.canPin(bytes);
  }

  void _releasePreparing() {
    _preparing?.release();
    _preparing = null;
  }

  bool get canRestoreTexture {
    final cached = _frame?.cached;
    return _needsTexture &&
        cached != null &&
        _textures.fits(cached.key, cached.size);
  }

  void _claimVisibleSource() {
    if (_processed != null) {
      _sourceRejected = false;
      return;
    }
    final frame = _frame;
    final bytes = frame?.input?.target;
    _sourceRejected =
        bytes != null && !_sources.put(sourceIdentity, bytes, frame: frame);
  }

  void _reserveInput() {
    _claimVisibleSource();
    final bytes = _processed;
    if (bytes == null) return;
    _preparing = _sources.pin(bytes);
    _sourceRejected = _preparing == null;
  }

  void disableEnhancement() {
    _managedSource = false;
    _sourceRejected = false;
    _needsTexture = false;
  }

  void transferHalf() {
    final sub = _subscription;
    final frame = _frame;
    final identity = _pendingIdentity;
    final reader = _reader;
    if (reader == null ||
        sub == null ||
        frame == null ||
        identity == null ||
        widget.wideImagePart == null ||
        widget.wideImagePart == GalleryImagePart.full ||
        identity.$1 != EnhancementMode.ai2x) {
      return;
    }
    _subscription = null;
    sub.observeInference(null);
    reader.automaticEnhancement.offerHalf(frame, identity, sub);
  }

  AiIdentity? _pendingIdentity;
  EnhancementMode retryMode = EnhancementMode.crisp;
  ReaderImageProvider? _reloadProvider;
  ImageStream? _reloadStream;
  bool _sourceRejected = false;
  EnhancementIssue get _missingSource => _sourceRejected
      ? EnhancementIssue.sourceBudget
      : EnhancementIssue.unavailable;

  void _admitSource(ImageStreamCompleter? completer) {
    if (completer == null) return;
    _frame = ReaderImageProvider.frameOf(completer);
    final bytes = _frame!.input?.target;
    _sourceRejected =
        bytes != null &&
        !_sources.put(
          sourceIdentity,
          bytes,
          speculative: _reader != null,
          frame: _frame,
        );
  }

  ImageStreamListener? _reloadListener;
  bool _managedSource = false;
  SourceLease? _restoreLease;
  bool _passiveRestore = false;

  void _cancelReload() {
    final pending = _reloadProvider;
    _reloadProvider = null;
    if (pending != null && !identical(pending, _reloadedBase)) {
      pending.sourceTicket?.revoke(pending.sourceIdentity);
      // The codec can still fail between cancellation and its first frame.
      // This listener consumes just that error without keeping the load alive.
      _reloadStream?.completer?.addEphemeralErrorListener((_, _) {});
    }
    final listener = _reloadListener;
    final stream = _reloadStream;
    _reloadListener = null;
    _reloadStream = null;
    if (listener != null) stream?.removeListener(listener);
  }

  void _releaseRestore() {
    _restoreLease?.release();
    _restoreLease = null;
    _passiveRestore = false;
  }

  final inferring = FrameValue(false);
  final enhancementDeferred = FrameValue(false);

  bool get shouldDeferEnhancement {
    final source = _sourceSize;
    if (source == null ||
        !isHighResolutionPage(source) ||
        _reader?.enhancementOnDemand != true ||
        !activeForEnhancement ||
        !hasSettledBase) {
      return false;
    }
    final box = context.findRenderObject();
    if (box is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        box.size.isEmpty) {
      return false;
    }
    final part = widget.wideImagePart;
    final display = part != null && part != GalleryImagePart.full
        ? wideImagePartDisplaySize(source, part)
        : widget.splitWideImage
        ? splitWideImageDisplaySize(source)
        : source;
    // 使用完整绘制区域，不能把条漫当前可见的一小段或解码缩略图当作原图。
    // 视图变换已包含 PhotoView 的缩放，不再乘一次控制器倍率。
    final fitted = applyBoxFit(
      widget.fit ?? BoxFit.scaleDown,
      display,
      box.size,
    );
    final pixels =
        MatrixUtils.transformRect(
          box.getTransformTo(null),
          Offset.zero & fitted.destination,
        ).size *
        View.of(context).devicePixelRatio;
    return pixels.width <= fitted.source.width + 0.5 &&
        pixels.height <= fitted.source.height + 0.5;
  }

  final comparison = FrameValue<double?>(null);
  bool get showingAi =>
      _showEnhanced && enhancementStatus.value.mode == EnhancementMode.ai2x;
  bool get comparing => comparison.value != null;
  bool _holdingOriginal = false;
  bool get holdingOriginal => _holdingOriginal;

  // 暂看原图只改变绘制图层，保留当前滑块位置、增强纹理和缩放控制器。
  void holdOriginal(bool held) {
    if (!activeForEnhancement || _holdingOriginal == held || !showingAi) return;
    setState(() => _holdingOriginal = held);
  }

  void compareAt(double? fraction) {
    if (!activeForEnhancement || (fraction != null && !showingAi)) return;
    if (comparison.value == fraction) return;
    setState(() => comparison.value = fraction);
  }

  AiIdentity? _retainedIdentity;
  String? get enhancementEngine => _retainedIdentity?.$2;
  String? _retainedQuality;
  String? get enhancementQuality => _retainedQuality;
  ui.Image? _enhanced;
  EnhancementSubscription? _subscription;
  int _requestId = 0;
  final enhancementStatus =
      FrameValue<
        ({
          EnhancementMode mode,
          bool busy,
          EnhancementIssue? issue,
          int ms,
          bool cached,
          Dimensions? size,
        })
      >((
        mode: EnhancementMode.off,
        busy: false,
        issue: null,
        ms: 0,
        cached: false,
        size: null,
      ));

  bool get _showEnhanced =>
      _enhanced != null &&
      !enhancementStatus.value.busy &&
      enhancementStatus.value.mode != EnhancementMode.off;

  void _replaceEnhanced(ui.Image? next) {
    final old = _enhanced;
    _enhanced = next;
    if (next == null) _retainedQuality = null;
    if (old != null) {
      SchedulerBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
  }

  void _cancelEnhancement() {
    _requestId++;
    enhancementDeferred.value = false;
    _holdingOriginal = false;
    comparison.value = null;
    inferring.value = false;
    _cancelReload();
    _releasePreparing();
    _releaseRestore();
    _pendingIdentity = null;
    _subscription?.cancel();
    _subscription = null;
  }

  void resetEnhancement({bool restoreZoom = true}) {
    enhancementDeferred.value = false;
    if (_enhanced == null &&
        !_passiveRestore &&
        _subscription == null &&
        _reloadStream == null &&
        !enhancementStatus.value.busy &&
        enhancementStatus.value.mode == EnhancementMode.off &&
        enhancementStatus.value.issue == null) {
      return;
    }
    final restore =
        restoreZoom &&
        _baseImage is ReaderImageProvider &&
        _showEnhanced &&
        activeForEnhancement &&
        hasSettledBase;
    final source = _baseImage;
    _cancelEnhancement();
    _textures.release(this);
    _replaceEnhanced(null);
    _retainedIdentity = null;
    enhancementStatus.value = (
      mode: EnhancementMode.off,
      busy: false,
      issue: null,
      ms: 0,
      cached: false,
      size: null,
    );
    if (!activeForEnhancement) return;
    final revision = _requestId;
    if (restore) {
      _passiveRestore = true;
      final bytes = _processed;
      if (bytes != null) _restoreLease = _sources.pin(bytes);
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (revision != _requestId) return;
        if (!activeForEnhancement || source != _baseImage || !hasSettledBase) {
          _releaseRestore();
          return;
        }
        _scheduleDecodeUpgrade();
      });
      SchedulerBinding.instance.ensureVisualUpdate();
    }
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (activeForEnhancement && revision == _requestId) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  Future<void> reloadAndEnhance(
    ComicPreset preset,
    ImageEnhancementScheduler scheduler, {
    ImageEnhancerBackend? backend,
  }) async {
    final provider = widget.image;
    if (provider is! ReaderImageProvider ||
        enhancementStatus.value.busy ||
        !activeForEnhancement) {
      return;
    }
    if (!hasSettledBase) return;
    final mode = retryMode;
    resetEnhancement(restoreZoom: false);
    _cancelEnhancement();
    _managedSource = true;
    final revision = _requestId;
    final generation = scheduler.generation;
    _cancelDecodeRequest();
    enhancementStatus.value = (
      mode: mode,
      busy: true,
      issue: null,
      ms: 0,
      cached: false,
      size: null,
    );
    final next = _reloadProvider = provider.forReload(_sources.ticket);
    final stream = next.resolve(createLocalImageConfiguration(context));
    bool current() =>
        activeForEnhancement &&
        revision == _requestId &&
        generation == scheduler.generation &&
        identical(_reloadStream, stream);
    final listener = ImageStreamListener(
      (info, synchronous) {
        if (!current()) {
          info.dispose();
          return;
        }
        // Commit the new version only once the replacement has a usable frame.
        _reloadedBase = next;
        _sourceSize =
            ReaderImageProvider.sourceSizeOf(stream.completer) ??
            Size(info.image.width.toDouble(), info.image.height.toDouble());
        _recordImageSize(widget.image, _layoutSize!, _sourceSize!);
        _decodeScale = 1;
        _requestedDecodeScale = 1;
        _admitSource(stream.completer);
        _updateSourceStream(stream, image: next, keepImage: true);
        _cancelReload();
        info.dispose();
        _reader?.refreshEnhancementPages();
        scheduleMicrotask(() {
          if (activeForEnhancement &&
              revision == _requestId &&
              generation == scheduler.generation) {
            unawaited(enhance(mode, preset, scheduler, backend: backend));
          }
        });
      },
      onError: (Object error, StackTrace? stack) {
        if (!current()) return;
        _cancelReload();
        enhancementStatus.value = (
          mode: EnhancementMode.off,
          busy: false,
          issue: EnhancementIssue.reloadFailed,
          ms: 0,
          cached: false,
          size: null,
        );
        _reader?.offerEnhancementResult(this);
      },
    );
    _reloadStream = stream;
    _reloadListener = listener;
    stream.addListener(listener);
  }

  void compareOriginal() {
    _cancelEnhancement();
    if (_enhanced != null) {
      _textures.hidden.add(this);
    } else {
      _textures.release(this);
    }
    setState(() {
      enhancementStatus.value = (
        mode: EnhancementMode.off,
        busy: false,
        issue: null,
        ms: 0,
        cached: false,
        size: null,
      );
    });
    _scheduleDecodeUpgrade();
  }

  /// Keep one decoded comparison per mounted page. A/B toggles only change
  /// which handle is painted, never the provider, dimensions or controller.
  Future<void> enhance(
    EnhancementMode mode,
    ComicPreset preset,
    ImageEnhancementScheduler scheduler, {
    ImageEnhancerBackend? backend,
    bool automatic = false,
  }) async {
    if (mode == EnhancementMode.off) {
      compareOriginal();
      return;
    }
    if (!activeForEnhancement ||
        !readyForAutoReading ||
        _reloadStream != null) {
      return;
    }
    _cancelEnhancement();
    retryMode = mode;
    // Reserve before the first await. Siblings start in viewport order and
    // the scheduler pins the same buffer synchronously before we let go.
    if (_baseImage is ReaderImageProvider &&
        (automatic || !_managedSource || _sourceRejected || _reader != null)) {
      _reserveInput();
    }
    _managedSource = true;
    if (_enhanced == null) _textures.release(this);
    final id = _requestId;
    final previous = enhancementStatus.value;
    final wasEnhanced = _showEnhanced;
    final quality = mode == EnhancementMode.ai2x
        ? _reader?.automaticEnhancement.quality
        : null;
    final clock = Stopwatch()..start();
    final generation = scheduler.generation;
    final epoch = scheduler.cache.writeEpoch;
    bool current() =>
        activeForEnhancement &&
        id == _requestId &&
        scheduler.generation == generation;
    setState(() {
      enhancementStatus.value = (
        mode: mode,
        busy: true,
        issue: null,
        ms: 0,
        cached: false,
        size: null,
      );
    });
    try {
      final frame = _frame;
      final cached = mode == EnhancementMode.ai2x ? frame?.cached : null;
      if (!automatic &&
          (_reader == null ||
              backend != null ||
              mode != EnhancementMode.ai2x) &&
          cached == null &&
          _baseImage is ReaderImageProvider &&
          _processed == null &&
          (_enhanced == null || _retainedIdentity?.$1 != mode)) {
        throw _missingSource;
      }
      final ImageEnhancerBackend selected =
          backend ??
          (mode == EnhancementMode.crisp
              ? const CrispImageEnhancer()
              : _reader != null
              ? await _reader!.automaticEnhancement.resolve()
              : await EnhancementModels.local.resolve(preset));
      if (!current()) return;
      if (mode == EnhancementMode.ai2x &&
          selected is ExternalCliImageEnhancer) {
        _reader?.toolsResolved(this);
      }
      final identity = (
        mode,
        selected.engine,
        selected.modelId,
        mode.scale,
        preset,
      );
      if (_retainedIdentity == identity && _enhanced != null) {
        _retainedQuality = quality?.name;
        _textures.hidden.remove(this);
        _cancelDecodeRequest();
        setState(() {
          enhancementStatus.value = (
            mode: mode,
            busy: false,
            issue: null,
            ms: 0,
            cached: true,
            size: (width: _enhanced!.width, height: _enhanced!.height),
          );
        });
        return;
      }
      final provider = _baseImage;
      if (_preparing == null && _sourceRejected) _claimVisibleSource();
      final bytes =
          _preparing?.bytes ??
          _processed ??
          (provider is MemoryImage ? provider.bytes : null);
      final transferred = frame == null
          ? null
          : _reader?.automaticEnhancement.takeHalf(frame, identity);
      if (transferred == null &&
          bytes == null &&
          (cached == null || cached.identity != identity)) {
        throw _missingSource;
      }
      _textures.release(this);
      _retainedIdentity = null;
      _replaceEnhanced(null);
      _pendingIdentity = identity;
      _needsTexture = false;
      void phase(bool running) {
        if (current()) inferring.value = running;
      }

      final EnhancementSubscription sub;
      if (transferred != null) {
        sub = transferred..observeInference(phase);
      } else if (bytes == null) {
        final saved = cached!;
        sub = scheduler.restore(
          saved.key,
          saved.size,
          _textures.maxBytes,
          backend: selected is ExternalCliImageEnhancer ? selected : null,
          requireOpaque: saved.requireOpaque,
        );
      } else {
        sub = scheduler.request(
          bytes,
          mode,
          preset,
          selected,
          manual: !automatic,
          writeEpoch: epoch,
          textureBudget: _textures.maxBytes,
          onInference: phase,
        );
      }
      _subscription = sub;
      _releasePreparing();
      if (mode == EnhancementMode.ai2x) {
        _reader?.automaticEnhancement.foregroundSubscribed(sourceIdentity);
      }
      final result = await sub.result;
      if (!current()) return;
      if (result.cached && scheduler.cache.writeEpoch != epoch) {
        throw EnhancementIssue.unavailable;
      }
      _subscription = null;
      _pendingIdentity = null;
      inferring.value = false;
      if (result.bytes == null) {
        if (result.issue == EnhancementIssue.unavailable &&
            _sourceRejected &&
            frame?.input?.target != null) {
          throw EnhancementIssue.sourceBudget;
        }
        throw result.issue ?? EnhancementIssue.output;
      }
      if (mode == EnhancementMode.ai2x && frame != null) {
        frame.cached = (
          identity: identity,
          key: result.key!,
          size: result.dimensions!,
          requireOpaque: result.requireOpaque,
        );
      }
      final image = await _textures.acquire(
        result.key!,
        result.bytes!,
        result.dimensions!,
        this,
        () {
          if (!activeForEnhancement) return;
          final restore = showingAi;
          resetEnhancement();
          _needsTexture = restore;
        },
        protectVisible: automatic,
      );
      if (!current()) {
        image.dispose();
        return;
      }
      _cancelDecodeRequest();
      setState(() {
        _replaceEnhanced(image);
        _retainedIdentity = identity;
        _retainedQuality = quality?.name;
        enhancementStatus.value = (
          mode: mode,
          busy: false,
          issue: null,
          ms: result.elapsedMs,
          cached: result.cached,
          size: result.dimensions,
        );
      });
    } catch (error) {
      if (!current()) return;
      _subscription = null;
      _pendingIdentity = null;
      inferring.value = false;
      _needsTexture =
          error == EnhancementIssue.texture &&
          mode == EnhancementMode.ai2x &&
          _frame?.cached != null;
      if (wasEnhanced && _enhanced != null && error == _missingSource) {
        setState(() {
          enhancementStatus.value = (
            mode: previous.mode,
            busy: false,
            issue: _missingSource,
            ms: previous.ms,
            cached: previous.cached,
            size: previous.size,
          );
        });
        return;
      }
      _textures.release(this);
      _replaceEnhanced(null);
      setState(() {});
      enhancementStatus.value = (
        mode: EnhancementMode.off,
        busy: false,
        issue: error is EnhancementIssue ? error : EnhancementIssue.output,
        ms: clock.elapsedMilliseconds,
        cached: false,
        size: null,
      );
      _scheduleDecodeUpgrade();
    } finally {
      if (id == _requestId) _releasePreparing();
      if (current() && mode == EnhancementMode.ai2x) {
        _reader?.offerEnhancementResult(this);
      }
    }
  }

  void _notifyImageSizeIfNeeded() {
    final currentSize = _layoutSize;
    if (currentSize == null) return;
    if (shouldNotifyImageSize(
      lastReportedSize: _lastReportedSize,
      lastReportedKey: _lastReportedImageKey,
      currentSize: currentSize,
      currentKey: widget.image,
    )) {
      _lastReportedSize = currentSize;
      _lastReportedImageKey = widget.image;
      widget.onImageSize?.call(currentSize);
    }
  }

  bool get readyForAutoReading => _imageInfo != null && _lastException == null;

  AutoReadingImageState get autoReadingImageState => _lastException != null
      ? AutoReadingImageState.failed
      : readyForAutoReading
      ? AutoReadingImageState.ready
      : AutoReadingImageState.loading;

  Object get autoReadingIdentity => _resolvedImage ?? widget.image;

  Rect? get viewportBounds {
    if (!activeForEnhancement) return null;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return MatrixUtils.transformRect(
      box.getTransformTo(null),
      Offset.zero & box.size,
    );
  }

  bool get visibleInReader => visibleArea > 0;
  double get visibleArea {
    if (!activeForEnhancement) return 0;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return 0;
    Rect bounds(RenderBox b) =>
        MatrixUtils.transformRect(b.getTransformTo(null), Offset.zero & b.size);
    var visible = bounds(
      box,
    ).intersect(Offset.zero & MediaQuery.sizeOf(context));
    final viewport = _reader?.context.findRenderObject();
    if (viewport is RenderBox && viewport.attached && viewport.hasSize) {
      visible = visible.intersect(bounds(viewport));
    }
    final scroll = Scrollable.maybeOf(context)?.context.findRenderObject();
    if (scroll is RenderBox && scroll.attached && scroll.hasSize) {
      visible = visible.intersect(bounds(scroll));
    }
    return visible.width > 1 && visible.height > 1
        ? visible.width * visible.height
        : 0;
  }

  static final _cache = <ImageProvider, ({Size layout, Size source})>{};

  static ({Size layout, Size source})? _cachedImageSizes(
    ImageProvider provider,
  ) {
    final sizes = _cache.remove(provider);
    if (sizes != null) _cache[provider] = sizes;
    return sizes;
  }

  static Size? _cachedImageSize(ImageProvider provider) =>
      _cachedImageSizes(provider)?.layout;

  static void _recordImageSize(
    ImageProvider provider,
    Size size, [
    Size? source,
  ]) {
    _cache.remove(provider);
    _cache[provider] = (layout: size, source: source ?? size);
    if (_cache.length > ComicImage.imageSizeCacheCapacity) {
      _cache.remove(_cache.keys.first);
    }
  }

  StreamSubscription<PhotoViewControllerValue>? _zoomSubscription;
  Timer? _decodeTimer;
  ImageStream? _pendingDecodeStream;
  ImageStreamListener? _pendingDecodeListener;
  double _requestedDecodeScale = 1.0;
  double _decodeScale = 1.0;

  // A short pause coalesces pinch/double-tap/press zoom steps without waiting
  // for the gesture to finish. One in-flight decode keeps only the latest need.
  static const _decodeDelay = Duration(milliseconds: 80);

  double _getDecodeScale(PhotoViewControllerValue value) {
    final initial = widget.zoomController?.getInitialScale?.call();
    if (initial == null || initial <= 0) return 1.0;
    return ((value.scale ?? initial) / initial - 0.01).ceilToDouble().clamp(
      1.0,
      double.infinity,
    );
  }

  void _listenForZoom() {
    _cancelDecodeRequest();
    _zoomSubscription?.cancel();
    final controller = widget.zoomController;
    _requestedDecodeScale = 1.0;
    _decodeScale = 1.0;
    _zoomSubscription = controller?.outputStateStream.listen(_onZoom);
    // PhotoView initializes its scale in a microtask after mounting its child.
    Future.microtask(() {
      if (mounted &&
          controller != null &&
          widget.zoomController == controller) {
        _onZoom(controller.value);
      }
    });
  }

  void _onZoom(PhotoViewControllerValue value) {
    _reader?.refreshEnhancementPages(moving: true);
    if (_showEnhanced || _reloadStream != null) return;
    final scale = _getDecodeScale(value);
    if (scale == _requestedDecodeScale) return;
    if (!_managedSource && _passiveRestore) _releaseRestore();
    _requestedDecodeScale = scale;
    _queueDecodeRequest();
  }

  void _queueDecodeRequest() {
    if (_showEnhanced || _reloadStream != null) return;
    _decodeTimer?.cancel();
    _decodeTimer = null;
    final image = _baseImage;
    final sourceSize = _sourceSize;
    if (image is! ReaderImageProvider || sourceSize == null) {
      _releaseRestore();
      return;
    }
    final desired = image.withDecodeScale(_requestedDecodeScale, sourceSize);
    if (desired == _resolvedImage) {
      _decodeScale = _requestedDecodeScale;
      _releaseRestore();
      return;
    }
    if (desired == image) {
      _decodeScale = 1.0;
      _resolveImage(keepImage: true);
      return;
    }
    final controller = widget.zoomController;
    _decodeTimer = Timer(_decodeDelay, () {
      _decodeTimer = null;
      if (mounted &&
          _baseImage == image &&
          widget.zoomController == controller) {
        _applyDecodeRequest();
      }
    });
  }

  void _applyDecodeRequest() {
    if (_showEnhanced || _reloadStream != null) return;
    if (_pendingDecodeStream != null || _sourceSize == null) return;
    _decodeScale = _requestedDecodeScale;
    _resolveImage(keepImage: true);
  }

  void _watchDecode(ImageStream stream, ImageProvider image) {
    _pendingDecodeStream = stream;
    final listener = ImageStreamListener(
      (info, synchronousCall) {
        info.dispose();
        _finishDecode(stream, image);
      },
      onError: (Object error, StackTrace? stack) =>
          _finishDecode(stream, image),
    );
    _pendingDecodeListener = listener;
    stream.addListener(listener);
  }

  void _finishDecode(ImageStream stream, ImageProvider decodedImage) {
    if (_pendingDecodeStream != stream) return;
    stream.removeListener(_pendingDecodeListener!);
    _pendingDecodeStream = null;
    _pendingDecodeListener = null;
    final image = _baseImage;
    final controller = widget.zoomController;
    Future.microtask(() {
      if (!mounted ||
          _baseImage != image ||
          widget.zoomController != controller ||
          _decodeTimer != null) {
        return;
      }
      final sourceSize = _sourceSize;
      if (image is ReaderImageProvider &&
          sourceSize != null &&
          image.withDecodeScale(_requestedDecodeScale, sourceSize) !=
              decodedImage) {
        _applyDecodeRequest();
      }
    });
  }

  void _cancelDecodeRequest() {
    _decodeTimer?.cancel();
    _decodeTimer = null;
    final stream = _pendingDecodeStream;
    final listener = _pendingDecodeListener;
    _pendingDecodeStream = null;
    _pendingDecodeListener = null;
    if (listener != null) stream?.removeListener(listener);
  }

  void _scheduleDecodeUpgrade() {
    final image = _baseImage;
    final controller = widget.zoomController;
    final stream = _imageStream;
    if (image is! ReaderImageProvider || _sourceSize == null) {
      _releaseRestore();
      return;
    }
    final revision = _requestId;
    Future.microtask(() {
      if (revision != _requestId) return;
      if (!mounted ||
          _baseImage != image ||
          widget.zoomController != controller ||
          _imageStream != stream) {
        _releaseRestore();
        return;
      }
      if (controller != null) {
        _requestedDecodeScale = _getDecodeScale(controller.value);
      }
      _queueDecodeRequest();
    });
  }

  static void clear() => _cache.clear();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollAwareContext = DisposableBuildContext<State<ComicImage>>(this);
    _listenForZoom();
    _reader = context.findAncestorStateOfType<ReaderState>();
    _reader?.enhancementPages.add(this);
    _reader?.refreshEnhancementPages();
    widget.onInit?.call(this);
  }

  @override
  void deactivate() {
    transferHalf();
    _active = false;
    _reader?.detachEnhancementPage(this);
    resetEnhancement();
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _active = true;
    _reader = context.findAncestorStateOfType<ReaderState>();
    _reader?.enhancementPages.add(this);
    _reader?.refreshEnhancementPages();
  }

  @override
  void dispose() {
    _displaySpan?.finish(success: false);
    _cancelEnhancement();
    _replaceEnhanced(null);
    _textures.release(this);
    _fallbackSources.dispose();
    _fallbackTextures.dispose();
    comparison.dispose();
    enhancementDeferred.dispose();
    inferring.dispose();
    enhancementStatus.dispose();
    assert(_imageStream != null);
    WidgetsBinding.instance.removeObserver(this);
    _cancelDecodeRequest();
    _cancelPendingProgress();
    _zoomSubscription?.cancel();
    _stopListeningToStream();
    _completerHandle?.dispose();
    _scrollAwareContext.dispose();
    _replaceImage(info: null);
    _lastReportedSize = null;
    _lastReportedImageKey = null;
    widget.onDispose?.call(this);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    _updateInvertColors();
    _resolveImage();

    if (TickerMode.valuesOf(context).enabled) {
      _listenToStream();
    } else {
      _stopListeningToStream(keepStreamAlive: true);
    }

    super.didChangeDependencies();
  }

  @override
  void didUpdateWidget(ComicImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldProvider = oldWidget.image;
    final newProvider = widget.image;
    final changedSource =
        oldProvider is ReaderImageProvider &&
        newProvider is ReaderImageProvider &&
        oldProvider.sourceIdentity != newProvider.sourceIdentity;
    if (widget.image != oldWidget.image || changedSource) {
      _reloadedBase = null;
      _frame =
          changedSource &&
              widget.image == oldWidget.image &&
              _imageStream?.completer != null
          ? ReaderImageProvider.frameOf(_imageStream!.completer!)
          : null;
      _needsTexture = false;
      _managedSource = false;
      _sourceRejected = false;
      _releaseRestore();
    }
    if (widget.image != oldWidget.image ||
        changedSource ||
        widget.wideImagePart != oldWidget.wideImagePart) {
      if (!changedSource && widget.image == oldWidget.image) transferHalf();
      resetEnhancement(restoreZoom: false);
      _reader?.refreshEnhancementPages();
    }
    if (widget.image != oldWidget.image) {
      _cancelDecodeRequest();
      _decodeScale = 1.0;
      _sourceSize = null;
      _layoutSize = null;
      _lastReportedSize = null;
      _lastReportedImageKey = null;
    }
    if (widget.zoomController != oldWidget.zoomController) {
      _listenForZoom();
    }
    if (widget.image != oldWidget.image ||
        widget.zoomController != oldWidget.zoomController) {
      _resolveImage(keepImage: widget.image == oldWidget.image);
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
    _resolveImage(); // in case the image cache was flushed
    super.reassemble();
  }

  bool containsPoint(Offset point) {
    if (!mounted) {
      return false;
    }
    final renderBox = context.findRenderObject();
    if (renderBox is! RenderBox || !renderBox.attached || !renderBox.hasSize) {
      return false;
    }
    final localPoint = renderBox.globalToLocal(point);
    return renderBox.paintBounds.contains(localPoint);
  }

  void _updateInvertColors() {
    _invertColors =
        MediaQuery.maybeInvertColorsOf(context) ??
        SemanticsBinding.instance.accessibilityFeatures.invertColors;
  }

  void _resolveImage({bool keepImage = false}) {
    final availableDiagnostics = context
        .findAncestorStateOfType<ReaderState>()
        ?.diagnostics;
    final diagnostics = availableDiagnostics?.isRecording == true
        ? availableDiagnostics
        : null;
    _displaySpan?.finish(success: false);
    _displaySpan = diagnostics?.beginImageSpan(
      widget.image.hashCode,
      ReaderDiagnosticStage.displayWait,
    );
    if (_reloadStream != null) return;
    var image = _baseImage;
    final sourceSize = _sourceSize;
    final restoring = _passiveRestore;
    if (image is ReaderImageProvider && sourceSize != null) {
      final scaled = image.withDecodeScale(_decodeScale, sourceSize);
      final bytes =
          _processed ??
          _restoreLease?.bytes ??
          (!_managedSource ? _frame?.input?.target : null);
      if (bytes == null &&
          (_managedSource ||
              restoring ||
              (_reader != null &&
                  _reader!.readerSetting('srEnabled') == true))) {
        if (restoring) _releaseRestore();
        if (scaled == _resolvedImage) return;
        // Resolve the exact resident completer directly. A deferred provider
        // could miss after eviction and accidentally run the source again.
        final cache = PaintingBinding.instance.imageCache;
        if (cache.statusForKey(scaled).tracked) {
          final hit = cache.putIfAbsent(
            scaled,
            () => throw StateError('Lost cached frame'),
          );
          if (hit != null) {
            final stream = ImageStream()..setCompleter(hit);
            _updateSourceStream(stream, image: scaled, keepImage: true);
            return;
          }
        }
        if (!_showEnhanced &&
            !enhancementStatus.value.busy &&
            enhancementStatus.value.issue == null) {
          enhancementStatus.value = (
            mode: EnhancementMode.off,
            busy: false,
            issue: _missingSource,
            ms: 0,
            cached: false,
            size: null,
          );
        }
        return;
      }
      image = bytes == null ? scaled : scaled.reuseForZoom(bytes);
    }
    // A settings reset can clear the pool in the same frame. Consume its
    // pinned replay immediately, before scroll deferral can lose the bytes.
    final ImageProvider provider = restoring
        ? image
        : ScrollAwareImageProvider<Object>(
            context: _scrollAwareContext,
            imageProvider: image,
          );
    final configuration = createLocalImageConfiguration(
      context,
      size: widget.width != null && widget.height != null
          ? Size(widget.width!, widget.height!)
          : null,
    );
    if (diagnostics?.isRecording == true) {
      image.obtainCacheStatus(configuration: configuration).then((status) {
        if (status != null) {
          diagnostics!.recordCache(
            image.hashCode,
            pending: status.pending,
            keepAlive: status.keepAlive,
            live: status.live,
          );
        }
      }, onError: (Object error, StackTrace stack) {});
    }
    final ImageStream newStream;
    try {
      newStream = diagnostics == null
          ? provider.resolve(configuration)
          : diagnostics.run(() => provider.resolve(configuration));
    } finally {
      if (restoring) _releaseRestore();
    }
    _updateSourceStream(newStream, image: image, keepImage: keepImage);
  }

  ImageStreamListener? _imageStreamListener;

  ImageStreamListener _getListener({bool recreateListener = false}) {
    if (_imageStreamListener == null || recreateListener) {
      _lastException = null;
      final stream = _imageStream;
      _imageStreamListener = ImageStreamListener(
        (imageInfo, synchronousCall) {
          if (!mounted || _imageStream != stream) {
            imageInfo.dispose();
            return;
          }
          _handleImageFrame(imageInfo, synchronousCall);
        },
        onChunk: (event) {
          if (mounted && _imageStream == stream) _handleImageChunk(event);
        },
        onError: (Object error, StackTrace? stackTrace) {
          if (!mounted || _imageStream != stream) return;
          _displaySpan?.finish(success: false);
          _cancelPendingProgress();
          if (_managedSource && _imageInfo != null && _layoutSize != null) {
            return;
          }
          if (_showEnhanced && _imageInfo != null) return;
          final wasLoading =
              autoReadingImageState == AutoReadingImageState.loading;
          setState(() {
            _lastException = error;
          });
          if (wasLoading) widget.onLoadSettled?.call();
        },
      );
    }
    return _imageStreamListener!;
  }

  void _handleImageFrame(ImageInfo imageInfo, bool synchronousCall) {
    final wasLoading = autoReadingImageState == AutoReadingImageState.loading;
    _displaySpan?.finish(
      width: imageInfo.image.width,
      height: imageInfo.image.height,
    );
    _cancelPendingProgress();
    final isFirstBaseFrame =
        _resolvedImage == widget.image && _layoutSize == null;
    _sourceSize ??= ReaderImageProvider.sourceSizeOf(_imageStream?.completer);
    if (isFirstBaseFrame) {
      _reader?.refreshEnhancementPages();
      final completer = _imageStream?.completer;
      if (widget.image is ReaderImageProvider) {
        _managedSource =
            _reader?.readerSetting('srEnabled') == true ||
            (_reader == null &&
                (widget.image as ReaderImageProvider).sourceTicket != null);
        if (_managedSource ||
            (_reader != null && ExternalCliImageEnhancer.supported)) {
          _admitSource(completer);
        }
      }
      _layoutSize = Size(
        imageInfo.image.width.toDouble(),
        imageInfo.image.height.toDouble(),
      );
      final sourceSize = _sourceSize ?? _layoutSize!;
      _recordImageSize(widget.image, _layoutSize!, sourceSize);
      widget.onSourceImageSize?.call(sourceSize);
    }
    _notifyImageSizeIfNeeded();
    setState(() {
      _replaceImage(info: imageInfo);
      _loadingProgress = null;
      _lastException = null;
      _frameNumber = _frameNumber == null ? 0 : _frameNumber! + 1;
      _wasSynchronouslyLoaded = _wasSynchronouslyLoaded | synchronousCall;
    });
    if (wasLoading) widget.onLoadSettled?.call();
    if (isFirstBaseFrame) _scheduleDecodeUpgrade();
  }

  void _handleImageChunk(ImageChunkEvent event) {
    _pendingProgress = event;
    if (_pendingProgressFrameCallbackId != null) return;
    final stream = _imageStream;
    _pendingProgressFrameCallbackId = SchedulerBinding.instance
        .scheduleFrameCallback((_) {
          _pendingProgressFrameCallbackId = null;
          final progress = _pendingProgress;
          _pendingProgress = null;
          if (!mounted || _imageStream != stream || progress == null) return;
          setState(() {
            _loadingProgress = progress;
            _lastException = null;
          });
        });
  }

  void _cancelPendingProgress() {
    final callbackId = _pendingProgressFrameCallbackId;
    if (callbackId != null) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(callbackId);
      _pendingProgressFrameCallbackId = null;
    }
    _pendingProgress = null;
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
  void _updateSourceStream(
    ImageStream newStream, {
    required ImageProvider image,
    bool keepImage = false,
  }) {
    if (_imageStream?.key == newStream.key) {
      return;
    }
    _cancelPendingProgress();

    if (_isListeningToStream) {
      _imageStream!.removeListener(_getListener());
    }

    if (!widget.gaplessPlayback && !keepImage) {
      setState(() {
        _replaceImage(info: null);
      });
    }

    setState(() {
      _loadingProgress = null;
      _frameNumber = null;
      _wasSynchronouslyLoaded = false;
    });

    _imageStream = newStream;
    _resolvedImage = image;
    _imageStreamListener = null;
    if (image != _baseImage && _pendingDecodeStream == null) {
      _watchDecode(newStream, image);
    }
    if (_isListeningToStream) {
      _imageStream!.addListener(_getListener());
    }
  }

  void _listenToStream() {
    if (_isListeningToStream) {
      return;
    }

    _imageStream!.addListener(_getListener());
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
    _cancelPendingProgress();
    if (!_isListeningToStream) {
      return;
    }

    if (keepStreamAlive &&
        _completerHandle == null &&
        _imageStream?.completer != null) {
      _completerHandle = _imageStream!.completer!.keepAlive();
    }

    _imageStream!.removeListener(_getListener());
    _isListeningToStream = false;
  }

  @override
  Widget build(BuildContext context) {
    if (_lastException != null) {
      // display error and retry button on screen
      return SizedBox(
        height: widget.height == null ? 300 : null,
        width: widget.width == null ? 300 : null,
        child: Center(
          child: SizedBox(
            height: 300,
            child: Column(
              children: [
                Expanded(
                  child: Center(
                    child: Text(_lastException.toString(), maxLines: 3),
                  ),
                ),
                const SizedBox(height: 4),
                MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: Listener(
                    onPointerDown: (details) {
                      GlobalState.find<ReaderGestureDetectorState>()
                          .ignoreNextTap();
                      _cancelPendingProgress();
                      if (widget.onRetry != null) {
                        widget.onRetry!();
                        return;
                      }
                      setState(() {
                        _loadingProgress = null;
                        _lastException = null;
                      });
                      _resolveImage();
                    },
                    child: SizedBox(
                      width: 84,
                      height: 36,
                      child: Center(
                        child: Text(
                          "Retry".tl,
                          style: TextStyle(color: Colors.blue),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constrains) {
        var width = widget.width;
        var height = widget.height;

        final cacheSize = _layoutSize ?? _cachedImageSize(widget.image);
        if (cacheSize != null) {
          final isWide = shouldSplitWideImage(cacheSize);
          final hasSinglePart =
              widget.wideImagePart != null &&
              widget.wideImagePart != GalleryImagePart.full &&
              isWide;
          final displaySize = hasSinglePart
              ? wideImagePartDisplaySize(cacheSize, widget.wideImagePart)
              : (widget.splitWideImage
                    ? splitWideImageDisplaySize(cacheSize)
                    : cacheSize);
          if (width == double.infinity) {
            width = constrains.maxWidth;
            height = width * displaySize.height / displaySize.width;
          } else if (height == double.infinity) {
            height = constrains.maxHeight;
            width = height * displaySize.width / displaySize.height;
          } else if (width == null && height == null) {
            width = displaySize.width;
            height = displaySize.height;
          } else if (width == null) {
            width = height! * displaySize.width / displaySize.height;
          } else {
            height ??= width * displaySize.height / displaySize.width;
          }
        } else {
          if (width == double.infinity) {
            width = constrains.maxWidth;
            height = 300;
          } else if (height == double.infinity) {
            height = constrains.maxHeight;
            width = 300;
          }
        }

        if (_imageInfo != null) {
          // Both wide-page painters derive source rects from these actual
          // texture pixels. Only the destination uses the first-frame size.
          final painted = _showEnhanced && !holdingOriginal
              ? _enhanced!
              : _imageInfo!.image;
          final imageSize = Size(
            painted.width.toDouble(),
            painted.height.toDouble(),
          );
          final isWide = shouldSplitWideImage(cacheSize ?? imageSize);
          final hasSinglePart =
              widget.wideImagePart != null &&
              widget.wideImagePart != GalleryImagePart.full &&
              isWide;
          final shouldSplit = !hasSinglePart && widget.splitWideImage && isWide;
          // build image
          Widget layer(ui.Image painted) => hasSinglePart
              ? _SinglePartWideImage(
                  image: painted,
                  part: widget.wideImagePart!,
                  width: width,
                  height: height,
                  color: widget.color,
                  opacity: widget.opacity,
                  colorBlendMode: widget.colorBlendMode,
                  fit: widget.fit,
                  alignment: widget.alignment,
                  matchTextDirection: widget.matchTextDirection,
                  invertColors: _invertColors,
                  isAntiAlias: widget.isAntiAlias,
                  filterQuality: widget.filterQuality,
                )
              : shouldSplit
              ? _SplitWideImage(
                  image: painted,
                  width: width,
                  height: height,
                  color: widget.color,
                  opacity: widget.opacity,
                  colorBlendMode: widget.colorBlendMode,
                  fit: widget.fit,
                  alignment: widget.alignment,
                  matchTextDirection: widget.matchTextDirection,
                  invertColors: _invertColors,
                  isAntiAlias: widget.isAntiAlias,
                  filterQuality: widget.filterQuality,
                  splitInvert: widget.splitWideImageInvert,
                )
              : RawImage(
                  // Do not clone the image, because RawImage is a stateless wrapper.
                  // The image will be disposed by this state object when it is not needed
                  // anymore, such as when it is unmounted or when the image stream pushes
                  // a new image.
                  image: painted,
                  debugImageLabel: _imageInfo?.debugLabel,
                  width: width,
                  height: height,
                  scale: _imageInfo?.scale ?? 1.0,
                  color: widget.color,
                  opacity: widget.opacity,
                  colorBlendMode: widget.colorBlendMode,
                  fit: widget.fit,
                  alignment: widget.alignment,
                  repeat: widget.repeat,
                  centerSlice: widget.centerSlice,
                  matchTextDirection: widget.matchTextDirection,
                  invertColors: _invertColors,
                  isAntiAlias: widget.isAntiAlias,
                  filterQuality: widget.filterQuality,
                );

          Widget result = layer(painted);
          final split = comparison.value;
          if (showingAi && !holdingOriginal && split != null) {
            final display = hasSinglePart
                ? wideImagePartDisplaySize(imageSize, widget.wideImagePart)
                : shouldSplit
                ? splitWideImageDisplaySize(imageSize)
                : imageSize;
            result = LayoutBuilder(
              builder: (context, constraints) {
                final size = constraints.constrain(
                  Size(width ?? display.width, height ?? display.height),
                );
                final fitted = applyBoxFit(
                  widget.fit ?? BoxFit.scaleDown,
                  display,
                  size,
                );
                final content = widget.alignment
                    .resolve(Directionality.of(context))
                    .inscribe(fitted.destination, Offset.zero & size);
                return SizedBox.fromSize(
                  size: size,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (split < 1)
                        ClipRect(
                          clipper: _ComparisonClip(content, split, false),
                          child: layer(painted),
                        ),
                      if (split > 0)
                        ClipRect(
                          clipper: _ComparisonClip(content, split, true),
                          child: layer(_imageInfo!.image),
                        ),
                      if (split > 0 && split < 1)
                        Positioned(
                          left: content.left + content.width * split - 1,
                          top: content.top,
                          height: content.height,
                          width: 2,
                          child: const ColoredBox(color: Colors.white),
                        ),
                    ],
                  ),
                );
              },
            );
          }
          if (!widget.excludeFromSemantics) {
            result = Semantics(
              container: widget.semanticLabel != null,
              image: true,
              label: widget.semanticLabel ?? '',
              child: result,
            );
          }
          result = SizedBox(
            width: width,
            height: height,
            child: Center(child: result),
          );
          if (widget.showDimensions) {
            final size = _sourceSize ?? cacheSize ?? imageSize;
            final dimensions = '${size.width.round()} × ${size.height.round()}';
            result = Stack(
              fit: StackFit.passthrough,
              children: [
                result,
                Positioned(
                  top: 8,
                  right: 8,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        child: Text(
                          dimensions,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          }
          return result;
        } else {
          // build progress
          return SizedBox(
            width: width,
            height: height,
            child: Center(
              child: SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 3,
                  backgroundColor: context.colorScheme.surfaceContainer,
                  value:
                      (_loadingProgress != null &&
                          _loadingProgress!.expectedTotalBytes != null &&
                          _loadingProgress!.expectedTotalBytes! != 0)
                      ? _loadingProgress!.cumulativeBytesLoaded /
                            _loadingProgress!.expectedTotalBytes!
                      : 0,
                ),
              ),
            ),
          );
        }
      },
    );
  }

  @override
  void debugFillProperties(DiagnosticPropertiesBuilder properties) {
    super.debugFillProperties(properties);
    properties.add(DiagnosticsProperty<ImageStream>('stream', _imageStream));
    properties.add(DiagnosticsProperty<ImageInfo>('pixels', _imageInfo));
    properties.add(
      DiagnosticsProperty<ImageChunkEvent>('loadingProgress', _loadingProgress),
    );
    properties.add(DiagnosticsProperty<int>('frameNumber', _frameNumber));
    properties.add(
      DiagnosticsProperty<bool>(
        'wasSynchronouslyLoaded',
        _wasSynchronouslyLoaded,
      ),
    );
  }
}

/// 两侧使用相同的归一化取景位置，只在面板内接收拖动。
class EnhancementDetails extends StatefulWidget {
  const EnhancementDetails({super.key, required this.page});
  final ComicImageState page;

  @override
  State<EnhancementDetails> createState() => _EnhancementDetailsState();
}

class _EnhancementDetailsState extends State<EnhancementDetails> {
  Offset _position = const Offset(0.5, 0.5);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        Scrollable.ensureVisible(
          context,
          alignment: 0.8,
          duration: const Duration(milliseconds: 160),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              child: Text('Original image'.tl, textAlign: TextAlign.center),
            ),
            Expanded(child: Text('AI 2×'.tl, textAlign: TextAlign.center)),
          ],
        ),
        SizedBox(
          height: 128,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final size = constraints.biggest;
              void move(Offset point) {
                if (size.isEmpty) return;
                setState(() {
                  _position = Offset(
                    (point.dx / size.width).clamp(0.0, 1.0),
                    (point.dy / size.height).clamp(0.0, 1.0),
                  );
                });
              }

              return MouseRegion(
                cursor: SystemMouseCursors.move,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (event) => move(event.localPosition),
                  onPanStart: (event) => move(event.localPosition),
                  onPanUpdate: (event) => move(event.localPosition),
                  child: CustomPaint(
                    size: size,
                    painter: _DetailPainter(
                      widget.page,
                      _position,
                      Directionality.of(context),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        Text(
          'Drag to compare details'.tl,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _DetailPainter extends CustomPainter {
  const _DetailPainter(this.page, this.position, this.direction);
  final ComicImageState page;
  final Offset position;
  final TextDirection direction;

  @override
  void paint(Canvas canvas, Size size) {
    // 在绘制时借用页面当前纹理，不让对照面板持有已释放的图像句柄。
    if (!page.activeForEnhancement || !page.showingAi || size.width <= 2) {
      return;
    }
    final original = page._imageInfo?.image;
    if (original == null) return;
    final enhanced = page._enhanced!;
    final widget = page.widget;
    final imageSize = Size(
      enhanced.width.toDouble(),
      enhanced.height.toDouble(),
    );
    final wide = shouldSplitWideImage(page._layoutSize ?? imageSize);
    final part = wide
        ? widget.wideImagePart ?? GalleryImagePart.full
        : GalleryImagePart.full;
    final split =
        wide && widget.splitWideImage && part == GalleryImagePart.full;
    final display = split
        ? splitWideImageDisplaySize(imageSize)
        : wideImagePartDisplaySize(imageSize, part);
    final pane = Size((size.width - 2) / 2, size.height);
    final scale = math.max(
      1.0,
      3.0 * math.max(pane.width / display.width, pane.height / display.height),
    );
    final extent = display * scale;
    final origin = Offset(
      (pane.width - extent.width) * position.dx,
      (pane.height - extent.height) * position.dy,
    );
    final paint = Paint()
      ..filterQuality = widget.filterQuality
      ..invertColors = page._invertColors;
    if (widget.color != null) {
      paint.colorFilter = ColorFilter.mode(
        widget.color!,
        widget.colorBlendMode ?? BlendMode.srcIn,
      );
    }

    void draw(ui.Image image, double left) {
      final pixels = Size(image.width.toDouble(), image.height.toDouble());
      canvas.save();
      canvas.translate(left, 0);
      canvas.clipRect(Offset.zero & pane);
      if (split) {
        final halves = splitWideImageSourceRects(
          pixels,
          invert:
              widget.splitWideImageInvert ^
              (widget.matchTextDirection && direction == TextDirection.rtl),
        );
        final half = Size(extent.width, extent.height / 2);
        canvas.drawImageRect(image, halves[0], origin & half, paint);
        canvas.drawImageRect(
          image,
          halves[1],
          origin.translate(0, half.height) & half,
          paint,
        );
      } else {
        canvas.drawImageRect(
          image,
          wideImagePartSourceRect(pixels, part),
          origin & extent,
          paint,
        );
      }
      canvas.restore();
    }

    draw(original, 0);
    draw(enhanced, pane.width + 2);
  }

  @override
  bool shouldRepaint(_DetailPainter oldDelegate) => true;
}

class _SplitWideImage extends StatelessWidget {
  const _SplitWideImage({
    required this.image,
    required this.width,
    required this.height,
    required this.color,
    required this.opacity,
    required this.colorBlendMode,
    required this.fit,
    required this.alignment,
    required this.matchTextDirection,
    required this.invertColors,
    required this.isAntiAlias,
    required this.filterQuality,
    required this.splitInvert,
  });

  final ui.Image image;

  final double? width;

  final double? height;

  final Color? color;

  final Animation<double>? opacity;

  final BlendMode? colorBlendMode;

  final BoxFit? fit;

  final AlignmentGeometry alignment;

  final bool matchTextDirection;

  final bool invertColors;

  final bool isAntiAlias;

  final FilterQuality filterQuality;

  final bool splitInvert;

  @override
  Widget build(BuildContext context) {
    Widget result = CustomPaint(
      size: Size(
        width ?? image.width.toDouble() / 2,
        height ?? image.height * 2,
      ),
      painter: _SplitWideImagePainter(
        image: image,
        color: color,
        colorBlendMode: colorBlendMode,
        fit: fit,
        alignment: alignment.resolve(Directionality.maybeOf(context)),
        matchTextDirection: matchTextDirection,
        textDirection: Directionality.maybeOf(context),
        invertColors: invertColors,
        isAntiAlias: isAntiAlias,
        filterQuality: filterQuality,
        splitInvert: splitInvert,
      ),
    );
    if (opacity != null) {
      result = FadeTransition(opacity: opacity!, child: result);
    }
    return SizedBox(width: width, height: height, child: result);
  }
}

class _SplitWideImagePainter extends CustomPainter {
  const _SplitWideImagePainter({
    required this.image,
    required this.color,
    required this.colorBlendMode,
    required this.fit,
    required this.alignment,
    required this.matchTextDirection,
    required this.textDirection,
    required this.invertColors,
    required this.isAntiAlias,
    required this.filterQuality,
    required this.splitInvert,
  });

  final ui.Image image;

  final Color? color;

  final BlendMode? colorBlendMode;

  final BoxFit? fit;

  final Alignment alignment;

  final bool matchTextDirection;

  final TextDirection? textDirection;

  final bool invertColors;

  final bool isAntiAlias;

  final FilterQuality filterQuality;

  final bool splitInvert;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final imageSize = Size(image.width.toDouble(), image.height.toDouble());
    final displaySize = splitWideImageDisplaySize(imageSize);
    final fitted = applyBoxFit(fit ?? BoxFit.scaleDown, displaySize, size);
    final destination = alignment.inscribe(
      fitted.destination,
      Offset.zero & size,
    );
    final halfHeight = destination.height / 2;
    final topDestination = Rect.fromLTWH(
      destination.left,
      destination.top,
      destination.width,
      halfHeight,
    );
    final bottomDestination = Rect.fromLTWH(
      destination.left,
      destination.top + halfHeight,
      destination.width,
      halfHeight,
    );
    final sources = splitWideImageSourceRects(
      imageSize,
      invert:
          splitInvert ^
          (matchTextDirection && textDirection == TextDirection.rtl),
    );
    final paint = Paint()
      ..isAntiAlias = isAntiAlias
      ..filterQuality = filterQuality
      ..invertColors = invertColors;
    if (color != null) {
      paint.colorFilter = ColorFilter.mode(
        color!,
        colorBlendMode ?? BlendMode.srcIn,
      );
    }

    canvas.drawImageRect(image, sources[0], topDestination, paint);
    canvas.drawImageRect(image, sources[1], bottomDestination, paint);
  }

  @override
  bool shouldRepaint(covariant _SplitWideImagePainter oldDelegate) {
    return oldDelegate.image != image ||
        oldDelegate.color != color ||
        oldDelegate.colorBlendMode != colorBlendMode ||
        oldDelegate.fit != fit ||
        oldDelegate.alignment != alignment ||
        oldDelegate.matchTextDirection != matchTextDirection ||
        oldDelegate.textDirection != textDirection ||
        oldDelegate.invertColors != invertColors ||
        oldDelegate.isAntiAlias != isAntiAlias ||
        oldDelegate.filterQuality != filterQuality ||
        oldDelegate.splitInvert != splitInvert;
  }
}

class _SinglePartWideImage extends StatelessWidget {
  const _SinglePartWideImage({
    required this.image,
    required this.part,
    required this.width,
    required this.height,
    required this.color,
    required this.opacity,
    required this.colorBlendMode,
    required this.fit,
    required this.alignment,
    required this.matchTextDirection,
    required this.invertColors,
    required this.isAntiAlias,
    required this.filterQuality,
  });

  final ui.Image image;
  final GalleryImagePart part;
  final double? width;
  final double? height;
  final Color? color;
  final Animation<double>? opacity;
  final BlendMode? colorBlendMode;
  final BoxFit? fit;
  final AlignmentGeometry alignment;
  final bool matchTextDirection;
  final bool invertColors;
  final bool isAntiAlias;
  final FilterQuality filterQuality;

  @override
  Widget build(BuildContext context) {
    Widget result = CustomPaint(
      size: Size(
        width ?? image.width.toDouble() / 2,
        height ?? image.height.toDouble(),
      ),
      painter: _SinglePartWideImagePainter(
        image: image,
        part: part,
        color: color,
        colorBlendMode: colorBlendMode,
        fit: fit,
        alignment: alignment.resolve(Directionality.maybeOf(context)),
        matchTextDirection: matchTextDirection,
        textDirection: Directionality.maybeOf(context),
        invertColors: invertColors,
        isAntiAlias: isAntiAlias,
        filterQuality: filterQuality,
      ),
    );
    if (opacity != null) {
      result = FadeTransition(opacity: opacity!, child: result);
    }
    return SizedBox(width: width, height: height, child: result);
  }
}

class _SinglePartWideImagePainter extends CustomPainter {
  const _SinglePartWideImagePainter({
    required this.image,
    required this.part,
    required this.color,
    required this.colorBlendMode,
    required this.fit,
    required this.alignment,
    required this.matchTextDirection,
    required this.textDirection,
    required this.invertColors,
    required this.isAntiAlias,
    required this.filterQuality,
  });

  final ui.Image image;
  final GalleryImagePart part;
  final Color? color;
  final BlendMode? colorBlendMode;
  final BoxFit? fit;
  final Alignment alignment;
  final bool matchTextDirection;
  final TextDirection? textDirection;
  final bool invertColors;
  final bool isAntiAlias;
  final FilterQuality filterQuality;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final imageSize = Size(image.width.toDouble(), image.height.toDouble());
    final sourceRect = wideImagePartSourceRect(imageSize, part);
    final displaySize = Size(sourceRect.width, sourceRect.height);
    final fitted = applyBoxFit(fit ?? BoxFit.scaleDown, displaySize, size);
    final destination = alignment.inscribe(
      fitted.destination,
      Offset.zero & size,
    );

    final paint = Paint()
      ..isAntiAlias = isAntiAlias
      ..filterQuality = filterQuality
      ..invertColors = invertColors;
    if (color != null) {
      paint.colorFilter = ColorFilter.mode(
        color!,
        colorBlendMode ?? BlendMode.srcIn,
      );
    }

    canvas.drawImageRect(image, sourceRect, destination, paint);
  }

  @override
  bool shouldRepaint(covariant _SinglePartWideImagePainter oldDelegate) {
    return oldDelegate.image != image ||
        oldDelegate.part != part ||
        oldDelegate.color != color ||
        oldDelegate.colorBlendMode != colorBlendMode ||
        oldDelegate.fit != fit ||
        oldDelegate.alignment != alignment ||
        oldDelegate.matchTextDirection != matchTextDirection ||
        oldDelegate.textDirection != textDirection ||
        oldDelegate.invertColors != invertColors ||
        oldDelegate.isAntiAlias != isAntiAlias ||
        oldDelegate.filterQuality != filterQuality;
  }
}
