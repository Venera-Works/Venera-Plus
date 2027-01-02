# Import Comic

[简体中文](import_comic.zh.md) · [Documentation Index](../README.en.md)

## Introduction

Tap **Import** in the top bar of **Library → Local Comics** to add comics from your device. Tapping any local title opens its details page with cover, synopsis, tags, and chapter list so you can start from the beginning, resume where you left off, or jump to a specific chapter (comics downloaded from website sources open online details when reachable and fall back to your local copy offline).

### Supported Formats Overview

| Format | Extensions | How It Is Stored Locally |
|---|---|---|
| **Image folder** | `.jpg` · `.jpeg` · `.jpe` · `.png` · `.webp` · `.gif` · `.avif` | Copied into the local library folder or linked in place |
| **Standard comic archive** | `.cbz` · `.zip` | Kept as the original archive and read page-by-page; archives containing only nested `.cbz` bundles are imported individually |
| **7z comic archive** | `.cb7` · `.7z` | Extracted into a local image folder on import |
| **PDF document** | `.pdf` (unencrypted) | Kept as the original PDF, rendered on demand by native page number with bookmark chapters and background batch import |
| **Image-based EPUB** | `.epub` (fixed-layout raster images) | Kept as the original EPUB and read in OPF `spine` order with navigation chapters (reflowable text EPUBs and `MOBI / AZW3` are unsupported) |

> [!NOTE]
> - Importing new comics never overwrites existing local titles with the same name or replaces legacy migrated favorite entries.
> - On Android, if an authorized external folder (SAF) is temporarily disconnected or loses permission, VeneraPlus preserves your configured path instead of silently switching to internal storage; reconnecting or re-authorizing restores access.

## Local Categories and Search

- **Custom virtual categories**: In **Library → Local Comics**, tap the current category name to switch categories or choose **New category**. Use **Move to category** in a comic's menu or multi-select bar to organize titles (categories live in the local database without moving files on disk; removing a category assignment or deleting a category returns its comics to **Uncategorized**).
- **In-shelf filtering**: The search box and tag filter inside Local Comics apply to the active category, matching title, author, and tags; selecting multiple tags requires **all** selected tags to match (AND filter).
- **Cross-library search**. On new installations, **Search** in the top bar defaults to **Aggregated** across all enabled sources. Use **Search in** to switch to **Local Comics** across all categories or an indexed **Cloud Library** with multi-tag filtering. Under **Settings → Search**, change **Default Search Target**, choose the scope of aggregated search, or use **Manage search sources** to enable, disable, and reorder sources.

## Local Favorites Folders

Local Favorites support a **two-level folder hierarchy**:

1. Under **Local** in the folder sidebar of **Library → Favorites**, select **New folder** to create a top-level folder.
2. Select any top-level folder and choose **New subfolder** from its menu (both parent folders and subfolders can hold comics directly).

