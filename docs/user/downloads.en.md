# Downloads and missing-page repair

[简体中文](downloads.zh.md) · [Import Comic](import_comic.en.md) · [Documentation Index](../README.en.md)

Click **Downloading** in the top bar of **Library → Local Comics** to view, pause, or resume active download tasks. Default download preferences live under **Settings → Storage → Downloads**, where **Concurrent image downloads** can be set between `1` and `16` (default: `5`).

## Add chapters to an existing download

For a chapter-based image download, choose **Download** again from the same source's comic details or reader chapter list. Saved and queued chapters cannot be selected twice. New chapters go to the end of the task without interrupting the current page. Paused tasks stay paused and the additions survive a restart.

Original-file, archive and missing-page repair tasks do not support adding chapters. For older downloads, [rebuild missing chapter indexes](import_comic.en.md#restore-local-downloads) before moving your library.

## Download from cloud libraries

When you tap **Download** from a cloud comic's details page or reader chapter list, you can choose between two storage modes:

| Download Mode | Default State | When to Use & How It Works |
|---|---|---|
| **Original files** | Enabled by default (**Download as images** unchecked) | Saves original `ZIP / CBZ`, `PDF`, or image-based `EPUB` archives—or original image folders—byte-for-byte alongside any cover and metadata files. Multi-volume titles let you pick individual volumes. |
| **Download as images** | Off for new tasks. Adding chapters to an image download keeps that format. | Saves selected chapters as individual page images. Choose this when you only want specific chapters inside a single `ZIP / CBZ / EPUB / PDF`, or when you need per-page missing-page repair. |

- **Reusing cached pages**. When the server provides a verifiable archive version, original-file downloads reuse complete blocks cached during online reading and fetch the missing bytes. Online reading alone does not add a book to Local Comics. Clearing the cache leaves saved originals and download checkpoints intact.
- **Appending and batch downloads**: When downloading additional chapters/volumes for a cloud comic that already has a local copy, keep the same storage mode as the existing local copy. Batch downloads started from Favorites apply your chosen mode to every cloud title in that batch (downloading full works; canceling aborts the batch), while website extensions always download as images.
- **Offline reading during partial downloads**: If a transfer is paused or the app restarts, already-downloaded content can be read offline from **Library → Local Comics**, and resumed anytime via **Downloading** or the comic menu's **Continue download**:
  - **Image folders**: Pages become readable as soon as each image file is saved.
  - **ZIP / CBZ & image-based EPUB**: Pages become readable once their image entries and required archive index bytes are written.
  - **PDF**: Readable page-by-page as chunks arrive, except damaged PDFs whose cross-reference index requires the full file to repair.

## Allow unavailable images

By default, an image download task stops if any page fails to download. To skip broken pages and finish downloading the remaining images, enable missing-page tolerance at either level:

- **Global default for new tasks**: Turn on **Skip unavailable images when downloading** under **Settings → Storage → Downloads** (off by default).
- **Per-task override**: Toggle **Continue with available images** in an individual task's menu. Existing tasks and tasks restored after restart keep their own setting.

When enabled, exhausted network retries, `404 / 410` missing images, and unsupported image bytes are recorded as missing pages while the rest of the chapter continues. Authentication errors, TLS certificate failures, manual cancellation, and local disk-write errors still stop the task immediately.

## Repair missing pages

- **Non-blocking queue**: Tasks that finish with skipped images enter a **Missing pages** state without blocking subsequent tasks in the queue.
- **Placeholder reading & targeted retry**: Local Comics displays the missing-page count; available pages can be read normally while missing slots keep their page numbers with placeholders. Selecting **Retry missing images** from the queue or local comic menu fetches only the missing pages without re-downloading completed ones.
- **Persistence & removal**: Missing-page records survive restarts (restored in a paused state). Removing a missing-page task from the queue keeps your downloaded local pages so you can start a repair task again later. If the upstream chapter's page list has changed, re-download that chapter instead.

> [!IMPORTANT]
> Exporting or archiving a comic is disabled until all missing pages are repaired, preventing incomplete backups.

## Android background downloads

On Android, active downloads run with a foreground service that shows progress in the notification shade and supports pausing directly from the notification. Temporary network drops retry with capped backoff and wake early when connectivity returns or the app comes back to the foreground, without resuming tasks you paused manually. Because the service shares the app process, force-stopping the app or aggressive OEM battery killers will still interrupt transfers.
