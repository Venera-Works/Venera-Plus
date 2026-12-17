# Build and Development

[简体中文](build.zh.md) · [Documentation Index](../README.en.md)

This guide covers building, testing, and maintaining VeneraPlus (repository `Venera-Plus`) from source. For end-user installation and usage, see the root [README](../../README.md).

## Prerequisites

> [!IMPORTANT]
> **Local Build Redline**: Never run `fvm flutter build`, `fvm flutter run`, or packaging scripts locally without explicit user authorization. When authorized, archive final deliverables under the root `dist/` directory while leaving intermediate build outputs under `build/`.

| Tool / Requirement | Version & Notes |
|---|---|
| **FVM** | Run all Flutter and Dart commands through `fvm` from the repository root instead of global `PATH` SDKs |
| **Flutter / Dart** | Pinned to **Flutter `3.41.4`** in `.fvmrc` (bundles **Dart `3.11.1`**; `pubspec.yaml` SDK constraint `>=3.8.0 <4.0.0`) |
| **JDK** | **JDK `17`** for Android builds |
| **Rust Toolchain** | Pinned to **`1.88.0`** in `rust-toolchain.toml` (`rhttp` uses signed prebuilts without local Cargo fallback) |
| **Platform SDKs** | Android SDK/NDK, Xcode, Visual Studio C++, or Linux GTK/WebKit headers for your target OS |
| **Windows Developer Mode** | Required on Windows because `pdfrx` native assets create symbolic links during builds |

Initialize the FVM link and verify your environment on first checkout:

```bash
fvm use 3.41.4 --skip-pub-get
fvm flutter doctor -v
fvm flutter --version
```

- **IDE & local files**: Point VS Code (`dart.flutterSdkPath`) and Android Studio to `.fvm/flutter_sdk`. Commit `.fvmrc`, but never commit `.fvm/` or Android's machine-specific `local.properties`.
- **Script wrappers**: Prefix helper scripts that invoke `flutter` or `dart` with `fvm exec` (e.g. `fvm exec python debian/build.py ...`).

## Dependencies

Resolve dependencies strictly from the committed lockfile—never delete or regenerate `pubspec.lock` casually:

```bash
git clone https://github.com/Venera-Works/Venera-Plus.git
cd Venera-Plus
fvm use 3.41.4 --skip-pub-get
fvm flutter pub get --enforce-lockfile
```

## Prebuilt Native Components

Heavy native components are built and signed in dedicated repositories so application builds only fetch and verify pinned artifacts:

### 1. OpenList Core

- **Repository & lockfile**: Released independently by `Venera-Works/Venera-OpenList-Core`, currently pinned to **`core-v0.1.0-beta.11`** (RPC ABI `1`). Version, source SHA, and per-platform SHA-256 digests live in [core.lock.json](../../native/openlist_core/core.lock.json).
- **Fetch step**: After `flutter pub get`, run `python3 .github/scripts/fetch_openlist_core.py <platform>` (`android`, `ios`, `macos-universal`, `windows-x64`, `linux-x64`, or `linux-arm64`). Upgrades must publish and verify the new core release before updating `core.lock.json`.

### 2. QuickJS Runtime

