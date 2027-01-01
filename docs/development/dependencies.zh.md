# 依赖治理

[English](dependencies.en.md) · [机器可读清单](git_dependencies.json) · [替换审计](dependency_audit.zh.md) · [返回文档索引](../README.md)

本文定义 VeneraPlus 的直接依赖管理规范，重点约束非 `pub.dev` 官方源的定制 Git 依赖。`pubspec.lock` 仅保障构建可复现，不能替代依赖来源、定制补丁与安全维护责任记录。

## 基本准则

- **同步提交**：修改依赖声明时必须同时提交 `pubspec.yaml` 与 `pubspec.lock`。
- **官方源优先**：直接依赖优先采用 `pub.dev` 稳定版；引入任何 Git fork 均须记录明确原因。
- **固定不可变提交**：所有 Git 依赖必须锁定到完整 commit SHA，严禁指向默认分支、`main` 或 `HEAD`。
- **禁止绕过清单全局安装**：严禁在脚本或工作流中使用 `dart pub global activate -s git` 等方式绕过项目依赖清单安装 Git 工具（自动化检查器会直接拦截）。
- **升级必审**：升级依赖前必须核查上游变更说明、安全公告、开源许可证、各目标平台编译兼容性及回归测试；将 fork 发布至 `pub.dev` 并不能免除差异审计与上游同步责任。

## 关键原生与平台依赖边界

