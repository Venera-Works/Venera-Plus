<div align="center">
  <img src="assets/readme_logo.png" alt="VeneraPlus" width="200" />

  # VeneraPlus

  ![Flutter](https://img.shields.io/badge/Flutter-3.41.4-02569B?logo=flutter&logoColor=white&style=flat-square)
  [![Release](https://img.shields.io/github/v/release/Venera-Works/Venera-Plus?label=Release&color=10B981&style=flat-square)](https://github.com/Venera-Works/Venera-Plus/releases/latest)
  ![License](https://img.shields.io/badge/License-GPL--3.0-10B981?style=flat-square)
</div>

VeneraPlus 是一款跨平台开源漫画阅读器，支持在手机、平板与电脑上统一管理并阅读**本地漫画**、**网盘漫画库**与**自定义扩展源**。

## 核心功能

- **本地书架管理**：支持导入图片文件夹、`ZIP / CBZ`、`7Z / CB7`、`PDF` 与图片型 `EPUB`。其中 `ZIP / CBZ / PDF / EPUB` 默认保留原文件，支持多卷自动聚合、多版本切换与自建虚拟分类。
- **网盘按需阅读**：内置多网盘与 WebDAV 支持（百度网盘、夸克、115、123 云盘、OneDrive、Google Drive、WebDAV），无需整包下载即可按页流式阅读云端目录与归档，也可将原文件下载到本地离线阅读。
- **舒适阅读体验**：提供单页、双页等高配对、纵向连续滚动、瀑布流与自动翻页模式；支持条漫左右边距调节、长按查看原图、章节按卷话编号排序与单页图片收藏。
- **收藏、刮削与追踪**：支持两级本地收藏夹、跨库聚合搜索与独立阅读时长统计；连接 **Bangumi** 后可自动或手动刮削作品元数据，并在读完章节后同步阅读进度。
- **多端同步与归档**：通过网盘或 WebDAV 同步设置、收藏、阅读进度与统计数据，也支持将本地漫画单独打包备份到云端。

## 下载安装

当前最新正式版为 **v3.2.5**，完整变更说明见 [GitHub Releases](https://github.com/Venera-Works/Venera-Plus/releases/latest)：

| 平台 | 安装包下载与选择说明 |
|---|---|
| Android 手机 / 平板 | 绝大多数新设备选 [arm64-v8a](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/VeneraPlus-3.2.5-android-arm64-v8a.apk)；旧款 32 位设备选 [armeabi-v7a](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/VeneraPlus-3.2.5-android-armeabi-v7a.apk)；模拟器或 x86 设备选 [x86_64](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/VeneraPlus-3.2.5-android-x86_64.apk)；不确定架构时下载 [通用版](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/VeneraPlus-3.2.5-android.apk) |
| Windows | [安装版（.exe）](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/VeneraPlus-3.2.5-windows-installer.exe) 或解压即用的 [便携版（.zip）](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/VeneraPlus-3.2.5-windows-portable.zip) |
| macOS | Apple 芯片（M 系列）选 [arm64 DMG](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/VeneraPlus-3.2.5-macos-arm64.dmg)；Intel 芯片选 [x86_64 DMG](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/VeneraPlus-3.2.5-macos-x86_64.dmg) |
| Linux | Ubuntu / Debian：[.deb（x64）](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/venera-plus_3.2.5_amd64.deb)、[.deb（ARM64）](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/venera-plus_3.2.5_arm64.deb)<br>Arch Linux：[.pkg.tar.zst（x64）](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/venera-plus-3.2.5-45-x86_64.pkg.tar.zst) |
| iPhone / iPad | [.ipa 安装包](https://github.com/Venera-Works/Venera-Plus/releases/download/v3.2.5/VeneraPlus-ios-3.2.5%2B45.ipa)（需使用自备工具签名安装） |

> [!NOTE]
> 发布页底部的 `Source code` 为项目源代码，安装使用请下载上表对应系统的安装包。

## 快速上手

1. **阅读本地漫画**：进入「书库 → 本地漫画 → 导入」，选择漫画文件夹、压缩包、PDF 或图片型 EPUB 即可入库阅读。
2. 要**连接网盘漫画库**，先在「设置 → 网盘账号」登录网盘或添加 WebDAV，再到「设置 → 漫画源 → 云端漫画库」点击「添加」并选择漫画目录，之后即可在「发现」页切换并浏览该书库（按需阅读归档需服务端支持 HTTP Range）。
3. **添加网站漫画源**：进入「设置 → 漫画源 → 网站源」点击添加，导入自备的源脚本，随后可在「发现」浏览或通过顶栏「搜索」跨源查找。
4. **定制主页**。新安装默认使用现代风格，主页显示全部本地收藏并开启「显示继续阅读」。在主页右上角「更多 → 收藏夹」可改选指定收藏夹，也可在「设置 → 界面 → 主页收藏夹」解绑。升级保留原有设置。
5. **连接 Bangumi**。在「设置 → Bangumi」连接账号。新安装默认开启「读完章节后同步进度」和「自动获取元数据」，可分别关闭。

## 同步、备份与迁移

跨设备同步和手动备份各有独立入口。

| 功能入口 | 用途说明 |
|---|---|
| **设置 → 同步** | 通过网盘或 WebDAV 同步设置、收藏夹、阅读进度、阅读统计与已装漫画源（不含本地漫画文件），支持手动、实时与定时三种模式 |
| **设置 → 备份 → 漫画文件 → 归档设置** | 将本地漫画独立打包备份至网盘或 WebDAV（正文 CBZ 与封面、元数据分文件保存），从「已备份漫画」下载恢复 |
| **设置 → 备份 → 应用数据** | 通过「导出备份」或「恢复备份」生成或恢复 `.venera` 备份包，适合离线备份、换机迁移，或从旧版 Venera 迁移数据 |

> [!IMPORTANT]
> 从云端下载同步会用远端快照覆盖本机的设置、收藏与阅读记录；`.venera` 快照内包含网盘授权与站点登录信息，请仅保存在受信任的存储位置。

## 文档与反馈

- **使用指南**：[本地导入与云端目录规范](docs/user/import_comic.zh.md) · [下载与缺页补下载](docs/user/downloads.zh.md) · [多网盘连接设置](docs/user/multi_cloud.zh.md) · [应用数据同步](docs/user/data_sync.zh.md) · [换源与 Bangumi](docs/user/bangumi_groups.zh.md) · [完整文档索引](docs/README.md)
- 提交**问题反馈**前，可在「设置 → 调试 → 运行日志」右上角导出日志，前往 [GitHub Issues](https://github.com/Venera-Works/Venera-Plus/issues) 提交系统环境、应用版本、复现步骤与日志文件（第三方漫画源自身的内容或失效问题请联系对应源作者）。
- **构建与贡献**：项目基于 **Flutter 3.41.4** 开发，详见[构建与开发指南](docs/development/build.zh.md)与[贡献指南](CONTRIBUTING.md)。

## 许可与致谢

本项目基于 [GPL-3.0](LICENSE) 许可证开源。感谢 [venera-app/venera](https://github.com/venera-app/venera)、[CyrilPeng/Venera-Next](https://github.com/CyrilPeng/Venera-Next)、[venera-app/venera-prime](https://github.com/venera-app/venera-prime) 与 [OpenList](https://github.com/OpenListTeam/OpenList) 的开源贡献。
