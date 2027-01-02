# Documentation Index

[简体中文](README.md) · [Back to Repository Root](../README.md)

This is the English index for `docs/`. Except for research notes under `experiments/`, all formal documents are maintained in paired `topic.zh.md` and `topic.en.md` files.

> [!NOTE]
> Documentation tracks the current branch and may describe features that have not shipped in a stable release yet. Check the root [CHANGELOG](../CHANGELOG.md) for per-release changes.

## User and CLI Guides

- **[Import Comic & Cloud Format Guide](user/import_comic.en.md)** ([中文](user/import_comic.zh.md)): Local folder, archive, PDF, and image-based EPUB import rules, multi-volume grouping, metadata schemas, and comic archive backups.
- **[Downloads and Missing-page Repair](user/downloads.en.md)** ([中文](user/downloads.zh.md)): Downloading original cloud files vs. per-page images, missing-page tolerance, and resumable transfers.
- **[Multi-cloud Storage](user/multi_cloud.en.md)** ([中文](user/multi_cloud.zh.md)): Connecting Baidu Netdisk, Quark, 115, 123 Pan, OneDrive, Google Drive, and WebDAV, plus library refresh and rate-limit rules.
- **[App Data Synchronization](user/data_sync.en.md)** ([中文](user/data_sync.zh.md)): Cross-device `.venera` snapshot sync, manual backup/migration, follow-update state merging, and keyword blocking rules.
- **[Switching Sources and Bangumi Sync](user/bangumi_groups.en.md)** ([中文](user/bangumi_groups.zh.md)): Migrating favorites across sources, syncing reading progress to Bangumi, and configuring custom Bangumi mirrors.
- **[Automatic Reading and Reading Information](user/automatic_reading.en.md)** ([中文](user/automatic_reading.zh.md)): Auto-advance, double-page pairing, vertical strip paging, viewing original images, reading statistics, and diagnostics.
- **[Reader Side Margins](user/reader_width.en.md)** ([中文](user/reader_width.zh.md)): Adjusting horizontal margins in vertical continuous and webtoon modes, plus adaptive image-width targets.
- **[Headless Mode](user/headless.en.md)** ([中文](user/headless.zh.md)): Running data sync, source script updates, and subscription checks from the command line.

## Settings Pages

Use **Search settings** to find an option by name or keyword, such as “preload” or “cache”. Select a result to open the relevant page or dialog, scroll to the option and briefly highlight it. If a prerequisite is missing, search explains why and points to the setting to adjust first. For example, searching for “Side margins” in horizontal Gallery points to **Reading mode**. Searching leaves your preferences unchanged.

The 18 settings pages are organized into five groups.

