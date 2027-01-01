import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/painting.dart';
import 'package:image/image.dart' as img;
import 'package:venera_plus/foundation/app.dart';

import 'backend.dart';
import 'builtin.dart';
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
    this.requireOpaque = false,
  });
  final EnhancementStatus status;
  final String? key;
  final Uint8List? bytes;
  final Dimensions? dimensions;
  final EnhancementIssue? issue;
  final int elapsedMs;
  final bool cached;
  final bool requireOpaque;
  static const canceled = EnhancementResult(
    EnhancementStatus.canceled,
    issue: EnhancementIssue.canceled,
  );
}

class EnhancementSubscription {
  final _result = Completer<EnhancementResult>();
  Future<EnhancementResult> get result => _result.future;
  void Function(bool)? _inference;
  void observeInference(void Function(bool)? listener) {
    _inference = listener;
    listener?.call(_inferring);
  }

  bool _inferring = false;
  void _setInference(bool value) {
    if (_inferring == value) return;
    _inferring = value;
    _inference?.call(value);
  }

  void Function()? _detach;

  void _finish(EnhancementResult value) {
    _setInference(false);
    _inference = null;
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
  final SourceLease? lease;
  Uint8List get source => lease!.bytes;
  final ImageEnhancerBackend? backend;
  Dimensions? restoreSize;
  bool requireOpaque = false;
  final ComicPreset preset;
  final int scale;
  final int epoch;
  final EnhancementLimits limits;
  int? textureBudget;
  bool inferring = false;
  int priority = 0;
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
  // Suppress repeat automatic attempts on the same failing content during a
  // session. An explicit retry always bypasses this bounded negative cache.
  final _automaticFailures = <String, EnhancementResult>{};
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
      if (job.restoreSize != null || job.backend is! ExternalCliImageEnhancer) {
        continue;
      }
      _queue.remove(item);
      owner._complete(job, _pausedCli);
    }
  }

  void _complete(_Job job, EnhancementResult result) {
    _jobs.removeWhere((_, value) => identical(value, job));
    if (!job.token.canceled) {
      if (result.status == EnhancementStatus.ready) {
        _automaticFailures.remove(job.key);
      } else if (result.status == EnhancementStatus.failed ||
          result.issue == EnhancementIssue.invalid ||
          result.issue == EnhancementIssue.animated) {
        _automaticFailures[job.key] = result;
        if (_automaticFailures.length > 32) {
          _automaticFailures.remove(_automaticFailures.keys.first);
        }
      }
    }
    job.lease?.release();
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
      _automaticFailures.clear();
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

  EnhancementLimits _limitsFor(
    ImageEnhancerBackend? backend,
    int? textureBudget,
  ) {
    final base =
        limits ??
        EnhancementLimits(
          desktop: App.isDesktop,
          lowMemory:
              PaintingBinding.instance.imageCache.maximumSizeBytes <=
              (100 << 20),
        );
    final cli =
        backend is ExternalCliImageEnhancer &&
        ExternalCliImageEnhancer.supported &&
        modelFamilies.containsKey(backend.engine);
    return base.forCliOutput(cli ? textureBudget : null);
  }

  EnhancementSubscription request(
    Uint8List bytes,
    EnhancementMode mode,
    ComicPreset preset,
    ImageEnhancerBackend backend, {
    bool manual = true,
    bool background = false,
    void Function(bool)? onInference,
    int? writeEpoch,
    int? textureBudget,
  }) {
    final sub = EnhancementSubscription().._inference = onInference;
    if (mode == EnhancementMode.off) {
      sub._finish(const EnhancementResult(EnhancementStatus.skipped));
      return sub;
    }
    final epoch = writeEpoch ?? cache.writeEpoch;
    final budget = _limitsFor(
      mode == EnhancementMode.ai2x ? backend : null,
      textureBudget,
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
      backend.engine == 'waifu2x' ? 3 : 2,
    ]);
    // 分块只限制工具工作集，成品仍为同一模型的整页。不同预算分别排队和验图。
    final suffix =
        ':${budget.maxPixels}:${budget.desktop}:$epoch:$textureBudget:'
        '${backend is ExternalCliImageEnhancer}';
    void attach(String id, _Job job) {
      job.listeners.add(sub);
      sub._detach = () {
        job.listeners.remove(sub);
        if (job.listeners.isEmpty) {
          job.token.cancel();
          job.lease?.release();
          _jobs.remove(id);
          _queue.remove((job, this));
        }
      };
      sub._inferring = job.inferring;
      sub._inference?.call(job.inferring);
      final priority = manual
          ? 2
          : background
          ? 0
          : 1;
      if (priority > job.priority && _queue.remove((job, this))) {
        job.priority = priority;
        final index = _queue.indexWhere((item) => item.$1.priority < priority);
        _queue.insert(index < 0 ? _queue.length : index, (job, this));
      }
      unawaited(_pump());
    }

    // Subscribe synchronously when the other half already owns this buffer.
    for (final entry in _jobs.entries) {
      final job = entry.value;
      if (job.lease != null &&
          identical(bytes, job.source) &&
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
        final failed = _automaticFailures[key];
        if (!manual && failed != null) {
          lease.release();
          sub._finish(failed);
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

  static Future<Uint8List?> _validateOutput(
    Uint8List bytes,
    Dimensions expected,
    EnhancementLimits limits, {
    required EnhancementCancellation token,
    required bool requireOpaque,
    int sharpness = 0,
  }) {
    if (bytes.length > EnhancementLimits.maxOutputBytes) {
      return Future.value(null);
    }
    return token.runWorker((_) {
      try {
        final image = decodeStill(bytes, limits, 1, expectedOutput: expected);
        if (image.width != expected.width ||
            image.height != expected.height ||
            (requireOpaque && !isOpaqueFrame(image))) {
          return null;
        }
        if (sharpness == 0 || !sharpenAiOutput(image, sharpness)) return bytes;
        final result = img.encodePng(image, level: 2);
        return result.length <= EnhancementLimits.maxOutputBytes
            ? result
            : null;
      } catch (_) {
        return null;
      }
    });
  }

  // A still-cached base completer may outlive its source pool across reader
  // sessions. Only reuse the result previously associated with that exact frame.
  EnhancementSubscription restore(
    String key,
    Dimensions size,
    int textureBudget, {
    ImageEnhancerBackend? backend,
    bool? requireOpaque,
  }) {
    final sub = EnhancementSubscription();
    final budget = _limitsFor(backend, textureBudget);
    final epoch = cache.writeEpoch;
    final opaque = requireOpaque ?? (backend?.engine == 'waifu2x');
    final identity = jsonEncode([
      backend?.engine,
      backend?.modelId,
      backend is ExternalCliImageEnhancer && backend.isCurrent != null,
      opaque,
    ]);
    final id =
        'restore:$key:$size:$textureBudget:${budget.maxPixels}:$epoch:$identity';
    final job = _jobs.putIfAbsent(id, () {
      final next =
          _Job(key, null, backend, ComicPreset.mangaLine, 1, epoch, budget)
            ..restoreSize = size
            ..requireOpaque = opaque
            ..textureBudget = textureBudget
            ..priority = 1;
      final at = _queue.indexWhere((entry) => entry.$1.priority == 0);
      _queue.insert(at < 0 ? _queue.length : at, (next, this));
      return next;
    });
    job.listeners.add(sub);
    sub._detach = () {
      job.listeners.remove(sub);
      if (job.listeners.isEmpty) {
        job.token.cancel();
        _jobs.remove(id);
        _queue.remove((job, this));
      }
    };
    unawaited(_pump());
    return sub;
  }

  Future<EnhancementResult> _restore(_Job job) async {
    final size = job.restoreSize!;
    final issue = job.limits.checkOutput(size.width, size.height, 1);
    if (issue != null || size.width * size.height * 4 > job.textureBudget!) {
      return EnhancementResult(
        EnhancementStatus.skipped,
        issue: issue ?? EnhancementIssue.texture,
      );
    }
    const missing = EnhancementResult(
      EnhancementStatus.skipped,
      issue: EnhancementIssue.unavailable,
    );
    bool stale() => job.token.canceled || job.epoch != cache.writeEpoch;
    try {
      if (stale()) return missing;
      final bytes = await cache.read(job.key);
      if (bytes == null || stale()) return missing;
      final valid = await _validateOutput(
        bytes,
        size,
        job.limits,
        token: job.token,
        requireOpaque: job.requireOpaque,
      );
      if (valid == null || stale()) return missing;
      // A queued hit can outlive the resolved files. Verify once per shared
      // restore after reading/validating the image and before publishing it.
      final backend = job.backend;
      if (backend is ExternalCliImageEnhancer) {
        try {
          await backend.verifyIdentity();
        } catch (error) {
          return EnhancementResult(
            EnhancementStatus.skipped,
            issue: error is EnhancementIssue
                ? error
                : EnhancementIssue.missingModel,
          );
        }
        if (stale()) return missing;
      }
      return EnhancementResult(
        EnhancementStatus.ready,
        key: job.key,
        bytes: bytes,
        dimensions: size,
        cached: true,
        requireOpaque: job.requireOpaque,
      );
    } catch (_) {
      return missing;
    }
  }

  Future<EnhancementResult> _run(_Job job) async {
    final watch = Stopwatch()..start();
    final token = job.token;
    if (job.restoreSize != null) return _restore(job);
    final backend = job.backend!;
    final identity = (backend.engine, backend.modelId);
    token.onHung = () {
      _hung.add(backend.engine);
      _pauseCli();
    };
    var running = false;
    try {
      final builtIn = job.scale == 2 && backend is BuiltInImageEnhancer;
      Future<Uint8List?> readCache() async {
        try {
          return await cache.read(job.key);
        } on FileSystemException {
          return null;
        }
      }

      // 内置模型未命中时在推理 isolate 内检查原图，避免重复解码和跨线程复制整页。
      final cli =
          job.scale == 2 &&
          backend is ExternalCliImageEnhancer &&
          modelFamilies.containsKey(backend.engine);
      Uint8List? cached = cli || builtIn ? await readCache() : null;
      token.check();
      late Dimensions dimensions;
      late bool requireOpaque;
      Uint8List? png;
      if (!builtIn || cached != null) {
        final source = await inspectSource(
          job.source,
          job.limits,
          job.scale,
          token: token,
          waifu: backend.engine == 'waifu2x',
          checkOpacity: builtIn,
          preparePng: cli && cached == null && (_failures[identity] ?? 0) < 3,
          textureBudget: job.textureBudget,
        );
        dimensions = source.size;
        requireOpaque = source.requireOpaque;
        png = source.png;
      }
      token.check();
      EnhancementResult success(Uint8List data, bool hit) => EnhancementResult(
        EnhancementStatus.ready,
        key: job.key,
        bytes: data,
        dimensions: dimensions,
        cached: hit,
        requireOpaque: requireOpaque,
        elapsedMs: watch.elapsedMilliseconds,
      );
      if (!cli && !builtIn) cached = await readCache();
      token.check();
      if (cached != null &&
          await _validateOutput(
                cached,
                dimensions,
                job.limits,
                token: token,
                requireOpaque: requireOpaque,
              ) !=
              null) {
        if (backend is ExternalCliImageEnhancer) {
          await backend.verifyIdentity();
        }
        token.check();
        return success(cached, true);
      }
      token.check();
      if (_hung.contains(backend.engine)) throw EnhancementIssue.hung;
      if ((_failures[identity] ?? 0) >= 3) throw EnhancementIssue.paused;
      running = true;
      token.onInference = () {
        job.inferring = true;
        for (final listener in job.listeners.toList()) {
          listener._setInference(true);
        }
      };
      token.check();
      final Uint8List raw;
      try {
        if (builtIn) {
          final page = await backend.enhancePage(
            job.source,
            job.preset,
            token,
            job.limits,
            textureBudget: job.textureBudget,
          );
          dimensions = page.size;
          requireOpaque = page.requireOpaque;
          raw = page.bytes;
        } else {
          raw = backend is ExternalCliImageEnhancer && png != null
              ? await backend.enhancePrepared(
                  job.source,
                  job.preset,
                  token,
                  png,
                )
              : await backend.enhance(job.source, job.preset, token);
        }
      } finally {
        job.inferring = false;
        token.onInference = null;
        for (final listener in job.listeners.toList()) {
          listener._setInference(false);
        }
      }
      token.check();
      if (backend is ExternalCliImageEnhancer) {
        await backend.verifyIdentity();
      }
      token.check();
      final sharpness = backend is ExternalCliImageEnhancer
          ? backend.sharpness
          : 0;
      // 内置模型直接写入已核准尺寸的像素缓冲，编码前已检查透明度。
      final output = builtIn
          ? raw
          : await _validateOutput(
              raw,
              dimensions,
              job.limits,
              token: token,
              requireOpaque: requireOpaque,
              sharpness: sharpness,
            );
      token.check();
      if (output == null) throw EnhancementIssue.output;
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
        EnhancementIssue.invalid,
        EnhancementIssue.animated,
        EnhancementIssue.texture,
        EnhancementIssue.tooLarge,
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