- **`sqlite3`（`3.5.2`，v3 架构）**：采用 Dart Build Hooks 机制分发预编译原生库并绑定 FFI，已彻底移除旧版 `sqlite3_flutter_libs` 插件与原生生成注册代码，不依赖系统全局 SQLite 库。
- **内置超分**直接使用锁文件中已有的 `hooks 2.0.2`、`code_assets 1.2.1` 和 `native_toolchain_c 0.19.2`。`hook/build.dart` 调用本机的目标平台 C 工具链，将项目自有的 C11 推理核心与固定权重头文件 `weights.h` 一起编译。运行 Flutter 测试也需要宿主平台的 C 工具链。其他原生依赖继续使用各自的预编译产物。维护者可用 [权重生成脚本](../../tool/prepare_sr_weights.py) 更新 Anime4K 和 Anime4KCPP 的 ACNet 权重，来源和 MIT 许可见 [原生超分许可文件](../../native/super_resolution/LICENSE)。
- **`dynamic_color`（固定 `1.8.1`）**：`1.9.0` 存在 AGP 8 构建回归，而 `2.0.2` 引入的 `material_ui ^1.0.0` 要求 Flutter >= 3.44 / Dart >= 3.12，与当前锁定的 Flutter `3.41.4` / Dart `3.11.1` 不兼容。
- **`rhttp`（`0.15.1`）与 `flutter_rust_bridge`（`2.11.1`）**：
  - **桥接版本绑定**：Dart 侧声明与 `dependency_overrides` 必须保持 `flutter_rust_bridge 2.11.1`（Dependabot 忽略其独立升级）；原生 Cargo 清单将桥接运行库与宏锁定至上游提交 `d59f05b6b0da3606933385f80cbd9e21cc35b59c`，在维持 `2.11.1` 协议的同时修复请求取消后的迟到回调崩溃。
  - **独立签名预编译**：原生产物由 `Venera-Works/Venera-rhttp` 编译签名发布（当前基线 [`precompiled_0e7b70128a35aba34bb796ae014a5924`](https://github.com/Venera-Works/Venera-rhttp/releases/tag/precompiled_0e7b70128a35aba34bb796ae014a5924)，Rust 工具链 `1.88.0`），`native/prebuilts/rhttp/` 下四份锁文件与资源仓库严格同步，缺失产物或验签失败直接终止构建。
  - **安全补丁锁定**：原生侧锁定 `bytes 1.11.1`、`rustls 0.23.46`、`rustls-webpki 0.103.14`、`time 0.3.47`、`quinn-proto 0.11.19`、`quinn-udp 0.5.16`、`url 2.5.9`、`form_urlencoded 1.2.3` 与 `cookie 0.18.3`（涵盖内存边界、TLS/CRL 校验、QUIC、URL 解析栈溢出 [RUSTSEC-2026-0592](https://rustsec.org/advisories/RUSTSEC-2026-0592.html) 及私有 Cookie [RUSTSEC-2026-0594](https://rustsec.org/advisories/RUSTSEC-2026-0594.html) 修复）。另锁定 `serde_json 1.0.157`，修复从 `Map` 反序列化 `RawValue` 时跳过 JSON 校验的问题（[RUSTSEC-2026-0649](https://rustsec.org/advisories/RUSTSEC-2026-0649.html)）。
- **`image`（`4.13.1`）与 `archive`（`4.7.1`）**：本地 ZIP/CBZ 的 Dart 兜底解压以 Latin-1 保留旧编码文件名原始字节，优先尝试 UTF-8 解码，失败回退 GBK 恢复，并显式启用 `throwOnError: true` 确保损坏压缩包不会静默吞错。
- **`pdfrx`（`2.4.7`）与 `pdfium_dart`（`0.2.5`）**：云端 PDF 通过 `FPDFAvail` 在两次原生调用之间按需拉取有界 Range，原生回调仅同步读取内存缓存，所有 PDFium 操作共用 `PdfrxEntryFunctions.compute` 串行 Worker，关闭文档后再释放句柄与缓存（显式声明 `ffi 2.2.0` 与 `pdfium_dart 0.2.5` 共用底层原生库）。
- **OpenList 内核（`core-v0.1.0-beta.15`，RPC ABI `1`）**：由 `Venera-Works/Venera-OpenList-Core` 独立发布，经 `native/openlist_core/core.lock.json` 固定 Release Tag、源码提交与全平台资产摘要，应用工作流不安装 Go 编译环境。

## 当前 Git 依赖清单

| 依赖包 | 锁定 Commit / 来源 | 上游与许可证 | 保留定制分支的直接原因 |
|---|---|---|---|
| `flutter_qjs` | `Venera-Works/Venera-flutter_qjs@6db68c29e7c26c81502c4b4c95275a2644770c2a` | `venera-app/flutter_qjs` · MIT | 组织自维护 TypedData 扫描优化与 QuickJS-NG 安全及协程析构补丁（详见 [UPSTREAM.md](https://github.com/Venera-Works/Venera-flutter_qjs/blob/6db68c29e7c26c81502c4b4c95275a2644770c2a/UPSTREAM.md)） |
| `photo_view` | `a1255d1b5945aad4b7323303ec2ecdf0c90ffc4c` | 未记录 fork 上游 · MIT | 调整了 `PhotoViewCoreState` 动画位置修正逻辑，阅读器缩放与手势依赖该行为 |
| `scrollable_positioned_list` | `09e756b1f1b04e6298318d99ec20a787fb360f59` | `google/flutter.widgets` · BSD-3-Clause | 扩展了 `scrollControllerCallback` 与 `scrollBehavior`，供连续阅读跳页定位使用 |
| `desktop_webview_window` | `7801fc582ecf5a7351632887891ecf309a7b2583` | `wgh136/flutter_desktop_webview` · 未声明 | 含桌面代理与 Windows ARM64 构建修复，替换前需完成全桌面平台回归验证 |
| `flutter_inappwebview` | `3ef899b3db57c911b080979f1392253b835f98ab` | `pichillilorenzo/flutter_inappwebview` · Apache-2.0 | 含 `GraphicsContext` 释放泄漏修复，网页登录与 Cloudflare 验证流程依赖该分支 |
| `lodepng_flutter` | `ac7d05dde32e8d728102a9ff66e6b55f05d94ba1` | 未记录 fork 上游 · 占位许可证 | 含 Android NDK r28 构建适配，图片处理管线仍依赖其原生 PNG 编解码 |
| `webdav_client` | `2f669c98fb81cff1c64fee93466a1475c77e4273` | `wgh136/webdav_client` · BSD-3-Clause | 集成 `RHttpAdapter` 与多种认证方式支持，WebDAV 在线阅读与备份依赖该实现 |
| `flutter_saf` | `a5545b17d6a7f4c18f0d612239b56de624cd5738` | `venera-app/venera-prime`（`packages/flutter_saf`）· 占位许可证 | 保持 `0.0.1` 接口兼容并包含目录句柄、JNI 生命周期与通用 DocumentsProvider 修复 |
| `flutter_7zip` | `b33344797f1d2469339e0e1b75f5f954f1da224c` | `wgh136/flutter_7zip` · 占位许可证 | 修复原生编译错误，作为 `7Z / CB7` 导入及归档解压兼容回退依赖 |

> [!WARNING]
> **已知许可证供应链债务**：`desktop_webview_window` 未声明许可证，`lodepng_flutter`、`flutter_saf`、`flutter_7zip` 的许可证文件仍为模板占位符。升级这些依赖前须向维护方核实开源授权；若无法确认，应优先评估迁移至许可证清晰的上游版本或替代方案。完整机器可读清单见 [git_dependencies.json](git_dependencies.json)，详细审计见 [Git 依赖接管与替换审计](dependency_audit.zh.md)。

## 上游化与升级流程

1. 将当前锁定 commit 与上游对应版本做完整 `git diff` 审计。
2. 将通用修复拆分为最小 PR 回馈上游；无法上游化的定制逻辑在本仓库补齐文档与测试守护。
3. 上游发布安全补丁时，先同步到定制仓库完成验证，再更新本项目的锁定 commit。
4. 长期失修且暂无法替换的依赖应记录已知风险，严禁切换到浮动分支。

## 变更自检清单

- [ ] `pubspec.yaml` 中所有 Git 依赖均使用完整不可变 commit SHA，无分支名或 `HEAD`。
- [ ] `pubspec.lock` 解析出的 `resolved-ref` 与声明及 `git_dependencies.json` 完全一致，且通过 `fvm dart tool/check_git_dependencies.dart`。
- [ ] 已执行 `fvm flutter pub get --enforce-lockfile`，并对受影响模块运行 `fvm flutter analyze` 与相关 `fvm flutter test`。
- [ ] 涉及原生改动的平台已在获授权的本地环境或 CI 完成实际编译与运行验证（不把依赖拉取成功等同于运行验证）。
- [ ] 已核查许可证状态、安全公告、上游差异与回滚路径并在 PR 中说明。
