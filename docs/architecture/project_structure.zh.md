# 项目结构约定

[English](project_structure.en.md) · [返回文档索引](../README.md)

本文档定义 `lib/` 与 `test/` 的目录分层、功能域入口和模块依赖方向，用于指导新增功能、重构迁移与代码审查。

## 顶层目录分层

依赖方向严格自上而下（上层可依赖下层对外入口，下层严禁反向依赖上层）：

| 目录 | 层级定位与职责边界 | 关键依赖约束 |
|---|---|---|
| `lib/app_runtime/` | **运行时组装层**：启动初始化（`init.dart`）、无头命令（`headless.dart`）、Android 下载前台服务绑定、Windows 全局快捷键与跨功能域回调注入 | 对外统一经 `app_runtime.dart` 暴露；除 `main.dart` 外任何模块不得依赖本层 |
| `lib/app_shell/` | **应用壳层**：主导航容器（`main_page.dart`）、首页（`home_page.dart`）、书库容器（`library_page.dart`）与本地鉴权页（`auth_page.dart`） | 对外统一经 `app_shell.dart` 暴露；`features/`、`routing/` 及底层模块不得反向依赖本层 |
| `lib/routing/` | **路由与外部入口适配层**：将纯业务数据目标、Deep Link、系统文本分享、设置出口及桌面/移动 WebView 适配转换为具体页面跳转 | 作为薄适配层解耦页面跳转，避免业务模型直接耦合具体页面实现 |
| `lib/features/` | **业务功能域层**：按业务领域归集状态、数据模型、仓储服务、页面与域内专用组件 | 外部模块优先通过各域 `<domain>.dart` 稳定入口引用，禁止直连内部实现文件 |
| `lib/components/` | **通用 UI 组件层**：跨多个功能域复用的基础控件与弹窗封装 | 仅服务单一业务域的组件应放回对应 `features/<domain>/`；不得依赖 `features/` |
| `lib/network/` | **通用网络与远端存储层**：HTTP 请求、缓存、Cookie、通用分块下载、`webdav.dart` 以及 `remote_storage/`（统一网盘/OpenList/WebDAV 访问、Range 缓存与限流调度） | 不得依赖 `features/`；具体业务下载任务与界面保留在所属功能域 |
| `lib/foundation/` | **跨领域应用基建层**：`App` 单例（`app.dart`）、配置持久化（`appdata.dart`）、异步队列、日志、翻译与简繁转换、基础文件系统（`file_system.dart`）、平台文件交互与 SAF 代理（`file_interaction.dart`）、通用图片加载基类与通用扩展（`extensions.dart`） | 最底层基础能力，不得依赖任何业务功能域或壳层 |
| `pages/` · `utils/` | **已退场历史目录** | 严禁重新新增任何 Dart 源码；新页面按职责归入 `app_shell/` 或 `features/<domain>/`，新工具归入 `foundation/` 或对应业务域 |

### 基础工具与 UI 扩展引用约定

- **`foundation/app.dart` 职责收窄**：仅作为 `App` 单例入口，不再 re-export `context.dart` 或 `widget_utils.dart`。任何文件使用 `BuildContext`、`Widget`、`TextStyle` 或 `Color` 扩展时，必须显式导入 `foundation/context.dart` 或 `foundation/widget_utils.dart`；未实际访问 `App` 单例的文件不应为获取 UI 扩展而导入 `foundation/app.dart`。
- **文件能力职责分离**：纯路径处理、文件名清洗、目录复制与体积格式化直接引用 `foundation/file_system.dart`；系统文件/目录选择器、保存对话框、分享与 Android SAF `IOOverrides` 统一引用 `foundation/file_interaction.dart`。
- **通用 Dart 扩展**：统一通过 `foundation/extensions.dart` 导入，禁止绕过入口直接引用 `foundation/extensions/` 下的子文件。

## `lib/features` 业务功能域

新增功能域时推荐采用以下目录形态（目录边界以业务归属为准，不强制每个域都同时包含数据层与页面层）：

```text
lib/features/<domain>/
  <domain>.dart          # 对外稳定导出入口（export-only）
  <domain>_page.dart
  ...
test/features/<domain>/
  <domain>_test.dart
```

### 功能域职责与稳定入口一览

