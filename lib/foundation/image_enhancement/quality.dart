import 'backend.dart';

/// 只保留当前实际启用的参数，避免改动未使用的自定义值时重启增强任务。
class SrQuality {
  const SrQuality._(
    this.name,
    this.preset,
    this.sharpness, [
    this.family,
    this.packageFamily,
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
  // 安装前也要校验切换到官方 Real-CUGAN 包后会选用的模型族。
  final String? packageFamily;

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
        final useFamily =
            read('srEngine') == 'realcugan' &&
            (read('srRealcuganModels') ?? '') == '';
        return SrQuality._(
          'custom',
          preset,
          strength is int ? strength.clamp(0, 100) : 30,
          useFamily ? family : null,
          family,
        );
      default:
        // 老设置没有画质键，均衡档沿用原来各级阅读设置的去噪选择。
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