- `flutter_qjs` is maintained in [Venera-Works/Venera-flutter_qjs](https://github.com/Venera-Works/Venera-flutter_qjs); see [Dependency Governance](dependencies.en.md).

### 3. Signed `rhttp` Prebuilts

- **Repository & synced files**: Built and Ed25519-signed in `Venera-Works/Venera-rhttp` (local reference checkout: `cache/Venera-rhttp`). Keep `lock.json`, `cargokit.yaml`, `Cargo.toml`, and `Cargo.lock` under `native/prebuilts/rhttp/` identical to `rhttp/` in the resource repository.
- **Current baseline**: [`precompiled_0e7b70128a35aba34bb796ae014a5924`](https://github.com/Venera-Works/Venera-rhttp/releases/tag/precompiled_0e7b70128a35aba34bb796ae014a5924) uses Rust `1.88.0` and pins `serde_json` to `1.0.157` ([RUSTSEC-2026-0649](https://rustsec.org/advisories/RUSTSEC-2026-0649.html)). `cargokit.yaml` retains the legacy URL prefix so Cargokit's source hash stays stable across GitHub's repo redirect. FRB runtime/macros are pinned to [`d59f05b6`](https://github.com/fzyzcjy/flutter_rust_bridge/commit/d59f05b6b0da3606933385f80cbd9e21cc35b59c) to fix post-cancellation callback `unwrap()` crashes—see [Dependency Governance](dependencies.en.md#critical-native-and-platform-dependency-boundaries).
- **Preparation script**: CI runs `dart tool/prepare_rhttp_prebuilt.dart` to verify `pubspec.lock`, apply Cargo pins, and lock Cargokit into **prebuilt-only mode** (missing binaries or invalid Ed25519 signatures fail the build immediately without Cargo compilation).
- **Isolated local preparation** (avoids mutating shared Pub caches or FVM startup):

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

  Confirm the output prints the release tag and `local Rust compilation is disabled`.

#### Critical Version Pin: `flutter_rust_bridge`

`rhttp 0.15.1` requires **`flutter_rust_bridge 2.11.1`**. A mismatched version can compile cleanly yet fail all network requests at runtime with `flutter_rust_bridge has not been initialized`. Verify the lockfile pin in PowerShell:

```powershell
Select-String pubspec.lock -Pattern "flutter_rust_bridge" -Context 0,6
# Must show version: "2.11.1"
```

## Startup Timing Diagnostics

`Startup` log entries measure elapsed time from the Dart entry point across three key milestones:
1. `First loading frame`: First frame of Android's startup splash screen.
2. `Local app ready`: First Home or Auth screen frame.
3. `OpenList ready`: Bundled OpenList core and cloud accounts initialized (omitted when no OpenList account exists).

Compare cold-start logs on the same device, dataset, and build mode across online, offline, and expired-credential states (parallel task durations must not be summed; measure pre-Dart engine startup separately with platform profilers).

## Quality Checks

Run minimal, targeted checks matching your modified scope (documentation-only edits need link/anchor verification and `git diff --check` only; always pass scoped paths so `cache/` reference checkouts are excluded):

```bash
# 1. Architecture import boundaries & Git dependency inventory
python .github/scripts/check_structure_imports.py
fvm dart tool/check_git_dependencies.dart

# 2. Formatting & verification (replace with modified .dart files)
fvm dart format lib/network/app_dio.dart test/network/rhttp_adapter_test.dart
fvm dart format --output=none --set-exit-if-changed lib/network/app_dio.dart test/network/rhttp_adapter_test.dart

# 3. Scoped static analysis & unit/widget tests
fvm flutter analyze --no-pub lib/network/app_dio.dart test/network/rhttp_adapter_test.dart
fvm flutter test --no-pub test/network/rhttp_adapter_test.dart
git diff --check
```

### Testing Guidelines

- **Process cleanup**: Always terminate any lingering test runners or spawned Dart/Java child processes after local verification finishes.
- **Background isolate SQLite writes**: In reader widget tests backed by real SQLite, `pumpAndSettle()` only flushes UI frames—await `HistoryManager.flushReadingProgress()` via `runWidgetIo` (`test/widget_test_io.dart`) before interacting with the reader's **Favorites** tab or asserting database state.
- **SQLite probe & WebDAV path fixtures**: Use `test/support/sqlite.dart` for native SQLite availability checks. Store WebDAV fixture keys as decoded logical paths, decoding once at HTTP ingress and percent-encoding per segment in `PROPFIND` `href` responses (covering spaces, Unicode, literal `%`, and case sensitivity).

### Key Regression Suites

Pass these paths to `fvm flutter test --no-pub` when touching related subsystems:

| Subsystem | Guarded Invariants | Test Files |
|---|---|---|
| **App Data Sync** | Unique snapshot names, numeric version ordering, same-version collision handling, version rollback on failed upload, real-time batching, and pruning | [data_sync_transfer_test.dart](../../test/features/sync/data_sync_transfer_test.dart) · [app_data_transfer_test.dart](../../test/features/sync/app_data_transfer_test.dart) · [data_sync_schedule_test.dart](../../test/features/sync/data_sync_schedule_test.dart) |
| **History & Image Favorites** | Sync notification after persistence; snapshot restore never triggers an echo upload | [history_sync_notifications_test.dart](../../test/features/history/history_sync_notifications_test.dart) · [data_sync_transfer_test.dart](../../test/features/sync/data_sync_transfer_test.dart) |
| **Reader** | Accumulated rapid/reverse page turns, split-spread and comment boundaries, minimal webtoon rebuilds, and timer cleanup on exit | [gallery_coordinator_test.dart](../../test/features/reader/gallery_coordinator_test.dart) · [gallery_lifecycle_widget_test.dart](../../test/features/reader/gallery_lifecycle_widget_test.dart) |
| **Local Favorite Filters** | **All** filter skips history queries and reuses cached progress; selection state updates cleanly across filter changes | [local_favorites_filter_test.dart](../../test/features/favorites/local_favorites_filter_test.dart) |
| **WebView & Verification** | Windows WebView2 proxy/cookie alignment, empty-page readiness wait, and no post-close callbacks | [windows_webview_environment_test.dart](../../test/routing/windows_webview_environment_test.dart) · [webview_lifecycle_test.dart](../../test/routing/webview_lifecycle_test.dart) |
| **Cover Hero Transitions** | Hero controller preserved across layout rebuilds and overlay cleanup on canceled back gestures | [navigation_hero_lifecycle_test.dart](../../test/components/navigation_hero_lifecycle_test.dart) |
| **Remote Libraries** | Progressive summary discovery, resident-isolate SQLite indexing, auto-refresh, and rate-limit recovery | [remote_library_pipeline_test.dart](../../test/features/remote_library/remote_library_pipeline_test.dart) · [remote_library_repository_test.dart](../../test/features/remote_library/remote_library_repository_test.dart) · [remote_library_retry_lifecycle_test.dart](../../test/features/remote_library/remote_library_retry_lifecycle_test.dart) |

### CI Gates and Native Smoke Suites

- **Static checks & 2-shard coverage (`代码分析`)**: Splits sorted `*_test.dart` files across two parallel shards with `--coverage` and merges line hit counts into `coverage/lcov.info`.
- **Security review & PR smoke builds (`依赖安全审查` / `PR 平台冒烟构建`)**: Blocks high/critical dependency vulnerabilities and runs Android + Windows Debug smoke validation whenever code, native folders, dependencies, or build scripts change (skipped for docs-only PRs):
  - **Android JUnit**: `:app:testDebugUnitTest --tests com.github.veneraworks.veneraplus.DownloadSessionStateTest` (`test/native/download_session_state_test.kt`).
  - **Windows CTest & strict native tests**: Builds `windows/tests/` (startup and hotkey CTest) and runs native ZIP, QuickJS bridge, and `rhttp_callback_smoke.dart` against built DLLs (`flutter_qjs_plugin.dll`, `zip_flutter.dll`, `rhttp.dll`) with `CI_REQUIRE_QUICKJS=true` and `CI_REQUIRE_NATIVE_ZIP=true` (failing hard if native libraries are absent).
- **Device integration smoke (`platform_smoke.dart`, disposable CI runners only)**:
  - Scenario entry `test/integration/platform_smoke.dart` and host driver `test/driver/platform_smoke_driver.dart` (omitting `_test.dart`) validate native SQLite migrations, background isolates, `.venera` backup/restore, real `MyApp` navigation, and PNG screenshot verification.
  - Run exclusively via `flutter drive` with `--dart-define=CI_NATIVE_SMOKE=true` on disposable CI runners:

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

## Platform Builds (Explicit Authorization Required)

### Android Build

Place local release signing credentials in `android/keystore.jks` and `android/key.properties` (never commit either file):

```properties
storePassword=your store password
keyPassword=your key password
keyAlias=your key alias
storeFile=../keystore.jks
```

```bash
fvm flutter pub get --enforce-lockfile
fvm flutter build apk --release
```

> [!WARNING]
> Never pass `--no-pub` to `flutter build apk --release` on Flutter 3.41.4: skipping pub regeneration can leave `GeneratedPluginRegistrant.java` referencing `integration_test`, which is excluded from release builds (see [Flutter #163774](https://github.com/flutter/flutter/issues/163774)).

### Desktop and iOS Builds

```bash
fvm flutter pub get --enforce-lockfile
fvm flutter build windows --no-pub
fvm flutter build linux --no-pub
fvm flutter build macos --no-pub
fvm flutter build ios --release --no-codesign --no-pub
```

- **Windows packaging**: `windows/build.py` sets `CMAKE_BUILD_PARALLEL_LEVEL` to the logical CPU count by default.
- **macOS split-architecture DMGs**: CI builds a Universal app once (`flutter build macos --release --no-pub`), then [package_macos_dmg.py](../../.github/scripts/package_macos_dmg.py) thins binaries per architecture, re-signs inside-out with Release entitlements, and outputs `VeneraPlus-<version>-macos-arm64.dmg` and `VeneraPlus-<version>-macos-x86_64.dmg` (see [Downloads](../../README.md#下载安装)).
- **Linux Debian packaging**: Uses system `dpkg-deb` via `debian/build.py` (`x64` or `arm64`, outputting to `build/linux/{x64,arm64}/release/debian/`):

  ```bash
  fvm flutter build linux --release --no-pub
  fvm exec python debian/build.py x64 --skip-build
  ```

## GitHub Actions and Release Workflow

### Versioning

`release.json` is the single source of truth for release version and build number:

```bash
python .github/scripts/release_version.py --write
python .github/scripts/release_version.py --check --tag v3.2.3
```

- Record ongoing changes only under Unreleased in `CHANGELOG.md`; archive them under the release heading during release preparation, update root `README.md` download links for stable releases, and prefix Beta release notes with the warning required by `AGENTS.md`.

### Workflows

- **Manual & reusable builds (`.github/workflows/build.yml`)**: Supports manual platform selection (defaulting to Android + Windows) and uploads the four Android APKs, Windows installer/portable packages, and both macOS DMGs with 7-day retention (generating temporary Android signing keys if release secrets are absent).
- **Release builds (`.github/workflows/main.yml`)**: Triggered on `v*` tags—validates metadata, creates/resumes a prerelease, runs full-platform builds (requiring `ANDROID_KEYSTORE` and `ANDROID_KEY_PROPERTIES`), uploads per-platform assets as each build finishes, and finalizes the Release only after every target succeeds. Native steps use `sccache`, Cargo caches, and Gradle caches while always building fresh installer artifacts.
- **Repository policy**: Public AltStore source automation has been removed. Optional AI issue triage (`ENABLE_AI_ISSUE_CHECK=true`) is disabled by default and never closes issues automatically.

## Troubleshooting

| Symptom / Error | Cause & Resolution |
|---|---|
| **Startup stops on failure screen ("configuration and backups cannot be loaded")** | `appdata.json`, `appdata.json.bak`, and `syncdata.json` all failed validation; the app halts instead of overwriting existing files with blank defaults. Back up the data folder, inspect the failing field in logs, and restore a valid backup. |
| **Build succeeds, but networking fails / `flutter_rust_bridge has not been initialized`** | `flutter_rust_bridge` drifted from `2.11.1`. Restore `pubspec.lock` and run `fvm flutter pub get --enforce-lockfile` instead of upgrading packages. |
| **`Unable to satisfy pubspec.yaml using pubspec.lock`** | Local Flutter SDK mismatch or `PUB_HOSTED_URL` pointing to a mirror (`pubspec.lock` pins `https://pub.dev`). Verify `fvm flutter --version` is `3.41.4` and override `PUB_HOSTED_URL` inside a transient subprocess:<br>`fvm exec pwsh -NoProfile -Command '$env:PUB_HOSTED_URL="https://pub.dev"; flutter pub get --enforce-lockfile; exit $LASTEXITCODE'` |
| **Slow Android Gradle downloads** | Configure a local proxy or temporary Gradle mirror locally, and verify `gradle-wrapper.properties` is clean before committing. |

## Logs and Windows Hotkey Diagnostics

- **Runtime logs**: View under **Settings → Advanced → Logs** and export via **More → Export**. Logs append to `logs.txt` in the app data directory (or external storage directory on Android) with credentials/cookies/tokens redacted, rotating to `logs.previous.txt` around `2 MiB`.
- **Windows global shortcut**: Configured under **Settings → General → Window → Global hide/restore shortcut** (off by default) and stored locally in `windows_hotkey.json`. Press the shortcut again or relaunch the app to restore a hidden window.