| 功能域 | 核心职责 | 对外稳定入口 |
|---|---|---|
| `ai/` | OpenAI 兼容服务管理、本机配置、模型列表与对话请求 | `features/ai/ai.dart` |
| `app_update/` | 版本更新检测、Release 说明与平台安装包匹配、Android APK 下载与调起安装 | `features/app_update/app_update.dart` |
| `bangumi/` | Bangumi 令牌连接、条目绑定、话/卷进度回传、评分编辑与本地退避重试队列 | `features/bangumi/bangumi.dart` |
| `comic_details/` | 漫画详情页及章节列表、评论、收藏面板、封面查看器与缩略图预览 | `features/comic_details/comic_details.dart` |
| `comic_source/` | JS 漫画源模型、解析器、脚本安装事务、JS 数据桥接、分类与标签翻译 | `features/comic_source/comic_source.dart` |
| `comic_storage/` | 本地目录、CBZ 与云端书库共用的归档元数据解析、图片扩展名规则与目录结构识别 | `features/comic_storage/comic_storage.dart` |
| `comic_widgets/` | 跨功能域复用的漫画卡片、列表与评分控件（状态与封面 Provider 由 `app_runtime` 注入） | `features/comic_widgets/comic_widgets.dart` |
| `discovery/` | 统一发现页 `ExplorePage`（支持双能力源左右滑动切换浏览/分类）、分类列表与排行榜 | `features/discovery/discovery.dart` |
| `favorites/` | 首页绑定收藏视图（`ReadingFavoritesView`）、两级本地收藏夹、网络收藏及共享追更状态模型（`comic_update_state.dart`） | `features/favorites/favorites.dart` |
| `follow_updates/` | 自动与手动追更检查服务、并发请求队列及更新汇总（供首页、收藏页与无头模式共用） | `features/follow_updates/follow_updates.dart` |
| `history/` | 阅读记录、独立阅读时长统计（`reading_stats` 表）、历史页面与单页图片收藏数据管理 | `features/history/history.dart` |
| `image_favorites/` | 单页图片收藏列表、画廊视图与大图查看界面 | `features/image_favorites/image_favorites.dart` |
| `local_comics/` | 本地书库、虚拟分类、章节图/归档/云端原件下载引擎，以及多格式导入导出与分卷模型 | `features/local_comics/local_comics.dart`、`import_export/import_export.dart` |
| `reader/` | 阅读器主页面、排版视图、手势、章节完成通知、剪贴板写图与音量键监听 | `features/reader/reader.dart` |
| `remote_library/` | 网盘与 WebDAV 在线漫画库的目录扫描、分卷聚合、整理预览与执行、元数据刮削、按需阅读与后台 Isolate 索引 | `features/remote_library/remote_library.dart` |
| `search/` | 搜索首页、单源结果页、跨库聚合搜索及本地/云端共用的查询与多标签过滤规则 | `features/search/search.dart` |
| `settings/` | 设置主导航（偏好/内容/数据/服务/系统五组十八项，见[设置入口](../README.md#设置入口)）及通用设置控件 | `features/settings/settings.dart` |
| `storage/` | 统一网盘与 WebDAV 账号管理、网页登录授权、令牌导入及远端目录选择器 UI | `features/storage/storage.dart` |
| `sync/` | `.venera` 应用数据同步、顶栏 `SyncActionButton`、手动数据迁移与本地漫画归档云备份 | `features/sync/sync.dart` |

### 远程漫画库边界说明

- **严格入口封装**：外部代码统一通过 `features/remote_library/remote_library.dart` 访问 `RemoteLibrary` 前缀类型，扫描器、元数据管线与仓储实现全部封装在域内。
- **职责拆分与常驻 Isolate**：`remote_library_engine.dart` 负责漫画源适配与调度并复用 `comic_storage/` 规则；`remote_library_repository.dart` 通过常驻后台 Isolate 独占持有 `remote_library.db` 连接并自动完成旧库迁移。
- **渐进发布与兼容**：目录扫描先发布作品摘要、后台补全元数据、按需解析分卷；列表通知自动合并并在重载期间补刷；旧版 `sourceKey` 与设置键保持向后兼容。

## 应用壳层与运行时组装

### `lib/app_shell`

- `main_page.dart`：挂载 **主页**、**书库**、**发现**、**设置** 四个一级导航及全局顶栏（同步按钮、搜索按钮、主页右侧菜单）。
- `home_page.dart`：承载 `ReadingFavoritesView` 展示绑定的本地收藏夹，提供下拉刷新、右侧快速拖动条与右下角阅读记录快捷入口。
- `library_page.dart`：聚合 **漫画收藏**、**本地漫画**、**单页收藏** 与 **阅读记录** 四个子栏，记忆上次停留分栏与各自滚动位置，并通过 `NestedScrollView` 协调顶部分栏显隐与工具栏吸顶。
- `auth_page.dart`：启动与切回前台时使用的本地应用锁鉴权页。

### `lib/app_runtime`

- `init.dart`：串并联初始化核心基础设施与数据库，并完成**跨功能域解耦接线**（如将漫画源保存与历史变更接到 `DataSync`、将远程库注册为运行时漫画源、将阅读器章节读完事件接到本地追更确认与 Bangumi 进度上传，以及向 `comic_widgets` 注入卡片状态与封面 Provider）。
- `android_downloads.dart`：将现有 `LocalManager` 下载队列绑定至 Android 前台服务与通知栏控制，不额外创建第二套下载引擎。
- `windows_hotkey.dart`：组装 Windows 主窗口全局隐藏/呼出热键及其本机配置文件读写。
- `headless.dart`：命令行 `--headless` 批处理入口。

## 测试目录组织

常规单元与 Widget 测试镜像 `lib/` 目录结构：

- `lib/features/<domain>/` → `test/features/<domain>/`
- `lib/foundation/`、`lib/network/`、`lib/components/`、`lib/app_runtime/`、`lib/routing/`、`tool/` → `test/` 下同名目录
- `test/support/`：跨测试共享辅助工具（如 `sqlite.dart` 原生可用性探测）；真实文件/数据库异步等待复用 `test/widget_test_io.dart`。

平台与原生集成测试单独存放：
- `test/integration/` 与 `test/driver/`：设备级集成测试场景（如 `platform_smoke.dart`）与宿主端截图/产物校验驱动（如 `platform_smoke_driver.dart`），入口文件刻意省略 `_test.dart` 后缀以避免被常规 `flutter test --coverage` 收集。
- `test/native/` 与 `windows/tests/`：分别供 Android Gradle/JUnit 与 Windows C++/CTest 执行原生层测试。执行参数详见[构建与开发 — 质量检查](../development/build.zh.md#质量检查)。

## 结构边界自动门禁

`.github/scripts/check_structure_imports.py` 会在本地与 CI 中扫描 `lib/` 下所有 `import / export / part`，拦截以下违规依赖（可通过 `--print-feature-dependencies` 查看功能域间依赖统计）：

1. **禁止恢复已退场路径**：禁止在 `lib/pages/` 或 `lib/utils/` 下新增任何 Dart 文件。
2. **禁止逆向跨层依赖**：业务域与基础层不得依赖 `app_shell/`；除 `main.dart` 外不得依赖 `app_runtime/`；`foundation/`、`network/`、`components/` 不得依赖 `features/`。
3. **禁止绕过解耦契约直连**：
   - `features/comic_source/` 不得直接依赖 `history/`、`sync/` 或 `remote_library/`（共享历史契约走 `foundation/history_contract.dart`，运行时联动由 `app_runtime/` 注入）。
   - `features/comic_widgets/` 不得直接依赖 `favorites/`、`history/` 或 `local_comics/`。
4. **禁止绕过功能域稳定入口与恢复 `part` 大文件**：外部代码不得直接导入已建立稳定入口的功能域内部文件（其中 `remote_library/` 全量内部文件受严格保护）；`reader`、`settings`、`history`、`favorites`、`comic_details`、`comic_source`、`image_favorites` 已拆分的独立实现文件不得退回 `part / part of` 形态。
5. **禁止间接混用 `app.dart` 扩展桶**：各受控目录中未实际使用 `App` 单例的文件不得通过 `foundation/app.dart` 间接获取 UI 扩展。

## 结构迁移检查清单

1. 使用 `git mv` 移动源码与对应测试文件以保留 Git 历史，并更新相关 `import`。
2. 使用 `rg` 全仓检索确认旧路径无残留引用。
3. 运行 `python .github/scripts/check_structure_imports.py` 确认零架构违规。
4. 对修改的 `.dart` 文件执行 `fvm dart format` 及格式校验，并按影响范围运行针对性的 `fvm flutter analyze` 与 `fvm flutter test`。
5. 若存在用户可见差异，仅写入 `CHANGELOG.md` 的「未发布」章节；仅在用户明确要求时执行 Git 提交操作。
