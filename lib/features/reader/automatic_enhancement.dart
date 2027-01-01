import 'dart:async';
import 'dart:math' as math;

import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/models.dart';
import 'package:venera_plus/foundation/image_enhancement/quality.dart';
import 'package:venera_plus/foundation/image_enhancement/residency.dart';
import 'package:venera_plus/foundation/image_enhancement/scheduler.dart';

import 'comic_image.dart';
import 'images.dart';
import 'reader_page.dart';

int _preloadImageCount(dynamic value) {
  final count = switch (value) {
    int number => number,
    num number => number.toInt(),
    String text => int.tryParse(text.trim()) ?? 0,
    _ => 0,
  };
  return count < 0 ? 0 : count;
}

/// Only settled, visible slots participate. The normal reader owns every fetch.
class AutomaticEnhancement {
  AutomaticEnhancement(this.reader);
  final ReaderState reader;
  final _seen = <ComicImageState, (EnhancementSlot, Object)>{};
  final _manual = <EnhancementSlot, EnhancementMode>{};
  Future<ExternalCliImageEnhancer>? _backend;
  Timer? _settle;
  Timer? _idle;
  Timer? _handoffExpiry;
  Timer? _memoryCooldown;
  Timer? _recentTurn;
  Object? _lastSource;
  bool _rapidTurns = false;
  int _processingMs = 0;
  EnhancementSubscription? _prefetch;
  Object? _next;
  final _backgroundTargets = <Object>{};
  final _attemptedBackground = <Object>{};
  Object? _windowStart;
  int _backgroundPreloadCount = 0;
  int _revision = 0;
  bool _disposed = false;

  bool get enabled =>
      !_disposed &&
      reader.mounted &&
      ExternalCliImageEnhancer.supported &&
      reader.automaticEnhancementActive;
  SrQuality get quality => SrQuality.fromSettings(reader.readerSetting);
  ComicPreset get preset => quality.preset;
  Future<ExternalCliImageEnhancer> resolve() {
    // Coalesce a spread's lookup, not the next navigation or manual retry.
    final pending = _backend;
    if (pending != null) return pending;
    late final Future<ExternalCliImageEnhancer> lookup;
    final selected = quality;
    lookup = EnhancementModels.local
        .resolve(
          selected.preset,
          sharpness: selected.sharpness,
          family: selected.family,
        )
        .whenComplete(() {
          if (identical(lookup, _backend)) _backend = null;
        });
    return _backend = lookup;
  }

  final _halves = <SourceFrame, (AiIdentity, EnhancementSubscription)>{};
  void offerHalf(
    SourceFrame frame,
    AiIdentity id,
    EnhancementSubscription sub,
  ) {
    if (!enabled) {
      sub.cancel();
      return;
    }
    _halves.remove(frame)?.$2.cancel();
    _halves[frame] = (id, sub);
  }

  EnhancementSubscription? takeHalf(SourceFrame frame, AiIdentity id) {
    final held = _halves.remove(frame);
    if (held == null) return null;
    if (held.$1 == id) return held.$2;
    held.$2.cancel();
    return null;
  }

  void _releaseHalves() {
    _handoffExpiry?.cancel();
    _handoffExpiry = null;
    for (final item in _halves.values) {
      item.$2.cancel();
    }
    _halves.clear();
  }

  void _completed(ComicImageState page) {
    if (!enabled || !page.activeForEnhancement || !_seen.containsKey(page)) {
      return;
    }
    final frame = page.sourceFrame;
    if (frame != null) _halves.remove(frame)?.$2.cancel();
    if (page.sourceIdentity == _next && _prefetch != null) _cancelPrefetch();
    final result = page.enhancementStatus.value;
    if (page.showingAi && !result.cached) _recordProcessing(result.ms);
    // The last conflicting lease may have ended while a disk-only lookup
    // was still busy. Its capacity notification then preceded this status.
    if (page.enhancementStatus.value.issue == EnhancementIssue.sourceBudget &&
        page.canRetrySource) {
      reader.refreshEnhancementPages();
    }
    _scheduleIdle();
  }

