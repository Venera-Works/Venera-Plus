# 文档索引

[English](README.en.md) · [返回仓库首页](../README.md)

本文档是 `docs/` 目录的中文总入口。除实验记录外，所有正式文档均按 `topic.zh.md` / `topic.en.md` 提供中英文双版本。

> [!NOTE]
> 文档内容与当前分支源码保持同步，可能包含尚未随正式版发布的改动；各已发布版本的功能范围请参阅根目录 [更新日志](../CHANGELOG.md)。

## 用户与命令行指南

- **[本地漫画导入与云端格式规范](user/import_comic.zh.md)**（[English](user/import_comic.en.md)）：本地目录、压缩包、PDF、图片型 EPUB 导入规则，分卷聚合、元数据格式与漫画归档备份。
- **[下载与缺页补下载](user/downloads.zh.md)**（[English](user/downloads.en.md)）：云端漫画原件下载、按图片下载、缺页容错与断点续传。
- **[多网盘存储](user/multi_cloud.zh.md)**（[English](user/multi_cloud.en.md)）：连接百度、夸克、115、123、OneDrive、Google Drive 与 WebDAV，管理云端漫画库与限流策略。
- **[应用数据同步](user/data_sync.zh.md)**（[English](user/data_sync.en.md)）：跨设备快照同步、手动导入导出、追更状态合并与关键词屏蔽规则。
- **[漫画换源与 Bangumi 同步](user/bangumi_groups.zh.md)**（[English](user/bangumi_groups.en.md)）：跨源替换收藏漫画、连接 Bangumi 同步阅读进度与配置镜像服务。
- **[自动阅读与阅读信息](user/automatic_reading.zh.md)**（[English](user/automatic_reading.en.md)）：自动翻页、双页配对、条漫翻页、查看原图、阅读统计与性能诊断。
- **[条漫左右边距](user/reader_width.zh.md)**（[English](user/reader_width.en.md)）：纵向条漫与瀑布流的边距调节及图片加载宽度适配。
- **[无头命令模式](user/headless.zh.md)**（[English](user/headless.en.md)）：通过命令行自动执行数据同步、漫画源脚本更新与追更检查。

## 设置入口

主导航默认显示 **主页**、**书库**、**发现** 与 **设置**。在「设置 → 外观」中可隐藏不常用的入口、将「设置」移至左下角，或在主导航中单独显示「阅读记录」。设置页分为四组，共 12 项。

| 分组 | 页面 | 主要管理内容 |
|---|---|---|
| **偏好** | 常规 · 外观 · 阅读 | 语言、应用锁、窗口快捷键；主题配色与卡片状态角标；全局阅读排版与翻页参数 |
| **内容** | 书库 · 发现 · 漫画源 | 快速收藏与历史保留期；发现页布局、搜索源与关键词屏蔽；网站扩展源与云端漫画库管理 |
| **数据** | 同步 · 存储 · 阅读统计 | 网盘账号、应用数据同步、漫画归档备份、Bangumi 连接与本地 `.venera` 导入导出；本地漫画路径、下载设置与缓存清理；累计阅读时长与排行 |
| **系统** | 网络 · 高级 · 关于 | 代理与自定义 DNS；运行日志查看导出、调试开关与漫画源重载；版本检查、更新渠道与下载渠道 |

在「设置 → 外观 → 界面风格」中可选择「经典」或「现代」。新安装和升级后默认使用「经典」。切换立即生效，只保存在本机，不改变主题模式、主题颜色、漫画卡片布局或阅读偏好。可随时切回「经典」。

「设置 → 阅读」中的全局开关「点击漫画直接阅读」默认关闭。开启后，点击漫画卡片可直接续读，优先使用已完整下载的本地副本。此开关优先于「设置 → 书库」中的「点击收藏项行为」，关闭后原有设置仍然生效。

在 Android 的「设置 → 阅读」中开启「音量键滚动界面」后，可用音量键上下滚动当前页面，也可进一步开启「长按音量上键返回」。两项默认关闭。阅读器内由「使用音量键翻页」独立控制，关闭翻页后，音量键只调节系统音量。

