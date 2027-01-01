# Multi-cloud storage

[简体中文](multi_cloud.zh.md) · [Documentation Index](../README.en.md)

VeneraPlus bundles a standalone `Venera-OpenList-Core` binary to connect directly to major cloud drives and WebDAV servers—without downloading external binaries at runtime or exposing a local HTTP server on your device.

## Add and authorize accounts

Go to **Settings → Sync**, tap **Cloud Accounts**, and use **Add cloud account** in the bottom-right corner to choose a storage provider:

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

1. **Cloud Comic Libraries** (**Settings → Sources → Cloud Libraries**, or **Explore → Manage → Sources**):
   - Tap **Add**, name the library, select an account, and pick one or more comic directories.
   - Switch to the library from the top source selector in **Explore** to browse and read.
   - Multiple directories in one library are merged: identical full remote paths are deduplicated, while same-named works under different paths remain separate.
2. **App Data Sync** (**Settings → Sync → App Data Sync**): Select one account and a single folder for `.venera` app-data snapshots.
3. **Comic Archive Backup** (**Settings → Sync → Comic Archive Backup**): Select one account and a single folder to back up local comics into per-comic subfolders containing the body CBZ, cover, and metadata (see [Comic Archive and Restore](import_comic.en.md#comic-archive-and-restore)).

**Directory picker tip**: Tapping a folder's name navigates inside it; tapping the checkbox at the end of a row (or **Current folder**) selects it. Cloud libraries allow multi-directory selection across folders, whereas App Data Sync and Comic Archive Backup accept a single directory. Tap **Done** in the bottom-right corner to confirm.

## Cloud Library Sorting

After selecting a cloud library in **Explore**, tap **Sort** in the toolbar to switch ordering (saved independently per library on each device):

- **Name** (default): Alphabetical/natural title order.
- **Recently added**: Newest indexed works first.
- **Recently updated**: Ordered by remote modification timestamp, falling back to first-indexed time when unavailable.

## AI organization

Under **Settings → AI services**, add an OpenAI-compatible service with its base URL, optional key and model name. A bare host uses `/v1`. Include the full base path for a custom endpoint. Fetch the model list or test the connection, then select the service under **Cloud file organization**. The default is off. Local rules remain available.

**Data sent to the service.** Starting AI analysis shares file names, nearby folder names and temporary labels with the selected service. Comic images, cloud credentials and download links stay out of the request. The provider may charge for requests. The app stores keys in plain text in its local data directory. Service profiles and organization history are excluded from `.venera` snapshots. Remote services with a key require HTTPS.

1. In **Explore**, select a cloud comic library and open **AI organization** from the menu. Choose the library or a folder and select metadata creation, file naming or work folders.
2. Check the proposed works and paths. Edit titles and authors, or reassign volumes within a flat folder when they have no shared attachments. Select moves and new metadata separately. Possible duplicates and uncertain changes start unchecked. Unassigned files stay in place.
3. Preview how the library scanner would group the resulting files. Preview makes no remote changes. After confirmation, the app rechecks file versions, verifies the results and refreshes the library. Existing metadata is preserved. Deselect any works whose personal records cannot be mapped reliably after a merge, split or change in volume order.
4. Check **Organization history** in the top bar. If a batch stops, some changes may already have taken effect. Check the files before scanning again. Completed move-only batches can be reversed if file versions still match. New metadata and empty folders are kept.

The pinned OpenList **beta.15** core supports creating metadata, renaming files and moving files on Baidu Netdisk, 115, 123 Cloud, Quark Drive, OneDrive and Google Drive. WebDAV requires exclusive creation. Moves also require strong ETags and MOVE with overwrite disabled. If the core does not advertise support for a drive, the app offers preview only.

- **Duplicate names** can make a path ambiguous. Resolve them on the drive and scan again. Google Drive allows duplicate names. Shortcuts reserve their names, but the organizer leaves them in place and does not follow them.
- **During organization**, avoid changing files on other devices. Baidu can only recheck the source version before submitting a request. On 115, 123 Cloud and Quark Drive, moving and renaming a file may take two steps. New metadata may also start as a temporary file. If the operation stops, check the original path, any intermediate path shown in **Organization history** and the destination before scanning again.

## Refresh, caches, and rate limits

- Opening a **cloud library** shows cached or newly discovered entries first. During a scan, covers for the current list take priority. The app loads authors and tags in the background. Chapter lists and archive contents load on demand when you open details or volumes. Both **Explore** and **Settings → Sources → Cloud Libraries** display scan progress, metadata updates, and rate-limit status.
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
