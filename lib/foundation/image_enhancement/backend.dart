import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/log.dart';

enum EnhancementMode {
  off,
  crisp,
  ai2x;

  int get scale => this == ai2x ? 2 : 1;
}

enum ComicPreset {
  mangaLine(-1),
  colorWebtoon(0),
  legacyScan(1);

  const ComicPreset(this.noise);
  final int noise;
}

enum EnhancementIssue {
  invalid,
  animated,
  tooLarge,
  unsupported,
  missingTool,
  missingModel,
  family,
  preset,
  texture,
  sourceBudget,
  reloadFailed,
  hung,
  timeout,
  process,
  output,
  paused,
  unavailable,
  canceled,
}

const modelFamilies = {
  'waifu2x': [
    'models-cunet',
    'models-upconv_7_anime_style_art_rgb',
    'models-upconv_7_photo',
  ],
  'realcugan': ['models-se', 'models-pro', 'models-nose'],
};

const realcuganPresets = {
  'models-se': ComicPreset.values,
  'models-pro': [ComicPreset.mangaLine, ComicPreset.colorWebtoon],
  'models-nose': [ComicPreset.mangaLine],
};

({String stem, int noise}) modelWeight(
  String engine,
  String family,
  ComicPreset preset,
) {
  if (modelFamilies[engine]?.contains(family) != true) {
    throw EnhancementIssue.family;
  }
  final noise = preset.noise;
  if (engine == 'waifu2x') {
    return (
      stem: noise < 0 ? 'scale2.0x_model' : 'noise${noise}_scale2.0x_model',
      noise: noise,
    );
  }
  // nihui/realcugan-ncnn-vulkan 20220728 maps -1 to conservative, 0 to no-denoise.
  if (!realcuganPresets[family]!.contains(preset)) {
    throw EnhancementIssue.preset;
  }
  if (family == 'models-nose') {
    return (stem: 'up2x-no-denoise', noise: 0);
  }
  return (
    stem: switch (noise) {
      -1 => 'up2x-conservative',
      0 => 'up2x-no-denoise',
      _ => 'up2x-denoise1x',
    },
    noise: noise,
  );
}

int checkWeights(String engine, String models, ComicPreset preset) {
  final weight = modelWeight(engine, p.basename(models), preset);
  for (final suffix in ['.param', '.bin']) {
    final path = p.join(models, weight.stem + suffix);
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.file ||
        File(path).lengthSync() == 0) {
      throw EnhancementIssue.missingModel;
    }
  }
  return weight.noise;
}

class EnhancementCancellation {
  void Function()? onHung;
  void Function()? onInference;
  Uint8List? _preparedPng;
  Isolate? _worker;
  final _done = Completer<void>();
  bool get canceled => _done.isCompleted;
  Future<void> get signal => _done.future;
  void cancel() {
    if (canceled) return;
    _done.complete();
    _worker?.kill(priority: Isolate.immediate);
  }

  void check() {
    if (canceled) throw EnhancementIssue.canceled;
  }

  /// 同一任务的原图检查、推理和缓存解码依次执行。最后一个订阅离开时
  /// 终止当前 CPU 工作，避免整页解码继续占用全局队列。
  Future<T> runWorker<T>(
    T Function(SendPort) action, {
    Duration? timeout,
  }) async {
    check();
    final port = ReceivePort();
    var expired = false;
    final timer = timeout == null
        ? null
        : Timer(timeout, () {
            expired = true;
            _worker?.kill(priority: Isolate.immediate);
          });
    port.listen((message) {
      if (message is Isolate) {
        _worker = message;
        if (canceled || expired) message.kill(priority: Isolate.immediate);
      } else if (!canceled && !expired) {
        onInference?.call();
      }
    });
    try {
      final result = await _run(action, port.sendPort);
      check();
      if (expired) throw EnhancementIssue.timeout;
      return result;
    } on RemoteError {
      check();
      if (expired) throw EnhancementIssue.timeout;
      rethrow;
    } finally {
      _worker = null;
      port.close();
      timer?.cancel();
    }
  }

  // 只把计算和消息端口送入 isolate，避免捕获订阅、计时器或当前任务。
  static Future<T> _run<T>(T Function(SendPort) action, SendPort port) =>
      Isolate.run(() {
        port.send(Isolate.current);
        return action(port);
      });
}

abstract interface class ImageEnhancerBackend {
  String get engine;
  String get modelId;
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  );
}

class EnhancementLimits {
  const EnhancementLimits({required this.lowMemory, required this.desktop})
    : _cliTextureBudget = null;
  const EnhancementLimits._cli(this._cliTextureBudget)
    : desktop = true,
      lowMemory = false;