  void choose(ComicImageState page, EnhancementMode mode) {
    final slot = page.slot;
    if (slot == null) return;
    if (!ExternalCliImageEnhancer.supported) {
      unawaited(page.enhance(mode, preset, reader.enhancements));
      return;
    }
    if (mode == EnhancementMode.ai2x) {
      _manual.remove(slot);
      // Explicit retry also detects a newly installed local tool.
      _backend = null;
    } else {
      _manual[slot] = mode;
    }
    _seen[page] = (slot, page.sourceIdentity);
    if (mode != EnhancementMode.ai2x || _next != page.sourceIdentity) {
      _cancelPrefetch();
    }
    if (mode != EnhancementMode.ai2x) {
      _halves.remove(page.sourceFrame)?.$2.cancel();
    }
    unawaited(
      page
          .enhance(mode, preset, reader.enhancements)
          .whenComplete(() => _completed(page)),
    );
  }

  void invalidate({bool keepChoices = false}) {
    _settle?.cancel();
    _settle = null;
    _lastSource = null;
    _recentTurn?.cancel();
    _recentTurn = null;
    _rapidTurns = false;
    _processingMs = 0;
    _cancelPrefetch();
    _releaseHalves();
    _seen.clear();
    if (!keepChoices) _manual.clear();
    _backend = null;
  }

  void dispose() {
    _disposed = true;
    _memoryCooldown?.cancel();
    invalidate();
  }

  void memoryPressure() {
    if (!enabled) return;
    _cancelPrefetch();
    _memoryCooldown?.cancel();
    _memoryCooldown = Timer(const Duration(seconds: 5), () {
      _memoryCooldown = null;
      _scheduleIdle();
    });
  }

  void updatePreloadCount() {
    final count = _preloadImageCount(reader.readerSetting('preloadImageCount'));
    if (count == _backgroundPreloadCount) return;
    _backgroundPreloadCount = count;
    _cancelPrefetch();
    if (count > 0) _scheduleIdle();
  }

  void _cancelPrefetch() {
    _revision++;
    _idle?.cancel();
    _idle = null;
    _prefetch?.cancel();
    _prefetch = null;
    _next = null;
    _windowStart = null;
    _backgroundTargets.clear();
    _attemptedBackground.clear();
  }

  void detached(ComicImageState page) {
    _seen.remove(page);
  }

  void sync({required bool moving}) {
    if (!enabled) return;
    updatePreloadCount();
    final visible = reader.visibleEnhancements;
    _manual.removeWhere(
      (slot, _) =>
          !visible.containsKey(slot) &&
          !reader.enhancementPages.any(
            (page) => page.slot == slot && !page.hasSettledBase,
          ),
    );
    for (final page in _seen.keys.toList()) {
      final (slot, source) = _seen[page]!;
      if (visible[slot] == page && page.sourceIdentity == source) continue;
      _seen.remove(page);
      if (page.activeForEnhancement && !visible.containsValue(page)) {
        page.transferHalf();
        page.resetEnhancement(restoreZoom: false);
      }
    }
    if (visible.isEmpty) {
      // A page swap can briefly have no settled slots. Keep only a split
      // subscription for one debounce interval, never across invalidation.
      if (_halves.isNotEmpty) {
        _handoffExpiry ??= Timer(
          const Duration(milliseconds: 160),
          _releaseHalves,
        );
      }
      _settle?.cancel();
      _settle = null;
      _cancelPrefetch();
      return;
    }
    _handoffExpiry?.cancel();
    _handoffExpiry = null;
    final current = visible.values.first.sourceIdentity;
    if (_lastSource != current) {
      if (_lastSource != null) {
        _rapidTurns = _recentTurn != null;
        _recentTurn?.cancel();
        _recentTurn = Timer(const Duration(milliseconds: 900), () {
          _recentTurn = null;
          _rapidTurns = false;
        });
      }
      _lastSource = current;
    }
    _halves.removeWhere((frame, entry) {
      if (visible.values.any(
        (page) =>
            identical(page.sourceFrame, frame) &&
            !page.showingAi &&
            !_manual.containsKey(page.slot),
      )) {
        return false;
      }
      entry.$2.cancel();
      return true;
    });
    final handingOff =
        _next != null &&
        visible.values.any(
          (page) =>
              page.sourceIdentity == _next && !_manual.containsKey(page.slot),
        );
    if (!handingOff &&
        (_windowStart != null && _target() != _windowStart ||
            _rapidTurns && moving)) {
      _cancelPrefetch();
    }
    for (final page in visible.values) {
      if (page.showingAi ||
          page.enhancementStatus.value.busy ||
          _manual.containsKey(page.slot)) {
        continue;
      }
      if (page.enhancementDeferred.value) {
        if (page.shouldDeferEnhancement) continue;
        _seen.remove(page);
      }
      final issue = page.enhancementStatus.value.issue;
      final retrySource =
          issue == EnhancementIssue.sourceBudget ||
          issue == EnhancementIssue.unavailable;
      if (!handingOff &&
          _next != null &&
          (!_seen.containsKey(page) || retrySource || page.canRestoreTexture)) {
        _cancelPrefetch();
      }
      if (page.canRestoreTexture || (retrySource && page.canRetrySource)) {
        _seen.remove(page);
      }
    }
    final incoming = visible.values.any((page) => !_seen.containsKey(page));
    if (!moving && !incoming) {
      _scheduleIdle();
      return;
    }
    _idle?.cancel();
    _idle = null;
    if (_settle != null && !moving) return;
    _settle?.cancel();
    _settle = Timer(Duration(milliseconds: moving ? 160 : 40), _start);
  }

