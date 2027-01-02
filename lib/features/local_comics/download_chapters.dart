import 'dart:math' as math;

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/setting_tile.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/local_comics/download.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';

typedef _ChapterOption = ({String id, String title, String? group});
typedef _DownloadSelection = ({bool asImages, List<String>? chapters});
typedef _SingleVolume = ({String title, bool downloaded});

bool isCloudDownloadSource(ComicSource source) =>
    RemoteLibraryEngines.find(source.key) != null ||
    source.key == RemoteLibrarySource.sourceKey;

Future<void> downloadComicChapters(
  BuildContext context,
  ComicDetails comic,
) async {
  final source = ComicSource.find(comic.sourceKey);
  if (source == null || source.loadComicPages == null) return;
  final manager = LocalManager();
  final type = comic.comicType;
  final task = manager.downloadFor(comic.id, type);
  if (task != null &&
      !(task is ImagesDownloadTask &&
          task.canAppendChapters &&
          task.source.key == source.key &&
          comic.chapters != null)) {
    context.showMessage(message: "The comic is downloading".tl);
    return;
  }
  final appending = task is ImagesDownloadTask;
  if (task is ImagesDownloadTask && comic.chapters?.isPending == true) {
    comic = task.comic!;
  }
  final chapters = comic.chapters;
  final engine = RemoteLibraryEngines.forSearch(source.key);
  final pendingEpub =
      engine != null &&
      comicFileExtension(comic.id) == 'epub' &&
      comic.maxPage == null;
  // Download tasks address chapters by ID. Keep the first group and title
  // for each ID so a repeated entry never appears as a second choice.
  final chapterIds = <String>{};
  final options = chapters == null
      ? null
      : <_ChapterOption>[
          if (chapters.isGrouped) ...[
            for (final group in chapters.groups)
              for (final entry in chapters.getGroup(group).entries)
                if (chapterIds.add(entry.key))
                  (
                    id: entry.key,
                    title: entry.value,
                    group: chapters.groupCount > 1 ? group : null,
                  ),
          ] else
            for (final entry in chapters.allChapters.entries)
              (id: entry.key, title: entry.value, group: null),
        ];
  final isCloud = isCloudDownloadSource(source);
  final isSingleArchive =
      isCloud && !comic.id.endsWith('/') && isComicVolumeFileName(comic.id);
  final hasSingleVolume =
      isSingleArchive && (options == null || options.length == 1);
  final localComic = manager.find(comic.id, type);
  final cloudOriginal = localComic?.cloudOriginal;
  if (appending && (cloudOriginal != null || hasSingleVolume)) {
    context.showMessage(message: "The comic is downloading".tl);
    return;
  }
  if (!hasSingleVolume) {
    final complete = cloudOriginal != null
        ? (chapters == null || isSingleArchive) &&
              cloudOriginal.chapters.isNotEmpty &&
              !cloudOriginal.isIncomplete
        : chapters == null && manager.isDownloaded(comic.id, type, 0);
    if (complete) {
      context.showMessage(message: "The comic is downloaded".tl);
      return;
    }
  }

  _DownloadSelection? selection = (asImages: false, chapters: null);
  if (chapters != null || isCloud) {
    selection = null;
    final singleVolume = hasSingleVolume
        ? (
            title: options?.single.title ?? 'Full book'.tl,
            downloaded:
                localComic != null &&
                (cloudOriginal != null
                    ? manager.isDownloaded(comic.id, type)
                    : localComic.chapters == null
                    ? !localComic.isIncomplete
                    : localComic.downloadedChapters.contains(
                        options?.single.id,
                      )),
          )
        : null;
    await showSideBar(
      context,
      _SelectDownloadChapter(
        chapters: options,
        loadEpubChapters: pendingEpub
            ? (token) async {
                comic = await engine.completeEpubDetails(
                  comic.id,
                  cancelToken: token,
                );
                return [
                  for (final entry in comic.chapters!.allChapters.entries)
                    (id: entry.key, title: entry.value, group: null),
                ];
              }
            : null,
        isCloud: isCloud && !appending,
        queued: task is ImagesDownloadTask ? task.chapters!.toSet() : const {},
        isSingleArchive: isSingleArchive,
        singleVolume: singleVolume,
        existingAsImages: isCloud && localComic != null
            ? cloudOriginal == null
            : null,
        finishSelect: (value) => selection = value,
        downloaded: {
          ...?localComic?.downloadedChapters,
          if (appending) ...?localComic?.incompleteChapters.keys,
        },
      ),
    );
    if (selection == null || !context.mounted) return;
  }
  final chosen = selection!;
  var selected = chosen.chapters;
  // 选章期间可能跨过旧任务的写库和出队。等交接结束后重新核对队列和书库。
  var current = manager.downloadFor(comic.id, type, includeFinishing: true);
  if (current is ImagesDownloadTask && current.isPublishing) {
    await current.pendingCleanup;
    if (!context.mounted) return;
    current = manager.downloadFor(comic.id, type);
  }
  if (current != null) {
    if (current is ImagesDownloadTask &&
        selected != null &&
        (!isCloud || chosen.asImages)) {
      try {
        final count = await current.appendChapters(comic, selected);
        if (!context.mounted) return;
        if (count > 0) {
          context.showMessage(
            message: 'Added @count chapters to the download queue'.tlParams({
              'count': count,
            }),
          );
          return;
        }
      } catch (error, stack) {
        Log.error('Download checkpoint', error, stack);
        if (context.mounted) {
          context.showMessage(message: 'Failed to save the download queue'.tl);
        }
        return;
      }
    }
    context.showMessage(message: "The comic is downloading".tl);
    return;
  }
  if (task is ImagesDownloadTask && !task.canAppendChapters) {
    context.showMessage(message: "The comic is downloading".tl);
    return;
  }
  if (selected != null) {
    final saved = manager.find(comic.id, type);
    if (saved != null &&
        isCloud &&
        chosen.asImages != (saved.cloudOriginal == null)) {
      context.showMessage(message: "The comic is downloaded".tl);
      return;
    }
    final unavailable = {
      ...?saved?.downloadedChapters,
      if (appending) ...?saved?.incompleteChapters.keys,
    };
    selected = selected.where((id) => !unavailable.contains(id)).toList();
    if (selected.isEmpty) {
      context.showMessage(message: "The comic is downloaded".tl);
      return;
    }
  }
  manager.addTask(
    createComicDownloadTask(
      source: source,
      comicId: comic.id,
      comic: comic,
      chapters: selected,
      asImages: chosen.asImages,
    ),
  );
  context.showMessage(message: manager.downloadAddedMessage);
}

