import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/network/app_dio.dart';

import 'backend.dart';
import 'model_archive.dart';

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
      await staging.delete(recursive: true);
    }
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
      final fingerprints = _fingerprints(folder, strict: true);
      if (target.existsSync()) {
        if (FileSystemEntity.typeSync(finalDir.path, followLinks: false) !=
                FileSystemEntityType.directory ||
            jsonEncode(_fingerprints(finalDir, strict: true)) !=
                jsonEncode(fingerprints)) {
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

  static Map<String, String> _fingerprints(
    Directory dir, {
    bool strict = false,
  }) {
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
        if (strict) throw EnhancementIssue.missingModel;
        continue;
      }
      final length = file.lengthSync();
      total += length;
      if (length <= 0 || total > modelPackageLimit || result.length >= 256) {
        throw EnhancementIssue.missingModel;
      }
      final name = p.basename(file.path).toLowerCase();
      if (result.containsKey(name)) throw EnhancementIssue.missingModel;
      result[name] = sha256.convert(file.readAsBytesSync()).toString();
    }
    if (strict &&
        result.keys.any(
          (name) => !result.containsKey(
            p.setExtension(name, name.endsWith('.bin') ? '.param' : '.bin'),
          ),
        )) {
      throw EnhancementIssue.missingModel;
    }
    return result;
  }

  static String executableKey(String engine) =>
      engine == 'waifu2x' ? 'srWaifu2xExecutable' : 'srRealcuganExecutable';
  static String modelsKey(String engine) =>
      engine == 'waifu2x' ? 'srWaifu2xModels' : 'srRealcuganModels';

  Future<ExternalCliImageEnhancer> resolve(ComicPreset preset) {
    final engine = appdata.settings['srEngine'] as String;
    final exe = appdata.settings[executableKey(engine)] as String;
    final models = appdata.settings[modelsKey(engine)] as String;
    final base = root.path;
    return Isolate.run(() => _resolve(base, engine, exe, models, preset));
  }

  static ExternalCliImageEnhancer _resolve(
    String base,
    String engine,
    String exe,
    String models,
    ComicPreset preset,
  ) {
    final name = '$engine-ncnn-vulkan.exe';
    final program = exe.isNotEmpty
        ? File(exe)
        : [
            File(p.join(base, engine, name)),
            File(p.join(base, name)),
          ].firstWhere(
            (f) => f.existsSync(),
            orElse: () => throw EnhancementIssue.missingTool,
          );
    if (!p.isAbsolute(program.path) || !program.existsSync()) {
      throw EnhancementIssue.missingTool;
    }
    final folder = models.isNotEmpty
        ? Directory(p.normalize(models))
        : [
            for (final dir in [program.parent.path, p.join(base, engine), base])
              for (final family in modelFamilies[engine]!)
                Directory(p.join(dir, family)),
          ].firstWhere(
            (dir) => dir.existsSync(),
            orElse: () => throw EnhancementIssue.missingModel,
          );
    if (!p.isAbsolute(folder.path) || !folder.existsSync()) {
      throw EnhancementIssue.missingModel;
    }
    checkWeights(engine, folder.path, preset);
    final identity = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              program.path,
              program.lengthSync(),
              program.lastModifiedSync().microsecondsSinceEpoch,
              folder.path,
              _fingerprints(folder),
            ]),
          ),
        )
        .toString();
    return ExternalCliImageEnhancer(
      engine: engine,
      executable: program.path,
      models: folder.path,
      modelId: identity,
    );
  }
}

extension on CancelToken {
  void checkModelDownload() {
    if (isCancelled) throw cancelError!;
  }
}
