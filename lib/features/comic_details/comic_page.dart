import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/image.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/comic_details/action_button.dart';
import 'package:venera_plus/features/comic_details/actions.dart';
import 'package:venera_plus/features/comic_details/chapters.dart';
import 'package:venera_plus/features/comic_details/comments_preview.dart';
import 'package:venera_plus/features/comic_details/cover_viewer.dart';
import 'package:venera_plus/features/comic_details/last_reading.dart';
import 'package:venera_plus/features/comic_details/recommendations.dart';
import 'package:venera_plus/features/comic_details/thumbnails.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/follow_updates/follow_updates.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'package:venera_plus/foundation/image_provider/cover_image_cache.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/features/search/search.dart' show libraryTagLabel;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/network/cloudflare.dart';
import 'package:venera_plus/routing/cloudflare.dart';

bool _isReadOnlyComicInfoNamespace(String namespace) {
  final key = namespace.trim().toLowerCase();
  const readOnlyNamespaces = {
    'views',
    'view',
    'view count',
    'view_count',
    'viewcount',
    '浏览量',
    '浏览次数',
    '观看数',
    '觀看數',
    '阅读量',
    '閱讀量',
    '更新',
    '最後更新',
    '最后更新',
    'update',
    'last update',
  };
  return readOnlyNamespaces.contains(key);
}

@visibleForTesting
bool isReadOnlyComicInfoNamespaceForTesting(String namespace) {
  return _isReadOnlyComicInfoNamespace(namespace);
}

class ComicPage extends StatefulWidget {
  const ComicPage({
    super.key,
    required this.id,
    required this.sourceKey,
    this.comicType,
    this.cover,
    this.loadingCover,
    this.preferListCover = true,
    this.listPreview,
    this.title,
    this.heroID,
    this.selectSource = false,
    this.isCurrentSource = false,
    this.continueReading = false,
    this.initialReaderPage,
  });

  final String id;

  final String sourceKey;
  final ComicType? comicType;

  final String? cover;

  final ImageProvider? loadingCover;

  /// 只有列表传入的图片会继续作为详情封面。
  final bool preferListCover;

  /// 列表摘要仅供加载时展示，不能作为阅读或收藏的详情数据。
  final Comic? listPreview;

  final String? title;

  final int? heroID;
  final bool selectSource;
  final bool isCurrentSource;
  final bool continueReading;

  /// 外部图库链接指定的阅读页码，从 1 开始。
  final int? initialReaderPage;

  @override
  State<ComicPage> createState() => _ComicPageState();
}

