import 'backend.dart';

/// 只保留当前实际启用的参数，避免改动未使用的自定义值时重启增强任务。
class SrQuality {
  const SrQuality._(
    this.name,
    this.preset,
    this.sharpness, [
    this.family,
    this.packageFamily,
    this.waifuPackageFamily,
  ]);

  static const labels = {
    'original': 'Original detail',
    'balanced': 'Balanced',
    'clear': 'Enhanced clarity',
    'restore': 'Scan restoration',
    'custom': 'Custom',
  };

  final String name;
  final ComicPreset preset;
  final int sharpness;
  final String? family;
  // 管理页也要能预检当前未选中的另一个工具及其模型族。
  final String? packageFamily;
  final String? waifuPackageFamily;

  factory SrQuality.fromSettings(dynamic Function(String) read) {
    final preset = switch (read('srPreset')) {
      'legacyScan' => ComicPreset.legacyScan,
      'colorWebtoon' => ComicPreset.colorWebtoon,
      _ => ComicPreset.mangaLine,
    };
    switch (read('srQuality')) {
      case 'original':
        return const SrQuality._('original', ComicPreset.mangaLine, 0);
      case 'clear':
        return const SrQuality._('clear', ComicPreset.mangaLine, 60);
      case 'restore':
        return const SrQuality._('restore', ComicPreset.legacyScan, 45);
      case 'custom':
        final strength = read('srSharpness');
        final selection = read('srModelFamily');
        // 本机偏好可能来自另一本漫画。仅在该预设有对应权重时启用。
        final family = realcuganPresets[selection]?.contains(preset) == true
            ? selection as String
            : null;
        final waifu = read('srWaifu2xFamily');
        final waifuFamily = modelFamilies['waifu2x']!.contains(waifu)
            ? waifu as String
            : null;
        final selected = switch (read('srEngine')) {
          'realcugan' when (read('srRealcuganModels') ?? '') == '' => family,
          'waifu2x' when (read('srWaifu2xModels') ?? '') == '' => waifuFamily,
          _ => null,
        };
        return SrQuality._(
          'custom',
          preset,
          strength is int ? strength.clamp(0, 100) : 30,
          selected,
          family,
          waifuFamily,
        );
      default:
        // 均衡档沿用各级阅读设置选择的去噪预设。
        return SrQuality._('balanced', preset, 30);
    }
  }

  @override
  bool operator ==(Object other) =>
      other is SrQuality &&
      name == other.name &&
      preset == other.preset &&
      sharpness == other.sharpness &&
      family == other.family;

  @override
  int get hashCode => Object.hash(name, preset, sharpness, family);
}
