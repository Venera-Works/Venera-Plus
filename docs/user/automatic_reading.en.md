# Automatic reading and reading information

[简体中文](automatic_reading.zh.md) · [Reader Side Margins](reader_width.en.md) · [Documentation Index](../README.en.md)

## Reader Settings

Open **Settings → Reader** or tap **Settings** on the reader’s bottom toolbar. The eight groups are **Settings scope**, **Layout**, **Controls**, **Auto Reading**, **Display**, **Chapters**, **Image**, and **E-Ink**.

New installations use **Gallery (Right to Left)** with **Page animation** and **Double tap to zoom** enabled. Change the reading mode under **Layout** and the two switches under **Controls**. Upgrades keep your existing preferences.

The top of the panel shows which preferences you are editing. Enable device settings on the global page or comic settings inside the reader. Most preferences follow **Current comic > This device > Global defaults**. A separate reading mode can remain active after disabling comic settings. Choose **Follow default** under **Reading mode** to clear it. Custom image processing applies to all comics.

The available options depend on the mode. Continuous and Waterfall support mouse scroll speed. Vertical Continuous and Waterfall also support width limits and [side margins](reader_width.en.md). Only Waterfall offers **Show chapter dividers**. In horizontal Gallery, turn on **Show Chapter Comments** to access **Show Comments at Chapter End**. Turning comments off preserves the end-of-chapter preference. Flash controls appear only in Gallery with **E-Ink display** enabled.

## Start and configure automatic reading

Tap the **Play** button on the reader bottom bar to start automatic reading, and tap again to pause:

- **Advancement modes**: Paginated gallery modes turn pages according to **Auto page turning interval** (default `5s`, range `1–20s`; zooming in pauses page turns). Vertical continuous and Waterfall modes scroll smoothly (staying scrollable while zoomed and advancing chapters only after reaching the bottom of the final page).
- **Slow or broken images** (**Reader → Auto Reading**): By default, auto-reading waits for each page to load. Enabling **Skip unavailable images during automatic reading** skips failed images at normal cadence and advances past still-loading images once **Unavailable image wait time** expires (default `10s`, range `1–60s`, counting only unobstructed foreground time; touching the screen, opening menus, or backgrounding pauses the timer).
- **Wake lock & edition boundaries**: Android and iOS enable **Keep screen on during automatic reading** by default, releasing the wake lock on pause, backgrounding, or exit. Multi-edition cloud comics stop at the end of the active edition rather than crossing into another edition automatically.

## Manual page turns and two-page reading

- Under **Controls → Tap to turn pages**, choose **Off**, **Follow reading direction**, **Reverse direction**, or **One-handed mode**. In one-handed mode, tap any edge to advance or the center to toggle the toolbar.
- **90% viewport paging for vertical strips**: In vertical continuous and Waterfall modes, tapping tap-zones, pressing keyboard navigation keys, or using Android volume-key paging scrolls **~90% of the visible height** per step—leaving ~10% overlap so dialogue across tall panels stays easy to follow.
- **Equal-height two-page spreads**: In horizontal gallery mode, set **Landscape images per screen** or **Portrait images per screen** to `2` under **Layout**. Paired pages render side-by-side at equal height while preserving aspect ratios; wide landscape spreads automatically take a full screen on their own before pairing resumes. Enable **Single image on first page** so covers align double-page spreads properly.
- Enable **Split dual pages** in vertical Continuous, Waterfall, or single-image Gallery. You can then swap the split order. Gallery applies the setting separately by orientation. With two images in landscape and one in portrait, only portrait splits pages.
- Under **Settings → Reader → Chapters → Chapter order**, choose **Source order**, **Reversed source order**, **Volume and chapter ascending**, or **Volume and chapter descending**. Comic details and the reader share this preference. Sorting preserves read markers and chapter links.

## Original Images and Image Favorites

- **View original image**: Long-press a page for **~500 ms** on touchscreens (or right-click on desktop) and select **View original image** to inspect and save the full-resolution source image (compact mobile menus show **View original image** and **Save image**).
- **Single-page image favorites**: Tap **Favorite image** on the reader toolbar to bookmark the current page. Switch to **Favorites** inside the reader's **Chapters** drawer to jump to bookmarked pages in the current comic, or browse all bookmarked pages under **Library → Image Favorites**.

## Reading information

Turning on **Show detailed reading progress** under **Settings → Comic Cards → Status Badges** (off by default) displays detailed chapter titles and page counts in Reading History and on comic tiles with history badges enabled. Grouped chapters compute totals within the active group.

## Reading statistics

Open **Settings → Reading statistics** (or tap **Reading statistics** at the top-right of **Library → Reading Records**) to view total reading time, tracked comic count, and per-comic duration rankings:

- **Persisted independently of history**: Reading duration accumulates by source and comic ID in its own table—deleting history items, clearing history, or running automatic history retention **keeps your reading statistics intact**, and re-reading continues accumulating time.
- **Reset & sync**: Choose **Clear reading statistics** from the top-right menu on the statistics page to reset durations without touching reading progress. Statistics are included in `.venera` snapshots and automatically migrate legacy history durations on upgrade or backup restore.

## Reading diagnostics

To troubleshoot slow image loading or frame drops, open **⋯ → Reading diagnostics** inside the reader to record up to **45 seconds** of stage timing samples. Browse a few pages and reopen diagnostics to stop, preview, and copy the report (backgrounding, switching reader modes, or exiting stops capture automatically; off by default and never uploaded automatically).

> [!NOTE]
> Diagnostic reports contain only anonymous image indices, stage wait durations (fetch / process / decode / display), cache states, and basic layout settings—**never comic titles, file paths, URLs, credentials, or scripts**.