在「设置 → 阅读」中开启「墨水屏显示」后，界面使用灰阶并减少导航、弹窗和阅读工具栏动画。漫画图像保留原色，翻页闪屏仅适用于画廊模式。

「设置 → 关于」中的「启动时检查更新」默认开启，升级时保留已保存的选择。可独立选择更新渠道（稳定版或 Beta 版）和下载渠道（默认 GitHub，可选 Gitee）。自动和手动检查、发布说明及安装包均来自所选下载渠道。若镜像尚未同步或访问失败，可手动切换渠道再检查。应用不会自动下载或安装更新。

> [!TIP]
> 下载任务队列可从「书库 → 本地漫画」顶栏的「下载中」按钮直接打开。

## 开发 API

- **[漫画源开发说明](api/comic_source.zh.md)**（[English](api/comic_source.en.md)）：编写 JavaScript 漫画源扩展的模型结构、章节顺序契约与调试流程。
- **[JavaScript API](api/js.zh.md)**（[English](api/js.en.md)）：QuickJS 运行时内置的网络、HTML 解析、编解码加解密、图片处理与 UI 交互接口参考。
- **[最小漫画源示例](examples/minimal_source.js)**：可直接参考的最小扩展模板（使用虚构示例域名）。

## 架构和结构

- **[项目结构约定](architecture/project_structure.zh.md)**（[English](architecture/project_structure.en.md)）：`lib/` 与 `test/` 目录职责边界、功能域稳定入口与模块依赖约束。

## 开发和构建

- **[构建与开发](development/build.zh.md)**（[English](development/build.en.md)）：FVM 环境配置、原生预编译依赖准备、质量门禁、各平台打包与发布流程。
- **[依赖治理](development/dependencies.zh.md)**（[English](development/dependencies.en.md)）：关键原生依赖版本边界、Git 依赖锁定规范与升级审查清单。
- **[Git 依赖接管与替换审计](development/dependency_audit.zh.md)**（[English](development/dependency_audit.en.md)）：各定制 Git 依赖的来源审查、补丁范围与后续维护策略。

## 实验和任务跟踪

- [图片增强实验](experiments/image_enhancement.zh.md)
- [CopyManga 图片请求兼容性技术预研](experiments/copy_manga_compatibility.zh.md)
- [VeneraPlus 品牌与应用身份迁移计划](experiments/venera_plus_identity_migration.zh.md)

## 目录约定与维护原则

| 子目录 | 内容定位 | 语言要求 |
|---|---|---|
| `user/` | 面向用户的操作说明、文件格式规范与 CLI 用法 | 中英文双版本 |
| `api/` | 扩展开发指南与脚本运行时接口文档 | 中英文双版本 |
| `architecture/` | 源码目录划分、模块边界与依赖规范 | 中英文双版本（中文为默认维护入口） |
| `development/` | 本地开发、构建打包、测试与故障排查 | 中英文双版本（中文为默认维护入口） |
| `examples/` | API 文档引用的最小代码示例 | 中英文共用，代码注释使用简体中文 |
| `experiments/` | 技术预研、实验方案与迁移记录 | 仅维护中文，不作为正式功能承诺 |

- **精简首页**：根目录 `README.md` 只保留最核心的功能概览、下载入口与上手指引，详细说明统一放入 `docs/`。
- **双语同步**：除 `experiments/` 外，更新功能行为、默认值或界面路径时应同步维护 `.zh.md` 与 `.en.md`；以中文版本为首要基准，并核对内部链接与章节锚点。
- **事实为准**：依赖版本以 `pubspec.yaml`、`pubspec.lock` 与原生锁文件为准；不将历史测试输出当作当前分支的实时验证结论。
- **合规边界**：漫画源相关文档仅描述扩展接口与运行时契约，严禁提供、推荐、维护或验证任何第三方漫画源。
