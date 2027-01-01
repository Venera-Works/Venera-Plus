import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:venera_plus/features/reader/automatic_enhancement.dart';
import 'package:venera_plus/features/reader/comic_image.dart';
import 'package:venera_plus/features/reader/gallery_page_plan.dart';
import 'package:venera_plus/features/reader/images.dart';
import 'package:venera_plus/features/reader/reader_page.dart';
import '../widget_test_io.dart';
import 'package:venera_plus/foundation/image_enhancement/residency.dart';
import 'package:venera_plus/foundation/image_provider/reader_image.dart';
import 'package:venera_plus/features/settings/storage.dart'
    show clearStorageCaches;
import 'package:flutter/painting.dart'
    show OneFrameImageStreamCompleter, ImageInfo, Size;
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/appdata_sync_policy.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/builtin.dart';
import 'package:venera_plus/foundation/image_enhancement/engines.dart';
import 'package:venera_plus/foundation/image_enhancement/cache.dart';
import 'package:venera_plus/foundation/image_enhancement/models.dart';
import 'package:venera_plus/foundation/image_enhancement/quality.dart';
import 'package:venera_plus/foundation/image_enhancement/scheduler.dart';
import 'package:venera_plus/network/app_dio.dart';
import 'package:venera_plus/network/images.dart'
    show ComicImageLoadTarget, ComicImageTargetFit;

Uint8List _png(int width, int height) =>
    img.encodePng(img.Image(width: width, height: height));

// 与模型使用同一像素中心约定。计时包含独立 isolate、原图解码和结果编码。
Future<Uint8List> _bilinear(Uint8List bytes) => Isolate.run(() {
  final src = img.decodeImage(bytes)!;
  final out = img.Image(width: src.width * 2, height: src.height * 2);
  final a = src.toUint8List(), b = out.toUint8List();
  for (var y = 0; y < out.height; y++) {
    final j = y ~/ 2;
    final dy =
        ((y.isOdd ? j + 1 : j - 1).clamp(0, src.height - 1) - j) *
        src.width *
        3;
    for (var x = 0; x < out.width; x++) {
      final i = x ~/ 2;
      final dx = ((x.isOdd ? i + 1 : i - 1).clamp(0, src.width - 1) - i) * 3;
      for (var c = 0; c < 3; c++) {
        final p = (j * src.width + i) * 3 + c;
        b[(y * out.width + x) * 3 + c] =
            (9 * a[p] + 3 * (a[p + dx] + a[p + dy]) + a[p + dx + dy] + 8) >> 4;
      }
    }
  }
  return img.encodePng(out, level: 2, filter: img.PngFilter.sub);
});

class _LocalProvider extends ReaderImageProvider {
  _LocalProvider(ReaderSources pool)
    : super('page', null, 'book', 'chapter', 1, sourceTicket: pool.ticket);
  void preload(Uint8List bytes) {
    onDecodedBytes(
      OneFrameImageStreamCompleter(Completer<ImageInfo>().future),
      bytes,
    );
  }
}

class _Backend implements ImageEnhancerBackend {
  @override
  String get engine => 'test';
  @override
  String get modelId => 'test-model';
  final started = Completer<EnhancementCancellation>();
  final gate = Completer<void>();
  bool fail = false;
  int calls = 0;
  int active = 0;
  int peak = 0;

  @override
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  ) async {
    calls++;
    active++;
    if (active > peak) peak = active;
    if (!started.isCompleted) started.complete(token);
    try {
      await gate.future;
      if (fail) throw EnhancementIssue.process;
      final image = img.decodePng(source)!;
      return _png(image.width * 2, image.height * 2);
    } finally {
      active--;
    }
  }
}

// The idle policy needs a settled foreground slot and a source identity,
// but never a widget tree, a provider load, a GPU or an executable.
const EnhancementSlot _current = (
  chapter: 1,
  eid: 'ep',
  page: 1,
  part: GalleryImagePart.full,
);

class _Displayed extends ComicImageState {
  _Displayed() {
    enhancementStatus.value = (
      mode: EnhancementMode.ai2x,
      busy: false,
      issue: null,
      ms: 1,
      cached: false,
      size: (width: 20, height: 30),
    );
  }
  @override
  EnhancementSlot get slot => _current;
  @override
  Object get sourceIdentity => 'current';
  @override
  bool get visibleInReader => true;
  @override
  bool get showingAi => true;
}

class _IdleGallery extends Fake implements GalleryModeState {
  final observations = <List<EnhancementSlot>>[];
  String target = 'next';
  int get lookups => observations.length;
  @override
  bool get mounted => true;
  @override
  Object nextEnhancementSource(Iterable<EnhancementSlot> slots) => target;

  @override
  Iterable<Object> nextEnhancementSources(
    Iterable<EnhancementSlot> slots,
    int count,
  ) {
    observations.add(slots.toList());
    return [target, 'later'].take(count);
  }

  @override
  String toString({Object? minLevel}) => 'idle gallery';
}

class _IdleReader extends Fake implements ReaderState {
  _IdleReader(this.enhancements, {int textureBudget = 1 << 20})
    : enhancementTextures = ReaderTextures(budget: () => textureBudget);
  @override
  bool enhancementOnDemand = false;
  int preloadCount = 1;
  @override
  final ImageEnhancementScheduler enhancements;
  @override
  ReaderSources get enhancementSources => enhancements.sources;
  @override
  final ReaderTextures enhancementTextures;
  @override
  final visibleEnhancements = <EnhancementSlot, ComicImageState>{
    _current: _Displayed(),
  };
  final gallery = _IdleGallery();
  @override
  ReaderImageViewController get imageViewController => gallery;
  @override
  bool eligibleForEnhancement(ComicImageState page) => true;
  @override
  Object readerSetting(String key) => switch (key) {
    'srPreset' => ComicPreset.mangaLine.name,
    'srQuality' => 'balanced',
    'preloadImageCount' => preloadCount,
    _ => throw ArgumentError.value(key, 'key'),
  };
  @override
  String toString({Object? minLevel}) => 'idle reader';
}

class _IdleBackend extends ExternalCliImageEnhancer {
  _IdleBackend(this.inner)
    : super(
        engine: inner.engine,
        modelId: inner.modelId,
        executable: '',
        models: '',
      );
  final _Backend inner;
  Uint8List? lastInput;
  @override
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  ) {
    lastInput = source;
    return inner.enhance(source, preset, token);
  }
}

class _IdlePolicy extends AutomaticEnhancement {
  _IdlePolicy(super.reader, this.backend);
  final _IdleBackend backend;
  @override
  bool get enabled => true;
  @override
  Future<ExternalCliImageEnhancer> resolve() async => backend;
}

class _PausedCache extends ImageEnhancementCache {
  _PausedCache(super.directory) : super(limitBytes: () => 1 << 20);
  final release = Completer<void>();
  final reading = Completer<void>();
  final reads = <String>[];
  @override
  Future<Uint8List?> read(String key) async {
    reads.add(key);
    if (!reading.isCompleted) reading.complete();
    await release.future;
    return _png(32, 48);
  }
}

class _WriteCache extends ImageEnhancementCache {
  _WriteCache(super.directory) : super(limitBytes: () => 1 << 20);
  final writing = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> write(
    String key,
    Uint8List bytes,
    int epoch, {
    bool Function()? canceled,
  }) async {
    writing.complete();
    await release.future;
  }
}

class _Process extends Fake implements Process {
  final exit = Completer<int>();
  bool killed = false;
  bool refuse = false;
  bool pipeError = false;
  @override
  Future<int> get exitCode => exit.future;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr =>
      pipeError ? Stream.error(StateError('pipe')) : const Stream.empty();
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    if (refuse) return false;
    exit.complete(-1);
    return true;
  }
}