  void _start() {
    _settle = null;
    if (!enabled) return;
    for (final entry in reader.visibleEnhancements.entries.toList()) {
      final page = entry.value;
      if (!reader.eligibleForEnhancement(page) ||
          page.slot != entry.key ||
          _seen.containsKey(page)) {
        continue;
      }
      _seen[page] = (entry.key, page.sourceIdentity);
      final choice = _manual[entry.key] ?? EnhancementMode.ai2x;
      if (choice == EnhancementMode.off ||
          page.enhancementStatus.value.busy ||
          page.enhancementStatus.value.size != null) {
        continue;
      }
      if (choice == EnhancementMode.ai2x && page.shouldDeferEnhancement) {
        page.enhancementDeferred.value = true;
        _halves.remove(page.sourceFrame)?.$2.cancel();
        if (_next == page.sourceIdentity) _cancelPrefetch();
        continue;
      }
      unawaited(
        page
            .enhance(choice, preset, reader.enhancements, automatic: true)
            .whenComplete(() => _completed(page)),
      );
    }
    _scheduleIdle();
  }

  void foregroundSubscribed(Object key) {
    if (key != _next || _prefetch == null) return;
    // The visible subscription has taken over; leaving the viewport can now
    // cancel the process even if the cache warmer originally started it.
    _cancelPrefetch();
  }

  void sourceReady(Object key) {
    if (_backgroundTargets.contains(key)) {
      if (key == _next) _cancelPrefetch();
      _attemptedBackground.remove(key);
      _scheduleIdle();
    }
    if (!enabled) return;
    for (final page in _seen.keys) {
      if (page.sourceIdentity == key &&
          (page.enhancementStatus.value.issue == EnhancementIssue.unavailable ||
              page.enhancementStatus.value.issue ==
                  EnhancementIssue.sourceBudget)) {
        reader.refreshEnhancementPages();
        break;
      }
    }
  }

  bool get _idleAllowed =>
      enabled &&
      _backgroundPreloadCount > 0 &&
      _memoryCooldown == null &&
      _settle == null &&
      reader.visibleEnhancements.isNotEmpty &&
      reader.visibleEnhancements.values.every(
        (page) =>
            _seen.containsKey(page) &&
            (page.showingAi || page.enhancementDeferred.value) &&
            !page.comparing &&
            !page.holdingOriginal,
      );

  void _recordProcessing(int ms) {
    if (ms <= 0) return;
    _processingMs = _processingMs == 0 ? ms : (_processingMs * 2 + ms) ~/ 3;
  }

  void _scheduleIdle() {
    if (!_idleAllowed || _idle != null || _next != null) return;
    final delay = (_processingMs ~/ 2).clamp(_rapidTurns ? 1000 : 400, 1500);
    _idle = Timer(Duration(milliseconds: delay), () {
      _idle = null;
      if (_idleAllowed) unawaited(_warmNext());
    });
  }