class DownloadAsImagesTile extends StatelessWidget {
  const DownloadAsImagesTile({
    super.key,
    required this.value,
    required this.onChanged,
    this.hasWebsiteSources = false,
    this.formatConflict,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final bool hasWebsiteSources;
  final String? formatConflict;

  @override
  Widget build(BuildContext context) {
    final help =
        'Check to save the comic as images only, or leave unchecked to download the original comic files (such as JPG, ZIP, or PDF)'
            .tl;
    return ListTile(
      title: SettingTitle(
        title: 'Download as images'.tl,
        help: hasWebsiteSources
            ? "$help\n\n${'This setting only applies to cloud library comics.'.tl}"
            : help,
      ),
      subtitle: formatConflict == null ? null : Text(formatConflict!),
      trailing: ExcludeFocus(
        child: Checkbox(
          value: value,
          onChanged: (checked) => onChanged(checked == true),
        ),
      ),
      onTap: () => onChanged(!value),
    );
  }
}

class _SelectDownloadChapter extends StatefulWidget {
  const _SelectDownloadChapter({
    required this.chapters,
    required this.loadEpubChapters,
    required this.isCloud,
    required this.isSingleArchive,
    required this.singleVolume,
    required this.existingAsImages,
    required this.finishSelect,
    required this.downloaded,
    required this.queued,
  });

  final List<_ChapterOption>? chapters;
  final Future<List<_ChapterOption>> Function(CancelToken)? loadEpubChapters;
  final bool isCloud;
  final bool isSingleArchive;
  final _SingleVolume? singleVolume;
  final bool? existingAsImages;
  final void Function(_DownloadSelection) finishSelect;
  final Set<String> downloaded;
  final Set<String> queued;

  @override
  State<_SelectDownloadChapter> createState() => _SelectDownloadChapterState();
}

class _SelectDownloadChapterState extends State<_SelectDownloadChapter>
    with SingleTickerProviderStateMixin {
  final _selected = <String>{};
  final _scrollController = ScrollController();
  final _viewportKey = GlobalKey();
  late final Ticker _autoScrollTicker;
  List<_ChapterOption>? _epubChapters;
  List<_ChapterOption>? get _options => _epubChapters ?? widget.chapters;
  CancelToken? _catalogToken;
  Set<String>? _available;
  Set<String> get _downloadable => _available ??= {
    for (final chapter in _options ?? const <_ChapterOption>[])
      if (!_isDownloaded(chapter.id) && !widget.queued.contains(chapter.id))
        chapter.id,
  };
  bool _asImages = false;
  bool? _dragSelecting;
  int? _dragIndex;
  Offset? _dragPosition;
  Duration _lastScrollTick = Duration.zero;

  @override
  void initState() {
    super.initState();
    _asImages = widget.queued.isNotEmpty;
    _autoScrollTicker = createTicker(_scrollAtEdge);
  }

  bool get _formatMismatch =>
      widget.existingAsImages != null && widget.existingAsImages != _asImages;

  String? get _formatConflictMessage {
    if (!_formatMismatch) return null;
    return (widget.existingAsImages == true
            ? 'This comic is already saved as images. Enable Download as images to add more.'
            : 'This comic already has original downloads. Clear Download as images to add more.')
        .tl;
  }

  bool get _wholeFile => widget.isSingleArchive && !_asImages;

  Set<String> get _selectableIds =>
      _formatMismatch || _wholeFile ? const {} : _downloadable;

  RenderBox? get _viewport =>
      _viewportKey.currentContext?.findRenderObject() as RenderBox?;

  bool _isDownloaded(String id) => _epubChapters != null
      ? widget.downloaded.contains(id)
      : widget.singleVolume?.downloaded ?? widget.downloaded.contains(id);

  int? _chapterAt(Offset position, {bool clampToViewport = false}) {
    final viewport = _viewport;
    if (viewport == null || viewport.size.isEmpty) return null;
    var point = viewport.globalToLocal(position);
    if (clampToViewport) {
      point = Offset(
        point.dx.clamp(0.0, viewport.size.width - 0.01),
        point.dy.clamp(0.0, viewport.size.height - 0.01),
      );
    }
    final result = BoxHitTestResult();
    viewport.hitTest(result, position: point);
    for (final entry in result.path) {
      final target = entry.target;
      if (target is RenderMetaData) {
        if (target.metaData case (chapterIndex: final int index)) return index;
      }
    }
    return null;
  }

  void _startDrag(LongPressStartDetails details) {
    final index = _chapterAt(details.globalPosition);
    if (index == null) return;
    final id = _options![index].id;
    if (!_selectableIds.contains(id)) return;
    _dragSelecting = !_selected.contains(id);
    _moveDrag(details.globalPosition);
  }

  void _moveDrag(Offset position) {
    if (_dragSelecting == null) return;
    _dragPosition = position;
    _applyDrag(position);
    if (_edgeVelocity(position) == 0) {
      _autoScrollTicker.stop();
    } else if (!_autoScrollTicker.isActive) {
      _lastScrollTick = Duration.zero;
      _autoScrollTicker.start();
    }
  }

  void _applyDrag(Offset position) {
    final select = _dragSelecting;
    final index = _chapterAt(position, clampToViewport: true);
    if (select == null || index == null || index == _dragIndex) return;
    final previous = _dragIndex ?? index;
    _dragIndex = index;
    final chapters = _options!;
    final selectable = _selectableIds;
    var changed = false;
    final end = math.max(previous, index);
    for (var i = math.min(previous, index); i <= end; i++) {
      final id = chapters[i].id;
      if (selectable.contains(id)) {
        changed =
            (select ? _selected.add(id) : _selected.remove(id)) || changed;
      }
    }
    if (changed) setState(() {});
  }

  double _edgeVelocity(Offset position) {
    final viewport = _viewport;
    if (viewport == null || viewport.size.isEmpty) return 0;
    final y = viewport.globalToLocal(position).dy;
    final zone = math.min(56.0, viewport.size.height / 3);
    final top = (1 - y / zone).clamp(0.0, 1.0);
    final bottom = (1 - (viewport.size.height - y) / zone).clamp(0.0, 1.0);
    return (bottom - top) * 640;
  }

  void _scrollAtEdge(Duration elapsed) {
    final pointer = _dragPosition;
    if (pointer == null || !_scrollController.hasClients) {
      _autoScrollTicker.stop();
      return;
    }
    final seconds = ((elapsed - _lastScrollTick).inMicroseconds / 1000000)
        .clamp(0.0, 0.05);
    _lastScrollTick = elapsed;
    if (seconds == 0) return;
    final position = _scrollController.position;
    final next = (position.pixels + _edgeVelocity(pointer) * seconds).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (next == position.pixels) {
      _autoScrollTicker.stop();
      return;
    }
    position.jumpTo(next);
    // The viewport may lay out new rows after moving the scroll position.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final pointer = _dragPosition;
      if (mounted && pointer != null) _applyDrag(pointer);
    });
  }

