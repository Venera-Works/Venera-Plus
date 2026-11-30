# Import Comic

[中文](import_comic.zh.md) · [Documentation index](../README.en.md)

## Introduction

VeneraPlus imports image directories, comic archives, PDFs, and image-based EPUBs. In **Library → Local Comics**, tap a book to see its cover, description, tags, and chapters. You can then start reading, resume your last page, or open a specific chapter. Downloads from a comic source open that source’s details when available and can be read from the local copy offline.

In the main **Search** tab, select **Local Comics** to search across local categories, or select a cloud library by name to search its indexed titles. **Aggregated Search** shows results across enabled sources. Use the gear beside **Search in**, or open **Settings → Browsing and Favorites → Search Sources**, to add, remove, or reorder sources.

In the local library, search the current category by title, author, or tag. Select multiple tags to find books that have all of them. You can move several comics into a category together. Removing the category assignment or deleting a category returns its comics to **Uncategorized**.

Supported comic image extensions are `jpg`, `jpeg`, `jpe`, `png`, `webp`,
`gif`, and `avif`.

Favorites restored from an older device are preserved. Importing a new comic does
not replace or automatically associate it with those entries, even when no
destination favorites folder is selected. If the favorites data cannot be read,
the import fails and can be retried after the data is repaired.

When an Android document provider is offline or its permission expires, the app
keeps the configured storage location instead of switching to a new local
directory. Restore the connection or grant access again to reuse that location.

## File-based Comics and Metadata

Importing a PDF, image-based EPUB, ZIP, or CBZ copies the original file into a directory named after the file without its extension. The reader loads pages from that copy.

```text
Book/
├── Book.zip
├── Book.zip.cover.png
└── Book.zip.metadata.json
```

Both companion names start with the **complete file name**. The app uses an existing matching cover first, then the designated cover inside the file, then the first body image. A PDF defaults to its first page. A body image used as the default cover still counts as a readable page. A metadata file appears when you supply one or scraping succeeds. Embedded information can supply the details on its own. On Android, use directory import to include companion files when the system grants access only to the selected document.

Fields supplied in the sibling JSON take precedence over embedded metadata. Image directories use their own `metadata.json`. Supported fields include title, author, tags, description, Bangumi subject ID, and one-based chapter ranges. Reopen the details after editing the metadata. A cloud library can read the same files when you place the directory under its scan root.

With Bangumi connected and **Automatic metadata scraping** enabled, the app looks for matches for imported books that lack both sibling and embedded metadata. You can also retry scraping or select a subject in the details menu. Automatic matches only create new metadata files. Selecting a subject merges its information while preserving valid chapter ranges and custom fields. Linked image directories need write access to save the result in the original directory. A valid `bangumiSubjectId` uses the same automatic binding as a cloud library. An uncollected subject is added as **Wish**, and later progress updates follow the Bangumi automatic sync setting.

## Import a Multi-volume Comic

Open **Library → Local Comics → Import → Single Comic** and select the folder for the whole series. Each volume can be a CBZ, ZIP, PDF, or image-based EPUB. You can mix these formats. The app keeps each original file and adds one book to the shelf. Open its details to choose a volume.

```text
Book/
├── Book Vol.01.cbz
├── Book Vol.02.pdf
├── Book Vol.03.epub
├── cover.jpg
└── metadata.json
```

The optional `cover.jpg` and `metadata.json` describe the whole book. Bangumi scraping writes to this `metadata.json`. Each volume can also have its own companion files, such as `Book Vol.01.cbz.cover.png`.

To keep multiple editions, place their volumes in separate folders such as `EPUB/` and `PDF/`. Choose an edition on the details page. To use your own edition names, such as `First print/` and `Reprint/`, put a `metadata.json` in the book’s root folder and place each edition’s volume files directly in its folder.

Use **Multiple Comics** to import several books at once. When they share a folder, include the series title and volume number in each filename, such as `Book Vol.01.cbz` and `Book Vol.02.cbz`. Use `Book.metadata.json` and `Book.cover.jpg` for that series in the shared folder.

## Restore Local Downloads

If you migrated the app and kept the local download folder but lost `local.db`,
you can restore the local database by scanning the current local path.

- Open `Library` -> `Local Comics` -> top bar `Import` -> `Restore local downloads`.
- The app scans the current local storage path and rebuilds entries. It skips folders used by queued or paused downloads. If cleanup of a canceled download fails or is interrupted, the scan continues to skip the leftover folder after an app restart.
- It does not copy files or add favorites.
- Duplicates (same title or directory) are skipped.