| Group | Pages | What You Configure Here |
|---|---|---|
| **Preferences** | General · Appearance · Comic Cards · Reader | Language, startup page, app lock, keys, themes, navigation, card actions and layouts, reader layout and controls |
| **Content** | Library · Search · Blocking rules · Sources | Favorites, history retention, search sources, aggregated search, keyword filters, website extensions and cloud comic libraries |
| **Data** | Storage · Sync · Backup · Reading statistics | Local storage, downloads, cache, sync, `.venera` export and restore, comic archives and reading time |
| **Services** | Cloud Accounts · Bangumi · AI services | Cloud authorization, Bangumi progress and metadata, [cloud file organization and AI usage](user/multi_cloud.en.md#cloud-file-organization) |
| **System** | Network · Debugging · About | Proxy, DNS overrides, logs, script debugging, update checks, release channels and download channels |

The main navigation shows **Home**, **Library**, **Explore**, and **Settings** by default. Under **Settings → Appearance → Navigation**, hide unused entries, move **Settings** to the bottom left, or add **Reading Records** to the main navigation. In Classic, **Bottom left** applies only to the sidebar. The bottom navigation bar keeps its original order. **Settings → General → Startup Page** lists only visible options. Hiding the current startup page shows a message naming its replacement. When no options remain, the app opens the standalone **Reading Records** page if enabled, otherwise **Settings**.

**New installations use Modern by default. Upgrades keep your existing settings.** Choose **Classic** or **Modern** under **Settings → Appearance → Interface style**. The change takes effect immediately on this device only. Theme mode, theme color, card layout, and reading preferences stay the same.

With **Modern** enabled, tap the navigation icons in the Appearance preview to try the current colors and transitions. On phones and in narrow desktop windows, comic details show two equal-sized buttons with **Download** on the left and **Read** or **Continue** on the right. Drag the handle at the top of the folder, search filter, reader settings, or chapter panel to adjust its height. On wide screens these panels open from the side. When space allows, comic details keep the cover and reading controls on the left while the right pane scrolls independently. System reduced motion and E-Ink display settings limit interface animations.

In **Modern**, content on Home and Explore scrolls behind the floating navigation controls. Drag the slim scrollbar on the right of Home or local favorites to move through a long list. In Explore, **Browse** and **Categories** share a row with the comic source selector and switch to icons when space is tight. On desktop, the source list opens next to the selector.

On a wide desktop window in **Modern**, click the app icon in the top-left corner to switch between the full sidebar and icons only. In full screen, use the button at the top of the sidebar. Narrower windows automatically switch to icons or bottom navigation. Widen the window again to restore your choice for the current session.

In **Modern**, Library tabs adjust their spacing to fit the available width. Swipe horizontally if the labels need more room. Image Favorites groups search, sort, and multi-select at the top right. In both styles, Reading Records, local favorites, and Local Comics keep the title and actions on one row. Open **More** to find actions that don't fit.

On new installations, **Home folder** defaults to **All**, which includes every local favorites folder. Comics with the same source and ID appear only once. Choose **Home → More → Folders** or **Settings → Appearance → Home folder** to select a specific folder. You can also unlink Home from your favorites.

**Show continue reading** is on by default for new installations and saved on this device only. In Modern, with favorites linked to Home and Reading Records accessible, you can change it under **Settings → Appearance → Home** or in the top-right menu on Home. The card shows the most recent comic among the last 20 records that appears in your Home collection, has reading progress, and passes your keyword filters. Tap to resume reading. If none qualify, the card stays hidden.

Under **Settings → Comic Cards → Comic taps**, new installations set **Default opening action** to **View Detail** and **Local favorites** to **Read directly**. Local favorites can also follow the default or open details. The same choice applies to favorites on Home. Local-only comics and online favorites always follow the default. Direct reading prefers a complete local copy and can fall back to the details page.

While reading, open **More → Details** in the upper-right corner to see the current comic’s description and chapters. Go back to pick up where you left off.

New installations also use the following defaults.

- **Reader** uses **Gallery (Right to Left)** with page animation and double-tap zoom enabled.
- **Library** shows local favorites first, puts new favorites at the top, and moves a comic to the top of its folders after reading. Change the last option under **Settings → Library → Manage favorites → Reorder after reading**.
- **Search** defaults to **Aggregated**. Change it under **Settings → Search → Default Search Target**.
- **Bangumi** enables progress sync and automatic metadata scraping. Both require a connected account. Progress sync also requires a linked title.

On Android, enable **Scroll interface with volume keys** under **Settings → General → Keys** to scroll the current page. You can then enable **Hold Volume Up to go back**. Both options are off by default. In the reader, **Turn page by volume keys** works independently. When it is off, the keys adjust the system volume.

Enable **E-Ink display** under **Settings → Reader → E-Ink** for a grayscale interface and fewer animations in navigation, dialogs, and the reader toolbar. Comic images retain their original colors. Page flashes apply only in gallery modes.

Under **Settings → About**, **Check for updates on startup** is on by default. Upgrades preserve your saved preference. Choose an update channel (Stable or Beta) and a download channel (GitHub by default, or Gitee) independently. Startup and manual checks, release notes and downloads all use the selected download channel. If the mirror is behind or unavailable, switch channels and check again. The app asks before downloading or installing updates.

> [!TIP]
> Open the active download queue directly via the **Downloading** button in **Library → Local Comics**.

## Reading Records and Search Results

- Use the toolbar in **Reading Records** to switch between the list and gallery. Choose automatic layout or 2–6 columns independently of Favorites. Multi-select visible records to save them to one local folder. Canceling the folder picker keeps your selection.
- In single-source results, selections persist across pages. Each comic from the same source counts once. Under **More → Select range**, tap the two endpoints in either order. Changing pages resets an unfinished range. Select all, invert and deselect apply to the current page or the loaded results in continuous mode. Use **Clear all selections** to clear every page.
- After switching sources, use Back to return through previous results with their filters and scroll positions intact. Submitting another query or changing filters clears the current selection.

## Developer API

- **[Comic Source Guide](api/comic_source.en.md)** ([中文](api/comic_source.zh.md)): Models, chapter-ordering contracts, and debugging workflow for JavaScript comic source extensions.
- **[JavaScript API](api/js.en.md)** ([中文](api/js.zh.md)): Built-in QuickJS runtime APIs for networking, HTML parsing, encoding/crypto, image processing, and UI prompts.
- **[Minimal comic source example](examples/minimal_source.js)**: Self-contained starter template using fictitious example domains.

## Architecture

- **[Project Structure](architecture/project_structure.en.md)** ([中文](architecture/project_structure.zh.md)): Directory boundaries across `lib/` and `test/`, feature entry files, and import-direction rules.

## Development and Builds

- **[Build and Development](development/build.en.md)** ([中文](development/build.zh.md)): FVM setup, prebuilt native dependencies, quality gates, per-platform packaging, and release workflows.
- **[Dependency Governance](development/dependencies.en.md)** ([中文](development/dependencies.zh.md)): Native dependency constraints, Git dependency pinning rules, and upgrade checklists.
- **[Git Dependency Audit](development/dependency_audit.en.md)** ([中文](development/dependency_audit.zh.md)): Provenance audit, patch scope, and replacement requirements for pinned Git packages.

## Experiments

- [图片增强实验](experiments/image_enhancement.zh.md) (Chinese only)
- [CopyManga 图片请求兼容性技术预研](experiments/copy_manga_compatibility.zh.md) (Chinese only)
- [VeneraPlus 品牌与应用身份迁移计划](experiments/venera_plus_identity_migration.zh.md) (Chinese only)

## Directory Rules and Maintenance Principles

| Subdirectory | Purpose | Language Policy |
|---|---|---|
| `user/` | End-user guides, file layout rules, and CLI usage | Chinese and English |
| `api/` | Extension developer guides and JS runtime references | Chinese and English |
| `architecture/` | Directory boundaries, module contracts, and import rules | Chinese and English (Chinese is the primary entry) |
| `development/` | Local setup, builds, testing, and troubleshooting | Chinese and English (Chinese is the primary entry) |
| `examples/` | Minimal code samples referenced by API guides | Shared across both languages; comments in Simplified Chinese |
| `experiments/` | Technical research, design notes, and migration tracking | Chinese only; not a public roadmap commitment |

- **Focused root README**: Keep the root `README.md` concise and user-oriented; place detailed guides under `docs/`.
- **Bilingual parity**: Keep behavior, defaults, UI paths, and internal anchors synchronized across `.zh.md` and `.en.md` pairs (with Chinese maintained first when changes land).
- **Source of truth**: Rely on `pubspec.yaml`, `pubspec.lock`, and native lockfiles for exact versions; never present historical test logs as current verification.
- **Extension boundary**: Comic source documentation covers only the extension interface and runtime contract, and must never provide, recommend, maintain, or verify third-party comic sources.
