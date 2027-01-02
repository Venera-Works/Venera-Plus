import 'dart:async';
import 'dart:ui' show ImageByteFormat;

import 'package:flutter/material.dart';
import 'package:photo_view/photo_view.dart';
import 'package:venera_plus/components/effects.dart';
import 'package:venera_plus/components/image.dart';
import 'package:venera_plus/components/selection_bar.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart' show saveFile;
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/file_type.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'package:venera_plus/foundation/image_provider/cover_image_cache.dart';
import 'package:venera_plus/foundation/image_provider/thumbnail_cache_version.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

enum ComicCoverUpdateKind { confirmed, uncertain, rolledBack }

typedef ComicCoverUpdate = ({
  ImageProvider? imageProvider,
  bool hasCustomCover,
  ComicCoverUpdateKind kind,
});

ImageProvider _unwrapImageProvider(ImageProvider imageProvider) {
  while (imageProvider is ResizeImage) {
    imageProvider = imageProvider.imageProvider;
  }
  return imageProvider;
}

LocalComicImageProvider? _extractLocalCover(ImageProvider? imageProvider) {
  if (imageProvider == null) return null;
  final unwrapped = _unwrapImageProvider(imageProvider);
  return unwrapped is LocalComicImageProvider ? unwrapped : null;
}

LocalComicImageProvider _resolveValidLocalCover(
  LocalComicImageProvider base, {
  bool Function()? isInvalidated,
}) {
  if (isInvalidated?.call() == true) {
    throw StateError('Local comic cover is no longer available.');
  }
  final manager = LocalManager();
  final currentVersion = manager.indexedCoverVersion(base.id, base.type);
  final indexed = manager.findIndexedCover(base.id, base.type);
  if (indexed == null) {
    if (base.version == 0 && currentVersion == 0) {
      return base;
    }
    throw StateError('Local comic cover is no longer available.');
  }
  if (base.type == ComicType.local &&
      base.createdAtMs != null &&
      indexed.createdAtMs != base.createdAtMs) {
    throw StateError('Local comic cover belongs to another comic.');
  }
  return indexed;
}

Future<Uint8List> _encodeLocalCoverAsPng(
  LocalComicImageProvider provider, {
  bool Function()? isInvalidated,
}) async {
  const maxAttempts = 3;
  for (var attempt = 0; attempt < maxAttempts; attempt++) {
    final target = _resolveValidLocalCover(
      provider,
      isInvalidated: isInvalidated,
    );
    try {
      final bytes = await _encodeCoverAsPng(target);
      final latest = _resolveValidLocalCover(
        provider,
        isInvalidated: isInvalidated,
      );
      if (latest.version == target.version) {
        return bytes;
      }
    } on StateError {
      final latest = _resolveValidLocalCover(
        provider,
        isInvalidated: isInvalidated,
      );
      if (latest.version == target.version || attempt == maxAttempts - 1) {
        rethrow;
      }
    }
  }
  throw StateError('Local comic cover changed repeatedly while saving.');
}

Future<void> saveComicCover(
  ImageProvider imageProvider, {
  String filename = 'cover',
  bool Function()? isLocalCoverInvalidated,
}) async {
  imageProvider = _unwrapImageProvider(imageProvider);

  final data = switch (imageProvider) {
    CachedImageProvider provider => await provider.loadOriginalBytes(),
    LocalComicImageProvider provider => await _encodeLocalCoverAsPng(
      provider,
      isInvalidated: isLocalCoverInvalidated,
    ),
    FileImage(:final file) => await file.readAsBytes(),
    MemoryImage(:final bytes) => bytes,
    _ => await _encodeCoverAsPng(imageProvider),
  };
  if (data.isEmpty) {
    throw StateError('Cover image data is empty.');
  }

  var extension = detectFileType(data).ext;
  if (extension == '.') {
    extension = '';
    if (imageProvider case CachedImageProvider(:final url)) {
      final path = url.startsWith('file://')
          ? url.substring(7)
          : Uri.tryParse(url)?.path ?? '';
      final ext = comicFileExtension(path);
      if (comicImageExtensions.contains(ext)) {
        extension = '.$ext';
      }
    }
  }
  final safeFilename = sanitizeFileNameWithSuffix(
    filename.replaceAll(RegExp(r'[\x00-\x1f]'), ' '),
    extension: extension,
    fallback: 'cover',
  ).replaceFirst(RegExp(r'[. ]+$'), '');
  await saveFile(filename: safeFilename, data: data);
}

