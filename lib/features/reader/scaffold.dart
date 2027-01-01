import 'dart:async';
import 'comic_image.dart';
import 'enhancement_panel.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:venera_plus/components/button.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:venera_plus/components/custom_slider.dart';
import 'package:venera_plus/components/effects.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_details/comic_details.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comic_document.dart';
import 'package:venera_plus/features/reader/brightness.dart';
import 'package:venera_plus/features/reader/auto_reading.dart';
import 'package:venera_plus/features/reader/chapter_comments.dart';
import 'package:venera_plus/features/reader/chapters.dart';
import 'package:venera_plus/features/reader/eink_refresh.dart';
import 'package:venera_plus/features/reader/gesture.dart';
import 'package:venera_plus/features/reader/images.dart';
import 'package:venera_plus/features/reader/orientation.dart';
import 'package:venera_plus/features/reader/reader_page.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart'
    show epubStartId;
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/file_type.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/missing_download_page.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/routing/settings.dart';
import 'package:venera_plus/routing/comic_source_switch.dart';

class ReaderScaffold extends StatefulWidget {
  const ReaderScaffold({super.key, required this.child});

  final Widget child;

  @override
  State<ReaderScaffold> createState() => ReaderScaffoldState();
}

class ReaderScaffoldState extends State<ReaderScaffold>
    with ReaderOrientationState {
  bool _isOpen = false;
  bool _showEnhancement = false;
  EnhancementSlot? _initialEnhancement;
  final _topBarFocus = FocusNode(canRequestFocus: false);
  final _bottomBarFocus = FocusNode(canRequestFocus: false);
  final _imageSelectionPause = Object();
  ReaderState? _selectionReader;

  bool _isOnChapterCommentsPage = false;
  final _pageChanges = ValueNotifier(0);
  final _centerImage = ValueNotifier<ReaderImageReference?>(null);

  final _imageFavorites = <(String, int, int), ImageFavorite>{};
  final _pendingFavorites = <(List<String>, int, int), Object>{};

  final EInkRefreshController _eInkRefreshController = EInkRefreshController();

  static const kTopBarHeight = 56.0;

  static const kBottomBarHeight = 105.0;

  static const _panelMargin = 12.0;
  static const _panelMaxWidth = 600.0;
  static const _panelBottomMargin = 10.0;
  static const _panelVerticalPadding = 4.0;
  static const _badgeSpace = 80.0;
  static const _badgeHeight = 30.0;

  static const _chapterButtonSize = 56.0;

  bool get isOpen => _isOpen;
  bool get hasToolbarFocus =>
      _isOpen && (_topBarFocus.hasFocus || _bottomBarFocus.hasFocus);

  bool get isReversed =>
      context.reader.mode == ReaderMode.galleryRightToLeft ||
      context.reader.mode == ReaderMode.continuousRightToLeft;

  int showFloatingButtonValue = 0;

  var lastValue = 0;

  ReaderGestureDetectorState? gestureDetectorState;

  void setFloatingButton(int value) {
    if (value == 0 && showFloatingButtonValue != 0) {
      lastValue = showFloatingButtonValue;
      showFloatingButtonValue = 0;
      update();
    } else if ((value == 1 || value == -1) && showFloatingButtonValue == 0) {
      showFloatingButtonValue = value;
      update();
    }
  }

  @override
  void initState() {
    sliderFocus.canRequestFocus = false;
    sliderFocus.addListener(() {
      if (sliderFocus.hasFocus) {
        sliderFocus.nextFocus();
      }
    });
    super.initState();
    _reloadImageFavorites();
    ImageFavoriteManager().addListener(_reloadImageFavorites);
  }

  @override
  void dispose() {
    if (_selectionReader case final reader?) {
      scheduleMicrotask(() {
        if (reader.mounted) {
          reader.autoReading.pause(_imageSelectionPause, false);
        }
      });
    }
    _pendingFavorites.clear();
    ImageFavoriteManager().removeListener(_reloadImageFavorites);
    _pageChanges.dispose();
    _centerImage.dispose();
    _eInkRefreshController.dispose();
    sliderFocus.dispose();
    _topBarFocus.dispose();
    _bottomBarFocus.dispose();
    super.dispose();
  }

  dynamic _readerSetting(String key) {
    return appdata.settings.getReaderSetting(
      context.reader.cid,
      context.reader.type.sourceKey,
      key,
    );
  }

  void _applySystemUiMode() {
    unawaited(context.reader.applyReaderSystemUiMode(toolbarOpen: _isOpen));
  }

  void openOrClose() {
    if (!mounted) return;
    if (_isOpen && (_topBarFocus.hasFocus || _bottomBarFocus.hasFocus)) {
      context.reader.focusNode.requestFocus();
    }
    context.reader.dismissEnhancementHint();
    setState(() {
      _isOpen = !_isOpen;
      if (!_isOpen) {
        _showEnhancement = false;
        _endComparison();
      }
    });
    updateCenterFavorite();
    context.reader.autoReading.pause('menu', _isOpen);
    _applySystemUiMode();
  }

  void update() {
    if (!mounted) return;
    setState(() {});
  }

  void updatePage() {
    if (!mounted) return;
    if (_isOnChapterCommentsPage != context.reader.isOnChapterCommentsPage) {
      update();
    } else {
      _pageChanges.value++;
    }
  }

  void updateCenterFavorite() {
    if (!_isOpen) return;
    final controller = context.reader.imageViewController;
    final image = controller is ContinuousModeState
        ? controller.centerImage
        : null;
    final previous = _centerImage.value;
    if (image?.chapter != previous?.chapter ||
        image?.eid != previous?.eid ||
        image?.page != previous?.page ||
        image?.imageKey != previous?.imageKey) {
      _centerImage.value = image;
    }
  }

  void requestEInkRefresh() {
    if (!mounted || !context.reader.mode.isGallery) {
      return;
    }

    final settings = appdata.settings;
    final comicId = context.reader.cid;
    final sourceKey = context.reader.type.sourceKey;
    final enabled = settings.getReaderSetting(
      comicId,
      sourceKey,
      'eInkRefreshEnabled',
    );
    if (enabled != true) {
      _eInkRefreshController.reset();
      return;
    }

    _eInkRefreshController.onPageChanged(
      interval:
          (settings.getReaderSetting(comicId, sourceKey, 'eInkRefreshInterval')
                  as num)
              .round(),
      durationMilliseconds:
          (settings.getReaderSetting(comicId, sourceKey, 'eInkRefreshDuration')
                  as num)
              .round(),
      style: EInkRefreshStyle.fromKey(
        settings.getReaderSetting(comicId, sourceKey, 'eInkRefreshStyle'),
      ),
    );
  }

  void resetEInkRefreshCounter() {
    _eInkRefreshController.reset();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: _buildReader);

  Widget _buildReader(BuildContext context, BoxConstraints constraints) {
    _isOnChapterCommentsPage = context.reader.isOnChapterCommentsPage;
    final enhancementEnabled = _readerSetting('srEnabled') == true;
    if (!enhancementEnabled) _showEnhancement = false;
    final brightnessBarVisible = _isOpen && !_isOnChapterCommentsPage;
    final padding = MediaQuery.paddingOf(context);
    final modern = context.modernTheme != null;
    final buttons = _bottomButtons(enhancementEnabled);
    // 页码是否单独成行只算一次，底栏和上方控件共用实际按钮数和安全区。
    final panelWidth =
        (constraints.maxWidth - padding.horizontal - 2 * _panelMargin).clamp(
          0.0,
          _panelMaxWidth,
        );
    final room = panelWidth - buttons.length * kMinInteractiveDimension;
    final badgeWidth = room < _badgeSpace
        ? null
        : (room - 20).clamp(60.0, 94.0);
    final bottomInset =
        padding.bottom +
        (modern
            ? _panelBottomMargin +
                  2 * _panelVerticalPadding +
                  2 * kMinInteractiveDimension +
                  (badgeWidth == null ? _badgeHeight : 0)
            : kBottomBarHeight);
    final controlsTop = kTopBarHeight + padding.top + 12;
    final controlsBottom = bottomInset + 12;
    final controlsHeight =
        (constraints.maxHeight - controlsTop - controlsBottom).clamp(
          0.0,
          double.infinity,
        );
    final hasBrightnessBar =
        App.isMobile && controlsHeight >= ReaderBrightnessBar.minHeight;
    final enhancementLeft =
        padding.left + (hasBrightnessBar ? kMinInteractiveDimension : 12);
    return Stack(
      children: [
        Positioned.fill(
          child: AbsorbPointer(
            absorbing: context.reader.isPageAnimating,
            child: NotificationListener<ScrollNotification>(
              onNotification: (notification) {
                context.reader.refreshEnhancementPages(
                  moving: notification is ScrollUpdateNotification,
                );
                return false;
              },
              child: widget.child,
            ),
          ),
        ),
        if (!_isOnChapterCommentsPage)
          Positioned.fill(
            child: ReaderBrightnessOverlay(
              enabled: _readerSetting('readerBrightnessEnabled') == true,
              brightness: _readerSetting('readerBrightness'),
            ),
          ),
        if (!_isOnChapterCommentsPage) _buildReaderStatus(padding),
        AnimatedPositioned(
          duration: AnimationPolicy.durationOf(
            context,
            const Duration(milliseconds: 180),
          ),
          right: 16 + padding.right,
          bottom: showFloatingButtonValue == 0
              ? -_chapterButtonSize
              : 48 + padding.bottom,
          child: buildEpChangeButton(),
        ),
        _buildToolbar(top: true, padding: padding, buildBar: buildTop),
        _buildToolbar(
          top: false,
          padding: padding,
          buildBar: () => _buildBottom(buttons, badgeWidth),
        ),
        if (hasBrightnessBar)
          Positioned(
            top: controlsTop,
            bottom: controlsBottom,
            // The 32px surface starts 4px from the safe edge inside its 48px touch area.
            left: padding.left - 4,
            child: ExcludeFocus(
              excluding: !brightnessBarVisible,
              child: ExcludeSemantics(
                excluding: !brightnessBarVisible,
                child: IgnorePointer(
                  ignoring: !brightnessBarVisible,
                  child: AnimatedSlide(
                    duration: AnimationPolicy.durationOf(
                      context,
                      const Duration(milliseconds: 180),
                    ),
                    curve: Curves.easeOut,
                    offset: brightnessBarVisible
                        ? Offset.zero
                        : const Offset(-1.5, 0),
                    child: AnimatedOpacity(
                      duration: AnimationPolicy.durationOf(
                        context,
                        const Duration(milliseconds: 180),
                      ),
                      opacity: brightnessBarVisible ? 1 : 0,
                      child: buildBrightnessBar(),
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (!_isOpen && !_isOnChapterCommentsPage && enhancementEnabled)
          Positioned(
            left: padding.left + 12,
            right: padding.right + 12,
            bottom: padding.bottom + 16,
            child: ValueListenableBuilder(
              valueListenable: context.reader.enhancementHint,
              builder: (context, hint, _) {
                if (hint == null) return const SizedBox.shrink();
                return Center(
                  child: Material(
                    elevation: 4,
                    borderRadius: BorderRadius.circular(16),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: TextButton.icon(
                            icon: const Icon(Icons.auto_fix_high_outlined),
                            label: Text(
                              hint.text,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onPressed: () {
                              _initialEnhancement = hint.slot;
                              openOrClose();
                              setState(() => _showEnhancement = true);
                            },
                          ),
                        ),
                        IconButton(
                          tooltip: 'Close'.tl,
                          icon: const Icon(Icons.close),
                          onPressed: context.reader.dismissEnhancementHint,
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        if (_isOpen &&
            !_showEnhancement &&
            !_isOnChapterCommentsPage &&
            enhancementEnabled)
          Positioned(
            left: enhancementLeft,
            right: padding.right + 12,
            bottom: bottomInset + 8,
            child: Center(
              child: EnhancementSummary(
                onOpen: () => setState(() => _showEnhancement = true),
              ),
            ),
          ),
        if (_isOpen &&
            _showEnhancement &&
            !_isOnChapterCommentsPage &&
            enhancementEnabled)
          Positioned(
            left: enhancementLeft,
            right: padding.right + 12,
            bottom: bottomInset + 8,
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 480,
                  maxHeight: (constraints.maxHeight * 0.4).clamp(
                    0.0,
                    controlsHeight,
                  ),
                ),
                child: SingleChildScrollView(
                  child: EnhancementPanel(
                    changes: context.reader.enhancementPageChanges,
                    initialSelection: _initialEnhancement,
                  ),
                ),
              ),
            ),
          ),
        Positioned.fill(
          child: EInkRefreshOverlay(controller: _eInkRefreshController),
        ),
      ],
    );
  }

  Widget _buildToolbar({
    required bool top,
    required EdgeInsets padding,
    required Widget Function() buildBar,
  }) {
    final height = top
        ? kTopBarHeight + padding.top
        : kBottomBarHeight + padding.bottom;
    final bar = Focus(
      focusNode: top ? _topBarFocus : _bottomBarFocus,
      child: ExcludeFocus(
        excluding: !_isOpen,
        child: ListenableBuilder(
          listenable: _pageChanges,
          builder: (context, child) => child ?? buildBar(),
          child: _isOpen ? null : buildBar(),
        ),
      ),
    );
    if (context.modernTheme == null) {
      final position = _isOpen ? 0.0 : -height;
      return AnimatedPositioned(
        duration: AnimationPolicy.durationOf(
          context,
          const Duration(milliseconds: 180),
        ),
        top: top ? position : null,
        bottom: top ? null : position,
        left: 0,
        right: 0,
        height: top ? height : null,
        child: bar,
      );
    }
    return Positioned(
      top: top ? 0 : null,
      bottom: top ? null : 0,
      left: 0,
      right: 0,
      height: top ? height : null,
      child: IgnorePointer(
        ignoring: !_isOpen,
        child: ExcludeSemantics(
          excluding: !_isOpen,
          child: AnimatedSlide(
            offset: _isOpen ? Offset.zero : Offset(0, top ? -1.2 : 1.2),
            duration: AnimationPolicy.durationOf(
              context,
              _isOpen ? ModernTheme.selection : ModernTheme.feedback,
            ),
            curve: _isOpen ? ModernTheme.settle : ModernTheme.ease,
            child: bar,
          ),
        ),
      ),
    );
  }

  Widget buildTop() {
    final modern = context.modernTheme != null;
    final epName = context.reader.chapterTitle;
    final padding = MediaQuery.paddingOf(context);
    Widget favoriteButton(bool? liked) => IconButton(
      icon: Icon(liked == true ? Icons.favorite : Icons.favorite_border),
      color: liked == true ? context.colorScheme.primary : null,
      onPressed: liked == null || context.reader.isOnChapterCommentsPage
          ? null
          : addImageFavorite,
    );
    final actions = <Widget>[
      if (shouldShowChapterComments())
        Tooltip(
          message: 'Chapter Comments'.tl,
          child: IconButton(
            icon: const Icon(Icons.comment),
            onPressed: openChapterComments,
          ),
        ),
      Tooltip(
        message: 'Collect the image'.tl,
        child: context.reader.mode.isContinuous
            ? ValueListenableBuilder<ReaderImageReference?>(
                valueListenable: _centerImage,
                builder: (_, image, _) => favoriteButton(
                  image == null || context.reader.imageViewController == null
                      ? null
                      : isLiked(image),
                ),
              )
            : favoriteButton(isLiked()),
      ),
      MenuButton(
        entries: [
          MenuEntry(
            icon: Icons.swap_horiz,
            text: 'Switch source'.tl,
            onClick: changeSource,
          ),
          MenuEntry(icon: Icons.share, text: 'Share'.tl, onClick: share),
          MenuEntry(
            icon: Icons.speed,
            text: 'Reading diagnostics'.tl,
            onClick: context.reader.showDiagnostics,
          ),
        ],
      ),
    ];
    final content = Container(
      padding: EdgeInsets.only(top: padding.top),
      color: modern
          ? context.colorScheme.surfaceContainerLow
          : context.colorScheme.surface.withValues(alpha: 0.92),
      child: Padding(
        padding: EdgeInsets.only(left: padding.left, right: padding.right),
        child: LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth < 240) {
              return Row(
                children: [
                  const Expanded(child: BackButton()),
                  for (final action in actions) Expanded(child: action),
                ],
              );
            }
            return Row(
              children: [
                const SizedBox(width: 8),
                const BackButton(),
                const SizedBox(width: 8),
                Expanded(
                  child:
                      epName == null ||
                          (modern &&
                              MediaQuery.textScalerOf(context).scale(16) > 22)
                      ? Text(
                          context.reader.widget.name,
                          style: modern ? ts.s18.bold : ts.s18,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              context.reader.widget.name,
                              style: modern
                                  ? ts.s16.copyWith(fontWeight: FontWeight.w600)
                                  : ts.s16,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              epName,
                              style: modern
                                  ? ts.s12.withColor(
                                      context.colorScheme.onSurfaceVariant,
                                    )
                                  : ts.s12,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                ),
                const SizedBox(width: 8),
                ...actions,
                const SizedBox(width: 8),
              ],
            );
          },
        ),
      ),
    );
    if (!modern) return BlurEffect(child: content);
    return Material(
      color: context.colorScheme.surfaceContainerLow,
      elevation: AnimationPolicy.disabledOf(context) ? 0 : 3,
      shadowColor: context.colorScheme.shadow.withValues(alpha: 0.25),
      surfaceTintColor: Colors.transparent,
      child: content,
    );
  }

  bool isLiked([ReaderImageReference? image]) {
    final reader = context.reader;
    if (image == null && reader.mode.isContinuous) {
      final controller = reader.imageViewController;
      if (controller is! ContinuousModeState) return false;
      image = controller.centerImage;
      if (image == null) return false;
    }
    final chapter = image?.chapter ?? reader.chapter;
    final page = image?.page ?? reader.sourceImagePageForCurrentReaderPage();
    final images = reader.images;
    if (images != null &&
        _pendingFavorites.containsKey((images, chapter, page))) {
      return true;
    }
    final id =
        chapter == reader.chapter &&
            reader.widget.chapters?.isPending == true &&
            image?.eid == epubStartId
        ? reader.eid
        : image?.eid ?? reader.eid;
    return canUncollectImageFavorite(_imageFavorites[(id, chapter, page)]);
  }

  void _reloadImageFavorites() {
    final comic = ImageFavoriteManager().find(
      context.reader.cid,
      context.reader.sourceKey,
    );
    // Page changes only read memory, even while the toolbar is hidden.
    _imageFavorites.clear();
    for (final ep in comic?.imageFavoritesEp ?? <ImageFavoritesEp>[]) {
      for (final image in ep.imageFavorites) {
        _imageFavorites.putIfAbsent((ep.eid, ep.ep, image.page), () => image);
      }
    }
    update();
  }

  void addImageFavorite({Offset? location}) async {
    final selection = location == null
        ? await _selectImageReference()
        : context.reader.imageViewController?.getImageReferenceByOffset(
            location,
          );
    if (!mounted || selection == null) return;
    await toggleImageFavorite(selection);
  }

  FutureOr<bool?> toggleImageFavorite(ReaderImageReference selection) {
    final reader = context.reader;
    final page = selection.page;
    final chapter = selection.chapter ?? reader.chapter;
    final current = chapter == reader.chapter;
    final pending = reader.widget.chapters?.isPending == true;
    final controller = reader.imageViewController;
    final images = current
        ? reader.images
        : controller is ContinuousModeState
        ? controller.imagesForSelection(selection)
        : null;
    if (images == null || images.isEmpty || page == null) return null;
    if ((pending || !current) &&
        (selection.cid != reader.cid ||
            images.elementAtOrNull(page - 1) != selection.imageKey)) {
      return null;
    }
    if (pending) {
      if (reader.isLoading || (!current && selection.eid == epubStartId)) {
        return null;
      }
      final key = (images, chapter, page);
      if (_pendingFavorites.remove(key) != null) {
        update();
        return false;
      }
      if (current && reader.resolvingEpubIdentity) {
        final operation = Object();
        _pendingFavorites[key] = operation;
        update();
        return reader.resolveEpubChapter(chapter).then<bool?>((resolved) {
          if (!mounted || _pendingFavorites[key] != operation) return null;
          _pendingFavorites.remove(key);
          update();
          if (!resolved ||
              !reader.mounted ||
              !identical(reader, context.reader) ||
              reader.isLoading ||
              reader.chapter != chapter ||
              !identical(reader.images, images) ||
              reader.resolvingEpubIdentity ||
              images.elementAtOrNull(page - 1) != selection.imageKey) {
            return null;
          }
          return toggleImageFavorite(selection);
        });
      }
    }
    final eid = current
        ? reader.eid
        : reader.currentChapters?.ids.elementAtOrNull(chapter - 1);
    if (eid == null ||
        (selection.eid != eid &&
            !(current && pending && selection.eid == epubStartId))) {
      return null;
    }
    final sourceKey = reader.sourceKey;
    final chapterTitle =
        (current
            ? reader.chapterTitle
            : reader.currentChapters?.titles.elementAtOrNull(chapter - 1)) ??
        'Full comic'.tl;
    final coordinates = (eid, chapter, page);
    bool save(String imageKey, String? firstImageKey) {
      final manager = ImageFavoriteManager();
      final comic =
          manager.find(reader.cid, sourceKey) ??
          ImageFavoritesComic(
            reader.cid,
            [],
            reader.widget.name,
            sourceKey,
            reader.widget.tags,
            reader.widget.tags.map((tag) => tag.translateTagsToCN).toList(),
            DateTime.now(),
            reader.widget.author,
            {},
            reader.history?.subtitle ?? '',
            images.length,
          );
      final image = ImageFavorite(
        page,
        imageKey,
        false,
        eid,
        reader.cid,
        chapter,
        sourceKey,
        chapterTitle,
      );
      final previous = _imageFavorites[coordinates];
      final collected = comic.toggleImageFavorite(
        image,
        firstImageKey: firstImageKey,
        chapterPageCount: images.length,
      );
      manager.addOrUpdateOrDelete(comic);
      if (!collected) {
        unawaited(ImageFavoritesProvider.deleteFromCache(previous ?? image));
      }
      showToast(
        message: collected
            ? "Successfully collected".tl
            : "Uncollected the image".tl,
        context: context,
        seconds: 1,
      );
      return collected;
    }

    bool? onError(Object error, StackTrace stackTrace) {
      Log.error('Image Favorite', error, stackTrace);
      if (mounted) {
        showToast(message: error.toString(), context: context, seconds: 1);
      }
      return null;
    }

    try {
      final key = selection.imageKey;
      if (key.startsWith(missingDownloadPagePrefix)) return null;
      if (!isLocalPdfVolumePageKey(key)) return save(key, images.first);
      if (canUncollectImageFavorite(_imageFavorites[coordinates])) {
        return save(key, null);
      }
      // 分卷 PDF 收藏只读取用户选中的一页。
      return localPdfVolumeFavoriteKey(key)
          .then<bool?>((savedKey) {
            if (!mounted ||
                canUncollectImageFavorite(_imageFavorites[coordinates])) {
              return null;
            }
            return save(savedKey, null);
          })
          .catchError(onError);
    } catch (error, stackTrace) {
      return onError(error, stackTrace);
    }
  }

  Future<void> _showShortcuts() async {
    final reader = context.reader;
    reader.stopKeyboardPaging();
    final mode = reader.mode;
    final forward = mode.isTopToBottom
        ? '↓'
        : isReversed
        ? '←'
        : '→';
    final back = mode.isTopToBottom
        ? '↑'
        : isReversed
        ? '→'
        : '←';
    final scroll = mode.isContinuous && !mode.isTopToBottom;
    final shortcuts = <String, String>{
      if (!reader.isOnChapterCommentsPage) ...{
        'M': 'Toggle reading menu'.tl,
        'Space'.tl: 'Next page'.tl,
        'Shift + ${'Space'.tl}': 'Previous page'.tl,
        forward: scroll ? 'Scroll forward'.tl : 'Next page'.tl,
        back: scroll ? 'Scroll backward'.tl : 'Previous page'.tl,
        if (mode.isTopToBottom && mode.isContinuous) ...{
          'Page Down': 'Next page'.tl,
          'Page Up': 'Previous page'.tl,
        },
      },
      'F12': 'Toggle full screen'.tl,
    };
    final reason = Object();
    reader.autoReading.pause(reason, true);
    gestureDetectorState?.ignoreNextTap();
    try {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text('Keyboard shortcuts'.tl),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Turn pages with the menu closed and the reader focused.'.tl,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              for (final entry in shortcuts.entries)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    spacing: 16,
                    children: [
                      Text(entry.key, style: ts.bold),
                      Text(entry.value),
                    ],
                  ),
                ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => context.pop(), child: Text('Close'.tl)),
          ],
        ),
      );
    } finally {
      if (reader.mounted) reader.autoReading.pause(reason, false);
      if (mounted) gestureDetectorState?.clearIgnoreNextTap();
    }
  }

  void _endComparison() {
    _initialEnhancement = null;
    for (final page in context.reader.visibleEnhancements.values) {
      page.holdOriginal(false);
      if (page.comparing) page.compareAt(null);
    }
  }

  List<Widget> _bottomButtons(bool enhancementEnabled) {
    return [
      if (enhancementEnabled)
        IconButton(
          tooltip: 'Compare page enhancements'.tl,
          icon: const Icon(Icons.auto_fix_high_outlined),
          isSelected: _showEnhancement,
          onPressed: () {
            context.reader.refreshEnhancementPages();
            if (_showEnhancement) _endComparison();
            setState(() => _showEnhancement = !_showEnhancement);
          },
        ),
      if (App.isDesktop)
        IconButton(
          tooltip: 'Keyboard shortcuts'.tl,
          icon: const Icon(Icons.keyboard_outlined),
          onPressed: _showShortcuts,
        ),
      if (App.isDesktop)
        Tooltip(
          message: "${"Full Screen".tl}(F12)",
          child: IconButton(
            icon: const Icon(Icons.fullscreen),
            onPressed: () {
              context.reader.fullscreen();
            },
          ),
        ),
      if (App.isAndroid)
        Tooltip(
          message: readerOrientationRestricted
              ? 'On large displays, Android 16 and later control screen rotation.'
                    .tl
              : 'Screen Rotation'.tl,
          triggerMode: readerOrientationRestricted
              ? TooltipTriggerMode.tap
              : null,
          child: IconButton(
            icon: Icon(switch (readerOrientation) {
              ReaderOrientation.system => Icons.screen_rotation,
              ReaderOrientation.portrait => Icons.screen_lock_portrait,
              ReaderOrientation.landscape => Icons.screen_lock_landscape,
            }),
            onPressed: readerOrientationLockEnabled
                ? cycleReaderOrientation
                : null,
          ),
        ),
      Tooltip(
        message: switch (context.reader.autoReading.status) {
          AutoReadingStatus.waiting =>
            'Automatic reading is waiting for content'.tl,
          AutoReadingStatus.paused => 'Automatic reading is paused'.tl,
          _ => 'Start or stop automatic reading'.tl,
        },
        child: IconButton(
          icon: context.reader.autoReading.isActive
              ? const Icon(Icons.pause_circle_outline)
              : const Icon(Icons.play_circle_outline),
          color: context.reader.autoReading.isActive
              ? context.colorScheme.primary
              : null,
          onPressed: () {
            context.reader.autoReading.toggle();
            if (context.reader.autoReading.isActive && isOpen) openOrClose();
            update();
          },
        ),
      ),
      Tooltip(
        message: "Chapters".tl,
        child: IconButton(
          icon: const Icon(Icons.library_books),
          onPressed: openChapterDrawer,
        ),
      ),
      Tooltip(
        message: "Settings".tl,
        child: IconButton(
          icon: const Icon(Icons.settings),
          onPressed: openSetting,
        ),
      ),
    ];
  }

  Widget _buildBottom(List<Widget> buttons, double? badgeWidth) {
    final modern = context.modernTheme != null;
    final padding = MediaQuery.paddingOf(context);
    final progress = Row(
      children: [
        const SizedBox(width: 8),
        _buildChapterNavigationButton(next: isReversed, icon: Icons.first_page),
        Expanded(child: buildSlider()),
        _buildChapterNavigationButton(next: !isReversed, icon: Icons.last_page),
        const SizedBox(width: 8),
      ],
    );
    final actions = Row(
      children: [
        for (final button in buttons) Expanded(child: Center(child: button)),
      ],
    );
    if (modern) {
      final colors = context.colorScheme;
      final reader = context.reader;
      final total = reader.hasMoreImages ? '…' : reader.maxPage;
      final pageLabel = _isOnChapterCommentsPage
          ? 'Chapter Comments'.tl
          : '${reader.page} / $total';
      final badge = DecoratedBox(
        decoration: ShapeDecoration(
          color: colors.primaryContainer,
          shape: const StadiumBorder(),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              pageLabel,
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: colors.onPrimaryContainer,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      );
      final panel = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (badgeWidth == null)
            SizedBox(height: _badgeHeight, width: 94, child: badge),
          progress,
          if (badgeWidth == null)
            actions
          else
            Row(
              children: [
                const SizedBox(width: 14),
                SizedBox(width: badgeWidth, height: _badgeHeight, child: badge),
                Expanded(child: actions),
                const SizedBox(width: 6),
              ],
            ),
        ],
      );
      return Padding(
        padding: EdgeInsets.fromLTRB(
          padding.left + _panelMargin,
          0,
          padding.right + _panelMargin,
          padding.bottom + _panelBottomMargin,
        ),
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: _panelMaxWidth),
            child: Material(
              color: colors.surfaceContainerLow,
              surfaceTintColor: Colors.transparent,
              elevation: AnimationPolicy.disabledOf(context) ? 0 : 5,
              shadowColor: colors.shadow.withValues(alpha: 0.32),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(
                  context.modernTheme!.panelRadius,
                ),
                side: BorderSide(color: colors.outlineVariant),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  vertical: _panelVerticalPadding,
                ),
                child: panel,
              ),
            ),
          ),
        ),
      );
    }

    return BlurEffect(
      child: Container(
        decoration: BoxDecoration(
          color: context.colorScheme.surface.withValues(alpha: 0.92),
          border: isOpen
              ? Border(
                  top: BorderSide(
                    color: context.colorScheme.outlineVariant,
                    width: 0.5,
                  ),
                )
              : null,
        ),
        padding: EdgeInsets.fromLTRB(
          padding.left,
          0,
          padding.right,
          padding.bottom,
        ),
        child: SizedBox(
          height: kBottomBarHeight,
          child: Column(
            children: [const SizedBox(height: 8), progress, actions],
          ),
        ),
      ),
    );
  }

  String _chapterDirectionLabel(bool next) =>
      (next ? 'Next chapter' : 'Previous chapter').tl;

  Widget _buildChapterNavigationButton({
    required bool next,
    required IconData icon,
  }) {
    final reader = context.reader;
    final atBoundary = next
        ? reader.isLastChapterOfGroup
        : reader.isFirstChapterOfGroup;
    final localizations = MaterialLocalizations.of(context);
    final pageLabel = next
        ? localizations.lastPageTooltip
        : localizations.firstPageTooltip;
    return IconButton.filledTonal(
      tooltip: atBoundary ? pageLabel : _chapterDirectionLabel(next),
      onPressed: () {
        const source = ReadingNavigationSource.userSeek;
        if (next) {
          if (reader.isLastChapterOfGroup) {
            reader.toVisualEnd(source: source);
          } else {
            reader.toNextChapter(source: source);
          }
        } else if (reader.isFirstChapterOfGroup) {
          reader.toPage(1, source: source);
        } else {
          reader.toPrevChapter(source: source);
        }
      },
      icon: Icon(icon),
    );
  }

  Widget buildBrightnessBar() {
    return ReaderBrightnessBar(
      enabled: _readerSetting('readerBrightnessEnabled') == true,
      brightness: _readerSetting('readerBrightness'),
      onEnabledChanged: (enabled) {
        appdata.settings.setActiveReaderSetting(
          context.reader.cid,
          context.reader.type.sourceKey,
          'readerBrightnessEnabled',
          enabled,
        );
        setState(() {});
        appdata.saveData();
      },
      onBrightnessChanged: (brightness) {
        appdata.settings.setActiveReaderSetting(
          context.reader.cid,
          context.reader.type.sourceKey,
          'readerBrightness',
          brightness,
        );
        setState(() {});
      },
      onBrightnessChangeEnd: (_) => appdata.saveData(),
    );
  }

  var sliderFocus = FocusNode();

  Widget buildSlider() {
    // Clamp page to maxPage (excluding chapter comments page)
    final maxPage = context.reader.maxPage.clamp(1, 1 << 16);
    final displayPage = context.reader.page.clamp(1, maxPage);
    return CustomSlider(
      focusNode: sliderFocus,
      value: displayPage.toDouble(),
      min: 1,
      max: maxPage.toDouble(),
      reversed: isReversed,
      divisions: maxPage - 1,
      onChanged: (i) {
        context.reader.toPage(
          i.round(),
          animated: false,
          source: ReadingNavigationSource.userSeek,
        );
      },
    );
  }

  Widget buildPageInfoText() {
    var epName = context.reader.chapterTitle ?? "E${context.reader.chapter}";
    final total = context.reader.hasMoreImages ? '…' : context.reader.maxPage;
    if (context.modernTheme != null) {
      return _buildStatusCapsule(
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: '${context.reader.page} / $total',
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
              if (context.reader.currentChapters != null)
                TextSpan(text: '  ·  $epName'),
            ],
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    if (epName.length > 8) {
      epName = "${epName.substring(0, 8)}...";
    }
    var pageText = "${context.reader.page}/$total";
    var text = context.reader.currentChapters != null
        ? "$epName : $pageText"
        : pageText;

    return _buildStatusCapsule(
      child: Stack(
        children: [
          ExcludeSemantics(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                foreground: Paint()
                  ..style = PaintingStyle.stroke
                  ..strokeWidth = 1.4
                  ..color = context.colorScheme.surface,
              ),
            ),
          ),
          Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
        ],
      ),
    );
  }

  Widget _buildReaderStatus(EdgeInsets padding) {
    final showPageInfo = _readerSetting('showPageNumberInReader') == true;
    final showClock =
        _readerSetting('enableClockAndBatteryInfoInReader') == true;
    if (!showPageInfo && !showClock) return const SizedBox.shrink();

    return Positioned(
      left: 16 + padding.left,
      right: 16 + padding.right,
      bottom: 12 + padding.bottom,
      child: Offstage(
        offstage: context.modernTheme != null && _isOpen,
        child: IgnorePointer(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (showPageInfo)
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: ListenableBuilder(
                      listenable: _pageChanges,
                      builder: (context, child) => buildPageInfoText(),
                    ),
                  ),
                ),
              if (showPageInfo && showClock) const SizedBox(width: 8),
              if (showClock)
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: _buildStatusCapsule(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [_ClockWidget(), _BatteryWidget()],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStatusCapsule({required Widget child}) {
    final colors = context.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface.withValues(alpha: 0.82),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: DefaultTextStyle.merge(
          style: TextStyle(color: colors.onSurface, fontSize: 14),
          child: child,
        ),
      ),
    );
  }

  void openChapterDrawer() {
    final reader = context.reader;
    _openSideBar((_) => ReaderChaptersView(reader), independentScroll: true);
  }

  void saveCurrentImage() async {
    final selection = await _selectImageReference();
    if (selection == null) {
      return;
    }
    final data = await _loadBytesFromReference(selection);
    if (data == null) {
      return;
    }
    var fileType = detectFileType(data);
    final chapter = selection.chapter ?? context.reader.chapter;
    var page =
        selection.page ??
        ((context.reader.images?.indexOf(selection.imageKey) ?? -1) + 1);
    if (page <= 0) page = context.reader.page;
    final filename = buildReaderImageFileName(
      context.reader.widget.name,
      chapter,
      page,
      fileType.ext,
    );
    saveFile(data: data, filename: filename);
  }

  bool _switchingSource = false;

  Future<void> changeSource() async {
    if (_switchingSource) return;
    _switchingSource = true;
    var switched = false;
    final reader = context.reader;
    reader.autoReading.pause('source-switch', true);
    try {
      final selected = await switchComicSource(
        context,
        id: reader.cid,
        sourceKey: reader.type.sourceKey,
        title: reader.widget.name,
        originalChapters: reader.epubCatalogPending
            ? reader.widget.chapters
            : reader.currentChapters,
      );
      if (selected == null || !mounted) return;
      switched = true;
      if (reader.widget.returnSourceChanges) {
        Navigator.of(context).pop(selected);
      } else {
        context.toReplacement(
          () => ComicPage(
            id: selected.id,
            sourceKey: selected.sourceKey,
            title: selected.title,
            cover: selected.cover,
            continueReading: true,
          ),
        );
      }
    } finally {
      _switchingSource = false;
      if (mounted && !switched) {
        reader.autoReading.pause('source-switch', false);
      }
    }
  }

  void share() async {
    final selection = await _selectImageReference();
    if (selection == null) {
      return;
    }
    final data = await _loadBytesFromReference(selection);
    if (data == null) {
      return;
    }
    var fileType = detectFileType(data);
    final chapter = selection.chapter ?? context.reader.chapter;
    var page =
        selection.page ??
        ((context.reader.images?.indexOf(selection.imageKey) ?? -1) + 1);
    if (page <= 0) page = context.reader.page;
    final filename = buildReaderImageFileName(
      context.reader.widget.name,
      chapter,
      page,
      fileType.ext,
    );
    Share.shareFile(data: data, filename: filename, mime: fileType.mime);
  }

  void openSetting() {
    final reader = context.reader;
    _openSideBar(
      (controller) => ReaderSettings(
        controller: controller,
        comicId: reader.cid,
        comicSource: reader.type.sourceKey,
        onChanged: (key) {
          final scopeChanged = key == 'comicSpecificSettings';
          if (key.startsWith('sr') ||
              scopeChanged ||
              key == 'deviceSpecificSettings') {
            _endComparison();
            _showEnhancement = false;
            update();
          }
          if (key == "readerMode" || scopeChanged) {
            context.reader.mode = ReaderMode.fromKey(
              appdata.settings.getReaderSetting(
                context.reader.cid,
                context.reader.type.sourceKey,
                'readerMode',
              ),
            );
          }
          if (key.startsWith('eInkRefresh')) {
            resetEInkRefreshCounter();
          }
          if (key.startsWith('readerBrightness')) {
            update();
          }
          if (key == "showChapterComments" ||
              key == "showChapterCommentsAtEnd" ||
              key == "splitDualPage" ||
              key == "splitDualPageInvert") {
            update();
          }
          if (key == "showSystemStatusBar" || scopeChanged) {
            _applySystemUiMode();
            update();
          }
          if (key == "showPageNumberInReader" ||
              key == "enableClockAndBatteryInfoInReader") {
            update();
          }
          context.reader.update();
        },
      ),
    );
  }

  void _openSideBar(
    Widget Function(ScrollController?) builder, {
    bool independentScroll = false,
  }) {
    context.reader.autoReading.pause('sidebar', true);
    gestureDetectorState?.ignoreNextTap();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final panel = context.modernTheme == null
          ? showSideBar(
              context,
              MouseDragScrollRegion(child: builder(null)),
              width: 400,
            )
          : showAdaptivePanel<void>(
              context,
              independentScroll: independentScroll,
              builder: (_, controller) =>
                  MouseDragScrollRegion(child: builder(controller)),
            );
      panel.whenComplete(() {
        if (!mounted) return;
        context.reader.autoReading.pause('sidebar', false);
        gestureDetectorState?.clearIgnoreNextTap();
      });
    });
  }

  bool shouldShowChapterComments() {
    // Check if chapters exist
    if (context.reader.currentChapters == null) return false;

    // Check if setting is enabled
    var showChapterComments = appdata.settings.getReaderSetting(
      context.reader.cid,
      context.reader.type.sourceKey,
      'showChapterComments',
    );
    if (showChapterComments != true) return false;

    // Check if comic source supports chapter comments
    var source = ComicSource.find(context.reader.type.sourceKey);
    if (source == null || source.chapterCommentsLoader == null) return false;

    return true;
  }

  void openChapterComments() {
    var source = ComicSource.find(context.reader.type.sourceKey);
    if (source == null) return;

    var chapters = context.reader.currentChapters;
    if (chapters == null) return;

    var chapterIndex = context.reader.chapter - 1;
    var epId = chapters.ids.elementAt(chapterIndex);
    var chapterTitle = chapters.titles.elementAt(chapterIndex);

    showSideBar(
      context,
      ChapterCommentsPage(
        comicId: context.reader.cid,
        epId: epId,
        source: source,
        comicTitle: context.reader.widget.name,
        chapterTitle: chapterTitle,
      ),
    );
  }

  Widget buildEpChangeButton() {
    if (context.reader.currentChapters == null) return const SizedBox.shrink();

    final colors = context.colorScheme;
    final borderRadius = BorderRadius.circular(16);
    final value = showFloatingButtonValue;
    final arrow = Center(
      child: Icon(
        _getArrowIcon(isReversed, value == 0 ? lastValue : value),
        size: 24,
        color: colors.onPrimaryContainer,
      ),
    );
    Widget child = arrow;
    if (value != 0) {
      final label = _chapterDirectionLabel(value == 1);
      child = Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: Semantics(
          label: label,
          button: true,
          child: ClickInkWell(
            onTap: () {
              const source = ReadingNavigationSource.userSeek;
              if (value == 1) {
                context.reader.toNextChapter(source: source);
              } else {
                context.reader.toPrevChapter(source: source);
              }
              setFloatingButton(0);
            },
            borderRadius: borderRadius,
            child: arrow,
          ),
        ),
      );
    }
    return SizedBox.square(
      dimension: _chapterButtonSize,
      child: Material(
        color: colors.primaryContainer,
        borderRadius: borderRadius,
        elevation: 2,
        clipBehavior: Clip.antiAlias,
        child: child,
      ),
    );
  }

  IconData _getArrowIcon(bool reversed, int value) {
    final next = value == 1;
    final pointsRight = reversed ? !next : next;
    return pointsRight
        ? Icons.arrow_forward_ios_rounded
        : Icons.arrow_back_ios_new_rounded;
  }

  Future<Uint8List?> _loadBytesFromReference(ReaderImageReference ref) async {
    try {
      final bytes = await loadReaderOriginalImageBytes(
        ref,
        fallbackSourceKey: context.reader.type.sourceKey,
      );
      return mounted ? bytes : null;
    } catch (e) {
      if (mounted) context.showMessage(message: e.toString());
      return null;
    }
  }

  Future<ReaderImageReference?> _selectImageReference() async {
    var reader = context.reader;
    var imageViewController = context.reader.imageViewController;
    if (imageViewController == null || (reader.images?.isEmpty ?? true)) {
      return null;
    }

    bool needsSelection = false;
    int? singleImageIndex;

    if (imageViewController is GalleryModeState) {
      var range = imageViewController.getCurrentPageImageRange();
      if (range != null) {
        var (startIndex, endIndex) = range;
        int actualImageCount = endIndex - startIndex;
        if (actualImageCount == 1) {
          needsSelection = false;
          singleImageIndex = startIndex;
        } else {
          needsSelection = true;
        }
      }
    } else if (imageViewController is ContinuousModeState) {
      return imageViewController.centerImage;
    }

    if (!needsSelection && singleImageIndex != null) {
      final ref = imageViewController.getImageReferenceByIndex(
        singleImageIndex,
      );
      if (ref != null) {
        return ref;
      }
      final imageKey =
          (singleImageIndex >= 0 &&
              singleImageIndex < (reader.images?.length ?? 0))
          ? reader.images![singleImageIndex]
          : null;
      if (imageKey == null) return null;
      final file = imageKey.startsWith("file://")
          ? File(imageKey.substring(7))
          : null;
      return ReaderImageReference(
        imageKey: imageKey,
        sourceKey: reader.type.sourceKey,
        cid: reader.cid,
        eid: reader.eid,
        chapter: reader.chapter,
        page: singleImageIndex + 1,
        file: file,
      );
    } else {
      final location = await _showImageSelection();
      if (!mounted ||
          location == null ||
          !identical(imageViewController, reader.imageViewController)) {
        return null;
      }
      final ref = imageViewController.getImageReferenceByOffset(location);
      if (ref != null) {
        return ref;
      }
      var imageKey = imageViewController.getImageKeyByOffset(location);
      if (imageKey == null) {
        return null;
      }
      final index = reader.images?.indexOf(imageKey);
      final file = imageKey.startsWith("file://")
          ? File(imageKey.substring(7))
          : null;
      return ReaderImageReference(
        imageKey: imageKey,
        sourceKey: reader.type.sourceKey,
        cid: reader.cid,
        eid: reader.eid,
        chapter: reader.chapter,
        page: (index != null && index != -1) ? index + 1 : null,
        file: file,
      );
    }
  }

  Future<int?> selectImage() async {
    final selection = await _selectImageReference();
    if (selection == null) return null;
    if (selection.page != null) {
      return selection.page! - 1;
    }
    final index = context.reader.images?.indexOf(selection.imageKey);
    return (index != null && index != -1) ? index : null;
  }

  /// Same as [selectImage], but return the image data with its index.
  /// Returns (imageIndex, imageData) or null if cancelled.
  Future<(int, Uint8List)?> selectImageToData() async {
    final selection = await _selectImageReference();
    if (selection == null) {
      return null;
    }
    final data = await _loadBytesFromReference(selection);
    if (data == null) {
      return null;
    }
    final int i = (selection.page != null)
        ? selection.page! - 1
        : ((context.reader.images?.indexOf(selection.imageKey) ?? -1) >= 0
              ? context.reader.images!.indexOf(selection.imageKey)
              : 0);
    return (i, data);
  }

  Future<Offset?> _showImageSelection() async {
    if (_selectionReader != null) return null;
    final reader = context.reader;
    _selectionReader = reader;
    reader.autoReading.pause(_imageSelectionPause, true);
    try {
      if (_isOpen) openOrClose();
      return await showGeneralDialog<Offset>(
        context: context,
        useRootNavigator: false,
        barrierDismissible: true,
        barrierLabel: 'Cancel'.tl,
        barrierColor: Colors.transparent,
        transitionDuration: Duration.zero,
        pageBuilder: (context, _, _) => _SelectImageOverlayContent(
          onTap: (offset) => Navigator.of(context).pop(offset),
          onCancel: () => Navigator.of(context).pop(),
        ),
      );
    } finally {
      if (mounted) {
        _selectionReader = null;
        reader.autoReading.pause(_imageSelectionPause, false);
      }
    }
  }
}

