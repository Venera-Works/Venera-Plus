import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart'
    show MaterialApp, Scaffold, TextField, SizedBox;
import 'package:venera_plus/features/settings/enhancement.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/models.dart';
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
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('model-import-');
    models = EnhancementModels(Directory(p.join(temp.path, 'sr_models')));
    final original = Map<String, dynamic>.from(appdata.toJson()['settings']);
    addTearDown(() async {
      appdata.settings.replaceAll(original);
      await temp.delete(recursive: true);
    });
  });

  Future<Directory> install(Uint8List data, {String engine = 'waifu2x'}) async {
    final file = await File(p.join(temp.path, 'models.zip')).writeAsBytes(data);
    return models.importZip(
      file,
      sha256.convert(data).toString(),
      engine: engine,
      preset: ComicPreset.mangaLine,
    );
  }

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
    final changes = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EnhancementToolSettings(
            changed: changes.add,
            preset: ComicPreset.mangaLine,
            importPackage: (_, _) => pending.future,
          ),
        ),
      ),
    );
    await tester.tap(find.text('Import model ZIP'));
    await tester.pump();
    await tester.tap(find.text('Model folder (optional)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.enterText(find.byType(TextField), dir.path);
    await tester.tap(find.text('Confirm'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await runWidgetIo(tester, () async {
      await appdata.waitForQueuedDataSaves();
    });
    expect(appdata.settings['srWaifu2xModels'], dir.path);
    pending.complete(Directory(p.join(temp.path, 'late', 'models-cunet')));
    await tester.pumpAndSettle();
    expect(appdata.settings['srWaifu2xModels'], dir.path);
    expect(changes, ['srWaifu2xModels']);
    await tester.pumpWidget(const SizedBox.shrink());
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
