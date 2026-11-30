# Downloads and missing-page repair

[中文](downloads.zh.md) · [Import Comic](import_comic.en.md)

## Download from cloud libraries

Choose **Download** from comic details or the reader's chapter list to save the cloud originals. **Download as images** starts unchecked each time you open the picker. Turn it on to use page-by-page downloads and missing-page repair. When adding to a comic from the same source, follow the picker prompt to match the format of the local copy.

- Use **Download original file** to save a whole ZIP/CBZ, image-based EPUB, or PDF. Turn on **Download as images** to select individual chapters inside it.
- For works with several volumes, select which volumes to download. Each keeps its own original file. For image folders, select chapters to save with their original image names and relative paths.
- A single choice applies to all cloud library comics in a favorites batch. The batch downloads each complete work and keeps the existing download behavior for website sources. Cancel the picker to cancel the batch.

After pausing or restarting the app, open **Library → Local Comics** to read the content already available. Resume from the download queue or choose **Resume download** from the local comic menu. Images from folders are readable offline once saved. ZIP/CBZ and image-based EPUB pages become available after the image data and the data needed to read it have been written. PDF pages become available as their required data arrives. If a PDF needs the complete file to repair its index, reading starts after the file and index are ready. Each volume becomes readable according to its own download progress.

Completed work folders in the download location contain the original files and any cover or metadata sidecars already present in the cloud. These files are byte-for-byte identical to the cloud copies. Standalone files keep their filenames. Volumes and image folders keep filenames and paths relative to the work folder. The app keeps the comic's source, details, and reading progress.

## Allow unavailable images

“Continue past unavailable images” is off by default in an image task's menu. Change “Continue past unavailable images by default” for new tasks under Settings → Storage and Sync → Local Storage and Downloads. Existing and restored tasks keep their own option. When enabled, exhausted connection failures, HTTP 404/410 and unsupported image data are recorded as missing pages while other pages continue. Authentication, certificate, cancellation and local write failures still stop the task.

## Repair missing pages

Incomplete tasks enter “Waiting for missing pages” and allow the queue to continue. The local library displays the missing-page count and lets you read completed pages, with placeholders preserving original page numbers. Use “Retry missing images” in the task or local comic menu to repair only missing pages. Options and missing positions survive restart; restored tasks stay paused.

Removing an incomplete task keeps its local pages. A repair task can still be created from the local comic menu. If the source page list has changed, download the affected chapter again. Export and archive operations require all missing pages to be repaired first.

## Android background downloads

User-started Android downloads use a foreground service with progress notifications and a notification pause action. Temporary connection failures have bounded exponential backoff; validated connectivity and foreground events can wake an existing wait. User-paused tasks are not restarted. The service shares the app process lifetime; force-stop and manufacturer power restrictions can still interrupt downloads.
