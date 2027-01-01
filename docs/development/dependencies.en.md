# Dependency Governance

[简体中文](dependencies.zh.md) · [Machine-Readable Inventory](git_dependencies.json) · [Replacement Audit](dependency_audit.en.md) · [Documentation Index](../README.en.md)

This document defines governance rules for VeneraPlus's direct dependencies, with particular focus on Git dependencies resolved outside `pub.dev`. While `pubspec.lock` guarantees reproducible resolution, it does not replace explicit documentation of provenance, custom patches, and security maintenance ownership.

## Core Rules

- **Commit together**: Always commit matching updates to `pubspec.yaml` and `pubspec.lock` together.
- **Prefer `pub.dev` releases**: Use stable `pub.dev` versions whenever possible; every Git fork requires a documented rationale.
- **Immutable commit pins**: Pin every Git dependency to an exact commit SHA—never a default branch, `main`, or `HEAD`.
- **No uninventoried Git tools**: Never bypass the project inventory with `dart pub global activate -s git` in scripts or workflows (enforced automatically by the dependency checker).
- **Mandatory upgrade review**: Audit upstream diffs, security advisories, licenses, target-platform builds, and regression tests on every upgrade; publishing a fork to `pub.dev` does not waive diff audits or upstreaming plans.

## Critical Native and Platform Dependency Boundaries