- **Favorites on Home**. New installations show all local favorites on Home. Comics with the same source and ID appear only once. Choose **Home → More → Folders** or **Settings → Appearance → Home folder** to select a specific folder. You can also unlink Home from your favorites. Upgrades keep your existing choice.
- **Favorite order**. New installations show local favorites first, add new favorites at the top, and move a comic to the top of its folders after reading. Under **Settings → Library → Manage favorites**, adjust **Add new favorite to** and **Reorder after reading**. **Quick favorite folder** sets the destination for a long press on the favorite button. [App Data Synchronization](data_sync.en.md#snapshots-and-restore) preserves folder hierarchy and order.

## File-based Comics and Metadata

When importing a single `PDF`, image-based `EPUB`, `ZIP`, or `CBZ`, VeneraPlus creates a comic folder and keeps the original file inside it, alongside optional companion cover and metadata files prefixed with the **full filename**:

```text
Comic1/
├── Comic1.cbz
├── Comic1.cbz.cover.png
└── Comic1.cbz.metadata.json
```

- **Cover precedence**: Companion cover (`<full_filename>.cover.<ext>`) > embedded archive/OPF cover > first content page (page 1 for PDFs; a content page used as cover still appears normally in the reader).
- **Metadata precedence**: Valid fields in `<full_filename>.metadata.json` take priority while omitted fields fall back to embedded metadata (such as EPUB OPF fields or internal CBZ metadata); image folders read `metadata.json` inside the folder. The exact same folder layout works directly inside Cloud Comic Libraries (on Android, if single-file picker permissions hide sibling files, import the parent directory instead).
- **Bangumi scraping & binding**: Connecting Bangumi under **Settings → Bangumi** and enabling **Automatic metadata scraping** automatically matches local titles lacking metadata and writes `.metadata.json`; you can also re-scrape or manually bind a subject from the details menu (linked image folders require write permission). Valid `bangumiSubjectId` values automatically bind progress tracking (see [Automatic Bangumi Scraping](#automatic-bangumi-scraping)).

## Import a Multi-volume Comic

Under **Library → Local Comics → Import**, you can import multi-volume series either per work or in bulk:

- **Single multi-volume series** (choose **Single comic**): Select the series folder containing individual volume files (`CBZ`, `ZIP`, `PDF`, or image-based `EPUB`—mixed formats are supported). All volumes appear as one shelf entry with per-volume selection on the details page:

  ```text
  SeriesA/
  ├── SeriesA Vol.01.cbz
  ├── SeriesA Vol.02.pdf
  ├── SeriesA Vol.03.epub
  ├── cover.jpg
  └── metadata.json
  ```

  Root `cover.jpg` and `metadata.json` are optional series-level files, while individual volumes may still carry their own `<volume_filename>.cover.<ext>`.
- **Multiple editions**: Place alternate editions in subfolders such as `EPUB/` and `PDF/` (for custom edition names like `First Print/` and `Deluxe/`, include a root `metadata.json`), then switch editions from the details page or reader **Chapters** drawer.
- **Bulk flat directory import** (choose **Multiple comics**): When volumes of multiple series sit side-by-side in one folder, name files with clear series titles and volume numbers (e.g. `SeriesA Vol.01.cbz`, `SeriesA Vol.02.cbz`) and optional `SeriesA.metadata.json` / `SeriesA.cover.jpg`.

## Restore Local Downloads

**Before moving your library**, choose **Rebuild missing chapter indexes** from the toolbar or More menu in **Library → Local Comics**. You can check the whole library or a selection. VeneraPlus uses the existing database and matching image folders to build missing indexes. Existing files are preserved. The summary lists missing folders, ambiguous mappings and busy downloads. If both the database and index are gone, folder IDs alone cannot recover the original chapter titles.

If you kept your local download directory across a reinstall or migration but lost `local.db`, rebuild your local library index in place:

1. Verify under **Settings → Storage → Local Comics** that **Storage Path** points to the folder containing your comics.
2. Open **Library → Local Comics → Import → Restore local downloads**.
3. VeneraPlus scans the directory and registers entries without copying files or modifying favorites (existing titles, folders occupied by active/paused download tasks, and partially cleaned canceled downloads are skipped automatically).

When you download a multi-chapter comic as images, VeneraPlus saves `venera_chapters.json` in the comic's root folder. Copy this file along with the chapter folders to preserve chapter titles, groups and order. If the index is missing or unreadable, VeneraPlus uses folder names. The index only matches chapters present on disk and cannot restore deleted images.

> [!TIP]
> Selecting **Change Storage Path** in **Settings → Storage** pauses active downloads, copies your library to the new location, updates database references, and cleans up the old folder last. If interrupted, the migration resumes on the next launch.
>
> If Android cannot access the original folder, try reconnecting the storage device or granting access again. If the folder was deleted, select an **empty folder** and confirm that new comics should go there. Existing comics and unfinished downloads stay linked to the original folder. Changing the path leaves the original files untouched and cannot recover missing comics. Cancel to keep the original path.

## Comic Directory

Image folders can either place pages flat in the root directory or organize chapters into subfolders:

```text
Single-chapter flat folder          Multi-chapter folder
comic_directory/                    comic_directory/
├── cover.jpg  (optional)           ├── cover.jpg  (optional)
├── 0001.jpg                        ├── Chapter 01/
├── 0002.jpg                        │   ├── 001.jpg
└── ...                             │   └── 002.jpg
                                    └── Chapter 02/
                                        ├── 001.jpg
                                        └── 002.jpg
```

- **Titles & covers**: Folder name is used as the default title (overridable via `metadata.json`). `cover.<ext>` is used when present; otherwise the first image becomes the cover.
- **Page & chapter ordering**: Images sort naturally by filename (zero-padded names like `0001.jpg` are recommended). Chapter subfolders sort by extracted volume/chapter numbers (e.g. `Ch.1`, `02`, `Chapter 3`), unless explicit chapter ranges are defined in `metadata.json`.

## Archive

Comic archives (`.cbz`, `.zip`, `.cb7`, `.7z`) can contain flat images, a single wrapper directory, or chapter subfolders:

```text
CatsEye.cbz
└── CatsEye/
    ├── cover.jpg
    ├── Vol.01/
    │   ├── 001.jpg
    │   └── 002.jpg
    └── Vol.02/
        ├── 001.jpg
        └── 002.jpg
```

- Single `.cbz / .zip` archives are preserved in their original archive format; `.cb7 / .7z` archives are extracted to image folders.
- **Bundle splitting**: If a `.zip / .cbz` contains only nested `.cbz` files, each nested archive is imported as its own comic (preserving duplicate titles separately and reporting any corrupted sub-archive without aborting valid ones).

## PDF and Image-based EPUB

### PDF

- Select multiple PDFs at once via **Import → PDF comic files** to queue sequential background imports (closing the dialog lets you keep reading; check or cancel progress anytime from the PDF import panel on the Local Comics shelf).
- Pages render at native page indices, valid bookmarks pointing to distinct pages become chapters, and page 1 generates the default JPEG cover. Password-protected PDFs are not supported.

### Image-based EPUB

- Supports fixed-layout comic EPUBs where the OPF `spine` references raster images directly or via static XHTML `<img>` / SVG `<image>` wrappers.
- Reading order follows `spine`, metadata comes from OPF (overridable by companion `.metadata.json`), and multiple valid `nav` / `NCX` entries become chapters. Reflowable text EPUBs, raw vector SVG pages, external/out-of-bounds image URLs, and DRM files are rejected explicitly.

## Export separate CBZ files

Choose **Export separate CBZ files by chapter or volume** from a comic's menu or a multi-selection in **Local Comics**. The saved ZIP contains one CBZ per chapter or volume in reading order. Each has its own cover, page numbers starting at 1, `metadata.json` and `ComicInfo.xml`. Sequence numbers distinguish repeated titles. Volume names include the edition when available. Comics without chapters in a mixed selection export as whole books. Repair missing pages before exporting.

Use **Export as cbz** to keep all chapters of a comic in one file.

## Comic Archive and Restore

Choose and save a cloud or WebDAV destination under **Settings → Backup → Comic files → Archive settings** to back up local comics independently of `.venera` app data:

- **Upload backups**: Choose **Archive to cloud storage** from a local comic's menu (metadata and cover upload first, followed by the CBZ body; already-backed-up comics show **Archived**, and failed items can be retried individually or in bulk).
- **Restore backups**: Tap **Archive** in **Library → Local Comics** (or **Settings → Backup → Comic files → Browse Backed-up Comics**), select entries, and tap **Download and import** (legacy flat CBZ backups remain viewable, restorable, and deletable).
- **Per-backup directory layout**: Each new backup lives in its own subfolder containing a body-only `.cbz` alongside `.cbz.metadata.json` and `.cbz.cover.<ext>`—allowing the backup folder itself to be mounted directly as a Cloud Comic Library:

  ```text
  /venera_backup/SampleComic_2026-11-30_a1b2c3d4e5f60718/
  ├── SampleComic_2026-11-30_a1b2c3d4e5f60718.cbz
  ├── SampleComic_2026-11-30_a1b2c3d4e5f60718.cbz.metadata.json
  └── SampleComic_2026-11-30_a1b2c3d4e5f60718.cbz.cover.jpg
  ```

---

## Cloud Comic Libraries

Add remote folders under **Settings → Sources → Cloud Comic Libraries** and select the library in **Explore** to browse and stream comics on demand (see [Multi-cloud storage](multi_cloud.en.md) for account setup, [Downloads and missing-page repair](downloads.en.md) for offline downloads, and [App Data Synchronization](data_sync.en.md#sync-boundaries) for sync rules).

- **In-library & global search**: Tap the search icon inside a cloud library in **Explore** (or pick that library in global Search) to filter indexed works by title, author, and multi-tag AND combinations—even while offline.
- **Preloading**: Adjust **Number of images preloaded** under **Settings → Reader → Image** (default: `4`).

### Custom Covers

Open **⋯ → Replace cover** on a cloud comic's details page or full-screen cover viewer to upload a custom cover and clean up previous cover files; choose **Restore default cover** to delete the custom cover and fall back to folder/archive defaults (requires write permission). Companion cover paths follow the work layout:

- **Image folder / dedicated multi-volume folder**: `cover.<ext>` inside the series root folder
- **Single archive (`ZIP / CBZ / EPUB / PDF`)**: `<full_filename>.cover.<ext>` next to the file (e.g. `Book.cbz.cover.jpg`)
- **Flat multi-volume series grouped by title**: `<series_title>.cover.<ext>` next to the volume files

### Plain Directory Mode

Zero-configuration folder layout requiring no metadata files:

```text
/venera_comics/
└── CatsEye/
    ├── cover.jpg
    ├── Vol.01/
    │   ├── 001.jpg
    │   └── 002.jpg
    └── Vol.02/
        ├── 001.jpg
        └── 002.jpg
```

- Folder name becomes the comic title, subfolders become chapters (or root images form a single chapter), and empty/cover-only subfolders are ignored.
- Cover fallback order: root `cover.<ext>` → first root image → first readable chapter's `cover.*` or first page.

### Metadata-Marked Nested Layout

For deep category hierarchies (`Genre / Author / Series`), place a `metadata.json` file in each **comic root folder** to mark exact comic boundaries:

```text
/venera_comics/
└── Manga/
    └── TsukasaHojo/
        └── CatsEye/
            ├── metadata.json
            ├── cover.jpg
            ├── Ch.01/
            │   └── 001.jpg
            └── Ch.02/
                └── 001.jpg
```

- Any directory with `metadata.json` is treated as a single comic whose immediate subfolders are chapters, preventing deeper recursion (`metadata.json` takes highest priority; unmarked nested trees disambiguate using root images and chapter-naming patterns; see [Refresh, caches, and rate limits](multi_cloud.en.md#refresh-caches-and-rate-limits)).
- Real chapter subfolders always take precedence over `chapters` page ranges in `metadata.json`; virtual `chapters` ranges apply only when pages sit flat in the root folder.

> [!NOTE]
> If an older version previously misidentified a chapter folder as a standalone comic and wrote a `metadata.json` inside that chapter folder, delete that chapter-level `metadata.json` and refresh.

### Extracted CBZ Enhanced Mode

Extracted CBZ folders exported by VeneraPlus pair flat images with a UTF-8 `metadata.json` (plus `ComicInfo.xml` for third-party readers):

```json
{
  "title": "Cat's Eye",
  "author": "Tsukasa Hojo",
  "description": "Three sisters run a cafe while searching for their missing father's art.",
  "tags": ["Action", "Manga"],
  "chapters": [
    { "title": "Vol. 01", "start": 1, "end": 2 },
    { "title": "Vol. 02", "start": 3, "end": 4 }
  ],
  "bangumiSubjectId": 123456
}
```

| Field | Type | Rules |
|---|---|---|
| `title` | `string` | Display title; falls back to folder/file name if empty |
| `author` | `string` | Author name (may be empty) |
| `description` | `string` | Synopsis (populated from `summary` when scraped from Bangumi) |
| `tags` | `string[]` | Tag list (may be `[]`) |
| `bangumiSubjectId` | positive `int` or `null` | Linked Bangumi Subject ID for automatic progress binding |
| `chapters` | `array` or `null` | 1-based inclusive page ranges (excluding `cover.*`); must be ordered, non-overlapping, and within total page count |

### Automatic Bangumi Scraping

When connected under **Settings → Bangumi** (with write access on the remote folder):

- **Title and author matching**. With **Automatic metadata scraping** enabled (on by default for new installations), the app searches with the cleaned title first and gives full title matches precedence. It recognizes square brackets, enclosing parentheses, circle and author credits, original and translated titles written side by side, and extras separated by plus signs. Removing unknown tags or splitting an unclear extra requires a creator credit. With no unknown tags, an exact original and translated title on the same entry, or a main title followed only by recognizable bonus booklets, can establish a match. Magazine matches require the full title and issue date. Ambiguous or conflicting results stay unmatched to avoid repeating searches on refresh.
- **Volumes in multiple formats**. When one format uses pinyin initials, the app checks them against the full Chinese title if another format uses that title for at least one matching volume number. For example, `Nedpy 第01卷.pdf` and `女兒的朋友 第01卷.kepub.epub` can both match 女儿的朋友. Initials alone cannot establish a match. After the update, automatic scraping rechecks previously unmatched cloud titles on its next pass.
- **Background checks for standalone cloud archives**. Eligible archives, image-based EPUBs, and PDFs are checked on demand in the background, including unopened files and files with external covers. The app uses embedded metadata when available and writes successful Bangumi matches to a sibling `<full filename>.metadata.json` sidecar.
- **Create-only safety**: Automatic scraping writes new `metadata.json` files using create-only requests (merging official `meta_tags` and top 10 user tags without downloading Bangumi covers) and never overwrites existing or malformed JSON files.
  - On Quark Drive, the app uploads a temporary file and verifies it before renaming it. If you see a prompt to check an intermediate path, automatic retries for that title pause. Check the temporary file and destination on the drive before retrying manually.
- **Manual re-scrape & binding**:
  - Choose **⋯ → Rescrape metadata** on a local or cloud comic's details page, even when automatic scraping is off. You can cancel and retry while waiting for a match. Each Bangumi request has a 15-second limit. Manual matching has a 30-second limit including queue time. If timeouts persist, switch servers under **Settings → Bangumi → Website list**.
  - **Manually binding** a Bangumi subject performs an `ETag / Last-Modified` conditional update on `metadata.json` in the background—updating title, author, synopsis, tags, and `bangumiSubjectId` while preserving valid `chapters` ranges and custom fields (transient write failures queue locally for backoff retry without undoing the progress binding).

### On-Demand ZIP/CBZ, Image-based EPUB, and PDF Reading

Placing `.zip`, `.cbz`, image-based `.epub`, or `.pdf` files inside a Cloud Library folder enables instant streaming via HTTP Range without extracting files on the server:

#### Multi-file Volumes and Editions

- **Automatic series grouping**: Sibling files sharing a title and volume/chapter numbers (e.g. `Series Vol.01.epub`, `Series Vol.02.pdf`, `Series Vol.03.cbz`) group into a single work with seamless cross-format reading.
- **Numbered files in a series folder**. Create one folder per series under the library root. Names such as `01.pdf`, `2-3.pdf`, `Series04.pdf`, and `Series.04.5.pdf` are supported. A lone `Chapter 1.pdf` without a title uses its folder name. Include the series title in each filename when sharing a folder across series.
- **Editions and extras**. Folders such as `单行本/` (collected volumes), `官方同人/` (official fan works), and `AI 全彩/` (AI color edition) appear as separate groups. Unnumbered extras marked `特别篇` or `番外` follow the numbered volumes. To regroup an existing library, select it in Discover and choose **Full refresh** from the top-right menu.
- **Edition subfolders**: Subfolders like `EPUB/` and `PDF/` under a series directory appear as switchable chapter groups (continuous reading, auto-reading, and preloading stay within the active edition). Scans list member files lightly and parse archive headers only when a volume or cover is opened.

#### Image-based EPUB

Reads `META-INF/container.xml` → OPF `manifest` & `spine` in exact book order (**never sorting by image filename**), coalesces adjacent XHTML/SVG control documents to minimize round-trips, builds chapters from valid EPUB 3 `nav` / EPUB 2 `NCX` entries, and excludes explicit OPF cover pages from duplicate body pages.

#### PDF

Streams required byte ranges and renders requested pages on demand (`3×` scale capped at `3000px` longest edge, JPEG quality `92`), supporting non-linearized PDFs. **Page 1 serves as both default cover and body page 1**, valid multi-page bookmarks form chapters, and `<file>.pdf.metadata.json` can override metadata or page ranges.

#### ZIP/CBZ Volume and Chapter Directory

Uses valid `chapters` page ranges from companion or internal `metadata.json` first (allowing flat archives to define chapters without repacking), falling back to natural subfolder sorting (grouping nested paths like `Vol.01/Ch.01/` with page counts).

#### Archive Sidecar Metadata

Any archive can place a UTF-8 `<full_filename>.metadata.json` beside it (`Book.cbz.metadata.json`, `Book.epub.metadata.json`, `Book.pdf.metadata.json`) specifying only the fields you want to override—leaving omitted fields to fall back to internal archive/OPF/bookmark data without modifying the archive itself.

#### Range Reads and Caching

- **Reading on demand**. The reader uses one active content transfer per archive on each account and displays pages as their data arrives. Browsing folders and loading covers do not trigger large reads. Image folders still load one file at a time per page.
- **Data usage**. For files under `128 MiB`, the reader normally streams from the block containing the current page to the end of the file. Larger files start with `32 MiB` ranges, or `16 MiB` for files over `512 MiB`. Ranges grow during sequential reading. Jumping ahead prioritizes the new location. Closing the reader stops prefetching, though a fast connection may already have transferred a small archive in full.
- **Cache and rate limits**. Completed blocks count toward the cache limit in **Settings → Storage**. Reopening an archive reuses cached blocks after verifying the remote version. Smaller cache limits reduce read-ahead. The current page takes priority over covers, preloads, and background scans in the [shared account queue](multi_cloud.en.md#refresh-caches-and-rate-limits).
- **Server & container requirements**: Storage endpoints (including redirects and proxies) must return valid HTTP `206 Partial Content` responses. `ZIP / ZIP64` supports Store and Deflate only (encrypted, multi-part, or `7Z / CB7` streaming is unsupported).
