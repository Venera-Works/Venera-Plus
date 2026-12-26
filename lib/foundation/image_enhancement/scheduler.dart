import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/painting.dart';
import 'package:venera_plus/foundation/app.dart';

import 'backend.dart';
import 'cache.dart';
import 'residency.dart';

enum EnhancementStatus { ready, skipped, failed, canceled }

class EnhancementResult {
  const EnhancementResult(
    this.status, {
    this.bytes,
    this.key,
    this.dimensions,
    this.issue,
    this.elapsedMs = 0,
    this.cached = false,
  });
  final EnhancementStatus status;
  final String? key;
  final Uint8List? bytes;
  final Dimensions? dimensions;
  final EnhancementIssue? issue;
  final int elapsedMs;
  final bool cached;
  static const canceled = EnhancementResult(
    EnhancementStatus.canceled,
    issue: EnhancementIssue.canceled,
  );
}

class EnhancementSubscription {
  final _result = Completer<EnhancementResult>();
  Future<EnhancementResult> get result => _result.future;
  void Function()? _detach;

  void _finish(EnhancementResult value) {
    _detach = null;
    if (!_result.isCompleted) _result.complete(value);
  }

  void cancel() {
    _detach?.call();
    _finish(EnhancementResult.canceled);
  }
}

class _Job {
  _Job(
    this.key,
    this.lease,
    this.backend,
    this.preset,
    this.scale,
    this.epoch,
    this.limits,
  );
  final String key;
  final SourceLease lease;
  Uint8List get source => lease.bytes;
  final ImageEnhancerBackend backend;
  final ComicPreset preset;
  final int scale;
  final int epoch;
  final EnhancementLimits limits;
  int? textureBudget;
  late final String options;
  final token = EnhancementCancellation();
  final listeners = <EnhancementSubscription>{};
}

class ImageEnhancementScheduler {
  ImageEnhancementScheduler({
    ImageEnhancementCache? cache,
    this.limits,
    ReaderSources? sources,
  }) : sources = sources ?? ReaderSources(),
       cache = cache ?? ImageEnhancementCache.shared;
  final ReaderSources sources;

  final ImageEnhancementCache cache;
  final EnhancementLimits? limits;
  final _jobs = <String, _Job>{};
  final _pending = <EnhancementSubscription>{};
  final _failures = <(String, String), int>{};
  final _hung = <String>{};
  static const _pausedCli = EnhancementResult(
    EnhancementStatus.skipped,
    issue: EnhancementIssue.hung,
  );
  static final _pendingCli = <EnhancementSubscription>{};

  static void _pauseCli() {
    for (final sub in _pendingCli.toList()) {
      sub._detach?.call();
      sub._finish(_pausedCli);
    }
    for (final item in _queue.toList()) {
      final (job, owner) = item;
      if (job.backend is! ExternalCliImageEnhancer) continue;
      _queue.remove(item);
      owner._complete(job, _pausedCli);
    }
  }

  void _complete(_Job job, EnhancementResult result) {
    _jobs.removeWhere((_, value) => identical(value, job));
    job.lease.release();
    for (final listener in job.listeners) {
      listener._finish(
        job.token.canceled ? EnhancementResult.canceled : result,
      );
    }
    job.listeners.clear();
  }

  int _generation = 0;
  int get generation => _generation;
  // Even overlapping readers share one inference lane.
  static final _queue = <(_Job, ImageEnhancementScheduler)>[];
  static bool _busy = false;
  @visibleForTesting
  int get queuedCount =>
      _queue.where((item) => identical(item.$2, this)).length;

  void invalidate({bool resetFailures = false}) {
    _generation++;
    if (resetFailures) {
      _failures.clear();
      _hung.clear();
    }
    for (final listener in _pending.toList()) {
      listener.cancel();
    }
    for (final job in _jobs.values.toList()) {
      for (final listener in job.listeners.toList()) {
        listener.cancel();
      }
    }
  }

  static Future<String> _digest(Uint8List bytes) =>
      Isolate.run(() => sha256.convert(bytes).toString());

