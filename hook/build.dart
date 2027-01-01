import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

// 权重已经随源码固定，构建和推理都不需要联网获取模型。
Future<void> main(List<String> args) => build(args, (input, output) async {
  if (!input.config.buildCodeAssets) return;
  await CBuilder.library(
    name: 'venera_sr',
    assetName: 'foundation/image_enhancement/builtin.dart',
    std: 'c11',
    flags: [if (input.config.code.targetOS == OS.windows) '/utf-8'],
    sources: ['native/super_resolution/upscale.c'],
    includes: ['native/super_resolution'],
  ).run(input: input, output: output);
});
