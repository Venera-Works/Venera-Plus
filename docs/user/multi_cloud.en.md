# Multi-cloud storage

[简体中文](multi_cloud.zh.md) · [Documentation Index](../README.en.md)

VeneraPlus bundles a standalone `Venera-OpenList-Core` binary to connect directly to major cloud drives and WebDAV servers—without downloading external binaries at runtime or exposing a local HTTP server on your device.

## Add and authorize accounts

Open **Settings → Cloud Accounts** and tap **Add Cloud Storage Account** to choose a storage provider.

| Provider | Sign-in Method | Setup Notes |
|---|---|---|
| **Baidu Netdisk · 115 · 123 Pan · OneDrive** | Built-in OAuth sign-in | Enter a unique display name (leave blank to use the provider name) and tap **Sign in and authorize**. Once authorized, the account is saved and tested automatically—no client ID or secret needed. |
| **Quark** | In-app WebView Cookie sign-in | Uses the `Quark` Cookie driver: tap **Sign in and authorize**, sign in to Quark inside the built-in WebView, and VeneraPlus automatically captures the full session cookies (including `HttpOnly`) once directory access succeeds. Legacy `QuarkOpen` accounts keep their ID and library bindings after signing in again. |
| **Google Drive** | Bring-your-own OAuth client | Enter your own Google Cloud `Client ID` and `Client Secret`, then tap **Sign in and authorize** (see steps below). |
| **WebDAV** | Server URL + credentials | Enter the WebDAV endpoint URL, username, and password, then tap **Save and test connection**. |

> [!TIP]
> When editing an existing cloud account, you can either re-authorize or manually update tokens/cookies (Baidu, 123 Pan, and OneDrive use a refresh token; 115 requires both access and refresh tokens).

### Google Drive authorization with your own OAuth client

