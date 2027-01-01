import 'dart:async';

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
  EnhancementSubscription? _prefetch;
  Object? _next;
  final _backgroundTargets = <Object>[];
  final _attemptedBackground = <Object>{};
  int? _backgroundPreloadCount;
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
    if (mode != EnhancementMode.ai2x) {
      _cancelPrefetch();
      _halves.remove(page.sourceFrame)?.$2.cancel();
    }
    unawaited(
      page
          .enhance(mode, preset, reader.enhancements)
          .whenComplete(() => _completed(page)),
    );
  }

  void invalidate({bool keepChoices = false}) {
    _revision++;
    _settle?.cancel();
    _settle = null;
    _cancelPrefetch();
    _releaseHalves();
    _seen.clear();
    if (!keepChoices) _manual.clear();
    _backend = null;
  }

  void dispose() {
    _disposed = true;
    invalidate();
  }

  void _cancelPrefetch() {
    _idle?.cancel();
    _idle = null;
    _prefetch?.cancel();
    _prefetch = null;
    _next = null;
    _backgroundTargets.clear();
    _attemptedBackground.clear();
  }

  void detached(ComicImageState page) {
    _seen.remove(page);
  }

  void sync({required bool moving}) {
    if (!enabled) return;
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
    if (_next != null && !handingOff && _target() != _next) {
      _cancelPrefetch();
    }
    for (final page in visible.values) {
      if (page.showingAi ||
          page.enhancementStatus.value.busy ||
          _manual.containsKey(page.slot)) {
        continue;
      }
      final issue = page.enhancementStatus.value.issue;
      final retrySource =
          issue == EnhancementIssue.sourceBudget ||
          issue == EnhancementIssue.unavailable;
      if (!handingOff &&
          _prefetch != null &&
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
    if (key == _next || _backgroundTargets.contains(key)) {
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
      _settle == null &&
      reader.visibleEnhancements.isNotEmpty &&
      reader.visibleEnhancements.values.every(
        (page) => _seen.containsKey(page) && page.showingAi && !page.comparing,
      );

  void _scheduleIdle() {
    if (!_idleAllowed || _idle != null || _prefetch != null) return;
    _idle = Timer(const Duration(milliseconds: 400), () {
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

  Future<void> _warmNext() async {
    final revision = _revision;
    final count = _preloadImageCount(reader.readerSetting('preloadImageCount'));
    if (_backgroundPreloadCount != count) {
      _backgroundPreloadCount = count;
      _cancelPrefetch();
      if (count <= 0) return;
    }
    if (count <= 0) return;
    if (_backgroundTargets.isEmpty) {
      final slots = reader.visibleEnhancements.keys;
      final view = reader.imageViewController;
      try {
        final candidates = switch (view) {
          GalleryModeState gallery when gallery.mounted =>
            (gallery as dynamic).nextEnhancementSources(slots, count)
                as Iterable<Object>,
          ContinuousModeState flow when flow.mounted =>
            (flow as dynamic).nextEnhancementSources(slots, count)
                as Iterable<Object>,
          _ => const <Object>[],
        };
        _backgroundTargets.addAll(candidates);
      } on Object {
        // Older or test-only view controllers expose only the single-target
        // contract. They remain on the original idle behavior.
        final fallback = _target();
        if (fallback != null) _backgroundTargets.add(fallback);
      }
    }
    Object? key;
    for (final candidate in _backgroundTargets) {
      if (!_attemptedBackground.contains(candidate) &&
          reader.enhancementSources.read(candidate) != null) {
        key = candidate;
        break;
      }
    }
    _next = key;
    if (key == null) {
      return;
    }
    _attemptedBackground.add(key);
    try {
      final choice = preset;
      final backend = await resolve();
      if (revision != _revision || !_idleAllowed || _next != key) return;
      final bytes = reader.enhancementSources.read(key);
      if (bytes == null) return;
      final frame = reader.enhancementSources.frameOf(key);
      final sub = _prefetch = reader.enhancements.request(
        bytes,
        EnhancementMode.ai2x,
        choice,
        backend,
        manual: false,
        background: true,
        textureBudget: reader.enhancementTextures.maxBytes,
      );
      final result = await sub.result;
      if (identical(sub, _prefetch)) {
        if (revision == _revision &&
            enabled &&
            frame != null &&
            result.status == EnhancementStatus.ready) {
          frame.cached = (
            identity: (
              EnhancementMode.ai2x,
              backend.engine,
              backend.modelId,
              2,
              choice,
            ),
            key: result.key!,
            size: result.dimensions!,
            requireOpaque: result.requireOpaque,
          );
        }
        _prefetch = null;
        _backgroundTargets.remove(key);
        _scheduleIdle();
      }
    } catch (_) {
      // A speculative failure never changes the status of a displayed page.
    }
  }
}
