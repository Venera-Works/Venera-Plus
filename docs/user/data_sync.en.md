# App Data Synchronization

[简体中文](data_sync.zh.md) · [Documentation Index](../README.en.md)

Configure **Settings → Sync → App Data Sync** to keep your personal library state synchronized across devices through a cloud drive or WebDAV account.

- **Initial setup**: Open **Settings → Sync → App Data Sync**, choose a cloud or WebDAV account, and select a remote directory (case-sensitive; defaults to `/VeneraPlus/`). Expand **Advanced field exclusions** if you want to omit specific setting keys from sync.
- **Everyday usage**: Before sync is configured, tapping the **Sync** button in the main top bar opens the setup screen; once configured, tapping **Sync** lets you trigger a manual **Upload** or **Download** anytime.

## Manual Backup and Migration

To back up offline, move to a new device without cloud sync, or migrate from legacy Venera:

1. On your source device, open **Settings → Sync**, find **Local Backup**, and tap **Export app data** to save a `.venera` archive.
2. On the target device, tap **Import app data** in the same section, pick the `.venera` file, and confirm restore.

> [!NOTE]
> `.venera` backups **do not include downloaded comic images or archive files**. To back up or migrate local comics, use **Settings → Sync → Comic Archive Backup** (see [Comic Archive and Restore](import_comic.en.md#comic-archive-and-restore)), or keep your local download folder and rebuild the database index via [Restore Local Downloads](import_comic.en.md#restore-local-downloads).

## Sync modes

| Mode | Trigger & Behavior |
|---|---|
| **Manual** | Transfers data only when you tap **Upload / Download** in the top bar or run `webdav up / down` in headless CLI mode. |
| **Real-time** | Favorites, settings and similar edits upload after **5 seconds** of inactivity, with a **30-second** maximum wait. Reading progress and duration alone upload after **30 seconds** of inactivity or every **2 minutes** during continuous reading. Routine reading uploads are at least **2 minutes** apart. Checks for cloud updates on cold start and on returning to the foreground, with at least **10 minutes** between foreground checks. |
| **Scheduled** | Syncs automatically every `5 / 15 / 30 / 60 / 180 / 360` minutes while the app is running (default: **30 minutes**). Does not wake the OS when the app is closed. |

- **Reading and closing the app**. Page turns still save locally. An upload triggered by other edits includes the latest reading progress. Real-time sync attempts to send pending changes when you leave the reader or the app moves into the background. A normal desktop close waits for the final upload. If the OS suspends the app or a transfer fails, unsent changes stay pending. Manual upload is available at any time.
- **Conflict protection**. Automatic sync checks the cloud snapshot before transferring. It uploads local-only changes and downloads cloud-only updates. If the cloud changed only the theme, language, cache size or certain comic card display preferences, the app can combine them with local edits after verifying the shared snapshot, unchanged remaining data and agreement on any fields edited on both devices. Automatic sync pauses if it cannot merge safely, if multiple snapshots share the newest version or if local data changes during restore. In the sync menu, choose Upload to keep local data or Download to restore cloud data.
- **Initial direction when enabling auto-sync**: Switching from Manual to Real-time/Scheduled—or changing the sync account/folder—lets you choose **Upload local data first on initial sync** (enabled by default); the new configuration is committed only after that initial transfer succeeds.

## Snapshots and restore

Each sync reads or writes a complete `.venera` snapshot in your remote folder:

- **What is inside a snapshot**: App settings, two-level local favorite folders (preserving parent-child hierarchy and order), reading history, reading statistics, site cookies, and installed comic source scripts/data. Reading statistics are stored independently of history items and survive history cleanup (see [Reading statistics](automatic_reading.en.md#reading-statistics)).
- **Follow-update state merging**: Update baselines and unread-chapter badges travel inside `.venera` snapshots (legacy standalone `comic_updates/` folders are no longer read or written). Restoring a cloud snapshot **merges remote and local update discovery and read acknowledgements** while keeping this device's own last-check timestamps; badges clear only after you finish reading the chapter or mark it read.
- **Snapshot naming & rotation**:
  - Files use `<day>-<dataVersion>-<timestamp>-<uniqueId>.venera` so concurrent uploads from multiple devices never overwrite each other, while remaining backward-compatible with legacy `<day>-<dataVersion>.venera` files (upgrade all devices sharing the same sync folder).
  - New snapshots record the names and digests of up to **128** confirmed predecessors. If the last confirmed file is missing, the app checks the directory again. With no pending local changes, it can restore a unique newer snapshot that proves it descends from the confirmed file. Older backups remain available for manual restore. Replaced files and missing or expired evidence require manual confirmation.
  - After uploads, cleanup runs at most once every **15 minutes** or sooner at **20 snapshots**. WebDAV normally retains the **10 most recent versions**, including versions from the same day. Files sharing a version stay together. Cleanup skips files without a strong ETag and backends without conditional deletion.

## Sync boundaries

Not every setting belongs on another device. Here is how data is scoped:

| Data Category | Synced in `.venera`? | Details |
|---|---|---|
| **Saved cloud & WebDAV accounts** | **Yes** | Includes account configs and credentials (even accounts not yet attached to a library, plus Google Drive secrets); see [Multi-cloud storage](multi_cloud.en.md#cross-device-configuration-and-legacy-data). |
| **Cloud comic library configs** | **Yes** | Includes library names, account references, directories, source keys, and auto-refresh settings (always synced; unaffected by field exclusions). |
| **Comic archive backup target** | **Optional** | Controlled by **Sync archive configuration** inside Comic Archive Backup. |
| **App Data Sync target & schedule** | **Device-local** | Which account/folder this device syncs to, sync mode, and interval stay local so devices never overwrite each other's sync channel. |
| **Device runtime & caches** | **Device-local** | Local comic storage path, network proxy, device-scoped reader overrides, Bangumi retry queues, remote library SQLite index, image caches, and rate-limit cooldowns stay on each device. |

> [!IMPORTANT]
> - Snapshots contain cloud credentials and website cookies. Store them only in trusted private locations, and review account contents before sharing any exported `.venera` file.
> - Both cloud downloads and local imports roll back automatically on failure. Manual local imports mark data as modified for subsequent cloud uploads, whereas cloud downloads never echo-upload back.

## Search history and keyword rules

Two browsing preferences also travel with your synced app data:

- **Dual-mode search history**: Use the history-mode toggle on the Search page to switch between **Keywords** (plain search terms) and **Detailed entries** (recording source, active filters, and last visited page—restoring standard pagination directly or stepping through cursor pagination with cancelable progress). Each mode is stored and cleared independently.
- **Keyword blocking rules** (**Settings → Explore → Blocking**):
  - Manage **Comic keyword blocking** and **Comment keyword blocking** separately using **Substring** (good for CJK phrases), **Whole word** (good for short tokens like `BL` without matching `black`), or **Exact tag** (comics only), with per-rule case sensitivity and a **Test match** preview (literal matching, no regex).
  - Tapping the hidden-count banner on a comic list shows which rule hid each loaded item and lets you edit the rule inline. Excluding `blockedWords` or `blockedCommentWords` in Advanced field exclusions excludes their rule options together.