  final bool lowMemory;
  final bool desktop;
  final int? _cliTextureBudget;
  static const maxOutputBytes = 96 << 20;
  int get maxPixels => (lowMemory ? 8 : 16) << 20;

  /// 仅供桌面 CLI 的 2× 输出使用，原图解码和普通 1× 检查保持原上限。
  EnhancementLimits forCliOutput(int? textureBudget) {
    if (!desktop || lowMemory || textureBudget == _cliTextureBudget) {
      return this;
    }
    return EnhancementLimits._cli(textureBudget);
  }

  EnhancementIssue? check(int width, int height, int frames, int scale) {
    if (frames > 1) return EnhancementIssue.animated;
    if (width <= 0 || height <= 0) return EnhancementIssue.invalid;
    final side = desktop ? 16384 : 8192;
    if (width * scale > side || height * scale > side) {
      return EnhancementIssue.tooLarge;
    }
    final pixels = width * height * scale * scale;
    final budget = _cliTextureBudget;
    if (scale == 2 && budget != null) {
      if (pixels * 4 > maxOutputBytes) return EnhancementIssue.tooLarge;
      if (pixels * 4 > budget) return EnhancementIssue.texture;
    } else if (pixels > maxPixels) {
      return EnhancementIssue.tooLarge;
    }
    return null;
  }

  EnhancementIssue? checkOutput(int width, int height, int frames) =>
      _cliTextureBudget != null && width.isEven && height.isEven
      ? check(width ~/ 2, height ~/ 2, frames, 2)
      : check(width, height, frames, 1);
}

typedef Dimensions = ({int width, int height});

img.Image _oriented(img.Image frame) =>
    frame.exif.imageIfd.hasOrientation && frame.exif.imageIfd.orientation != 1
    ? img.bakeOrientation(frame)
    : frame;

/// A header check precedes even the full source decode. Validate the encoded
/// payload too, so a damaged file never reaches an external program.
img.Image decodeStill(
  Uint8List bytes,
  EnhancementLimits limits,
  int scale, {
  Dimensions? expectedOutput,
}) {
  try {
    var maxPixels = limits.maxPixels;
    if (expectedOutput != null) {
      final (:width, :height) = expectedOutput;
      final issue = limits.checkOutput(width, height, 1);
      if (issue != null) throw issue;
      // 缓存和新结果的解码器只需容纳已核准的整页，旋转不改变像素数量。
      maxPixels = width * height;
    }
    img.Decoder.defaultMaxPixels = maxPixels;
    final decoder = img.findDecoderForData(bytes);
    final info = decoder?.startDecode(bytes);
    if (decoder == null || info == null) throw EnhancementIssue.invalid;
    // 超出普通像素预算的输出只接收 8 位以内的 PNG，避免高位深扩大整帧开销。
    if (maxPixels > limits.maxPixels &&
        (info is! img.PngInfo || info.bits > 8)) {
      throw EnhancementIssue.output;
    }
    EnhancementIssue? check(int width, int height, int frames) =>
        expectedOutput == null
        ? limits.check(width, height, frames, scale)
        : limits.checkOutput(width, height, frames);
    final issue = check(info.width, info.height, info.numFrames);
    if (issue != null) throw issue;
    final frame = decoder.decodeFrame(0);
    if (frame == null) throw EnhancementIssue.invalid;
    final decoded = _oriented(frame);
    final actual = check(decoded.width, decoded.height, decoded.numFrames);
    if (actual != null) throw actual;
    return decoded;
  } on EnhancementIssue {
    rethrow;
  } catch (_) {
    throw EnhancementIssue.invalid;
  }
}

bool isOpaqueFrame(img.Image frame) {
  if (!frame.hasAlpha) return true;
  if (!frame.hasPalette && frame.format == img.Format.uint8) {
    final bytes = frame.toUint8List();
    final channels = frame.numChannels;
    for (var i = channels - 1; i < bytes.length; i += channels) {
      if (bytes[i] != 255) return false;
    }
    return true;
  }
  // Pixel.a resolves palette indices and gray+alpha. Compare at native depth.
  final full = frame.maxChannelValue;
  for (final pixel in frame) {
    if (pixel.a != full) return false;
  }
  return true;
}