class _ComicPageState extends LoadingState<ComicPage, ComicDetails>
    with ComicPageActions {
  @override
  int get maxAutoRetries => 0;

  @override
  History? history;

  late HistoryManager _historyManager;
  _HistoryProgress? _historyProgress;
  ModalRoute<dynamic>? _route;
  bool _tickerModeEnabled = true;
  bool _needsHistoryRefresh = false;
  bool _openedLinkPage = false;
  int _coverRevision = 0;
  bool _isSavingCover = false;
  Key? _tintCover;
  Object? _tintRequest;
  Color? _coverTint;

  bool get _isVisible => _tickerModeEnabled && (_route?.isCurrent ?? true);

  @override
  LocalComic? get localComic => switch (data) {
    _LocalComicDetails(:final localComic) => localComic,
    _ => null,
  };

  bool _watchingLocalDetails = false;
  bool _startedLocalRefresh = false;
  RemoteLibraryEngine? _remoteDetailsEngine;
  ({Object snapshot, ComicDetails details})? _cachedRemoteDetails;
  String? _sourceLoadError;
  bool _showingCached = false;

  @override
  bool get showingCachedDetails => _showingCached;

  bool showAppbarTitle = false;

  final scrollController = ScrollController();

  bool _showTopFab = false;

  @override
  void onReadEnd() => _onHistoryChanged();

  ComicType get _historyType =>
      widget.comicType ?? ComicType.fromKey(widget.sourceKey);

  bool _refreshHistory() {
    _needsHistoryRefresh = false;
    final current = _historyManager.find(widget.id, _historyType);
    final changed = !(_historyProgress?.matches(current) ?? current == null);
    history = current;
    if (changed) {
      _historyProgress = current == null ? null : _HistoryProgress(current);
    }
    return changed;
  }

  void _onHistoryChanged() {
    if (!mounted) return;
    _needsHistoryRefresh = true;
    if (_isVisible && _refreshHistory()) {
      update();
    }
  }

  void _rememberHistory(History? current) {
    _needsHistoryRefresh = false;
    history = current;
    _historyProgress = current == null ? null : _HistoryProgress(current);
  }

  @override
  Widget buildLoading() {
    var image = widget.loadingCover;
    if (image == null) {
      image = LocalManager().findIndexedCover(widget.id, _historyType);
      final cover = _listCover ?? widget.cover;
      if (image == null && cover != null && cover.trim().isNotEmpty) {
        image = CachedImageProvider(
          cover,
          sourceKey: widget.sourceKey,
          cid: widget.id,
        );
      }
    }
    if (context.modernTheme != null) {
      return Scaffold(body: _modernBody(image, loading: true));
    }
    return _ComicPageLoadingPlaceHolder(
      cover: image,
      title: widget.title,
      preview: widget.listPreview,
      heroID: widget.heroID,
    );
  }

  @override
  void initState() {
    _historyManager = HistoryManager();
    _historyManager.addListener(_onHistoryChanged);
    scrollController.addListener(onScroll);
    ComicSourceManager().addListener(_onComicSourcesChanged);
    _onComicSourcesChanged();
    super.initState();
  }

  @override
  void didUpdateWidget(covariant ComicPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.sourceKey != oldWidget.sourceKey ||
        widget.id != oldWidget.id ||
        widget.comicType != oldWidget.comicType ||
        widget.selectSource != oldWidget.selectSource) {
      _openedLinkPage = false;
      _cachedRemoteDetails = null;
      _resetDetails();
      _onComicSourcesChanged();
    }
  }

  void _resetDetails() {
    resetSourceActions();
    _scriptSession = null;
    data = null;
    _sourceLoadError = null;
    _showingCached = false;
    if (_watchingLocalDetails) {
      LocalManager().coverChanges.removeListener(_onLocalDetailsChanged);
      _watchingLocalDetails = false;
    }
    _startedLocalRefresh = false;
    retry();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    // The root reader can cover a details page on the nested main navigator.
    _tickerModeEnabled = TickerMode.valuesOf(context).enabled;
    if (_isVisible && _scriptSessionChanged) _resetDetails();
    if (_isVisible && _needsHistoryRefresh) _refreshHistory();
    _openInitialReaderPage();
  }

  @override
  void dispose() {
    _historyManager.removeListener(_onHistoryChanged);
    ComicSourceManager().removeListener(_onComicSourcesChanged);
    _remoteDetailsEngine?.contentVersion.removeListener(
      refreshCachedRemoteDetails,
    );
    if (_watchingLocalDetails) {
      LocalManager().coverChanges.removeListener(_onLocalDetailsChanged);
    }
    scrollController.dispose();
    super.dispose();
  }

  @override
  void update() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void applyRemoteCoverUpdate({String? cover, ComicDetails? details}) {
    if (!mounted) return;
    setState(() {
      if (details != null) {
        data = details;
      } else if (cover != null && data != null && data!.cover != cover) {
        data = data!.copyWith(cover: cover);
      }
      _coverRevision++;
    });
  }

  @override
  Future<void> refreshDetails({bool coverOnly = false}) async {
    // 刷新封面时跳过收藏元数据刷新与阅读进度校正。
    final source = comicSource;
    if (coverOnly && source == null) return;
    final generation = loadGeneration;
    final favorites = networkFavorites;
    final favoriteRevision = favorites.revision;
    final res = coverOnly
        ? await source!.loadComicInfoForReading(comic.id, refresh: true)
        : await loadData();
    if (!mounted || generation != loadGeneration) return;
    if (res.success) {
      data = res.data;
      if (!coverOnly) {
        onDataLoaded(
          refreshFavorite:
              identical(favorites, networkFavorites) &&
              favoriteRevision == favorites.revision,
        );
      }
      setState(() {
        if (coverOnly) _coverRevision++;
      });
    } else {
      context.showMessage(message: (res.errorMessage ?? 'Error').tl);
    }
  }

  @override
  ComicDetails get comic => data!;

  void onScroll() {
    final position = scrollController.position;
    final offset = position.pixels - position.minScrollExtent;
    final showTopFab = offset > 240;
    final showTitle = offset > 100;
    if (showTopFab == _showTopFab && showTitle == showAppbarTitle) return;
    setState(() {
      _showTopFab = showTopFab;
      showAppbarTitle = showTitle;
    });
  }

  @override
  Widget buildContent(BuildContext context, ComicDetails data) {
    return Scaffold(
      bottomNavigationBar: widget.selectSource
          ? SafeArea(
              minimum: const EdgeInsets.all(16),
              child: FilledButton.icon(
                key: const Key('use-comic-source'),
                icon: const Icon(Icons.swap_horiz),
                label: Text(
                  widget.isCurrentSource
                      ? 'Current source'.tl
                      : 'Use this source'.tl,
                ),
                onPressed: widget.isCurrentSource
                    ? null
                    : () => context.pop(data),
              ),
            )
          : null,
      floatingActionButton: AnimatedScrollFab(
        visible: _showTopFab,
        child: FloatingActionButton(
          tooltip: 'Back to top'.tl,
          heroTag: 'comic_details_top_fab',
          onPressed: () {
            if (context.modernTheme != null &&
                AnimationPolicy.reduceMotionOf(context)) {
              scrollController.jumpTo(
                scrollController.position.minScrollExtent,
              );
              return;
            }
            scrollController.animateTo(
              scrollController.position.minScrollExtent,
              duration: const Duration(milliseconds: 200),
              curve: Curves.ease,
            );
          },
          child: const Icon(Icons.arrow_upward),
        ),
      ),
      body: context.modernTheme != null
          ? _modernBody(_coverImage, loading: false)
          : SmoothCustomScrollView(
              controller: scrollController,
              slivers: [
                ...buildTitle(),
                if (!widget.selectSource) buildActions(),
                ..._detailsSlivers(),
                SliverPadding(
                  padding: EdgeInsets.only(
                    bottom: context.padding.bottom + 80,
                  ), // Add additional padding for FAB
                ),
              ],
            ),
    );
  }

  List<Widget> _detailsSlivers() => [
    buildDescription(),
    buildInfo(),
    buildChapters(),
    if (!widget.selectSource && localComic == null && !_showingCached) ...[
      buildComments(),
      buildThumbnails(),
      buildRecommend(),
    ],
  ];

  Future<void> _sampleCover(Key key, ui.Image frame) async {
    // Hero 飞行和窗口跨过断点都可能重新挂载同一张封面。
    if (!mounted || key != _tintCover || _tintRequest != null) return;
    final request = _tintRequest = Object();
    final ByteData? bytes;
    ui.Picture? picture;
    ui.Image? sample;
    try {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawImageRect(
        frame,
        Rect.fromLTWH(0, 0, frame.width.toDouble(), frame.height.toDouble()),
        const Rect.fromLTWH(0, 0, 8, 8),
        Paint()..filterQuality = FilterQuality.low,
      );
      picture = recorder.endRecording();
      sample = await picture.toImage(8, 8);
      if (!mounted || request != _tintRequest) return;
      bytes = await sample.toByteData(format: ui.ImageByteFormat.rawRgba);
    } catch (_) {
      // 渲染后端无法回读像素时沿用主题渐变。
      return;
    } finally {
      sample?.dispose();
      picture?.dispose();
    }
    if (bytes == null || !mounted || request != _tintRequest) return;
    // 降低白底、黑边和灰阶线稿的权重，只让彩色区域影响衬底。
    var red = 0, green = 0, blue = 0, total = 0;
    for (var i = 0; i < bytes.lengthInBytes; i += 4) {
      if (bytes.getUint8(i + 3) < 200) continue;
      final r = bytes.getUint8(i);
      final g = bytes.getUint8(i + 1);
      final b = bytes.getUint8(i + 2);
      final weight =
          math.max<int>(r, math.max(g, b)) - math.min<int>(r, math.min(g, b));
      if (weight < 24) continue;
      red += r * weight;
      green += g * weight;
      blue += b * weight;
      total += weight;
    }
    if (total == 0) return;
    setState(() {
      _coverTint = Color.fromARGB(
        255,
        red ~/ total,
        green ~/ total,
        blue ~/ total,
      );
    });
  }

  Widget _modernBody(ImageProvider? image, {required bool loading}) {
    final modern = context.modernTheme!;
    final colors = context.colorScheme;
    final preview = loading ? widget.listPreview : null;
    final title = loading ? widget.title?.trim() : comic.title;
    final subtitle = loading ? preview?.subtitle?.trim() : comic.subTitle;
    final previewSource = preview == null
        ? null
        : ComicSource.find(preview.sourceKey);
    final sourceLabel = loading ? previewSource?.name ?? '' : _sourceLabel;
    final showActions = !widget.selectSource;
    final reduced = AnimationPolicy.reduceMotionOf(context);
    final eInk = AnimationPolicy.disabledOf(context);
    final coverKey = ValueKey((image, _coverRevision));
    if (coverKey != _tintCover) {
      _tintCover = coverKey;
      _tintRequest = null;
      _coverTint = null;
    }
    final tint = eInk ? colors.primary : _coverTint ?? colors.primary;
    final tintDuration = AnimationPolicy.durationOf(
      context,
      ModernTheme.selection,
    );
    Widget placeholder(double width, double height) => Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: colors.surfaceContainer,
        borderRadius: BorderRadius.circular(modern.controlRadius),
      ),
    );

    // 让加载和正文共用封面位置，入场动画只作用于新出现的内容。
    Widget reveal(Widget child) {
      if (loading || reduced) return child;
      return TweenAnimationBuilder<double>(
        duration: ModernTheme.switchPage,
        curve: ModernTheme.ease,
        tween: Tween(begin: 0, end: 1),
        builder: (context, t, child) => Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, (1 - t) * 6),
            child: child,
          ),
        ),
        child: child,
      );
    }

    Widget layout(BuildContext context, BoxConstraints size) {
      final wide = size.maxWidth >= 820 && size.maxHeight >= 400;
      final coverWidth = wide
          ? 160.0
          : (size.maxWidth * .30).clamp(64.0, 132.0).toDouble();
      final cover = Hero(
        tag: 'cover${widget.heroID}',
        child: Container(
          width: coverWidth,
          height: coverWidth / .72,
          clipBehavior: Clip.antiAlias,
          decoration: modernComicCoverDecoration(context),
          child: image == null
              ? const SizedBox()
              : AnimatedImage(
                  key: coverKey,
                  image: image,
                  onFirstFrame: eInk
                      ? null
                      : (frame) => _sampleCover(coverKey, frame),
                  cacheWidth: comicCoverCacheWidth(
                    MediaQuery.devicePixelRatioOf(context),
                  ),
                  width: double.infinity,
                  height: double.infinity,
                  fit: BoxFit.cover,
                ),
        ),
      );
      final canOpenCover = !loading && image != null;
      final artwork = ModernPress(
        liftOnHover: true,
        child: GestureDetector(
          onTap: canOpenCover ? () => _viewCover(context) : null,
          onLongPress: canOpenCover ? () => _saveCover(context) : null,
          child: cover,
        ),
      );
      final mobile = switch (Theme.of(context).platform) {
        TargetPlatform.android || TargetPlatform.iOS => true,
        _ => false,
      };
      final stacked =
          !mobile &&
          (wide ||
              size.maxWidth < 360 ||
              MediaQuery.textScalerOf(context).scale(15) > 20);
      final buttons = !showActions
          ? const SizedBox.shrink()
          : loading
          ? placeholder(double.infinity, stacked ? 104 : 48)
          : reveal(_mainActions(stacked: stacked, mobile: mobile));
      final backdrop = BoxDecoration(
        borderRadius: BorderRadius.circular(modern.panelRadius),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.alphaBlend(
              tint.withValues(alpha: !eInk && _coverTint != null ? .17 : .10),
              colors.surfaceContainerLow,
            ),
            colors.surfaceContainerLow,
          ],
        ),
      );
      final heading = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (title != null && (!loading || title.isNotEmpty))
            SelectableText(title, style: _comicTitleStyle(context))
          else
            placeholder(200, 26),
          if (subtitle != null && subtitle.isNotEmpty)
            SelectableText(
              subtitle,
              style: ts.s14.copyWith(color: colors.onSurfaceVariant),
            ).paddingTop(6),
          const SizedBox(height: 10),
          if (loading && sourceLabel.isEmpty)
            placeholder(84, 20)
          else
            Text(
              sourceLabel,
              style: ts.s12.copyWith(
                color: colors.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
        ],
      );
      final header = SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AnimatedContainer(
              duration: tintDuration,
              curve: ModernTheme.ease,
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              padding: const EdgeInsets.all(16),
              decoration: backdrop,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (wide)
                    heading
                  else if (size.maxWidth < 250) ...[
                    Center(child: artwork),
                    const SizedBox(height: 12),
                    heading,
                  ] else
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        artwork,
                        const SizedBox(width: 16),
                        Expanded(child: heading),
                      ],
                    ),
                  if (!wide && showActions) ...[
                    const SizedBox(height: 16),
                    buttons,
                  ],
                ],
              ),
            ),
            if (showActions) ...[
              if (loading)
                placeholder(216, 36).paddingHorizontal(16).paddingVertical(12)
              else ...[
                reveal(
                  Wrap(children: _secondaryActions()),
                ).paddingHorizontal(12).paddingTop(6),
                ..._readingStatus(),
              ],
            ],
          ],
        ),
      );
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 保持右侧滚动视图的层级，窗口跨过断点时保留目录分组和展开状态。
          SizedBox(
            width: wide ? 256 : 0,
            child: wide
                ? SingleChildScrollView(
                    primary: false,
                    padding: EdgeInsets.fromLTRB(
                      16,
                      8,
                      8,
                      16 + context.padding.bottom,
                    ),
                    child: AnimatedContainer(
                      duration: tintDuration,
                      curve: ModernTheme.ease,
                      decoration: backdrop,
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        children: [
                          artwork,
                          if (showActions) ...[
                            const SizedBox(height: 20),
                            buttons,
                          ],
                        ],
                      ),
                    ),
                  )
                : null,
          ),
          Expanded(
            child: SmoothCustomScrollView(
              controller: scrollController,
              slivers: [
                header,
                if (preview != null)
                  SliverToBoxAdapter(
                    child: _ComicListSummary(preview, previewSource),
                  ),
                if (loading)
                  SliverToBoxAdapter(
                    child: Center(
                      child: CircularProgressIndicator(
                        value: reduced ? .5 : null,
                        strokeWidth: 2.4,
                      ).fixWidth(24).fixHeight(24),
                    ).paddingTop(24),
                  )
                else
                  ..._detailsSlivers(),
                const SliverPadding(padding: EdgeInsets.only(bottom: 80)),
              ],
            ),
          ),
        ],
      );
    }

    return SafeArea(
      top: false,
      bottom: false,
      child: Column(
        children: [
          Appbar(
            title: AnimatedOpacity(
              opacity: showAppbarTitle ? 1 : 0,
              duration: AnimationPolicy.durationOf(
                context,
                ModernTheme.feedback,
              ),
              child: Text(title ?? ''),
            ),
            actions: [
              if (!loading && showActions)
                IconButton(
                  onPressed: showMoreActions,
                  tooltip: 'more'.tl,
                  icon: const Icon(Icons.more_horiz),
                ),
            ],
          ),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1240),
                child: LayoutBuilder(builder: layout),
              ),
            ),
          ),
        ],
      ),
    );
  }

  String get _sourceLabel => localComic?.comicType == ComicType.local
      ? 'Local Comics'.tl
      : (ComicSource.find(comic.sourceKey)?.name ?? '');

  Object? _detailsLoginToken;
  ComicSourceSession? _scriptSession;
  bool _retryingSession = false;
  int _likeRevisionAtLoad = 0;
  int _favoriteRevisionAtLoad = 0;

  bool get _scriptSessionChanged {
    final session = _scriptSession;
    return session != null && session != session.source.readingSession;
  }

  @override
  Future<Res<ComicDetails>> loadData() async {
    _showingCached = false;
    _rememberHistory(_historyManager.find(widget.id, _historyType));
    if (_historyType == ComicType.local) {
      return _loadLocalDetails();
    }
    final source = ComicSource.find(widget.sourceKey);
    if (source == null || source.loadComicInfo == null) {
      return _loadLocalDetails(sourceError: 'Comic source not found');
    }
    final generation = loadGeneration;
    final loginToken = source.loginToken;
    _scriptSession = source.filePath.isEmpty ? null : source.readingSession;
    bool isCurrent() =>
        mounted && generation == loadGeneration && !_scriptSessionChanged;
    final favorites = LocalFavoritesManager();
    isAddToLocalFav = favorites.isExist(widget.id, _historyType);
    _likeRevisionAtLoad = likeRevision;
    _favoriteRevisionAtLoad = data == null ? 0 : networkFavorites.revision;

    // 换源确认和外链定位依赖最新目录，不让缓存触发自动跳转或进度校正。
    final allowPreview =
        !widget.selectSource &&
        !widget.continueReading &&
        widget.initialReaderPage == null;
    void showCache(ComicDetails cached) {
      if (!isCurrent()) return;
      _showingCached = true;
      _sourceLoadError = null;
      data = cached;
      _rememberHistory(_historyManager.find(widget.id, _historyType));
      if (likeRevision == 0 && !isLiking) isLiked = cached.isLiked ?? false;
      final state = networkFavorites;
      if (state.revision == 0 && !state.hasPendingChanges) {
        isFavorite = cached.isFavorite ?? false;
        state.updateFavorite(isFavorite);
      }
      showLoadedData();
    }

    final onCached = allowPreview ? showCache : null;
    Res<ComicDetails> result;
    try {
      if (widget.selectSource ||
          (!isAddToLocalFav &&
              favorites.getUpdateState(widget.id, _historyType).isEmpty)) {
        result = await source.loadComicInfoForReading(
          widget.id,
          refresh: true,
          onCached: onCached,
        );
      } else {
        final refreshed = await refreshComic(
          widget.id,
          _historyType,
          onCached: onCached,
        );
        result = refreshed.details != null
            ? Res(refreshed.details)
            : Res.error(refreshed.errorMessage!);
      }
    } catch (error) {
      result = Res.error(error.toString());
    }
    if (!isCurrent()) {
      // 自动重新登录也可能更换会话，且不经过源管理页面。仅允许一次接续加载。
      if (mounted && generation == loadGeneration && !_retryingSession) {
        _retryingSession = true;
        _resetDetails();
      }
      return const Res.error('Comic source changed during loading.');
    }
    _retryingSession = false;
    if (result.error) {
      final fallback = _loadLocalDetails(sourceError: result.errorMessage!);
      if (fallback.error && _showingCached) {
        _sourceLoadError = result.errorMessage;
        return Res(comic);
      }
      return fallback;
    }
    if (widget.selectSource) return result;
    final catalog = readingCatalogFromComicChapters(result.data.chapters);
    if (catalog != null) {
      final current =
          _historyManager.find(widget.id, _historyType) ??
          History.fromModel(model: result.data, ep: 0, page: 0);
      try {
        await _historyManager.resolveReadingProgressCatalog(current, catalog);
      } catch (error) {
        return Res.error(error.toString());
      }
    }
    if (!isCurrent()) {
      return const Res.error('Comic source changed during loading.');
    }
    _showingCached = false;
    _sourceLoadError = null;
    _rememberHistory(_historyManager.find(widget.id, _historyType));
    _detailsLoginToken = loginToken;
    return result;
  }

  Res<ComicDetails> _loadLocalDetails({String? sourceError}) {
    if (!widget.selectSource) {
      final local = LocalManager().find(widget.id, _historyType);
      if (local != null) {
        _showingCached = false;
        _sourceLoadError = sourceError;
        return Res(_LocalComicDetails(local));
      }
    }
    return Res.error(sourceError ?? 'Local comic not found');
  }

  void _onLocalDetailsChanged() {
    if (!mounted) return;
    final previous = localComic;
    if (previous == null) return;
    final current = LocalManager().find(previous.id, previous.comicType);
    if (current == null ||
        (current.comicType == ComicType.local &&
            current.createdAt != previous.createdAt)) {
      setState(() => error = 'Local comic not found');
      return;
    }
    setState(() {
      error = null;
      data = _LocalComicDetails(current);
    });
  }

  void _onComicSourcesChanged() {
    if (_scriptSessionChanged) _resetDetails();
    invalidateStaleFavorites();
    final engine = widget.selectSource
        ? null
        : RemoteLibraryEngines.forSearch(widget.sourceKey);
    if (!identical(_remoteDetailsEngine, engine)) {
      _remoteDetailsEngine?.contentVersion.removeListener(
        refreshCachedRemoteDetails,
      );
      _remoteDetailsEngine = engine;
      engine?.contentVersion.addListener(refreshCachedRemoteDetails);
    }
    refreshCachedRemoteDetails();
  }

  @override
  void refreshCachedRemoteDetails() {
    if (!mounted || widget.selectSource || isUpdatingRemoteDetails) return;
    final previous = data;
    if (previous == null || previous is _LocalComicDetails) return;
    final previousCache = _cachedRemoteDetails;
    final cached = _remoteDetailsEngine?.cachedComicDetails(
      widget.id,
      previousSnapshot: previousCache?.snapshot,
    );
    if (cached == null) return;
    _cachedRemoteDetails = cached;
    final latest = cached.details;
    final coverChanged = latest.cover != previous.cover;
    // 首次对齐时保留来源返回的封面和页数，后续只响应缓存里的实际变化。
    final archiveDisplayChanged =
        previousCache != null &&
        (latest.cover != previousCache.details.cover ||
            latest.maxPage != previousCache.details.maxPage);
    if (latest.id != previous.id ||
        latest.sourceKey != previous.sourceKey ||
        latest.title != previous.title ||
        latest.description != previous.description ||
        archiveDisplayChanged ||
        !listEquals(latest.plainTags, previous.plainTags) ||
        latest.externalIds['bangumi'] != previous.externalIds['bangumi'] ||
        jsonEncode(latest.chapters?.toJson()) !=
            jsonEncode(previous.chapters?.toJson()) ||
        !mapEquals(latest.chapterPageCounts, previous.chapterPageCounts) ||
        !mapEquals(latest.chapterGroups, previous.chapterGroups)) {
      setState(() {
        if (coverChanged) _coverRevision++;
        data = latest;
      });
    }
  }

  Future<void> _refreshLocalDetails(LocalComic local) async {
    try {
      await LocalComicMetadata.refresh(local);
    } catch (error, stackTrace) {
      Log.error('Local comic metadata', error, stackTrace);
    }
  }

  @override
  void onDataLoaded({bool refreshFavorite = true}) {
    if (widget.selectSource || _showingCached) return;
    refreshCachedRemoteDetails();
    final local = localComic;
    if (local != null) {
      if (!_watchingLocalDetails) {
        LocalManager().coverChanges.addListener(_onLocalDetailsChanged);
        _watchingLocalDetails = true;
      }
      isAddToLocalFav = LocalFavoritesManager().isExist(
        local.id,
        local.comicType,
      );
      if (local.comicType == ComicType.local && !_startedLocalRefresh) {
        _startedLocalRefresh = true;
        unawaited(_refreshLocalDetails(local));
      }
    } else if (_watchingLocalDetails) {
      LocalManager().coverChanges.removeListener(_onLocalDetailsChanged);
      _watchingLocalDetails = false;
    }
    if (likeRevision == _likeRevisionAtLoad) {
      isLiked = comic.isLiked ?? false;
    }
    final favorites = networkFavorites;
    if (refreshFavorite &&
        favorites.revision == _favoriteRevisionAtLoad &&
        identical(_detailsLoginToken, comicSource?.loginToken)) {
      isFavorite = comic.isFavorite ?? false;
      favorites.updateFavorite(isFavorite);
      final source = comicSource;
      if (source != null &&
          source.isLogged &&
          source.favoriteData?.loadFolders != null) {
        unawaited(_refreshNetworkFavorite());
      }
    }
    if (local == null) resolveFavoriteSnapshot();
    if (widget.initialReaderPage case final page? when page > 0) {
      _openInitialReaderPage();
    } else if (widget.continueReading && history?.hasReadingProgress == true) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) read();
      });
    }
  }

  Future<void> _refreshNetworkFavorite() async {
    final generation = loadGeneration;
    final favorites = networkFavorites;
    final revision = favorites.revision;
    final result = await favorites.loadFolders();
    if (!mounted ||
        generation != loadGeneration ||
        !favorites.isCurrent ||
        !identical(favorites, networkFavorites) ||
        favorites.revision != revision ||
        result.error ||
        result.subData is! List) {
      return;
    }
    final selected = favorites.isFavorite == true;
    if (selected == isFavorite) return;
    setState(() => isFavorite = selected);
  }

  void _openInitialReaderPage() {
    final page = widget.initialReaderPage;
    if (_openedLinkPage ||
        widget.selectSource ||
        page == null ||
        page < 1 ||
        data == null ||
        !_isVisible) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _openedLinkPage || !_isVisible) return;
      _openedLinkPage = true;
      final maxPage = comic.maxPage;
      read(
        1,
        maxPage != null && maxPage > 0 ? page.clamp(1, maxPage).toInt() : page,
      );
    });
  }

  Iterable<Widget> buildTitle() sync* {
    final coverImage = _coverImage;
    yield SliverAppbar(
      title: AnimatedOpacity(
        opacity: showAppbarTitle ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 200),
        child: Text(comic.title),
      ),
      actions: [
        if (!widget.selectSource)
          IconButton(
            onPressed: showMoreActions,
            tooltip: 'more'.tl,
            icon: const Icon(Icons.more_horiz),
          ),
      ],
    );

    yield const SliverPadding(padding: EdgeInsets.only(top: 8));

    yield SliverLazyToBoxAdapter(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(width: 16),
          GestureDetector(
            onTap: () => _viewCover(context),
            onLongPress: () => _saveCover(context),
            child: Hero(
              tag: "cover${widget.heroID}",
              child: Container(
                decoration: BoxDecoration(
                  color: context.colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: [
                    BoxShadow(
                      color: context.colorScheme.outlineVariant,
                      blurRadius: 1,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
                height: 144,
                width: 144 * 0.72,
                clipBehavior: Clip.antiAlias,
                child: coverImage == null
                    ? const SizedBox()
                    : AnimatedImage(
                        key: ValueKey((coverImage, _coverRevision)),
                        image: coverImage,
                        cacheWidth: comicCoverCacheWidth(
                          MediaQuery.devicePixelRatioOf(context),
                        ),
                        width: double.infinity,
                        height: double.infinity,
                      ),
              ),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(comic.title, style: _comicTitleStyle(context)),
                if (comic.subTitle case final subtitle?
                    when subtitle.isNotEmpty)
                  SelectableText(subtitle, style: ts.s14).paddingVertical(4),
                Text(_sourceLabel, style: ts.s12),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget buildActions() {
    return SliverLazyToBoxAdapter(
      child: Column(
        children: [
          ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            children: _secondaryActions(),
          ).fixHeight(48),
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: _mainActions(),
            ),
          ).paddingHorizontal(16).paddingVertical(8),
          ..._readingStatus(),
          const Divider(),
        ],
      ).paddingTop(16),
    );
  }

  List<Widget> _secondaryActions() {
    final local = localComic;
    final source = comicSource;
    return [
      if (data!.isLiked != null)
        ComicDetailActionButton(
          icon: const Icon(Icons.favorite_border),
          activeIcon: const Icon(Icons.favorite),
          isActive: isLiked,
          text:
              ((data!.likesCount != null)
                      ? (data!.likesCount! + (isLiked ? 1 : 0))
                      : (isLiked ? 'Liked'.tl : 'Like'.tl))
                  .toString(),
          isLoading: isLiking,
          onPressed: likeOrUnlike,
          iconColor: context.useTextColor(Colors.red),
        ),
      ComicDetailActionButton(
        key: const Key('comic-detail-favorite'),
        icon: const Icon(Icons.bookmark_outline_outlined),
        activeIcon: const Icon(Icons.bookmark),
        isActive: isFavorite || isAddToLocalFav,
        text: 'Favorite'.tl,
        onPressed: openFavPanel,
        onLongPressed: quickFavorite,
        iconColor: context.useTextColor(Colors.purple),
      ),
      if (local == null || local.comicType == ComicType.local)
        ComicDetailActionButton(
          key: const Key('comic-detail-progress'),
          icon: const Icon(Icons.update),
          text: 'Progress'.tl,
          onPressed: openBangumiProgress,
          iconColor: context.useTextColor(Colors.orange),
        ),
      if (source?.commentsLoader != null)
        ComicDetailActionButton(
          icon: const Icon(Icons.comment),
          text: (comic.commentCount ?? 'Comments'.tl).toString(),
          onPressed: showComments,
          iconColor: context.useTextColor(Colors.green),
        ),
    ];
  }

  List<Widget> _readingStatus() {
    final modern = context.modernTheme;
    final hasUpdate = LocalFavoritesManager().hasNewUpdate(
      comic.id,
      comic.comicType,
    );
    return [
      if (_sourceLoadError case final sourceError?)
        Tooltip(
          message: sourceError.tl,
          child: _StatusPill(
            icon: _showingCached ? Icons.cached : Icons.download_done_rounded,
            iconColor: context.colorScheme.secondary,
            text: _showingCached
                ? 'Refresh failed. Showing cached details.'.tl
                : 'Showing downloaded details'.tl,
          ),
        ).toAlign(Alignment.centerLeft),
      if (hasUpdate)
        _StatusPill(
          icon: Icons.update,
          iconColor: modern == null
              ? context.useTextColor(Colors.deepOrange)
              : context.colorScheme.error,
          text: "Updated since last reading".tl,
        ).toAlign(Alignment.centerLeft),
      if (history != null)
        _StatusPill(
          icon: Icons.history,
          iconColor: modern == null
              ? context.useTextColor(Colors.teal)
              : context.colorScheme.onSurfaceVariant,
          text: lastReadingText(history!, comic.chapters),
        ).toAlign(Alignment.centerLeft),
    ];
  }

  Widget _mainActions({bool stacked = false, bool mobile = false}) {
    final modern = context.modernTheme;
    final labelSize = MediaQuery.textScalerOf(context).scale(15);
    final primaryStyle = modern == null
        ? null
        : FilledButton.styleFrom(
            minimumSize: const Size(0, 46),
            fixedSize: mobile
                ? Size.fromHeight(math.max(46, labelSize * 1.5 + 12))
                : null,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(modern.controlRadius),
            ),
            textStyle: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          );
    final secondaryStyle = primaryStyle?.copyWith(
      backgroundColor: WidgetStatePropertyAll(
        context.colorScheme.surfaceContainer,
      ),
      foregroundColor: WidgetStatePropertyAll(context.colorScheme.onSurface),
    );
    Widget buildMainButtonChild(IconData icon, String text) {
      final label = Text(text, maxLines: 1, overflow: TextOverflow.ellipsis);
      Widget content(bool showIcon) => Row(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        spacing: 8,
        children: [
          if (showIcon) Icon(icon, size: 20),
          Flexible(
            child: mobile
                ? FittedBox(fit: BoxFit.scaleDown, child: label)
                : label,
          ),
        ],
      );
      if (!mobile) return content(true);
      // 两侧使用同一宽度判断，窄屏或大字号时一起让出图标空间。
      return LayoutBuilder(
        builder: (_, constraints) =>
            content(constraints.maxWidth >= labelSize * 5 + 28),
      );
    }

    final hasHistory = history?.hasReadingProgress ?? false;
    final primary = FilledButton(
      style: primaryStyle,
      onPressed: hasHistory ? continueRead : read,
      child: buildMainButtonChild(
        hasHistory ? Icons.menu_book : Icons.play_circle_outline,
        hasHistory ? 'Continue'.tl : 'Read'.tl,
      ),
    );
    final canDownload = comicSource != null && _sourceLoadError == null;
    final canRetry =
        !canDownload &&
        _sourceLoadError != null &&
        ComicSource.find(widget.sourceKey)?.loadComicInfo != null;
    final challenge = canRetry
        ? CloudflareException.fromString(_sourceLoadError!)
        : null;
    final generation = loadGeneration;
    final secondary = canDownload || canRetry
        ? FilledButton.tonal(
            style: secondaryStyle,
            onPressed: canDownload
                ? download
                : challenge == null
                ? retry
                : () => passCloudflare(challenge, () {
                    if (mounted && generation == loadGeneration) retry();
                  }),
            child: buildMainButtonChild(
              canDownload ? Icons.download : Icons.refresh,
              canDownload
                  ? 'Download'.tl
                  : challenge == null
                  ? 'Retry'.tl
                  : 'Verify'.tl,
            ),
          )
        : null;
    if (stacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          primary,
          if (secondary != null) ...[const SizedBox(height: 8), secondary],
        ],
      );
    }
    final primaryFirst = modern != null && !mobile;
    return Row(
      spacing: modern == null ? 16 : 10,
      children: [
        if (primaryFirst) Expanded(flex: 3, child: primary),
        if (secondary != null)
          Expanded(flex: primaryFirst ? 2 : 1, child: secondary),
        if (!primaryFirst) Expanded(child: primary),
      ],
    );
  }

  Widget buildDescription() {
    if (comic.description == null || comic.description!.trim().isEmpty) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    if (context.modernTheme != null) {
      return SliverToBoxAdapter(
        child: _ModernDescription(
          key: ValueKey(comic.description),
          text: comic.description!,
        ),
      );
    }
    return SliverLazyToBoxAdapter(
      child: Column(
        children: [
          ListTile(title: Text("Description".tl)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SelectableText(comic.description!).fixWidth(double.infinity),
          ),
          const SizedBox(height: 16),
          const Divider(),
        ],
      ),
    );
  }

  Widget buildInfo() {
    final source = comicSource;
    final subjectId = localComic?.bangumiSubjectId;
    if (comic.tags.values.every((tags) => tags.isEmpty) &&
        comic.uploader == null &&
        comic.uploadTime == null &&
        comic.updateTime == null &&
        comic.maxPage == null &&
        subjectId == null) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }

    int i = 0;
    final enableTranslation =
        App.locale.languageCode == 'zh' && source?.enableTagsTranslate == true;

    Widget buildTag({
      required String text,
      String? namespace,
      bool isTitle = false,
    }) {
      Color color;
      if (isTitle && context.modernTheme != null) {
        color = context.colorScheme.primaryContainer;
      } else if (isTitle) {
        const colors = [
          Colors.blue,
          Colors.cyan,
          Colors.red,
          Colors.pink,
          Colors.purple,
          Colors.indigo,
          Colors.teal,
          Colors.green,
          Colors.lime,
          Colors.yellow,
        ];
        color = context.useBackgroundColor(colors[(i++) % (colors.length)]);
      } else {
        color = context.colorScheme.surfaceContainerLow;
      }

      final modern = context.modernTheme != null;
      final borderRadius = BorderRadius.circular(modern ? 8 : 12);

      final padding = EdgeInsets.symmetric(
        horizontal: modern ? 12 : 16,
        vertical: 6,
      );
      final label = namespace != null && enableTranslation
          ? TagsTranslation.translationTagWithNamespace(
              text,
              namespace.toLowerCase(),
            )
          : text;

      final tag = Text(
        label,
        style: modern
            ? TextStyle(
                color: isTitle
                    ? context.colorScheme.onPrimaryContainer
                    : context.colorScheme.onSurfaceVariant,
                fontWeight: isTitle ? FontWeight.w600 : FontWeight.w400,
                fontSize: 13,
              )
            : null,
      ).padding(padding);

      if (namespace != null && !_isReadOnlyComicInfoNamespace(namespace)) {
        return Builder(
          builder: (tagContext) {
            return Material(
              color: color,
              borderRadius: borderRadius,
              child: ClickInkWell(
                borderRadius: borderRadius,
                onTap: () => onTapTag(text, namespace),
                onLongPress: () => showTagMenu(text, namespace, tagContext),
                onSecondaryTapDown: (details) => showTagMenu(
                  text,
                  namespace,
                  tagContext,
                  location: details.globalPosition,
                ),
                child: tag,
              ),
            );
          },
        );
      } else {
        return Container(
          decoration: BoxDecoration(color: color, borderRadius: borderRadius),
          child: tag,
        );
      }
    }

    String formatTime(String time) {
      final value = time.trim();

      if (value.isEmpty) {
        return time;
      }

      DateTime? dateTime;

      final timestamp = int.tryParse(value);

      if (timestamp != null) {
        try {
          dateTime = DateTime.fromMillisecondsSinceEpoch(
            timestamp < 10000000000 ? timestamp * 1000 : timestamp,
          );
        } catch (_) {
          return time;
        }
      } else {
        dateTime = DateTime.tryParse(value);
      }

      if (dateTime == null) {
        return time;
      }

      final local = dateTime.toLocal();

      String twoDigits(int value) {
        return value.toString().padLeft(2, '0');
      }

      return '${local.year}-'
          '${twoDigits(local.month)}-'
          '${twoDigits(local.day)} '
          '${twoDigits(local.hour)}:'
          '${twoDigits(local.minute)}:'
          '${twoDigits(local.second)}';
    }

    Widget buildWrap({required List<Widget> children}) {
      return Wrap(
        runSpacing: 8,
        spacing: 8,
        children: children,
      ).paddingHorizontal(16).paddingBottom(8);
    }

    return SliverLazyToBoxAdapter(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (context.modernTheme == null)
            ListTile(title: Text("Information".tl))
          else
            Text(
              'Information'.tl,
              style: Theme.of(context).textTheme.titleMedium,
            ).padding(const EdgeInsets.fromLTRB(16, 20, 16, 12)),
          if (comic.stars != null)
            Row(
              children: [
                StarRating(
                  value: comic.stars!,
                  size: 24,
                  onTap: widget.selectSource || source == null
                      ? null
                      : starRating,
                ),
                const SizedBox(width: 8),
                Text(comic.stars!.toStringAsFixed(2)),
              ],
            ).paddingLeft(16).paddingVertical(8),
          for (var e in comic.tags.entries)
            buildWrap(
              children: [
                if (e.value.isNotEmpty)
                  buildTag(
                    text: source == null ? e.key.tl : e.key.ts(source.key),
                    isTitle: true,
                  ),
                for (var tag in e.value) buildTag(text: tag, namespace: e.key),
              ],
            ),
          if (comic.uploader != null)
            buildWrap(
              children: [
                buildTag(text: 'Uploader'.tl, isTitle: true),
                buildTag(text: comic.uploader!),
              ],
            ),
          if (comic.uploadTime != null)
            buildWrap(
              children: [
                buildTag(text: 'Upload Time'.tl, isTitle: true),
                buildTag(text: formatTime(comic.uploadTime!)),
              ],
            ),
          if (comic.updateTime != null)
            buildWrap(
              children: [
                buildTag(text: 'Update Time'.tl, isTitle: true),
                buildTag(text: formatTime(comic.updateTime!)),
              ],
            ),
          if (comic.maxPage != null)
            buildWrap(
              children: [
                buildTag(text: 'Pages'.tl, isTitle: true),
                buildTag(text: comic.maxPage.toString()),
              ],
            ),
          if (subjectId != null)
            buildWrap(
              children: [
                buildTag(text: 'Bangumi subject ID'.tl, isTitle: true),
                buildTag(text: '$subjectId'),
              ],
            ),
          const SizedBox(height: 12),
          if (context.modernTheme == null) const Divider(),
        ],
      ),
    );
  }

  Widget buildChapters() {
    final chapters = comic.chapters;
    if (chapters == null) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    final manager = LocalManager();
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) {
        final downloaded = localComic ?? manager.find(widget.id, _historyType);
        final hasDownload =
            downloaded != null && downloaded.comicType != ComicType.local;
        return ComicChaptersView(
          chapters: chapters,
          pageCounts: comic.chapterPageCounts,
          chapterGroups: comic.chapterGroups,
          history: history,
          downloadedChapters: hasDownload
              ? downloaded.downloadedChapters.toSet().difference(
                  downloaded.incompleteChapters.keys.toSet(),
                )
              : const {},
          readableChapters: hasDownload && localComic != null
              ? {
                  ...downloaded.downloadedChapters,
                  ...downloaded.incompleteChapters.keys,
                  ...?downloaded.cloudOriginal?.chapters.keys,
                }
              : null,
          readChapter: widget.selectSource
              ? null
              : (chapter, group) => read(chapter, null, group),
        );
      },
    );
  }

  Widget buildThumbnails() {
    final loader = comicSource?.loadComicThumbnail;
    if (comic.thumbnails == null && loader == null) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    return ComicThumbnails(
      comicId: comic.id,
      sourceKey: widget.sourceKey,
      initialThumbnails: comic.thumbnails ?? const [],
      loadComicThumbnail: loader,
      readPage: (page) => read(null, page),
    );
  }

  Widget buildRecommend() {
    final source = comicSource;
    if (comic.recommend == null && source?.loadRecommendations == null) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    return ComicRecommendations(
      comicId: comic.id,
      source: source,
      initialComics: comic.recommend,
    );
  }

  Widget buildComments() {
    if (comic.comments == null || comic.comments!.isEmpty) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    return ComicCommentsPreview(
      comments: comic.comments!,
      showMore: showComments,
    );
  }

  void _viewCover(BuildContext context) {
    final imageProvider = _coverImage;
    if (imageProvider == null) return;
    final canEditCover = !widget.selectSource && isRemoteLibraryComic;

    context.to(
      () => ComicCoverViewer(
        imageProvider: imageProvider,
        title: comic.title,
        heroTag: "cover${widget.heroID}",
        onReplaceCover: canEditCover ? replaceRemoteCover : null,
        onRestoreDefaultCover: canEditCover ? restoreRemoteDefaultCover : null,
        onRefreshCover: canEditCover ? refreshRemoteCover : null,
        initialCanRestoreDefaultCover: canEditCover && hasRemoteCustomCover,
      ),
    );
  }

  Future<void> _saveCover(BuildContext context) async {
    if (_isSavingCover) return;
    _isSavingCover = true;
    try {
      final imageProvider = _coverImage;
      if (imageProvider != null) await saveComicCover(imageProvider);
    } catch (_) {
      if (context.mounted) {
        context.showMessage(message: "Error".tl);
      }
    } finally {
      _isSavingCover = false;
    }
  }

  String? get _listCover {
    if (!widget.preferListCover ||
        widget.selectSource ||
        widget.continueReading) {
      return null;
    }
    final cover = widget.cover?.trim();
    if (cover == null || cover.isEmpty) return null;
    const filePrefix = 'file://';
    if (cover.startsWith(filePrefix)) {
      return p.isAbsolute(cover.substring(filePrefix.length)) ? cover : null;
    }
    final uri = Uri.tryParse(cover);
    if (uri == null || uri.host.isEmpty) return null;
    return !uri.hasScheme || uri.isScheme('http') || uri.isScheme('https')
        ? cover
        : null;
  }

  ImageProvider? get _coverImage {
    if (localComic case final local?) {
      return LocalManager().findIndexedCover(local.id, local.comicType) ??
          LocalComicImageProvider(local);
    }
    final listCover = isRemoteLibraryComic ? null : _listCover;
    if (listCover != null) {
      return CachedImageProvider(
        listCover,
        sourceKey: widget.sourceKey,
        cid: widget.id,
      );
    }
    final cover = comic.cover;
    return cover.trim().isEmpty
        ? null
        : CachedImageProvider(cover, sourceKey: comic.sourceKey, cid: comic.id);
  }
}