1. In the [Google Cloud Console](https://console.cloud.google.com/), enable the **Google Drive API**, configure the OAuth consent screen, and create an OAuth client of type **Web application**.
2. Add the default redirect URI documented in the [official OpenList Google Drive guide](https://doc.oplist.org/guide/drivers/google_drive) under **Authorized redirect URIs** (if you host a custom callback URL instead, see [google_drive_callback.mjs](../examples/google_drive_callback.mjs)).
3. When adding or editing a Google Drive account in VeneraPlus, fill in your `Client ID` and `Client Secret` and tap **Sign in and authorize**. After initial token exchange, subsequent token refreshes go directly from VeneraPlus to Google.

> [!NOTE]
> - Users migrating from legacy shared credentials should edit their existing Google Drive account and re-authorize with the same Google account so all library, sync, and backup bindings stay intact.
> - While a Google OAuth app is in **Testing** status, add your Google account to the test users list; refresh tokens in Testing mode expire after 7 days.

## Configure uses and comic directories

Once added, a single cloud or WebDAV account can be shared across three features:

1. **Cloud Comic Libraries** (**Settings → Sources → Cloud Comic Libraries**, or **Explore → Manage → Sources**):
   - Tap **Add**, name the library, select an account, and pick one or more comic directories.
   - Switch to the library from the top source selector in **Explore** to browse and read.
   - Multiple directories in one library are merged: identical full remote paths are deduplicated, while same-named works under different paths remain separate.
2. **App Data Sync** (**Settings → Sync**): Select one account and a single folder for `.venera` app-data snapshots.
3. **Comic Archive Backup** (**Settings → Backup → Comic files → Archive settings**): Select one account and a single folder to back up local comics into per-comic subfolders containing the body CBZ, cover, and metadata (see [Comic Archive and Restore](import_comic.en.md#comic-archive-and-restore)).

**Directory picker tip**: Tapping a folder's name navigates inside it; tapping the checkbox at the end of a row (or **Current folder**) selects it. Cloud libraries allow multi-directory selection across folders, whereas App Data Sync and Comic Archive Backup accept a single directory. Tap **Done** in the bottom-right corner to confirm.

## Cloud Library Sorting

After selecting a cloud library in **Explore**, tap **Sort** in the toolbar to switch ordering (saved independently per library on each device):

- **Name** (default): Alphabetical/natural title order.
- **Recently added**: Newest indexed works first.
- **Recently updated**: Ordered by remote modification timestamp, falling back to first-indexed time when unavailable.

## Cloud file organization

Open **Settings → AI services → Cloud file organization** and tap **Start organizing**. Choose a library or one of its subfolders, or select a cloud account and folder directly. Outside a library, tap **Organize this folder** without creating a library. If the path overlaps a library, continue in the matching library or narrow the selection. You can also open **Cloud file organization** from a cloud library’s top-right menu in **Explore** or under **Settings → Sources → Cloud Comic Libraries**.

**AI is optional.** Without a default service, the organizer uses local rules. To identify titles and volume numbers with AI, tap **Add AI service** in **AI services**. Enter a name, an OpenAI-compatible URL and an optional key. A bare host uses `/v1`. You can also paste a full `chat/completions` or `models` URL. Enter a model name or choose one from **List models**. Testing the connection is optional. Saving a new service leaves the current default unchanged. To make it the default, turn on **Use by default for cloud file organization** before saving or select it in the service list.

1. **Choose actions.** The first three options are on by default. Scanning and previewing leave the drive unchanged.

   - **Standardize file names** uses the `第01卷` format by default, as in `Night 第01卷.cbz`. Choose another format such as `Night 01.cbz`, or turn this off to keep the original comic file names.
   - **Group by title** moves volumes together with matching covers and metadata. Turn it off to rename files in place.
   - **Group editions in one work folder** appears when grouping by title. Files with explicit edition labels and volume numbers such as `Night [台版] 01.cbz` and `Night [日版] 01.cbz` can go under `Night/台版/` and `Night/日版/`. Review and select these groups manually.
   - **Add missing metadata** is off by default. Selecting only this option preserves names and folders. Creating any metadata makes the entire batch ineligible for undo.

   Turn **AI identification** on or off for this scan without changing your default. After a successful batch, the service and analysis scope return to their defaults. When AI is on, select a service under **Use for this scan**. AI analysis covers uncertain names by default. You can include all eligible names instead.

   Tap **Scan and prepare a plan**. With AI enabled, review the names and estimated request count before sending anything. To analyze a few works, search, tap **Select only matches**, then tap **Send and analyze**. If there are no uncertain names, choose individual works or continue with local rules. The service receives only the selected file names, nearby folder names, temporary IDs and comic types. Images, cloud credentials and download links stay private. If a batch fails, retry it, skip it and keep its local results, or discard all AI suggestions and use local rules.

2. **Review the plan.** Choose which files to change separately from the names you sent to AI. Search by title, author or path. Filter for AI results, missing volumes, possible duplicates, items needing review or conflicts. Expand a work to compare local results with AI suggestions, check the destination and edit the title. You can also edit the author when creating new metadata. When standardizing names, you can also correct volume numbers. When grouping by title, you can reassign volumes within one flat folder if they have no shared attachments. Select safe matches in bulk and choose file operations and new metadata separately. Review flagged items individually. Unassigned files stay in place.

3. **Confirm changes.** Preview the selected changes. Under **Changes**, check original and destination paths, new folders and metadata. Compare works, editions and volume counts under **Before** and **After**. Go back and deselect works if a merge, split or change in volume order prevents a reliable match for favorites or reading progress. After final confirmation, the app rechecks files, applies changes and verifies the results without overwriting existing files. Existing libraries trigger a full refresh. Standalone folders do not.

**Costs and privacy.** Connection tests send a short message. Tests, analysis and retries may incur charges. **AI usage** counts successful chats with saved settings on this device, separating tests from organization requests. It excludes model lists and draft tests. Token counts depend on provider reports. Check your provider’s bill for actual charges. Keys are stored in plain text on this device. Sending a key to a remote service requires HTTPS. Service settings, usage and organization history are excluded from `.venera` snapshots.

**History and undo.** Open **Organization history** from AI services or the organizer. If a batch stops, check the drive before scanning again. Some changes may have taken effect. Only verified batches consisting entirely of moves or renames are eligible for undo, provided the original account, folders and all file versions still match. Older WebDAV records without an account identity are view-only. Undo keeps empty folders. Batches that created metadata cannot be undone.

The pinned OpenList **beta.15** core supports creating metadata, renaming files and moving files on Baidu Netdisk, 115, 123 Cloud, Quark Drive, OneDrive and Google Drive. WebDAV requires exclusive creation. Moves also require strong ETags and MOVE with overwrite disabled. If the core does not advertise support for a drive, the app offers preview only.

- **Duplicate names** can make a path ambiguous. Resolve them on the drive and scan again. Google Drive allows duplicate names. Shortcuts reserve their names, but the organizer leaves them in place and does not follow them.
- **During organization**, avoid changing files on other devices. Baidu can only recheck the source version before submitting a request. On 115, 123 Cloud and Quark Drive, moving and renaming a file may take two steps. New metadata may also start as a temporary file. If the operation stops, check the original path, any intermediate path shown in **Organization history** and the destination before scanning again.
  - Quark Drive may take a moment to list a new file. The app rechecks the current upload and reads back its contents if needed. It renames the temporary file only after verifying it and checking that the destination name is available. If confirmation fails, look for the failed step and intermediate path in **Organization history**. Retrying leaves temporary files from earlier attempts untouched.

## Refresh, caches, and rate limits

- Opening a **cloud library** shows cached or newly discovered entries first. During a scan, covers for the current list take priority. The app loads authors and tags in the background. Chapter lists and archive contents load on demand when you open details or volumes. Both **Explore** and **Settings → Sources → Cloud Comic Libraries** display scan progress, metadata updates, and rate-limit status.
- If the **initial scan fails**, you can still browse works already discovered. List updates do not repeatedly restart the scan. Tap **Refresh** when your connection recovers or after moving, adding, or removing files on the drive.
- **Retry failed scans**. On the cloud library management page, tap **View details** to see all failed paths. Only failed roots still in the library are retried. When a failed subdirectory is known, the app rescans its subtree and reuses cached listings elsewhere. It may check the parent or other editions of the same work when needed. Failures survive restarts. A partial retry leaves the last full sync time unchanged.
- **Automatic refresh intervals**: Newly created **115** libraries default to **Auto refresh library** turned off; other providers default to on (every 6 hours by default; configurable to 15 minutes, 1 hour, 6 hours, or daily while the app is running). Opening an unindexed library for the first time builds an initial index even when auto-refresh is off.
- **Directory cache & fault isolation**: Automatic scans reuse valid local directory caches (1 hour for 115, 10 minutes for other providers, persisted across restarts), whereas manual **Refresh** always queries the remote server. Configured root directories are scanned independently: a failing directory keeps its previous index and surfaces an error rather than wiping existing entries as if the folder were empty.
- Each **115** account defaults to two requests per second, shared across path lookups, directory listings, and download link requests.
- **After an Android device wakes**, 115 Open requests wait up to four seconds for connectivity. If the network is still unavailable, retry once connected. The app checks local system signals only and does not replay submitted operations.
- When a provider **rate-limits an account**, directory listings, download links, metadata writes, thumbnails, and range reads for that account pause. Cached content remains accessible. VeneraPlus honors the server’s `Retry-After` hint or applies progressively longer delays based on the provider and consecutive rate-limit responses. The cooldown persists across manual refreshes and app restarts.

## Online reading formats

- **Supported on-demand formats**: Image folders, remote `ZIP / CBZ` (unencrypted, single-part Store/Deflate ZIP or ZIP64), image-based `EPUB`, and unencrypted `PDF`. Multi-volume works group volumes and editions automatically; see [On-Demand ZIP/CBZ, Image-based EPUB, and PDF Reading](import_comic.en.md#on-demand-zipcbz-image-based-epub-and-pdf-reading).
- **HTTP Range requirement**: Streaming archives requires the storage endpoint (including redirect targets and proxies) to **properly honor HTTP Range requests**. Servers that ignore `Range` and return the entire file fail explicitly instead of silently downloading whole archives. `7Z / CB7` archives must be downloaded for local import or extracted remotely first.
- **Offline copies & custom covers**: Download original files for offline reading from the details page or chapter list (see [Download from cloud libraries](downloads.en.md#download-from-cloud-libraries)), or upload/restore custom covers from the details menu (see [Custom Covers](import_comic.en.md#custom-covers)).

## Cross-device configuration and legacy data

- **Legacy WebDAV migration**: Existing WebDAV sync and backup settings automatically migrate into unified cloud accounts while preserving remote paths.
- **Cross-device account sync & merging**:
  - Saved cloud/WebDAV accounts and credentials (including Google Drive client secrets) sync inside `.venera` snapshots; see [App Data Synchronization](data_sync.en.md#sync-boundaries).
  - **Account matching** prioritizes account IDs. Use the same name for the same drive on every device. Matching ignores leading and trailing whitespace and letter case. A name match also requires the same provider, and WebDAV requires a matching server URL and username. Conflicting accounts cannot take over the local sync folder.
  - **Authorization updates**. Compatible cores track token rotations for Baidu Netdisk, 115, OneDrive, Google Drive and 123 Pan. A later generation of the same authorization takes precedence even when device clocks disagree. If two devices independently update a common version, each keeps its local credentials. Older snapshots use timestamps and credential completeness. Without timestamps, working local credentials take priority. The app keeps 123 Pan expiry information and the matching Google Drive OAuth client credentials together. Local Quark cookies and WebDAV passwords take priority.
  - **Baidu Netdisk recovery**. With real-time or scheduled sync enabled, cloud accounts included and a separate working sync account, compatible cores can check the latest snapshot for newer credentials when a read requires a refresh or authorization is explicitly rejected. This only restores credentials for the matching account. Other settings stay unchanged and writes are never replayed automatically. If the affected account is also your sync destination, update it on a working device or sign in again.
  - **Account removal** propagates when another device restores the updated snapshot. The account used for sync on that device is preserved. Older backups without an archive target and snapshots with an unverified archive account leave the existing archive configuration in place.

## Platform support

The macOS app supports **macOS 12 and later**, while the six built-in OpenList cloud drivers require **macOS 13 or later**. On macOS 12, WebDAV and all local comic features remain available.