Uint8List _waifuPng(img.Image frame, bool opaque) {
  // An opaque RGBA PNG still selects the CLI's alpha path. Expand indexed
  // and grayscale pixels too, without carrying a palette or tRNS into RGB.
  if (frame.format == img.Format.uint2 &&
      !frame.hasPalette &&
      frame.numChannels == 1) {
    // image 4.13.1 converts uint2 to uint8 with a factor of 75, not 255 / 3.
    final rgb = img.Image(width: frame.width, height: frame.height);
    for (final pixel in frame) {
      final gray = pixel.r.toInt() * 85;
      rgb.setPixelRgb(pixel.x, pixel.y, gray, gray, gray);
    }
    frame = rgb;
  } else if (opaque && (frame.hasPalette || frame.numChannels != 3)) {
    frame = frame.convert(
      format: frame.format == img.Format.uint16 && !frame.hasPalette
          ? img.Format.uint16
          : img.Format.uint8,
      numChannels: 3,
    );
  }
  return img.encodePng(frame, level: 2);
}

Future<({Dimensions size, bool requireOpaque, Uint8List? png})> inspectSource(
  Uint8List bytes,
  EnhancementLimits limits,
  int scale, {
  required EnhancementCancellation token,
  required bool waifu,
  bool checkOpacity = false,
  required bool preparePng,
  int? textureBudget,
}) => token.runWorker((_) {
  final frame = decodeStill(bytes, limits, scale);
  final size = (width: frame.width * scale, height: frame.height * scale);
  if (textureBudget != null && size.width * size.height * 4 > textureBudget) {
    throw EnhancementIssue.texture;
  }
  final opaque = (checkOpacity || waifu) && isOpaqueFrame(frame);
  return (
    size: size,
    requireOpaque: opaque,
    png: !preparePng
        ? null
        : waifu
        ? _waifuPng(frame, opaque)
        : img.encodePng(frame, level: 2),
  );
});

class CrispImageEnhancer implements ImageEnhancerBackend {
  const CrispImageEnhancer();
  @override
  String get engine => 'crisp';
  @override
  String get modelId => 'edge-1';

  @override
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  ) async {
    token.check();
    final bytes = await token.runWorker((_) => _sharpen(source));
    token.check();
    return bytes;
  }

  static Uint8List _sharpen(Uint8List source) {
    final frame = _oriented(
      img.decodeImage(source, frame: 0)!,
    ).convert(format: img.Format.uint8, numChannels: 4);
    final pixels = frame.toUint8List();
    final result = Uint8List.fromList(pixels);
    final stride = frame.width * 4;
    // Gate the whole neighbourhood on its highest channel gradient. Keep
    // alpha, line art, screen tones and transparent boundaries intact.
    for (var y = 1; y < frame.height - 1; y++) {
      pixel:
      for (var x = 1; x < frame.width - 1; x++) {
        final i = y * stride + x * 4;
        for (var c = i; c < i + 4; c++) {
          final v = pixels[c];
          if ((v - pixels[c - 4]).abs() > 36 ||
              (v - pixels[c + 4]).abs() > 36 ||
              (v - pixels[c - stride]).abs() > 36 ||
              (v - pixels[c + stride]).abs() > 36) {
            continue pixel;
          }
        }
        for (var c = i; c < i + 3; c++) {
          final detail =
              4 * pixels[c] -
              pixels[c - 4] -
              pixels[c + 4] -
              pixels[c - stride] -
              pixels[c + stride];
          result[c] = (pixels[c] + (detail / 8).round().clamp(-6, 6)).clamp(
            0,
            255,
          );
        }
      }
    }
    return img.encodePng(
      img.Image.fromBytes(
        width: frame.width,
        height: frame.height,
        bytes: result.buffer,
        numChannels: 4,
      ),
      level: 2,
    );
  }
}

