# VeneraPlus 无头命令模式

[English](headless.en.md) · [返回文档索引](../README.md)

VeneraPlus 提供命令行无头模式（`--headless`），无需打开图形窗口即可执行云端数据同步、漫画源脚本批量更新与收藏追更检查，便于挂载到系统定时任务（Cron / 计划任务）或外部自动化脚本中。

## 使用方式

先在图形界面完成对应功能的初始配置：
- **数据同步目标**：「设置 → 同步」
- **已安装网站源**：「设置 → 漫画源 → 网站源」
- 在主页右上角「更多 → 收藏夹」选择追更范围。

随后在终端调用可执行文件（Linux 为 `venera-plus`，Windows 为 `VeneraPlus.exe`）并传入 `--headless`：

```bash
# Linux / macOS
venera-plus [--ignore-disheadless-log] --headless <command> [subcommand] [options]
```

```powershell
# Windows PowerShell（在安装目录或便携版目录下运行）
.\VeneraPlus.exe --ignore-disheadless-log --headless webdav up
```

### 命令速查表

| 命令 | 作用说明 | 失败退出码 |
|---|---|---|
| `webdav up` | 将本机当前应用数据打包为 `.venera` 快照上传至已配置的网盘/WebDAV 目录 | 非 `0` |
| `webdav down` | 下载并恢复远端按版本号排序最新的一份 `.venera` 快照（即使版本低于本机也会恢复） | 非 `0` |
| `updatescript all` | 检查并批量更新所有存在新版本的已安装漫画源脚本 | 批处理完成返回 `0`（单源错误看 JSON `data.errors`） |
| `updatesubscribe` | 检查主页绑定的全部本地收藏或指定收藏夹中的漫画更新 | 存在检查错误或未绑定时非 `0` |
| `updatesubscribe --update-comic-by-id-type <id> <type>` | 按漫画 ID 和来源标识（`sourceKey`）检查主页收藏范围内的单部作品 | 失败或不在范围内时非 `0` |

## 全局选项

- **`--ignore-disheadless-log`**：静默常规运行日志，仅保留带 `[CLI PRINT]` 前缀的结构化结果输出。**请务必放在 `--headless` 之前**，否则会被当作子命令参数。

## 命令详解与输出示例

### `webdav`

复用「设置 → 同步」中保存的网盘或 WebDAV 账号与目录传输完整快照（未配置同步目标时直接报错退出；同步范围详见[应用数据同步](data_sync.zh.md)）：

```bash
venera-plus --headless webdav up
venera-plus --headless webdav down
```

### `updatescript`

批量检查并更新全部可升级的 JS 漫画源脚本：

```bash
venera-plus --headless updatescript all
```

- 无可用更新时输出 `{"status": "success", "message": "No updates found."}`。
- 存在更新时逐个输出 `Progress`（单源更新成功）或 `ProgressError`（单源更新失败），最后输出汇总结果（脚本调用方应检查汇总中的 `data.errors` 判断是否有个别源更新失败）：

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

命令先等待正在进行的数据同步下载完成，再按主页的绑定范围追更。新安装默认检查全部本地收藏，同一来源、同一编号的漫画只检查一次。也可以指定一个收藏夹。若已解绑或指定收藏夹已删除，命令会报错退出。

```bash
# 检查主页收藏范围内的全部漫画
venera-plus --headless updatesubscribe

# 仅检查该范围内的指定单部漫画
venera-plus --headless updatesubscribe --update-comic-by-id-type "comic-id" "source-key"
```

## 输出格式

所有无头命令均通过标准输出打印以 `[CLI PRINT] ` 开头的单行 JSON。自动化脚本只需按前缀过滤 `[CLI PRINT] ` 并解析其后的 JSON 字符串，忽略其余控制台输出。每条消息均包含 `status`（`running` / `success` / `error`）和 `message`，携带负载时包含 `data`。

### `updatesubscribe` 输出

执行期间会依次打印单本进度（`Progress` / `ProgressError`）、检查完成统计（`Update check complete.`）以及最终仍处于「有未读更新」状态的漫画列表（`Updated comics list.`）：

- **状态分类字段**：
  - `updated`：本次检测到新章节、有效页数增长或更新时间推进。
  - `unchanged`：与上次基准一致，无新增内容。
  - `baseline`：旧收藏首次建立比较基准（不将历史章节误报为新更新）。
  - `unknown`：源未返回可比较的章节、页数或日期（请求报错单独计入 `errors`，不重复计入 `unknown`）。
  - `newChapters`：本次检查新发现的章节数量。

**单本进度与错误示例**：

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

**最终待读更新漫画列表输出示例**（包含此前已发现但尚未读完确认的作品）：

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
