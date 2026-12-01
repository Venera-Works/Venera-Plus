# Reader Side Margins

[简体中文](reader_width.zh.md) · [Automatic Reading and Reading Information](automatic_reading.en.md) · [Documentation Index](../README.en.md)

When reading vertical webtoons on tablets or wide desktop monitors, adding horizontal margins keeps panels at a comfortable width. Open **Settings → Reader** or the in-reader **Settings** panel, set **Reading mode** under **Layout** to **Continuous (Top to Bottom)** or **Webtoon (Top to Bottom)**, and adjust **Horizontal margin (per side)**.

## Layout and Margin Rules

- **Adjustment range**: Configurable from `0%` to `30%` per side (default: `0%`). Setting `20%` leaves `20%` padding on both left and right, centering the comic at `60%` width with proportional height scaling.
- **Applicable modes**: Applies only to **vertical continuous** and **webtoon** modes; paginated gallery and horizontal continuous modes are unaffected.
- **Stacking with image width limits**: When **Limit image width** is also enabled, the width cap is applied first and side-margin percentages are calculated relative to that capped content width.
- **Scope precedence**: Follows **Per-comic > Per-device > Global** priority. Changes take effect immediately while reading, and resetting to `0%` removes the extra margin without altering local or remote image files.

## Alignment with Adaptive Layout Target

Reducing content width via side margins also updates the underlying image-loading and decoding pipeline:

- When a comic source implements `comic.onImageLoad(url, comicId, epId, target)`, `ComicImageLoadTarget.logicalWidth` reflects the **effective layout width after subtracting side margins**, rather than the full window width.
- Viewport rendering, image cache keys, and preloading targets share the exact same effective width so narrower layouts avoid fetching or decoding unnecessarily wide images.