Future<Uint8List> _encodeCoverAsPng(ImageProvider imageProvider) async {
  final stream = imageProvider.resolve(const ImageConfiguration());
  final completer = Completer<ImageInfo>();
  final listener = ImageStreamListener(
    (info, _) {
      if (completer.isCompleted) {
        info.dispose();
        return;
      }
      completer.complete(info);
    },
    onError: (error, stackTrace) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    },
  );

  final ImageInfo info;
  try {
    stream.addListener(listener);
    info = await completer.future;
  } finally {
    stream.removeListener(listener);
  }

  try {
    final bytes = await info.image.toByteData(format: ImageByteFormat.png);
    if (bytes == null) {
      throw StateError('Failed to encode cover as PNG.');
    }
    return bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
  } finally {
    info.dispose();
  }
}

class ComicCoverViewer extends StatefulWidget {
  const ComicCoverViewer({
    super.key,
    required this.imageProvider,
    required this.title,
    required this.heroTag,
    this.onReplaceCover,
    this.onRestoreDefaultCover,
    this.onRefreshCover,
    this.initialCanRestoreDefaultCover = false,
  });

  final ImageProvider imageProvider;
  final String title;
  final String heroTag;
  final Future<ComicCoverUpdate?> Function()? onReplaceCover;
  final Future<ComicCoverUpdate?> Function()? onRestoreDefaultCover;
  final Future<ComicCoverUpdate?> Function()? onRefreshCover;
  final bool initialCanRestoreDefaultCover;

  @override
  State<ComicCoverViewer> createState() => _ComicCoverViewerState();
}

class _ComicCoverViewerState extends State<ComicCoverViewer> {
  bool isAppBarShow = true;
  late ImageProvider? _imageProvider = widget.imageProvider;
  late bool _canRestoreDefaultCover = widget.initialCanRestoreDefaultCover;
  bool _isUpdatingCover = false;
  bool _isSavingCover = false;
  bool _coverUncertain = false;
  int _coverRevision = 0;
  LocalManager? _localManager;
  ({String id, ComicType type, int? createdAtMs})? _localIdentity;
  bool _localCoverInvalidated = false;

  @override
  void initState() {
    super.initState();
    _bindLocalCover(_imageProvider, allowSetState: false);
  }

