# Project Structure

[简体中文](project_structure.zh.md) · [Documentation Index](../README.en.md)

This document defines the directory layers across `lib/` and `test/`, feature-domain entry points, and dependency-direction rules used when adding features, refactoring modules, and reviewing changes.

## Top-Level Directory Layers

Dependencies flow strictly top-down (upper layers may import public entry points of lower layers; lower layers must never depend upward):

| Directory | Layer Role & Scope | Key Dependency Rules |
|---|---|---|
| `lib/app_runtime/` | **Runtime assembly**: Startup initialization (`init.dart`), headless CLI (`headless.dart`), Android download foreground-service binding, Windows global hotkey, and cross-domain callback wiring | Exported solely via `app_runtime.dart`; only `main.dart` may import this layer |
| `lib/app_shell/` | **App shell**: Main navigation container (`main_page.dart`), Home (`home_page.dart`), Library container (`library_page.dart`), and local lock screen (`auth_page.dart`) | Exported solely via `app_shell.dart`; `features/`, `routing/`, and lower layers must never import `app_shell/` |
| `lib/routing/` | **Navigation & ingress adapters**: Thin adapters translating pure domain targets, Deep Links, OS text shares, settings exits, and mobile/desktop WebViews into page routes | Keeps business models decoupled from concrete page implementations |
| `lib/features/` | **Feature domains**: Self-contained business domains grouping state, models, repositories/services, pages, and domain-specific widgets | External callers import `<domain>.dart` entry files rather than internal implementation files |
| `lib/components/` | **Shared UI components**: Reusable widgets, dialogs, and controls shared across multiple feature domains | Single-domain widgets belong inside their `features/<domain>/`; must not import `features/` |
| `lib/network/` | **Networking & remote storage**: HTTP transport, caches, cookies, chunked downloader, `webdav.dart`, and `remote_storage/` (unified OpenList/WebDAV access, range caching, and rate-limit scheduling) | Must not import `features/`; domain-specific download tasks and UI belong in their owning feature |
| `lib/foundation/` | **Cross-domain foundations**: `App` singleton (`app.dart`), settings persistence (`appdata.dart`), async queues, logging, localization, OpenCC, filesystem helpers (`file_system.dart`), file pickers & SAF `IOOverrides` (`file_interaction.dart`), base image providers, and Dart extensions (`extensions.dart`) | Lowest-level application layer; must not depend on any feature domain or shell layer |
| `pages/` · `utils/` | **Retired legacy directories** | Never add new Dart files here; place pages in `app_shell/` or `features/<domain>/`, and helpers in `foundation/` or the owning feature |

### Foundation & UI Extension Import Conventions

- **Narrow `foundation/app.dart` contract**: `app.dart` exposes only the `App` singleton and must not re-export `context.dart` or `widget_utils.dart`. Files using `BuildContext`, `Widget`, `TextStyle`, or `Color` helpers must explicitly import `foundation/context.dart` or `foundation/widget_utils.dart`; files that do not access `App` must not import `app.dart`.
- **Filesystem vs. platform file interaction**: Pure path manipulation, filename sanitization, directory copying, and byte formatting import `foundation/file_system.dart`. System file/folder pickers, save dialogs, share sheets, and Android SAF `IOOverrides` import `foundation/file_interaction.dart`.
- **Dart extensions**: Import `foundation/extensions.dart` rather than internal files under `foundation/extensions/`.

## Feature Domains (`lib/features`)

New feature domains follow this standard layout (boundaries follow business ownership; not every domain needs both persistence and UI):

```text
lib/features/<domain>/
  <domain>.dart          # Stable public barrel file (export-only)
  <domain>_page.dart
  ...
test/features/<domain>/
  <domain>_test.dart
```

### Feature Responsibilities and Public Entry Files

