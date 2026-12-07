# Git 依赖接管与替换审计

English: [dependency_audit.en.md](dependency_audit.en.md) · [治理规则](dependencies.zh.md) · [机器可读清单](git_dependencies.json)

本文档记录 VeneraPlus 当前 Git 依赖的来源审查、定制理由与维护责任。完整 commit、仓库 URL、包路径与状态以机器可读清单 `docs/development/git_dependencies.json` 为准。

基线审计日期为 2026-09-30，后续依赖变更按章节追加。依赖表反映当前固定版本；下方历史验证保留原范围，不代表当前分支已重新完成同样的检查。清单的 `reviewed_on` 保留基线日期，不因文档校正而改为新的审计日期。

## 已完成的治理变更

- **移除 `flutter_to_debian`**：Debian 打包改用项目独立的 `debian/build.py` 脚本直接调用系统 `dpkg-deb` 工具，输出目录规范为 `build/linux/{x64,arm64}/release/debian`，连带移除仅打包使用的传递依赖 `mime_type`。CI 不再需要 `dart pub global activate -s git flutter_to_debian`。
- **建立机器可读清单与自动化检查器**：新增 `docs/development/git_dependencies.json` 清单与 `tool/check_git_dependencies.dart`。代码分析工作流在锁定依赖获取后运行检查器，严格校验所有直接依赖、传递 Git 包的 URL、ref、resolved-ref、包路径及锁文件一致性。
- **明确来源与责任边界**：本项目保持自有依赖策略与 `VeneraPlus` 独立项目身份（代码仓库 `Venera-Plus`），保留 `venera-app` 来源固定 commit，不转向上游个人仓库；清单中的 `maintained-fork` 标识当前保留的定制分支，不代表本项目维护这些外部仓库；本项目维护者负责固定版本（pin）审查与兼容性把关。

## 每项 Git 依赖的审查结论

| 依赖 | 来源与版本 | 现状与替换要求 |
|---|---|---|
| `flutter_qjs` | `Venera-Works/Venera-flutter_qjs`；上游基线 `venera-app/flutter_qjs@8feae95` | 由 Venera-Works 独立维护源码与补丁，应用不再内嵌。保留 `0.3.7` 包版本、API、FFI ABI 和平台入口；替换需验证对象生命周期、Promise 与跨平台构建。 |
| `photo_view` | `venera-app/photo_view` (`a1255d1`) | 阅读器依赖定制的 `getInitialScale` 及手势/动画定位扩展。保留定制分支；替换需重新适配阅读器缩放、双页与自动阅读。 |
| `scrollable_positioned_list` | `venera-app/flutter.widgets` (`09e756b`) | 包含阅读器专用的 `scrollControllerCallback` 与 `scrollBehavior` 回调支持。保留定制分支；替换需验证长章节跳页与滚动同步。 |
| `desktop_webview_window` | `venera-app/flutter_desktop_webview` (`7801fc5`) | 包含桌面端代理、Linux libsoup 与 Windows ARM64 适配。许可证待核实（license-review）；替换前需评估清晰授权方案。 |
| `flutter_inappwebview` | `venera-app/flutter_inappwebview` (`3ef899b`) | 6.2.0-beta.3 分支并修复 `GraphicsContext` 释放泄漏，连同 6 个平台子包共同锁定。整仓保留；替换需验证网页登录、Cookie、代理及销毁重建。 |
| `webdav_client` | `venera-app/webdav_client` (`2f669c9`) | 包含底层 `RHttpAdapter` 适配器集成、认证、重定向及目录处理。保留定制分支；替换需验证 native rhttp 网络传输。 |
| `flutter_saf` | `venera-app/venera-prime` 的 `packages/flutter_saf` (`a5545b17d6a7f4c18f0d612239b56de624cd5738`) | 同名 `0.0.1` 插件，源自 `venera-app/flutter_saf` 的 `fe182cdf40e5fa6230f451bc1d643b860f610d13`。保留许可证待核实（license-review）状态；SAF 修复与验证边界见下文。 |
| `flutter_7zip` | `venera-app/flutter_7zip` (`b333447`) | 7z/CB7 导入与 ZIP 回退核心依赖。许可证待核实（license-review）；先保留固定 commit，评估等价实现。 |
| `lodepng_flutter` | `venera-app/lodepng_flutter` (`ac7d05dde32e8d728102a9ff66e6b55f05d94ba1`) | 固定版本包含 NDK r28 构建适配，图片处理链路依赖其原生 PNG 编码。许可证待核实（license-review）；替换需验证大图编码性能与内存生命周期。 |

## QuickJS 独立仓库维护（2026-11-17）