class _BatteryWidget extends StatefulWidget {
  @override
  _BatteryWidgetState createState() => _BatteryWidgetState();
}

class _BatteryWidgetState extends State<_BatteryWidget> {
  late Battery _battery;
  late int _batteryLevel = 100;
  Timer? _timer;
  bool _hasBattery = false;
  BatteryState state = BatteryState.unknown;

  @override
  void initState() {
    super.initState();
    _battery = Battery();
    _checkBatteryAvailability();
  }

  void _checkBatteryAvailability() async {
    try {
      _batteryLevel = await _battery.batteryLevel;
      state = await _battery.batteryState;
      if (_batteryLevel > 0 && state != BatteryState.unknown) {
        setState(() {
          _hasBattery = true;
        });
        _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
          _battery.batteryLevel.then((level) {
            if (_batteryLevel != level) {
              setState(() {
                _batteryLevel = level;
              });
            }
          });
        });
      }
    } catch (_) {
      // ignore
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_hasBattery) {
      return const SizedBox.shrink(); //Empty Widget
    }
    return _batteryInfo(_batteryLevel);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Widget _batteryInfo(int batteryLevel) {
    IconData batteryIcon;
    Color batteryColor = context.colorScheme.onSurface;

    if (state == BatteryState.charging) {
      batteryIcon = Icons.battery_charging_full;
    } else if (batteryLevel >= 96) {
      batteryIcon = Icons.battery_full_sharp;
    } else if (batteryLevel >= 84) {
      batteryIcon = Icons.battery_6_bar_sharp;
    } else if (batteryLevel >= 72) {
      batteryIcon = Icons.battery_5_bar_sharp;
    } else if (batteryLevel >= 60) {
      batteryIcon = Icons.battery_4_bar_sharp;
    } else if (batteryLevel >= 48) {
      batteryIcon = Icons.battery_3_bar_sharp;
    } else if (batteryLevel >= 36) {
      batteryIcon = Icons.battery_2_bar_sharp;
    } else if (batteryLevel >= 24) {
      batteryIcon = Icons.battery_1_bar_sharp;
    } else if (batteryLevel >= 12) {
      batteryIcon = Icons.battery_0_bar_sharp;
    } else {
      batteryIcon = Icons.battery_alert_sharp;
      batteryColor = Colors.red;
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(width: 8),
        Icon(batteryIcon, size: 16, color: batteryColor),
        Text('$batteryLevel%'),
      ],
    );
  }
}