Make sure the local storage path in `Settings → Storage and Sync → Local Storage and Downloads` points to the folder that contains
the downloaded comics before running this.

## Comic Directory

An image directory can hold all pages together or organize them into chapter folders.

**Without Chapter**

```
comic_directory
├── cover.[ext]
├── img1.[ext]
├── img2.[ext]
├── img3.[ext]
├── ...
```

**With Chapter**

```
comic_directory
├── cover.[ext]
├── chapter1
│   ├── img1.[ext]
│   ├── img2.[ext]
│   ├── img3.[ext]
│   ├── ...
├── chapter2
│   ├── img1.[ext]
│   ├── img2.[ext]
│   ├── img3.[ext]
│   ├── ...
├── ...
```

The file name can be anything, but the extension must be a valid image extension.

The page order is determined by the file name. App will sort the files by name and display them in that order.

Cover image is optional. 
If there is a file named `cover.[ext]` in the directory, it will be considered as the cover image.
Otherwise, the first image will be considered as the cover image.

The directory name supplies the default title, which metadata can override. When importing chapter folders from a local directory or a CBZ, the app orders them by the volume and chapter numbers in their names. For example, `第1话`, `02`, and `Chapter 3` appear in that sequence. Explicit chapter ranges in an archive’s `metadata.json` retain their listed order.

## Archive

VeneraPlus supports importing comics from archive files.

