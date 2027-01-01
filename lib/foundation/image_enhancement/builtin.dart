import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:venera_plus/foundation/app.dart';

import 'backend.dart';

@Native<Int32 Function(Int32)>(symbol: 'venera_sr_workspace', isLeaf: true)
external int _workspace(int model);

// 每次只处理最多 128 个原像素的一行，原生侧既不分配内存也不留存指针。
@Native<
  Int32 Function(
    Pointer<Uint8>,
    Pointer<Uint8>,
    Pointer<Float>,
    Int32,
    Int32,
    Int32,
    Int32,
    Int32,
  )
>(symbol: 'venera_sr_step', isLeaf: true)
external int _step(
  Pointer<Uint8> input,
  Pointer<Uint8> output,
  Pointer<Float> workspace,
  int model,
  int width,
  int height,
  int channels,
  int position,
);

typedef BuiltInPage = ({Uint8List bytes, Dimensions size, bool requireOpaque});

final class BuiltInImageEnhancer implements ImageEnhancerBackend {
  BuiltInImageEnhancer(this.engine, {int sharpness = 0})
    : sharpness = RangeError.checkValueInInterval(
        sharpness,
        0,
        100,
        'sharpness',
      );

  @override
  final String engine;
  final int sharpness;

  // 缓存键还包含引擎与漫画预设。更新权重、插值或色彩处理时提升版本。
  @override
  String get modelId => 'cnn-1:detail-1:$sharpness';

  int _model(ComicPreset preset) => switch (engine) {
    'anime4k' => preset == ComicPreset.legacyScan ? 1 : 0,
    'anime4kL' => preset == ComicPreset.legacyScan ? 3 : 2,
    'acnet4' || 'acnet8' =>
      (engine == 'acnet4' ? 4 : 7) +
          switch (preset) {
            ComicPreset.mangaLine => 0,
            ComicPreset.colorWebtoon => 1,
            ComicPreset.legacyScan => 2,
          },
    _ => throw EnhancementIssue.unsupported,
  };

  @override
  Future<Uint8List> enhance(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
  ) async => (await enhancePage(
    source,
    preset,
    token,
    EnhancementLimits(lowMemory: false, desktop: App.isDesktop),
  )).bytes;

  /// 在一次隔离任务里完成原图检查、推理、锐化与编码，不经过临时 PNG。
  Future<BuiltInPage> enhancePage(
    Uint8List source,
    ComicPreset preset,
    EnhancementCancellation token,
    EnhancementLimits limits, {
    int? textureBudget,
  }) {
    final model = _model(preset);
    return token.runWorker(
      (port) => _process(source, model, limits, textureBudget, sharpness, port),
      timeout: const Duration(seconds: 45),
    );
  }

  static BuiltInPage _process(
    Uint8List source,
    int model,
    EnhancementLimits limits,
    int? textureBudget,
    int sharpness,
    SendPort port,
  ) {
    final frame = decodeStill(source, limits, 2);
    final size = (width: frame.width * 2, height: frame.height * 2);
    if (textureBudget != null && size.width * size.height * 4 > textureBudget) {
      throw EnhancementIssue.texture;
    }
    final opaque = isOpaqueFrame(frame);
    final input = _pixels(frame, opaque);
    final channels = input.numChannels;
    final pixels = input.toUint8List();
    if (channels < 1 ||
        channels > 4 ||
        pixels.length != frame.width * frame.height * channels) {
      throw EnhancementIssue.invalid;
    }
    final output = img.Image(
      width: size.width,
      height: size.height,
      numChannels: channels,
      iccp: _profile(frame, channels),
    );
    final result = output.toUint8List();
    port.send(true);
    final count = _workspace(model);
    if (count <= 0) throw EnhancementIssue.unsupported;
    final scratch = Float32List(count);
    var step = 0;
    while (_step(
          pixels.address,
          result.address,
          scratch.address,
          model,
          frame.width,
          frame.height,
          channels,
          step++,
        ) !=
        0) {
      // 返回 Dart 后允许 GC 和取消信号在短条之间生效。
    }
    if (opaque && !isOpaqueFrame(output)) throw EnhancementIssue.output;
    if (sharpness > 0) sharpenAiOutput(output, sharpness);
    final bytes = img.encodePng(output, level: 2, filter: img.PngFilter.sub);
    if (bytes.length > EnhancementLimits.maxOutputBytes) {
      throw EnhancementIssue.output;
    }
    return (bytes: bytes, size: size, requireOpaque: opaque);
  }

  static img.IccProfile? _profile(img.Image frame, int channels) {
    final profile = frame.iccProfile;
    // PNG 的 iCCP 可以原样写回。JPEG 等格式解码后只沿用匹配的色彩空间。
    if (profile == null ||
        profile.compression == img.IccProfileCompression.deflate) {
      return profile;
    }
    if (profile.data.length < 128) return null;
    final space = String.fromCharCodes(profile.data, 16, 20);
    return space == (channels < 3 ? 'GRAY' : 'RGB ') ? profile : null;
  }

  static img.Image _pixels(img.Image frame, bool opaque) {
    if (frame.format == img.Format.uint2 &&
        !frame.hasPalette &&
        frame.numChannels == 1) {
      // image 4.13.1 的 uint2 到 uint8 转换系数是 75，应为 85。
      final gray = img.Image(
        width: frame.width,
        height: frame.height,
        numChannels: 1,
      );
      final data = gray.toUint8List();
      var i = 0;
      for (final pixel in frame) {
        data[i++] = pixel.r.toInt() * 85;
      }
      return gray;
    }
    final input = frame.format == img.Format.uint8 && !frame.hasPalette
        ? frame
        : frame.convert(format: img.Format.uint8);
    final stride = input.numChannels;
    if (!opaque || stride == 1) return input;
    // 很多黑白页以 RGB 存储。仅当三通道逐像素相等且不带色彩配置时按灰度输出。
    final pixels = input.toUint8List();
    var gray = stride == 2 || frame.iccProfile == null;
    if (gray && stride >= 3) {
      for (var i = 0; i < pixels.length; i += stride) {
        if (pixels[i] != pixels[i + 1] || pixels[i] != pixels[i + 2]) {
          gray = false;
          break;
        }
      }
    }
    final channels = gray ? 1 : 3;
    if (stride == channels) return input;
    final packed = img.Image(
      width: frame.width,
      height: frame.height,
      numChannels: channels,
    );
    final bytes = packed.toUint8List();
    for (int i = 0, j = 0; i < pixels.length; i += stride) {
      bytes[j++] = pixels[i];
      if (!gray) {
        bytes[j++] = pixels[i + 1];
        bytes[j++] = pixels[i + 2];
      }
    }
    return packed;
  }
}