class _ClockWidget extends StatefulWidget {
  @override
  _ClockWidgetState createState() => _ClockWidgetState();
}

class _ClockWidgetState extends State<_ClockWidget> {
  late String _currentTime;
  late Timer _timer;

  @override
  void initState() {
    super.initState();
    _currentTime = _getCurrentTime();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final time = _getCurrentTime();
      if (_currentTime != time) {
        setState(() {
          _currentTime = time;
        });
      }
    });
  }

  String _getCurrentTime() {
    final now = DateTime.now();
    return "${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}";
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(_currentTime);
}

class _SelectImageOverlayContent extends StatelessWidget {
  const _SelectImageOverlayContent({
    required this.onTap,
    required this.onCancel,
  });

  final ValueChanged<Offset> onTap;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) => onTap(details.globalPosition),
      child: Material(
        color: Colors.black.withAlpha(50),
        child: SafeArea(
          minimum: const EdgeInsets.symmetric(horizontal: 16),
          child: Align(
            alignment: const Alignment(0, -0.8),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: (context.width - 32).clamp(0.0, double.infinity),
              ),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: colors.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.info_outline,
                      size: 20,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        "Click to select an image".tl,
                        style: TextStyle(fontSize: 16, color: colors.onSurface),
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton(onPressed: onCancel, child: Text('Cancel'.tl)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
