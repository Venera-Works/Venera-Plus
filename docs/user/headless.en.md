# VeneraPlus Headless Mode

[简体中文](headless.zh.md) · [Documentation Index](../README.en.md)

VeneraPlus includes a command-line headless mode (`--headless`) for running cloud data sync, batch source-script updates, and subscription update checks without opening a GUI window—ideal for cron jobs, Task Scheduler, or external automation scripts.

## How to Use

Complete the required one-time setup in the GUI first:
- **App data sync target**: **Settings → Sync**
- **Installed website sources**: **Settings → Sources → Website Sources**
- Choose which favorites to check under **Home → More → Folders**.

Then invoke the executable (`venera-plus` on Linux, `VeneraPlus.exe` on Windows) with `--headless`:

```bash
# Linux / macOS
venera-plus [--ignore-disheadless-log] --headless <command> [subcommand] [options]
```

```powershell
# Windows PowerShell (from the install or portable directory)
.\VeneraPlus.exe --ignore-disheadless-log --headless webdav up
```

### Command Quick Reference

| Command | Description | Non-zero Exit When |
|---|---|---|
| `webdav up` | Packs and uploads the current local `.venera` snapshot to your configured cloud/WebDAV folder | Unconfigured or upload fails |
| `webdav down` | Downloads and restores the highest-version remote `.venera` snapshot (even if older than local) | Unconfigured or restore fails |
| `updatescript all` | Checks and updates every installed comic source script that has an available update | Invalid args (check JSON `data.errors` for per-source failures) |
| `updatesubscribe` | Checks all local favorites or the specific folder linked to Home for new chapters | No favorites linked to Home or any comic check error |
| `updatesubscribe --update-comic-by-id-type <id> <type>` | Checks a single comic (`id` and `sourceKey`) in the Home collection | Missing comic or check error |

## Global Options

- **`--ignore-disheadless-log`**: Suppresses standard runtime logs so stdout stays clean for `[CLI PRINT]` JSON lines. **Place this flag before `--headless`** so it is not parsed as a subcommand argument.

## Commands

### `webdav`

Transfers complete `.venera` snapshots using the cloud or WebDAV account and directory configured in **Settings → Sync** (see [App Data Synchronization](data_sync.en.md) for sync boundaries):

```bash
venera-plus --headless webdav up
venera-plus --headless webdav down
```

### `updatescript`

Checks and applies updates for all installed JS comic source extensions:

```bash
venera-plus --headless updatescript all
```

- Prints `{"status": "success", "message": "No updates found."}` when everything is up to date.
- Otherwise emits per-source `Progress` / `ProgressError` events followed by a final summary (inspect `data.errors` in the summary to detect individual script failures):

```json
{
  "status": "running",
  "message": "Progress",
  "data": {
    "current": 1,
    "total": 5,
    "source": {
      "key": "source-key",
      "name": "Source Name",
      "version": "1.0.0",
      "url": "https://example.com/source.js"
    }
  }
}
```

```json
{
  "status": "success",
  "message": "All scripts updated.",
  "data": { "total": 5, "updated": 4, "errors": 1 }
}
```

### `updatesubscribe`

The command waits for any pending sync download, then checks the favorites linked to Home. New installations check all local favorites by default, counting each source and comic ID pair only once. You can also select a specific folder. The command exits with an error if you unlink your favorites or delete the selected folder.

```bash
# Check all comics in the Home collection
venera-plus --headless updatesubscribe

# Update a single comic
venera-plus --headless updatesubscribe --update-comic-by-id-type "comic-id" "source-key"
```

## Output Format

Structured results are printed to stdout as single-line JSON prefixed with `[CLI PRINT] `. Automation scripts should filter lines starting with `[CLI PRINT] ` and parse the trailing JSON, ignoring any other stdout lines. Every payload includes `status` (`running` / `success` / `error`), `message`, and optional `data`.

### `updatesubscribe` Output

During execution, `updatesubscribe` emits per-comic `Progress` / `ProgressError` lines, an `Update check complete.` summary, and a final `Updated comics list.` containing all comics that currently have unacknowledged updates:

- **Status counters**:
  - `updated`: New chapters, page-count growth, or newer update timestamp detected.
  - `unchanged`: Matches the stored baseline with no new updates.
  - `baseline`: First-time baseline recorded for a legacy favorite entry.
  - `unknown`: Source returned no comparable chapters, page count, or date (request failures report via `ProgressError` / `errors` without incrementing `unknown`).
  - `newChapters`: Count of newly discovered chapters in this run.

**Progress & error examples**:

```json
{
  "status": "running",
  "message": "Progress",
  "data": {
    "current": 1,
    "total": 10,
    "updated": 1,
    "errors": 0,
    "baseline": 0,
    "unknown": 0,
    "unchanged": 0,
    "newChapters": 2,
    "updateStatus": "updated",
    "comic": {
      "id": "some-comic-id",
      "name": "Some Comic Name",
      "coverUrl": "https://example.com/cover.jpg",
      "author": "Author Name",
      "type": "source-key",
      "updateTime": "2026-10-27T12:00:00Z",
      "tags": ["tag1", "tag2"]
    }
  }
}
```

```json
{
  "status": "running",
  "message": "ProgressError",
  "data": {
    "current": 2,
    "total": 10,
    "comic": { "id": "another-comic-id", "name": "Another Comic Name" },
    "error": "Error message here"
  }
}
```

**Final updated comics list example**:

```json
{
  "status": "success",
  "message": "Updated comics list.",
  "data": [
    {
      "id": "some-comic-id",
      "name": "Some Comic Name",
      "coverUrl": "https://example.com/cover.jpg",
      "author": "Author Name",
      "type": "source-key",
      "updateTime": "2026-10-27T12:00:00Z",
      "tags": ["tag1", "tag2"]
    }
  ]
}
```