void main() {
  const normal = EnhancementLimits(lowMemory: false, desktop: true);
  const low = EnhancementLimits(lowMemory: true, desktop: true);
  late Directory temp;
  late ImageEnhancementCache cache;
  late ImageEnhancementScheduler scheduler;
  late _Backend backend;
  final source = _png(16, 24);
  EnhancementSubscription submit([Uint8List? input]) => scheduler.request(
    input ?? source,
    EnhancementMode.ai2x,
    ComicPreset.mangaLine,
    backend,
  );

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('sr-test-');
    cache = ImageEnhancementCache(
      Directory(p.join(temp.path, 'sr_cache')),
      limitBytes: () => 1 << 20,
    );
    scheduler = ImageEnhancementScheduler(cache: cache, limits: normal);
    backend = _Backend();
  });
  tearDown(() async {
    scheduler.invalidate();
    if (!backend.gate.isCompleted) backend.gate.complete();
    await temp.delete(recursive: true);
  });

  group('内置超分', () {
    test('关闭时压缩原图共用 4 MiB 上限，开启后可重新使用正常预算', () {
      final settings = appdata.settings;
      final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
      addTearDown(() => settings.replaceAll(previous));
      settings.replaceAll({'srEnabled': false});
      final pool = ReaderSources();
      addTearDown(pool.dispose);
      final provider = _LocalProvider(pool);
      final large = Uint8List(5 << 20);
      provider.preload(Uint8List.sublistView(large, 0, 16));
      expect(pool.bytes, 0);
      final first = Uint8List(3 << 20);
      provider.preload(first);
      expect(pool.read(provider.sourceIdentity), same(first));
      expect(
        pool.put(
          'preload',
          Uint8List(2 << 20),
          speculative: true,
          standby: true,
        ),
        isFalse,
      );
      expect(pool.read(provider.sourceIdentity), same(first));
      expect(pool.put('next', Uint8List(2 << 20), standby: true), isTrue);
      expect(pool.bytes, 2 << 20);
      expect(pool.read(provider.sourceIdentity), isNull);
      settings['srEnabled'] = true;
      provider.preload(large);
      expect(pool.read(provider.sourceIdentity), same(large));
      expect(pool.bytes, 7 << 20);
    });

    if (const bool.fromEnvironment('SR_COMPARE')) {
      test('合成漫画画质与耗时对照', () async {
        for (final preset in ComicPreset.values) {
          final original = img.Image(width: 1024, height: 1408);
          // 斜线、粗细不同的曲线和轮廓，扫描版叠加网点，彩色版包括渐变和色块。
          for (final p in original) {
            final x = p.x, y = p.y;
            final wave = y + 30 * math.sin(x / 60);
            final line =
                (wave % 83 - 41).abs() < 1 + (y ~/ 83 % 4) ||
                (x + y * 0.36) % 197 < 3;
            final dot = math.pow(x % 11 - 5, 2) + math.pow(y % 11 - 5, 2) <= 8;
            if (line || (preset == ComicPreset.legacyScan && dot)) {
              p.setRgb(21, 21, 21);
            } else if (preset == ComicPreset.colorWebtoon) {
              final warm = wave % 166 < 83;
              p.setRgb(warm ? 229 : 62, 80 + y ~/ 10, warm ? 76 + x ~/ 8 : 218);
            } else {
              p.setRgb(245, 245, 245);
            }
          }
          final small = img.copyResize(
            original,
            width: 512,
            height: 704,
            interpolation: img.Interpolation.average,
          );
          final input = preset == ComicPreset.legacyScan
              ? img.encodeJpg(small, quality: 70)
              : img.encodePng(small);
          final reference = original.toUint8List();
          for (final engine in ['bilinear', ...SrEngines.builtIn]) {
            final samples = <int>[];
            late Uint8List bytes;
            // 预热一次，三次耗时取中位数。每轮都绕过磁盘缓存。
            for (var run = 0; run < 4; run++) {
              final timer = Stopwatch()..start();
              bytes = engine == 'bilinear'
                  ? await _bilinear(input)
                  : await BuiltInImageEnhancer(
                      engine,
                      sharpness: 30,
                    ).enhance(input, preset, EnhancementCancellation());
              if (run > 0) samples.add(timer.elapsedMilliseconds);
            }
            samples.sort();
            final result = img.decodePng(bytes)!;
            expect(
              (result.width, result.height),
              (original.width, original.height),
            );
            final actual = result.getBytes(order: img.ChannelOrder.rgb);
            expect(actual.length, reference.length);
            var total = 0;
            for (var i = 0; i < actual.length; i++) {
              total += (actual[i] - reference[i]).abs();
            }
            final mae = (total / reference.length).toStringAsFixed(3);
            print(
              '${preset.name} $engine ${samples[1]} ms  MAE=$mae  PNG=${bytes.length} B',
            );
          }
        }
      }, timeout: const Timeout(Duration(minutes: 5)));
    }

    // 按固定版原始 GLSL 的列矩阵和 ACNet 的 NHWC 参数分别计算。
    // 四个采样点覆盖四个子像素与上下边界，SIMD 融合乘加允许相差一级。
    const references = {
      ('anime4k', ComicPreset.mangaLine): [
        (1, 36, 201),
        (74, 95, 121),
        (247, 192, 56),
        (204, 0, 0),
      ],
      ('anime4k', ComicPreset.legacyScan): [
        (3, 38, 203),
        (73, 94, 120),
        (230, 175, 39),
        (217, 0, 0),
      ],
      ('anime4kL', ComicPreset.colorWebtoon): [
        (1, 42, 207),
        (72, 100, 126),
        (233, 184, 44),
        (232, 0, 0),
      ],
      ('anime4kL', ComicPreset.legacyScan): [
        (0, 35, 201),
        (71, 96, 121),
        (251, 201, 58),
        (231, 0, 0),
      ],
      ('acnet4', ComicPreset.mangaLine): [
        (0, 27, 192),
        (72, 93, 118),
        (225, 170, 33),
        (228, 0, 0),
      ],
      ('acnet4', ComicPreset.colorWebtoon): [
        (0, 33, 198),
        (80, 101, 126),
        (241, 186, 50),
        (179, 0, 0),
      ],
      ('acnet4', ComicPreset.legacyScan): [
        (0, 29, 194),
        (72, 93, 118),
        (228, 173, 36),
        (214, 0, 0),
      ],
      ('acnet8', ComicPreset.mangaLine): [
        (0, 31, 196),
        (71, 92, 118),
        (236, 181, 44),
        (169, 0, 0),
      ],
      ('acnet8', ComicPreset.colorWebtoon): [
        (0, 29, 194),
        (78, 99, 124),
        (233, 178, 42),
        (169, 0, 0),
      ],
      ('acnet8', ComicPreset.legacyScan): [
        (0, 28, 193),
        (73, 94, 120),
        (205, 150, 14),
        (200, 0, 0),
      ],
    };
    for (final entry in references.entries) {
      final (engine, preset) = entry.key;
      test('$engine / ${preset.name} 与上游卷积参考像素一致', () async {
        final original = img.Image(width: 5, height: 4);
        for (final pixel in original) {
          final x = pixel.x, y = pixel.y;
          pixel.setRgb(
            (47 * x + 19 * y) % 256,
            (35 + 13 * x + 57 * y) % 256,
            x <= y ? 200 : 16,
          );
        }
        final bytes = await BuiltInImageEnhancer(
          engine,
        ).enhance(img.encodePng(original), preset, EnhancementCancellation());
        final output = img.decodePng(bytes)!;
        expect((output.width, output.height), (10, 8));
        var i = 0;
        for (final (x, y) in [(0, 0), (3, 2), (8, 5), (9, 7)]) {
          final p = output.getPixel(x, y);
          final (r, g, b) = entry.value[i++];
          expect(
            [p.r, p.g, p.b],
            [closeTo(r, 1), closeTo(g, 1), closeTo(b, 1)],
            reason: '($x, $y)',
          );
        }
      });
    }

    test('分块处与错开边界的同一片区域一致，短尾块和单像素不会越界', () async {
      final input = img.Image(width: 259, height: 13, numChannels: 1);
      for (final pixel in input) {
        pixel.r = (pixel.x * 53 + pixel.y * 29) & 255;
      }
      final shifted = img.copyCrop(input, x: 32, y: 0, width: 227, height: 13);
      for (final engine in ['anime4k', 'anime4kL', 'acnet4', 'acnet8']) {
        final model = BuiltInImageEnhancer(engine);
        Future<img.Image> run(img.Image image) async => img.decodePng(
          await model.enhance(
            img.encodePng(image),
            ComicPreset.mangaLine,
            EnhancementCancellation(),
          ),
        )!;
        final full = await run(input);
        final part = await run(shifted);
        for (var y = 0; y < full.height; y++) {
          expect(
            full.toUint8List().sublist(
              y * full.width + 90,
              (y + 1) * full.width,
            ),
            part.toUint8List().sublist(
              y * part.width + 26,
              (y + 1) * part.width,
            ),
            reason: '$engine, y=$y',
          );
        }
        final tiny = await run(img.Image(width: 1, height: 1, numChannels: 2));
        expect((tiny.width, tiny.height), (2, 2));
        expect(tiny.getPixel(1, 1).a, 0);
      }
    });

    test('透明边界不渗色，均匀半透明区域保留神经网络输出', () async {
      final model = BuiltInImageEnhancer('anime4kL');
      Future<img.Image> run(img.Image image) async => img.decodePng(
        await model.enhance(
          img.encodePng(image),
          ComicPreset.colorWebtoon,
          EnhancementCancellation(),
        ),
      )!;
      final input = img.Image(width: 2, height: 1, numChannels: 4)
        ..setPixelRgba(0, 0, 255, 0, 0, 255)
        ..setPixelRgba(1, 0, 0, 0, 255, 0);
      final edge = await run(input);
      expect(
        [for (var x = 0; x < 4; x++) edge.getPixel(x, 0).a],
        [255, 191, 64, 0],
      );
      expect(edge.getPixel(2, 0).r, 255);
      expect(edge.getPixel(2, 0).b, 0);
      input.getPixel(1, 0).a = 255;
      final opaque = await run(input);
      for (final pixel in input) {
        pixel.a = 128;
      }
      final translucent = await run(input);
      for (final pixel in translucent) {
        final expected = opaque.getPixel(pixel.x, pixel.y);
        expect(
          [pixel.r, pixel.g, pixel.b, pixel.a],
          [expected.r, expected.g, expected.b, 128],
        );
      }
    });

    test('缓存隔离模型、预设和锐度，预算拒绝与损坏输入不计为引擎故障', () async {
      Future<EnhancementResult> run(
        String id, {
        int sharpness = 0,
        ComicPreset preset = ComicPreset.mangaLine,
        int? budget,
        Uint8List? input,
      }) => scheduler
          .request(
            input ?? source,
            EnhancementMode.ai2x,
            preset,
            BuiltInImageEnhancer(id, sharpness: sharpness),
            textureBudget: budget,
          )
          .result;
      for (var i = 0; i < 3; i++) {
        expect(
          (await run('anime4k', budget: 4)).issue,
          EnhancementIssue.texture,
        );
        expect(
          (await run('anime4k', input: Uint8List(3))).issue,
          EnhancementIssue.invalid,
        );
      }
      final first = await run('anime4k');
      expect(first.status, EnhancementStatus.ready);
      expect(first.cached, isFalse);
      expect(first.requireOpaque, isTrue);
      final hit = await run('anime4k');
      expect(hit.cached, isTrue);
      expect(hit.bytes, first.bytes);
      expect((await run('anime4k', budget: 4)).issue, EnhancementIssue.texture);
      final others = [
        await run('anime4kL'),
        await run('acnet4'),
        await run('acnet8'),
        await run('anime4k', sharpness: 60),
        await run('anime4k', preset: ComicPreset.legacyScan),
      ];
      expect(others.every((r) => !r.cached && r.bytes != null), isTrue);
      expect({
        first.key,
        for (final result in others) result.key,
      }, hasLength(6));
    });

    test('推理中取消会释放队列和源图，不发布中途结果', () async {
      final input = _png(360, 320);
      final model = BuiltInImageEnhancer('acnet8');
      late final EnhancementSubscription active;
      active = scheduler.request(
        input,
        EnhancementMode.ai2x,
        ComicPreset.mangaLine,
        model,
        onInference: (running) {
          if (running) active.cancel();
        },
      );
      expect((await active.result).issue, EnhancementIssue.canceled);
      final next = await scheduler
          .request(source, EnhancementMode.ai2x, ComicPreset.mangaLine, model)
          .result;
      expect(next.status, EnhancementStatus.ready);
      expect(scheduler.sources.pinnedCount, 0);
      expect(cache.directory.listSync().whereType<File>(), hasLength(1));
    });
  });

  test(
    'targets isolate sources, decode scales share and rejected replacements purge stale bytes',
    () {
      final pool = ReaderSources(maxBytes: 6, maxCount: 2);
      ReaderImageProvider provider(double width) => ReaderImageProvider(
        'same',
        'source',
        'book',
        'episode',
        1,
        enableResize: true,
        target: ComicImageLoadTarget(
          logicalWidth: width,
          fit: ComicImageTargetFit.fitWidth,
        ),
      );
      final a = provider(10);
      final b = provider(20);
      final red = Uint8List.fromList([255, 0, 0]);
      final blue = Uint8List.fromList([0, 0, 255]);
      expect(a.sourceIdentity, isNot(b.sourceIdentity));
      expect(pool.put(a.sourceIdentity, red), isTrue);
      expect(pool.put(b.sourceIdentity, blue), isTrue);
      expect(pool.read(a.sourceIdentity), same(red));
      expect(pool.read(b.sourceIdentity), same(blue));
      expect(
        a.withDecodeScale(2, const Size(100, 200)).sourceIdentity,
        a.sourceIdentity,
      );
      expect(pool.put(a.sourceIdentity, Uint8List(7)), isFalse);
      expect(pool.read(a.sourceIdentity), isNull);
      expect(pool.read(b.sourceIdentity), same(blue));
      pool.dispose();
    },
  );

  test(
    'one quota covers views, pending digests, queued pages and running requests',
    () async {
      final second = _png(31, 47);
      final pool = ReaderSources(
        maxCount: 2,
        maxBytes: source.buffer.lengthInBytes + second.buffer.lengthInBytes,
      );
      scheduler = ImageEnhancementScheduler(
        cache: cache,
        limits: normal,
        sources: pool,
      );
      expect(pool.put('first', source), isTrue);
      final first = submit();
      final view = Uint8List.sublistView(source);
      final alias = pool.pin(view)!;
      expect(pool.bytes, source.buffer.lengthInBytes);
      alias.release();
      await backend.started.future;
      expect(pool.put('stale', Uint8List(1)), isTrue);
      final queued = submit(second);
      expect(pool.pinnedCount, 2);
      expect(pool.bytes, pool.maxBytes);
      expect(pool.read('stale'), isNull);
      expect(pool.put('extra', Uint8List(1)), isFalse);
      expect(
        (await submit(_png(2, 3)).result).issue,
        EnhancementIssue.sourceBudget,
      );
      queued.cancel();
      expect(pool.pinnedCount, 1);
      final again = submit(second);
      expect(pool.pinnedCount, 2);
      pool.clear();
      expect(pool.bytes, pool.maxBytes);
      first.cancel();
      expect(pool.bytes, second.buffer.lengthInBytes);
      backend.fail = true;
      backend.gate.complete();
      expect((await again.result).status, EnhancementStatus.failed);
      expect(pool.pinnedCount, 0);
      expect(pool.bytes, 0);
      expect(pool.put('new', Uint8List(pool.maxBytes)), isTrue);
    },
  );

  test('same source handoff does not interrupt the running process', () async {
    final left = submit();
    final token = await backend.started.future;
    final right = submit();
    left.cancel();
    expect(token.canceled, isFalse);
    expect((await left.result).status, EnhancementStatus.canceled);
    backend.gate.complete();
    expect((await right.result).status, EnhancementStatus.ready);
    expect(backend.calls, 1);
  });

  testWidgets(
    'idle AI only uses an available next source and hands it to the visible page',
    (tester) async {
      final reader = _IdleReader(scheduler);
      final cli = _IdleBackend(backend);
      final policy = _IdlePolicy(reader, cli);
      final pool = reader.enhancementSources;
      pool.onAvailable = policy.sourceReady;
      try {
        pool.put('current', _png(10, 15));
        pool.put('later', _png(19, 29));
        policy.sync(moving: true);
        await tester.pump(const Duration(milliseconds: 160));
        await tester.pump(const Duration(milliseconds: 400));
        expect(reader.gallery.lookups, 1);
        expect(reader.gallery.observations.single, [_current]);
        expect(backend.calls, 0);
        expect(pool.pinnedCount, 0);
        expect(cache.directory.existsSync(), isFalse);

        expect(pool.put('next', source), isTrue);
        await tester.pump(const Duration(milliseconds: 399));
        expect(reader.gallery.lookups, 1);
        expect(pool.pinnedCount, 0);
        await tester.pump(const Duration(milliseconds: 1));
        expect(reader.gallery.lookups, 1);
        expect(pool.pinnedCount, 1);
        late EnhancementCancellation token;
        await runWidgetIo(tester, () async {
          token = await backend.started.future;
        });
        expect(backend.calls, 1);
        expect(pool.pinnedCount, 1);
        final visible = scheduler.request(
          pool.read('next')!,
          EnhancementMode.ai2x,
          ComicPreset.mangaLine,
          cli,
          manual: false,
          textureBudget: reader.enhancementTextures.maxBytes,
        );
        policy.foregroundSubscribed('next');
        expect(token.canceled, isFalse);
        expect(scheduler.queuedCount, 0);
        backend.gate.complete();
        late EnhancementResult result;
        await runWidgetIo(tester, () async {
          result = await visible.result;
        });
        expect(result.status, EnhancementStatus.ready);
        expect(result.dimensions, (width: 32, height: 48));
        expect(result.cached, isFalse);
        expect(backend.calls, 1);
        expect(backend.peak, 1);
        expect(pool.pinnedCount, 0);
        expect(cache.directory.listSync(), hasLength(1));
      } finally {
        policy.dispose();
        pool.dispose();
        reader.enhancementTextures.dispose();
      }
    },
  );

  testWidgets('内存压力取消后台预热，冷却期间仍可手动处理', (tester) async {
    final reader = _IdleReader(scheduler);
    final policy = _IdlePolicy(reader, _IdleBackend(backend));
    final pool = reader.enhancementSources;
    final frame = SourceFrame()..sourceSize = const Size(16, 24);
    try {
      pool.put('next', source, frame: frame);
      policy.sync(moving: false);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.pump(const Duration(milliseconds: 400));
      late EnhancementCancellation running;
      await runWidgetIo(tester, () async {
        running = await backend.started.future;
      });
      policy.memoryPressure();
      expect(running.canceled, isTrue);
      expect(pool.pinnedCount, 0);
      backend.gate.complete();
      policy.sync(moving: false);
      await tester.pump(const Duration(seconds: 4));
      expect(pool.pinnedCount, 0);
      expect(frame.cached, isNull);
      await runWidgetIo(tester, () async {
        final result = await submit(_png(12, 14)).result;
        expect(result.status, EnhancementStatus.ready);
      });
      expect(backend.calls, 2);
      expect(frame.cached, isNull);
    } finally {
      policy.dispose();
      pool.dispose();
      reader.enhancementTextures.dispose();
    }
  });

  testWidgets('按需预热跳过高清页，缩减预加载数时取消窗口外的任务', (tester) async {
    final reader = _IdleReader(scheduler, textureBudget: 96 << 20)
      ..enhancementOnDemand = true
      ..preloadCount = 2;
    final cli = _IdleBackend(backend);
    final policy = _IdlePolicy(reader, cli);
    final pool = reader.enhancementSources;
    final large = SourceFrame()..sourceSize = const Size(1200, 1800);
    final small = SourceFrame()..sourceSize = const Size(16, 24);
    try {
      pool.put('next', _png(20, 21), frame: large);
      pool.put('later', source, frame: small);
      policy.sync(moving: false);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.pump(const Duration(milliseconds: 400));
      late EnhancementCancellation running;
      await runWidgetIo(tester, () async {
        running = await backend.started.future.timeout(
          const Duration(seconds: 5),
        );
      });
      expect(backend.calls, 1);
      expect(cli.lastInput, orderedEquals(source));
      reader.preloadCount = 1;
      policy.updatePreloadCount();
      expect(running.canceled, isTrue);
      expect(pool.pinnedCount, 0);
      backend.gate.complete();
      await tester.pump(const Duration(milliseconds: 850));
      expect(pool.pinnedCount, 0);
      expect(large.cached, isNull);
      expect(small.cached, isNull);
    } finally {
      policy.dispose();
      pool.dispose();
      reader.enhancementTextures.dispose();
    }
  });

  test(
    'source-free restoration is serial, coalesced and independently cancelable',
    () async {
      final paused = _PausedCache(temp);
      scheduler = ImageEnhancementScheduler(cache: paused, limits: normal);
      const size = (width: 32, height: 48);
      final left = scheduler.restore('one', size, 1 << 20);
      await paused.reading.future;
      final right = scheduler.restore('one', size, 1 << 20);
      final removed = scheduler.restore('removed', size, 1 << 20);
      final next = scheduler.restore('two', size, 1 << 20);
      var current = true;
      var checks = 0;
      final pinned = ExternalCliImageEnhancer(
        engine: 'waifu2x',
        executable: '',
        models: '',
        modelId: 'before-replacement',
        isCurrent: () async {
          checks++;
          return current;
        },
      );
      final stale = scheduler.restore(
        'changed',
        size,
        1 << 20,
        backend: pinned,
      );
      final twin = scheduler.restore('changed', size, 1 << 20, backend: pinned);
      expect(scheduler.queuedCount, 3);
      current = false;
      expect(checks, 0);
      left.cancel();
      removed.cancel();
      expect(paused.reads, ['one']);
      expect(scheduler.queuedCount, 2);
      paused.release.complete();
      expect((await left.result).status, EnhancementStatus.canceled);
      expect((await removed.result).status, EnhancementStatus.canceled);
      expect((await right.result).cached, isTrue);
      expect((await next.result).cached, isTrue);
      for (final sub in [stale, twin]) {
        final result = await sub.result;
        expect(result.issue, EnhancementIssue.missingModel);
        expect(result.bytes, isNull);
        expect(result.cached, isFalse);
      }
      expect(checks, 1);
      expect(paused.reads, ['one', 'two', 'changed']);
      expect(scheduler.sources.pinnedCount, 0);
    },
  );

  test(
    'inference ends before cache write and late listeners observe the current phase',
    () async {
      final paused = _WriteCache(temp);
      scheduler = ImageEnhancementScheduler(cache: paused, limits: normal);
      final first = <bool>[], joined = <bool>[], lateJoin = <bool>[];
      EnhancementSubscription request(List<bool> events) => scheduler.request(
        source,
        EnhancementMode.ai2x,
        ComicPreset.mangaLine,
        backend,
        onInference: events.add,
      );
      final a = request(first);
      final token = await backend.started.future;
      token.onInference!();
      final b = request(joined);
      backend.gate.complete();
      await paused.writing.future;
      final c = request(lateJoin);
      paused.release.complete();
      await Future.wait([a.result, b.result, c.result]);
      expect(first, [false, true, false]);
      expect(joined, [true, false]);
      expect(lateJoin, [false]);
      expect(backend.calls, 1);
    },
  );

  for (final retarget in [false, true]) {
    testWidgets(
      'warm target respects the exact frame and viewport retarget=$retarget',
      (tester) async {
        final reader = _IdleReader(scheduler);
        final policy = _IdlePolicy(reader, _IdleBackend(backend));
        final frame = SourceFrame();
        final pool = scheduler.sources;
        pool.put('next', source, frame: frame);
        try {
          policy.sync(moving: false);
          await tester.pump(const Duration(milliseconds: 40));
          await tester.pump(const Duration(milliseconds: 400));
          late EnhancementCancellation token;
          await runWidgetIo(tester, () async {
            token = await backend.started.future;
          });
          if (retarget) {
            reader.gallery.target = 'closer';
            policy.sync(moving: false);
            expect(token.canceled, isTrue);
            expect(pool.pinnedCount, 0);
          }
          pool.trim();
          expect(pool.read('next'), isNull);
          backend.gate.complete();
          // A distinctly keyed request is a FIFO barrier for the previous job.
          await runWidgetIo(tester, () async {
            await submit(_png(12, 14)).result;
          });
          await tester.pump();
          if (retarget) {
            expect(frame.cached, isNull);
          } else {
            final saved = frame.cached!;
            expect(saved.identity, (
              EnhancementMode.ai2x,
              backend.engine,
              backend.modelId,
              2,
              ComicPreset.mangaLine,
            ));
            expect(saved.size, (width: 32, height: 48));
            final replacement = SourceFrame();
            pool.put('next', _png(4, 7), frame: replacement);
            expect(pool.frameOf('next')!.cached, isNull);
            late EnhancementResult restored;
            await runWidgetIo(tester, () async {
              restored = await scheduler
                  .restore(saved.key, saved.size, 1 << 20)
                  .result;
            });
            expect(restored.cached, isTrue);
            expect(backend.calls, 2);
          }
        } finally {
          policy.dispose();
          pool.dispose();
          reader.enhancementTextures.dispose();
        }
      },
    );
  }

  test(
    'automatic failures are suppressed until an explicit successful retry',
    () async {
      EnhancementSubscription automatic({bool background = false}) =>
          scheduler.request(
            source,
            EnhancementMode.ai2x,
            ComicPreset.mangaLine,
            backend,
            manual: false,
            background: background,
          );
      backend.fail = true;
      final warm = automatic(background: true);
      await backend.started.future;
      final joined = automatic();
      backend.gate.complete();
      expect((await warm.result).issue, EnhancementIssue.process);
      expect((await joined.result).issue, EnhancementIssue.process);
      for (var i = 0; i < 4; i++) {
        expect((await automatic().result).issue, EnhancementIssue.process);
      }
      expect(backend.calls, 1);
      expect(scheduler.sources.pinnedCount, 0);
      backend.fail = false;
      expect((await submit().result).status, EnhancementStatus.ready);
      expect(backend.calls, 2);
      expect((await automatic().result).cached, isTrue);
      expect(backend.calls, 2);
    },
  );

  test('texture budget skips before inference', () async {
    backend.gate.complete();
    final result = await scheduler
        .request(
          source,
          EnhancementMode.ai2x,
          ComicPreset.mangaLine,
          backend,
          textureBudget: 32 * 48 * 4 - 1,
        )
        .result;
    expect(result.issue, EnhancementIssue.texture);
    expect(backend.calls, 0);
  });

  test(
    'reader source budgets favor visible pages and reject late local preload',
    () {
      final s = appdata.settings;
      final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
      addTearDown(() => s.replaceAll(previous));
      s.replaceAll({});
      s.setEnabledComicSpecificSettings('book', 'local', true);
      s.setReaderSetting('book', 'local', 'srEnabled', true);
      final a = ReaderSources(maxBytes: 7, maxCount: 2);
      final b = ReaderSources(maxBytes: 7, maxCount: 2);
      final provider = _LocalProvider(a);
      provider.preload(Uint8List(4));
      a.visible = {provider.sourceIdentity};
      a.put('off', Uint8List(3));
      a.put('new', Uint8List(3));
      expect(a.read('off'), isNull);
      expect(a.put('huge', Uint8List(8)), isFalse);
      expect(a.bytes, 7);
      a.trim();
      expect(a.count, 1);
      b.put('other', Uint8List(3));
      a.dispose();
      provider.preload(Uint8List(3));
      expect(a.bytes, 0);
      expect(b.bytes, 3);
      b.dispose();
    },
  );

  test('cache cleanup attempts both operations even on failure', () async {
    for (final failing in [0, 1]) {
      final calls = <int>[];
      Future<void> clear(int n) async {
        calls.add(n);
        if (n == failing) throw StateError('locked');
      }

      final errors = await clearStorageCaches(() => clear(0), () => clear(1));
      expect(calls, [0, 1]);
      expect(errors, hasLength(1));
    }
  });

  test('output pixels and texture sides are independent limits', () {
    expect(normal.check(800, 15000, 1, 2), EnhancementIssue.tooLarge);
    expect(normal.check(10, 8193, 1, 2), EnhancementIssue.tooLarge);
    expect(normal.check(2048, 2048, 1, 2), isNull);
    expect(normal.check(2048, 2049, 1, 2), EnhancementIssue.tooLarge);
    expect(low.check(2048, 1025, 1, 2), EnhancementIssue.tooLarge);
    expect(low.check(2048, 1024, 1, 2), isNull);
    expect(normal.check(800, 15000, 1, 1), isNull);
    expect(
      const EnhancementLimits(
        lowMemory: false,
        desktop: false,
      ).check(1, 8193, 1, 1),
      EnhancementIssue.tooLarge,
    );
  });

  test('仅有明确纹理预算的桌面分块输出可超过 16 Mi 像素', () {
    final tiled = normal.forCliOutput(96 << 20);
    expect(tiled.check(2048, 2049, 1, 2), isNull);
    expect(tiled.check(2048, 3072, 1, 2), isNull);
    expect(tiled.checkOutput(4096, 6144, 1), isNull);
    expect(tiled.check(4096, 6144, 1, 1), EnhancementIssue.tooLarge);
    expect(tiled.check(2048, 3073, 1, 2), EnhancementIssue.tooLarge);
    expect(tiled.check(10, 8193, 1, 2), EnhancementIssue.tooLarge);
    expect(tiled.check(2048, 2049, 2, 2), EnhancementIssue.animated);
    expect(
      normal.forCliOutput(64 << 20).checkOutput(4096, 4098, 1),
      EnhancementIssue.texture,
    );
    expect(
      tiled.forCliOutput(null).check(2048, 2049, 1, 2),
      EnhancementIssue.tooLarge,
    );
    expect(
      low.forCliOutput(96 << 20).check(2048, 1025, 1, 2),
      EnhancementIssue.tooLarge,
    );
    const mobile = EnhancementLimits(lowMemory: false, desktop: false);
    expect(
      mobile.forCliOutput(96 << 20).check(2048, 2049, 1, 2),
      EnhancementIssue.tooLarge,
    );
  });

  test('分块大图缓存只在当前纹理预算足够时恢复，预算下降后跳过', () async {
    const size = (width: 4096, height: 4098);
    final bytes = size.width * size.height * 4;
    final key = sha256.convert(source).toString();
    final page = img.Image(
      width: size.width,
      height: size.height,
      numChannels: 1,
    );
    final png = img.encodePng(page, level: 1);
    await cache.write(key, png, cache.writeEpoch);
    final cli = ExternalCliImageEnhancer(
      engine: 'realcugan',
      executable: '',
      models: '',
      modelId: 'restored',
    );
    final ready = await scheduler
        .restore(key, size, bytes, backend: cli)
        .result;
    expect(ready.status, EnhancementStatus.ready);
    expect(ready.cached, isTrue);
    expect(ready.dimensions, size);
    expect(ready.bytes, orderedEquals(png));
    final rejected = await scheduler
        .restore(key, size, bytes - 1, backend: cli)
        .result;
    expect(rejected.issue, EnhancementIssue.texture);
    expect(rejected.bytes, isNull);
    final unbounded = await scheduler.restore(key, size, bytes).result;
    expect(unbounded.issue, EnhancementIssue.tooLarge);
  }, skip: !ExternalCliImageEnhancer.supported);

  for (final engine in ['waifu2x', 'realcugan']) {
    test('$engine 按预算分块并保留透明输入，缓存恢复重新检查纹理上限', () async {
      final family = modelFamilies[engine]!.first;
      const preset = ComicPreset.mangaLine;
      final stem = modelWeight(engine, family, preset).stem;
      final folder = Directory(p.join(temp.path, family))..createSync();
      final exe = File(p.join(temp.path, '$engine.exe'))..createSync();
      for (final ext in ['bin', 'param']) {
        File(p.join(folder.path, '$stem.$ext')).writeAsBytesSync([1]);
      }
      final input = img.Image(width: 160, height: 160, numChannels: 4)
        ..setPixelRgba(4, 8, 21, 34, 55, 128);
      final original = img.encodePng(input);
      final expected = _png(320, 320);
      final commands = <List<String>>[];
      final prepared = <Uint8List>[];
      final cli = ExternalCliImageEnhancer(
        engine: engine,
        executable: exe.path,
        models: folder.path,
        modelId: 'tiles',
        temporaryRoot: Directory(p.join(temp.path, 'tmp')),
        startProcess: (_, args) async {
          commands.add(args);
          prepared.add(await File(args[args.indexOf('-i') + 1]).readAsBytes());
          await File(args[args.indexOf('-o') + 1]).writeAsBytes(expected);
          return _Process()..exit.complete(0);
        },
      );
      const budget = 320 * 320 * 4;
      Future<EnhancementResult> request(int bytes) => scheduler
          .request(
            original,
            EnhancementMode.ai2x,
            preset,
            cli,
            textureBudget: bytes,
          )
          .result;
      expect((await request(budget - 1)).issue, EnhancementIssue.texture);
      expect(commands, isEmpty);
      final result = await request(budget);
      expect(result.status, EnhancementStatus.ready);
      expect(result.bytes, orderedEquals(expected));
      expect(
        commands.single,
        containsAllInOrder(['-s', '2', '-m', folder.path]),
      );
      // 未指定 -t 时使用引擎的显存自适应分块，整页只启动一次。
      expect(commands.single, isNot(contains('-t')));
      final png = img.decodePng(prepared.single)!;
      final pixel = png.getPixel(4, 8);
      expect((pixel.r, pixel.g, pixel.b, pixel.a), (21, 34, 55, 128));
      expect((await request(budget)).cached, isTrue);
      Future<EnhancementResult> restore(int bytes) => scheduler
          .restore(
            result.key!,
            result.dimensions!,
            bytes,
            backend: cli,
            requireOpaque: result.requireOpaque,
          )
          .result;
      expect((await restore(budget - 1)).issue, EnhancementIssue.texture);
      expect((await restore(budget)).cached, isTrue);
      expect(commands, hasLength(1));
    });
  }

  test('animated GIF/WebP/APNG and malformed sources skip inference', () async {
    final frames = img.Image(width: 12, height: 12);
    frames.addFrame().setPixelRgb(1, 1, 255, 255, 255);
    backend.gate.complete();
    for (final bytes in [
      img.encodeGif(frames),
      img.encodeWebP(frames),
      img.encodePng(frames),
    ]) {
      final result = await submit(bytes).result;
      expect(result.status, EnhancementStatus.skipped);
      expect(result.issue, EnhancementIssue.animated);
      expect(result.bytes, isNull);
    }
    expect((await submit(Uint8List(5)).result).issue, EnhancementIssue.invalid);
    expect(backend.calls, 0);
  });

  test(
    'both side and low-memory limits skip before calling the backend',
    () async {
      backend.gate.complete();
      expect(
        (await submit(_png(9, 8193)).result).issue,
        EnhancementIssue.tooLarge,
      );
      scheduler = ImageEnhancementScheduler(cache: cache, limits: low);
      expect(
        (await submit(_png(2048, 1025)).result).issue,
        EnhancementIssue.tooLarge,
      );
      expect(backend.calls, 0);
    },
  );

  test('Crisp preserves hard edges but lifts low-contrast detail', () async {
    final page = img.Image(width: 9, height: 5);
    for (final pixel in page) {
      final v = pixel.x < 3
          ? 0
          : pixel.x == 6
          ? 210
          : 200;
      pixel.setRgb(v, v, v);
    }
    final result = await scheduler
        .request(
          img.encodePng(page),
          EnhancementMode.crisp,
          ComicPreset.mangaLine,
          const CrispImageEnhancer(),
        )
        .result;
    final output = img.decodePng(result.bytes!)!;
    expect(output.getPixel(2, 2).r, 0);
    expect(output.getPixel(3, 2).r, 200);
    expect(output.getPixel(6, 2).r, greaterThan(210));
  });

  test(
    'half-pages share a content job, next page waits, repeat hits disk',
    () async {
      final left = submit();
      final token = await backend.started.future;
      final right = submit(Uint8List.fromList(source));
      final next = submit(_png(20, 30));
      backend.gate.complete();
      final results = await Future.wait([
        left.result,
        right.result,
        next.result,
      ]);
      expect(token.canceled, isFalse);
      expect(results.first.dimensions, (width: 32, height: 48));
      expect(results[1].bytes, orderedEquals(results.first.bytes!));
      expect(backend.peak, 1);
      expect(backend.calls, 2);
      expect((await submit().result).cached, isTrue);
    },
  );

  for (final jump in [false, true]) {
    test(
      'cancel via ${jump ? 'chapter generation' : 'last subscriber'} discards late result',
      () async {
        final page = submit();
        final token = await backend.started.future;
        if (jump) {
          final queued = submit(_png(21, 31));
          scheduler.invalidate();
          expect((await queued.result).status, EnhancementStatus.canceled);
        } else {
          page.cancel();
        }
        expect(token.canceled, isTrue);
        expect((await page.result).status, EnhancementStatus.canceled);
        backend.gate.complete();
        expect((await submit().result).cached, isFalse);
        expect(backend.calls, 2);
      },
    );
  }

  test('circuit pauses only this engine until configuration reset', () async {
    backend.fail = true;
    backend.gate.complete();
    for (var i = 0; i < 3; i++) {
      expect((await submit().result).status, EnhancementStatus.failed);
    }
    scheduler.invalidate();
    expect((await submit().result).issue, EnhancementIssue.paused);
    expect(backend.calls, 3);
    scheduler.invalidate(resetFailures: true);
    backend.fail = false;
    expect((await submit().result).status, EnhancementStatus.ready);
  });

  test(
    'byte LRU refreshes on hit, clear fences even an active backend',
    () async {
      final small = ImageEnhancementCache(cache.directory, limitBytes: () => 7);
      final keys = [
        for (var i = 0; i < 3; i++) sha256.convert([i]).toString(),
      ];
      await small.write(keys[0], Uint8List(3), 0);
      await small.write(keys[1], Uint8List(3), 0);
      await small.read(keys[0]);
      await small.write(keys[2], Uint8List(4), 0);
      expect(await small.read(keys[1]), isNull);
      expect(await small.size(), 7);
      final page = submit();
      await backend.started.future;
      final epoch = cache.writeEpoch;
      final clearing = cache.clear();
      expect(cache.writeEpoch, epoch + 1);
      await clearing;
      backend.gate.complete();
      expect((await page.result).status, EnhancementStatus.ready);
      expect(await cache.size(), 0);
    },
  );

  group('waifu2x PNG pipeline', () {
    late ExternalCliImageEnhancer cli;
    late Uint8List output;
    final inputs = <Uint8List>[];

    setUp(() {
      inputs.clear();
      final exe = File(p.join(temp.path, 'tool.exe'))..createSync();
      final models = Directory(p.join(temp.path, 'models-cunet'))..createSync();
      for (final ext in ['bin', 'param']) {
        File(p.join(models.path, 'scale2.0x_model.$ext')).writeAsBytesSync([1]);
      }
      output = _png(32, 48);
      cli = ExternalCliImageEnhancer(
        engine: 'waifu2x',
        executable: exe.path,
        models: models.path,
        modelId: 'local',
        temporaryRoot: Directory(p.join(temp.path, 'sr_tmp')),
        startProcess: (_, args) async {
          inputs.add(await File(args[args.indexOf('-i') + 1]).readAsBytes());
          await File(args[args.indexOf('-o') + 1]).writeAsBytes(output);
          return _Process()..exit.complete(0);
        },
      );
    });

    Future<EnhancementResult> request(
      Uint8List bytes, {
      bool background = false,
    }) => scheduler
        .request(
          bytes,
          EnhancementMode.ai2x,
          ComicPreset.mangaLine,
          cli,
          manual: !background,
          background: background,
        )
        .result;

    img.Image rgba(int w, int h) {
      final image = img.Image(width: w, height: h, numChannels: 4);
      for (final pixel in image) {
        pixel.setRgba(17 + pixel.x, 90 + pixel.y, 211, 255);
      }
      return image;
    }

    test('画质档解析保留旧去噪设置，手动目录优先于本机模型族', () {
      final settings = <String, dynamic>{
        'srEngine': 'realcugan',
        'srPreset': 'colorWebtoon',
        'srModelFamily': 'models-pro',
        'srSharpness': 85,
      };
      SrQuality read() => SrQuality.fromSettings((key) => settings[key]);
      final balanced = read();
      expect(balanced.name, 'balanced');
      expect(balanced.preset, ComicPreset.colorWebtoon);
      expect(balanced.sharpness, greaterThan(0));
      expect(balanced.family, isNull);
      settings['srQuality'] = 'original';
      expect(read().preset, ComicPreset.mangaLine);
      expect(read().sharpness, 0);
      settings['srQuality'] = 'clear';
      expect(read().sharpness, greaterThan(balanced.sharpness));
      settings['srQuality'] = 'restore';
      expect(read().preset, ComicPreset.legacyScan);
      settings['srQuality'] = 'custom';
      expect(read().sharpness, 85);
      expect(read().family, 'models-pro');
      settings['srPreset'] = 'legacyScan';
      expect(read().family, isNull);
      expect(read().packageFamily, isNull);
      settings['srPreset'] = 'colorWebtoon';
      settings['srRealcuganModels'] = 'manual';
      expect(read().family, isNull);
      expect(read().packageFamily, 'models-pro');
      settings['srRealcuganModels'] = '';
      settings['srEngine'] = 'waifu2x';
      expect(read().family, isNull);
      expect(
        () => Settings.validateValue('srSharpness', 101),
        throwsFormatException,
      );
      expect(
        () => Settings.validateValue('srQuality', 'unknown'),
        throwsFormatException,
      );
    });

    test('不同画质隔离缓存，原味保持输出，锐化保留透明像素和强边缘', () async {
      final page = rgba(16, 24)..setPixelRgba(1, 1, 40, 50, 60, 96);
      final bytes = img.encodePng(page);
      final result = rgba(32, 48);
      for (final pixel in result) {
        final gray = pixel.x == 8
            ? 210
            : pixel.x > 20
            ? 0
            : 200;
        pixel.setRgba(gray, gray, gray, pixel.x == 4 ? 96 : 255);
      }
      output = img.encodePng(result);
      Future<EnhancementResult> render(String name) {
        final quality = SrQuality.fromSettings(
          (key) => key == 'srQuality' ? name : 'mangaLine',
        );
        return scheduler
            .request(
              bytes,
              EnhancementMode.ai2x,
              quality.preset,
              ExternalCliImageEnhancer(
                engine: cli.engine,
                executable: cli.executable,
                models: cli.models,
                modelId: cli.modelId,
                sharpness: quality.sharpness,
                temporaryRoot: cli.temporaryRoot,
                startProcess: cli.startProcess,
              ),
            )
            .result;
      }

      final original = await render('original');
      final balanced = await render('balanced');
      final clear = await render('clear');
      expect(original.bytes, orderedEquals(output));
      expect({original.key, balanced.key, clear.key}, hasLength(3));
      final mild = img.decodePng(balanced.bytes!)!;
      final strong = img.decodePng(clear.bytes!)!;
      expect(mild.getPixel(8, 16).r, greaterThan(210));
      expect(strong.getPixel(8, 16).r, greaterThan(mild.getPixel(8, 16).r));
      expect(strong.getPixel(20, 16).r, 200);
      expect(strong.getPixel(21, 16).r, 0);
      expect(strong.getPixel(4, 16).a, 96);
      expect(strong.getPixel(4, 16).r, 200);
      expect(strong.getPixel(5, 16).r, 200);
      final hit = await render('balanced');
      expect(hit.cached, isTrue);
      expect(hit.bytes, orderedEquals(balanced.bytes!));
      expect(inputs, hasLength(3));
    });

    test('opaque RGBA reaches the CLI as RGB with unchanged colors', () async {
      final page = rgba(16, 24);
      final encoded = img.encodePng(page);
      expect(encoded[25], 6);
      expect((await request(encoded)).status, EnhancementStatus.ready);
      final decoder = img.PngDecoder()..startDecode(inputs.single);
      expect(decoder.info.colorType, 2);
      expect(decoder.info.palette, isNull);
      expect(decoder.info.transparency, isNull);
      final rgb = decoder.decodeFrame(0)!;
      expect((rgb.width, rgb.height), (page.width, page.height));
      expect(rgb.numChannels, 3);
      for (final pixel in rgb) {
        final original = page.getPixel(pixel.x, pixel.y);
        expect(
          (pixel.r, pixel.g, pixel.b),
          (original.r, original.g, original.b),
        );
      }
    });

    test('2-bit grayscale reaches the CLI at full RGB8 range', () async {
      final gray = img.Image(
        width: 4,
        height: 1,
        format: img.Format.uint2,
        numChannels: 1,
      );
      for (var x = 0; x < 4; x++) {
        gray.setPixelR(x, 0, x);
      }
      final encoded = img.encodePng(gray);
      expect(encoded[24], 2);
      expect(encoded[25], 0);
      final decoder = img.PngDecoder()..startDecode(encoded);
      expect(decoder.info.palette, isNull);
      expect(decoder.info.transparency, isNull);
      expect(decoder.decodeFrame(0)!.map((p) => p.r), [0, 1, 2, 3]);

      output = _png(8, 2);
      expect((await request(encoded)).status, EnhancementStatus.ready);
      final input = inputs.single;
      expect(input[24], 8);
      expect(input[25], 2);
      final rgb = img.decodePng(input)!;
      expect((rgb.width, rgb.height, rgb.numChannels), (4, 1, 3));
      const expected = [0, 85, 170, 255];
      expect(rgb.map((p) => p.r), expected);
      expect(rgb.map((p) => p.g), expected);
      expect(rgb.map((p) => p.b), expected);
    });

    test(
      'transparent and translucent pixels keep their alpha and colors',
      () async {
        final page = rgba(16, 24)
          ..setPixelRgba(0, 0, 30, 40, 50, 0)
          ..setPixelRgba(15, 23, 60, 70, 80, 127);
        output = img.encodePng(img.copyResize(page, width: 32, height: 48));
        final result = await request(img.encodePng(page));
        expect(result.status, EnhancementStatus.ready);
        expect(result.bytes, output);
        final input = img.decodePng(inputs.single)!;
        expect(input.numChannels, 4);
        expect(input.getBytes(), page.getBytes());
        final restored = await scheduler
            .restore(
              result.key!,
              result.dimensions!,
              1 << 20,
              backend: cli,
              requireOpaque: result.requireOpaque,
            )
            .result;
        expect(restored.bytes, output);
      },
    );

    test(
      'right and bottom gaps are rejected before delivery and caching',
      () async {
        final damaged = rgba(32, 48);
        for (final pixel in damaged) {
          if ((pixel.x >= 24) != (pixel.y >= 40)) {
            pixel.a = 0;
          }
        }
        expect(damaged.getPixel(31, 47).a, 255);
        output = img.encodePng(damaged);
        final failed = await request(source);
        expect(failed.status, EnhancementStatus.failed);
        expect(failed.issue, EnhancementIssue.output);
        expect(failed.bytes, isNull);
        expect(await cache.size(), 0);
        final corrupt = output;
        output = img.encodePng(rgba(32, 48));
        final valid = await request(source);
        expect(valid.status, EnhancementStatus.ready);
        expect(valid.bytes, output);
        expect(await cache.read(valid.key!), output);
        await cache.write(valid.key!, corrupt, cache.writeEpoch);
        final restored = await scheduler
            .restore(
              valid.key!,
              valid.dimensions!,
              1 << 20,
              backend: cli,
              requireOpaque: valid.requireOpaque,
            )
            .result;
        expect(restored.bytes, isNull);
        final retried = await request(source);
        expect(retried.cached, isFalse);
        expect(retried.bytes, output);
        expect(inputs, hasLength(3));
      },
    );

    test(
      'only waifu2x abandons v2, prefetch and foreground share v3',
      () async {
        String key(
          ImageEnhancerBackend engine,
          EnhancementMode mode,
          int version,
        ) {
          final options = jsonEncode([
            mode.name,
            engine.engine,
            engine.modelId,
            mode.scale,
            ComicPreset.mangaLine.name,
            version,
          ]);
          return sha256
              .convert(utf8.encode('${sha256.convert(source)}:$options'))
              .toString();
        }

        const ai = EnhancementMode.ai2x;
        final old = key(cli, ai, 2);
        final previous = img.encodePng(rgba(32, 48));
        await cache.write(old, previous, cache.writeEpoch);
        final warm = await request(source, background: true);
        expect(warm.key, key(cli, ai, 3));
        expect(warm.cached, isFalse);
        expect(warm.requireOpaque, isTrue);
        expect(warm.bytes, output);
        expect(await cache.read(old), previous);
        final hit = await request(source);
        expect(hit.key, warm.key);
        expect(hit.cached, isTrue);
        expect(hit.bytes, output);
        expect(inputs, hasLength(1));

        final cugan = ExternalCliImageEnhancer(
          engine: 'realcugan',
          modelId: 'local',
          executable: '',
          models: '',
        );
        for (final (engine, mode, bytes)
            in <(ImageEnhancerBackend, EnhancementMode, Uint8List)>[
              (cugan, ai, previous),
              (const CrispImageEnhancer(), EnhancementMode.crisp, source),
            ]) {
          final existing = key(engine, mode, 2);
          await cache.write(existing, bytes, cache.writeEpoch);
          final result = await scheduler
              .request(source, mode, ComicPreset.mangaLine, engine)
              .result;
          expect(result.key, existing);
          expect(result.cached, isTrue);
          expect(result.bytes, bytes);
        }
      },
    );
  });

  for (final timeout in [true, false]) {
    test(
      'CLI ${timeout ? 'timeout' : 'cancellation'} kills and removes private files',
      () async {
        final exe = await File(p.join(temp.path, 'trusted tool.exe')).create();
        final root = Directory(p.join(temp.path, 'sr_tmp'));
        final folder = Directory(p.join(temp.path, 'models-cunet'))
          ..createSync();
        for (final ext in ['bin', 'param']) {
          File(
            p.join(folder.path, 'scale2.0x_model.$ext'),
          ).writeAsBytesSync([1]);
        }
        final process = _Process();
        final token = EnhancementCancellation();
        var attempts = 0;
        final cli = ExternalCliImageEnhancer(
          engine: 'waifu2x',
          executable: exe.path,
          models: folder.path,
          modelId: 'local',
          temporaryRoot: root,
          deleteJob: (dir) async {
            attempts++;
            if (attempts < 3) throw const FileSystemException('locked');
            await dir.delete(recursive: true);
          },
          timeout: timeout ? Duration.zero : const Duration(seconds: 5),
          startProcess: (file, args) async {
            expect(file, exe.path);
            expect(await File(args[1]).exists(), isTrue);
            expect(args.sublist(4), ['-s', '2', '-n', '-1', '-m', folder.path]);
            if (!timeout) token.cancel();
            return process;
          },
        );
        await expectLater(
          cli.enhance(source, ComicPreset.mangaLine, token),
          throwsA(
            timeout ? EnhancementIssue.timeout : EnhancementIssue.canceled,
          ),
        );
        expect(process.killed, isTrue);
        expect(attempts, 3);
        expect(await root.list().toList(), isEmpty);
      },
    );
  }

  test(
    'stream download never publishes a wrong digest and imports model pairs only',
    () async {
      final models = EnhancementModels(
        Directory(p.join(temp.path, 'sr_models')),
      );
      final archive = Archive()
        ..addFile(
          ArchiveFile.bytes('models-cunet/scale2.0x_model.param', [1, 2]),
        )
        ..addFile(
          ArchiveFile.bytes('models-cunet/scale2.0x_model.bin', [3, 4]),
        );
      final zip = ZipEncoder().encode(archive);
      final digest = sha256.convert(zip).toString();
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              handler.resolve(
                Response<ResponseBody>(
                  requestOptions: options,
                  statusCode: 200,
                  data: ResponseBody.fromBytes(zip, 200),
                ),
              );
            },
          ),
        );
      addTearDown(() => dio.close());
      final uri = Uri.https(InternetAddress.loopbackIPv4.address, '/test.zip');
      final wrong = sha256.convert(source).toString();
      await expectLater(
        models.download(uri, wrong, CancelToken(), client: dio),
        throwsFormatException,
      );
      expect(await models.root.list().toList(), isEmpty);
      final file = await models.download(
        uri,
        digest,
        CancelToken(),
        client: dio,
      );
      await expectLater(
        models.importZip(
          file,
          wrong,
          engine: 'waifu2x',
          preset: ComicPreset.mangaLine,
        ),
        throwsFormatException,
      );
      final dir = await models.importZip(
        file,
        digest,
        engine: 'waifu2x',
        preset: ComicPreset.mangaLine,
      );
      expect(
        await File(p.join(dir.path, 'scale2.0x_model.bin')).readAsBytes(),
        [3, 4],
      );
      archive.addFile(ArchiveFile.bytes('../tool.exe', [0]));
      final unsafe = ZipEncoder().encode(archive);
      await file.writeAsBytes(unsafe);
      await expectLater(
        models.importZip(
          file,
          sha256.convert(unsafe).toString(),
          engine: 'waifu2x',
          preset: ComicPreset.mangaLine,
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'a stuck CLI pauses queued processes but allows crisp in either reader',
    () async {
      final folder = Directory(p.join(temp.path, 'models-cunet'))..createSync();
      for (final ext in ['bin', 'param']) {
        File(p.join(folder.path, 'scale2.0x_model.$ext')).writeAsBytesSync([1]);
      }
      final root = Directory(p.join(temp.path, 'sr_tmp'));
      final process = _Process()
        ..refuse = true
        ..pipeError = true;
      final exe = File(p.join(temp.path, 'tool.exe'))..createSync();
      var starts = 0;
      final starting = Completer<void>();
      final releaseStart = Completer<void>();
      final other = ImageEnhancementScheduler(cache: cache, limits: normal);
      final cli = ExternalCliImageEnhancer(
        engine: 'waifu2x',
        executable: exe.path,
        models: folder.path,
        modelId: 'delayed',
        temporaryRoot: root,
        timeout: Duration.zero,
        grace: Duration.zero,
        startProcess: (exe, args) async {
          starts++;
          if (!starting.isCompleted) starting.complete();
          await releaseStart.future;
          return process;
        },
      );
      final first = scheduler.request(
        source,
        EnhancementMode.ai2x,
        ComicPreset.mangaLine,
        cli,
      );
      await starting.future;
      final queued = other.request(
        _png(14, 19),
        EnhancementMode.ai2x,
        ComicPreset.mangaLine,
        cli,
      );
      const bound = Duration(seconds: 5);
      try {
        final waiting = Stopwatch()..start();
        while (other.queuedCount == 0 && waiting.elapsed < bound) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        expect(other.queuedCount, 1);
        final pending = scheduler.request(
          _png(17, 21),
          EnhancementMode.ai2x,
          ComicPreset.mangaLine,
          cli,
        );
        releaseStart.complete();
        expect(
          (await first.result.timeout(bound)).issue,
          EnhancementIssue.timeout,
        );
        expect(
          (await queued.result.timeout(bound)).issue,
          EnhancementIssue.hung,
        );
        expect(
          (await pending.result.timeout(bound)).issue,
          EnhancementIssue.hung,
        );
        expect(other.queuedCount, 0);
        expect(other.sources.pinnedCount, 0);
        expect(scheduler.sources.pinnedCount, 0);
        for (final reader in [scheduler, other]) {
          final result = await reader
              .request(
                _png(identical(reader, scheduler) ? 11 : 13, 15),
                EnhancementMode.crisp,
                ComicPreset.mangaLine,
                const CrispImageEnhancer(),
              )
              .result
              .timeout(bound);
          expect(result.status, EnhancementStatus.ready);
          expect(process.exit.isCompleted, isFalse);
        }
        expect(process.killed, isTrue);
        expect(root.listSync(), hasLength(1));
        final next = await scheduler
            .request(source, EnhancementMode.ai2x, ComicPreset.mangaLine, cli)
            .result;
        expect(next.issue, EnhancementIssue.hung);
        expect(starts, 1);
      } finally {
        if (!releaseStart.isCompleted) releaseStart.complete();
        process.exit.complete(1);
        await ExternalCliImageEnhancer.pendingCleanup;
        other.invalidate();
      }
      expect(root.listSync(), isEmpty);
    },
  );

  test(
    'manual enablement and presets follow comic, device, global precedence',
    () {
      final previous = Map<String, dynamic>.from(appdata.toJson()['settings']);
      final settings = appdata.settings;
      addTearDown(() => settings.replaceAll(previous));
      settings.replaceAll({});
      expect(settings.getReaderSetting('book', 'source', 'srEnabled'), isFalse);
      settings.setActiveReaderSetting('book', 'source', 'srEnabled', true);
      settings.setEnabledDeviceSpecificSettings(true);
      settings.setActiveReaderSetting(
        'book',
        'source',
        'srPreset',
        'colorWebtoon',
      );
      settings.setActiveReaderSetting('book', 'source', 'srEnabled', false);
      settings.setEnabledComicSpecificSettings('book', 'source', true);
      settings.setActiveReaderSetting('book', 'source', 'srEnabled', true);
      settings.setActiveReaderSetting(
        'book',
        'source',
        'srPreset',
        'legacyScan',
      );
      expect(
        settings.getReaderSetting('book', 'source', 'srPreset'),
        'legacyScan',
      );
      expect(settings.getReaderSetting('book', 'source', 'srEnabled'), isTrue);
      expect(
        settings.getReaderSetting('other', 'source', 'srPreset'),
        'colorWebtoon',
      );
      expect(
        settings.getReaderSetting('other', 'source', 'srEnabled'),
        isFalse,
      );
      settings.setEnabledDeviceSpecificSettings(false);
      expect(
        settings.getReaderSetting('other', 'source', 'srPreset'),
        'mangaLine',
      );
      expect(settings.getReaderSetting('other', 'source', 'srEnabled'), isTrue);
    },
  );

  test('reader keys are scoped, executable, models and limit are local', () {
    Settings.validateValue('srEnabled', true);
    Settings.validateValue('srPreset', 'legacyScan');
    expect(
      () => Settings.validateValue('srPreset', 'bad'),
      throwsFormatException,
    );
    expect(() => Settings.validateValue('srEnabled', 1), throwsFormatException);
    expect(
      () => Settings.validateValue('srCacheMiB', 0),
      throwsFormatException,
    );
    expect(
      () => Settings.validateValue('srEngine', 'bad'),
      throwsFormatException,
    );
    for (final entry in <String, Object>{
      'srEngine': 'realcugan',
      'srCacheMiB': 512,
      'srWaifu2xExecutable': '',
      'srWaifu2xModels': '',
      'srRealcuganExecutable': '',
      'srRealcuganModels': '',
    }.entries) {
      Settings.validateValue(entry.key, entry.value);
      expect(appdataDefaultDisabledSyncFields, contains(entry.key));
      expect(
        () => Settings.validateValue(entry.key, false),
        throwsFormatException,
      );
    }
  });
}
