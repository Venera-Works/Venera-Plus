import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera_plus/components/window_hotkey_scope.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/engines.dart';
import 'package:venera_plus/foundation/translations.dart';

enum SettingsDestination {
  general,
  appearance,
  reader,
  library,
  explore,
  sources,
  storage,
  sync,
  readingStats,
  network,
  ai,
  advanced,
  about,
}

/// 设置页与搜索共用标题。定位只依赖条目标识，不依赖当前语言或搜索词。
enum SettingEntry {
  language(SettingsDestination.general, 'Language', 'Basics'),
  initialPage(
    SettingsDestination.general,
    'Startup Page',
    'Basics',
    '首页 启动页 home',
  ),
  authorizationRequired(
    SettingsDestination.general,
    'App Lock',
    'Security',
    '生物识别 指纹 人脸 解锁 biometrics',
  ),
  windowHotkey(
    SettingsDestination.general,
    'Global hide/restore shortcut',
    'Window',
    '老板键 隐藏窗口 快捷键 hotkey',
  ),
  interfaceStyle(
    SettingsDestination.appearance,
    'Interface style',
    'Theme',
    '现代 经典 現代 經典 modern classic',
  ),
  themeMode(
    SettingsDestination.appearance,
    'Theme Mode',
    'Theme',
    '暗色 深色 浅色 夜间 dark light',
  ),
  themeColor(SettingsDestination.appearance, 'Theme Color', 'Theme', '配色'),
  navigationEntryManagement(
    SettingsDestination.appearance,
    'Navigation entry management',
    'Theme',
    '底栏 侧栏 导航栏 隐藏入口',
  ),
  settingsNavigationPosition(
    SettingsDestination.appearance,
    'Settings position',
    'Theme',
    '左下角',
  ),
  showHistoryEntry(
    SettingsDestination.appearance,
    'Show history entry',
    'Theme',
    '阅读记录',
  ),
  comicDisplayMode(SettingsDestination.appearance, 'Card style', 'Comic Cards'),
  comicTileScale(
    SettingsDestination.appearance,
    'Card scale',
    'Comic Cards',
    '大小 缩放',
  ),
  comicListDisplayMode(
    SettingsDestination.appearance,
    'List loading mode',
    'Comic Cards',
    '分页 无限滚动',
  ),
  showFavoriteStatusOnTile(
    SettingsDestination.appearance,
    'Show favorite status',
    'Status Badges',
  ),
  showHistoryStatusOnTile(
    SettingsDestination.appearance,
    'Show reading history',
    'Status Badges',
  ),
  showDetailedReadingProgress(
    SettingsDestination.appearance,
    'Show detailed reading progress',
    'Status Badges',
  ),
  showUpdateStatusOnTile(
    SettingsDestination.appearance,
    'Show update status',
    'Status Badges',
  ),
  deviceSettings(
    SettingsDestination.reader,
    'Enable device specific settings',
    'Scope',
    '设备独立设置',
  ),
  readerMode(
    SettingsDestination.reader,
    'Reading mode',
    'Layout',
    '瀑布流 条漫 连续 画廊 阅读方向 从左到右 从右到左 连续滚动 waterfall gallery continuous',
  ),
  readerScreenPicNumberForLandscape(
    SettingsDestination.reader,
    'Landscape images per screen',
    'Layout',
    '双页 横屏 多图',
  ),
  readerScreenPicNumberForPortrait(
    SettingsDestination.reader,
    'Portrait images per screen',
    'Layout',
    '双页 竖屏 多图',
  ),
  showSingleImageOnFirstPage(
    SettingsDestination.reader,
    'Single image on first page',
    'Layout',
  ),
  splitDualPage(
    SettingsDestination.reader,
    'Split dual pages',
    'Layout',
    '双页 对开 切割 拆页',
  ),
  splitDualPageInvert(
    SettingsDestination.reader,
    'Swap split dual page order',
    'Layout',
  ),
  limitImageWidth(SettingsDestination.reader, 'Limit image width', 'Layout'),
  readerSideMargin(
    SettingsDestination.reader,
    'Side margins (each side)',
    'Layout',
    '留白 条漫 边距',
  ),
  enableTapToTurnPages(
    SettingsDestination.reader,
    'Tap to turn Pages',
    'Controls',
  ),
  reverseTapToTurnPages(
    SettingsDestination.reader,
    'Reverse tap to turn Pages',
    'Controls',
  ),
  oneHandedMode(SettingsDestination.reader, 'One-handed mode', 'Controls'),
  directOpenComic(
    SettingsDestination.reader,
    'Tap comics to read directly',
    'Controls',
    '直接阅读 续读 点击卡片',
  ),
  enablePageAnimation(SettingsDestination.reader, 'Page animation', 'Controls'),
  enableDoubleTapToZoom(
    SettingsDestination.reader,
    'Double tap to zoom',
    'Controls',
  ),
  interfaceVolumeKeys(
    SettingsDestination.reader,
    'Scroll interface with volume keys',
    'Controls',
  ),
  volumeUpLongPressBack(
    SettingsDestination.reader,
    'Hold Volume Up to go back',
    'Controls',
  ),
  enableTurnPageByVolumeKey(
    SettingsDestination.reader,
    'Turn page by volume keys',
    'Controls',
  ),
  readerScrollSpeed(
    SettingsDestination.reader,
    'Mouse scroll speed',
    'Controls',
  ),
  autoPageTurningInterval(
    SettingsDestination.reader,
    'Auto page turning interval',
    'Auto Reading',
    '自动阅读 自动翻页 时间 秒',
  ),
  autoReadingSkipUnavailableImages(
    SettingsDestination.reader,
    'Skip unavailable images during automatic reading',
    'Auto Reading',
  ),
  autoReadingImageWaitSeconds(
    SettingsDestination.reader,
    'Unavailable image wait time',
    'Auto Reading',
  ),
  autoReadingKeepScreenOn(
    SettingsDestination.reader,
    'Keep screen on during automatic reading',
    'Auto Reading',
  ),
  showPageNumberInReader(
    SettingsDestination.reader,
    'Show Page Number',
    'Display',
  ),
  enableClockAndBatteryInfoInReader(
    SettingsDestination.reader,
    'Display time & battery info in reader',
    'Display',
  ),
  showSystemStatusBar(
    SettingsDestination.reader,
    'Show system status bar',
    'Display',
  ),
  showImagePixelDimensions(
    SettingsDestination.reader,
    'Show image pixel dimensions',
    'Display',
    '分辨率',
  ),
  readerBrightness(
    SettingsDestination.reader,
    'Reader brightness',
    'Display',
    '夜间调暗 亮度 night dimming',
  ),
  eInkRefreshEnabled(
    SettingsDestination.reader,
    'E-Ink display',
    'Display',
    '墨水屏 电子墨水 eink 灰阶 刷新 闪屏',
  ),
  eInkRefreshDuration(
    SettingsDestination.reader,
    'Refresh flash duration',
    'Display',
  ),
  eInkRefreshInterval(
    SettingsDestination.reader,
    'Refresh interval',
    'Display',
  ),
  eInkRefreshStyle(
    SettingsDestination.reader,
    'Refresh flash style',
    'Display',
  ),
  showChapterDividers(
    SettingsDestination.reader,
    'Show chapter dividers',
    'Chapters',
  ),
  reverseChapterOrder(
    SettingsDestination.reader,
    'Reverse default chapter order',
    'Chapters',
    '倒序',
  ),
  showChapterComments(
    SettingsDestination.reader,
    'Show Chapter Comments',
    'Chapters',
  ),
  showChapterCommentsAtEnd(
    SettingsDestination.reader,
    'Show Comments at Chapter End',
    'Chapters',
  ),
  srEnabled(
    SettingsDestination.reader,
    'Automatic AI 2×',
    'Compare page enhancements',
    '超分 超解析度 清晰增强 Crisp upscale',
  ),
  srEngine(
    SettingsDestination.reader,
    'Built-in upscaling models',
    'Compare page enhancements',
    '超分 超解析度 内置 內建 引擎 Anime4K CNN S Anime4K CNN L ACNet F8B4 ACNet F8B8',
  ),
  srExternalTools(
    SettingsDestination.reader,
    'External AI engines',
    'Compare page enhancements',
    '超分 超解析度 waifu2x Real-CUGAN CUNet UpConv Vulkan CLI',
  ),
  srOnDemand(
    SettingsDestination.reader,
    'Upscale high-resolution pages on demand',
    'Compare page enhancements',
  ),
  srQuality(
    SettingsDestination.reader,
    'Upscaling quality',
    'Compare page enhancements',
  ),
  srPreset(
    SettingsDestination.reader,
    'Denoising preset',
    'Compare page enhancements',
  ),
  srWaifu2xFamily(
    SettingsDestination.reader,
    'waifu2x model family',
    'Compare page enhancements',
    'CUNet UpConv Anime UpConv Photo 动漫 動漫 照片',
  ),
  srModelFamily(
    SettingsDestination.reader,
    'Real-CUGAN model family',
    'Compare page enhancements',
  ),
  srSharpness(
    SettingsDestination.reader,
    'Detail sharpening',
    'Compare page enhancements',
  ),
  preloadImageCount(
    SettingsDestination.reader,
    'Number of images preloaded',
    'Image',
    '预读 预加载 缓存图片',
  ),
  customImageProcessing(
    SettingsDestination.reader,
    'Custom Image Processing',
    'Image',
    '图片处理脚本 图像处理',
  ),
  enableCustomImageProcessing(
    SettingsDestination.reader,
    'Enable',
    'Custom Image Processing',
  ),
  localFavoritesFirst(
    SettingsDestination.library,
    'Show local favorites first',
    'Favorites',
  ),
  autoCloseFavoritePanel(
    SettingsDestination.library,
    'Auto close favorite panel after operation',
    'Favorites',
  ),
  newFavoriteAddTo(
    SettingsDestination.library,
    'Add new favorite to',
    'Favorites',
  ),
  moveFavoriteAfterRead(
    SettingsDestination.library,
    'Move favorite after reading',
    'Favorites',
  ),
  quickFavorite(SettingsDestination.library, 'Quick Favorite', 'Favorites'),
  onClickFavorite(
    SettingsDestination.library,
    'Favorite tap action',
    'Favorites',
  ),
  cleanUnavailableLocalFavorites(
    SettingsDestination.library,
    'Clean unavailable local favorites',
    'Favorites',
  ),
  historyRetentionDays(
    SettingsDestination.library,
    'Auto Clear History',
    'History',
    '保留天数 清理阅读记录 阅读历史',
  ),
  explorePages(SettingsDestination.explore, 'Explore Pages', 'Pages'),
  categoryPages(SettingsDestination.explore, 'Category Pages', 'Pages'),
  networkFavoritePages(
    SettingsDestination.explore,
    'Network Favorite Pages',
    'Pages',
  ),
  searchSources(SettingsDestination.explore, 'Search Sources', 'Search', '搜索源'),
  aggregateSearchMode(
    SettingsDestination.explore,
    'Aggregated search scope',
    'Search',
  ),
  defaultSearchTarget(
    SettingsDestination.explore,
    'Default Search Target',
    'Search',
  ),
  autoAddLanguageFilter(
    SettingsDestination.explore,
    'Auto Language Filters',
    'Search',
  ),
  comicKeywordBlocking(
    SettingsDestination.explore,
    'Comic keyword blocking',
    'Blocking',
    '关键词屏蔽 黑名单 过滤',
  ),
  commentKeywordBlocking(
    SettingsDestination.explore,
    'Comment keyword blocking',
    'Blocking',
    '关键词屏蔽 黑名单 过滤',
  ),
  websites(
    SettingsDestination.sources,
    'Website Sources',
    '',
    '漫画源 源仓库 插件 扩展 导入源',
  ),
  cloudLibraries(
    SettingsDestination.sources,
    'Cloud Comic Libraries',
    '',
    '云漫画 云端漫画库 网盘 挂载 webdav',
  ),
  accounts(
    SettingsDestination.sync,
    'Cloud Accounts',
    '',
    '网盘账户 添加账号 百度 夸克 115 123 webdav onedrive googledrive',
  ),
  appDataSync(
    SettingsDestination.sync,
    'App Data Sync',
    'Cloud Services',
    'webdav 云同步 跨设备 上传 下载 恢复 数据同步 syncRemoteLocation',
  ),
  comicArchiveBackup(
    SettingsDestination.sync,
    'Comic Archive Backup',
    'Cloud Services',
    '漫画备份 网盘 恢复 webdav cbz backupRemoteLocation',
  ),
  bangumi(
    SettingsDestination.sync,
    'Bangumi',
    'Progress Tracking',
    '追番 追更 进度 bgm',
  ),
  exportAppData(
    SettingsDestination.sync,
    'Export App Data',
    'Local Backup',
    '备份 导出数据 venera',
  ),
  importAppData(
    SettingsDestination.sync,
    'Import App Data',
    'Local Backup',
    '还原 恢复 导入数据 venera picadata',
  ),
  syncTiming(
    SettingsDestination.sync,
    'Sync Timing',
    'App Data Sync',
    '自动同步 同步模式 定时同步 同步间隔 手动同步 实时同步 webdav scheduled interval real-time',
  ),
  exclusions(
    SettingsDestination.sync,
    'Advanced field exclusions',
    'App Data Sync',
    '排除字段 跳过字段 skip setting fields',
  ),
  browseBackups(
    SettingsDestination.sync,
    'Browse Backed-up Comics',
    'Comic Archive Backup',
    '恢复备份 还原',
  ),
  storagePath(
    SettingsDestination.storage,
    'Storage Path',
    'Local Comics',
    '下载路径 存储目录 本地漫画路径 下载位置',
  ),
  changeStoragePath(
    SettingsDestination.storage,
    'Change Storage Path',
    'Local Comics',
    '迁移 搬家 更改下载目录',
  ),
  downloadThreads(
    SettingsDestination.storage,
    'Download Threads',
    'Downloads',
    '并发下载 下载并发 线程数 多线程',
  ),
  skipUnavailableDownloadImages(
    SettingsDestination.storage,
    'Skip unavailable images when downloading',
    'Downloads',
    '缺页 容错 跳过失败 图片下载',
  ),
  cacheUsage(SettingsDestination.storage, 'Cache Size', 'Cache', '缓存占用 缓存大小'),
  clearCache(
    SettingsDestination.storage,
    'Clear Cache',
    'Cache',
    '清理缓存 清除缓存 删除缓存 清空缓存 释放空间',
  ),
  cacheLimit(
    SettingsDestination.storage,
    'Cache Limit',
    'Cache',
    '缓存上限 缓存大小 容量 限制 cacheSize',
  ),
  proxy(SettingsDestination.network, 'Proxy', '', 'http 代理服务器 端口'),
  dnsOverrides(
    SettingsDestination.network,
    'DNS Overrides',
    '',
    'hosts sni 域名解析',
  ),
  ignoreBadCertificate(
    SettingsDestination.network,
    'Ignore Certificate Errors',
    '',
    'https tls ssl 证书',
  ),
  logs(SettingsDestination.advanced, 'Logs', 'Diagnostics', '日志 导出日志 调试'),
  reloadComicSources(
    SettingsDestination.advanced,
    'Reload Comic Sources',
    'Diagnostics',
  ),
  jsEvaluator(
    SettingsDestination.advanced,
    'JS Evaluator',
    'Developer',
    'javascript 脚本 调试',
  ),
  checkForUpdates(SettingsDestination.about, 'Check for updates', '', '版本更新'),
  checkUpdateOnStart(
    SettingsDestination.about,
    'Check for updates on startup',
    '',
  ),
  appUpdateChannel(
    SettingsDestination.about,
    'Update channel',
    '',
    '稳定版 beta 测试版',
  ),
  appDownloadChannel(
    SettingsDestination.about,
    'Download channel',
    '',
    'github gitee 更新源 镜像 码云',
  ),
  changelog(SettingsDestination.about, 'Changelog', '', '更新日志 版本历史'),
  github(SettingsDestination.about, 'GitHub', '');

