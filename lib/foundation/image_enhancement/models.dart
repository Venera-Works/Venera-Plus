import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/network/app_dio.dart';

import 'backend.dart';
import 'managed_install.dart';
import 'model_archive.dart';

typedef _ModelSelection = ({
  String base,
  String engine,
  String exe,
  String models,
  ComicPreset preset,
  String? family,
});

typedef _ResolvedFiles = ({String executable, String models, String identity});

class EnhancementModels {
  EnhancementModels(this.root);
  static final local = EnhancementModels(
    Directory(p.join(App.dataPath, 'sr_models')),
  );
  final Directory root;

  static String _digest(String value) {
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(value)) {
      throw const FormatException('Invalid SHA-256');
    }
    return value.toLowerCase();
  }

  Future<File> download(
    Uri uri,
    String expected,
    CancelToken token, {
    Dio? client,
    void Function(int)? progress,
    int maxBytes = modelPackageLimit,
    Future<RandomAccessFile> Function(File)? openPart,
  }) async {
    final digest = _digest(expected);
    if (uri.scheme != 'https' || uri.host.isEmpty) {
      throw ArgumentError.value(uri);
    }
    final limit = maxBytes.clamp(1, modelPackageLimit);
    token.checkModelDownload();
    await root.create(recursive: true);
    final staging = await root.createTemp('download-');
    final part = File(p.join(staging.path, '$digest.zip.part'));
    final dio =
        client ??
        AppDio(
          BaseOptions(
            connectTimeout: const Duration(seconds: 15),
            receiveTimeout: const Duration(seconds: 45),
          ),
        );
    final request = CancelToken();
    var complete = false;
    var released = false;
    unawaited(
      token.whenCancel.then((error) {
        if (!released && !request.isCancelled) request.cancel(error);
      }),
    );
    try {
      token.checkModelDownload();
      final response = await dio.get<ResponseBody>(
        uri.toString(),
        options: Options(
          responseType: ResponseType.stream,
          validateStatus: (_) => true,
        ),
        cancelToken: request,
      );
      final body = response.data;
      if (body == null) throw const FormatException('Missing response');
      final stream = StreamIterator(body.stream);
      RandomAccessFile? handle;
      var started = false;
      var size = 0;
      // Cancel a stalled body as well as a request still waiting for headers.
      var finished = false;
      unawaited(
        token.whenCancel
            .then((_) async {
              if (!finished && started) await stream.cancel();
            })
            .catchError((Object _) {}),
      );
      try {
        token.checkModelDownload();
        final header =
            response.headers.value('content-length') ??
            body.headers['content-length']?.firstOrNull;
        final declared = header == null ? null : int.parse(header);
        if (response.statusCode != 200 ||
            body.statusCode != 200 ||
            (declared != null && (declared < 0 || declared > limit))) {
          throw const FormatException('Invalid model response');
        }
        final output =
            await (openPart?.call(part) ?? part.open(mode: FileMode.write));
        handle = output;
        token.checkModelDownload();
        started = true;
        while (await stream.moveNext()) {
          token.checkModelDownload();
          final chunk = stream.current;
          size += chunk.length;
          if (size > limit) throw const FormatException('Package too large');
          await output.writeFrom(chunk);
          progress?.call(size);
          token.checkModelDownload();
        }
        token.checkModelDownload();
        if (declared != null && size != declared) {
          throw const FormatException('Incomplete response');
        }
        await output.flush();
        complete = true;
      } finally {
        finished = true;
        if (!complete && !request.isCancelled) {
          request.cancel('Incomplete model download');
        }
        try {
          if (started) {
            await stream.cancel();
          } else {
            await body.stream.listen(null, onError: (Object _) {}).cancel();
          }
        } finally {
          await handle?.close();
        }
      }
      final actual = await sha256
          .bind(
            part.openRead().map((chunk) {
              token.checkModelDownload();
              return chunk;
            }),
          )
          .first;
      if (actual.toString() != digest) {
        throw const FormatException('SHA-256 mismatch');
      }
      token.checkModelDownload();
      return await part.rename(p.join(root.path, '$digest.zip'));
    } finally {
      released = true;
      if (!complete && !request.isCancelled) {
        request.cancel('Model download aborted');
      }
      if (client == null) dio.close(force: true);
      try {
        await staging.delete(recursive: true);
      } on FileSystemException catch (error, stack) {
        Log.error('Enhancement staging cleanup', error, stack);
      }
    }
  }

  Future<File> install(
    String engine,
    CancelToken token, {
    void Function(int)? progress,
  }) async {
    if (!ExternalCliImageEnhancer.supported ||
        !modelFamilies.containsKey(engine)) {
      throw EnhancementIssue.unsupported;
    }
    final release = ModelRelease.current(engine);
    await root.create(recursive: true);
    final staging = await root.createTemp('.$engine-');
    final name =
        '$engine-${release.version}-${p.basename(staging.path).split('-').last}';
    final target = p.join(root.path, name);
    try {
      token.checkModelDownload();
      final file = await EnhancementModels(staging).download(
        release.uri,
        release.digest,
        token,
        maxBytes: release.length,
        progress: progress,
      );
      token.checkModelDownload();
      final path = file.path;
      final extracted = p.join(staging.path, 'verified');
      await Isolate.run(() => _extractOfficial(release, path, extracted, name));
      token.checkModelDownload();
      if (FileSystemEntity.typeSync(target, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FileSystemException('Install location exists');
      }
      Directory(extracted).renameSync(target);
      return File(p.join(target, release.executable));
    } finally {
      try {
        await staging.delete(recursive: true);
      } on FileSystemException catch (error, stack) {
        Log.error('Enhancement staging cleanup', error, stack);
      }
    }
  }

  static void _extractOfficial(
    ModelRelease release,
    String path,
    String destination,
    String name,
  ) {
    final file = File(path);
    final engine = release.engine;
    final waifu = engine == 'waifu2x';
    if (file.lengthSync() != release.length) {
      throw const FormatException('Unexpected download size');
    }
    final archive = ModelArchive.official(file.readAsBytesSync(), release);
    final folder = Directory(destination);
    archive.extract(folder);
    for (final family in modelFamilies[engine]!) {
      final presets = waifu ? ComicPreset.values : realcuganPresets[family]!;
      for (final preset in presets) {
        checkWeights(engine, p.join(destination, family), preset);
      }
    }
    if (!release.windows) {
      // 仅对通过固定摘要、清单和 CRC 校验的程序授权，忽略 ZIP 自带的权限位。
      final program = p.join(destination, release.executable);
      if (FileSystemEntity.typeSync(program, followLinks: false) !=
              FileSystemEntityType.file ||
          Process.runSync('/bin/chmod', [
                '700',
                '--',
                program,
              ], runInShell: false).exitCode !=
              0 ||
          !ExternalCliImageEnhancer.validExecutablePath(
            program,
            forLaunch: true,
          )) {
        throw EnhancementIssue.missingTool;
      }
    }
    ManagedInstall.record(folder, name, release);
  }

  Future<Directory> importZip(
    File zip,
    String expected, {
    required String engine,
    required ComicPreset preset,
  }) {
    final digest = _digest(expected);
    final base = root.path;
    final path = zip.path;
    return Isolate.run(() => _extract(path, base, digest, engine, preset));
  }

  static Directory _extract(
    String path,
    String base,
    String digest,
    String engine,
    ComicPreset preset,
  ) {
    final file = File(path);
    if (file.lengthSync() > modelPackageLimit) {
      throw const FormatException('Package too large');
    }
    final bytes = file.readAsBytesSync();
    if (sha256.convert(bytes).toString() != digest) {
      throw const FormatException('SHA-256 mismatch');
    }
    final archive = ModelArchive(bytes, engine);
    final parent = Directory(base)..createSync(recursive: true);
    final tmp = parent.createTempSync('models-');
    final target = Directory(p.join(base, digest));
    final finalDir = Directory(p.join(target.path, archive.family));
    try {
      final folder = Directory(p.join(tmp.path, archive.family));
      archive.extract(folder);
      checkWeights(engine, folder.path, preset);
      final fingerprints = _fingerprints(folder);
      if (target.existsSync()) {
        if (FileSystemEntity.typeSync(finalDir.path, followLinks: false) !=
                FileSystemEntityType.directory ||
            jsonEncode(_fingerprints(finalDir)) != jsonEncode(fingerprints)) {
          throw const FormatException('Existing model changed');
        }
      } else {
        tmp.renameSync(target.path);
      }
      return finalDir;
    } finally {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  }

  static Map<String, String> _fingerprints(Directory dir) {
    final result = <String, String>{};
    final entries = dir.listSync(followLinks: false)
      ..sort((a, b) => a.path.compareTo(b.path));
    var total = 0;
    for (final file in entries) {
      if (file is! File ||
          !const [
            '.bin',
            '.param',
          ].contains(p.extension(file.path).toLowerCase())) {
        throw EnhancementIssue.missingModel;
      }
      final length = file.lengthSync();
      total += length;
      if (length <= 0 || total > modelPackageLimit || result.length >= 256) {
        throw EnhancementIssue.missingModel;
      }
      final name = p.basename(file.path).toLowerCase();
      if (result.containsKey(name)) throw EnhancementIssue.missingModel;
      result[name] = hashModelFile(file);
    }
    if (result.keys.any(
      (name) => !result.containsKey(
        p.setExtension(name, name.endsWith('.bin') ? '.param' : '.bin'),
      ),
    )) {
      throw EnhancementIssue.missingModel;
    }
    return result;
  }

  static String executableKey(String engine) => switch (engine) {
    'waifu2x' => 'srWaifu2xExecutable',
    'realcugan' => 'srRealcuganExecutable',
    _ => throw EnhancementIssue.unsupported,
  };
  static String modelsKey(String engine) => switch (engine) {
    'waifu2x' => 'srWaifu2xModels',
    'realcugan' => 'srRealcuganModels',
    _ => throw EnhancementIssue.unsupported,
  };

  final _resolving =
      <(_ModelSelection, int), Future<ExternalCliImageEnhancer>>{};

  Future<ExternalCliImageEnhancer> resolve(
    ComicPreset preset, {
    int sharpness = 0,
    String? family,
  }) {
    final engine = appdata.settings['srEngine'] as String;
    if (!modelFamilies.containsKey(engine)) {
      return Future.error(EnhancementIssue.unsupported);
    }
    final selection = (
      base: root.path,
      engine: engine,
      exe: appdata.settings[executableKey(engine)] as String,
      models: appdata.settings[modelsKey(engine)] as String,
      preset: preset,
      family: family,
    );
    final key = (selection, sharpness);
    return _resolving.putIfAbsent(key, () {
      scheduleMicrotask(() => _resolving.remove(key));
      return _checkFiles(selection).then(
        (files) => ExternalCliImageEnhancer(
          engine: engine,
          executable: files.executable,
          models: files.models,
          modelId: files.identity,
          sharpness: sharpness,
          isCurrent: () => _matches(selection, files),
        ),
      );
    });
  }

  // 只合并尚未开始读取的同批请求。后到的启动、缓存交付或完成校验
  // 必须重新读文件，不能沿用可能早于文件替换的摘要。
  static final _pending = <_ModelSelection, Future<_ResolvedFiles>>{};

  static Future<_ResolvedFiles> _checkFiles(_ModelSelection selection) =>
      _pending.putIfAbsent(
        selection,
        () => Future.microtask(() {
          _pending.remove(selection);
          return Isolate.run(() {
            final (program, folder, managed) = _locate(
              selection.base,
              selection.engine,
              selection.exe,
              selection.models,
              selection.preset,
              selection.family,
            );
            return (
              executable: program.path,
              models: folder.path,
              identity: _identity(
                program,
                folder,
                selection.engine,
                selection.preset,
                managed,
              ),
            );
          });
        }),
      );

  static Future<bool> _matches(
    _ModelSelection selection,
    _ResolvedFiles expected,
  ) async {
    try {
      return await _checkFiles(selection) == expected;
    } on FileSystemException {
      return false;
    } on EnhancementIssue {
      return false;
    }
  }

  Future<EnhancementIssue?> inspect(
    String engine,
    ComicPreset preset, [
    String? family,
  ]) {
    if (!modelFamilies.containsKey(engine)) {
      return Future.value(EnhancementIssue.unsupported);
    }
    final exe = appdata.settings[executableKey(engine)] as String;
    final models = appdata.settings[modelsKey(engine)] as String;
    final base = root.path;
    return Isolate.run(() {
      try {
        final (program, folder, managed) = _locate(
          base,
          engine,
          exe,
          models,
          preset,
          family,
          forLaunch: true,
        );
        if (managed != null && models.isEmpty) {
          if (!managed.intact()) return EnhancementIssue.missingModel;
        } else {
          // 手动选定的外部模型不依赖安装包中未使用的权重，仍要验证受管程序。
          _identity(program, folder, engine, preset, managed);
        }
        return null;
      } on EnhancementIssue catch (issue) {
        return issue;
      } on FileSystemException {
        return EnhancementIssue.missingModel;
      }
    });
  }

  static (File, Directory, ManagedInstall?) _locate(
    String base,
    String engine,
    String exe,
    String models,
    ComicPreset preset,
    String? family, {
    bool forLaunch = false,
  }) {
    final name = ModelRelease.current(engine).executable;
    final program = exe.isNotEmpty
        ? File(exe)
        : [
            File(p.join(base, engine, name)),
            File(p.join(base, name)),
          ].firstWhere(
            (f) => f.existsSync(),
            orElse: () => throw EnhancementIssue.missingTool,
          );
    final managed = ManagedInstall.openForUse(Directory(base), program, engine);
    if (!ExternalCliImageEnhancer.validExecutablePath(
          program.path,
          forLaunch: forLaunch,
        ) ||
        !program.existsSync()) {
      throw EnhancementIssue.missingTool;
    }
    final families = modelFamilies[engine]!;
    final preferred = models.isEmpty && families.contains(family)
        ? family
        : null;
    if (preferred != null) modelWeight(engine, preferred, preset);
    final folder = models.isNotEmpty
        ? Directory(p.normalize(models))
        : [
            for (final dir in [
              program.parent.path,
              if (managed == null) ...[p.join(base, engine), base],
            ])
              for (final family in preferred == null ? families : [preferred])
                Directory(p.join(dir, family)),
          ].firstWhere(
            (dir) => dir.existsSync(),
            orElse: () => throw EnhancementIssue.missingModel,
          );
    if (!p.isAbsolute(folder.path) || !folder.existsSync()) {
      throw EnhancementIssue.missingModel;
    }
    checkWeights(engine, folder.path, preset);
    return (program, folder, managed);
  }

  static String _identity(
    File program,
    Directory folder,
    String engine,
    ComicPreset preset,
    ManagedInstall? managed,
  ) {
    if (program.lengthSync() > modelPackageLimit) {
      throw EnhancementIssue.missingTool;
    }
    final executable = hashModelFile(program);
    final dll = File(p.join(program.parent.path, 'vcomp140.dll'));
    String? runtime;
    if (program.path.toLowerCase().endsWith('.exe') &&
        (managed != null || dll.existsSync())) {
      if (FileSystemEntity.typeSync(dll.path, followLinks: false) !=
              FileSystemEntityType.file ||
          dll.lengthSync() > modelPackageLimit) {
        throw EnhancementIssue.missingTool;
      }
      runtime = hashModelFile(dll);
    }
    if (managed != null &&
        (managed.hashes[p.basename(program.path)] != executable ||
            managed.hashes['vcomp140.dll'] != runtime)) {
      throw EnhancementIssue.missingTool;
    }

    // CLI 只加载本预设对应的一对权重。其他预设仍由安装、导入和管理页完整校验。
    final family = p.basename(folder.path);
    final stem = modelWeight(engine, family, preset).stem;
    final weights = <String, String>{};
    var total = 0;
    for (final name in ['$stem.bin', '$stem.param']) {
      final file = File(p.join(folder.path, name));
      total += file.lengthSync();
      if (total > modelPackageLimit) throw EnhancementIssue.missingModel;
      final hash = hashModelFile(file);
      if (managed != null &&
          p.equals(folder.parent.path, managed.directory.path)) {
        final expected = managed.hashes['$family/$name'];
        if (expected != hash) {
          throw EnhancementIssue.missingModel;
        }
      }
      weights[name] = hash;
    }
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              program.path,
              executable,
              folder.path,
              weights,
              ?runtime,
            ]),
          ),
        )
        .toString();
  }
}

extension on CancelToken {
  void checkModelDownload() {
    if (isCancelled) throw cancelError!;
  }
}