- **`sqlite3` (`3.5.2`, v3 architecture)**: Uses Dart Build Hooks for prebuilt native binary provisioning and FFI bindings, replacing the legacy `sqlite3_flutter_libs` plugin without relying on system SQLite installations.
- **Built-in super-resolution** directly uses the versions already pinned in the lockfile, `hooks 2.0.2`, `code_assets 1.2.1`, and `native_toolchain_c 0.19.2`. The `hook/build.dart` script uses the local C toolchain for the target platform to compile the project's C11 inference kernel with the pinned weights in `weights.h`. Flutter tests also require a host C toolchain. Other native dependencies continue to use their existing prebuilt binaries. Maintainers can use the [weight generation script](../../tool/prepare_sr_weights.py) to update the Anime4K and Anime4KCPP ACNet weights. The [license file](../../native/super_resolution/LICENSE) records their sources and MIT licenses.
- **`dynamic_color` (pinned at `1.8.1`)**: `1.9.0` introduced an AGP 8 build regression, and `2.0.2` pulls in `material_ui ^1.0.0` requiring Flutter >= 3.44 / Dart >= 3.12 (incompatible with our pinned Flutter `3.41.4` / Dart `3.11.1`).
- **`rhttp` (`0.15.1`) & `flutter_rust_bridge` (`2.11.1`)**:
  - **Bridge version lock**: Both `dependencies` and `dependency_overrides` keep `flutter_rust_bridge 2.11.1` (standalone Dependabot updates are ignored). Native Cargo manifests pin the FRB runtime and macros to upstream commit `d59f05b6b0da3606933385f80cbd9e21cc35b59c`, preserving the `2.11.1` wire protocol while fixing post-cancellation callback crashes.
  - **Signed prebuilts**: Built and signed by `Venera-Works/Venera-rhttp` (current release [`precompiled_0e7b70128a35aba34bb796ae014a5924`](https://github.com/Venera-Works/Venera-rhttp/releases/tag/precompiled_0e7b70128a35aba34bb796ae014a5924), Rust `1.88.0`). All four lock/config files under `native/prebuilts/rhttp/` mirror the resource repository, and missing artifacts or signature mismatches fail the build immediately.
  - **Security crate pins**: Locks `bytes 1.11.1`, `rustls 0.23.46`, `rustls-webpki 0.103.14`, `time 0.3.47`, `quinn-proto 0.11.19`, `quinn-udp 0.5.16`, `url 2.5.9`, `form_urlencoded 1.2.3`, and `cookie 0.18.3` (covering memory bounds, TLS/CRL validation, QUIC fixes, URL origin recursion [RUSTSEC-2026-0592](https://rustsec.org/advisories/RUSTSEC-2026-0592.html), and private cookies [RUSTSEC-2026-0594](https://rustsec.org/advisories/RUSTSEC-2026-0594.html)). The `serde_json 1.0.157` pin fixes a JSON validation bypass when deserializing `RawValue` from a `Map` ([RUSTSEC-2026-0649](https://rustsec.org/advisories/RUSTSEC-2026-0649.html)).
- **`image` (`4.13.1`) & `archive` (`4.7.1`)**: Dart fallback ZIP/CBZ extraction preserves raw legacy filename bytes via Latin-1, attempts UTF-8 first before GBK recovery, and sets `throwOnError: true` so corrupted compressed entries propagate errors cleanly.
- **`pdfrx` (`2.4.7`) & `pdfium_dart` (`0.2.5`)**: Cloud PDFs query `FPDFAvail` and fetch bounded byte ranges between native calls; native callbacks read cached bytes synchronously, and all PDFium work runs on the serialized `PdfrxEntryFunctions.compute` worker before releasing handles on close (`ffi 2.2.0` and `pdfium_dart 0.2.5` are declared directly alongside `pdfrx 2.4.7`).
- **OpenList Core (`core-v0.1.0-beta.15`, RPC ABI `1`)**: Released independently by `Venera-Works/Venera-OpenList-Core` and pinned via `native/openlist_core/core.lock.json` without compiling Go in application workflows.

## Current Git Dependencies

| Package | Pinned Commit / Source | Upstream & License | Reason for Retaining Custom Fork |
|---|---|---|---|
| `flutter_qjs` | `Venera-Works/Venera-flutter_qjs@6db68c29e7c26c81502c4b4c95275a2644770c2a` | `venera-app/flutter_qjs` · MIT | Organization-maintained TypedData scan optimization and QuickJS-NG security/coroutine teardown patches (see [UPSTREAM.md](https://github.com/Venera-Works/Venera-flutter_qjs/blob/6db68c29e7c26c81502c4b4c95275a2644770c2a/UPSTREAM.md)) |
| `photo_view` | `a1255d1b5945aad4b7323303ec2ecdf0c90ffc4c` | Unrecorded fork upstream · MIT | Adjusts `PhotoViewCoreState` animation positioning relied upon by reader zoom and gestures |
| `scrollable_positioned_list` | `09e756b1f1b04e6298318d99ec20a787fb360f59` | `google/flutter.widgets` · BSD-3-Clause | Adds `scrollControllerCallback` and `scrollBehavior` used by continuous-reader positioning |
| `desktop_webview_window` | `7801fc582ecf5a7351632887891ecf309a7b2583` | `wgh136/flutter_desktop_webview` · Undeclared | Desktop proxy and Windows ARM64 build fixes; replacement requires full desktop verification |
| `flutter_inappwebview` | `3ef899b3db57c911b080979f1392253b835f98ab` | `pichillilorenzo/flutter_inappwebview` · Apache-2.0 | Fixes `GraphicsContext` deallocation leaks used by web login and Cloudflare flows |
| `lodepng_flutter` | `ac7d05dde32e8d728102a9ff66e6b55f05d94ba1` | Unrecorded fork upstream · Placeholder license | Android NDK r28 build compatibility for native PNG encoding/decoding |
| `webdav_client` | `2f669c98fb81cff1c64fee93466a1475c77e4273` | `wgh136/webdav_client` · BSD-3-Clause | `RHttpAdapter` integration and multi-auth compatibility for WebDAV reading and backups |
| `flutter_saf` | `a5545b17d6a7f4c18f0d612239b56de624cd5738` | `venera-app/venera-prime` (`packages/flutter_saf`) · Placeholder license | Preserves `0.0.1` plugin compatibility while adding directory-handle, JNI lifetime, and generic DocumentsProvider fixes |
| `flutter_7zip` | `b33344797f1d2469339e0e1b75f5f954f1da224c` | `wgh136/flutter_7zip` · Placeholder license | Native build fixes for `7Z / CB7` import and archive extraction fallback |

> [!WARNING]
> **Known Licensing Debt**: `desktop_webview_window` declares no license, and `lodepng_flutter`, `flutter_saf`, and `flutter_7zip` contain template placeholder `LICENSE` files. Clarify licensing with maintainers before upgrading, or migrate to clearly licensed alternatives. Full machine-readable pins live in [git_dependencies.json](git_dependencies.json) and audit notes in [Git Dependency Audit](dependency_audit.en.md).

## Upstreaming and Upgrade Workflow

1. Diff the pinned commit against its upstream baseline.
2. Upstream generic fixes as minimal pull requests; document and test project-specific patches locally.
3. Apply upstream security fixes to the fork first, verify builds/tests, and then update our pinned SHA.
4. Record explicit risk notes for unmaintained dependencies that cannot yet be replaced—never switch to floating branches.

## Review Checklist

- [ ] `pubspec.yaml` pins immutable full commit SHAs (never branches or `HEAD`).
- [ ] `pubspec.lock` resolved commits match both `pubspec.yaml` and `git_dependencies.json`, passing `fvm dart tool/check_git_dependencies.dart`.
- [ ] `fvm flutter pub get --enforce-lockfile`, scoped `fvm flutter analyze`, and affected `fvm flutter test` suites pass.
- [ ] Native-impacted platforms have been built and verified in authorized local or CI environments (dependency preparation alone is not runtime verification).
- [ ] Licenses, security advisories, upstream diffs, and rollback steps are documented in the PR.