  const SettingEntry(
    this.destination,
    this.titleKey,
    this.section, [
    this.aliases = '',
  ]);

  final SettingsDestination destination;
  final String titleKey;
  final String section;
  final String aliases;

  String get title => titleKey.tl;

  SettingEntry? get parent => switch (this) {
    syncTiming || exclusions => appDataSync,
    browseBackups => comicArchiveBackup,
    enableCustomImageProcessing => customImageProcessing,
    _ => null,
  };

  bool visible(BuildContext context) {
    final settings = appdata.settings;
    dynamic reader(String key) => settings.getDeviceReaderSetting(key);
    late final mode = reader('readerMode') as String;
    late final aiEnabled = reader('srEnabled') == true;
    late final quality = reader('srQuality');
    return switch (this) {
      authorizationRequired => !App.isLinux,
      windowHotkey =>
        App.isWindows && WindowHotkeyScope.maybeOf(context) != null,
      readerScreenPicNumberForLandscape ||
      readerScreenPicNumberForPortrait => mode.startsWith('gallery'),
      showSingleImageOnFirstPage =>
        mode.startsWith('gallery') &&
            (reader('readerScreenPicNumberForLandscape') > 1 ||
                reader('readerScreenPicNumberForPortrait') > 1),
      splitDualPageInvert => reader('splitDualPage') == true,
      readerSideMargin =>
        mode == 'waterfallTopToBottom' || mode == 'continuousTopToBottom',
      interfaceVolumeKeys || enableTurnPageByVolumeKey => App.isAndroid,
      volumeUpLongPressBack =>
        App.isAndroid && settings['interfaceVolumeKeys'] == true,
      readerScrollSpeed => mode.startsWith('continuous'),
      autoReadingImageWaitSeconds =>
        reader('autoReadingSkipUnavailableImages') == true,
      autoReadingKeepScreenOn => App.isMobile,
      eInkRefreshDuration ||
      eInkRefreshInterval ||
      eInkRefreshStyle => reader('eInkRefreshEnabled') == true,
      showChapterCommentsAtEnd =>
        (mode == 'galleryLeftToRight' || mode == 'galleryRightToLeft') &&
            reader('showChapterComments') == true,
      srExternalTools => ExternalCliImageEnhancer.supported,
      srOnDemand || srQuality => aiEnabled,
      srPreset => aiEnabled && (quality == 'balanced' || quality == 'custom'),
      srWaifu2xFamily =>
        aiEnabled &&
            quality == 'custom' &&
            SrEngines.selected == 'waifu2x' &&
            settings['srWaifu2xModels'] == '',
      srModelFamily =>
        aiEnabled &&
            quality == 'custom' &&
            SrEngines.selected == 'realcugan' &&
            settings['srRealcuganModels'] == '',
      srSharpness => aiEnabled && quality == 'custom',
      changeStoragePath => LocalManager().storageCleanup == null,
      _ => true,
    };
  }
}

