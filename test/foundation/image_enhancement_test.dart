import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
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
import 'package:venera_plus/foundation/image_enhancement/cache.dart';
import 'package:venera_plus/foundation/image_enhancement/models.dart';
import 'package:venera_plus/foundation/image_enhancement/scheduler.dart';
import 'package:venera_plus/network/app_dio.dart';
import 'package:venera_plus/network/images.dart'
    show ComicImageLoadTarget, ComicImageTargetFit;

Uint8List _png(int width, int height) =>
    img.encodePng(img.Image(width: width, height: height));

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
