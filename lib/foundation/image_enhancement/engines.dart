import 'package:venera_plus/foundation/appdata.dart';

import 'backend.dart';
import 'builtin.dart';
import 'models.dart';

/// 引擎偏好只保存在本机。切换设备或恢复备份时不改写原来的工具路径。
abstract final class SrEngines {
  static const defaultEngine = 'anime4k';
  static const builtIn = {defaultEngine, 'anime4kL', 'acnet4', 'acnet8'};
  static List<String> get waifuFamilies => modelFamilies['waifu2x']!;
  static const names = {
    defaultEngine: 'Anime4K CNN S',
    'anime4kL': 'Anime4K CNN L',
    'acnet4': 'ACNet F8B4',
    'acnet8': 'ACNet F8B8',
    'waifu2x': 'waifu2x',
    'realcugan': 'Real-CUGAN',
  };

  static String name(String engine) => names[engine] ?? engine;

  static String effective(String engine, {required bool cliSupported}) =>
      builtIn.contains(engine) ||
          cliSupported && modelFamilies.containsKey(engine)
      ? engine
      : defaultEngine;

  static String get selected => effective(
    appdata.settings['srEngine'] as String,
    cliSupported: ExternalCliImageEnhancer.supported,
  );

  static Future<ImageEnhancerBackend> resolve(
    ComicPreset preset, {
    int sharpness = 0,
    String? family,
  }) {
    final engine = selected;
    if (builtIn.contains(engine)) {
      return Future.value(BuiltInImageEnhancer(engine, sharpness: sharpness));
    }
    return EnhancementModels.local.resolve(
      preset,
      sharpness: sharpness,
      family: family,
    );
  }
}
