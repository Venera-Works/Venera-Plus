import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera_plus/components/window_hotkey_scope.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/sync/sync.dart' show BackupConfig;
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';
import 'package:venera_plus/foundation/translations.dart';

enum SettingsDestination {
  general,
  appearance,
  cards,
  reader,
  library,
  search,
  blocking,
  sources,
  storage,
  sync,
  backup,
  readingStats,
  accounts,
  bangumi,
  ai,
  network,
  advanced,
  about,
}

/// 设置页与搜索共用标题。定位只依赖条目标识，不依赖当前语言或搜索词。
enum SettingEntry {
  language(
    SettingsDestination.general,
    'Language',
    'Basics',
    '跟随系统 跟隨系統 简体中文 繁体中文 簡體中文 繁體中文 英文 英语 英語 English Simplified Chinese Traditional Chinese System',
  ),
  initialPage(
    SettingsDestination.general,
    'Startup Page',
    'Basics',
    '首页 启动页 启动页面 首屏 主页 书库（恢复上次位置） 漫画收藏 发现/浏览 发现/分类 '
        '首頁 書庫（還原上次位置） 漫畫收藏 探索/瀏覽 探索/分類 Home Library (restore last) Comic Favorites Explore / Browse Explore / Categories',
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
    'Keys',
    '老板键 隐藏窗口 快捷键 hotkey 全局隐藏 恢复窗口 全局隐藏／恢复快捷键 全域隱藏／還原快捷鍵',
  ),
  interfaceVolumeKeys(
    SettingsDestination.general,
    'Scroll interface with volume keys',
    'Keys',
    '音量键滚动 滚动界面',
  ),
  volumeUpLongPressBack(
    SettingsDestination.general,
    'Hold Volume Up to go back',
    'Keys',
  ),
  interfaceStyle(
    SettingsDestination.appearance,
    'Interface style',
    'Theme',
    '现代 经典 現代 經典 modern classic 界面风格 外观',
  ),
  themeMode(
    SettingsDestination.appearance,
    'Theme Mode',
    'Theme',
    '跟随系统 跟隨系統 深色模式 浅色模式 淺色模式 暗色模式 夜间模式 夜間模式 System Dark Light Night mode',
  ),
  themeColor(
    SettingsDestination.appearance,
    'Theme Color',
    'Theme',
    '配色 跟随系统 跟隨系統 红色 紅色 粉色 紫色 绿色 綠色 橙色 蓝色 藍色 System Red Pink Purple Green Orange Blue',
  ),
  navigationEntryManagement(
    SettingsDestination.appearance,
    'Navigation entry management',
    'Navigation',
    '底栏 侧栏 导航栏 隐藏入口 导航入口管理 隐藏主页 隐藏书库 隐藏发现 導覽入口管理',
  ),
  settingsNavigationPosition(
    SettingsDestination.appearance,
    'Settings position',
    'Navigation',
    '左下角 正常位置 设置位置 設定位置 Normal position Bottom left',
  ),
  showHistoryEntry(
    SettingsDestination.appearance,
    'Show history entry',
    'Navigation',
    '阅读记录 主导航 阅读历史 显示历史记录 历史记录入口 顯示歷史記錄',
  ),
  navigationHome(
    SettingsDestination.appearance,
    'Home',
    'Primary navigation',
    '主页入口 隐藏主页',
  ),
  navigationLibrary(
    SettingsDestination.appearance,
    'Library',
    'Primary navigation',
    '书库入口 隐藏书库',
  ),
  navigationExplore(
    SettingsDestination.appearance,
    'Explore',
    'Primary navigation',
    '发现入口 隐藏发现',
  ),
  navigationHomeDataSync(
    SettingsDestination.appearance,
    'Data Sync',
    'Home actions',
    '主页同步按钮',
  ),
  navigationHomeSearch(
    SettingsDestination.appearance,
    'Search',
    'Home actions',
    '主页搜索按钮',
  ),
  navigationLibraryFavorites(
    SettingsDestination.appearance,
    'Comic Favorites',
    'Library entries',
    '书库收藏入口',
  ),
  navigationLibraryLocal(
    SettingsDestination.appearance,
    'Local Comics',
    'Library entries',
    '书库本地漫画入口',
  ),
  navigationLibraryImageFavorites(
    SettingsDestination.appearance,
    'Image Favorites',
    'Library entries',
    '单页收藏 书库图片收藏',
  ),
  navigationLibraryHistory(
    SettingsDestination.appearance,
    'Reading Records',
    'Library entries',
    '书库阅读记录 书库历史 显示阅读记录',
  ),
  navigationExploreBrowse(
    SettingsDestination.appearance,
    'Browse',
    'Explore entries',
    '发现浏览入口',
  ),
  navigationExploreCategories(
    SettingsDestination.appearance,
    'Categories',
    'Explore entries',
    '发现分类入口',
  ),
  homeFolder(
    SettingsDestination.appearance,
    'Home folder',
    'Home',
    '首页收藏夹 绑定收藏夹 绑定全部 全部收藏夹 全部收藏 绑定文件夹 选择文件夹 新建文件夹 新建收藏夹 设为主页显示 取消主页显示 '
        '綁定收藏夾 綁定資料夾 選擇資料夾 建立資料夾 新增收藏夾',
  ),
  homeResume(
    SettingsDestination.appearance,
    'Show continue reading',
    'Home',
    '继续阅读 继续看 接着看 续读 續讀 繼續閱讀 continue reading',
  ),
  explorePages(
    SettingsDestination.appearance,
    'Explore Pages',
    'Explore',
    '浏览页面排序 发现排序 浏览页面 瀏覽頁面',
  ),
  categoryPages(
    SettingsDestination.appearance,
    'Category Pages',
    'Explore',
    '分类页面排序 发现分类 分类页面 分類頁面',
  ),
  directOpenComic(
    SettingsDestination.cards,
    'Default opening action',
    'Comic taps',
    '点击漫画直接阅读 直接续读 点击卡片时 点击封面 打开漫画 查看详情 跳过详情 点开漫画 點擊漫畫直接閱讀 點擊卡片時 點擊封面 查看詳情 續讀 Card taps Tap comics to read directly view details resume',
  ),
  onClickFavorite(
    SettingsDestination.cards,
    'Local favorites',
    'Comic taps',
    '点击收藏项行为 点击卡片时 主页收藏 点击封面 收藏直接阅读 查看详情 跟随默认 续读 點擊收藏項行為 點擊卡片時 收藏直接閱讀 查看詳情 Card taps Favorite tap action read directly view details follow default',
  ),
  comicDisplayMode(
    SettingsDestination.cards,
    'Card style',
    'Style',
    '详细 简略 简洁 詳細 簡潔 Brief Detailed',
  ),
  comicTileScale(
    SettingsDestination.cards,
    'Card scale',
    'Style',
    '大小 缩放 卡片缩放 封面大小 卡片縮放',
  ),
  comicListDisplayMode(
    SettingsDestination.cards,
    'List loading mode',
    'Style',
    '分页 无限滚动 连续滚动 翻页 列表加载方式 分頁 連續捲動 清單載入方式 Paging Continuous',
  ),
  favoriteLayout(
    SettingsDestination.cards,
    'Favorites layout',
    'Layouts',
    '收藏显示模式 收藏画廊 收藏列数 列表 画廊列数 自动列数 2列 3列 4列 5列 6列 '
        '收藏顯示模式 收藏畫廊 自動欄數 列數 2欄 3欄 4欄 5欄 6欄 Gallery List Auto columns',
  ),
  historyLayout(
    SettingsDestination.cards,
    'History layout',
    'Layouts',
    '阅读记录显示模式 历史记录布局 历史画廊 列表 画廊列数 自动列数 2列 3列 4列 5列 6列 '
        '閱讀記錄顯示模式 歷史畫廊 自動欄數 列數 2欄 3欄 4欄 5欄 6欄 Gallery List Auto columns',
  ),
  showFavoriteStatusOnTile(
    SettingsDestination.cards,
    'Show favorite status',
    'Status Badges',
    '收藏角标 显示收藏状态 顯示收藏狀態',
  ),
  showHistoryStatusOnTile(
    SettingsDestination.cards,
    'Show reading history',
    'Status Badges',
    '历史进度 阅读记录角标 显示阅读记录 顯示閱讀記錄',
  ),
  showDetailedReadingProgress(
    SettingsDestination.cards,
    'Show detailed reading progress',
    'Status Badges',
    '总页数 总章节数 阅读进度 显示详细阅读进度 顯示詳細閱讀進度',
  ),
  showUpdateStatusOnTile(
    SettingsDestination.cards,
    'Show update status',
    'Status Badges',
    '追更提示 新章节 显示更新提示 顯示更新提示',
  ),
  deviceSettings(
    SettingsDestination.reader,
    'Enable device specific settings',
    'Settings scope',
    '全局默认 本机设置 阅读设置范围 启用此设备特定设置 啟用此裝置特定設定',
  ),
  readerMode(
    SettingsDestination.reader,
    'Reading mode',
    'Layout',
    '瀑布流 条漫 连续滚动 画廊 阅读方向 从左到右 从右到左 从上到下 默认阅读模式 '
        '條漫 連續捲動 畫廊 閱讀方向 從左到右 從右到左 從上到下 '
        'Waterfall Gallery Continuous (Left to Right) (Right to Left) (Top to Bottom)',
  ),
  readerScreenPicNumberForLandscape(
    SettingsDestination.reader,
    'Landscape images per screen',
    'Layout',
    '双页 横屏 多图 雙頁 橫螢幕 多圖 double page',
  ),
  readerScreenPicNumberForPortrait(
    SettingsDestination.reader,
    'Portrait images per screen',
    'Layout',
    '双页 竖屏 多图 雙頁 直螢幕 多圖 double page',
  ),
  showSingleImageOnFirstPage(
    SettingsDestination.reader,
    'Single image on first page',
    'Layout',
    '首页单页 封面 首屏单页显示 首屏單頁顯示',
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
    '左右交换 拆分双页时交换顺序 分割雙頁時交換順序',
  ),
  limitImageWidth(
    SettingsDestination.reader,
    'Limit image width',
    'Layout',
    '条漫 限宽 瀑布流',
  ),
  readerSideMargin(
    SettingsDestination.reader,
    'Side margins (each side)',
    'Layout',
    '留白 条漫 边距',
  ),
  enableTapToTurnPages(
    SettingsDestination.reader,
    'Tap to turn pages',
    'Controls',
    '关闭点击翻页 反转点击翻页 单手模式 单手翻页 跟随阅读方向 反转方向 '
        '關閉點擊翻頁 反轉點擊翻頁 單手模式 單手翻頁 跟隨閱讀方向 反轉方向 '
        'Reverse tap to turn pages Off Follow reading direction Reverse direction One-handed mode',
  ),
  enablePageAnimation(
    SettingsDestination.reader,
    'Page animation',
    'Controls',
    '页面动画 頁面動畫',
  ),
  enableDoubleTapToZoom(
    SettingsDestination.reader,
    'Double tap to zoom',
    'Controls',
  ),
  enableTurnPageByVolumeKey(
    SettingsDestination.reader,
    'Turn page by volume keys',
    'Controls',
    '使用音量键翻页 使用音量鍵翻頁',
  ),
  readerScrollSpeed(
    SettingsDestination.reader,
    'Mouse scroll speed',
    'Controls',
    '滚轮 触控板 瀑布流',
  ),
  autoPageTurningInterval(
    SettingsDestination.reader,
    'Auto page turning interval',
    'Auto Reading',
    '自动阅读 自动翻页 时间 秒 自动翻页间隔 自動翻頁間隔',
  ),
  autoReadingSkipUnavailableImages(
    SettingsDestination.reader,
    'Skip unavailable images during automatic reading',
    'Auto Reading',
    '自动跳过 缺页 自动阅读时跳过不可用图片 自動閱讀時跳過不可用圖片',
  ),
  autoReadingImageWaitSeconds(
    SettingsDestination.reader,
    'Unavailable image wait time',
    'Auto Reading',
    '自动阅读等待 不可用图片等待时间 不可用圖片等待時間',
  ),
  autoReadingKeepScreenOn(
    SettingsDestination.reader,
    'Keep screen on during automatic reading',
    'Auto Reading',
    '自动阅读时保持屏幕常亮 自動閱讀時保持螢幕常亮',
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
    '时钟 电池 在阅读器中显示时间和电量信息 在閱讀器中顯示時間和電量資訊',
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
    '分辨率 像素 显示图片像素尺寸 顯示圖片像素尺寸',
  ),
  readerBrightness(
    SettingsDestination.reader,
    'Night dimming',
    'Display',
    '夜间调暗 阅读亮度 夜间模式 夜间调光 閱讀亮度 夜間模式 夜間調光 Reader brightness Night mode',
  ),
  reverseChapterOrder(
    SettingsDestination.reader,
    'Chapter order',
    'Chapters',
    '反转默认章节顺序 反轉預設章節順序 原始顺序 原始順序 原始倒序 按卷号、话号升序 按卷号、话号降序 '
        '依卷號、話號升冪 依卷號、話號降冪 Reversed source order Volume and chapter ascending descending Reverse default chapter order',
  ),
  showChapterDividers(
    SettingsDestination.reader,
    'Show chapter dividers',
    'Chapters',
    '瀑布流 章节分隔线 跨章节提示 显示章节交界提示 顯示章節交界提示',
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
    '章节末尾显示评论 章節末尾顯示評論',
  ),
  preloadImageCount(
    SettingsDestination.reader,
    'Number of images preloaded',
    'Image',
    '预读 预加载 缓存图片 预加载图片数量 預載入圖片數量',
  ),
  customImageProcessing(
    SettingsDestination.reader,
    'Custom Image Processing',
    'Image',
    '图片处理脚本 图像处理',
  ),
  enableCustomImageProcessing(
    SettingsDestination.reader,
    'Enable image processing',
    'Custom Image Processing',
    '脚本开关 Enable 启用 啟用',
  ),
  eInkRefreshEnabled(
    SettingsDestination.reader,
    'E-Ink display',
    'E-Ink',
    '墨水屏 电子墨水 eink 灰阶 刷新 闪屏 墨水屏显示 電子紙顯示',
  ),
  eInkRefreshInterval(
    SettingsDestination.reader,
    'Flash every',
    'E-Ink',
    '刷新间隔页数 闪屏间隔 墨水屏 刷新間隔頁數 閃屏間隔 Refresh interval',
  ),
  eInkRefreshDuration(
    SettingsDestination.reader,
    'Refresh flash duration',
    'E-Ink',
    '刷新闪烁时长 刷新閃爍時長',
  ),
  eInkRefreshStyle(
    SettingsDestination.reader,
    'Refresh flash style',
    'E-Ink',
    '黑色 白色 先白后黑 先白後黑 黑屏 白屏 闪屏颜色 閃屏顏色 刷新闪烁样式 刷新閃爍樣式 White then black',
  ),
  localFavoritesFirst(
    SettingsDestination.library,
    'Show local favorites first',
    'Favorites panel',
  ),
  autoCloseFavoritePanel(
    SettingsDestination.library,
    'Auto close favorite panel after operation',
    'Favorites panel',
    '操作后自动关闭收藏面板 操作後自動關閉收藏面板',
  ),
  quickFavorite(
    SettingsDestination.library,
    'Quick favorite folder',
    'Manage favorites',
    '长按收藏 长按快速收藏 默认收藏夹 長按收藏 長按快速收藏 Quick Favorite',
  ),
  newFavoriteAddTo(
    SettingsDestination.library,
    'Add new favorite to',
    'Manage favorites',
    '列表顶部 列表頂部 列表底部 末尾 置顶 新收藏添加位置 新收藏新增位置 Top of list Bottom of list',
  ),
  moveFavoriteAfterRead(
    SettingsDestination.library,
    'Reorder after reading',
    'Manage favorites',
    '阅读时调整排序 阅读后移动收藏 最近阅读 排序 置顶 置底 保持原位 移至顶部 移至底部 閱讀時調整排序 閱讀後移動收藏 移至頂部 '
        'Reorder when reading Move favorite after reading Keep position Move to top Move to bottom',
  ),
  networkFavoritePages(
    SettingsDestination.library,
    'Network Favorite Pages',
    'Manage favorites',
    '网络收藏页面 排序 網路收藏頁面',
  ),
  cleanUnavailableLocalFavorites(
    SettingsDestination.library,
    'Clean unavailable local favorites',
    'Manage favorites',
    '失效收藏 删除收藏 清理无效本地收藏 清理無效本機收藏',
  ),
  historyRetentionDays(
    SettingsDestination.library,
    'Retention period',
    'Reading Records',
    '保留天数 清理阅读记录 阅读历史 自动清理历史记录 自动清理阅读记录 删除历史 清除阅读记录 清除历史记录 永久保留 Auto Clear History Keep forever 自動清理歷史記錄',
  ),
  searchSources(
    SettingsDestination.search,
    'Manage search sources',
    'Search Sources',
    '搜索源 排序 启用搜索源 Search Sources 搜尋源',
  ),
  defaultSearchTarget(
    SettingsDestination.search,
    'Default Search Target',
    'Search Sources',
    '聚合搜索 自动选择首个可用源 默认搜索目标 自動選擇首個可用來源 預設搜尋目標 Aggregated Automatic (first available)',
  ),
  aggregateSearchMode(
    SettingsDestination.search,
    'Aggregated search scope',
    'Aggregated search',
    '全部源 自选源 聚合搜索范围 全部來源 自選來源 自選源 聚合搜尋範圍 All sources Custom sources',
  ),
  aggregateSources(
    SettingsDestination.search,
    'Selected sources',
    'Aggregated search',
    '自选源 自选搜索源 聚合搜索来源 聚合源',
  ),
  autoAddLanguageFilter(
    SettingsDestination.search,
    'Auto Language Filters',
    'Filters',
    '自动语言筛选 搜索语言 自動語言篩選 中文 英语 日语 英語 日語 Chinese English Japanese',
  ),
  comicKeywordBlocking(
    SettingsDestination.blocking,
    'Comic keyword blocking',
    '',
    '关键词屏蔽 黑名单 过滤 漫画关键词屏蔽 漫畫關鍵字封鎖 包含文字 独立词 獨立詞 标签完全匹配 標籤完全比對 '
        '区分大小写 區分大小寫 Contains text Whole word Exact tag Case sensitive',
  ),
  commentKeywordBlocking(
    SettingsDestination.blocking,
    'Comment keyword blocking',
    '',
    '关键词屏蔽 黑名单 过滤 评论关键词屏蔽 評論關鍵字封鎖 包含文字 独立词 獨立詞 '
        '区分大小写 區分大小寫 Contains text Whole word Case sensitive',
  ),
  websites(
    SettingsDestination.sources,
    'Website Sources',
    '',
    '漫画源 源仓库 插件 扩展 导入源 网站源登录 登录 更新源 检查源更新',
  ),
  cloudLibraries(
    SettingsDestination.sources,
    'Cloud Comic Libraries',
    '',
    '云漫画 云端漫画库 网盘 挂载 webdav 在线漫画库 识别目录',
  ),
  libraryUpdates(
    SettingsDestination.sources,
    'Automatic library updates',
    '',
    '自动更新 自动扫描 更新间隔 刷新间隔 网盘扫描',
  ),
  reloadComicSources(
    SettingsDestination.sources,
    'Reload Comic Sources',
    '',
    '重新加载漫画源 高级 重载漫画源配置 重新載入漫畫來源設定',
  ),
  storagePath(
    SettingsDestination.storage,
    'Storage Path',
    'Local Comics',
    '下载路径 存储目录 本地漫画路径 下载位置 存储路径 儲存路徑',
  ),
  changeStoragePath(
    SettingsDestination.storage,
    'Change Storage Path',
    'Local Comics',
    '迁移 搬家 更改下载目录 更改存储路径 變更儲存路徑',
  ),
  downloadThreads(
    SettingsDestination.storage,
    'Concurrent image downloads',
    'Downloads',
    '并发下载 下载并发 线程数 多线程 下载线程数 Download Threads 下載執行緒數',
  ),
  skipUnavailableDownloadImages(
    SettingsDestination.storage,
    'Skip unavailable images when downloading',
    'Downloads',
    '缺页 容错 跳过失败 图片下载 下载时跳过不可用图片 下載時略過不可用圖片',
  ),
  cacheUsage(
    SettingsDestination.storage,
    'Cache Size',
    'Cache',
    '缓存占用 缓存大小 快取大小',
  ),
  cacheLimit(
    SettingsDestination.storage,
    'Cache Limit',
    'Cache',
    '缓存上限 缓存大小 容量 限制 cacheSize',
  ),
  clearCache(
    SettingsDestination.storage,
    'Clear Cache',
    'Cache',
    '清理缓存 清除缓存 删除缓存 清空缓存 释放空间',
  ),
  appDataSync(
    SettingsDestination.sync,
    'Sync location',
    'Sync destination',
    'webdav 云同步 跨设备 上传 下载 恢复 数据同步 syncRemoteLocation 应用数据同步 同步目录 同步账号 App Data Sync 應用程式資料同步',
  ),
  syncTiming(
    SettingsDestination.sync,
    'Sync Timing',
    'Sync schedule',
    '自动同步 定时同步 同步间隔 手动同步 实时同步 同步方式 同步时间 '
        '自動同步 定時同步 同步間隔 手動同步 即時同步 同步時間 WebDAV Manual Scheduled Real-time Sync interval',
  ),
  exclusions(
    SettingsDestination.sync,
    'Advanced field exclusions',
    'Advanced',
    '排除字段 跳过字段 skip setting fields 不同步 高级字段排除 進階欄位排除',
  ),
  exportAppData(
    SettingsDestination.backup,
    'Export App Data',
    'App data',
    '备份 导出数据 venera 导出应用数据 匯出應用資料',
  ),
  importAppData(
    SettingsDestination.backup,
    'Import App Data',
    'App data',
    '还原 恢复 导入数据 venera picadata 导入应用数据 匯入應用資料',
  ),
  comicArchiveBackup(
    SettingsDestination.backup,
    'Archive settings',
    'Comic files',
    '漫画备份 网盘 恢复 webdav cbz backupRemoteLocation 漫画归档备份 漫画文件备份 漫畫歸檔備份 Comic archive backup',
  ),
  browseBackups(
    SettingsDestination.backup,
    'Browse Backed-up Comics',
    'Comic files',
    '恢复备份 还原 浏览已备份漫画 瀏覽已備份漫畫',
  ),
  clearReadingStats(
    SettingsDestination.readingStats,
    'Clear reading statistics',
    '',
    '清空统计 清除阅读时长',
  ),
  accounts(
    SettingsDestination.accounts,
    'Cloud Accounts',
    '',
    '网盘账户 添加账号 百度 夸克 115 123 webdav onedrive googledrive 添加网盘账号 网盘授权 云盘账号',
  ),
  bangumi(
    SettingsDestination.bangumi,
    'Bangumi Access Token',
    'Account',
    '追番 追更 进度 bgm 连接 登录 访问令牌 Bangumi',
  ),
  bangumiAutoSync(
    SettingsDestination.bangumi,
    'Automatically sync after completing a chapter',
    'Features',
    '同步进度 自动同步进度 追番',
  ),
  bangumiMetadata(
    SettingsDestination.bangumi,
    'Automatic metadata scraping',
    'Features',
    '元数据 自动获取元数据 刮削',
  ),
  bangumiServer(
    SettingsDestination.bangumi,
    'Bangumi server',
    'Server',
    '镜像 站点 服务器列表 网址列表 網址清單 Website list',
  ),
  aiOrganization(
    SettingsDestination.ai,
    'Cloud file organization',
    '',
    'AI整理 AI 整理 网盘整理 云端整理 漫画整理 分卷 重命名 移动文件 元数据 網盤整理 漫畫整理 重新命名 metadata rename organize',
  ),
  aiOrganizationHistory(
    SettingsDestination.ai,
    'Organization history',
    'Cloud file organization',
    '整理记录 整理紀錄 撤销 移动 撤回 復原 undo',
  ),
  aiProviders(
    SettingsDestination.ai,
    'Manage AI services',
    '',
    'AI 模型配置 AI model settings 添加服务 编辑服务 列出模型 接口 密钥 获取模型 测试连接 服務 金鑰 測試連線 OpenAI API key model endpoint',
  ),
  aiUsage(SettingsDestination.ai, 'AI usage', '', '用量统计 用量統計 请求次数 請求次數 token'),
  proxy(
    SettingsDestination.network,
    'Proxy',
    'Connection',
    'http 代理服务器 端口 手动代理 直连 系统代理 手動代理 直連 系統代理 Direct System Manual',
  ),
  dnsOverrides(
    SettingsDestination.network,
    'DNS Overrides',
    'Connection',
    'hosts 域名解析 DNS覆写 DNS覆寫',
  ),
  sni(
    SettingsDestination.network,
    'Server Name Indication',
    'Advanced',
    'sni 服务器名称指示',
  ),
  ignoreBadCertificate(
    SettingsDestination.network,
    'Ignore Certificate Errors',
    'Advanced',
    'https tls ssl 证书',
  ),
  logs(SettingsDestination.advanced, 'Logs', '', '日志 导出日志 调试'),
  jsEvaluator(
    SettingsDestination.advanced,
    'JS Evaluator',
    '',
    'javascript 脚本 调试',
  ),
  checkForUpdates(SettingsDestination.about, 'Check for updates', '', '版本更新'),
  checkUpdateOnStart(
    SettingsDestination.about,
    'Check for updates on startup',
    '',
    '自动更新',
  ),
  appUpdateChannel(
    SettingsDestination.about,
    'Update channel',
    '',
    '稳定版 测试版 穩定版 測試版 Stable Beta',
  ),
  appDownloadChannel(
    SettingsDestination.about,
    'Download channel',
    '',
    'github gitee 更新源 镜像 码云 安装包下载来源 下载渠道 下載管道',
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

  static SettingEntry forNavigation(NavigationEntry entry) => switch (entry) {
    NavigationEntry.home => navigationHome,
    NavigationEntry.library => navigationLibrary,
    NavigationEntry.explore => navigationExplore,
    NavigationEntry.homeDataSync => navigationHomeDataSync,
    NavigationEntry.homeSearch => navigationHomeSearch,
    NavigationEntry.libraryFavorites => navigationLibraryFavorites,
    NavigationEntry.libraryLocal => navigationLibraryLocal,
    NavigationEntry.libraryImageFavorites => navigationLibraryImageFavorites,
    NavigationEntry.libraryHistory => navigationLibraryHistory,
    NavigationEntry.exploreBrowse => navigationExploreBrowse,
    NavigationEntry.exploreCategories => navigationExploreCategories,
  };

  SettingEntry? get parent => switch (this) {
    enableCustomImageProcessing => customImageProcessing,
    navigationHome ||
    navigationLibrary ||
    navigationExplore ||
    navigationHomeDataSync ||
    navigationHomeSearch ||
    navigationLibraryFavorites ||
    navigationLibraryLocal ||
    navigationLibraryImageFavorites ||
    navigationLibraryHistory ||
    navigationExploreBrowse ||
    navigationExploreCategories => navigationEntryManagement,
    _ => null,
  };

  // 设置页、阅读侧栏和搜索都使用实际生效的阅读模式。
  bool readerVisible({
    required String mode,
    required dynamic Function(String) value,
  }) {
    final gallery = mode.startsWith('gallery');
    final vertical =
        mode == 'waterfallTopToBottom' || mode == 'continuousTopToBottom';
    late final landscape = value('readerScreenPicNumberForLandscape');
    late final portrait = value('readerScreenPicNumberForPortrait');
    late final canSplit =
        vertical || (gallery && (landscape == 1 || portrait == 1));
    return switch (this) {
      readerScreenPicNumberForLandscape ||
      readerScreenPicNumberForPortrait => gallery,
      showSingleImageOnFirstPage => gallery && (landscape > 1 || portrait > 1),
      splitDualPage => canSplit,
      splitDualPageInvert => canSplit && value('splitDualPage') == true,
      limitImageWidth || readerSideMargin => vertical,
      readerScrollSpeed =>
        mode.startsWith('continuous') || mode == 'waterfallTopToBottom',
      autoReadingImageWaitSeconds =>
        value('autoReadingSkipUnavailableImages') == true,
      eInkRefreshDuration ||
      eInkRefreshInterval ||
      eInkRefreshStyle => gallery && value('eInkRefreshEnabled') == true,
      showChapterDividers => mode == 'waterfallTopToBottom',
      showChapterCommentsAtEnd =>
        (mode == 'galleryLeftToRight' || mode == 'galleryRightToLeft') &&
            value('showChapterComments') == true,
      _ => true,
    };
  }

  bool get supported => switch (this) {
    authorizationRequired => !App.isLinux,
    windowHotkey => App.isWindows,
    interfaceVolumeKeys ||
    volumeUpLongPressBack ||
    enableTurnPageByVolumeKey => App.isAndroid,
    autoReadingKeepScreenOn => App.isMobile,
    _ => true,
  };

  bool visible(BuildContext context) {
    if (!supported) return false;
    final settings = appdata.settings;
    return switch (this) {
      windowHotkey => WindowHotkeyScope.maybeOf(context) != null,
      homeResume =>
        context.modernTheme != null &&
            historyEntryAvailable &&
            LocalFavoritesManager().readingFolder != null,
      volumeUpLongPressBack => settings['interfaceVolumeKeys'] == true,
      aggregateSources => settings['aggregateSearchMode'] == 'subset',
      changeStoragePath => LocalManager().storageCleanup == null,
      browseBackups => BackupConfig.fromSettings().isValid,
      _ =>
        destination != SettingsDestination.reader ||
            readerVisible(
              mode: settings.getDeviceReaderSetting('readerMode') as String,
              value: settings.getDeviceReaderSetting,
            ),
    };
  }

  /// 不替用户启用前置项。选项暂不可用时解释原因，并定位到当前可操作的控件。
  (SettingEntry, String)? prerequisite(BuildContext context) {
    final settings = appdata.settings;
    dynamic reader(String key) => settings.getDeviceReaderSetting(key);
    late final mode = reader('readerMode') as String;
    return switch (this) {
      homeResume when context.modernTheme == null => (
        interfaceStyle,
        'Requires the Modern interface',
      ),
      homeResume when !historyEntryAvailable => (
        showHistoryEntry,
        'Show a reading history entry first',
      ),
      homeResume => (homeFolder, 'Select a home folder first'),
      volumeUpLongPressBack => (
        interfaceVolumeKeys,
        'Enable volume key scrolling first',
      ),
      aggregateSources => (aggregateSearchMode, 'Choose Custom sources first'),
      browseBackups => (comicArchiveBackup, 'Set an archive location first'),
      changeStoragePath => (
        storagePath,
        'Resolve the pending storage migration first',
      ),
      readerScreenPicNumberForLandscape ||
      readerScreenPicNumberForPortrait => (readerMode, 'Available in Gallery'),
      showSingleImageOnFirstPage when mode.startsWith('gallery') => (
        readerScreenPicNumberForLandscape,
        'Use multiple images per screen in Gallery',
      ),
      showSingleImageOnFirstPage => (
        readerMode,
        'Use multiple images per screen in Gallery',
      ),
      splitDualPageInvert
          when splitDualPage.readerVisible(mode: mode, value: reader) =>
        (splitDualPage, 'Enable split dual pages first'),
      splitDualPage || splitDualPageInvert when mode.startsWith('gallery') => (
        readerScreenPicNumberForLandscape,
        'Use one image per screen in Gallery',
      ),
      splitDualPage || splitDualPageInvert => (
        readerMode,
        'Available in single-image Gallery or vertical scrolling',
      ),
      readerSideMargin || limitImageWidth => (
        readerMode,
        'Available in vertical Continuous and Waterfall',
      ),
      readerScrollSpeed => (
        readerMode,
        'Available in Continuous and Waterfall',
      ),
      autoReadingImageWaitSeconds => (
        autoReadingSkipUnavailableImages,
        'Enable skipping unavailable images first',
      ),
      eInkRefreshDuration || eInkRefreshInterval || eInkRefreshStyle =>
        !mode.startsWith('gallery')
            ? (readerMode, 'Available in Gallery with E-Ink enabled')
            : (eInkRefreshEnabled, 'Enable E-Ink first'),
      showChapterDividers => (readerMode, 'Available in Waterfall'),
      showChapterCommentsAtEnd =>
        mode == 'galleryLeftToRight' || mode == 'galleryRightToLeft'
            ? (showChapterComments, 'Enable chapter comments first')
            : (
                readerMode,
                'Available in horizontal Gallery with comments enabled',
              ),
      _ => null,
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