class _ModernDescription extends StatefulWidget {
  const _ModernDescription({super.key, required this.text});

  final String text;

  @override
  State<_ModernDescription> createState() => _ModernDescriptionState();
}

class _ModernDescriptionState extends State<_ModernDescription> {
  bool expanded = false;

  @override
  Widget build(BuildContext context) {
    const lines = 4;
    final theme = Theme.of(context);
    final style = theme.textTheme.bodyMedium!.copyWith(
      height: 1.55,
      color: context.colorScheme.onSurfaceVariant,
    );
    final duration = AnimationPolicy.durationOf(context, ModernTheme.selection);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final painter = TextPainter(
            text: TextSpan(text: widget.text, style: style),
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
            locale: Localizations.maybeLocaleOf(context),
            maxLines: lines,
            ellipsis: '…',
          )..layout(maxWidth: constraints.maxWidth);
          final overflow = painter.didExceedMaxLines;
          painter.dispose();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Description'.tl,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  if (overflow)
                    TextButton.icon(
                      onPressed: () => setState(() => expanded = !expanded),
                      iconAlignment: IconAlignment.end,
                      icon: AnimatedRotation(
                        turns: expanded ? .5 : 0,
                        duration: duration,
                        curve: ModernTheme.settle,
                        child: const Icon(Icons.expand_more),
                      ),
                      label: Text(expanded ? 'Collapse'.tl : 'Expand'.tl),
                    ),
                ],
              ),
              if (!overflow) const SizedBox(height: 8),
              AnimationPolicy.animatedSize(
                context,
                duration: ModernTheme.selection,
                alignment: Alignment.topLeft,
                curve: ModernTheme.settle,
                child: SelectionArea(
                  child: Text(
                    widget.text,
                    style: style,
                    maxLines: expanded || !overflow ? null : lines,
                    overflow: expanded || !overflow
                        ? TextOverflow.clip
                        : TextOverflow.ellipsis,
                  ).fixWidth(double.infinity),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _LocalComicDetails extends ComicDetails {
  _LocalComicDetails(this.localComic)
    : super.fromJson({
        'title': localComic.title,
        'subtitle': localComic.subtitle,
        'cover': localComic.cover,
        'description': localComic.description,
        'tags': {
          'Tags': localComic.tags
              .map(libraryTagLabel)
              .nonNulls
              .toSet()
              .toList(),
        },
        'chapters': localComic.chapters?.toJson(),
        'chapterPageCounts': {
          for (final entry in localComic.incompleteChapters.entries)
            entry.key: entry.value.pageCount,
          ...localComic.chapterPageCounts,
        },
        'maxPage': localComic.chapters == null
            ? localComic.chapterPageCounts[''] ??
                  localComic.incompleteChapters['']?.pageCount
            : null,
        'sourceKey': localComic.sourceKey,
        'comicId': localComic.id,
        'externalIds': {
          if (localComic.bangumiSubjectId case final id?) 'bangumi': '$id',
        },
      });

  final LocalComic localComic;

  @override
  ComicType get comicType => localComic.comicType;

  @override
  HistoryType get historyType => comicType;

  @override
  List<String> get plainTags => localComic.tags;
}

class _HistoryProgress {
  _HistoryProgress(History history)
    : ep = history.ep,
      page = history.page,
      group = history.group,
      readEpisode = Set<String>.of(history.readEpisode);

  final int ep;
  final int page;
  final int? group;
  final Set<String> readEpisode;

  bool matches(History? history) =>
      history != null &&
      history.ep == ep &&
      history.page == page &&
      history.group == group &&
      history.readEpisode.length == readEpisode.length &&
      history.readEpisode.containsAll(readEpisode);
}

TextStyle _comicTitleStyle(BuildContext context) => context.modernTheme == null
    ? ts.s18
    : ts.s18.copyWith(
        fontSize: context.width < changePoint ? 20 : 24,
        fontWeight: FontWeight.w600,
        height: 1.3,
      );

class _StatusPill extends StatelessWidget {
  const _StatusPill({
    required this.icon,
    required this.iconColor,
    required this.text,
  });

  final IconData icon;

  final Color iconColor;

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: context.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(
          context.modernTheme?.controlRadius ?? 24,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            color: iconColor,
            size: context.modernTheme == null ? null : 18,
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          const SizedBox(width: 4),
        ],
      ),
    );
  }
}

