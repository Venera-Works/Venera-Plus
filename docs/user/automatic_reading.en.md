# Automatic reading and reading information

[简体中文](automatic_reading.zh.md) · [Reader Side Margins](reader_width.en.md) · [Documentation Index](../README.en.md)

## Reader Settings

Open reader preferences from **Settings → Reader** or the **Settings** button in the reader bottom toolbar. Options are organized into six groups: **Layout**, **Interaction**, **Automatic reading**, **Display**, **Chapters**, and **Images**.

Use **Scope** at the top of the panel to enable per-device or per-comic overrides, evaluated in order: **Per-comic > Per-device > Global**.

## Start and configure automatic reading

Tap the **Play** button on the reader bottom bar to start automatic reading, and tap again to pause:

- **Advancement modes**: Paginated gallery modes turn pages according to **Auto page-turn interval** (default `5s`, range `1–20s`; zooming in pauses page turns). Vertical continuous and webtoon modes scroll smoothly (staying scrollable while zoomed and advancing chapters only after reaching the bottom of the final page).
- **Slow or broken images** (**Reader → Automatic reading**): By default, auto-reading waits for each page to load. Enabling **Skip unavailable images during auto-reading** skips failed images at normal cadence and advances past still-loading images once **Unavailable image wait time** expires (default `10s`, range `1–60s`, counting only unobstructed foreground time; touching the screen, opening menus, or backgrounding pauses the timer).
- **Wake lock & edition boundaries**: Android and iOS enable **Keep screen on during auto-reading** by default, releasing the wake lock on pause, backgrounding, or exit. Multi-edition cloud comics stop at the end of the active edition rather than crossing into another edition automatically.

## Manual page turns and two-page reading

- **90% viewport paging for vertical strips**: In vertical continuous and webtoon modes, tapping tap-zones, pressing keyboard navigation keys, or using Android volume-key paging scrolls **~90% of the visible height** per step—leaving ~10% overlap so dialogue across tall panels stays easy to follow.
- **Equal-height two-page spreads**: In horizontal gallery mode, set **Pages per screen (landscape)** or **Pages per screen (portrait)** to `2` under **Layout**. Paired pages render side-by-side at equal height while preserving aspect ratios; wide landscape spreads automatically take a full screen on their own before pairing resumes. Enable **Single page on first screen** so covers align double-page spreads properly.
- **Volume & chapter number sorting**: Tap the sort button on the details page or reader chapter drawer to sort **Ascending by volume/chapter**, **Descending by volume/chapter**, or **Original order** (e.g. ordering `Ch.10, 2, Chapter 3, Ch.1` cleanly as `Ch.1, 2, Chapter 3, Ch.10` without breaking read badges or chapter links).

## Original Images and Image Favorites

- **View original image**: Long-press a page for **~500 ms** on touchscreens (or right-click on desktop) and select **View original image** to inspect and save the full-resolution source image (compact mobile menus show **View original image** and **Save image**).
- **Single-page image favorites**: Tap **Favorite image** on the reader toolbar to bookmark the current page. Switch to **Favorites** inside the reader's **Chapters** drawer to jump to bookmarked pages in the current comic, or browse all bookmarked pages under **Library → Image Favorites**.

## Reading information

Turning on **Show detailed reading progress** under **Settings → Appearance → Status Badges** (off by default) displays detailed chapter titles and page counts in Reading History and on comic tiles with history badges enabled. Grouped chapters compute totals within the active group.

## Reading statistics

Open **Settings → Reading statistics** (or tap **Reading statistics** at the top-right of **Library → History**) to view total reading time, tracked comic count, and per-comic duration rankings:

- **Persisted independently of history**: Reading duration accumulates by source and comic ID in its own table—deleting history items, clearing history, or running automatic history retention **keeps your reading statistics intact**, and re-reading continues accumulating time.
- **Reset & sync**: Choose **Clear reading statistics** from the top-right menu on the statistics page to reset durations without touching reading progress. Statistics are included in `.venera` snapshots and automatically migrate legacy history durations on upgrade or backup restore.

## Reading diagnostics

To troubleshoot slow image loading or frame drops, open **⋯ → Reading diagnostics** inside the reader to record up to **45 seconds** of stage timing samples. Browse a few pages and reopen diagnostics to stop, preview, and copy the report (backgrounding, switching reader modes, or exiting stops capture automatically; off by default and never uploaded automatically).

> [!NOTE]
> Diagnostic reports contain only anonymous image indices, stage wait durations (fetch / process / decode / display), cache states, and basic layout settings—**never comic titles, file paths, URLs, credentials, or scripts**.
