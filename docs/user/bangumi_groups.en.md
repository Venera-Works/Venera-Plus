# Switching comic sources and Bangumi sync

[简体中文](bangumi_groups.zh.md) · [Documentation Index](../README.en.md)

Home, Local Favorites, and Reading History display every comic under its **actual source**, using that source's title and cover—even when multiple sources are bound to the same Bangumi subject.

## Switching sources

When an extension source goes offline or you want to move a favorite to another source:

1. Open the comic details page or reader and tap **⋯ → Switch source**.
2. VeneraPlus searches all enabled searchable sources using the current title (you can edit the query to handle alternate translations; no Bangumi binding is required).
3. Tap any candidate to preview its cover, synopsis, and chapter list, or open a specific source's full search results.
4. Tap **Use this source**. If the app cannot match your chapter automatically, use your original reading position to pick a chapter in the new source or tap **Switch without copying progress**.
5. If the reading positions differ, compare the chapters and pages shown, then choose **Use the original source’s progress** or **Keep the new source’s progress**. Cancel or go back during either choice to abandon the switch. Previewing a source leaves your history and favorites unchanged.

Switching from the reader resumes reading when a position is available. If you switched from the details page, tap **Continue** on the new details page. You can pick a chapter manually if there is no saved position.

**What happens after switching**:
- **Favorites updated in place**: Every local favorite folder containing the original entry switches to the new source while keeping folder placement, added timestamp, and custom order (deduplicating automatically if the target already exists in that folder). Home and follow-updates track the new source immediately.
- **One-time progress transfer**. The app matches chapters by group, title, episode number, or volume number. When the numbers are unambiguous, `47`, `047`, and `第47話` match each other, as do `45.5` and `第45.5话`. A manual choice sets the resume chapter. Other read markers transfer only for unique matches. If the chapter list is unavailable or the new source’s saved position cannot be located, you can keep its history and switch sources or cancel the switch.
- **Page differences**. The app uses the original image number, capped at the last page of a shorter chapter. If it cannot verify the page count, reading starts on the first page of the matched chapter. Covers, inserts, and split pages can change which image appears at the same page number.
- **Separate reading histories**. The original source keeps its history, reading time, and downloaded files. Each source tracks future reading independently.
- **Bangumi binding carried over**: If the old comic was bound to Bangumi and the target has no binding yet, the new source inherits that Bangumi subject and re-evaluates chapter progress automatically.

## Sharing

- **From comic details** (**⋯ → Share**): Shares the comic's title and URL from the current source.
- **From the reader** (**⋯ → Share**): Shares the current comic page image directly.

## Bangumi synchronization

Open **Settings → Bangumi** to connect your account and configure progress tracking.

1. **Connect account**: Tap **Apply for Access Token**, paste your token, and tap **Connect** (use **Verify connection** anytime to check account status; detailed error messages are shown if network or token checks fail).
2. Adjust the two switches under **Features** independently. New installations enable both. Upgrades keep your existing preferences.
   - **Automatically sync after completing a chapter** sends episode or volume progress to Bangumi when you finish a chapter of a linked title.
   - **Automatic metadata scraping** matches local and cloud comics that lack metadata against Bangumi to fill in the title, author, summary, and tags.

### Mirrors and custom API servers

Tap **Website list** on the Bangumi settings page to switch endpoints (opening the list measures anonymous public-API latency without sending your token to unselected servers):

- **Built-in endpoints**: The official `bgm.tv` server is the default. You can also choose `agm.lat` or `chii.sarl`. Older selections of `bangumi.lat` or its successor now use `agm.lat`, while `anibt.net` falls back to `bgm.tv`. A custom endpoint matching the saved API URL takes priority.
- **Custom endpoints**: Add a custom API URL (`https://` optional) along with an optional display name, image proxy URL, and token-application URL. Deleting the currently active custom entry reverts to official `bgm.tv`.

> [!IMPORTANT]
> Your selected API server receives your Bangumi Access Token—only use endpoints you trust.

### Subject bindings and progress rules

- **Automatic binding**: Once connected, scanning a library or opening details for a local/cloud comic whose valid metadata includes `bangumiSubjectId` binds progress tracking automatically in the background (creating a **Wish** collection status if uncollected on Bangumi, without rewriting the metadata file).
- **Manual binding & metadata writeback**: Manually binding a Bangumi subject on a details page updates the corresponding folder `metadata.json` or archive `<filename>.metadata.json` in the background while preserving valid chapter ranges and custom fields (requires write permission on cloud storage; see [Automatic Bangumi Scraping](import_comic.en.md#automatic-bangumi-scraping)).
- **Shared remote progress**: Multiple sources bound to the same Bangumi subject share remote episode/volume counts, rating, and collection status (marking a work **Completed** submits total episodes/volumes while preserving higher existing values). Manually lowering progress clears conflicting queued uploads so stale retry tasks do not overwrite your rollback. For cross-device app sync, see [App Data Synchronization](data_sync.en.md).