源码与补丁迁至 [Venera-Works/Venera-flutter_qjs](https://github.com/Venera-Works/Venera-flutter_qjs)，本地工作副本为 `cache/Venera-flutter_qjs`，原 `packages/flutter_qjs` 已移除。该仓库由本项目所属组织维护，是其他保留第三方来源依赖之外的明确例外。

保留此前回移的 TypedData 引用扫描优化、QuickJS-NG 核心补丁和 Apple 版本文件路径修正，来源及完整提交见独立仓库的 [UPSTREAM.md](https://github.com/Venera-Works/Venera-flutter_qjs/blob/6db68c29e7c26c81502c4b4c95275a2644770c2a/UPSTREAM.md)。应用通过 Git 依赖固定 `6db68c29e7c26c81502c4b4c95275a2644770c2a`，声明、锁文件和来源清单同步。

## SAF 来源更新（2026-11-12）

- 最初将依赖固定在 Prime 提交 `056a419` 的 `packages/flutter_saf` 子目录。插件版本为 `0.0.1`，Android 注册类为 `org.pkuism.flutter_saf.FlutterSafPlugin`。
- 对比起点为 `venera-app/flutter_saf` 的 `fe182cdf40e5fa6230f451bc1d643b860f610d13`。原 Prime 提交 `63d3710` 与 `6987ccf` 的修复涵盖目录句柄数组复制后释放、JNI 线程附着与解除、完整 tree URI 和真实 document ID、未知时间与文本/stat 支持、写入错误传播及仅在 Provider 明确不支持 `rwt` 时回退 `wt`。旧 ExternalStorage 虚拟路径仍兼容，新路径保留 Provider authority。[包内来源说明](https://github.com/venera-app/venera-prime/blob/a5545b17d6a7f4c18f0d612239b56de624cd5738/packages/flutter_saf/UPSTREAM.md)
- 安全相关变化包括子树边界与路径穿越检查、按 URI 引用计数、句柄 finalizer 更新以及错误传播；没有把失败读取、列表查询或写入解释为成功。应用适配在 isolate 中按路径重新打开文件，并保留普通文件系统的符号链接保护。没有自行提交上游 PR；采用上述固定修复。回滚须一起还原依赖、锁文件、清单与调用方，并先确认没有依赖新 Provider URI 的存量配置。
- 已核对包内 `LICENSE` 仍为 `TODO: Add your license here.`；Prime 仓库的许可证不能据此认定已解决该插件来源授权问题，`license-review` 保持不变。
- 已以 `pub.dev` 和项目 FVM 成功执行 `fvm flutter pub get --enforce-lockfile`，保留其余锁定版本。本次未执行构建、analyze、测试或格式化；Android 真机的持久授权、第三方 Provider、离线恢复、扫描压力、JNI 生命周期、写入拒绝和 EPUB 内容完整性仍需平台验证。Prime 文档中的测试结果仅为上游证据，不能视为 VeneraPlus 已验证。
- 2026-12-07 上游重建仓库后，依赖改为固定到 v2.8.1 对应的提交。新旧提交的插件目录具有相同的 Git 树哈希 `fa65ca9e36c0f3f531a0d1bc40ed5c0d693705fc`。[固定版本的插件目录](https://github.com/venera-app/venera-prime/tree/a5545b17d6a7f4c18f0d612239b56de624cd5738/packages/flutter_saf)


## 验证事实与边界说明

以下是基线审计保留的历史验收记录，不是本次文档更新的执行结果。当前验证命令与按模块选择检查的规则见[构建与开发](build.zh.md#质量检查)；历史 WSL 记录不构成本机使用 WSL 的授权。

- **Debian 打包**：在 WSL Debian GNU/Linux 环境下运行 `test_debian_package.py`，6/6 项测试通过，包含真实系统 `dpkg-deb` 对 amd64 与 arm64 架构安装包的生成、解包、ELF64 架构检查与 dpkg 真实版本排序。注意：此项验证基于测试 fixture bundle，不构成真实 Linux 桌面 GUI 运行的充分证明。
- **依赖检查器**：本地与 CI 执行 `dart tool/check_git_dependencies.dart`，输出 `inventory matches declarations and lockfile`，零错误。
- **锁文件一致性**：使用指定的 Flutter 3.41.4 环境，以 `pub.dev` 官方源成功执行 `flutter pub get --enforce-lockfile`，严格保留全部锁定版本。
- **静态分析与代码门禁**：项目结构 import 门禁完全通过；`flutter analyze` 无错误、无警告（包含 24 条既有遗留 info，不宣称绝对无警告 clean lint）。
- **未验证项目**：本轮未在真实 Android 物理机/SAF 真实环境、真实 Linux 桌面运行或线上 GitHub Actions 执行构建，文档不宣称这些环境已经过验证。