/// 在已检查的像素上原地增强。没有可增强的细节时由调用者决定是否编码。
bool sharpenAiOutput(img.Image frame, int sharpness) {
  // 只处理常规 8 位输出，避免调色板索引被改写或高位深损失精度。
  if (frame.hasPalette ||
      frame.format != img.Format.uint8 ||
      frame.width < 3 ||
      frame.height < 3) {
    return false;
  }
  final pixels = frame.toUint8List();
  final channels = frame.numChannels;
  final colors = channels >= 3 ? 3 : 1;
  final alpha = frame.hasAlpha;
  final stride = frame.rowStride;
  final width = frame.width;

  // 三行原始亮度轮换，写回不会污染相邻像素，也不需要复制整张输出。
  void readRow(int y, Int16List row) {
    var i = y * stride;
    for (var x = 0; x < width; x++, i += channels) {
      if (alpha && pixels[i + colors] != 255) {
        row[x] = -256;
      } else if (colors == 1) {
        row[x] = pixels[i];
      } else {
        final luma = 77 * pixels[i] + 150 * pixels[i + 1] + 29 * pixels[i + 2];
        row[x] = (luma + 128) >> 8;
      }
    }
  }

  var top = Int16List(width);
  var middle = Int16List(width);
  var bottom = Int16List(width);
  readRow(0, top);
  readRow(1, middle);
  var changed = false;
  for (var y = 1; y < frame.height - 1; y++) {
    readRow(y + 1, bottom);
    for (var x = 1; x < width - 1; x++) {
      final value = middle[x];
      if (value < 0) continue;
      final left = value - middle[x - 1];
      final right = value - middle[x + 1];
      final up = value - top[x];
      final down = value - bottom[x];
      final gradient = max(
        max(left.abs(), right.abs()),
        max(up.abs(), down.abs()),
      );
      // 跳过透明边界、强边缘和孤立的亮暗网点。
      if (gradient == 0 ||
          gradient >= 64 ||
          (left > 0 && right > 0 && up > 0 && down > 0) ||
          (left < 0 && right < 0 && up < 0 && down < 0)) {
        continue;
      }
      // 中等梯度逐步减弱增益，避免描出亮边。均衡、清晰分别限幅 6、12 个灰阶。
      final detail = (left + right + up + down).clamp(-48, 48);
      final weight = gradient <= 36 ? 28 : 64 - gradient;
      const divisor = 240 * 28;
      final amount =
          (detail.abs() * sharpness * weight + divisor ~/ 2) ~/ divisor;
      if (amount == 0) continue;
      final delta = detail < 0 ? -amount : amount;
      final start = y * stride + x * channels;
      for (var i = start; i < start + colors; i++) {
        pixels[i] = (pixels[i] + delta).clamp(0, 255);
      }
      changed = true;
    }
    final previous = top;
    top = middle;
    middle = bottom;
    bottom = previous;
  }
  return changed;
}

class ExternalCliImageEnhancer implements ImageEnhancerBackend {
  ExternalCliImageEnhancer({
    required this.engine,
    required this.executable,
    required this.models,
    required String modelId,
    int sharpness = 0,
    this.timeout = const Duration(seconds: 45),
    this.grace = const Duration(seconds: 3),
    this.startProcess,
    this.temporaryRoot,
    this.deleteJob,
    this.isCurrent,
  }) : sharpness = RangeError.checkValueInInterval(
         sharpness,
         0,
         100,
         'sharpness',
       ),
       modelId = sharpness == 0 ? modelId : '$modelId:detail-1:$sharpness';

  static Future<void>? _draining;
  static bool get draining => _draining != null;
  static Future<void>? get pendingCleanup => _draining;
  static bool get supported =>
      Abi.current() == Abi.windowsX64 || Abi.current() == Abi.linuxX64;

  static bool validExecutablePath(String path, {bool forLaunch = false}) {
    if (!p.isAbsolute(path)) return false;
    if (!Platform.isLinux) return path.toLowerCase().endsWith('.exe');
    if (!forLaunch) return true;
    final stat = FileStat.statSync(path);
    return stat.type == FileSystemEntityType.file && (stat.mode & 0x49) != 0;
  }

  static Directory get root => Directory(p.join(App.cachePath, 'sr_tmp'));
  static final Future<void> _initialized = _clean();
  static Future<void> initialize() => _initialized;