| Domain | Core Responsibilities | Public Entry File |
|---|---|---|
| `ai/` | OpenAI-compatible services, device-local settings, model lists and chat requests | `features/ai/ai.dart` |
| `app_update/` | Release checks, platform asset matching, Android APK downloads, and system installer launch | `features/app_update/app_update.dart` |
| `bangumi/` | Bangumi token connection, subject binding, episode/volume progress uploads, ratings, and local retry queue | `features/bangumi/bangumi.dart` |
| `comic_details/` | Comic detail page plus chapters, comments, favorite sheet, cover viewer, and thumbnail previews | `features/comic_details/comic_details.dart` |
| `comic_source/` | JS comic source models, parser, transactional script installation, JS data bridge, categories, and tag translation | `features/comic_source/comic_source.dart` |
| `comic_storage/` | Archive metadata schemas, image extension rules, and filesystem layout detection shared across local folders, CBZ, and cloud libraries | `features/comic_storage/comic_storage.dart` |
| `comic_widgets/` | Cross-domain comic cards, lists, and rating widgets (state and cover providers injected by `app_runtime`) | `features/comic_widgets/comic_widgets.dart` |
| `discovery/` | Unified `ExplorePage` (swipeable Browse/Categories for dual-capability sources), category lists, and rankings | `features/discovery/discovery.dart` |
| `favorites/` | Home bound-folder view (`ReadingFavoritesView`), two-level local folders, network favorites, and shared `comic_update_state.dart` | `features/favorites/favorites.dart` |
| `follow_updates/` | Scheduled and manual update checks, request scheduling, and refresh summaries shared across UI and headless CLI | `features/follow_updates/follow_updates.dart` |
| `history/` | Reading history, independent `reading_stats` persistence, Reading Records UI, and single-page image favorites data | `features/history/history.dart` |
| `image_favorites/` | Single-page image favorites browser, gallery grid, and full-screen viewer | `features/image_favorites/image_favorites.dart` |
| `local_comics/` | Local library, virtual categories, image/archive/cloud-original download tasks, multi-format import/export, and multi-volume models | `features/local_comics/local_comics.dart`, `import_export/import_export.dart` |
| `reader/` | Reader page, layout views, gestures, chapter-completion events, clipboard image export, and volume-key listener | `features/reader/reader.dart` |
| `remote_library/` | Cloud/WebDAV directory discovery, multi-volume grouping, organization preview and execution, metadata scraping, streaming reader, and worker-isolate SQLite index | `features/remote_library/remote_library.dart` |
| `search/` | Search home, per-source results, aggregated search, and shared local/cloud multi-tag query filters | `features/search/search.dart` |
| `settings/` | Settings navigation (18 pages under Preferences / Content / Data / Services / System, see [Settings Pages](../README.en.md#settings-pages)) and shared controls | `features/settings/settings.dart` |
| `storage/` | Unified cloud/WebDAV account editor, web sign-in, token import, and remote directory picker UI | `features/storage/storage.dart` |
| `sync/` | `.venera` app-data sync, top-bar `SyncActionButton`, manual backup/restore, and comic archive cloud backup | `features/sync/sync.dart` |

### Remote Library Boundaries

- **Strict barrel boundary**: All external callers access `RemoteLibrary*` types exclusively through `features/remote_library/remote_library.dart`.
- **Split responsibilities & resident isolate**: `remote_library_engine.dart` coordinates source adaptation reusing `comic_storage/` rules, while `remote_library_repository.dart` delegates all SQLite work on `remote_library.db` (including legacy DB migration) to a dedicated resident background isolate.
- **Progressive updates & compatibility**: Scans publish work summaries immediately, fill metadata in the background, and inspect volumes on demand; legacy `sourceKey` values and persisted keys remain backward-compatible.

## App Shell and Runtime Assembly

### `lib/app_shell`

- `main_page.dart`: Hosts **Home**, **Library**, **Explore**, and **Settings** tabs alongside the global app bar (Sync button, Search button, and Home's right-hand folder/layout menu).
- `home_page.dart`: Mounts `ReadingFavoritesView` for the user-bound favorite folder with pull-to-refresh, a draggable scrollbar, and a quick Reading Records FAB.
- `library_page.dart`: Coordinates **Comic Favorites**, **Local Comics**, **Image Favorites**, and **Reading Records**, remembering the active tab and per-tab scroll offsets via `NestedScrollView`.
- `auth_page.dart`: Local authentication lock screen used on startup and foreground resume.

### `lib/app_runtime`

- `init.dart`: Runs serial and parallel startup stages and wires **cross-domain runtime callbacks**—connecting source-data and history mutations to `DataSync`, registering runtime cloud sources, routing reader chapter-completion events to `LocalFavoritesManager` and `BangumiService`, and injecting tile state/cover resolvers into `comic_widgets`.
- `android_downloads.dart`: Binds the existing `LocalManager` download queue to the Android foreground service and notification actions without creating a second download engine.
- `windows_hotkey.dart`: Wires the Windows global hide/restore shortcut and its device-local JSON config.
- `headless.dart`: Entry point for `--headless` CLI commands.

## Tests

Unit and widget tests mirror `lib/`:

- `lib/features/<domain>/` → `test/features/<domain>/`
- `lib/foundation/`, `lib/network/`, `lib/components/`, `lib/app_runtime/`, `lib/routing/`, `tool/` → matching folders under `test/`
- `test/support/`: Shared test utilities such as the native SQLite probe (`sqlite.dart`); widget tests doing real disk/SQLite IO coordinate via `test/widget_test_io.dart`.

Platform smoke and native tests live in dedicated directories:
- `test/integration/` & `test/driver/`: Device integration scenarios (`platform_smoke.dart`) and host drivers (`platform_smoke_driver.dart`), intentionally omitting `_test.dart` so standard `flutter test --coverage` runs do not collect them.
- `test/native/` & `windows/tests/`: Native JUnit (Android) and CTest (Windows C++) suites. For invocation flags, see [Build and Development — Quality Checks](../development/build.en.md#quality-checks).

## Automated Boundary Checks

`.github/scripts/check_structure_imports.py` scans all `import`, `export`, and `part` directives under `lib/` (pass `--print-feature-dependencies` to inspect cross-feature import counts) and enforces:

1. **No retired directories**: Source files must never reappear under `lib/pages/` or `lib/utils/`.
2. **Strict downward dependencies**: Feature and foundation layers must never import `app_shell/`; nothing outside `main.dart` may import `app_runtime/`; `foundation/`, `network/`, and `components/` must never import `features/`.
3. **Runtime-injected cross-domain boundaries**:
   - `features/comic_source/` must not import `history/`, `sync/`, or `remote_library/` directly (shared contracts live in `foundation/history_contract.dart`).
   - `features/comic_widgets/` must not import `favorites/`, `history/`, or `local_comics/` directly.
4. **Enforced feature barrels & no `part` regressions**: External files must use `<domain>.dart` barrels (with every file inside `remote_library/` gated), and modularized files in `reader`, `settings`, `history`, `favorites`, `comic_details`, `comic_source`, and `image_favorites` must not revert to `part / part of` monoliths.
5. **Explicit UI extension imports**: Guarded modules that do not reference the `App` singleton must import `foundation/context.dart` or `foundation/widget_utils.dart` directly rather than `foundation/app.dart`.

## Migration Checklist

1. Move source and test files with `git mv` to preserve history, then update package and relative imports.
2. Confirm with `rg` that no stale path references remain.
3. Run `python .github/scripts/check_structure_imports.py` and verify zero violations.
4. Format modified `.dart` files with `fvm dart format`, verify formatting, and run scoped `fvm flutter analyze` and `fvm flutter test`.
5. Record user-visible changes only under Unreleased in `CHANGELOG.md`; run Git commits or branch operations only when explicitly requested.