class _ComicListSummary extends StatelessWidget {
  const _ComicListSummary(this.preview, this.source);

  final Comic preview;
  final ComicSource? source;

  @override
  Widget build(BuildContext context) {
    final description = preview.description.trim();
    final translate =
        source?.enableTagsTranslate == true && App.locale.languageCode == 'zh';
    final tags = <String>{};
    for (final raw in preview.tags ?? const <String>[]) {
      final tag = raw.trim();
      if (tag.isEmpty) continue;
      final label = translate
          ? TagsTranslation.translateTag(tag).trim()
          : tag.split(':').last.trim();
      if (label.isNotEmpty) tags.add(label);
      if (tags.length == 6) break;
    }
    final modern = context.modernTheme != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (description.isNotEmpty)
          if (modern)
            _ModernDescription(text: description)
          else ...[
            ListTile(title: Text('Description'.tl)),
            Text(
              description,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
            ).paddingHorizontal(16),
          ],
        if (tags.isNotEmpty)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final tag in tags)
                Container(
                  decoration: BoxDecoration(
                    color: context.colorScheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(modern ? 8 : 12),
                  ),
                  padding: EdgeInsets.symmetric(
                    horizontal: modern ? 12 : 16,
                    vertical: 6,
                  ),
                  child: Text(
                    tag,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: modern
                        ? TextStyle(
                            color: context.colorScheme.onSurfaceVariant,
                            fontSize: 13,
                          )
                        : null,
                  ),
                ),
            ],
          ).paddingHorizontal(16).paddingVertical(12),
      ],
    );
  }
}