  static Future<void> _clean() async {
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } on FileSystemException {
      // Another application instance may still have a file open.
    }
  }

  @override
  final String engine;
  @override
  final String modelId;
  final int sharpness;
  final String executable;
  final String models;
  final Duration timeout;
  final Duration grace;
  final Future<bool> Function()? isCurrent;
  Future<void> verifyIdentity() async {
    final verify = isCurrent;
    if (verify != null && !await verify()) throw EnhancementIssue.missingModel;
  }

  static Future<void> _consume(Stream<List<int>> stream) async {
    try {
      // Always drain both pipes to avoid blocking the child. Retain no bytes.
      await for (final _ in stream) {}
    } catch (error, stack) {
      Log.error('Enhancement pipe', error, stack);
    }
  }

  final Future<void> Function(Directory)? deleteJob;
  Future<void> _remove(Directory dir) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        if (await dir.exists()) {
          if (deleteJob != null) {
            await deleteJob!(dir);
          } else {
            await dir.delete(recursive: true);
          }
        }
        return;
      } catch (error, stack) {
        if (attempt == 2) {
          Log.error('Enhancement cleanup', error, stack);
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      }
    }
  }

  final Directory? temporaryRoot;
  final Future<Process> Function(String, List<String>)? startProcess;

  static Future<Uint8List> _png(Uint8List bytes, bool waifu) => Isolate.run(() {
    final frame = _oriented(img.decodeImage(bytes, frame: 0)!);
    return waifu
        ? _waifuPng(frame, isOpaqueFrame(frame))
        : img.encodePng(frame, level: 2);
  });

  // 预编码只归当前任务使用，覆写 enhance 的后端仍会收到原始字节。
  Future<Uint8List> enhancePrepared(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
    Uint8List png,
  ) async {
    token._preparedPng = png;
    try {
      return await enhance(source, preset, token);
    } finally {
      token._preparedPng = null;
    }
  }

  @override
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  ) async {
    final preparedPng = token._preparedPng;
    if (draining) throw EnhancementIssue.hung;
    if (!supported && startProcess == null) throw EnhancementIssue.unsupported;
    if (!validExecutablePath(executable, forLaunch: startProcess == null) ||
        !await File(executable).exists()) {
      throw EnhancementIssue.missingTool;
    }
    if (models.isNotEmpty &&
        (!p.isAbsolute(models) || !await Directory(models).exists())) {
      throw EnhancementIssue.missingModel;
    }
    final noise = checkWeights(engine, models, preset);
    if (temporaryRoot == null) await initialize();
    token.check();
    final folder = await (temporaryRoot ?? root).create(recursive: true);
    final job = await folder.createTemp('page-');
    var deferred = false;
    try {
      final input = File(p.join(job.path, 'source.png'));
      final output = File(p.join(job.path, 'output.png'));
      await input.writeAsBytes(
        preparedPng ?? await _png(source, engine == 'waifu2x'),
      );
      token.check();
      // 两个引擎默认按 Vulkan 可用显存分块。固定 -t 会覆盖设备侧的自适应策略。
      // 两个上游的权重路径缓冲区都只有 256 个字符。受管安装只传模型族名。
      // Linux 的手动目录同样用相对路径，Windows 保持可信工具的工作目录。
      final cwd = p.dirname(Platform.isLinux ? models : executable);
      final relative = p.relative(models, from: cwd);
      final modelPath = startProcess == null && relative.length < models.length
          ? relative
          : models;
      final args = [
        '-i',
        input.path,
        '-o',
        output.path,
        '-s',
        '2',
        '-n',
        '$noise',
        if (models.isNotEmpty) ...['-m', modelPath],
      ];
      await verifyIdentity();
      token.check();
      if (draining) throw EnhancementIssue.hung;
      final Process process;
      try {
        process =
            await (startProcess?.call(executable, args) ??
                Process.start(
                  executable,
                  args,
                  workingDirectory: cwd,
                  runInShell: false,
                ));
      } on ProcessException catch (error) {
        // 文件执行位不足以判断 noexec 挂载点和当前用户的实际权限。
        if (Platform.isLinux && const {2, 8, 13}.contains(error.errorCode)) {
          throw EnhancementIssue.missingTool;
        }
        rethrow;
      }
      final pipes = Future.wait([
        _consume(process.stdout),
        _consume(process.stderr),
      ]);
      Future<void> finish() async {
        try {
          await pipes.timeout(const Duration(seconds: 1));
        } on TimeoutException catch (error, stack) {
          Log.error('Enhancement pipe', error, stack);
        }
      }

      int? exit;
      try {
        if (!token.canceled) token.onInference?.call();
        exit = await Future.any<int?>([
          process.exitCode,
          token.signal.then<int?>((_) => null),
        ]).timeout(timeout, onTimeout: () => throw EnhancementIssue.timeout);
        token.check();
        if (exit != 0 || !await output.exists()) throw EnhancementIssue.process;
        if (await output.length() > EnhancementLimits.maxOutputBytes) {
          throw EnhancementIssue.output;
        }
        return await output.readAsBytes();
      } finally {
        if (exit == null) {
          try {
            process.kill();
          } catch (error, stack) {
            Log.error('Enhancement stop', error, stack);
          }
          final ended = process.exitCode.then<void>((_) {});
          try {
            await ended.timeout(grace);
          } on TimeoutException {
            deferred = true;
            _draining = ended.then(
              (_) async {
                await finish();
                await _remove(job);
                _draining = null;
              },
              onError: (Object error, StackTrace stack) {
                // Without a confirmed exit it is unsafe to start another CLI.
                Log.error('Enhancement exit', error, stack);
              },
            );
            token.onHung?.call();
          }
        }
        if (!deferred) await finish();
      }
    } finally {
      if (!deferred) await _remove(job);
    }
  }
}
