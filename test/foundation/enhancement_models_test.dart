import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart'
    show MaterialApp, Scaffold, TextField, SizedBox, FilledButton, Size;
import 'package:venera_plus/features/settings/enhancement.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/builtin.dart';
import 'package:venera_plus/foundation/image_enhancement/engines.dart';
import 'package:venera_plus/foundation/image_enhancement/managed_install.dart';
import 'package:venera_plus/foundation/image_enhancement/models.dart';
import 'package:venera_plus/foundation/image_enhancement/model_archive.dart';
import 'package:venera_plus/foundation/image_enhancement/quality.dart';
import 'package:venera_plus/network/app_dio.dart';

import '../widget_test_io.dart';

Uint8List _zip(Iterable<String> names, {int folders = 0}) {
  final archive = Archive();
  for (var i = 0; i < folders; i++) {
    archive.addFile(ArchiveFile.directory('folder$i/'));
  }
  for (final name in names) {
    archive.addFile(ArchiveFile.bytes(name, [1, 2, 3]));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.body);
  final ResponseBody body;
  final aborted = Completer<void>();
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    unawaited(cancelFuture!.then((_) => aborted.complete()));
    return body;
  }

  @override
  void close({bool force = false}) {}
}

class _LockedStage extends Fake implements Directory {
  _LockedStage(this.inner);
  final Directory inner;
  bool attempted = false;
  @override
  String get path => inner.path;
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    attempted = true;
    throw FileSystemException('busy', path);
  }
}

class _CleanupRoot extends Fake implements Directory {
  _CleanupRoot(this.inner);
  final Directory inner;
  late _LockedStage stage;
  @override
  String get path => inner.path;
  @override
  Future<Directory> create({bool recursive = false}) =>
      inner.create(recursive: recursive);
  @override
  Future<Directory> createTemp([String? prefix]) async =>
      stage = _LockedStage(await inner.createTemp(prefix));
}

class _FirstWrite extends Fake implements RandomAccessFile {
  _FirstWrite(this.file, this.written);
  final RandomAccessFile file;
  final Completer<void> written;

  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) async {
    await file.writeFrom(buffer, start, end);
    await file.flush();
    if (!written.isCompleted) written.complete();
    return this;
  }

  @override
  Future<void> close() => file.close();
}

class _Done extends Fake implements Process {
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  Future<int> get exitCode => Future.value(0);
}