  EnhancementSubscription request(
    Uint8List bytes,
    EnhancementMode mode,
    ComicPreset preset,
    ImageEnhancerBackend backend, {
    bool manual = true,
    int? writeEpoch,
    int? textureBudget,
  }) {
    final sub = EnhancementSubscription();
    if (mode == EnhancementMode.off) {
      sub._finish(const EnhancementResult(EnhancementStatus.skipped));
      return sub;
    }
    final epoch = writeEpoch ?? cache.writeEpoch;
    final budget =
        limits ??
        EnhancementLimits(
          desktop: App.isDesktop,
          lowMemory:
              PaintingBinding.instance.imageCache.maximumSizeBytes <=
              (100 << 20),
        );
    if (backend is ExternalCliImageEnhancer &&
        (ExternalCliImageEnhancer.draining || _hung.contains(backend.engine))) {
      sub._finish(
        const EnhancementResult(
          EnhancementStatus.skipped,
          issue: EnhancementIssue.hung,
        ),
      );
      return sub;
    }
    final options = jsonEncode([
      mode.name,
      backend.engine,
      backend.modelId,
      mode.scale,
      preset.name,
      2,
    ]);
    final suffix =
        ':${budget.maxPixels}:${budget.desktop}:$epoch:$textureBudget';
    void attach(String id, _Job job) {
      job.listeners.add(sub);
      sub._detach = () {
        job.listeners.remove(sub);
        if (job.listeners.isEmpty) {
          job.token.cancel();
          job.lease.release();
          _jobs.remove(id);
          _queue.remove((job, this));
        }
      };
      if (manual && _queue.remove((job, this))) _queue.insert(0, (job, this));
      unawaited(_pump());
    }

    // Subscribe synchronously when the other half already owns this buffer.
    for (final entry in _jobs.entries) {
      final job = entry.value;
      if (identical(bytes, job.source) &&
          entry.key.endsWith(suffix) &&
          job.options == options) {
        attach(entry.key, job);
        return sub;
      }
    }
    final lease = sources.pin(bytes);
    if (lease == null) {
      sub._finish(
        const EnhancementResult(
          EnhancementStatus.skipped,
          issue: EnhancementIssue.sourceBudget,
        ),
      );
      return sub;
    }
    _pending.add(sub);
    if (backend is ExternalCliImageEnhancer) _pendingCli.add(sub);
    sub._detach = () {
      _pending.remove(sub);
      _pendingCli.remove(sub);
      lease.release();
    };
    _digest(lease.bytes).then(
      (digest) {
        _pendingCli.remove(sub);
        if (!_pending.remove(sub)) return;
        if (backend is ExternalCliImageEnhancer &&
            (ExternalCliImageEnhancer.draining ||
                _hung.contains(backend.engine))) {
          lease.release();
          sub._finish(_pausedCli);
          return;
        }
        final key = sha256.convert(utf8.encode('$digest:$options')).toString();
        final id = '$key$suffix';
        final existing = _jobs[id];
        if (existing != null) {
          lease.release();
          attach(id, existing);
          return;
        }
        final job = _Job(key, lease, backend, preset, mode.scale, epoch, budget)
          ..options = options
          ..textureBudget = textureBudget;
        _jobs[id] = job;
        _queue.add((job, this));
        attach(id, job);
      },
      onError: (Object error) {
        if (!_pending.contains(sub)) return;
        sub._detach?.call();
        sub._finish(
          const EnhancementResult(
            EnhancementStatus.failed,
            issue: EnhancementIssue.invalid,
          ),
        );
      },
    );
    return sub;
  }

  static Future<void> _pump() async {
    if (_busy) return;
    _busy = true;
    try {
      while (_queue.isNotEmpty) {
        final (job, owner) = _queue.removeAt(0);
        final result = await owner._run(job);
        owner._complete(job, result);
      }
    } finally {
      _busy = false;
    }
  }

  static Future<bool> _valid(
    Uint8List bytes,
    Dimensions expected,
    EnhancementLimits limits,
  ) => Isolate.run(() {
    try {
      final image = decodeStill(bytes, limits, 1);
      return image.width == expected.width && image.height == expected.height;
    } catch (_) {
      return false;
    }
  });

  Future<EnhancementResult> _run(_Job job) async {
    final watch = Stopwatch()..start();
    final token = job.token;
    final backend = job.backend;
    final identity = (backend.engine, backend.modelId);
    token.onHung = () {
      _hung.add(backend.engine);
      _pauseCli();
    };
    var running = false;
    try {
      final dimensions = await inspectSource(job.source, job.limits, job.scale);
      token.check();
      if (job.textureBudget != null &&
          dimensions.width * dimensions.height * 4 > job.textureBudget!) {
        throw EnhancementIssue.texture;
      }
      EnhancementResult success(Uint8List data, bool hit) => EnhancementResult(
        EnhancementStatus.ready,
        key: job.key,
        bytes: data,
        dimensions: dimensions,
        cached: hit,
        elapsedMs: watch.elapsedMilliseconds,
      );
      try {
        final cached = await cache.read(job.key);
        if (cached != null && await _valid(cached, dimensions, job.limits)) {
          return success(cached, true);
        }
      } on FileSystemException {
        // Storage is optional; a cache failure does not trip the backend.
      }
      token.check();
      if (_hung.contains(backend.engine)) throw EnhancementIssue.hung;
      if ((_failures[identity] ?? 0) >= 3) throw EnhancementIssue.paused;
      running = true;
      final output = await backend.enhance(job.source, job.preset, token);
      token.check();
      if (!await _valid(output, dimensions, job.limits)) {
        throw EnhancementIssue.output;
      }
      token.check();
      _failures.remove(identity);
      running = false;
      try {
        await cache.write(
          job.key,
          output,
          job.epoch,
          canceled: () => token.canceled,
        );
      } on FileSystemException {
        // The verified result can still be displayed.
      }
      return success(output, false);
    } catch (error) {
      if (token.canceled) return EnhancementResult.canceled;
      if (const {
        EnhancementIssue.hung,
        EnhancementIssue.family,
        EnhancementIssue.preset,
        EnhancementIssue.missingModel,
        EnhancementIssue.missingTool,
        EnhancementIssue.unsupported,
      }.contains(error)) {
        running = false;
      }
      if (running) {
        _failures.update(identity, (n) => n + 1, ifAbsent: () => 1);
      }
      return EnhancementResult(
        running ? EnhancementStatus.failed : EnhancementStatus.skipped,
        issue: error is EnhancementIssue
            ? error
            : running
            ? EnhancementIssue.process
            : EnhancementIssue.invalid,
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }
}