  @override
  void didUpdateWidget(covariant ComicCoverViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.imageProvider != oldWidget.imageProvider) {
      _imageProvider = widget.imageProvider;
      _coverUncertain = false;
      _coverRevision++;
      _bindLocalCover(_imageProvider, allowSetState: false);
    }
  }

  @override
  void dispose() {
    _unbindLocalCover();
    super.dispose();
  }

  void _bindLocalCover(ImageProvider? provider, {required bool allowSetState}) {
    _unbindLocalCover();
    final local = _extractLocalCover(provider);
    if (local == null) {
      _localIdentity = null;
      _localCoverInvalidated = false;
      return;
    }
    _localIdentity = (
      id: local.id,
      type: local.type,
      createdAtMs: local.createdAtMs,
    );
    _localCoverInvalidated = false;
    final manager = LocalManager();
    _localManager = manager;
    manager.coverChanges.addListener(_onLocalCoverChanged);
    _syncLocalCover(allowSetState: allowSetState);
  }

  void _unbindLocalCover() {
    _localManager?.coverChanges.removeListener(_onLocalCoverChanged);
    _localManager = null;
  }

  void _onLocalCoverChanged() {
    if (!mounted) return;
    _syncLocalCover(allowSetState: true);
  }

  void _syncLocalCover({required bool allowSetState}) {
    if (_localCoverInvalidated) return;
    final identity = _localIdentity;
    if (identity == null) return;
    final current = _extractLocalCover(_imageProvider);
    if (current == null) return;
    final manager = LocalManager();
    final latestVersion = manager.indexedCoverVersion(
      identity.id,
      identity.type,
    );
    if (latestVersion == current.version) {
      if (current.version > 0 &&
          manager.findIndexedCover(identity.id, identity.type) == null) {
        _localCoverInvalidated = true;
      }
      return;
    }
    final latest = manager.findIndexedCover(identity.id, identity.type);
    if (latest == null ||
        (identity.type == ComicType.local &&
            identity.createdAtMs != null &&
            latest.createdAtMs != identity.createdAtMs)) {
      _localCoverInvalidated = true;
      return;
    }
    if (allowSetState) {
      setState(() {
        _imageProvider = latest;
        _coverRevision++;
      });
    } else {
      _imageProvider = latest;
    }
  }

  @override
  Widget build(BuildContext context) {
    final imageProvider = _imageProvider;
    return PopScope(
      canPop: !_isUpdatingCover,
      child: Scaffold(
        backgroundColor: context.colorScheme.surface,
        body: Stack(
          children: [
            Positioned.fill(
              child: imageProvider == null
                  ? _buildUnavailable(canRefresh: _coverUncertain)
                  : PhotoView(
                      key: ValueKey(_coverRevision),
                      imageProvider: imageProvider,
                      minScale: PhotoViewComputedScale.contained * 1.0,
                      maxScale: PhotoViewComputedScale.covered * 3.0,
                      backgroundDecoration: BoxDecoration(
                        color: context.colorScheme.surface,
                      ),
                      loadingBuilder: (context, event) =>
                          _buildLoading(context, imageProvider, event),
                      errorBuilder: widget.onRefreshCover == null
                          ? null
                          : (_, error, _, _) {
                              // 缩略图可见时原图可能仍在加载。换图结果决定下一版封面。
                              if (_isUpdatingCover &&
                                  error is StaleThumbnailRequest) {
                                return const SizedBox.shrink();
                              }
                              return _buildUnavailable(canRefresh: true);
                            },
                      onTapUp: (context, details, controllerValue) {
                        setState(() {
                          isAppBarShow = !isAppBarShow;
                        });
                      },
                      heroAttributes: PhotoViewHeroAttributes(
                        tag: widget.heroTag,
                      ),
                    ),
            ),
            AnimatedPositioned(
              top: isAppBarShow ? 0 : -(context.padding.top + 52),
              left: 0,
              right: 0,
              duration: const Duration(milliseconds: 180),
              child: _buildAppBar(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildUnavailable({required bool canRefresh}) {
    final refresh = widget.onRefreshCover;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.image_not_supported_outlined),
          if (canRefresh && refresh != null) ...[
            const SizedBox(height: 12),
            FilledButton.tonal(
              onPressed: _isUpdatingCover ? null : () => _updateCover(refresh),
              child: Text('Retry'.tl),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildLoading(
    BuildContext context,
    ImageProvider imageProvider,
    ImageChunkEvent? event,
  ) {
    final expectedBytes = event?.expectedTotalBytes;
    final progress = Center(
      child: SizedBox.square(
        dimension: 24,
        child: CircularProgressIndicator(
          value: expectedBytes == null
              ? null
              : event!.cumulativeBytesLoaded / expectedBytes,
        ),
      ),
    );
    if (_coverRevision != 0) return progress;
    // 原图解码期间沿用详情页已显示的缩略图参与 Hero 转场。
    return Hero(
      tag: widget.heroTag,
      child: Stack(
        fit: StackFit.expand,
        children: [
          AnimatedImage(
            image: imageProvider,
            width: double.infinity,
            height: double.infinity,
            cacheWidth: comicCoverCacheWidth(
              MediaQuery.devicePixelRatioOf(context),
            ),
            fit: BoxFit.contain,
          ),
          progress,
        ],
      ),
    );
  }

  Widget _buildAppBar() {
    final replaceCover = widget.onReplaceCover;
    final restoreCover = widget.onRestoreDefaultCover;
    return Material(
      color: context.colorScheme.surface.toOpacity(0.72),
      child: BlurEffect(
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: context.colorScheme.outlineVariant,
                width: 0.5,
              ),
            ),
          ),
          height: 52,
          child: Row(
            children: [
              const SizedBox(width: 8),
              IconButton(
                tooltip: 'Close'.tl,
                icon: const Icon(Icons.close),
                onPressed: _isUpdatingCover
                    ? null
                    : () => Navigator.of(context).pop(),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.title,
                  style: context.modernTheme == null
                      ? const TextStyle(fontSize: 18)
                      : Theme.of(context).textTheme.titleMedium,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              ...selectionBarActions(context, [
                IconButton(
                  tooltip: 'Save Image'.tl,
                  icon: const Icon(Icons.save_alt),
                  onPressed: _isUpdatingCover || _imageProvider == null
                      ? null
                      : _saveCover,
                ),
                if (replaceCover != null)
                  IconButton(
                    icon: const Icon(Icons.add_photo_alternate_outlined),
                    tooltip: 'Replace cover'.tl,
                    onPressed: _isUpdatingCover
                        ? null
                        : () => _updateCover(replaceCover),
                  ),
                if (_canRestoreDefaultCover && restoreCover != null)
                  IconButton(
                    icon: const Icon(Icons.restore),
                    tooltip: 'Restore default cover'.tl,
                    onPressed: _isUpdatingCover
                        ? null
                        : () => _updateCover(restoreCover),
                  ),
              ]),
              const SizedBox(width: 8),
            ],
          ),
        ).paddingTop(context.padding.top),
      ),
    );
  }

  Future<void> _updateCover(Future<ComicCoverUpdate?> Function() action) async {
    if (_isUpdatingCover) return;
    setState(() => _isUpdatingCover = true);
    try {
      final result = await action();
      if (!mounted || result == null) return;
      if (result.kind == ComicCoverUpdateKind.rolledBack) {
        // 本次回滚不能确认上一次超时的结果，查看器没有原图时保留重试入口。
        final current = _imageProvider;
        if (current is! CachedImageProvider) return;
        // 旧请求出错后会异步移出缓存。两种时序都要重绑，已显示的图保留缩放状态。
        final status = PaintingBinding.instance.imageCache.statusForKey(
          current,
        );
        if (status.pending || status.untracked) {
          setState(() => _coverRevision++);
        }
        return;
      }
      setState(() {
        _imageProvider = result.imageProvider;
        _canRestoreDefaultCover = result.hasCustomCover;
        _coverUncertain = result.kind == ComicCoverUpdateKind.uncertain;
        _coverRevision++;
      });
      _bindLocalCover(_imageProvider, allowSetState: false);
    } finally {
      if (mounted) setState(() => _isUpdatingCover = false);
    }
  }

  Future<void> _saveCover() async {
    if (_isSavingCover || _isUpdatingCover) return;
    final imageProvider = _imageProvider;
    if (imageProvider == null) return;
    _isSavingCover = true;
    try {
      if (_localCoverInvalidated) {
        throw StateError('Local comic cover is no longer available.');
      }
      await saveComicCover(
        imageProvider,
        filename: 'cover_${widget.title}',
        isLocalCoverInvalidated: () => _localCoverInvalidated,
      );
    } catch (_) {
      if (mounted) {
        context.showMessage(message: "Error".tl);
      }
    } finally {
      _isSavingCover = false;
    }
  }
}
