# 构建与开发

[English](build.en.md) · [返回文档索引](../README.md)

本文面向从源码维护、验证或构建 VeneraPlus（仓库 `Venera-Plus`）的开发者。普通安装与功能说明请参阅仓库根目录 [README](../../README.md)。

## 环境要求

> [!IMPORTANT]
> **本地构建红线**：未经用户明确授权，严禁在本地执行 `fvm flutter build`、`fvm flutter run` 或任何打包运行脚本。获批构建时，最终交付产物统一归档至根目录 `dist/`（中间编译文件保留在各自的 `build/` 目录）。

| 工具 / 环境 | 版本与配置要求 |
|---|---|
| **FVM** | 本地统一通过 `fvm` 调用项目固定 SDK，禁止混用系统全局 PATH 中的 Flutter/Dart |
| **Flutter / Dart** | `.fvmrc` 固定 **Flutter `3.41.4`**（自带 **Dart `3.11.1`**，`pubspec.yaml` 语言约束 `>=3.8.0 <4.0.0`） |
| **JDK** | **JDK `17`**（Android 构建所需） |
| **Rust 工具链** | `rust-toolchain.toml` 固定 **`1.88.0`**（应用构建使用签名预编译 `rhttp`，禁止回退本地 Cargo 编译） |
| **平台原生环境** | 对应平台的 Android SDK/NDK、Xcode、Visual Studio 或 Linux GTK/WebKit 开发包 |
| **Windows 开发者模式** | Windows 本地构建须开启系统「开发者模式」（`pdfrx` 原生资源构建需要创建符号链接权限） |

首次打开仓库时，在根目录初始化 FVM 链接并检查环境：

```bash
fvm use 3.41.4 --skip-pub-get
fvm flutter doctor -v
fvm flutter --version
```

- **IDE 与本地配置**：将 VS Code 的 `dart.flutterSdkPath` 与 Android Studio 的 Flutter SDK 路径指向 `.fvm/flutter_sdk`；仅提交 `.fvmrc`，切勿提交 `.fvm/` 或 Android `local.properties`。
- **子进程脚本调用**：运行内部调用 `flutter` 或 `dart` 的脚本时统一加上 `fvm exec`（例如 `fvm exec python debian/build.py ...`）。

## 获取依赖

克隆仓库后严格按锁文件拉取依赖，切勿随意删除或重写 `pubspec.lock`：

```bash
git clone https://github.com/Venera-Works/Venera-Plus.git
cd Venera-Plus
fvm use 3.41.4 --skip-pub-get
fvm flutter pub get --enforce-lockfile
```

## 原生预编译组件

应用将重型原生依赖拆分为独立仓库预编译发布，主仓库构建时只拉取锁定版本并校验摘要/签名：

### 1. OpenList 网盘内核

- **维护仓库与锁文件**：由 `Venera-Works/Venera-OpenList-Core` 独立发布，当前锁定 **`core-v0.1.0-beta.11`**（RPC ABI `1`），版本号、源码提交与各平台 SHA-256 统一记录在 [core.lock.json](../../native/openlist_core/core.lock.json)。
- **拉取方式**：在 `flutter pub get` 后执行 `python3 .github/scripts/fetch_openlist_core.py <platform>`（支持 `android`、`ios`、`macos-universal`、`windows-x64`、`linux-x64`、`linux-arm64`），仅准备原生库文件，不会启动任何本地服务。升级时须先在内核仓库发版并确认许可证与资产齐全，再更新锁文件。

### 2. QuickJS 引擎