Archive files are intended for import, export, backup, migration, and distribution. They must follow [Comic Book Archive](https://en.wikipedia.org/wiki/Comic_book_archive_file) format.

Currently, VeneraPlus supports the following archive formats:
- `.cbz`
- `.cb7`
- `.zip`
- `.7z`

An archive may contain images directly, or it may contain one top-level folder.
If the top-level folder contains chapter folders, VeneraPlus imports those
folders as chapters.

```text
Cat's Eye.cbz
└── Cat's Eye
    ├── cover.jpg
    ├── Volume 01
    │   ├── 001.jpg
    │   └── 002.jpg
    └── Volume 02
        ├── 001.jpg
        └── 002.jpg
```

ZIP and CBZ books keep their original files. 7z and CB7 books are extracted as image directories. A collection containing separate child CBZ files imports each child as its own book.

## Comic Archive and Restore

Archive uploads from the local comic menu and downloads/imports from the archive page show individual results, remote filenames and failure details. Retry one item, retry all failures, or continue unstarted items without repeating successes. Cancellation waits for the current operation to finish safely. Closing the result dialog clears this batch's results and retry records.

Each new backup has its own subdirectory in the selected backup location. The CBZ contains only the comic pages. A sibling `.cbz.metadata.json` holds the title, author, tags, and chapter ranges, and `.cbz.cover.<ext>` holds the cover. You can add the backup location to an online comic library to browse archives supported for remote reading. Restore uses the current sibling files. Older standalone CBZ backups remain available in the archive list for restore or deletion.

```text
/venera_backup/Example_2026-11-30_a1b2c3d4e5f60718/
├── Example_2026-11-30_a1b2c3d4e5f60718.cbz
├── Example_2026-11-30_a1b2c3d4e5f60718.cbz.metadata.json
└── Example_2026-11-30_a1b2c3d4e5f60718.cbz.cover.jpg
```

Upload writes the metadata and cover first, then the CBZ. A completed backup with the same name is marked “Already archived”. A retry verifies files already present and uploads missing files, preserving remote files if contents differ. WebDAV uses conditional creation requests. Other providers use the corresponding service's write capabilities. If registration may already have committed, check the local library before trying the import again.

Changing local storage pauses downloads. The copied library references and task paths are saved before the old directory is cleared. A committed move survives interrupted cleanup and is recovered on the next startup.

## PDF and Image-based EPUB

Open **Library → Local Comics → Import** and select the appropriate file type. PDFs and image-based EPUBs use the file-based layout described above.

### PDF

- Select one or more PDFs and choose the destination favorites folder once. Imports run sequentially in the background. You can close the dialog, keep reading, and reopen the PDF import task panel from the local library.
- Cancelling releases queued selections and removes the unfinished copy of the current book. Registered comics are retained. Keep the app running until the task finishes. Android prepares and releases temporary document copies one at a time when required.
- Import reads the page count and available bookmarks and normally renders the first page for the JPEG cover. The reader renders the requested page at its original page number. Bookmarks with distinct destinations can form chapters, and a sibling metadata file can supply chapter ranges. Password-protected PDFs are unsupported.

### Image-based EPUB

- Fixed-layout EPUB files may use direct raster-image spine items or XHTML/SVG wrappers containing `img` or SVG `image` references.
- Page order follows the EPUB spine. The OPF supplies title, authors, description, and tags. A sibling metadata file can add or override these fields.
- Multiple valid navigation entries form chapters. The reader keeps an explicitly designated cover separate from the body and loads raster images in reading order from the EPUB.
- Text-based EPUB files, directly rendered SVG pages, external image references, and paths outside the EPUB root are rejected instead of silently dropping content.

MOBI, AZW, and AZW3 are not supported. Convert them externally to an image-based
EPUB, PDF, or CBZ before importing.

Document import never overwrites an existing comic with the same title.

## WebDAV and Cloud Online Libraries

Select a cloud library in Discover and open its search to find titles, authors, and tags across all indexed works in that library. After a new library is first opened or synced, its indexed works are also available in the main Search tab. Selecting several tags requires every one of them. Tapping a tag in a comic's details opens matching titles in the same library. The existing index can be searched offline and search results update as metadata arrives.

Online libraries provide a reading channel separate from local import/export and comic archive backup, using WebDAV or a configured cloud account.

The library first displays cached or newly discovered works. Covers and metadata are filled in progressively in the background, while comic details and volumes read chapters and file content on demand. Refresh requests the remote directories again, and the list updates as works are discovered and information becomes available.

Online reading supports remote image directories, single-comic ZIP/CBZ files, image-based EPUB files, and PDF files. Directory comics list folders and load images on demand; ZIP/CBZ and image-based EPUB files supply images directly without extraction on the server, while PDF files render the requested original pages. A single-comic CBZ exported by VeneraPlus (or legacy VeneraNext) can retain its title, author, tags, and chapters, while EPUB uses OPF book metadata and navigation. See [Multi-cloud storage](multi_cloud.en.md) for account and directory setup.

Download cloud comics from comic details or the reader's chapter list for offline reading. See [Downloads and missing-page repair](downloads.en.md) for formats, volume selection, and what is readable after an interruption.

The reader loads and decodes upcoming pages according to the effective **Number of images preloaded** setting. It also prepares the previous page, prioritizing pages closest to the current page. This applies to paged, continuous, and waterfall reading, including device and per-comic setting overrides. Cloud PDF reading can fetch missing file ranges concurrently while retaining the account's shared request limits.

Comic-library configuration is included when settings are saved to or restored from `.venera` app-data snapshots. Saved cloud accounts and their credentials are synchronized as well. Use app-data sync only with a trusted storage service, and check the account information included before sharing a backup. See [App Data Synchronization](data_sync.en.md#sync-boundaries) for the synchronization scope.

### Custom Covers

- Image directories and multi-volume works with their own folder use `cover.<ext>` in the comic root.
- A standalone ZIP, CBZ, image-based EPUB, or PDF uses `<full filename>.cover.<ext>` next to the original file, for example `Book.cbz.cover.jpg`.
- Multi-volume works grouped by title in a flat folder use `<work title>.cover.<ext>` next to the volumes, for example `Book.cover.png`.

Supported extensions are `jpg`, `jpeg`, `png`, `webp`, `gif`, `jpe`, and `avif`. Choose **Replace cover** in the comic details menu or the full-screen cover viewer to upload an image. The app uploads the new cover before removing the work's old cover files.

When a work has a custom cover, both locations offer **Restore default cover**. After you confirm, the app removes the work's separate cover files and falls back to a directory image, the archive's own cover, or the first volume's cover. Uploading and deleting require the corresponding permissions on the cloud account.

### Plain Directory Mode

Recommended structure:

```text
/venera_comics/
└── Cat's Eye
    ├── cover.jpg
    ├── Volume 01
    │   ├── 001.jpg
    │   └── 002.jpg
    └── Volume 02
        ├── 001.jpg
        └── 002.jpg
```

Plain directory rules:

- The comic title defaults to the comic folder name.
- Child directories are chapters. Root-level images can also form a single-chapter comic.
- Pages and chapters are sorted by file name. Zero-padded names such as `0001.jpg` and `0002.jpg` are recommended.
- The preferred cover is `cover.<ext>` in the root. Without one, the app tries the first root page, then `cover.*` or the first page in the first readable chapter.
- Neither `metadata.json` nor `ComicInfo.xml` is required.

### Automatic Bangumi Scraping

After Bangumi is connected and **Automatic metadata scraping** is enabled in Settings (disabled by default), cloud comic library synchronization searches for works without `metadata.json`. Matching combines the work title, directory name, and member filenames already available from discovery or on-demand inspection. Scraping does not open every EPUB, PDF, or archive in advance. Image directories with uninspected chapters retain a pending state until their chapter filenames are available.

The parser repeatedly removes recognized category, language, edition, and translation annotations from the ends, including `(成年コミック)`, `[雑誌]`, `[中国翻訳]`, `[無修正]`, `[DL版]`, and explicitly labeled translation groups. Explicit labels such as `Author: [Tsukasa Hojo]` and `作者：【北条司】` provide author hints. A filename such as `[Author][Title]卷01_p001_img001.png` provides a title and an author to verify; unrecognized bracketed content also remains available as a complete title candidate. Volume, episode, page, and format markers such as `.kepub.epub` are excluded from the work title. Removing a catalog letter or number prefix, or using an additional parent-directory name, requires corroboration from member names or verified authors. Duplicate image names do not add confidence.

The cleaned title must exactly correspond to the Bangumi Chinese name, original name, or an explicit alias. Full-width characters and Simplified/Traditional Chinese variants are supported; Japanese original names retain kana and long vowels. Author hints must match the subject infobox or creative relationships such as author, original creator, or artist from the persons endpoint. A translation group, circle, or publisher is not accepted as an author merely because its name occurs in a prefix. Conflicting member titles prevent automatic writes. Each work uses at most three distinct search keywords and five subject-detail requests; ambiguity or an insufficient candidate-inspection budget leaves the work unmatched.

Magazine matching preserves the publication name and complete year/month issue, such as `COMIC BAVEL 2026年7月号`; neither the series entry nor another issue can replace it. Creator-only `pixivFANBOX` collections and unexplained abbreviations are not guessed into works, and numeric identifiers from other sites are never treated as Bangumi Subject IDs.

Bare serial filenames without explicit volume or episode units, such as `Nedpy_01.pdf`, provide only weak hints. Their abbreviations are not expanded and cannot override an established work title.

On a successful match, the app creates a UTF-8 `metadata.json` with a create-only conditional request, so it cannot replace a file created concurrently by another client. The title uses Bangumi `name_cn`, falling back to `name`. The description uses the subject detail `summary`, and authors come from the subject infobox or persons endpoint. Tags combine all official `meta_tags` with the top 10 user tags ordered by descending `count`, then deduplicate the result. The selected account must have write access to the comic directory. Automatic scraping never replaces an existing metadata file and does not download the Bangumi cover. Unmatched (`noMatch`) states are retained locally per work. Reopening, restarting, loading covers or volumes, routine syncs, forced syncs, and file changes do not trigger another search under the same scraper version. A new scraper version permits another attempt, while transient network failures follow the retry backoff.

After connecting Bangumi, choose **⋯ → Rescrape metadata** in a cloud comic's details to search again for that work, even when automatic scraping is disabled. An unsuccessful search displays **No match found** and retains the unmatched state; a successful match refreshes the current details. Existing metadata is preserved; use manual Bangumi binding to correct it. Aggregated works share one scraping result, so opening member volumes does not start separate searches or create member sidecars.

When Bangumi is connected, library scans and comic details automatically bind reading progress in the background if effective metadata contains a valid `bangumiSubjectId`. Image directories, aggregated works, and file sidecars retain their own metadata boundaries. Automatic binding uses automatic episode/volume parsing, does not rewrite metadata, preserves existing bindings, and does not upload historical chapter progress. Existing remote progress, rating, and collection status are retained; a missing collection is created as **Wish to read**. Automatic scraping is not required, and subsequent reading uploads still follow the **Automatic sync** switch. If disconnected or a request fails, another scan or details load can try again, including cached metadata. Keeping the metadata ID means that another scan or details load will bind it again after unbinding.

When the user manually binds a Bangumi subject from comic details, that explicit selection is authoritative. Foreground loading ends as soon as manual binding succeeds; the app then reads subject details and updates `title`, `author`, `description`, `tags`, and `bangumiSubjectId` in the background. Empty selected values clear stale incorrect fields. Before updating, the app reads the latest metadata and uses its ETag or Last-Modified value as a write precondition; a concurrent conflict triggers a fresh read and merge. Valid `chapters` ranges and unknown extension fields are preserved. If the server supplies neither validator for an existing file, the unsafe overwrite is refused. Transient failures are stored locally with the library, comic, and subject identities, then retried at startup or after backoff. A changed configuration or binding invalidates the old task, and a background failure never undoes the successful progress binding.

Bangumi bindings are isolated by library and comic identity. Newly created libraries use independent library IDs. Legacy WebDAV libraries retain their identity derived from the normalized server URL, username, and original remote root path. Changing only a password retains bindings, and comics at the same path in different libraries have separate bindings. Selecting **Finished reading** refreshes both the remote collection and subject totals, then submits episode and volume progress together. Higher remote progress and higher values explicitly entered by the user are retained.

### Metadata-Marked Nested Layout

For a deeply nested cloud comic library, place `metadata.json` in the comic root to explicitly mark that directory as one comic.

```text
/venera_comics/
└── Category/
    └── Author/
        └── Cat's Eye/
            ├── metadata.json
            ├── cover.jpg
            ├── Chapter 01/
            │   ├── 001.jpg
            │   └── 002.jpg
            └── Chapter 02/
                └── 001.jpg
```

During cloud comic library synchronization, the app recursively searches for directories containing `metadata.json` and treats each marked directory as one comic. Its direct child directories become chapters. Once a comic root is found, the app does not expose its chapters or deeper directories as separate comics.

Newly created libraries identify comics by library identity and full remote path. When selected directories overlap, a comic at the same full path appears once, while same-named comics at different paths remain separate. Libraries upgraded from legacy WebDAV configuration retain their original source identity and comic IDs relative to the original root, preserving existing favorites and reading records.

In this mode, the title, author, description, and tags come from `metadata.json`, while chapter names and paths come from direct child directories. A root-level `cover.*` file is used only as the cover. Other root-level images are preserved in an `Images` chapter.

When real chapter directories and `metadata.json` page ranges coexist, the real directory layout takes precedence; page ranges are not matched to directories by position. `chapters[].start` and `chapters[].end` are used for virtual chapters only when the root contains flat images and no chapter directories, which preserves the extracted CBZ layout.

Synchronization performs bounded recursive discovery for unmarked nested libraries. A directory with ordinary root images is a comic. The cloud comic library determines comic boundaries using `metadata.json` and directory structure. `metadata.json` remains the strongest boundary with top priority, and child metadata is never bypassed by chapter naming heuristics. If a directory contains no root images and no metadata, it is recognized as a comic root when its direct leaf child directories match chapter naming conventions. When a category directly contains multiple flat single-volume comics (which are structurally isomorphic to a comic with multiple chapters), the app disambiguates them using chapter naming patterns so non-chapter subdirectories remain individual comics. In all modes, chapter directories are validated for readable comic pages. Empty subdirectories or directories containing only a cover image are excluded from chapter lists and will never be selected as comic covers. For complex or ambiguous hierarchies, placing `metadata.json` in each comic root is strongly recommended.

Each recognition root replaces its complete index only after its scan succeeds. A network failure or scan limit preserves that root's previous index and reports an error, while other successful roots still update. Progressively published summaries may already be visible. Removing deleted remote works from the list requires a successful scan of their root. See [Multi-cloud Storage](multi_cloud.en.md#refresh-caches-and-rate-limits) for refresh schedules and directory caches.

> If an older version mistakenly discovered chapter folders as individual comics and generated `metadata.json` files inside them, delete those erroneous chapter-level `metadata.json` files manually before resynchronizing; the app never deletes remote metadata files automatically.

### Extracted CBZ Enhanced Mode

A single-comic CBZ exported by VeneraPlus (or legacy VeneraNext) normally has a flat image layout after extraction:

```text
/venera_comics/
└── Cat's Eye
    ├── metadata.json
    ├── ComicInfo.xml
    ├── cover.jpg
    ├── 0001.jpg
    ├── 0002.jpg
    ├── 0003.jpg
    └── 0004.jpg
```

`metadata.json` template:

```json
{
  "title": "Cat's Eye",
  "author": "Tsukasa Hojo",
  "description": "Three sisters run a café while searching for the truth about their missing father.",
  "tags": ["Action", "Manga"],
  "chapters": [
    {"title": "Volume 01", "start": 1, "end": 2},
    {"title": "Volume 02", "start": 3, "end": 4}
  ],
  "bangumiSubjectId": 123456
}
```

Field rules:

| Field | Type | Description |
|---|---|---|
| `title` | string | Comic title; an empty string falls back to the folder name |
| `author` | string | Author; may be empty |
| `description` | string | Comic description; may be empty; Bangumi scraping reads it from subject detail `summary` |
| `tags` | string array | Comic tags; may be empty |
| `bangumiSubjectId` | positive integer or `null` | Bangumi Subject ID written by automatic scraping or manual binding |
| `chapters` | array or `null` | Chapter ranges; root images form one chapter when this is `null` or empty |
| `chapters[].title` | string | Non-empty chapter display name |
| `chapters[].start` | integer | Inclusive first page, starting at 1 |
| `chapters[].end` | integer | Inclusive last page |

Chapter ranges must be ordered, non-overlapping, non-reversed, and within the actual number of root pages. `cover.*` is not included in page numbering. Extra metadata fields are allowed for forward compatibility. Remote URLs, scripts, and local absolute paths are not read from metadata.

`metadata.json` must use UTF-8, and its file name is matched case-insensitively. `ComicInfo.xml` remains in the exported CBZ for compatibility with other readers. The VeneraPlus cloud comic library uses `metadata.json` as its enhanced metadata source.

When metadata is missing and Bangumi is connected, the app first attempts the conservative automatic match described above and otherwise falls back to plain directory mode. Automatic scraping does not replace an existing file that is unreadable, malformed, has invalid field types, or contains invalid chapter ranges; the comic remains visible using the parseable content or directory fallback. After an explicit Bangumi binding, a conditionally merged update can repair title, author, description, and tags when the file is still a parseable JSON object, while salvaging structurally valid `chapters`. An unparseable file is never silently replaced.

This `metadata.json` is the single-comic CBZ metadata format. It is not the comic-list format inside a `.venera-comics` batch export, and the two formats are not interchangeable.

### On-Demand ZIP/CBZ, Image-based EPUB, and PDF Reading

Place `.zip`, `.cbz`, image-based `.epub`, or `.pdf` files in an online library's configured recognition directories. A file can appear as an independent comic; files sharing a title and volume numbering in the same directory are aggregated into one work. ZIP/CBZ archives may contain images directly, a single top-level folder, or chapter folders. An optional single-comic `metadata.json` uses the fields and chapter-range rules above. EPUB page order and chapters follow the book structure and navigation; PDF pages are read and rendered in their original order.

Image directories, ZIP/CBZ files, image-based EPUB files, and PDF files can coexist. An archive inside a comic directory appears as a separate comic without turning the image comic or its chapters into categories. For example, a book folder containing `cover.png`, a ZIP with the same name, and `全1卷/` keeps the folder name as the image comic's title and `全1卷` as its chapter; the ZIP is listed separately. Page totals count actual comic pages, excluding covers and archive files from image-directory totals. Chapters not yet scanned are inspected when comic details are opened.

```text
/venera_comics/
├── Cat's Eye.cbz
│   └── Cat's Eye/
│       ├── metadata.json
│       ├── cover.jpg
│       ├── Volume 01/
│       │   ├── 001.jpg
│       │   └── 002.jpg
│       └── Volume 02/
│           └── 001.jpg
└── Another comic.zip
    ├── 0001.jpg
    └── 0002.jpg
```

ZIP/CBZ and EPUB reading fetches the archive tail and central directory as needed, then metadata and the required image entries. Covers load when needed and are cached; reading pages also reuse the image cache. The full archive does not need to be downloaded or extracted first.

#### Multi-file Volumes and Editions

Files such as `Series Vol. 01.epub`, `Series Vol. 02.pdf`, and `Series Vol. 03.cbz` in one directory share a work, with each file becoming a reading volume. Non-overlapping volumes can mix formats. Volume, episode, chapter, and range markers retain their meaning. Bare serial filenames such as `Nedpy_01.pdf` retain their labels and natural ordering without guessing their unit. Matching file formats alone never merge different titles or separate work directories.

A work directory can contain explicit format or edition folders:

```text
/venera_comics/Series/
├── EPUB/
│   ├── Series Vol. 01.epub
│   └── Series Vol. 02.epub
└── PDF Taiwan edition/
    ├── Series_01.pdf
    └── Series_02.pdf
```

This layout appears as one work, with chapter groups for selecting an edition in details and the reader. Continuous reading, automatic reading, and cross-volume preloading stop at the current edition's boundary; explicit chapter selection can open another edition. Duplicate volumes are retained as alternate editions rather than deleted or appended as extra consecutive volumes. A work-level `metadata.json` can explicitly mark the work boundary and supply its metadata.

Discovery and work details build the member list without parsing every EPUB, PDF, or archive. A file is inspected only when its volume or cover is opened. Unknown page counts remain unspecified, while inspected indexes and image caches are reused. In an aggregated work, each file is one reading volume; EPUB spine order, original PDF page order, and ZIP/CBZ page order remain intact. Independent file comics can still use their native chapter navigation.

Directory works use root-level `metadata.json` for title, author, description, and Bangumi information. Families aggregated by a shared title in a flat directory use `Title.metadata.json`. A member's full-filename sidecar continues to describe only that file. Work-level `chapters` page ranges do not span member files; the volume list comes from the members.

#### Image-based EPUB

The app locates the OPF through `META-INF/container.xml` and expands comic pages in OPF manifest and spine reading order, **not image file-name order**. Supported spine items include direct raster images and static XHTML `img` or SVG wrapper `image` references to images within the book. Multiple images in one document follow document order, repeated image references retain their reading positions, and `linear="no"` non-body items and blank pages are skipped.

Multiple valid chapter markers from an EPUB 3 nav table of contents or EPUB 2 NCX create chapters at the corresponding spine-document boundaries. Page-number entries such as `第 001 页／頁` or `Page 001`, and generator credits, are not chapter markers. Without explicit divisions, the app provides continuous reading for the whole file instead of guessing chapters from image counts. The default cover is the OPF-declared cover or the first body image when there is no cover declaration. An explicit cover page is not counted again as a body page. Basic title, author, description, and tags come from OPF and can be overridden by sidecar fields.

Initial parsing reads only the required container, OPF, navigation, and XHTML/SVG control documents; reading these entries does not prefetch neighboring images. Adjacent body control documents are read in batches to reduce first-open delays from per-page requests, without spanning image or unused entries. Covers and body images load when displayed and reuse the same account's request queue, range cache, and image cache. Text-based EPUBs, pages with body text, scripts or complex layouts, directly drawn SVG content, and DRM/encrypted books are unsupported. External images, `data:` images, and paths escaping the book are rejected without silently discarding text or downloading the entire archive.

#### PDF

Ordinary readable PDFs are supported, including image, text, and vector pages. The app renders page content rather than extracting embedded images. The PDF's first page serves as both the default cover and body page 1. Reading order and page totals retain the original numbering. The title defaults to the file name. Use a sidecar or manual Bangumi binding to supply the title and author.

Multiple bookmarks pointing to different valid pages form chapters at their destination pages. Cover or introductory pages before the first bookmark remain included. Without usable divisions, the app provides a full-book entry. A sibling `Book.pdf.metadata.json` can override fields such as title and author or define one-based chapter ranges over the original PDF pages, including the first page. For example, a 16-page PDF can use:

```json
{
  "title": "Comic",
  "chapters": [
    {"title": "Cover and introduction", "start": 1, "end": 2},
    {"title": "Chapter 1", "start": 3, "end": 16}
  ]
}
```

Opening reads document structures and bookmarks on demand, and rendering fetches the data needed by the target page. Non-linearized PDFs are supported. Only requested pages are rendered; the app does not render the entire book in advance. Rendering follows the local PDF import settings: three times the original dimensions, capped at a 3000-pixel longest edge, then JPEG encoding at quality 92. Reads and rendered images reuse the account request queue, range cache, and image cache.

Encrypted or password-protected PDFs are currently unsupported, and PDF JavaScript is not executed. The file service must support HTTP Range. Read or rendering failures produce an error without automatically downloading the entire PDF.

Network failures and cancellation safely end the current task. PDFs with damaged indexes that require a complete download for repair produce an explicit error.

#### ZIP/CBZ Volume and Chapter Directory

Archive details always provide a clickable reading directory. Valid `chapters` page ranges from sidecar or embedded metadata take priority. Without explicit ranges, image directories inside the archive form chapters in natural order. Nested paths such as `Volume 01/Chapter 01/` are grouped by their parent path, and chapter buttons also show the comic page count.

A single explicit volume or chapter folder, such as `全1卷/` or `Volume 03/`, keeps its name. For flat images or a book-name wrapper folder, an explicit volume or chapter marker in the archive file name is used; otherwise the entry is named “Full book.” Root images alongside other chapters remain an “Images” chapter. Display groups preserve the original chapter order, image identities, and reading positions.

A flat archive containing several chapters can use explicit sidecar page ranges without repacking. For example, an 80-page comic can use the following in `Comic.cbz.metadata.json`:

```json
{
  "chapters": [
    {"title": "Chapter 01", "start": 1, "end": 32},
    {"title": "Chapter 02", "start": 33, "end": 64},
    {"title": "Extra", "start": 65, "end": 80}
  ]
}
```

Pages are numbered from 1 over the naturally ordered comic images, excluding `cover.*`. Numbered image names or a Bangumi episode total alone do not cause the app to guess chapter boundaries or split pages into fixed-size chapters.

#### Archive Sidecar Metadata

ZIP/CBZ, image-based EPUB, and PDF files can have UTF-8 JSON sidecars in the same directory. Each name is the **complete file name plus `.metadata.json`**, retaining the `.zip`, `.cbz`, `.epub`, or `.pdf` extension:

```text
/venera_comics/
├── Book.zip
├── Book.zip.metadata.json
├── Book.cbz
├── Book.cbz.metadata.json
├── Book.epub
├── Book.epub.metadata.json
├── Book.pdf
├── Book.pdf.metadata.json
└── Book/
    ├── metadata.json
    └── 001.jpg
```

`Book.zip.metadata.json`, `Book.cbz.metadata.json`, `Book.epub.metadata.json`, and `Book.pdf.metadata.json` each belong to their matching comic file. The image directory's `Book/metadata.json` continues to describe that directory separately.

The sidecar is a JSON object using the same field types as the single-comic metadata format above. It may contain only selected fields:

```json
{
  "title": "Cat's Eye",
  "bangumiSubjectId": 123456
}
```

Sidecar fields with valid types and ranges take precedence. Omitted fields continue to use the ZIP/CBZ archive's embedded `metadata.json`, the EPUB's basic OPF metadata, or valid PDF bookmark chapters, so changing only the title preserves existing authors, tags, and chapters.

`chapters` uses one-based page ranges: natural order for ZIP/CBZ, excluding separate `cover.*` images; spine order for EPUB, excluding explicit cover pages; and original PDF numbering, including the first page. The first body image still counts as a page when it is also used as the fallback cover. Ranges must be ordered, non-overlapping, and within the actual page count. Without a sidecar, existing metadata remains supported. A missing title falls back to the file name; EPUB and PDF page order still follow the spine and original page numbering, respectively.

After Bangumi is connected and automatic scraping is enabled, ZIP/CBZ, image-based EPUB, and PDF files are searched during on-demand inspection when neither a sidecar nor embedded metadata exists. Matching uses the filename and work naming information already available; directory discovery does not read the entire file for scraping. Aggregated works use only their own members, excluding sibling works. The conservative rules above apply, and a successful match creates only the corresponding sibling sidecar file.

Manual Bangumi binding from ZIP/CBZ, image-based EPUB, or PDF comic details writes the title, author, description, tags, and subject ID to the matching sidecar, including `Book.epub.metadata.json` and `Book.pdf.metadata.json`. The app does not repack archives, rewrite PDFs, or modify embedded `metadata.json` or OPF files. New sidecars use create-only requests; updates retain ETag or Last-Modified write preconditions and preserve valid chapter ranges and unknown extension fields. Transient failures use the background retry queue and do not undo a successful progress binding. The account needs write access to the directory containing the sidecar.

#### Range Reads and Caching

Libraries on the same account share a remote request queue with at most four concurrent requests. OpenList accounts leave at least 150 milliseconds between request starts; WebDAV has no fixed start interval. The visible page takes priority over covers, preloads, and background discovery; an existing preload is promoted when that page becomes visible. Rate limiting starts an account-wide cooldown; see [Multi-cloud Storage](multi_cloud.en.md#refresh-caches-and-rate-limits) for retry timing and restart behavior. Queued reads can be cancelled.

Gallery, continuous, and waterfall modes load and decode following pages according to the effective preload count, also preparing the previous page and prioritizing pages nearest the current one. The count follows comic-specific, device-specific, then global settings. Aggregated works do not preload across edition boundaries.

For small ZIP/CBZ and EPUB image entries, the local header and compressed payload are combined into aligned range requests, each at most 2 MiB. An account-wide 16 MiB memory range cache reuses nearby entries; larger images still use exact on-demand reads. This reduces request bursts and small transfers. Account and IP limits remain subject to the storage provider's rules.

The remote file server must actually support HTTP Range and return valid partial responses. Being able to list files or merely advertising Range support is insufficient. If the server ignores Range, returns the full file, or supplies an invalid range, the app reports an error without silently falling back to a full download. Cloud download links, proxies, and file servers reached through redirects must also satisfy this requirement.

The underlying ZIP/ZIP64 reader supports Store (uncompressed) and Deflate. Encrypted archives, split archives, and other compression methods are rejected. 7z/CB7 files cannot be read directly online; extract them to image directories on the server first. Archive backup and restore remain separate features.

End-to-end checks of image-based EPUB and PDF reading across platforms and real cloud providers have not been completed. Existing ZIP/CBZ verification applies only to the scenarios already checked and does not establish compatibility for other formats. Range compatibility depends on the actual responses from the storage service.