  Object? _target() {
    final slots = reader.visibleEnhancements.keys;
    final view = reader.imageViewController;
    return switch (view) {
      GalleryModeState gallery when gallery.mounted =>
        gallery.nextEnhancementSource(slots),
      ContinuousModeState flow when flow.mounted => flow.nextEnhancementSource(
        slots,
      ),
      _ => null,
    };
  }

  int get _windowBudget {
    final sources = reader.enhancementSources;
    final textures = reader.enhancementTextures;
    if (textures.bytes >= textures.maxBytes || sources.pinnedCount > 0) {
      return 0;
    }
    final remaining = sources.maxCount - sources.visible.length;
    if (remaining <= 0) return 0;
    // 预热仅写磁盘，不占用新纹理。资源紧张或推理较慢时只尝试最近一张。
    final limited =
        _rapidTurns ||
        _processingMs >= 1200 ||
        sources.bytes * 4 >= sources.maxBytes * 3 ||
        textures.bytes * 4 >= textures.maxBytes * 3;
    return math.min(_backgroundPreloadCount, limited ? 1 : remaining);
  }

  bool _canWarm(Object key) {
    final sources = reader.enhancementSources;
    final size = sources.frameOf(key)?.sourceSize;
    // 未显示的高分辨率页尚无实际绘制区域，等它进入视口再判断。
    if (reader.enhancementOnDemand &&
        (size == null || isHighResolutionPage(size))) {
      return false;
    }
    final textures = reader.enhancementTextures;
    if (size != null &&
        size.width * size.height * 16 > textures.maxBytes - textures.bytes) {
      return false;
    }
    final bytes = sources.read(key);
    return bytes != null && sources.canPin(bytes);
  }

  Future<void> _warmNext() async {
    final count = _windowBudget;
    if (count == 0) return;
    final start = _target();
    if (start == null) return;
    if (_windowStart != start) {
      _windowStart = start;
      _backgroundTargets.clear();
      _attemptedBackground.clear();
      final slots = reader.visibleEnhancements.keys;
      final view = reader.imageViewController;
      final limit = math.min(
        _backgroundPreloadCount,
        reader.enhancementSources.maxCount,
      );
      final candidates = switch (view) {
        GalleryModeState gallery when gallery.mounted =>
          gallery.nextEnhancementSources(slots, limit),
        ContinuousModeState flow when flow.mounted =>
          flow.nextEnhancementSources(slots, limit),
        _ => const <Object>[],
      };
      _backgroundTargets.addAll(candidates);
      _backgroundTargets.removeAll(reader.enhancementSources.visible);
    }
    final key = _backgroundTargets
        .take(count)
        .where(
          (candidate) =>
              !_attemptedBackground.contains(candidate) && _canWarm(candidate),
        )
        .firstOrNull;
    if (key == null) return;
    final revision = _revision;
    _next = key;
    _attemptedBackground.add(key);
    var more = false;
    try {
      final choice = preset;
      final backend = await resolve();
      if (revision != _revision ||
          !_idleAllowed ||
          _target() != start ||
          !_backgroundTargets.take(_windowBudget).contains(key) ||
          !_canWarm(key)) {
        return;
      }
      final frame = reader.enhancementSources.frameOf(key);
      final identity = (
        EnhancementMode.ai2x,
        backend.engine,
        backend.modelId,
        2,
        choice,
      );
      if (frame?.cached?.identity == identity) {
        more = true;
        return;
      }
      final sub = _prefetch = reader.enhancements.request(
        reader.enhancementSources.read(key)!,
        EnhancementMode.ai2x,
        choice,
        backend,
        manual: false,
        background: true,
        textureBudget: reader.enhancementTextures.maxBytes,
      );
      final result = await sub.result;
      if (revision != _revision || !enabled) return;
      if (result.status == EnhancementStatus.ready) {
        if (!result.cached) _recordProcessing(result.elapsedMs);
        frame?.cached = (
          identity: identity,
          key: result.key!,
          size: result.dimensions!,
          requireOpaque: result.requireOpaque,
        );
      }
      more =
          result.status == EnhancementStatus.ready ||
          result.status == EnhancementStatus.skipped;
    } catch (_) {
      // 后台探测失败不改变阅读中的页面状态。
    } finally {
      if (revision == _revision) {
        _prefetch = null;
        _next = null;
        if (more) _scheduleIdle();
      }
    }
  }
}