  void _stopDrag() {
    _autoScrollTicker.stop();
    _dragSelecting = null;
    _dragIndex = null;
    _dragPosition = null;
  }

  @override
  void dispose() {
    _catalogToken?.cancel();
    _stopDrag();
    _autoScrollTicker.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _invertSelection() {
    final inverted = _selectableIds.difference(_selected);
    setState(
      () => _selected
        ..clear()
        ..addAll(inverted),
    );
  }

  void _changeFormat(bool asImages) async {
    _stopDrag();
    if (_catalogToken != null) return;
    final load = widget.loadEpubChapters;
    if (asImages && load != null && _epubChapters == null) {
      final token = CancelToken();
      setState(() => _catalogToken = token);
      try {
        final options = await load(token);
        if (!mounted) return;
        _epubChapters = options;
        _available = null;
      } catch (error) {
        if (mounted) context.showMessage(message: error.toString());
        return;
      } finally {
        if (mounted) setState(() => _catalogToken = null);
      }
    }
    setState(() {
      _asImages = asImages;
      _selected.retainAll(_selectableIds);
    });
  }

  void _submit(List<String>? chapters) {
    final conflict = _formatConflictMessage;
    if (conflict != null) {
      context.showMessage(message: conflict);
      return;
    }
    widget.finishSelect((asImages: _asImages, chapters: chapters));
    context.pop();
  }

  @override
  Widget build(BuildContext context) {
    final chapters = _wholeFile ? null : _options;
    final selectable = _selectableIds;
    final selected = _selected.intersection(selectable);
    final volume = _asImages && _epubChapters != null
        ? null
        : widget.singleVolume;
    final rowCount = chapters?.length ?? (volume == null ? 0 : 1);
    final modern = context.modernTheme != null;
    return Scaffold(
      appBar: Appbar(
        title: Text("Download".tl),
        backgroundColor: modern
            ? null
            : context.colorScheme.surfaceContainerLow,
      ),
      body: PageContent(
        maxWidth: 760,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_catalogToken != null) const LinearProgressIndicator(),
            if (chapters != null)
              Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: modern ? 24 : 16,
                  vertical: modern ? 8 : 0,
                ),
                child: Wrap(
                  spacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        'Selected @count chapters'.tlParams({
                          'count': selected.length,
                        }),
                      ),
                    ),
                    TextButton(
                      onPressed: selectable.isEmpty ? null : _invertSelection,
                      child: Text('Invert Selection'.tl),
                    ),
                    TextButton(
                      onPressed: selected.isEmpty
                          ? null
                          : () => setState(_selected.clear),
                      child: Text('Clear selection'.tl),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: Listener(
                onPointerCancel: (_) => _stopDrag(),
                child: GestureDetector(
                  key: _viewportKey,
                  excludeFromSemantics: true,
                  onLongPressStart: _startDrag,
                  onLongPressMoveUpdate: (details) =>
                      _moveDrag(details.globalPosition),
                  onLongPressEnd: (_) => _stopDrag(),
                  onLongPressCancel: _stopDrag,
                  child: ListView.builder(
                    controller: _scrollController,
                    padding: modern
                        ? const EdgeInsets.only(bottom: 12)
                        : EdgeInsets.zero,
                    itemCount: rowCount + (widget.isCloud ? 1 : 0),
                    itemBuilder: (context, i) {
                      if (widget.isCloud && i == 0) {
                        return ModernPanel(
                          child: DownloadAsImagesTile(
                            value: _asImages,
                            onChanged: _changeFormat,
                            formatConflict: _downloadable.isEmpty
                                ? null
                                : _formatConflictMessage,
                          ),
                        );
                      }
                      if (chapters == null) {
                        return ModernPanel(
                          child: ListTile(
                            title: Text(volume!.title),
                            subtitle: volume.downloaded
                                ? Text('Downloaded'.tl)
                                : null,
                          ),
                        );
                      }
                      final index = widget.isCloud ? i - 1 : i;
                      final chapter = chapters[index];
                      final downloaded = _isDownloaded(chapter.id);
                      final queued = widget.queued.contains(chapter.id);
                      final group = chapter.group;
                      return MetaData(
                        metaData: (chapterIndex: index),
                        behavior: HitTestBehavior.translucent,
                        child: PanelListItem(
                          index: index,
                          count: rowCount,
                          child: CheckboxListTile(
                            title: Text(chapter.title),
                            subtitle: queued
                                ? Text('Already queued'.tl)
                                : volume != null && downloaded
                                ? Text('Downloaded'.tl)
                                : group == null
                                ? null
                                : Text(group),
                            value:
                                downloaded ||
                                queued ||
                                selected.contains(chapter.id),
                            onChanged: !selectable.contains(chapter.id)
                                ? null
                                : (checked) {
                                    setState(() {
                                      if (checked == true) {
                                        _selected.add(chapter.id);
                                      } else {
                                        _selected.remove(chapter.id);
                                      }
                                    });
                                  },
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
            if (volume == null && chapters != null && _downloadable.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Text(
                  widget.queued.isEmpty
                      ? "All chapters downloaded".tl
                      : "All chapters downloaded or queued".tl,
                ),
              ),
            Container(
              height: modern ? null : 50,
              padding: modern ? const EdgeInsets.symmetric(vertical: 8) : null,
              decoration: BoxDecoration(
                color: modern ? context.colorScheme.surfaceContainerLow : null,
                border: Border(
                  top: BorderSide(color: context.colorScheme.outlineVariant),
                ),
              ),
              child: Row(
                children: [
                  const SizedBox(width: 16),
                  if (chapters != null) ...[
                    Expanded(
                      child: TextButton(
                        onPressed: selectable.isEmpty
                            ? null
                            : () => _submit(selectable.toList()),
                        child: Text("Download All".tl),
                      ),
                    ),
                    const SizedBox(width: 16),
                  ],
                  Expanded(
                    child: FilledButton(
                      onPressed:
                          _catalogToken != null ||
                              (chapters == null
                                  ? volume?.downloaded == true
                                  : selected.isEmpty)
                          ? null
                          : () => _submit(
                              chapters == null ? null : selected.toList(),
                            ),
                      child: Text(
                        (chapters != null
                                ? "Download Selected"
                                : _wholeFile
                                ? "Download original file"
                                : "Download")
                            .tl,
                      ),
                    ),
                  ),
                  const SizedBox(width: 16),
                ],
              ),
            ),
            SizedBox(height: MediaQuery.of(context).padding.bottom),
          ],
        ),
      ),
    );
  }
}
