import 'screen_awake.dart';
import 'automatic_enhancement.dart';
import 'enhancement_panel.dart' show enhancementStatusText;
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/scheduler.dart';
import 'package:venera_plus/foundation/image_enhancement/residency.dart';
import 'package:venera_plus/foundation/image_enhancement/models.dart';
import 'package:venera_plus/foundation/image_enhancement/quality.dart';
import 'package:flutter/scheduler.dart' show SchedulerPhase;
import 'system_bars.dart';
import 'diagnostics_dialog.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/reader_diagnostics.dart';
import 'dart:async';
import 'package:dio/dio.dart' show CancelToken;
import 'package:venera_plus/network/remote_storage/remote_read_scheduler.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/features/reader/auto_reading.dart';

import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/network/images.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_memory_info/flutter_memory_info.dart';
import 'package:venera_plus/components/window_frame.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart'
    show isLocalComicPageKey, readLocalComicPage;
import 'package:venera_plus/features/reader/chapter_completion.dart';
import 'package:venera_plus/features/reader/comic_image.dart';
import 'package:venera_plus/features/reader/gallery_page_plan.dart';
import 'package:venera_plus/features/reader/gesture.dart';
import 'package:venera_plus/features/reader/images.dart';
import 'package:venera_plus/features/reader/reading_session.dart';
import 'package:venera_plus/features/reader/remote_progress.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart'
    show
        RemoteEpubChapter,
        RemoteEpubReading,
        RemoteLibraryEngines,
        epubStartId,
        rootChapterId;
import 'package:venera_plus/features/reader/scaffold.dart';
import 'package:venera_plus/foundation/volume_navigation.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:window_manager/window_manager.dart';

extension ReaderContext on BuildContext {
  ReaderState get reader => findAncestorStateOfType<ReaderState>()!;

  ReaderScaffoldState get readerScaffold =>
      findAncestorStateOfType<ReaderScaffoldState>()!;
}

class ReaderEntryLoading extends StatelessWidget {
  const ReaderEntryLoading({
    super.key,
    this.child = const Center(child: CircularProgressIndicator()),
  });

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Material(
      child: Stack(
        fit: StackFit.expand,
        children: [
          child,
          const PositionedDirectional(
            top: 4,
            start: 8,
            child: SafeArea(child: BackButton()),
          ),
        ],
      ),
    );
  }
}

class ReaderStatusFrame extends StatelessWidget {
  const ReaderStatusFrame({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Material(
      child: SafeArea(
        child: Column(
          children: [
            const Appbar(title: Text('')),
            Expanded(child: child),
          ],
        ),
      ),
    );
  }
}

class Reader extends StatefulWidget {
  const Reader({
    super.key,
    required this.type,
    this.sourceKey,
    required this.cid,
    required this.name,
    required this.chapters,
    required this.history,
    this.initialPage,
    this.initialChapter,
    this.initialChapterGroup,
    this.initialNavigationSource = ReadingNavigationSource.restore,
    this.returnSourceChanges = false,
    required this.author,
    required this.tags,
    this.updateSnapshot,
  });

  final ComicType type;
  final String? sourceKey;

  final String author;

  final List<String> tags;

  final String cid;

  final String name;

  final ComicChapters? chapters;

  /// Starts from 1, invalid values equal to 1
  final int? initialPage;

  /// Starts from 1, invalid values equal to 1
  final int? initialChapter;

  /// Starts from 1, invalid values equal to 1
  final int? initialChapterGroup;

  /// Origin of the position selected when this Reader is opened.
  final ReadingNavigationSource initialNavigationSource;
  final bool returnSourceChanges;

  final History history;
  final ComicUpdateSnapshot? updateSnapshot;
  @override
  State<Reader> createState() => ReaderState();
}

ReadingCatalog? readingCatalogFromComicChapters(ComicChapters? chapters) {
  if (chapters?.isPending == true) {
    return null;
  }
  final entries = _buildReadingChapters(chapters);
  return entries == null ? null : ReadingCatalog(entries);
}

List<ReadingChapter>? _buildReadingChapters(ComicChapters? chapters) {
  if (chapters == null) return null;
  final entries = <ReadingChapter>[];
  if (chapters.isGrouped) {
    var group = 0;
    for (final groupId in chapters.groups) {
      group++;
      var ep = 0;
      for (final id in chapters.getGroup(groupId).keys) {
        ep++;
        entries.add(
          ReadingChapter(id: id, ep: ep, group: group, groupId: groupId),
        );
      }
    }
  } else {
    var ep = 0;
    for (final id in chapters.ids) {
      ep++;
      entries.add(ReadingChapter(id: id, ep: ep));
    }
  }
  return entries;
}

class _PendingReaderNavigation {
  const _PendingReaderNavigation({
    required this.source,
    required this.commandId,
    required this.observedProgress,
    this.chapter,
    this.page,
  });

  final ReadingNavigationSource source;
  final String commandId;
  final ReadingProgress? observedProgress;
  final int? chapter;
  final int? page;

  bool matches(int currentChapter, int currentPage) =>
      (chapter == null || chapter == currentChapter) &&
      (page == null || page == currentPage);