- `flutter_qjs` 独立维护于 [Venera-Works/Venera-flutter_qjs](https://github.com/Venera-Works/Venera-flutter_qjs)，Git 依赖规则详见[依赖治理](dependencies.zh.md)。

### 3. `rhttp` 签名预编译库

- **维护仓库与一致性文件**：由 `Venera-Works/Venera-rhttp` 独立编译并附 Ed25519 签名发布（本地参考副本位于 `cache/Venera-rhttp`）。主仓库 `native/prebuilts/rhttp/` 下的 `lock.json`、`cargokit.yaml`、`Cargo.toml`、`Cargo.lock` 四份文件必须与资源仓库严格同步。
- **当前锁定基线**：[`precompiled_0e7b70128a35aba34bb796ae014a5924`](https://github.com/Venera-Works/Venera-rhttp/releases/tag/precompiled_0e7b70128a35aba34bb796ae014a5924) 使用 Rust `1.88.0`，并将 `serde_json` 锁定到 `1.0.157`（[RUSTSEC-2026-0649](https://rustsec.org/advisories/RUSTSEC-2026-0649.html)）。`cargokit.yaml` 保留原下载前缀以维持源码 hash 稳定，由 GitHub 自动重定向。桥接运行库与宏固定至上游提交 [`d59f05b6`](https://github.com/fzyzcjy/flutter_rust_bridge/commit/d59f05b6b0da3606933385f80cbd9e21cc35b59c) 以修复取消请求后迟到回调触发 `unwrap()` 崩溃，详见[依赖治理](dependencies.zh.md#关键原生与平台依赖边界)。
- **准备脚本机制**：各平台 CI 在拉取依赖后运行 `dart tool/prepare_rhttp_prebuilt.dart` 校验 `pubspec.lock`，应用原生锁文件并将 Cargokit 设为**仅接受预编译产物**（缺失目标文件或 Ed25519 验签失败即刻报错中止，绝不回退本地 Cargo 编译）。
- **本地隔离准备命令**（不污染全局 Pub 缓存，不影响 FVM 启动）：

  ```powershell
  fvm exec pwsh -NoProfile -Command '
    $env:PUB_CACHE = Join-Path (Get-Location) ".pub-cache"
    $env:PUB_HOSTED_URL = "https://pub.dev"
    flutter pub get --enforce-lockfile
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    dart tool/prepare_rhttp_prebuilt.dart
    exit $LASTEXITCODE
  '
  ```

  输出包含当前发布标签及 `local Rust compilation is disabled` 即代表配置完成。

#### 关键依赖锁定：`flutter_rust_bridge`

`rhttp 0.15.1` 必须严格配套 **`flutter_rust_bridge 2.11.1`**。若版本漂移，应用虽能编译通过，但启动联网时会报错 `flutter_rust_bridge has not been initialized`。可通过以下命令核验锁文件：

```powershell
Select-String pubspec.lock -Pattern "flutter_rust_bridge" -Context 0,6
# 确认输出包含 version: "2.11.1"
```

## 启动耗时排查

运行日志中的 `Startup` 条目从 Dart 入口开始记录关键里程碑：
1. `First loading frame`：Android 启动加载页首帧。
2. `Local app ready`：主页或本地鉴权页首帧渲染完成。
3. `OpenList ready`：内置网盘内核与账号初始化完成（未添加 OpenList 网盘账号时不启动内核，不输出该项）。

排查冷启动性能时，请在同一设备、相同数据与相同构建模式下对比在线、离线与授权过期场景（并发阶段的分项耗时不可简单相加；点击图标到进入 Dart 前的原生引擎耗时需用平台工具单独测量）。

## 质量检查

日常开发按**实际修改范围**执行最小充分验证（纯文档改动仅检查链接、锚点与 `git diff --check`；注意将路径限定在目标模块，切勿把 `cache/` 参考仓库扫入分析）：

```bash
# 1. 架构导入边界与 Git 依赖清单检查
python .github/scripts/check_structure_imports.py
fvm dart tool/check_git_dependencies.dart

# 2. 代码格式化与校验（替换为本次修改的 .dart 文件）
fvm dart format lib/network/app_dio.dart test/network/rhttp_adapter_test.dart
fvm dart format --output=none --set-exit-if-changed lib/network/app_dio.dart test/network/rhttp_adapter_test.dart

# 3. 定向静态分析与单测（替换为受影响目录或测试文件）
fvm flutter analyze --no-pub lib/network/app_dio.dart test/network/rhttp_adapter_test.dart
fvm flutter test --no-pub test/network/rhttp_adapter_test.dart
git diff --check
```

### 测试编写与运行注意事项

- **进程清理**：本地测试结束或中断后，务必清理残留的测试进程及拉起的 Dart / Java 子进程。
- **后台 Isolate 落盘等待**：阅读器 Widget 测试涉及真实 SQLite 时，`pumpAndSettle()` 仅等待 UI 帧，操作阅读器「收藏」面板或断言历史/图藏数据库前，须先调用 `test/widget_test_io.dart` 中的 `runWidgetIo` 等待 `HistoryManager.flushReadingProgress()` 完成。
- **SQLite 探测与 WebDAV 路径夹具**：原生 SQLite 可用性探测统一复用 `test/support/sqlite.dart`；WebDAV 测试夹具内部统一存储解码后的逻辑路径，仅在 HTTP 入口解码一次并在生成 `PROPFIND` `href` 时逐段编码（回归用例需覆盖空格、Unicode、字面 `%` 与大小写）。

### 核心模块回归测试入口

可将下表路径传给 `fvm flutter test --no-pub` 定向验证对应不变量：

| 模块 | 重点守护行为 | 回归测试文件 |
|---|---|---|
| **应用数据同步** | 唯一快照文件名、数值版本排序、同版本多快照识别、上传失败回滚版本号、实时防抖合并与定期清理 | [data_sync_transfer_test.dart](../../test/features/sync/data_sync_transfer_test.dart) · [app_data_transfer_test.dart](../../test/features/sync/app_data_transfer_test.dart) · [data_sync_schedule_test.dart](../../test/features/sync/data_sync_schedule_test.dart) |
| **历史与图片收藏** | 持久化完成后触发同步通知，从云端恢复快照不反向触发重复上传 | [history_sync_notifications_test.dart](../../test/features/history/history_sync_notifications_test.dart) · [data_sync_transfer_test.dart](../../test/features/sync/data_sync_transfer_test.dart) |
| **阅读器** | 连续与反向翻页目标累加、双页拆分与评论页边界、瀑布流低频刷新及退出清理延时回调 | [gallery_coordinator_test.dart](../../test/features/reader/gallery_coordinator_test.dart) · [gallery_lifecycle_widget_test.dart](../../test/features/reader/gallery_lifecycle_widget_test.dart) |
| **本地收藏筛选** | 「全部」筛选跳过历史库查询并复用已读状态缓存，切换条件后维护多选可见集 | [local_favorites_filter_test.dart](../../test/features/favorites/local_favorites_filter_test.dart) |
| **WebView 与验证** | Windows WebView2 代理环境与 Cookie 隔离一致、空页面等待与关闭后防重入 | [windows_webview_environment_test.dart](../../test/routing/windows_webview_environment_test.dart) · [webview_lifecycle_test.dart](../../test/routing/webview_lifecycle_test.dart) |
| **封面 Hero 转场** | 导航布局重建保留转场控制器，取消返回手势或替换路由后清理悬浮层 | [navigation_hero_lifecycle_test.dart](../../test/components/navigation_hero_lifecycle_test.dart) |
| **远程漫画库** | 摘要先行与后台补全、常驻 Isolate 索引、自动刷新与限流冷却恢复 | [remote_library_pipeline_test.dart](../../test/features/remote_library/remote_library_pipeline_test.dart) · [remote_library_repository_test.dart](../../test/features/remote_library/remote_library_repository_test.dart) · [remote_library_retry_lifecycle_test.dart](../../test/features/remote_library/remote_library_retry_lifecycle_test.dart) |

### CI 质量门禁与原生集成冒烟测试

- **静态检查与双分片覆盖率（`代码分析`）**：CI 将全部 `*_test.dart` 按路径排序交替分配给 2 个并发分片执行 `--coverage`，全部通过后按源文件行号合并生成 `coverage/lcov.info` 与 `dart-coverage` 产物。
- **PR 安全审查与平台冒烟（`依赖安全审查` / `PR 平台冒烟构建`）**：拦截高危漏洞依赖；当改动涉及代码、原生目录、依赖或构建脚本时触发 Android 与 Windows Debug 冒烟验证（纯文档修改自动跳过）：
  - **Android 原生单测**：执行 `:app:testDebugUnitTest --tests com.github.veneraworks.veneraplus.DownloadSessionStateTest`（运行 `test/native/download_session_state_test.kt`）。
  - **Windows CTest 与严格原生测试**：编译运行 `windows/tests/` 启动与全局热键测试；挂载已构建 Debug 目录下的真实 `flutter_qjs_plugin.dll`、`zip_flutter.dll`、`rhttp.dll`，开启 `CI_REQUIRE_QUICKJS=true` 与 `CI_REQUIRE_NATIVE_ZIP=true`（缺原生库直接失败，禁止跳过）验证原生 ZIP、QuickJS 桥接及 `rhttp_callback_smoke.dart` 取消回调存活。
- **设备级原生冒烟（`platform_smoke.dart`，仅限一次性 CI Runner）**：
  - 入口位于 `test/integration/platform_smoke.dart`，宿主驱动位于 `test/driver/platform_smoke_driver.dart`（均省略 `_test.dart` 后缀），在隔离目录验证真实 SQLite 迁移、后台 Isolate、快照备份恢复及首屏导航截图校验。
  - 因路径不在根 `integration_test/`，必须通过 `flutter drive` 显式指定 `--driver`、`--target` 与安全开关 `--dart-define=CI_NATIVE_SMOKE=true`（不鼓励在本地开发机执行）：

  ```bash
  # Android CI Runner
  flutter drive \
    --driver=test/driver/platform_smoke_driver.dart \
    --target=test/integration/platform_smoke.dart \
    -d emulator-5554 \
    --dart-define=CI_NATIVE_SMOKE=true
  ```

  ```powershell
  # Windows CI Runner
  $smokeDir = (Join-Path (Get-Location) 'build\smoke-artifacts')
  New-Item -ItemType Directory -Path $smokeDir -Force | Out-Null
  flutter drive --driver=test/driver/platform_smoke_driver.dart --target=test/integration/platform_smoke.dart -d windows "--dart-define=CI_NATIVE_SMOKE=true" "--dart-define=SMOKE_ARTIFACT_DIR=$smokeDir" --timeout 900
  ```

## 各平台构建说明（需先获明确授权）

### Android 构建

在本地放置签名配置 `android/keystore.jks` 与 `android/key.properties`（严禁提交入库）：

```properties
storePassword=你的 store 密码
keyPassword=你的 key 密码
keyAlias=你的 key alias
storeFile=../keystore.jks
```

```bash
fvm flutter pub get --enforce-lockfile
fvm flutter build apk --release
```

> [!WARNING]
> Flutter 3.41.4 下构建 Android Release **切勿添加 `--no-pub`**：该参数会跳过按 Release 重新生成插件注册表，导致 `GeneratedPluginRegistrant.java` 残留引用已被排除的 `integration_test`（参见 [Flutter #163774](https://github.com/flutter/flutter/issues/163774)）。

### 桌面端与 iOS 构建

```bash
fvm flutter pub get --enforce-lockfile
fvm flutter build windows --no-pub
fvm flutter build linux --no-pub
fvm flutter build macos --no-pub
fvm flutter build ios --release --no-codesign --no-pub
```

- **Windows 打包**：`windows/build.py` 默认按 CPU 核数设置 `CMAKE_BUILD_PARALLEL_LEVEL` 并行编译。
- **macOS 双架构 DMG**：CI 执行一次 `flutter build macos --release --no-pub` 产出 Universal 应用后，由 [package_macos_dmg.py](../../.github/scripts/package_macos_dmg.py) 按架构瘦身、由内而外重签并严格验签，输出 `VeneraPlus-<version>-macos-arm64.dmg` 与 `VeneraPlus-<version>-macos-x86_64.dmg`（正式包下载见[下载安装](../../README.md#下载安装)）。
- **Linux Debian 打包**：直接通过系统 `dpkg-deb` 与 `debian/build.py` 打包（架构参数必填 `x64` 或 `arm64`，产物位于 `build/linux/{x64,arm64}/release/debian/`）：

  ```bash
  fvm flutter build linux --release --no-pub
  fvm exec python debian/build.py x64 --skip-build
  ```

## GitHub Actions 与发布流程

### 版本号与发布前校验

项目版本号单一事实源为根目录 `release.json`：

```bash
# 修改 release.json 后同步写入 pubspec.yaml 等元数据并校验一致性
python .github/scripts/release_version.py --write
python .github/scripts/release_version.py --check --tag v3.2.3
```

- 日常开发变更仅记录在 `CHANGELOG.md` 的「未发布」章节；正式发版时归档版本号并同步更新根 `README.md` 下载链接，Beta 发版描述须以 `AGENTS.md` 规定的备份警告开头。

### 工作流职责分工

- **手动与共享构建（`.github/workflows/build.yml`）**：支持手动勾选平台（默认 Android + Windows），原样上传 4 种 Android APK、Windows 安装版与便携版、macOS 双架构 DMG（保留 7 天，无正式签名时使用临时签名）。
- **Tag 正式/预发布构建（`.github/workflows/main.yml`）**：推送 `v*` tag 时触发，依次执行「元数据校验 → 创建/恢复 Prerelease → 调用全平台共享构建（强制要求 `ANDROID_KEYSTORE` 与 `ANDROID_KEY_PROPERTIES` 正式签名） → 各平台独立上传附件 → 全部成功后收尾转正 Release」。编译阶段启用 `sccache`、Cargo 缓存与 Gradle 缓存加速，最终安装包始终重新打包生成。
- **可选仓库配置**：本项目不维护公开 AltStore 源；AI Issue 辅助检查默认关闭（仅在配好 `API_URL` / `API_KEY` 后通过变量 `ENABLE_AI_ISSUE_CHECK=true` 开启，仅提建议不自动关单）。

## 常见构建故障排查

| 现象 / 报错 | 根因定位与标准处理方式 |
|---|---|
| **启动停留在失败页，提示配置及备份均无法加载** | 应用依次尝试读取 `appdata.json` → `appdata.json.bak` → `syncdata.json` 均失败时，为保护现场会拒绝用默认配置覆盖原文件。请先备份数据目录并查看日志中的具体报错字段，用有效备份恢复后重试。 |
| **编译成功但无法联网 / 报 `flutter_rust_bridge has not been initialized`** | `flutter_rust_bridge` 版本偏离了 `2.11.1`。还原仓库 `pubspec.lock`，切勿盲目 `pub upgrade`，重新执行 `fvm flutter pub get --enforce-lockfile`。 |
| **报 `Unable to satisfy pubspec.yaml using pubspec.lock`** | 本地 Flutter 版本不符或环境变量 `PUB_HOSTED_URL` 指向了第三方镜像（锁文件固定使用 `https://pub.dev`）。核对 `fvm flutter --version` 为 `3.41.4`，并在临时子进程覆盖包源拉取：<br>`fvm exec pwsh -NoProfile -Command '$env:PUB_HOSTED_URL="https://pub.dev"; flutter pub get --enforce-lockfile; exit $LASTEXITCODE'` |
| **Android Gradle 下载缓慢** | 可在本地临时配置代理或镜像，但提交前务必检查 `gradle-wrapper.properties` 未混入本地镜像地址。 |

## 日志与桌面热键诊断

- **运行日志**：在「设置 → 高级 → 运行日志」查看，右上角「更多 → 导出」保存文件。日志追加写入应用数据目录（Android 优先外部存储目录）下的 `logs.txt`，自动脱敏密码/Token/Cookie，满约 `2 MiB` 轮转为 `logs.previous.txt`。
- **Windows 全局老板键**：位于「设置 → 常规 → 窗口 → 全局隐藏／恢复快捷键」（默认关闭），独立保存在本机 `windows_hotkey.json`；窗口隐藏后再次按下快捷键或重新启动程序即可唤回主窗口。