class _ComicPageLoadingPlaceHolder extends StatelessWidget {
  const _ComicPageLoadingPlaceHolder({
    this.cover,
    this.title,
    this.preview,
    this.heroID,
  });

  final ImageProvider? cover;
  final String? title;
  final Comic? preview;
  final int? heroID;

  @override
  Widget build(BuildContext context) {
    final preview = this.preview;
    final subtitle = preview?.subtitle?.trim();
    final source = preview == null ? null : ComicSource.find(preview.sourceKey);
    final sourceLabel = source?.name;

    Widget buildContainer(double? width, double height, {double radius = 4}) {
      return Container(
        height: height,
        width: width,
        decoration: BoxDecoration(
          color: context.colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(radius),
        ),
      );
    }

    return Column(
      children: [
        Appbar(
          title: const Text(''),
          backgroundColor: context.colorScheme.surface,
        ),
        Expanded(
          child: SingleChildScrollView(
            child: Column(
              children: [
                const SizedBox(height: 8),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(width: 16),
                    buildImage(context),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (title?.trim() case final text?
                              when text.isNotEmpty)
                            Text(
                              text,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: _comicTitleStyle(context),
                            )
                          else
                            buildContainer(200, 25),
                          if (subtitle != null && subtitle.isNotEmpty)
                            Text(subtitle, style: ts.s14).paddingVertical(4)
                          else
                            const SizedBox(height: 8),
                          if (sourceLabel != null && sourceLabel.isNotEmpty)
                            Text(sourceLabel, style: ts.s12)
                          else
                            buildContainer(80, 20),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (context.width < changePoint)
                  Row(
                    children: [
                      Expanded(child: buildContainer(null, 36, radius: 18)),
                      const SizedBox(width: 16),
                      Expanded(child: buildContainer(null, 36, radius: 18)),
                    ],
                  ).paddingHorizontal(16),
                const Divider(),
                if (preview != null) _ComicListSummary(preview, source),
                const SizedBox(height: 8),
                Center(
                  child: CircularProgressIndicator(
                    strokeWidth: 2.4,
                  ).fixHeight(24).fixWidth(24),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget buildImage(BuildContext context) {
    Widget child;
    if (cover case final image?) {
      child = AnimatedImage(
        image: image,
        cacheWidth: comicCoverCacheWidth(
          MediaQuery.devicePixelRatioOf(context),
        ),
        width: double.infinity,
        height: double.infinity,
        fit: BoxFit.cover,
      );
    } else {
      child = const SizedBox();
    }

    return Hero(
      tag: "cover$heroID",
      child: Container(
        decoration: BoxDecoration(
          color: context.colorScheme.primaryContainer,
          borderRadius: BorderRadius.circular(8),
          boxShadow: [
            BoxShadow(
              color: context.colorScheme.outlineVariant,
              blurRadius: 1,
              offset: const Offset(0, 1),
            ),
          ],
        ),
        height: 144,
        width: 144 * 0.72,
        clipBehavior: Clip.antiAlias,
        child: child,
      ),
    );
  }
}