  _PendingReaderNavigation withPage(int value) => _PendingReaderNavigation(
    source: source,
    commandId: commandId,
    observedProgress: observedProgress,
    chapter: chapter,
    page: value,
  );
}

class ReaderState extends State<Reader>
    with
        ReaderLocation,
        ReaderWindow,
        ReaderVolumeListener,
        ReaderImagePerPageHandler,
        WidgetsBindingObserver {
  late final AutoReadingController autoReadingController;
  AutoReadingController get autoReading => autoReadingController;
  final _screenAwake = ReaderScreenAwakeController(supported: App.isMobile);
  late final _systemBars = ReaderSystemBarsController(
    shouldHide: () => !_toolbarOpen && !_showSystemStatusBar,
  );
  bool _toolbarOpen = false;
  bool _foreground = true;
  final diagnostics = ReaderDiagnostics();
  late final automaticEnhancement = AutomaticEnhancement(this);
  bool get enhancementOnDemand => _configuration.onDemand;
  bool _routeActive = true;
  bool get automaticEnhancementActive =>
      _configuration.enabled && _foreground && _routeActive && !isLoading;
  final setupHint = FrameValue(false);
  final enhancementHint = FrameValue<({EnhancementSlot slot, String text})?>(
    null,
  );
  Timer? _hintTimer;
  bool _setupOffered = false;
  bool _successShown = false;
  bool _problemShown = false;

  void dismissEnhancementHint() {
    _hintTimer?.cancel();
    _hintTimer = null;
    setupHint.value = false;
    enhancementHint.value = null;
  }

  void offerEnhancementResult(ComicImageState page) {
    if (_toolbarOpen ||
        !eligibleForEnhancement(page) ||
        visibleEnhancements[page.slot] != page) {
      return;
    }
    final issue = page.enhancementStatus.value.issue;
    final setup = const {
      EnhancementIssue.missingTool,
      EnhancementIssue.missingModel,
      EnhancementIssue.family,
      EnhancementIssue.preset,
    }.contains(issue);
    // 每次阅读只提示一次成功、配置缺失和其他问题。双页同时完成时优先展示问题。
    if (setup) {
      if (_setupOffered) return;
      _setupOffered = true;
    } else if (issue != null) {
      if (_problemShown ||
          setupHint.value ||
          issue == EnhancementIssue.canceled) {
        return;
      }
      _problemShown = true;
    } else {
      if (_successShown || !page.showingAi || enhancementHint.value != null) {
        return;
      }
      _successShown = true;
    }
    _hintTimer?.cancel();
    setupHint.value = setup;
    // 双页布局可能在首帧后重新解码。提示只记录完成时的结果，不持有页面和纹理。
    enhancementHint.value = (
      slot: page.slot!,
      text: issue == EnhancementIssue.missingTool
          ? 'AI tools not configured. Tap to set up.'.tl
          : enhancementStatusText(page),
    );
    _hintTimer = Timer(
      Duration(seconds: issue == null ? 3 : 6),
      dismissEnhancementHint,
    );
  }

  void toolsResolved(ComicImageState page) {
    if (setupHint.value && visibleEnhancements.containsValue(page)) {
      dismissEnhancementHint();
    }
  }

  void _capacityChanged() {
    if (automaticEnhancementActive &&
        visibleEnhancements.values.any(
          (page) =>
              page.canRestoreTexture ||
              (page.enhancementStatus.value.issue ==
                      EnhancementIssue.sourceBudget &&
                  page.canRetrySource),
        )) {
      refreshEnhancementPages();
    }
  }

  final enhancementSources = ReaderSources();
  final enhancementTextures = ReaderTextures();
  final enhancementPages = <ComicImageState>{};
  final enhancementPageChanges = FrameValue(0);
  final visibleEnhancements = <EnhancementSlot, ComicImageState>{};

  // Order determines the default selection. A replacement State for the same
  // slot also needs a new status listener, even if its label did not change.
  void _publishEnhancements(Map<EnhancementSlot, ComicImageState> next) {
    if (visibleEnhancements.length == next.length) {
      final old = visibleEnhancements.entries.iterator;
      if (next.entries.every(
        (entry) =>
            old.moveNext() &&
            old.current.key == entry.key &&
            identical(old.current.value, entry.value),
      )) {
        return;
      }
    }
    visibleEnhancements
      ..clear()
      ..addAll(next);
    final hint = enhancementHint.value;
    if (hint != null && !setupHint.value && !next.containsKey(hint.slot)) {
      dismissEnhancementHint();
    }
    enhancementPageChanges.value++;
  }

  void detachEnhancementPage(ComicImageState page) {
    automaticEnhancement.detached(page);
    enhancementPages.remove(page);
    enhancementTextures.visible.remove(page);
    if (visibleEnhancements.containsValue(page)) {
      _publishEnhancements({
        for (final entry in visibleEnhancements.entries)
          if (!identical(entry.value, page)) entry.key: entry.value,
      });
    }
    refreshEnhancementPages();
  }

  bool _refreshScheduled = false;
  ImageEnhancementScheduler? _enhancements;
  ImageEnhancementScheduler get enhancements =>
      _enhancements ??= ImageEnhancementScheduler(sources: enhancementSources);
  late ({
    bool enabled,
    bool onDemand,
    Object? preset,
    SrQuality quality,
    String engine,
    String exe,
    String models,
  })
  _configuration;

  ({
    bool enabled,
    bool onDemand,
    Object? preset,
    SrQuality quality,
    String engine,
    String exe,
    String models,
  })
  _readEnhancementConfiguration() {
    final engine = appdata.settings['srEngine'] as String;
    final external = modelFamilies.containsKey(engine);
    return (
      enabled: readerSetting('srEnabled') == true,
      onDemand: readerSetting('srOnDemand') != false,
      preset: readerSetting('srPreset'),
      quality: automaticEnhancement.quality,
      engine: engine,
      exe: external
          ? appdata.settings[EnhancementModels.executableKey(engine)] as String
          : '',
      models: external
          ? appdata.settings[EnhancementModels.modelsKey(engine)] as String
          : '',
    );
  }

  void _configurationChanged() {
    final next = _readEnhancementConfiguration();
    final old = _configuration;
    if (next == old) {
      if (next.enabled) automaticEnhancement.updatePreloadCount();
      return;
    }
    _configuration = next;
    invalidateEnhancements(
      configurationChanged:
          old.quality != next.quality ||
          old.engine != next.engine ||
          old.models != next.models ||
          old.exe != next.exe,
    );
    if (old.enabled && !next.enabled) {
      // Re-enabling can re-admit the weak input of the same live stream.
      enhancementSources.clear();
      enhancementTextures.visible = {};
    }
    refreshEnhancementPages();
    if (WidgetsBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) update();
      });
    } else if (mounted) {
      update();
    }
  }

  bool eligibleForEnhancement(ComicImageState page) {
    if (!automaticEnhancementActive ||
        !page.activeForEnhancement ||
        !page.hasSettledBase ||
        page.slot == null) {
      return false;
    }
    final controller = imageViewController;
    if (controller is ContinuousModeState) {
      return controller.mounted && controller.isActiveEnhancementPage(page);
    }
    return page.slot!.chapter == chapter;
  }

  bool _moving = false;
  Object? _lastViewport;
  void refreshEnhancementPages({bool moving = false}) {
    if (moving && _configuration.enabled) _moving = true;
    if (_refreshScheduled || !mounted || !_configuration.enabled) return;
    _refreshScheduled = true;
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      _refreshScheduled = false;
      if (!mounted) return;
      final areas = <ComicImageState, double>{};
      for (final page in enhancementPages) {
        if (!eligibleForEnhancement(page)) continue;
        final area = page.visibleArea;
        if (area > 0) areas[page] = area;
      }
      final pages = areas.keys.toList();
      final controller = imageViewController;
      final part =
          pages.isNotEmpty &&
              controller is GalleryModeState &&
              controller.mounted
          ? controller.currentEnhancementPart
          : null;
      final current = pages.isEmpty
          ? null
          : sourceImagePageForCurrentReaderPage();
      int rank(ComicImageState state) {
        final slot = state.slot!;
        if (slot.chapter != chapter || slot.page != current) return 0;
        return slot.part == part ? 2 : 1;
      }

      pages.sort((a, b) {
        final priority = rank(b).compareTo(rank(a));
        return priority != 0 ? priority : areas[b]!.compareTo(areas[a]!);
      });
      final next = <EnhancementSlot, ComicImageState>{};
      for (final page in pages) {
        next.putIfAbsent(page.slot!, () => page);
      }
      enhancementSources.visible = {
        for (final page in pages) page.sourceIdentity,
      };
      enhancementTextures.visible = pages.toSet();
      enhancementTextures.trim();
      _publishEnhancements(next);
      // Scroll metrics and PhotoView can publish identical values every
      // frame (including during the chapter loading animation). Only changed
      // geometry should restart the debounce.
      final viewport = Object.hashAll([
        for (final page in pages) (page.slot, page.viewportBounds),
      ]);
      automaticEnhancement.sync(moving: _moving && viewport != _lastViewport);
      _lastViewport = viewport;
      _moving = false;
    });
    binding.ensureVisualUpdate();
  }

  void invalidateEnhancements({bool configurationChanged = false}) {
    dismissEnhancementHint();
    automaticEnhancement.invalidate(
      keepChoices:
          (!_foreground || !_routeActive) &&
          !isLoading &&
          _configuration.enabled,
    );
    _enhancements?.invalidate(resetFailures: configurationChanged);
    _publishEnhancements(const {});
    for (final page in enhancementPages.toList()) {
      page.resetEnhancement(
        restoreZoom: !isLoading && _foreground && _routeActive,
      );
      if (!_configuration.enabled) page.disableEnhancement();
    }
  }

  @override
  void didHaveMemoryPressure() {
    automaticEnhancement.memoryPressure();
    enhancementSources.trim();
    enhancementTextures.trim(pressure: true);
  }

  int _diagnosticGeneration = 0;

  void stopDiagnostics(ReaderDiagnosticStop reason) {
    _diagnosticGeneration++;
    diagnostics.stop(reason);
  }

  Future<void> showDiagnostics() async {
    final generation = _diagnosticGeneration;
    final start = await showDialog<bool>(
      context: context,
      builder: (_) => ReaderDiagnosticsDialog(diagnostics: diagnostics),
    );
    if (start != true ||
        !mounted ||
        !_foreground ||
        generation != _diagnosticGeneration) {
      return;
    }
    diagnostics.start(
      mode: mode.isGallery
          ? ReaderDiagnosticMode.paged
          : mode.isWaterfall
          ? ReaderDiagnosticMode.waterfall
          : ReaderDiagnosticMode.continuous,
      processingEnabled:
          appdata.settings['enableCustomImageProcessing'] == true,
      appVersion: App.version,
      refreshRate: View.of(context).display.refreshRate,
    );
  }

  void _syncScreenAwake() {
    unawaited(
      _screenAwake.setEnabled(
        mounted &&
            _foreground &&
            autoReadingController.isActive &&
            readerSetting('autoReadingKeepScreenOn') == true &&
            (ModalRoute.of(context)?.isCurrent ?? true),
      ),
    );
  }

  dynamic readerSetting(String key) =>
      appdata.settings.getReaderSetting(cid, type.sourceKey, key);

  bool get _showSystemStatusBar => readerSetting('showSystemStatusBar') == true;

  Future<void> applyReaderSystemUiMode({required bool toolbarOpen}) {
    if (App.isDesktop && toolbarOpen) stopKeyboardPaging();
    _toolbarOpen = toolbarOpen;
    return _systemBars.update();
  }

  @override
  void update() {
    if (!mounted) return;
    _syncScreenAwake();
    setState(() {});
  }

  /// The maximum page number for images only (excluding chapter comments page).
  /// This is used for display purposes and history recording.
  @override
  int get maxPage {
    if (images == null) return 1;
    final spreadPlan = gallerySpreadPlan;
    if (spreadPlan != null) return spreadPlan.pageCount;
    return !showSingleImageOnFirstPage()
        ? (images!.length / imagesPerPage).ceil()
        : 1 + ((images!.length - 1) / imagesPerPage).ceil();
  }

  /// Total pages including chapter comments page (used for internal page control).
  @override
  int get totalPages {
    var pages = maxPage;
    if (_shouldShowChapterCommentsAtEnd) pages++;
    return pages;
  }

  /// Whether the current page is the chapter comments page.
  @override
  bool get isOnChapterCommentsPage {
    return _shouldShowChapterCommentsAtEnd && pageValue > maxPage;
  }

  @override
  bool get hasMoreImages =>
      images is RemoteEpubChapter && !(images as RemoteEpubChapter).complete;

  bool get _shouldShowChapterCommentsAtEnd {
    if (hasMoreImages) return false;
    if (mode != ReaderMode.galleryLeftToRight &&
        mode != ReaderMode.galleryRightToLeft) {
      return false;
    }
    if (currentChapters == null) return false;
    var source = ComicSource.find(type.sourceKey);
    if (source?.chapterCommentsLoader == null) return false;
    return appdata.settings.getReaderSetting(
              cid,
              type.sourceKey,
              'showChapterComments',
            ) ==
            true &&
        appdata.settings.getReaderSetting(
              cid,
              type.sourceKey,
              'showChapterCommentsAtEnd',
            ) ==
            true;
  }

  @override
  ComicType get type => widget.type;

  @override
  String get cid => widget.cid;

  String get sourceKey => widget.sourceKey ?? type.sourceKey;

  String get eid =>
      readingChapter?.id ?? (epubCatalogPending ? epubStartId : '0');
  ReadingChapter? get readingChapter {
    final entry = _readingChapters.elementAtOrNull(chapter - 1);
    if (entry != null || !epubCatalogPending) return entry;
    final local = _localEpubChapters[chapter];
    return local == null ? null : ReadingChapter(id: local.id, ep: chapter);
  }

  String? get chapterTitle =>
      _localEpubChapters[chapter]?.title ??
      _chapterTitles.elementAtOrNull(chapter - 1);

  @override
  List<String>? images;

  late ReaderMode _mode;
  @override
  ReaderMode get mode => _mode;
  set mode(ReaderMode value) {
    stopDiagnostics(ReaderDiagnosticStop.interrupted);
    _mode = value;
  }

  @override
  bool get isPortrait =>
      MediaQuery.of(context).orientation == Orientation.portrait;

  History? history;
  bool localPageOrderChecked = false;
  late ComicChapters? currentChapters;
  final chapterChanges = ValueNotifier<int>(0);
  late List<ReadingChapter> _readingChapters;
  late List<String> _chapterTitles;
  late ReadingCatalog? _readingCatalog;

  bool get _pendingEpub => currentChapters?.isPending == true;
  bool get resolvingEpubIdentity =>
      epubCatalogPending && readingChapter == null;
  String? requestedEpubId;
  bool epubCatalogPending = false;
  final _localEpubChapters = <int, ({String id, String title})>{};
  final _catalogToken = CancelToken();
  Future<void>? _backgroundCatalog;
  bool _seekingNextChapter = false;

  void rememberLocalEpub(int number, String id, String title) {
    if (epubCatalogPending && number > _readingChapters.length) {
      _localEpubChapters[number] = (id: id, title: title);
    }
  }

  void applyEpubChapters(Map<String, String> titles, bool complete) {
    if (!mounted ||
        _catalogToken.isCancelled ||
        titles.containsKey(epubStartId)) {
      return;
    }
    final old = currentChapters?.allChapters;
    final wasAtUnconfirmedEnd = epubCatalogPending && chapter >= maxChapter;
    if (complete &&
        epubCatalogPending &&
        titles.length < chapter &&
        !isLoading) {
      // 文件更新后本地章可能已不存在，不能把当前图片归到另一章。
      return;
    }
    if (!complete &&
        (!epubCatalogPending ||
            (!_pendingEpub && (old?.length ?? 0) >= titles.length))) {
      return;
    }
    if (!epubCatalogPending &&
        old != null &&
        old.length == titles.length &&
        titles.entries.every((entry) => old[entry.key] == entry.value)) {
      return;
    }
    epubCatalogPending = !complete;
    currentChapters = ComicChapters(titles);
    _readingChapters = _buildReadingChapters(currentChapters)!;
    _chapterTitles = titles.values.toList(growable: false);
    _localEpubChapters.removeWhere(
      (number, _) => complete || number <= titles.length,
    );
    _readingCatalog = complete ? ReadingCatalog(_readingChapters) : null;
    _updateSnapshot = complete
        ? ComicUpdateSnapshot.fromChapters(titles)
        : null;
    chapterChanges.value++;
    if (!isLoading) {
      update();
      if (_readerContentReady &&
          (complete || (wasAtUnconfirmedEnd && chapter < maxChapter))) {
        final visible = images;
        final selected = chapter;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              isLoading ||
              selected != chapter ||
              !identical(images, visible)) {
            return;
          }
          updateHistory();
          notifyChapterCompletedIfNeeded();
        });
      }
    }
  }

  Future<bool> resolveEpubChapter(int number) async {
    if (!epubCatalogPending ||
        number <= _readingChapters.length ||
        _localEpubChapters.containsKey(number)) {
      return true;
    }
    final engine = RemoteLibraryEngines.forSearch(sourceKey);
    if (engine == null) return false;
    try {
      await engine.resolveEpubCatalog(
        cid,
        cancelToken: _catalogToken,
        through: number,
        onChapters: applyEpubChapters,
      );
    } catch (error) {
      if (mounted && !_catalogToken.isCancelled) {
        showToast(context: context, message: error.toString());
      }
      return false;
    }
    return mounted &&
        !_catalogToken.isCancelled &&
        number <= _readingChapters.length;
  }

  // 切换到本地章节后，目录由阅读器持有，生命周期不依赖当前图片列表。
  void continueLocalEpubCatalog() {
    if (!epubCatalogPending ||
        _backgroundCatalog != null ||
        images is RemoteEpubChapter ||
        _catalogToken.isCancelled) {
      return;
    }
    final engine = RemoteLibraryEngines.forSearch(sourceKey);
    if (engine == null) return;
    _backgroundCatalog =
        RemoteReadContext(priority: RemoteReadPriority.background)
            .run(
              () => engine.resolveEpubCatalog(
                cid,
                cancelToken: _catalogToken,
                onChapters: applyEpubChapters,
              ),
            )
            .catchError((Object error, StackTrace stack) {
              if (!_catalogToken.isCancelled) {
                Log.warning('EPUB', error.toString());
              }
            })
            .whenComplete(() => _backgroundCatalog = null);
  }

  @override
  bool toNextChapter({
    ReadingNavigationSource source = ReadingNavigationSource.userForward,
  }) {
    if (!epubCatalogPending || chapter < maxChapter) {
      return super.toNextChapter(source: source);
    }
    if (isLoading || _seekingNextChapter) return true;
    final from = chapter;
    final current = images;
    final origin = page;
    _seekingNextChapter = true;
    unawaited(
      resolveEpubChapter(from + 1).then((found) {
        _seekingNextChapter = false;
        if (found &&
            mounted &&
            !isLoading &&
            chapter == from &&
            page == origin &&
            identical(images, current)) {
          toChapter(from + 1, source: source);
        }
      }),
    );
    return true;
  }

  late String? sessionRoundId;
  late final String _initialNavigationCommandId;
  bool _initialNavigationSubmitted = false;
  ReadingProgress? _initialObservedProgress;
  bool _readingProgressResolutionComplete = true;
  String? _readingProgressResolutionError;
  bool _showProgressConflict = false;
  late ComicUpdateSnapshot? _updateSnapshot;
  bool _reportedMissingLocalFiles = false;

  void onLocalChapterRecoveredOnline() {
    if (!mounted || _reportedMissingLocalFiles) return;
    _reportedMissingLocalFiles = true;
    showToast(
      context: context,
      message:
          'Local chapter files are unavailable. Reading online instead.'.tl,
    );
  }

  late final ReadingSessionTracker _readingSession;
  final _chapterCompletionNotifier = ReaderChapterCompletionNotifier();
  bool _readerContentReady = false;
  RemoteProgressTracker? _remoteProgressTracker;

  @override
  bool isLoading = false;
  @override
  bool get canAcceptReaderPageChanges => _readerContentReady;

  var focusNode = FocusNode();
  final _scaffoldKey = GlobalKey<ReaderScaffoldState>();

  void stopKeyboardPaging() {
    if (imageViewController case final GalleryModeState gallery) {
      gallery.stopKeyboardPaging();
    }
  }

  void _onReaderFocusChanged() {
    if (!focusNode.hasPrimaryFocus) stopKeyboardPaging();
  }

  bool get _isCurrentReaderRoute {
    for (BuildContext? scope = context; scope != null;) {
      final route = ModalRoute.of(scope);
      if (route == null) break;
      if (!route.isCurrent) return false;
      scope = route.navigator?.context;
    }
    return true;
  }

  bool get canUseKeyboardPaging =>
      mounted &&
      _foreground &&
      (!App.isDesktop || !_toolbarOpen) &&
      focusNode.hasPrimaryFocus &&
      !isLoading &&
      _isCurrentReaderRoute;

  VoidCallback? _endArchiveReading;

  @override
  void initState() {
    _configuration = _readEnhancementConfiguration();
    enhancementSources.onAvailable = automaticEnhancement.sourceReady;
    enhancementSources.onCapacity = _capacityChanged;
    enhancementTextures.onCapacity = _capacityChanged;
    appdata.settings.addListener(_configurationChanged);
    _endArchiveReading = RemoteLibraryEngines.forSearch(
      sourceKey,
    )?.beginArchiveReading(cid);
    focusNode.addListener(_onReaderFocusChanged);
    mode = ReaderMode.fromKey(
      appdata.settings.getReaderSetting(cid, type.sourceKey, 'readerMode'),
    );
    autoReadingController = AutoReadingController(
      settings: () => AutoReadingSettings(
        gallery: mode.isGallery,
        skipUnavailableImages:
            readerSetting('autoReadingSkipUnavailableImages') == true,
        imageWaitSeconds:
            (readerSetting('autoReadingImageWaitSeconds') as num?)
                ?.toDouble() ??
            10,
        pageInterval:
            (readerSetting('autoPageTurningInterval') as num?)?.toDouble() ??
            5.0,
        pixelsPerSecond:
            (readerSetting('autoScrollSpeed') as num?)?.toDouble() ?? 80.0,
        stepped: readerSetting('autoScrollStyle') == 'stepped',
        stepsPerSecond:
            (readerSetting('autoScrollFrequency') as num?)?.toDouble() ?? 2.0,
        pixelsPerStep:
            (readerSetting('autoScrollDistance') as num?)?.toDouble() ?? 40.0,
      ),
      imageReadiness: () {
        final viewport = imageViewController;
        if (isOnChapterCommentsPage) {
          return const AutoReadingImageReadiness(
            AutoReadingImageState.ready,
            0,
          );
        }
        return viewport is AutoReadingImageViewport
            ? (viewport as AutoReadingImageViewport).autoReadingImages
            : const AutoReadingImageReadiness(AutoReadingImageState.blocked, 0);
      },
      canAdvance: () {
        final controller = imageViewController;
        if (controller is! AutoReadingViewport) return false;
        final viewport = controller as AutoReadingViewport;
        return mounted &&
            _readerContentReady &&
            !isLoading &&
            !isPageAnimating &&
            (ModalRoute.of(context)?.isCurrent ?? true) &&
            viewport.autoReadingReady;
      },
      advance: (distance) {
        final across = readerSetting('autoReadingAcrossChapters') == true;
        if (!mode.isGallery) {
          final controller = imageViewController;
          if (controller is! AutoReadingViewport) {
            return AutoReadingStep.waiting;
          }
          final viewport = controller as AutoReadingViewport;
          return viewport.autoScroll(distance, acrossChapters: across);
        }
        final controller = imageViewController;
        if (controller == null || isLoading) return AutoReadingStep.waiting;
        if (toNextPage(source: ReadingNavigationSource.automatic)) {
          return AutoReadingStep.advanced;
        }
        if (!controller.isAtLastVisualPartOfSource() &&
            readerSetting('autoReadingSkipUnavailableImages') != true) {
          return AutoReadingStep.waiting;
        }
        if (across && !isLastChapterOfGroup) {
          return toNextChapter(source: ReadingNavigationSource.automatic)
              ? AutoReadingStep.advanced
              : AutoReadingStep.waiting;
        }
        return AutoReadingStep.finished;
      },
    )..addListener(update);
    history = widget.history;
    currentChapters = widget.chapters;
    epubCatalogPending = _pendingEpub;
    _readingCatalog = readingCatalogFromComicChapters(currentChapters);
    _readingChapters = _readingCatalog?.chapters ?? const [];
    _chapterTitles =
        currentChapters?.titles.toList(growable: false) ?? const [];
    sessionRoundId = widget.history.activeRereadId;
    _updateSnapshot = epubCatalogPending
        ? null
        : widget.updateSnapshot ??
              ComicUpdateSnapshot.fromChapters(currentChapters?.toJson());
    _initialNavigationCommandId = const Uuid().v4();
    _applyInitialHistoryPosition(widget.history);
    _initialObservedProgress = _captureReadingProgressSnapshot();
    final catalog = _readingCatalog;
    final hasExplicitTarget =
        widget.initialChapter != null ||
        widget.initialPage != null ||
        widget.initialChapterGroup != null;
    // Resume restoration must not gate or later reset an explicit target.
    _readingProgressResolutionComplete = catalog == null || hasExplicitTarget;
    if (catalog != null) {
      unawaited(_resolveInitialReadingProgress(catalog));
    }
    _readingSession = createReadingSessionTracker();
    setImageCacheSize();
    Future.delayed(const Duration(milliseconds: 200), () {
      LocalFavoritesManager().onRead(cid, type);
    });
    final updateProgressFunc = ComicSource.find(
      type.sourceKey,
    )?.updateReadProgressFunc;
    if (updateProgressFunc != null) {
      _remoteProgressTracker = RemoteProgressTracker(
        comicId: cid,
        onUpdateProgress: updateProgressFunc,
        onError: (error, stackTrace) {
          Log.error(
            'Reader',
            'Failed to update remote read progress: $error',
            stackTrace,
          );
        },
      );
    }

    super.initState();
    if (ExternalCliImageEnhancer.supported && App.isInitialized) {
      unawaited(ExternalCliImageEnhancer.initialize());
    }
    final lifecycleState = WidgetsBinding.instance.lifecycleState;
    _foreground =
        lifecycleState == null || lifecycleState == AppLifecycleState.resumed;
    _systemBars.setForeground(_foreground);
    WidgetsBinding.instance.addObserver(this);
  }

  @protected
  ReadingSessionTracker createReadingSessionTracker({
    Duration Function()? elapsedNow,
  }) => ReadingSessionTracker(
    elapsedNow: elapsedNow,
    onDuration: (duration) =>
        HistoryManager().addReadDuration(history ?? widget.history, duration),
    onError: (error, stackTrace) {
      Log.error(
        'Reader',
        'Failed to save reading duration: $error',
        stackTrace,
      );
    },
  );

  void _applyInitialHistoryPosition(History savedHistory) {
    final resumePosition = savedHistory.resumePosition;
    final hasExplicitTarget =
        widget.initialChapter != null ||
        widget.initialPage != null ||
        widget.initialChapterGroup != null;
    final resumeId = resumePosition?.chapterId;
    if (!hasExplicitTarget &&
        _pendingEpub &&
        resumeId != null &&
        (resumeId == rootChapterId || resumeId.startsWith('__epub_range_'))) {
      requestedEpubId = resumeId;
    }
    final resolvedResumeIndex = resumePosition == null
        ? null
        : _pendingEpub &&
              resumeId != null &&
              resumeId.startsWith('__epub_range_')
        ? int.tryParse(resumeId.substring('__epub_range_'.length))
        : _readingCatalog?.indexOf(resumePosition);
    final resolvedResumeChapter = resolvedResumeIndex == null
        ? null
        : resolvedResumeIndex + 1;
    final progress =
        savedHistory.readingProgress ??
        (resumePosition == null
            ? null
            : ReadingProgress.seed(
                resumePosition,
                time: savedHistory.time.millisecondsSinceEpoch,
              ));
    final catalog = _readingCatalog;
    final unmappableProgress =
        catalog != null &&
        progress != null &&
        progress.normalizeForCatalog(catalog) == null;
    final unresolvedResume =
        !hasExplicitTarget &&
        resumePosition != null &&
        currentChapters != null &&
        resolvedResumeChapter == null;
    final unmappableChapterlessProgress =
        !hasExplicitTarget &&
        _readingCatalog == null &&
        progress != null &&
        (progress.hasOrderConflict ||
            (resumePosition != null &&
                (resumePosition.ep != 1 && !_pendingEpub ||
                    resumePosition.group != null ||
                    resumePosition.groupId != null)));
    _showProgressConflict =
        !hasExplicitTarget &&
        ((_readingCatalog != null &&
                (savedHistory.hasOrderConflict ||
                    unresolvedResume ||
                    unmappableProgress)) ||
            unmappableChapterlessProgress);
    chapter =
        widget.initialChapter ??
        (hasExplicitTarget
            ? 1
            : resolvedResumeChapter ?? resumePosition?.ep ?? 1);
    if (chapter < 1) {
      chapter = 1;
    }
    final initialGroup = widget.initialChapterGroup;
    if (initialGroup != null && currentChapters?.isGrouped == true) {
      for (int i = 0; i < (initialGroup - 1); i++) {
        chapter += currentChapters!.getGroupByIndex(i).length;
      }
    }
    pageValue = normalizeReaderInitialPage(
      widget.initialPage ?? (hasExplicitTarget ? 1 : resumePosition?.page),
    );
  }

  Future<void> _resolveInitialReadingProgress(ReadingCatalog catalog) async {
    final hasExplicitTarget =
        widget.initialChapter != null ||
        widget.initialPage != null ||
        widget.initialChapterGroup != null;
    try {
      final resolved = await HistoryManager().resolveReadingProgressCatalog(
        widget.history,
        catalog,
      );
      if (!mounted) return;
      setState(() {
        if (!_initialNavigationSubmitted) {
          history = resolved;
          sessionRoundId = resolved.activeRereadId;
          if (!hasExplicitTarget) {
            _applyInitialHistoryPosition(resolved);
            if (_isInitialized) initImagesPerPage(pageValue);
          }
          _initialObservedProgress = _captureReadingProgressSnapshot();
        }
        _readingProgressResolutionError = null;
        _readingProgressResolutionComplete = true;
      });
    } catch (error, stackTrace) {
      Log.error(
        'Reader',
        'Failed to resolve saved reading progress: $error',
        stackTrace,
      );
      if (!mounted) return;
      if (hasExplicitTarget) {
        setState(() {
          _readingProgressResolutionError = null;
          _readingProgressResolutionComplete = true;
        });
        return;
      }
      setState(() => _readingProgressResolutionError = error.toString());
    }
  }

  void _retryInitialReadingProgressResolution() {
    final catalog = _readingCatalog;
    if (catalog == null) return;
    setState(() {
      _readingProgressResolutionError = null;
      _readingProgressResolutionComplete = false;
    });
    unawaited(_resolveInitialReadingProgress(catalog));
  }

  bool _isInitialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = _isCurrentReaderRoute;
    if (_routeActive != active) {
      _routeActive = active;
      if (_configuration.enabled) {
        if (active) {
          refreshEnhancementPages();
        } else {
          invalidateEnhancements();
        }
      }
    }
    unawaited(_systemBars.attach(ModalRoute.of(context)));
    _systemBars.imeVisibilityChanged(View.of(context).viewInsets.bottom > 0);
    if (!_isInitialized) {
      initImagesPerPage(pageValue);
      _isInitialized = true;
    } else {
      // For orientation changed
      _checkImagesPerPageChange();
    }
    initReaderWindow();
  }

  int _bookmarkNavigationGeneration = 0;

  bool goToBookmark(ImageFavorite bookmark) {
    if (isLoading || bookmark.id != cid || bookmark.sourceKey != sourceKey) {
      return false;
    }
    if (epubCatalogPending &&
        (bookmark.eid == epubStartId || bookmark.eid == '0')) {
      return false;
    }
    final ids = currentChapters?.ids.toList();
    var index = ids?.indexOf(bookmark.eid) ?? -1;
    if (ids != null &&
        bookmark.ep > 0 &&
        bookmark.ep <= ids.length &&
        ids[bookmark.ep - 1] == bookmark.eid) {
      index = bookmark.ep - 1;
    }
    // EPUB 书签记录的是正文范围编号，可先交给本地命中或在线索引确认。
    if (epubCatalogPending && index < 0) {
      final match = RegExp(r'^__epub_range_(\d+)$').firstMatch(bookmark.eid);
      index = bookmark.eid == rootChapterId
          ? 0
          : match == null
          ? -1
          : int.tryParse(match.group(1)!) ?? -1;
    }
    if (ids != null && index < 0 && bookmark.eid.isNotEmpty) return false;
    final targetChapter = ids == null
        ? 1
        : index >= 0
        ? index + 1
        : bookmark.ep;
    if (targetChapter < 1 ||
        (!epubCatalogPending && targetChapter > maxChapter)) {
      return false;
    }
    requestedEpubId = epubCatalogPending ? bookmark.eid : null;
    onReaderContentLoading();
    chapter = targetChapter;
    pageValue = normalizeReaderInitialPage(bookmark.page);
    initImagesPerPage(pageValue);
    jumpToLastPageOnLoad = false;
    targetLastVisualPage = false;
    beginNavigationCommand(
      ReadingNavigationSource.userSeek,
      chapter: targetChapter,
    );
    _bookmarkNavigationGeneration++;
    update();
    return true;
  }

  void setImageCacheSize() async {
    var availableRAM = await MemoryInfo.getFreePhysicalMemorySize();
    if (availableRAM == null) return;
    int maxImageCacheSize;
    if (availableRAM < 1 << 30) {
      maxImageCacheSize = 100 << 20;
    } else if (availableRAM < 2 << 30) {
      maxImageCacheSize = 200 << 20;
    } else if (availableRAM < 4 << 30) {
      maxImageCacheSize = 300 << 20;
    } else {
      maxImageCacheSize = 500 << 20;
    }
    Log.info(
      "Reader",
      "Detect available RAM: $availableRAM, set image cache size to $maxImageCacheSize",
    );
    PaintingBinding.instance.imageCache.maximumSizeBytes = maxImageCacheSize;
    if (mounted) refreshEnhancementPages();
  }

  @override
  void dispose() {
    _endArchiveReading?.call();
    stopKeyboardPaging();
    focusNode.removeListener(_onReaderFocusChanged);
    resetPageAnimation();
    enhancementSources.onCapacity = null;
    enhancementTextures.onCapacity = null;
    _hintTimer?.cancel();
    enhancementHint.dispose();
    setupHint.dispose();
    automaticEnhancement.dispose();
    _enhancements?.invalidate();
    enhancementPageChanges.dispose();
    appdata.settings.removeListener(_configurationChanged);
    enhancementSources.dispose();
    enhancementTextures.dispose();
    diagnostics.dispose();
    _catalogToken.cancel();
    chapterChanges.dispose();
    WidgetsBinding.instance.removeObserver(this);
    if (isFullscreen) {
      fullscreen();
    }
    autoPageTurningTimer?.cancel();
    unawaited(_screenAwake.dispose());
    autoReadingController.removeListener(update);
    autoReadingController.dispose();
    clearNavigationCommands();
    unawaited(_remoteProgressTracker?.dispose());
    unawaited(
      () async {
        await _readingSession.dispose();
        await HistoryManager().flushReadingProgress(id: cid, type: type);
        await ReadingSessionTracker.onReaderClosed?.call();
      }().catchError((Object error, StackTrace stackTrace) {
        Log.error('Reader', 'Failed to finish reading: $error', stackTrace);
      }),
    );
    focusNode.dispose();
    unawaited(_systemBars.dispose());
    PaintingBinding.instance.imageCache.maximumSizeBytes = 100 << 20;
    disposeReaderWindow();
    super.dispose();
  }

  @override
  void onReaderContentLoading({bool keepImageViewController = false}) {
    if (!mounted) return;
    isLoading = true;
    invalidateEnhancements();
    if (!keepImageViewController) enhancementSources.clear();
    super.onReaderContentLoading(
      keepImageViewController: keepImageViewController,
    );
    _readerContentReady = false;
    flushRemoteProgress();
    unawaited(_readingSession.pause());
  }

  void onReaderContentReady() {
    if (!mounted) return;
    isLoading = false;
    refreshEnhancementPages();
    _readerContentReady = images?.isNotEmpty ?? false;
    if (_readerContentReady) continueLocalEpubCatalog();
    if (_readerContentReady &&
        !_initialNavigationSubmitted &&
        widget.initialPage != null &&
        pageValue > maxPage) {
      // 外部链接可能没有总页数，图片加载后将初始目标限制在实际正文内。
      pageValue = images!.length;
      initImagesPerPage(pageValue);
    }
    final lifecycleState = WidgetsBinding.instance.lifecycleState;
    if (lifecycleState == null || lifecycleState == AppLifecycleState.resumed) {
      _readingSession.start();
    }
    unawaited(_notifyChapterCompletedIfNeeded());
  }

  @override
  void didChangeMetrics() {
    refreshEnhancementPages();
    _systemBars.imeVisibilityChanged(View.of(context).viewInsets.bottom > 0);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasForeground = _foreground;
    _foreground = state == AppLifecycleState.resumed;
    if (wasForeground != _foreground && _configuration.enabled) {
      if (_foreground) {
        refreshEnhancementPages();
      } else {
        invalidateEnhancements();
      }
    }
    if (!_foreground) stopKeyboardPaging();
    _systemBars.setForeground(_foreground);
    if (!_foreground) stopDiagnostics(ReaderDiagnosticStop.background);
    autoReadingController.pause(
      'lifecycle',
      state != AppLifecycleState.resumed,
    );
    switch (state) {
      case AppLifecycleState.resumed:
        if (_readerContentReady) {
          _readingSession.start();
          unawaited(_notifyChapterCompletedIfNeeded());
        }
        return;
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        flushRemoteProgress();
        unawaited(() async {
          await _readingSession.pause();
          await HistoryManager().flushReadingProgress(id: cid, type: type);
        }());
    }
  }

  @override
  void flushRemoteProgress() {
    unawaited(_remoteProgressTracker?.flush());
  }

  @override
  Widget build(BuildContext context) {
    if (_readingProgressResolutionError case final error?) {
      return ReaderStatusFrame(
        child: NetworkError(
          message: 'Unable to resolve saved reading progress: @error'.tlParams({
            'error': error,
          }),
          withAppbar: false,
          retry: _retryInitialReadingProgressResolution,
        ),
      );
    }
    if (!_readingProgressResolutionComplete) {
      return ReaderEntryLoading(
        child: Center(
          child: CircularProgressIndicator(
            value: readerReducesMotion(cid, type.sourceKey) ? .5 : null,
          ),
        ),
      );
    }
    if (_showProgressConflict) {
      return ReaderStatusFrame(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(20),
              child: Text(
                'Saved reading position is ambiguous. Select a chapter to continue.'
                    .tl,
                textAlign: TextAlign.center,
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: _readingCatalog == null
                    ? 1
                    : _readingChapters.length,
                itemBuilder: (context, index) {
                  final chapterEntry = _readingCatalog == null
                      ? null
                      : _readingChapters[index];
                  final title = chapterEntry == null
                      ? widget.name
                      : currentChapters?.allChapters[chapterEntry.id] ??
                            chapterEntry.id;
                  return ListTile(
                    title: Text(
                      chapterEntry?.groupId == null
                          ? title
                          : '${chapterEntry?.groupId} · $title',
                    ),
                    onTap: () => _selectProgressConflictChapter(index + 1),
                  );
                },
              ),
            ),
          ],
        ),
      );
    }
    _checkImagesPerPageChange();
    _syncScreenAwake();
    return ListenableBuilder(
      listenable: appdata.settings,
      builder: (context, child) => VolumePageScope(
        enabled: readerSetting('enableTurnPageByVolumeKey') == true,
        onPrevious: onUp,
        onNext: onDown,
        child: child!,
      ),
      child: _readerFocus(),
    );
  }

  Widget _readerFocus() {
    return Focus(
      focusNode: focusNode,
      autofocus: true,
      onKeyEvent: onKeyEvent,
      child: AnimationPolicy(
        listenable: appdata.settings,
        animationsDisabled: readerMotionPreference(cid, type.sourceKey),
        child: Overlay.wrap(
          child: ReaderScaffold(
            key: _scaffoldKey,
            child: ReaderGestureDetector(
              child: ReaderImages(
                key: Key(
                  '${mode.isWaterfall ? mode.key : chapter}:$_bookmarkNavigationGeneration',
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _selectProgressConflictChapter(int selectedChapter) {
    if (selectedChapter < 1 || selectedChapter > maxChapter) return;
    setState(() => _showProgressConflict = false);
    toChapter(selectedChapter, source: ReadingNavigationSource.userSeek);
  }

  KeyEventResult onKeyEvent(FocusNode node, KeyEvent event) {
    final menuKey = event.logicalKey == LogicalKeyboardKey.keyM;
    if (menuKey || event.logicalKey == LogicalKeyboardKey.space) {
      final keyboard = HardwareKeyboard.instance;
      final focusContext = FocusManager.instance.primaryFocus?.context;
      if (menuKey &&
          (focusContext?.widget is EditableText ||
              focusContext?.findAncestorWidgetOfExactType<EditableText>() !=
                  null)) {
        return KeyEventResult.ignored;
      }
      // 子控件拥有焦点时，空格仍交给文本输入和按钮的激活动作。
      if (!App.isDesktop ||
          (event is! KeyDownEvent && (menuKey || event is! KeyRepeatEvent)) ||
          keyboard.isControlPressed ||
          keyboard.isAltPressed ||
          keyboard.isMetaPressed ||
          (!node.hasPrimaryFocus &&
              !(menuKey &&
                  _scaffoldKey.currentState?.hasToolbarFocus == true)) ||
          !_foreground ||
          isLoading ||
          imageViewController == null ||
          (menuKey
              ? keyboard.isShiftPressed || event.synthesized || isPageAnimating
              : _toolbarOpen) ||
          isOnChapterCommentsPage) {
        return KeyEventResult.ignored;
      }
      // 菜单和弹窗可以由外层导航器打开，内层阅读路由仍可能是当前路由。
      if (!_isCurrentReaderRoute) return KeyEventResult.ignored;
      if (menuKey) {
        final scaffold = _scaffoldKey.currentState;
        if (scaffold == null) return KeyEventResult.ignored;
        scaffold.openOrClose();
      } else if (keyboard.isShiftPressed) {
        toPrevPage();
      } else {
        toNextPage();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.f12 && event is KeyUpEvent) {
      fullscreen();
    }
    imageViewController?.handleKeyEvent(event);
    return KeyEventResult.ignored;
  }

  @override
  int get maxChapter => epubCatalogPending && chapter > _readingChapters.length
      ? chapter
      : currentChapters == null
      ? 1
      : _readingChapters.length;

  bool get isSplitDualPageEnabled =>
      mode.isGallery &&
      imagesPerPage == 1 &&
      appdata.settings.getReaderSetting(cid, type.sourceKey, 'splitDualPage') ==
          true;

  @override
  void onPageChanged() {
    onPageChangedForNavigation(ReadingNavigationSource.passive);
  }

  @override
  void onPageChangedForNavigation(
    ReadingNavigationSource source, {
    String? commandId,
    bool recordProgress = true,
  }) {
    if (hasMoreImages &&
        source != ReadingNavigationSource.passive &&
        source != ReadingNavigationSource.layout) {
      onIndexDemand?.call();
    }
    updateHistory(
      source: source,
      commandId: commandId,
      recordProgress: recordProgress,
    );
    if (consumeChapterCompletionSuppression()) {
      return;
    }
    unawaited(_notifyChapterCompletedIfNeeded());
  }

  void notifyChapterCompletedIfNeeded() {
    unawaited(_notifyChapterCompletedIfNeeded());
  }

  Future<void> _notifyChapterCompletedIfNeeded() async {
    if (!mounted ||
        hasMoreImages ||
        (epubCatalogPending && chapter >= maxChapter)) {
      return;
    }
    final lifecycleState = WidgetsBinding.instance.lifecycleState;
    if (!canCompleteReaderChapter(
      isContentReady: _readerContentReady,
      isActive:
          lifecycleState == null || lifecycleState == AppLifecycleState.resumed,
      hasImages: images?.isNotEmpty ?? false,
      page: page,
      lastImagePage: maxPage,
      totalPages: totalPages,
      chapter: chapter,
      maxChapter: maxChapter,
      isGallerySplitEnabled: isSplitDualPageEnabled || usesGallerySpread,
      controller: imageViewController,
    )) {
      return;
    }
    final chapters = currentChapters;
    final String chapterKey;
    final String? completedChapterTitle;
    final String? groupId;
    final bool isLast;
    if (chapters != null) {
      final currentChapter = readingChapter;
      final key = currentChapter?.id;
      final title = chapterTitle;
      if (key == null || title == null) {
        return;
      }
      chapterKey = key;
      completedChapterTitle = title;
      groupId = currentChapter?.groupId;
      isLast = chapter >= maxChapter;
    } else {
      chapterKey = '';
      completedChapterTitle = null;
      groupId = null;
      isLast = true;
    }
    final snapshot = _updateSnapshot;
    if (snapshot != null) {
      final expectedPages =
          snapshot.chapterPageCounts[snapshot.chapterKeyFor(
            chapterKey,
            groupId: groupId,
          )] ??
          (chapters == null ? snapshot.maxPage : null);
      if (expectedPages != null && images!.length < expectedPages) return;
    }
    try {
      await _chapterCompletionNotifier.notify(
        isAtEnd: true,
        event: ReaderChapterCompletedEvent(
          sourceKey: type.sourceKey,
          comicId: cid,
          chapterKey: chapterKey,
          chapterTitle: completedChapterTitle,
          groupId: groupId,
          isLastChapter: isLast,
          updateSnapshot: _updateSnapshot,
          comicType: type,
        ),
      );
    } catch (error, stackTrace) {
      Log.error(
        'Reader',
        'Failed to notify chapter completion: $error',
        stackTrace,
      );
    }
  }

  void updateHistory({
    ReadingNavigationSource source = ReadingNavigationSource.passive,
    String? commandId,
    bool recordProgress = true,
  }) {
    if (!recordProgress ||
        waitingForIndex ||
        !_readerContentReady ||
        isLoading ||
        images == null ||
        images!.isEmpty ||
        _showProgressConflict) {
      return;
    }
    final item = history;
    if (item == null) return;

    var submittedSource = source;
    var submittedCommandId = commandId;
    final pending = _pendingNavigation;
    if (pending != null) {
      if (!pending.matches(chapter, page)) return;
      submittedSource = pending.source;
      submittedCommandId = pending.commandId;
      _pendingNavigation = null;
    } else if (!_initialNavigationSubmitted &&
        submittedSource == ReadingNavigationSource.passive) {
      submittedSource = widget.initialNavigationSource;
      submittedCommandId = _initialNavigationCommandId;
    }
    if (!_initialNavigationSubmitted && submittedCommandId == null) {
      submittedCommandId = _initialNavigationCommandId;
    }
    if ((submittedSource == ReadingNavigationSource.userBackward ||
            submittedSource == ReadingNavigationSource.userSeek ||
            submittedSource == ReadingNavigationSource.userConfirm) &&
        submittedCommandId == null) {
      submittedCommandId = createNavigationCommandId();
    }
    final isInitialCommand = submittedCommandId == _initialNavigationCommandId;
    final storedObservedProgress =
        submittedCommandId == null || isInitialCommand
        ? null
        : takeObservedProgressForNavigation(submittedCommandId);
    final actionObservedProgress = isInitialCommand
        ? _initialObservedProgress
        : pending?.observedProgress ?? storedObservedProgress;
    final retainsObservation =
        submittedCommandId != null &&
        _retainObservedProgressCommandIds.contains(submittedCommandId);

    final sourcePage =
        !hasMoreImages &&
            usesGallerySpread &&
            page >= maxPage &&
            imageViewController?.isCurrentSourceSizeResolved() == true
        ? images!.length
        : sourceImagePageForCurrentReaderPage();
    final chapterEntry = readingChapter;
    final localEpisode = chapterEntry?.ep ?? chapter;
    final position = ReadingPosition(
      ep: localEpisode,
      page: sourcePage,
      group: chapterEntry?.group,
      chapterId: chapterEntry?.id,
      groupId: chapterEntry?.groupId,
    );

    item.page = sourcePage;
    item.pageCountPending =
        hasMoreImages || (epubCatalogPending && chapter >= maxChapter);
    item.maxPage = item.pageCountPending ? null : images!.length;
    item.ep = localEpisode;
    // 目录未确定时保留原图位置和已确认的章节身份，不用前缀长度当总章数。
    final chapterList = epubCatalogPending ? null : currentChapters;
    final groupIndex = chapterEntry?.group;
    item.chapterTitle = chapterEntry == null ? null : chapterTitle;
    item.groupTitle = groupIndex == null
        ? null
        : chapterList?.groups.elementAtOrNull(groupIndex - 1);
    item.maxChapter = groupIndex == null
        ? chapterList?.length
        : chapterList?.getGroupByIndex(groupIndex - 1).length;

    if (chapterEntry?.group != null) {
      item.group = chapterEntry!.group;
      item.readEpisode.add('${chapterEntry.group}-$localEpisode');
    } else {
      item.group = null;
      item.readEpisode.add(chapter.toString());
    }
    item.time = DateTime.now();

    final progress = HistoryManager().recordReadingProgress(
      item,
      position: position,
      source: submittedSource,
      sessionRoundId: sessionRoundId,
      commandId: submittedCommandId,
      catalog: _readingCatalog,
      observedProgress:
          retainsObservation ||
              submittedSource == ReadingNavigationSource.userBackward ||
              submittedSource == ReadingNavigationSource.userSeek ||
              submittedSource == ReadingNavigationSource.userConfirm
          ? actionObservedProgress
          : null,
      onLocalProgressRecorded: retainsObservation
          ? retainLocallyRecordedNavigationProgress
          : null,
    );
    if ((submittedSource == ReadingNavigationSource.userBackward ||
            submittedSource == ReadingNavigationSource.userSeek) &&
        submittedCommandId != null &&
        progress.isActiveRound(submittedCommandId)) {
      sessionRoundId = submittedCommandId;
    }
    _initialNavigationSubmitted = true;
    if (isInitialCommand) _initialObservedProgress = null;

    final remoteEpId = chapterEntry?.id;
    if (remoteEpId != null && remoteEpId.isNotEmpty) {
      _remoteProgressTracker?.schedule(remoteEpId, sourcePage);
    }
  }

  @override
  ReadingProgress? captureObservedProgressForNavigation() =>
      _captureReadingProgressSnapshot();

  ReadingProgress? _captureReadingProgressSnapshot() {
    final item = history;
    if (item == null) return null;
    final latestManager = HistoryManager.cache;
    final latestProgress = latestManager?.isInitialized == true
        ? latestManager!.find(widget.cid, widget.type)?.readingProgress
        : null;
    final progress = item.readingProgress;
    if (latestProgress != null) {
      return progress == null || identical(progress, latestProgress)
          ? latestProgress
          : latestProgress.merge(progress);
    }
    if (progress != null) return progress;

    final savedPosition = item.resumePosition;
    final savedChapterIndex = savedPosition == null
        ? null
        : _readingCatalog?.indexOf(savedPosition);
    final chapterEntry = savedPosition == null
        ? readingChapter
        : savedChapterIndex == null
        ? null
        : _readingChapters.elementAtOrNull(savedChapterIndex);
    final sourcePage =
        savedPosition?.page ??
        (images == null || images!.isEmpty
            ? pageValue
            : sourceImagePageForCurrentReaderPage());
    final position = savedPosition != null && chapterEntry == null
        ? savedPosition
        : ReadingPosition(
            ep: chapterEntry?.ep ?? savedPosition?.ep ?? chapter,
            page: sourcePage,
            group: chapterEntry?.group ?? savedPosition?.group,
            chapterId: chapterEntry?.id ?? savedPosition?.chapterId,
            groupId: chapterEntry?.groupId ?? savedPosition?.groupId,
          );
    return ReadingProgress.seed(position, catalog: _readingCatalog);
  }

  @override
  bool isFirstChapterOfGroupFor(int chapter) {
    if (currentChapters?.isGrouped ?? false) {
      int c = chapter - 1;
      int g = 1;
      while (c > 0 && g <= currentChapters!.groupCount) {
        c -= currentChapters!.getGroupByIndex(g - 1).length;
        g++;
      }
      return c == 0;
    }
    return chapter == 1;
  }

  @override
  bool isLastChapterOfGroupFor(int chapter) {
    if (currentChapters?.isGrouped ?? false) {
      int c = chapter;
      int g = 1;
      while (c > 0 && g <= currentChapters!.groupCount) {
        c -= currentChapters!.getGroupByIndex(g - 1).length;
        g++;
      }
      return c == 0;
    }
    return !epubCatalogPending && chapter == maxChapter;
  }

  @override
  bool get isFirstChapterOfGroup => isFirstChapterOfGroupFor(chapter);

  @override
  bool get isLastChapterOfGroup => isLastChapterOfGroupFor(chapter);

  /// Get the size of the reader.
  /// The size is not always the same as the size of the screen.
  Size get size {
    var renderBox = context.findRenderObject() as RenderBox;
    return renderBox.size;
  }
}

mixin ReaderImagePerPageHandler on ReaderLocation {
  late int _lastImagesPerPage;

  late bool _lastOrientation;

  late bool _lastSingleImageOnFirstPage;
  late bool _lastUsesGallerySpread;
  int? _sourceImageAnchor;
  int? _sourceAnchorChapter;
  int? _sourceAnchorReaderPage;
  List<String>? _spreadImages;
  int? _spreadChapter;
  final _wideSpreadImages = <int>{};
  GallerySpreadPlan? _spreadPlan;

  /// Track if we were on the chapter comments page before orientation change
  bool _wasOnCommentsPage = false;

  bool get isPortrait;

  ReaderMode get mode;

  /// Whether the current page is the chapter comments page
  bool get isOnChapterCommentsPage;

  /// Get images list for calculating maxPage
  List<String>? get images;

  bool get usesGallerySpread =>
      imagesPerPage == 2 && mode.isGallery && !mode.isTopToBottom;

  GallerySpreadPlan? get gallerySpreadPlan => usesGallerySpread
      ? _spreadPlanForCover(showSingleImageOnFirstPage())
      : null;

  GallerySpreadPlan _spreadPlanForCover(bool singleCover) {
    final currentImages = images;
    if (!identical(_spreadImages, currentImages) || _spreadChapter != chapter) {
      _spreadImages = currentImages;
      _spreadChapter = chapter;
      _wideSpreadImages.clear();
      _spreadPlan = null;
    }
    final plan = _spreadPlan;
    if (plan != null &&
        plan.singleCover == singleCover &&
        plan.imageCount == (currentImages?.length ?? 0)) {
      return plan;
    }
    return _spreadPlan = GallerySpreadPlan(
      imageCount: currentImages?.length ?? 0,
      singleCover: singleCover,
      wideSourceIndices: _wideSpreadImages,
    );
  }

  bool applyGallerySpreadImageSizes(Map<int, Size> sizes) {
    final oldPlan = gallerySpreadPlan;
    if (oldPlan == null) return false;
    var changed = false;
    for (final entry in sizes.entries) {
      final size = entry.value;
      final updated = shouldSplitWideImage(size)
          ? _wideSpreadImages.add(entry.key)
          : _wideSpreadImages.remove(entry.key);
      changed = changed || updated;
    }
    if (!changed) return false;

    final wasOnCommentsPage = isOnChapterCommentsPage;
    final sourcePage = targetLastVisualPage
        ? oldPlan.imageCount
        : sourceImagePageForCurrentReaderPage();
    _spreadPlan = null;
    final plan = gallerySpreadPlan!;
    if (wasOnCommentsPage) {
      pageValue = plan.pageCount + 1;
    } else {
      pageValue = plan.pageForSourcePage(sourcePage);
      _rememberSourceImage(sourcePage, pageValue);
    }
    return true;
  }

  void setGallerySpreadSourcePage(int sourcePage) {
    final plan = gallerySpreadPlan;
    if (plan == null || plan.imageCount == 0) return;
    final target = sourcePage.clamp(1, plan.imageCount).toInt();
    pageValue = plan.pageForSourcePage(target);
    _rememberSourceImage(target, pageValue);
  }

  int get initialGallerySpreadSourcePage =>
      _sourceAnchorChapter == chapter && _sourceAnchorReaderPage == pageValue
      ? _sourceImageAnchor!
      : 1;

  /// Preserve the open Reader's source image independently of synced resume.
  int sourceImagePageForCurrentReaderPage() => _sourceImagePageForLayout(
    imagesPerPage,
    showSingleImageOnFirstPage(),
    gallerySpreadPlan,
  );

  int _sourceImagePageForLayout(
    int perPage,
    bool singleImage,
    GallerySpreadPlan? spreadPlan,
  ) {
    final count = images?.length ?? 0;
    if (count == 0) return _sourceImageAnchor ?? page;
    final anchor = _sourceImageAnchor;
    if (anchor != null &&
        anchor <= count &&
        _sourceAnchorChapter == chapter &&
        _sourceAnchorReaderPage == page &&
        (spreadPlan?.pageForSourcePage(anchor) ??
                readerPageForSourceImagePage(
                  sourceImagePage: anchor,
                  imageCount: count,
                  imagesPerPage: perPage,
                  showSingleImageOnFirstPage: singleImage,
                )) ==
            page) {
      return anchor;
    }
    final sourcePage =
        spreadPlan?.firstSourcePage(page) ??
        sourceImagePageForReaderPage(
          readerPage: page,
          imageCount: count,
          imagesPerPage: perPage,
          showSingleImageOnFirstPage: singleImage,
        );
    _rememberSourceImage(sourcePage, page);
    return sourcePage;
  }

  void _rememberSourceImage(int sourcePage, int readerPage) {
    _sourceImageAnchor = sourcePage;
    _sourceAnchorChapter = chapter;
    _sourceAnchorReaderPage = readerPage;
  }

  void initImagesPerPage(int initialPage) {
    _lastImagesPerPage = imagesPerPage;
    _lastOrientation = isPortrait;
    _lastSingleImageOnFirstPage = showSingleImageOnFirstPage();
    _lastUsesGallerySpread = usesGallerySpread;
    _wasOnCommentsPage = false;
    if (imagesPerPage != 1) {
      pageValue = calculateInitialReaderPageForImagesPerPage(
        initialPage: initialPage,
        imagesPerPage: imagesPerPage,
        showSingleImageOnFirstPage: showSingleImageOnFirstPage(),
      );
    }
    _rememberSourceImage(initialPage, pageValue);
  }

  bool showSingleImageOnFirstPage() => appdata.settings.getReaderSetting(
    cid,
    type.sourceKey,
    'showSingleImageOnFirstPage',
  );

  /// The number of images displayed on one screen
  int get imagesPerPage {
    if (mode.isContinuous) return 1;
    if (isPortrait) {
      return appdata.settings.getReaderSetting(
            cid,
            type.sourceKey,
            'readerScreenPicNumberForPortrait',
          ) ??
          1;
    } else {
      return appdata.settings.getReaderSetting(
            cid,
            type.sourceKey,
            'readerScreenPicNumberForLandscape',
          ) ??
          1;
    }
  }

  /// Calculate maxPage with a specific imagesPerPage value
  int _calcMaxPage(int imagesPerPageValue, bool singleImage) {
    if (images == null) return 1;
    return !singleImage
        ? (images!.length / imagesPerPageValue).ceil()
        : 1 + ((images!.length - 1) / imagesPerPageValue).ceil();
  }

  /// Check if the number of images per page has changed
  void _checkImagesPerPageChange() {
    int currentImagesPerPage = imagesPerPage;
    bool currentOrientation = isPortrait;
    final currentSingleImage = showSingleImageOnFirstPage();
    final currentUsesSpread = usesGallerySpread;

    if (_lastImagesPerPage != currentImagesPerPage ||
        _lastOrientation != currentOrientation ||
        _lastSingleImageOnFirstPage != currentSingleImage ||
        _lastUsesGallerySpread != currentUsesSpread) {
      // Calculate old maxPage using old imagesPerPage to correctly determine
      // if we were on the comments page before the orientation change
      final oldSpreadPlan = _lastUsesGallerySpread
          ? _spreadPlanForCover(_lastSingleImageOnFirstPage)
          : null;
      final oldMaxPage =
          oldSpreadPlan?.pageCount ??
          _calcMaxPage(_lastImagesPerPage, _lastSingleImageOnFirstPage);
      _wasOnCommentsPage = images?.isNotEmpty == true && page > oldMaxPage;

      _adjustPageForImagesPerPageChange(
        _lastImagesPerPage,
        currentImagesPerPage,
        _lastSingleImageOnFirstPage,
        oldSpreadPlan,
      );
      _lastImagesPerPage = currentImagesPerPage;
      _lastOrientation = currentOrientation;
      _lastSingleImageOnFirstPage = currentSingleImage;
      _lastUsesGallerySpread = currentUsesSpread;
    }
  }

  /// Adjust the page number when the number of images per page changes
  void _adjustPageForImagesPerPageChange(
    int oldImagesPerPage,
    int newImagesPerPage,
    bool oldSingleImage,
    GallerySpreadPlan? oldSpreadPlan,
  ) {
    final singleImage = showSingleImageOnFirstPage();
    final imageCount = images?.length ?? 0;
    final sourceImagePage = _sourceImagePageForLayout(
      oldImagesPerPage,
      oldSingleImage,
      oldSpreadPlan,
    );
    final spreadPlan = gallerySpreadPlan;
    var newPage =
        spreadPlan?.pageForSourcePage(sourceImagePage) ??
        (imageCount > 0
            ? readerPageForSourceImagePage(
                sourceImagePage: sourceImagePage,
                imageCount: imageCount,
                imagesPerPage: newImagesPerPage,
                showSingleImageOnFirstPage: singleImage,
              )
            : calculateInitialReaderPageForImagesPerPage(
                initialPage: sourceImagePage,
                imagesPerPage: newImagesPerPage,
                showSingleImageOnFirstPage: singleImage,
              ));

    // Clamp to valid range (1 to maxPage)
    newPage = newPage.clamp(1, maxPage).toInt();
    if (!_wasOnCommentsPage) {
      _rememberSourceImage(sourceImagePage, newPage);
    }

    // Gallery is keyed by these layout settings and opens its replacement
    // controller at this remapped page. This is not a new reading action.
    pageValue = _wasOnCommentsPage ? maxPage + 1 : newPage;
  }
}

abstract mixin class ReaderVolumeListener {
  bool toNextPage({
    ReadingNavigationSource source = ReadingNavigationSource.userForward,
  });

  bool toPrevPage({
    ReadingNavigationSource source = ReadingNavigationSource.userBackward,
  });

  bool toNextChapter({
    ReadingNavigationSource source = ReadingNavigationSource.userForward,
  });

  bool toPrevChapter({
    bool toLastPage = false,
    ReadingNavigationSource source = ReadingNavigationSource.userBackward,
  });

  void onDown() {
    if (!toNextPage(source: ReadingNavigationSource.userForward)) {
      toNextChapter(source: ReadingNavigationSource.userForward);
    }
  }

  void onUp() {
    if (!toPrevPage(source: ReadingNavigationSource.userBackward)) {
      toPrevChapter(
        toLastPage: true,
        source: ReadingNavigationSource.userBackward,
      );
    }
  }
}

abstract mixin class ReaderLocation {
  int pageValue = 1;
  int? _pendingPage;
  _PendingReaderNavigation? _pendingNavigation;
  final Map<String, ReadingProgress?> _observedProgressByCommandId = {};
  final Set<String> _retainObservedProgressCommandIds = {};

  /// Flag to indicate that the page should jump to the last page after images are loaded.
  bool jumpToLastPageOnLoad = false;

  /// Flag to indicate that the initial visual page should be the last visual page
  /// (e.g. when jumping to the previous chapter's end).
  bool targetLastVisualPage = false;
  int get page => pageValue;

  set page(int value) {
    pageValue = value;
    onPageChangedForNavigation(ReadingNavigationSource.passive);
  }

  int chapter = 1;

  int get maxPage;

  /// Total pages including chapter comments page (for internal page control).
  int get totalPages;

  int get maxChapter;

  bool get hasMoreImages => false;
  VoidCallback? onIndexDemand;
  String? _deferredNavigation;
  bool _deferredAnimated = true;
  bool get waitingForIndex =>
      _deferredNavigation != null &&
      _deferredNavigation == pendingNavigationCommandId;

  void resumeIndexedNavigation() {
    if (!waitingForIndex || isLoading) return;
    final target = pendingNavigationPage;
    if (hasMoreImages && (target == null || target > maxPage)) return;
    final source = pendingNavigationSource!;
    final command = _deferredNavigation;
    _deferredNavigation = null;
    if (target == null) {
      setPendingNavigationPage(maxPage);
      imageViewController?.toVisualEnd();
    } else if (target > maxPage && page == maxPage) {
      cancelPendingNavigation();
    } else {
      toPage(
        target.clamp(1, maxPage),
        source: source,
        commandId: command,
        animated: _deferredAnimated,
      );
    }
  }

  bool isFirstChapterOfGroupFor(int chapter) => chapter == 1;

  bool isLastChapterOfGroupFor(int chapter) => chapter == maxChapter;

  bool get isFirstChapterOfGroup => isFirstChapterOfGroupFor(chapter);

  bool get isLastChapterOfGroup => isLastChapterOfGroupFor(chapter);
  bool get isLoading;
  bool get canAcceptReaderPageChanges => true;

  String get cid;

  ComicType get type;

  void onReaderContentLoading({bool keepImageViewController = false}) {
    if (!keepImageViewController) {
      imageViewController = null;
    }
  }

  void update();

  void flushRemoteProgress();

  bool enablePageAnimation(String cid, ComicType type) => appdata.settings
      .getReaderSetting(cid, type.sourceKey, 'enablePageAnimation');

  ReaderImageViewController? imageViewController;

  void onPageChanged();

  void onPageChangedForNavigation(
    ReadingNavigationSource source, {
    String? commandId,
    bool recordProgress = true,
  }) {
    onPageChanged();
  }

  ReadingNavigationSource? get pendingNavigationSource =>
      _pendingNavigation?.source;

  String? get pendingNavigationCommandId => _pendingNavigation?.commandId;

  int? get pendingNavigationPage => _pendingNavigation?.page;

  int? get pendingNavigationChapter => _pendingNavigation?.chapter;

  void setPendingNavigationPage(int page) {
    final pending = _pendingNavigation;
    if (pending != null) {
      _pendingNavigation = pending.withPage(page);
    }
  }

  ReadingProgress? captureObservedProgressForNavigation() => null;

  String createNavigationCommandId({bool retainObservedProgress = false}) {
    final pending = _pendingNavigation;
    if (pending != null) {
      cancelNavigationCommand(pending.commandId);
    }
    final commandId = const Uuid().v4();
    _observedProgressByCommandId[commandId] =
        captureObservedProgressForNavigation();
    if (retainObservedProgress) {
      _retainObservedProgressCommandIds.add(commandId);
    }
    return commandId;
  }

  ReadingProgress? takeObservedProgressForNavigation(String commandId) {
    final progress = _observedProgressByCommandId[commandId];
    if (!_retainObservedProgressCommandIds.contains(commandId)) {
      _observedProgressByCommandId.remove(commandId);
    }
    return progress;
  }

  String renewNavigationCommand(String commandId) {
    final observed = _observedProgressByCommandId[commandId];
    final retained = _retainObservedProgressCommandIds.contains(commandId);
    finishNavigationCommand(commandId);
    final nextId = const Uuid().v4();
    _observedProgressByCommandId[nextId] = observed;
    if (retained) _retainObservedProgressCommandIds.add(nextId);
    return nextId;
  }

  void retainLocallyRecordedNavigationProgress(
    String commandId,
    ReadingProgress progress,
  ) {
    if (_retainObservedProgressCommandIds.contains(commandId)) {
      _observedProgressByCommandId[commandId] = progress;
    }
  }

  String beginNavigationCommand(
    ReadingNavigationSource source, {
    int? chapter,
    int? page,
  }) {
    final commandId = createNavigationCommandId();
    _pendingNavigation = _PendingReaderNavigation(
      source: source,
      commandId: commandId,
      observedProgress: _observedProgressByCommandId[commandId],
      chapter: chapter,
      page: page,
    );
    return commandId;
  }

  void finishNavigationCommand(String commandId) {
    _observedProgressByCommandId.remove(commandId);
    _retainObservedProgressCommandIds.remove(commandId);
    if (_pendingNavigation?.commandId == commandId) {
      _pendingNavigation = null;
    }
  }

  void cancelNavigationCommand(String commandId) =>
      finishNavigationCommand(commandId);

  void cancelPendingNavigation() {
    final commandId = _pendingNavigation?.commandId;
    if (commandId != null) cancelNavigationCommand(commandId);
  }

  void clearNavigationCommands() {
    _pendingNavigation = null;
    _observedProgressByCommandId.clear();
    _retainObservedProgressCommandIds.clear();
  }

  bool _suppressNextChapterCompletion = false;

  /// Sets [page] while suppressing chapter completion notification for this update.
  /// Used exclusively during comments tail-growth recovery.
  void setPageSuppressingCompletion(
    int page, {
    ReadingNavigationSource source = ReadingNavigationSource.passive,
  }) {
    _suppressNextChapterCompletion = true;
    try {
      setPage(page, source: source);
    } finally {
      _suppressNextChapterCompletion = false;
    }
  }

  /// Consumes and clears the chapter completion suppression flag.
  @protected
  bool consumeChapterCompletionSuppression() {
    final suppressed = _suppressNextChapterCompletion;
    _suppressNextChapterCompletion = false;
    return suppressed;
  }

  void setPage(
    int page, {
    ReadingNavigationSource source = ReadingNavigationSource.passive,
    String? commandId,
    bool navigationCompleted = false,
  }) {
    if (isLoading || !canAcceptReaderPageChanges) {
      if (source == ReadingNavigationSource.layout) {
        pageValue = page;
      }
      return;
    }
    if (_animationCount > 0 &&
        _pendingPage != null &&
        page != _pendingPage &&
        !navigationCompleted) {
      return;
    }
    pageValue = page;
    var resolvedSource = source;
    var resolvedCommandId = commandId;
    var recordProgress = true;
    final pending = _pendingNavigation;
    if (pending != null) {
      if (!waitingForIndex &&
          (pending.matches(chapter, page) ||
              (navigationCompleted &&
                  _validatePage(page) &&
                  (pending.chapter == null || pending.chapter == chapter)))) {
        resolvedSource = pending.source;
        resolvedCommandId = pending.commandId;
        _pendingNavigation = null;
      } else {
        // Animated controllers may report intermediate positions. They are
        // visual state only; a command commits only its validated destination.
        recordProgress = false;
      }
    }
    onPageChangedForNavigation(
      resolvedSource,
      commandId: resolvedCommandId,
      recordProgress: recordProgress,
    );
  }

  bool _validatePage(int page) {
    return page >= 1 && page <= totalPages;
  }

  int _animationCount = 0;
  int _pageAnimationGeneration = 0;

  void resetPageAnimation() {
    _pageAnimationGeneration++;
    _animationCount = 0;
    _pendingPage = null;
  }

  int startPageAnimation() {
    _animationCount++;
    update();
    return _pageAnimationGeneration;
  }

  void endPageAnimation([int? generation]) {
    if (generation != null && generation != _pageAnimationGeneration) {
      return;
    }
    if (_animationCount > 0) {
      _animationCount--;
      update();
    }
  }

  /// Returns true if the page is changed
  bool toNextPage({
    ReadingNavigationSource source = ReadingNavigationSource.userForward,
  }) {
    final controller = imageViewController;
    if (source == ReadingNavigationSource.userForward &&
        controller is ContinuousModeState &&
        controller.supportsViewportTurns) {
      return controller.turnViewport(forward: true);
    }
    if (controller != null) {
      final commandId = beginNavigationCommand(source, chapter: chapter);
      if (controller.toNextPage()) {
        return true;
      }
      cancelNavigationCommand(commandId);
    }
    return toPage(page + 1, source: source);
  }

  /// Returns true if the page is changed
  bool toPrevPage({
    ReadingNavigationSource source = ReadingNavigationSource.userBackward,
  }) {
    final controller = imageViewController;
    if (source == ReadingNavigationSource.userBackward &&
        controller is ContinuousModeState &&
        controller.supportsViewportTurns) {
      return controller.turnViewport(forward: false);
    }
    if (controller != null) {
      final commandId = beginNavigationCommand(source, chapter: chapter);
      if (controller.toPrevPage()) {
        return true;
      }
      cancelNavigationCommand(commandId);
    }
    targetLastVisualPage = false;
    return toPage(page - 1, source: source);
  }

  bool toPage(
    int page, {
    bool animated = true,
    ReadingNavigationSource source = ReadingNavigationSource.userSeek,
    String? commandId,
  }) {
    final controller = imageViewController;
    if (controller == null || isLoading) {
      return false;
    }
    if (hasMoreImages && page > maxPage) {
      _deferredNavigation =
          commandId ??
          beginNavigationCommand(source, chapter: chapter, page: page);
      setPendingNavigationPage(page);
      _deferredAnimated = animated;
      onIndexDemand?.call();
      return true;
    }
    if (_validatePage(page)) {
      if (page == this.page && !isPageAnimating) {
        if (source == ReadingNavigationSource.userSeek) {
          source = ReadingNavigationSource.userConfirm;
          final id =
              commandId ??
              beginNavigationCommand(source, chapter: chapter, page: page);
          setPage(page, source: source, commandId: id);
          return true;
        }
        return false;
      }
      final id =
          commandId ??
          beginNavigationCommand(source, chapter: chapter, page: page);
      if (_pendingNavigation?.commandId == id) {
        _pendingNavigation = _pendingNavigation!.withPage(page);
      }
      resetPageAnimation();
      final hasAnimation = animated && enablePageAnimation(cid, type);
      if (hasAnimation) {
        _pendingPage = page;
        _animationCount++;
        final generation = _pageAnimationGeneration;
        update();
        void finishAnimation() {
          if (generation != _pageAnimationGeneration) return;
          _animationCount--;
          if (_pendingPage == page) {
            _pendingPage = null;
          }
          update();
        }

        unawaited(
          Future<void>.sync(() => controller.animateToPage(page)).then(
            (_) => finishAnimation(),
            onError: (Object error, StackTrace stackTrace) {
              Log.error('Reader', 'Page navigation failed: $error', stackTrace);
              cancelNavigationCommand(id);
              finishAnimation();
            },
          ),
        );
      } else {
        update();
        controller.toPage(page);
      }
      return true;
    }
    return false;
  }

  void toVisualEnd({
    ReadingNavigationSource source = ReadingNavigationSource.userSeek,
  }) {
    if (imageViewController != null) {
      final command = beginNavigationCommand(source, chapter: chapter);
      if (hasMoreImages) {
        _deferredNavigation = command;
        onIndexDemand?.call();
        return;
      }
      imageViewController!.toVisualEnd();
      return;
    } else if (isLoading) {
      jumpToLastPageOnLoad = true;
      beginNavigationCommand(source, chapter: chapter);
    }
  }

  bool get isPageAnimating => _animationCount > 0;

  bool _validateChapter(int chapter) {
    return chapter >= 1 && chapter <= maxChapter;
  }

  /// Returns true if the chapter is changed
  bool toNextChapter({
    ReadingNavigationSource source = ReadingNavigationSource.userForward,
  }) {
    if (isLastChapterOfGroup) return false;
    return toChapter(chapter + 1, source: source);
  }

  /// Returns true if the chapter is changed
  /// If [toLastPage] is true, the page will be set to the last page of the previous chapter.
  bool toPrevChapter({
    bool toLastPage = false,
    ReadingNavigationSource source = ReadingNavigationSource.userBackward,
  }) {
    if (isFirstChapterOfGroup) return false;
    return toChapter(chapter - 1, toLastPage: toLastPage, source: source);
  }

  bool toChapter(
    int c, {
    bool toLastPage = false,
    ReadingNavigationSource source = ReadingNavigationSource.userSeek,
  }) {
    if (_validateChapter(c) && !isLoading) {
      flushRemoteProgress();
      beginNavigationCommand(source, chapter: c);
      if (imageViewController?.toChapter(c, toLastPage: toLastPage) ?? false) {
        return true;
      }
      onReaderContentLoading();
      chapter = c;
      pageValue = 1;
      jumpToLastPageOnLoad = toLastPage;
      update();
      return true;
    }
    return false;
  }

  Timer? autoPageTurningTimer;

  void autoPageTurning(String cid, ComicType type) {
    final reader = this as ReaderState;
    reader.autoReading.toggle();
    update();
  }
}

mixin class ReaderWindow {
  bool isFullscreen = false;

  late WindowFrameController windowFrame;

  bool _isInit = false;

  void initReaderWindow() {
    if (!App.isDesktop || _isInit) return;
    windowFrame = WindowFrame.of(App.rootContext);
    windowFrame.addCloseListener(onWindowClose, runFirst: true);
    _isInit = true;
  }

  void fullscreen() async {
    if (!App.isDesktop) return;
    await windowManager.hide();
    await windowManager.setFullScreen(!isFullscreen);
    await windowManager.show();
    isFullscreen = !isFullscreen;
    if (!App.isMacOS) {
      WindowFrame.of(App.rootContext).setWindowFrame(!isFullscreen);
    }
  }

  bool onWindowClose() {
    if (Navigator.of(App.rootContext).canPop()) {
      Navigator.of(App.rootContext).pop();
      return false;
    } else {
      return true;
    }
  }

  void disposeReaderWindow() {
    if (!App.isDesktop) return;
    windowFrame.removeCloseListener(onWindowClose);
  }
}

enum ReaderMode {
  waterfallTopToBottom('waterfallTopToBottom'),
  galleryLeftToRight('galleryLeftToRight'),
  galleryRightToLeft('galleryRightToLeft'),
  galleryTopToBottom('galleryTopToBottom'),
  continuousTopToBottom('continuousTopToBottom'),
  continuousLeftToRight('continuousLeftToRight'),
  continuousRightToLeft('continuousRightToLeft');

  final String key;

  bool get isGallery => key.startsWith('gallery');

  bool get isWaterfall => key.startsWith('waterfall');

  bool get isContinuous => key.startsWith('continuous') || isWaterfall;

  bool get isTopToBottom =>
      this == galleryTopToBottom ||
      this == continuousTopToBottom ||
      this == waterfallTopToBottom;

  const ReaderMode(this.key);

  static ReaderMode fromKey(String key) {
    for (var mode in values) {
      if (mode.key == key) {
        return mode;
      }
    }
    return waterfallTopToBottom;
  }
}

/// Immutable reference to an image within the Reader.
///
/// Distinguishes four distinct identity dimensions:
/// - [imageKey]: image loading identity (URL, `file://`, or cache key).
/// - [sourceKey]: comic source identifier.
/// - [cid]: comic identifier.
/// - [eid]: opaque chapter identifier from comic source.
/// - [chapter]: 1-based chapter index in Reader.
/// - [page]: 1-based source image page within chapter.
/// - [file]: local file handle if backed by a file.
@immutable
class ReaderImageReference {
  final String imageKey;
  final String? sourceKey;
  final String cid;
  final String eid;
  final int? chapter;
  final int? page;
  final File? file;

  const ReaderImageReference({
    required this.imageKey,
    this.sourceKey,
    required this.cid,
    required this.eid,
    this.chapter,
    this.page,
    this.file,
  });
}

abstract interface class ReaderImageViewController
    implements ChapterCompletionSourceController {
  void toPage(int page);

  void toVisualEnd();

  Future<void> animateToPage(int page);

  bool toNextPage();

  bool toPrevPage();

  @override
  bool isAtLastVisualPartOfSource();

  @override
  bool isCurrentSourceSizeResolved();

  @override
  bool isReadyForChapter(int chapter);

  bool toChapter(int chapter, {bool toLastPage = false});

  void handleDoubleTap(Offset location);

  void handleKeyEvent(KeyEvent event);

  /// Returns true if the event is handled.
  bool handleOnTap(Offset location);

  ReaderImageReference? getImageReferenceByOffset(Offset offset);

  ReaderImageReference? getImageReferenceByIndex(int index);

  Future<Uint8List?> getImageByOffset(Offset offset);

  String? getImageKeyByOffset(Offset offset);
}

/// Builds a sanitized reader image file name using [sanitizeFileNameWithSuffix].
String buildReaderImageFileName(
  String title,
  int chapter,
  int page,
  String extension,
) {
  return sanitizeFileNameWithSuffix(
    title,
    middle: '_EP${chapter}_P$page',
    extension: extension,
  );
}

typedef ReaderOriginalImageLoader =
    Future<Uint8List> Function(
      String imageKey,
      String? sourceKey,
      String cid,
      String eid, {
      ComicImageLoadTarget? target,
    });

/// Loads original unscaled image bytes for [ref].
///
/// When backed by a local file, reads file directly or throws [FileSystemException]
/// if it does not exist. For remote images, delegates to [loader] with [target] forced to `null`.
Future<Uint8List> loadReaderOriginalImageBytes(
  ReaderImageReference ref, {
  String? fallbackSourceKey,
  ReaderOriginalImageLoader loader = ImageDownloader.loadComicImageBytes,
}) async {
  if (ref.file != null) {
    if (!await ref.file!.exists()) {
      throw FileSystemException("File not found", ref.file!.path);
    }
    return await ref.file!.readAsBytes();
  }
  if (isLocalComicPageKey(ref.imageKey)) {
    return readLocalComicPage(ref.imageKey);
  }
  return await loader(
    ref.imageKey,
    ref.sourceKey ?? fallbackSourceKey,
    ref.cid,
    ref.eid,
    target: null,
  );
}

/// Normalizes reader initial page: null or non-positive values resolve to 1.
int normalizeReaderInitialPage(int? page) {
  if (page == null || page < 1) {
    return 1;
  }
  return page;
}

/// Calculates initial reader page when [imagesPerPage] is configured.
int calculateInitialReaderPageForImagesPerPage({
  required int initialPage,
  required int imagesPerPage,
  required bool showSingleImageOnFirstPage,
}) {
  final normalized = normalizeReaderInitialPage(initialPage);
  if (imagesPerPage <= 1) {
    return normalized;
  }
  int newPage;
  if (showSingleImageOnFirstPage) {
    newPage = ((normalized - 1) / imagesPerPage).ceil() + 1;
  } else {
    newPage = (normalized / imagesPerPage).ceil();
  }
  return newPage < 1 ? 1 : newPage;
}

/// Maps the Reader's visual page to its first source-image index.
int sourceImagePageForReaderPage({
  required int readerPage,
  required int imageCount,
  required int imagesPerPage,
  required bool showSingleImageOnFirstPage,
}) {
  if (imageCount <= 0) return 1;
  final perPage = imagesPerPage < 1 ? 1 : imagesPerPage;
  final maxPage = showSingleImageOnFirstPage
      ? 1 + ((imageCount - 1) / perPage).ceil()
      : (imageCount / perPage).ceil();
  final sourcePage = readerPage >= maxPage
      ? imageCount
      : !showSingleImageOnFirstPage || perPage == 1
      ? (readerPage - 1) * perPage + 1
      : readerPage == 1
      ? 1
      : (readerPage - 2) * perPage + 2;
  return sourcePage.clamp(1, imageCount).toInt();
}

/// Maps a source-image index to the Reader's current visual page.
int readerPageForSourceImagePage({
  required int sourceImagePage,
  required int imageCount,
  required int imagesPerPage,
  required bool showSingleImageOnFirstPage,
}) {
  if (imageCount <= 0) return 1;
  final sourcePage = sourceImagePage.clamp(1, imageCount).toInt();
  final perPage = imagesPerPage < 1 ? 1 : imagesPerPage;
  if (perPage == 1) return sourcePage;
  if (showSingleImageOnFirstPage) {
    return sourcePage == 1 ? 1 : ((sourcePage - 1) / perPage).ceil() + 1;
  }
  return (sourcePage / perPage).ceil();
}
