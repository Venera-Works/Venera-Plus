"""根据本次改动选择 Flutter 检查范围，并按历史耗时分配测试文件。"""

import json
import os
from pathlib import Path
import subprocess
import sys


LIGHT_FILES = {
    "README.md",
    "README.en.md",
    "CHANGELOG.md",
    "CONTRIBUTING.md",
    "CONTRIBUTING.en.md",
    "CODE_OF_CONDUCT.md",
    "SECURITY.md",
    ".github/pull_request_template.md",
    ".github/dependabot.yml",
}

# 取 Actions #468–#472 中同文件首尾通过事件跨度的中位数，四舍五入作相对权重。
# 只记录较慢的文件，已消除真实超时等待的缩略图用例不再额外加权。
EXTRA_WEIGHT = {
    "test/features/comic_details/comic_details_page_test.dart": 85,
    "test/features/search/search_history_page_test.dart": 19,
    "test/features/favorites/local_favorites_filter_test.dart": 18,
    "test/features/reader/auto_reading_viewport_test.dart": 16,
    "test/features/settings/settings_page_test.dart": 14,
    "test/features/local_comics/download_task_test.dart": 9,
    "test/features/sync/data_sync_transfer_test.dart": 8,
    "test/features/local_comics/cloud_original_download_test.dart": 8,
    "test/features/settings/modern_theme_test.dart": 7,
    "test/features/local_comics/local_selection_test.dart": 6,
    "test/features/reader/gallery_lifecycle_widget_test.dart": 6,
    "test/features/remote_library/remote_comic_work_library_test.dart": 6,
    "test/features/settings/about_changelog_test.dart": 6,
    "test/features/remote_library/organization_page_test.dart": 5,
    "test/features/remote_library/remote_archive_library_test.dart": 5,
    "test/features/reader/slider_navigation_test.dart": 5,
    "test/features/favorites/favorites_reorder_test.dart": 5,
    "test/features/bangumi/bangumi_progress_test.dart": 4,
    "test/features/bangumi/bangumi_server_settings_test.dart": 4,
}


def needs_flutter(event: str, base: str, head: str) -> bool:
    if event not in {"push", "pull_request"} or not base.strip("0") or not head:
        return True
    # PR 只看分叉后的改动。改名按删除和新增处理，避免把代码移到文档目录时漏检。
    revision = f"{base}...{head}" if event == "pull_request" else f"{base}..{head}"
    diff = subprocess.run(
        ["git", "diff", "--name-only", "--no-renames", "-z", revision, "--"],
        stdout=subprocess.PIPE,
    )
    if diff.returncode or not diff.stdout:
        return True
    for name in os.fsdecode(diff.stdout).rstrip("\0").split("\0"):
        if name in LIGHT_FILES or (name.startswith("docs/") and name.endswith(".md")):
            continue
        if name.startswith(".github/ISSUE_TEMPLATE/") and name.endswith((".md", ".yml", ".yaml")):
            continue
        return True
    return False


def plan_shards(count: int) -> list[dict]:
    files = sorted(
        (path.as_posix() for path in Path("test").rglob("*_test.dart") if path.is_file()),
        key=lambda path: (-EXTRA_WEIGHT.get(path, 0), path),
    )
    if not 1 <= count <= len(files):
        raise ValueError(f"不能将 {len(files)} 个测试文件分给 {count} 个分片")

    shards = [[] for _ in range(count)]
    weights = [0] * count
    for path in files:
        index = min(range(count), key=weights.__getitem__)
        shards[index].append(path)
        # 每个文件都有独立的加载开销，新文件直接按基础权重分配。
        weights[index] += 2 + EXTRA_WEIGHT.get(path, 0)
    return [{"shard": i, "files": paths} for i, paths in enumerate(shards)]


def main() -> None:
    event = os.environ["GITHUB_EVENT_NAME"]
    branch = os.environ["GITHUB_REF_NAME"]
    flutter = needs_flutter(event, os.environ["BASE_SHA"], os.environ["HEAD_SHA"])
    development = event == "push" and (
        branch.startswith(("feature/", "experiment/", "fix/")) or branch == "integration/dev"
    )
    coverage = flutter and not development
    shards = plan_shards(int(os.environ["SHARD_COUNT"])) if flutter else []
    print(f"flutter={json.dumps(flutter)}")
    print(f"coverage={json.dumps(coverage)}")
    print(f"shards={json.dumps(shards)}")
    sizes = [len(shard["files"]) for shard in shards]
    print(f"Flutter 检查：{flutter}，覆盖率：{coverage}，各分片文件数：{sizes}", file=sys.stderr)


if __name__ == "__main__":
    main()