/// 一次搜索只打开一次上层弹窗，切换布局、重建列表或关闭弹窗都不重复触发。
class SettingSearchRequest {
  SettingSearchRequest(this.target);
  final SettingEntry target;
  bool opened = false;
  bool located = false;
}

class SettingSearchScope extends InheritedWidget {
  const SettingSearchScope({
    required this.request,
    required super.child,
    super.key,
  });
  final SettingSearchRequest? request;

  static SettingSearchRequest? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SettingSearchScope>()?.request;

  @override
  bool updateShouldNotify(SettingSearchScope oldWidget) =>
      request != oldWidget.request;
}

extension SettingSearchAnchor on Widget {
  Widget markSetting(
    BuildContext context,
    SettingEntry entry, {
    VoidCallback? open,
  }) {
    final request = SettingSearchScope.of(context);
    if (request == null) return this;
    final isParent = request.target.parent == entry;
    if (!isParent && request.target != entry) return this;
    return _SettingHighlight(
      request: request,
      open: isParent ? open : null,
      child: this,
    );
  }
}

class _SettingHighlight extends StatefulWidget {
  const _SettingHighlight({
    required this.request,
    required this.child,
    this.open,
  });

  final SettingSearchRequest request;
  final Widget child;
  final VoidCallback? open;

  @override
  State<_SettingHighlight> createState() => _SettingHighlightState();
}

class _SettingHighlightState extends State<_SettingHighlight> {
  Timer? _timer;
  bool _active = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
  }

  Future<void> _reveal() async {
    if (!mounted) return;
    final request = widget.request;
    final open = widget.open;
    if (open != null ? request.opened : request.located) return;
    if (open != null) {
      request.opened = true;
    } else {
      request.located = true;
    }
    // 设置项随页面或分组一起构建，首次布局后即可定位屏幕外的条目。
    await Scrollable.ensureVisible(
      context,
      alignment: 0.45,
      duration: AnimationPolicy.disabledOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 230),
    );
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
    setState(() => _active = true);
    _timer = Timer(
      const Duration(milliseconds: 1550),
      () => setState(() => _active = false),
    );
    open?.call();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DecoratedBox(
    position: DecorationPosition.foreground,
    decoration: BoxDecoration(
      color: _active
          ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.16)
          : null,
    ),
    child: widget.child,
  );
}