void main() {
  late Directory temp;
  late EnhancementModels models;
  // The production setup service captures App.dataPath once. Pin that one
  // singleton to a suite-owned sandbox even if tests are run in random order.
  late Directory setupSandbox;
  setUpAll(() async {
    setupSandbox = await Directory.systemTemp.createTemp('waifu-setup-');
    App.dataPath = setupSandbox.path;
    expect(
      EnhancementModels.local.root.path,
      p.join(setupSandbox.path, 'sr_models'),
    );
  });
  tearDownAll(() async {
    await setupSandbox.delete(recursive: true);
  });
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('model-import-');
    models = EnhancementModels(Directory(p.join(temp.path, 'sr_models')));
    final original = Map<String, dynamic>.from(appdata.toJson()['settings']);
    addTearDown(() async {
      appdata.settings.replaceAll(original);
      await temp.delete(recursive: true);
    });
  });

  void Function() downloadAction(WidgetTester tester) {
    final download = find.ancestor(
      of: find.text('Download and set up waifu2x'),
      matching: find.byWidgetPredicate((w) => w is FilledButton),
    );
    expect(download, findsOneWidget);
    return tester.widget<FilledButton>(download).onPressed!;
  }

  Future<Directory> install(Uint8List data, {String engine = 'waifu2x'}) async {
    final file = await File(p.join(temp.path, 'models.zip')).writeAsBytes(data);
    return models.importZip(
      file,
      sha256.convert(data).toString(),
      engine: engine,
      preset: ComicPreset.mangaLine,
    );
  }

  // This is the actual upstream directory layout, not a replacement trust
  // manifest. Synthetic entries must never be accepted as executable code.
  const rootName = 'waifu2x-ncnn-vulkan-20250915-windows';
  final weights = [
    for (final stem in [
      'scale2.0x_model',
      'noise0_scale2.0x_model',
      'noise1_scale2.0x_model',
    ])
      for (final ext in ['param', 'bin']) '$rootName/models-cunet/$stem.$ext',
  ];
  final releaseNames = [
    '$rootName/waifu2x-ncnn-vulkan.exe',
    '$rootName/vcomp140.dll',
    '$rootName/LICENSE',
    ...weights,
  ];
  final uri = Uri.https(
    'github.com',
    '/nihui/waifu2x-ncnn-vulkan/releases/download/20250915/$rootName.zip',
  );

  test('按设备能力选择引擎，切换内置模型不读取或改写 CLI 文件', () async {
    final settings = appdata.settings;
    settings.replaceAll({});
    expect(settings['srEnabled'], isFalse);
    expect(SrEngines.selected, 'anime4k');
    settings['srWaifu2xExecutable'] = 'manual.exe';
    expect(settings['srEngine'], 'anime4k');
    for (final engine in ['waifu2x', 'realcugan']) {
      settings['srEngine'] = engine;
      expect(SrEngines.effective(engine, cliSupported: true), engine);
      expect(SrEngines.effective(engine, cliSupported: false), 'anime4k');
      expect(settings['srEngine'], engine);
    }
    for (final engine in SrEngines.builtIn) {
      settings['srEngine'] = engine;
      expect(SrEngines.effective(engine, cliSupported: true), engine);
      expect(SrEngines.effective(engine, cliSupported: false), engine);
      final backend = await SrEngines.resolve(
        ComicPreset.legacyScan,
        sharpness: 45,
      );
      expect(backend, isA<BuiltInImageEnhancer>());
      expect(backend.engine, engine);
      expect((backend as BuiltInImageEnhancer).sharpness, 45);
      expect(
        () => EnhancementModels.executableKey(engine),
        throwsA(EnhancementIssue.unsupported),
      );
      expect(
        () => EnhancementModels.modelsKey(engine),
        throwsA(EnhancementIssue.unsupported),
      );
    }
    expect(settings['srWaifu2xExecutable'], 'manual.exe');
    expect(() => settings['srEngine'] = 'unknown', throwsFormatException);
    expect(models.root.existsSync(), isFalse);
  });

  testWidgets('窄屏可从外部工具切换内置模型，关闭自动增强与手动路径保持不变', (tester) async {
    tester.view.physicalSize = const Size(320, 440);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    App.dataPath = temp.path;
    App.cachePath = temp.path;
    appdata.settings['language'] = 'en-US';
    appdata.settings['srEnabled'] = false;
    appdata.settings['srEngine'] = 'realcugan';
    appdata.settings['srRealcuganModels'] = 'user-models';
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: BuiltInModelPicker())),
    );
    final target = find.text('ACNet F8B8');
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(target));
    await runWidgetIo(tester, () async {
      await appdata.waitForQueuedDataSaves();
    });
    await tester.pumpAndSettle();
    expect(SrEngines.selected, 'acnet8');
    expect(appdata.settings['srEnabled'], isFalse);
    expect(appdata.settings['srRealcuganModels'], 'user-models');
    final saved = jsonDecode(
      File(p.join(temp.path, 'appdata.json')).readAsStringSync(),
    );
    expect(saved['settings']['srEngine'], 'acnet8');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('Linux 和 Windows 官方包分别固定文件、权限相关依赖和下载范围', () {
    for (final release in ModelRelease.values) {
      final files = release.files;
      expect(files, contains(release.executable));
      expect(files.contains('vcomp140.dll'), release.windows);
      expect(release.executable.endsWith('.exe'), release.windows);
      expect(files, contains('LICENSE'));
      if (release.engine == 'waifu2x') {
        for (final family in modelFamilies['waifu2x']!) {
          expect(
            files.where((file) => file.startsWith('$family/')),
            hasLength(6),
          );
        }
      }
      expect(release.uri.pathSegments.last, '${release.package}.zip');
      expect(release.uri.scheme, 'https');
      expect(release.digest, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(release.length, inInclusiveRange(1, modelPackageLimit));
      expect(
        () => ModelArchive.official(_zip(files), release),
        throwsFormatException,
      );
    }
    expect(
      ModelRelease.waifuLinux.package,
      'waifu2x-ncnn-vulkan-20250915-linux',
    );
    expect(
      ModelRelease.realcuganLinux.package,
      'realcugan-ncnn-vulkan-20220728-ubuntu',
    );
    expect(ModelRelease.values.map((r) => r.digest).toSet(), hasLength(4));
  });

  test('UpConv 与 Real-CUGAN 分别记忆模型族，手动选择优先，受管回执须完整', () async {
    const engine = 'waifu2x';
    const name = 'waifu2x-20250915-local';
    const photo = 'models-upconv_7_photo';
    final dir = Directory(p.join(models.root.path, name))
      ..createSync(recursive: true);
    final exe = File(p.join(dir.path, ModelRelease.waifuWindows.executable));
    for (final path in ModelRelease.waifuWindows.files) {
      final file = File(p.joinAll([dir.path, ...path.split('/')]));
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync([1, 2, 3]);
    }
    ManagedInstall.record(dir, name, ModelRelease.waifuWindows);
    final settings = appdata.settings;
    settings['srWaifu2xExecutable'] = exe.path;
    settings['srWaifu2xModels'] = '';
    settings['srQuality'] = 'custom';
    settings['srPreset'] = 'mangaLine';
    settings['srEngine'] = engine;
    settings['srModelFamily'] = 'models-pro';
    settings['srWaifu2xFamily'] = photo;
    SrQuality quality() => SrQuality.fromSettings((key) => settings[key]);
    Future<ExternalCliImageEnhancer> resolve() =>
        models.resolve(ComicPreset.mangaLine, family: quality().family);
    expect(p.basename((await resolve()).models), photo);
    settings['srEngine'] = 'realcugan';
    expect(quality().family, 'models-pro');
    settings['srEngine'] = engine;
    expect(quality().family, photo);
    expect(
      () => settings['srWaifu2xFamily'] = 'models-pro',
      throwsFormatException,
    );
    expect(ManagedInstall.open(models.root, exe, engine)!.intact(), isTrue);
    settings['srWaifu2xFamily'] = 'auto';
    expect(p.basename((await resolve()).models), 'models-cunet');
    final manual = await install(
      _zip(['$photo/scale2.0x_model.param', '$photo/scale2.0x_model.bin']),
    );
    settings['srWaifu2xModels'] = manual.path;
    expect(quality().family, isNull);
    expect((await resolve()).models, manual.path);
    final marker = File(p.join(dir.path, '.venera-install.json'));
    final data = jsonDecode(marker.readAsStringSync()) as Map;
    (data['files'] as Map).remove('$photo/scale2.0x_model.bin');
    marker.writeAsStringSync(jsonEncode(data));
    expect(ManagedInstall.open(models.root, exe, engine), isNull);
    await expectLater(resolve(), throwsA(EnhancementIssue.missingModel));
  });

  // 仅使用本地原始发行包，不请求网络、不执行工具。与 Windows 的既有夹具共享同一下载。
  const official = String.fromEnvironment('SR_OFFICIAL_PACKAGES');
  test(
    '两平台真实官方归档均可按清单提取、检查权重并验证安装回执',
    () {
      models.root.createSync(recursive: true);
      for (final release in ModelRelease.values) {
        final bytes = File(
          p.join(official, '${release.package}.zip'),
        ).readAsBytesSync();
        final archive = ModelArchive.official(bytes, release);
        final name = '${release.engine}-${release.version}-${release.platform}';
        final dir = Directory(p.join(models.root.path, name));
        archive.extract(dir);
        final exe = File(p.join(dir.path, release.executable));
        expect(exe.lengthSync(), greaterThan(0));
        for (final family in modelFamilies[release.engine]!) {
          final presets = release.engine == 'waifu2x'
              ? ComicPreset.values
              : realcuganPresets[family]!;
          for (final preset in presets) {
            checkWeights(release.engine, p.join(dir.path, family), preset);
          }
        }
        ManagedInstall.record(dir, name, release);
        final receipt = ManagedInstall.open(models.root, exe, release.engine)!;
        expect(receipt.intact(), isTrue);
        expect(receipt.hashes.keys, unorderedEquals(release.files));
        exe.writeAsBytesSync([0, 1, 2]);
        expect(receipt.intact(), isFalse);
      }
    },
    skip: official.isEmpty ? '通过 SR_OFFICIAL_PACKAGES 指定官方 ZIP 目录' : false,
  );

  test(
    'Windows release layout supports every preset, offline ZIP cannot install tools',
    () async {
      expect(ModelRelease.waifuWindows.package, rootName);
      expect(ModelRelease.waifuWindows.executable, 'waifu2x-ncnn-vulkan.exe');
      expect(ModelRelease.waifuWindows.length, 35497352);
      expect(
        ModelRelease.waifuWindows.digest,
        '7425be94b94e4c8f37a1e433ac0e0100c43790e2c37418f4b65d8235adfbdc87',
      );
      final folder = await install(_zip(weights));
      expect(p.basename(folder.path), 'models-cunet');
      for (final preset in ComicPreset.values) {
        expect(checkWeights('waifu2x', folder.path, preset), preset.noise);
      }
      final existing = models.root.listSync().single.path;
      for (final names in [
        releaseNames,
        [...weights, '$rootName/../escape.bin'],
        [...weights, '$rootName/models-cunet/../../waifu2x-ncnn-vulkan.exe'],
        [...weights, '$rootName/models-cunet/vcomp140.dll'],
      ]) {
        await expectLater(
          install(_zip(names)),
          throwsA(anyOf(isA<FormatException>(), EnhancementIssue.family)),
        );
        expect(models.root.listSync().single.path, existing);
      }
      expect(
        temp
            .listSync(recursive: true)
            .whereType<File>()
            .any(
              (file) =>
                  ['.dll', '.exe'].contains(p.extension(file.path)) ||
                  p.basename(file.path) == 'escape.bin',
            ),
        isFalse,
      );
    },
  );

  test(
    'correct names and length cannot substitute for the pinned release digest',
    () async {
      final layout = _zip(releaseNames);
      final bytes = Uint8List(ModelRelease.waifuWindows.length)
        ..setAll(0, layout);
      expect(
        () => ModelArchive.official(bytes, ModelRelease.waifuWindows),
        throwsFormatException,
      );
      final adapter = _Adapter(ResponseBody(Stream.value(layout), 200));
      final client = Dio()..httpClientAdapter = adapter;
      addTearDown(() => client.close(force: true));
      await expectLater(
        models.download(
          uri,
          ModelRelease.waifuWindows.digest,
          CancelToken(),
          client: client,
          maxBytes: ModelRelease.waifuWindows.length,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'reason',
            contains('SHA-256'),
          ),
        ),
      );
      expect(models.root.listSync(), isEmpty);
    },
  );

  // A successful production parse necessarily needs the byte-exact official
  // asset. Opt in with a local fixture, never download or extract executables.
  const archivePath = String.fromEnvironment('WAIFU2X_WINDOWS_ZIP');
  test(
    'authenticated Windows release contains the entire executable allowlist',
    () {
      final bytes = File(archivePath).readAsBytesSync();
      final release = ModelArchive.official(bytes, ModelRelease.waifuWindows);
      expect(release.family, 'models-cunet');
      expect(models.root.existsSync(), isFalse);
    },
    skip: archivePath.isEmpty
        ? 'Provide the unmodified official ZIP via WAIFU2X_WINDOWS_ZIP'
        : false,
  );

  test(
    'cancel the pinned transfer after the first chunk and remove the partial archive',
    () async {
      final opened = Completer<void>();
      final stopped = Completer<void>();
      final stream = StreamController<Uint8List>(
        onCancel: () => stopped.complete(),
      );
      final adapter = _Adapter(ResponseBody(stream.stream, 200));
      final client = Dio()..httpClientAdapter = adapter;
      addTearDown(() => client.close(force: true));
      final token = CancelToken();
      // Leave the stream open after one chunk and wait for actual disk I/O.
      stream.onListen = () => stream.add(_zip(releaseNames));
      final download = models.download(
        uri,
        ModelRelease.waifuWindows.digest,
        token,
        client: client,
        maxBytes: ModelRelease.waifuWindows.length,
        openPart: (file) async =>
            _FirstWrite(await file.open(mode: FileMode.write), opened),
      );
      final rejection = expectLater(download, throwsA(isA<DioException>()));
      try {
        await opened.future.timeout(const Duration(seconds: 5));
        expect(
          models.root
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.endsWith('.part') && f.lengthSync() > 0),
          hasLength(1),
        );
      } finally {
        token.cancel();
        await rejection;
        await adapter.aborted.future.timeout(const Duration(seconds: 5));
        await stopped.future.timeout(const Duration(seconds: 5));
        await stream.close();
      }
      expect(models.root.listSync(), isEmpty);
    },
  );

  testWidgets(
    'manual tool selection revokes a pending Windows setup before transport',
    (tester) async {
      App.dataPath = temp.path;
      App.cachePath = temp.path;
      appdata.settings['language'] = 'en-US';
      appdata.settings['srEngine'] = 'waifu2x';
      appdata.settings['srWaifu2xExecutable'] = '';
      appdata.settings['srWaifu2xModels'] = '';
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: WaifuSetup())),
      );
      final start = downloadAction(tester);
      final manual = p.join(temp.path, 'manual', 'waifu2x-ncnn-vulkan.exe');
      final folder = p.join(temp.path, 'manual', 'models-cunet');
      final root = EnhancementModels.local.root;
      expect(root.path, p.join(setupSandbox.path, 'sr_models'));
      var reachedTransfer = false;
      await runWidgetIo(tester, () async {
        final outer = Zone.current;
        // Keep the transfer guard active until the real handler has unwound.
        await IOOverrides.runZoned(
          () async {
            final pending = Future<void>.sync(start);
            appdata.settings['srWaifu2xExecutable'] = manual;
            appdata.settings['srWaifu2xModels'] = folder;
            await pending;
          },
          createFile: (path) {
            if (path.endsWith('.part')) {
              reachedTransfer = true;
              throw StateError('Real setup transport is forbidden');
            }
            return outer.run(() => File(path));
          },
        );
      });
      await tester.pump();
      expect(reachedTransfer, isFalse);
      expect(appdata.settings['srWaifu2xExecutable'], manual);
      expect(appdata.settings['srWaifu2xModels'], folder);
      expect(root.listSync(), isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !ExternalCliImageEnhancer.supported,
  );

  test(
    'cleanup failure after verified publication does not report a failed transfer',
    () async {
      final payload = _zip(weights);
      final digest = sha256.convert(payload).toString();
      final root = _CleanupRoot(models.root);
      final dio = Dio()
        ..httpClientAdapter = _Adapter(
          ResponseBody(Stream.value(payload), 200),
        );
      addTearDown(() => dio.close(force: true));
      final verified = await EnhancementModels(root).download(
        Uri.https('example.invalid', '/fixture.zip'),
        digest,
        CancelToken(),
        client: dio,
      );
      expect(root.stage.attempted, isTrue);
      expect(verified.path, p.join(root.path, '$digest.zip'));
      expect(verified.readAsBytesSync(), orderedEquals(payload));
      expect(root.stage.inner.listSync(), isEmpty);
    },
  );

  testWidgets('切换 AI 引擎后，旧下载即使完成也不能写入新引擎配置', (tester) async {
    App.dataPath = temp.path;
    App.cachePath = temp.path;
    appdata.settings['language'] = 'en-US';
    appdata.settings['srEngine'] = 'waifu2x';
    appdata.settings['srWaifu2xExecutable'] = '';
    appdata.settings['srWaifu2xModels'] = '';
    appdata.settings['srRealcuganExecutable'] = '';
    appdata.settings['srRealcuganModels'] = '';
    late CancelToken cancellation;
    late Completer<File> release;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WaifuSetup.withCompletion((token) {
            cancellation = token;
            return release.future;
          }),
        ),
      ),
    );
    final start = downloadAction(tester);
    final before = appdata.dataWriteGeneration;
    await runWidgetIo(tester, () async {
      release = Completer<File>();
      final pending = Future<void>.sync(start);
      appdata.settings['srEngine'] = 'realcugan';
      release.complete(
        File(p.join(temp.path, ModelRelease.waifuWindows.executable)),
      );
      await pending;
    });
    await tester.pump();
    expect(cancellation.isCancelled, isTrue);
    expect(appdata.settings['srEngine'], 'realcugan');
    expect(appdata.settings['srWaifu2xExecutable'], isEmpty);
    expect(appdata.settings['srRealcuganExecutable'], isEmpty);
    expect(appdata.settings['srRealcuganModels'], isEmpty);
    expect(appdata.dataWriteGeneration, before);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !ExternalCliImageEnhancer.supported);

  for (final outcome in [
    'manual',
    'primary failure',
    'queued snapshot during primary failure',
    'projection failure',
    'published',
  ]) {
    testWidgets(
      'Windows setup preserves selected and durable paths: $outcome',
      (tester) async {
        App.dataPath = temp.path;
        App.cachePath = temp.path;
        appdata.settings['language'] = 'en-US';
        appdata.settings['srEngine'] = 'waifu2x';
        appdata.settings['srWaifu2xExecutable'] = '';
        appdata.settings['srWaifu2xModels'] = '';
        final primary = File(p.join(temp.path, 'appdata.json'));
        final projection = File(p.join(temp.path, 'syncdata.json'));
        final published = Directory(p.join(temp.path, 'published'))
          ..createSync();
        final exe = File(
          p.join(published.path, ModelRelease.waifuWindows.executable),
        )..writeAsStringSync('fixture');
        final manual = Directory(p.join(published.path, 'models-cunet'))
          ..createSync();
        final sentinel = File(p.join(manual.path, 'owned.txt'))
          ..writeAsStringSync('keep');
        late Completer<File> done;
        late CancelToken cancellation;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WaifuSetup.withCompletion((token) {
                cancellation = token;
                return done.future;
              }),
            ),
          ),
        );
        final start = downloadAction(tester);
        final before = appdata.dataWriteGeneration;
        if (outcome == 'primary failure') {
          Directory(primary.path).createSync();
        } else if (outcome == 'projection failure') {
          Directory(projection.path).createSync();
        }
        final queuedFailure =
            outcome == 'queued snapshot during primary failure';
        bool? saved;
        Future<void>? overlapping;
        // The handler's zone owns saveData's persistent queue tail. Move the
        // invocation and the completion gate together, not just the final await.
        await runWidgetIo(tester, () async {
          done = Completer<File>();
          final outer = Zone.current;
          final pending = IOOverrides.runZoned(
            () => Future<void>.sync(start),
            createFile: (path) {
              if (queuedFailure &&
                  overlapping == null &&
                  p.equals(path, '${primary.path}.tmp')) {
                // Capture a second, still tentative snapshot while only the
                // first write fails. The correction must preserve this edit.
                appdata.settings['srPreset'] = 'legacyScan';
                overlapping = appdata.saveData(false);
                throw FileSystemException('first primary write failed', path);
              }
              return outer.run(() => File(path));
            },
          );
          try {
            if (outcome == 'manual') {
              appdata.settings['srWaifu2xModels'] = manual.path;
            }
          } finally {
            done.complete(exe);
            await pending;
          }
          await overlapping;
          if (outcome != 'manual') {
            saved = await appdata.waitForQueuedDataSaves();
          }
        });
        expect(
          appdata.dataWriteGeneration,
          before +
              (outcome == 'manual'
                  ? 0
                  : queuedFailure
                  ? 3
                  : 1),
        );
        if (outcome == 'manual') {
          expect(cancellation.isCancelled, isTrue);
        } else {
          expect(saved, outcome == 'published' || queuedFailure);
        }
        await tester.pump();
        expect(find.text('Cancel download'), findsNothing);
        if (outcome == 'manual') {
          expect(appdata.settings['srWaifu2xModels'], manual.path);
          expect(appdata.settings['srWaifu2xExecutable'], '');
          expect(primary.existsSync(), isFalse);
        } else if (queuedFailure) {
          expect(overlapping, isNotNull);
          expect(appdata.settings['srWaifu2xExecutable'], '');
          expect(appdata.settings['srPreset'], 'legacyScan');
          final persisted = jsonDecode(primary.readAsStringSync())['settings'];
          expect(persisted['srWaifu2xExecutable'] ?? '', '');
          expect(persisted['srPreset'], 'legacyScan');
          final backup = jsonDecode(
            File('${primary.path}.bak').readAsStringSync(),
          );
          expect(backup['settings']['srWaifu2xExecutable'], exe.path);
        } else if (outcome == 'primary failure') {
          expect(appdata.settings['srWaifu2xExecutable'], '');
          expect(primary.existsSync(), isFalse);
        } else {
          expect(appdata.settings['srWaifu2xExecutable'], exe.path);
          final persisted = jsonDecode(primary.readAsStringSync());
          expect(persisted['settings']['srWaifu2xExecutable'], exe.path);
          if (outcome == 'projection failure') {
            expect(projection.existsSync(), isFalse);
          }
        }
        expect(sentinel.readAsStringSync(), 'keep');
        expect(exe.existsSync(), isTrue);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      skip: !ExternalCliImageEnhancer.supported,
    );
  }

  test(
    'same-path repair and same-size executable or weight changes invalidate a resolved backend',
    () async {
      final folder = Directory(p.join(temp.path, 'models-cunet'))..createSync();
      final program = File(p.join(temp.path, 'tool.exe'))
        ..writeAsBytesSync([0, 1]);
      appdata.settings['srEngine'] = 'waifu2x';
      appdata.settings['srWaifu2xExecutable'] = program.path;
      appdata.settings['srWaifu2xModels'] = folder.path;
      final weight = File(p.join(folder.path, 'scale2.0x_model.bin'))
        ..writeAsBytesSync([0, 2]);
      await expectLater(
        models.resolve(ComicPreset.mangaLine),
        throwsA(EnhancementIssue.missingModel),
      );
      File(p.join(folder.path, 'scale2.0x_model.param')).writeAsBytesSync([3]);
      var resolved = await models.resolve(ComicPreset.mangaLine);
      for (final changed in [weight, program]) {
        await resolved.verifyIdentity();
        final stamp = changed.lastModifiedSync();
        changed.writeAsBytesSync([4, 5]);
        changed.setLastModifiedSync(stamp);
        await expectLater(
          resolved.verifyIdentity(),
          throwsA(EnhancementIssue.missingModel),
        );
        final replacement = await models.resolve(ComicPreset.mangaLine);
        expect(replacement.modelId, isNot(resolved.modelId));
        resolved = replacement;
      }
    },
  );

  testWidgets('manual folder selection wins over a delayed model import', (
    tester,
  ) async {
    App.dataPath = temp.path;
    App.cachePath = temp.path;
    appdata.settings['language'] = 'en-US';
    appdata.settings['srEngine'] = 'waifu2x';
    appdata.settings['srWaifu2xExecutable'] = 'tool.exe';
    appdata.settings['srWaifu2xModels'] = 'previous';
    final dir = Directory(p.join(temp.path, 'manual', 'models-cunet'))
      ..createSync(recursive: true);
    for (final ext in ['bin', 'param']) {
      File(p.join(dir.path, 'scale2.0x_model.$ext')).writeAsBytesSync([1]);
    }
    final pending = Completer<Directory?>();
    final edited = Completer<void>();
    final changes = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EnhancementToolSettings(
            changed: (key) {
              changes.add(key);
              if (!edited.isCompleted) edited.complete();
            },
            preset: ComicPreset.mangaLine,
            importPackage: (_, _) => pending.future,
          ),
        ),
      ),
    );
    await tester.tap(find.text('Import model ZIP'));
    await tester.pump();
    // _edit awaits the dialog before enqueuing the save. Enter its real
    // async zone on the opening tap, including when this test runs first.
    final before = appdata.dataWriteGeneration;
    await tester.runAsync(
      () => tester.tap(find.text('Model folder (optional)')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.enterText(find.byType(TextField), dir.path);
    await tester.tap(find.text('Confirm'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    late bool saved;
    await runWidgetIo(tester, () async {
      await edited.future;
      saved = await appdata.waitForQueuedDataSaves();
    });
    expect(appdata.dataWriteGeneration, before + 1);
    expect(saved, isTrue);
    expect(appdata.settings['srWaifu2xModels'], dir.path);
    pending.complete(Directory(p.join(temp.path, 'late', 'models-cunet')));
    await tester.pumpAndSettle();
    expect(appdata.settings['srWaifu2xModels'], dir.path);
    expect(changes, ['srWaifu2xModels']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('同批解析合并读取，校验只跟随实际权重和运行依赖变化', () async {
    final folder = Directory(p.join(temp.path, 'models-cunet'))..createSync();
    final exe = File(p.join(temp.path, 'tool.exe'))..writeAsBytesSync([1]);
    final dll = File(p.join(temp.path, 'vcomp140.dll'))..writeAsBytesSync([2]);
    appdata.settings['srEngine'] = 'waifu2x';
    appdata.settings['srWaifu2xExecutable'] = exe.path;
    appdata.settings['srWaifu2xModels'] = folder.path;
    final weights = Uint8List((64 << 10) + 1)..last = 3;
    for (final stem in ['scale2.0x_model', 'noise0_scale2.0x_model']) {
      File(p.join(folder.path, '$stem.param')).writeAsBytesSync([4]);
      File(p.join(folder.path, '$stem.bin')).writeAsBytesSync(weights);
    }

    final line = models.resolve(ComicPreset.mangaLine);
    final same = models.resolve(ComicPreset.mangaLine);
    final color = models.resolve(ComicPreset.colorWebtoon);
    final sharper = models.resolve(ComicPreset.mangaLine, sharpness: 60);
    expect(identical(line, same), isTrue);
    final first = await line;
    final second = await color;
    expect(second.modelId, isNot(first.modelId));
    expect((await sharper).modelId, isNot(first.modelId));

    final changed = File(p.join(folder.path, 'noise0_scale2.0x_model.bin'));
    final stamp = changed.lastModifiedSync();
    changed.writeAsBytesSync(weights..last = 5);
    changed.setLastModifiedSync(stamp);
    await first.verifyIdentity();
    await expectLater(
      second.verifyIdentity(),
      throwsA(EnhancementIssue.missingModel),
    );
    expect(
      (await models.resolve(ComicPreset.mangaLine)).modelId,
      first.modelId,
    );
    expect(
      (await models.resolve(ComicPreset.colorWebtoon)).modelId,
      isNot(second.modelId),
    );

    final runtimeStamp = dll.lastModifiedSync();
    dll.writeAsBytesSync([6]);
    dll.setLastModifiedSync(runtimeStamp);
    await expectLater(
      first.verifyIdentity(),
      throwsA(EnhancementIssue.missingModel),
    );
    final rebound = await models.resolve(ComicPreset.mangaLine);
    expect(rebound.modelId, isNot(first.modelId));
    await rebound.verifyIdentity();
  });

  test(
    'Windows fingerprints case-insensitive weight extensions',
    () async {
      final folder = Directory(p.join(temp.path, 'models-cunet'))..createSync();
      final exe = File(p.join(temp.path, 'tool.exe'))..createSync();
      appdata.settings['srEngine'] = 'waifu2x';
      appdata.settings['srWaifu2xExecutable'] = exe.path;
      appdata.settings['srWaifu2xModels'] = folder.path;
      final weights = [
        for (final ext in ['BIN', 'PaRaM'])
          File(p.join(folder.path, 'scale2.0x_model.$ext'))
            ..writeAsBytesSync([1, 2]),
      ];
      var previous = await models.resolve(ComicPreset.mangaLine);
      for (final file in weights) {
        final time = file.lastModifiedSync();
        file.writeAsBytesSync([3, 4]);
        file.setLastModifiedSync(time);
        final next = await models.resolve(ComicPreset.mangaLine);
        expect(next.modelId, isNot(previous.modelId));
        previous = next;
      }
    },
    skip: !Platform.isWindows,
  );

  for (final entry in modelFamilies.entries) {
    for (final family in entry.value) {
      test(
        'ZIP to CLI preserves $family, checks presets and fingerprints replacements',
        () async {
          final engine = entry.key;
          final supported = engine == 'waifu2x'
              ? [
                  ('scale2.0x_model', -1),
                  ('noise0_scale2.0x_model', 0),
                  ('noise1_scale2.0x_model', 1),
                ]
              : [
                  if (family != 'models-nose') ('up2x-conservative', -1),
                  ('up2x-no-denoise', 0),
                  if (family == 'models-se') ('up2x-denoise1x', 1),
                ];
          final zip = _zip([
            for (final spec in supported)
              for (final ext in ['param', 'bin'])
                'wrapper/$family/${spec.$1}.$ext',
          ]);
          final dir = await install(zip, engine: engine);
          expect(
            dir.path,
            p.join(models.root.path, sha256.convert(zip).toString(), family),
          );
          final exe = File(p.join(temp.path, '$engine-ncnn-vulkan.exe'))
            ..createSync();
          appdata.settings['srEngine'] = engine;
          appdata.settings[EnhancementModels.executableKey(engine)] = exe.path;
          appdata.settings[EnhancementModels.modelsKey(engine)] = dir.path;
          final input = img.encodePng(img.Image(width: 3, height: 4));
          for (final preset in ComicPreset.values) {
            if (preset.index >= supported.length) {
              await expectLater(
                models.resolve(preset),
                throwsA(EnhancementIssue.preset),
              );
              continue;
            }
            final resolved = await models.resolve(preset);
            var started = false;
            final cli = ExternalCliImageEnhancer(
              engine: resolved.engine,
              executable: resolved.executable,
              models: resolved.models,
              modelId: resolved.modelId,
              temporaryRoot: Directory(p.join(temp.path, 'tmp')),
              startProcess: (file, args) async {
                started = true;
                expect(args.sublist(4), [
                  '-s',
                  '2',
                  '-n',
                  '${supported[preset.index].$2}',
                  '-m',
                  dir.path,
                ]);
                await File(args[3]).writeAsBytes(input);
                return _Done();
              },
            );
            await cli.enhance(input, preset, EnhancementCancellation());
            expect(started, isTrue);
          }
          final initial = await models.resolve(ComicPreset.mangaLine);
          final bin = File(p.join(dir.path, '${supported.first.$1}.bin'));
          final stamp = bin.lastModifiedSync();
          bin.writeAsBytesSync([4, 5, 6]);
          bin.setLastModifiedSync(stamp);
          expect(
            (await models.resolve(ComicPreset.mangaLine)).modelId,
            isNot(initial.modelId),
          );
          bin.deleteSync();
          await expectLater(
            models.resolve(ComicPreset.mangaLine),
            throwsA(EnhancementIssue.missingModel),
          );
        },
      );
    }
  }

  test(
    'raw ZIP headers reject duplicates, unsafe paths, links, sizes and ambiguous families',
    () async {
      const names = [
        'models-cunet/scale2.0x_model.bin',
        'models-cunet/scale2.0x_model.param',
      ];
      final zip = _zip(names);
      final buffer = ByteData.sublistView(zip);
      final central = buffer.getUint32(zip.length - 6, Endian.little);
      Uint8List edit(int offset, int value) {
        final copy = Uint8List.fromList(zip);
        ByteData.sublistView(
          copy,
        ).setUint32(central + offset, value, Endian.little);
        return copy;
      }

      final duplicate = _zip([...names, 'models-cunet/scale2.0y_model.bin']);
      final needle = 'scale2.0y_model.bin'.codeUnits;
      for (var i = 0; i <= duplicate.length - needle.length; i++) {
        if (duplicate[i] == needle.first &&
            String.fromCharCodes(duplicate, i, i + needle.length) ==
                'scale2.0y_model.bin') {
          duplicate[i + 8] = 'x'.codeUnitAt(0);
        }
      }
      for (final bytes in [
        _zip(names, folders: 255),
        duplicate,
        edit(38, 0xa1ff0000),
        edit(38, 0x20000000),
        edit(24, 256 << 20),
        edit(24, 1),
        for (final prefix in ['C:/', '../', '/', 'a/../', 'bad\u0001/'])
          _zip(names.map((s) => '$prefix$s')),
        _zip([...names, 'models-upconv_7_photo/a.bin']),
        _zip(['models-se/up2x-conservative.bin']),
        _zip(['flat.param', 'flat.bin']),
      ]) {
        await expectLater(
          install(bytes),
          throwsA(anyOf(isA<FormatException>(), EnhancementIssue.family)),
        );
        if (models.root.existsSync()) expect(models.root.listSync(), isEmpty);
      }
    },
  );

  for (final failure in [
    'oversize stream',
    'header',
    'partial',
    'cancel',
    'disk',
  ]) {
    test(
      'download rejects $failure and releases the body and staging files',
      () async {
        final token = CancelToken();
        var canceled = false;
        final stream = StreamController<Uint8List>(
          onCancel: () {
            canceled = true;
          },
        );
        final code = failure == 'partial' ? 206 : 200;
        final adapter = _Adapter(
          ResponseBody(
            stream.stream,
            code,
            headers: failure == 'header'
                ? {
                    'content-length': ['500'],
                  }
                : null,
          ),
        );
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close());
        stream.onListen = () {
          stream.add(Uint8List(4));
          if (failure == 'oversize stream') stream.add(Uint8List(5));
          if (failure == 'cancel') scheduleMicrotask(token.cancel);
        };
        final future = models.download(
          Uri.https(InternetAddress.loopbackIPv4.address, '/test.zip'),
          sha256.convert([1]).toString(),
          token,
          client: dio,
          maxBytes: 8,
          openPart: failure == 'disk'
              ? (_) => throw const FileSystemException('disk')
              : null,
        );
        await expectLater(
          future,
          throwsA(
            anyOf(
              isA<FormatException>(),
              isA<DioException>(),
              isA<FileSystemException>(),
            ),
          ),
        );
        await adapter.aborted.future.timeout(const Duration(seconds: 2));
        expect(token.isCancelled, failure == 'cancel');
        expect(canceled, isTrue);
        expect(models.root.listSync(), isEmpty);
        await stream.close();
      },
    );
  }
}
