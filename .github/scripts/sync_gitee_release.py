#!/usr/bin/env python3
"""将已发布的 GitHub Release 元数据与构建产物幂等同步至 Gitee Release。"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlencode
from urllib.request import Request, urlopen


GITEE_API_BASE = "https://gitee.com/api/v5"
# Gitee 社区版 Release 单个附件大小上限为 100 MiB。
GITEE_MAX_ASSET_BYTES = 100 * 1024 * 1024
TAG_PATTERN = re.compile(r"^v\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?$")


class GiteeSyncError(RuntimeError):
    pass


def _redact(text: str, token: str) -> str:
    if not token:
        return text
    return text.replace(token, "***")


def _required_token() -> str:
    token = os.environ.get("GITEE_TOKEN", "").strip()
    if not token:
        raise GiteeSyncError(
            "缺少环境变量 GITEE_TOKEN（需配置具备 projects 权限的 Gitee 私人令牌）"
        )
    return token


def _request_json(
    path: str,
    token: str,
    *,
    method: str = "GET",
    query: dict[str, str] | None = None,
    payload: dict[str, object] | None = None,
    timeout: int = 30,
    allow_not_found: bool = False,
    retries: int = 3,
) -> object:
    params = dict(query or {})
    if method == "GET":
        params["access_token"] = token
    url = f"{GITEE_API_BASE}{path}"
    if params:
        url = f"{url}?{urlencode(params)}"

    headers = {
        "Accept": "application/json",
        "User-Agent": "VeneraPlus-Gitee-Sync",
    }
    data = None
    if payload is not None:
        body_payload = {"access_token": token, **payload}
        data = json.dumps(body_payload, ensure_ascii=False).encode("utf-8")
        headers["Content-Type"] = "application/json; charset=utf-8"

    for attempt in range(1, retries + 1):
        request = Request(url, data=data, headers=headers, method=method)
        try:
            with urlopen(request, timeout=timeout) as response:
                raw = response.read().decode("utf-8")
            if not raw.strip():
                return None
            try:
                return json.loads(raw)
            except json.JSONDecodeError as error:
                raise GiteeSyncError(
                    f"Gitee API {method} {path} 返回了无效 JSON：{_redact(raw[:300], token)}"
                ) from error
        except HTTPError as error:
            detail = _redact(error.read().decode("utf-8", errors="replace"), token)
            if error.code == 404 and allow_not_found:
                return None
            if error.code in {429, 500, 502, 503, 504} and attempt < retries:
                wait_seconds = attempt * 3
                print(
                    f"Gitee API {method} {path} 返回 HTTP {error.code}，"
                    f"{wait_seconds} 秒后重试（{attempt}/{retries}）：{detail[:200]}",
                    file=sys.stderr,
                )
                time.sleep(wait_seconds)
                continue
            raise GiteeSyncError(
                f"Gitee API {method} {path} 请求失败（HTTP {error.code}）：{detail[:400]}"
            ) from error
        except (URLError, TimeoutError) as error:
            reason = _redact(str(error), token)
            if attempt < retries:
                wait_seconds = attempt * 3
                print(
                    f"Gitee API {method} {path} 网络异常，"
                    f"{wait_seconds} 秒后重试（{attempt}/{retries}）：{reason}",
                    file=sys.stderr,
                )
                time.sleep(wait_seconds)
                continue
            raise GiteeSyncError(
                f"Gitee API {method} {path} 网络请求失败：{reason}"
            ) from error

    raise GiteeSyncError(f"Gitee API {method} {path} 超过最大重试次数")


def fetch_authenticated_login(token: str) -> str:
    data = _request_json("/user", token)
    if not isinstance(data, dict):
        raise GiteeSyncError("无法解析 Gitee 当前授权用户信息")
    login = str(data.get("login") or "").strip()
    if not login:
        raise GiteeSyncError("GITEE_TOKEN 无效或缺少读取用户信息权限")
    return login


def _load_github_release_metadata(
    meta_path: Path, assets_dir: Path
) -> tuple[str, str, str, bool, list[Path]]:
    try:
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise GiteeSyncError(f"读取 GitHub Release 元数据失败：{error}") from error

    if not isinstance(meta, dict):
        raise GiteeSyncError("GitHub Release 元数据格式无效")

    if meta.get("isDraft") is True:
        raise GiteeSyncError("目标 GitHub Release 仍处于草稿（Draft）状态，拒绝同步")

    tag = str(meta.get("tagName") or "").strip()
    if not TAG_PATTERN.fullmatch(tag):
        raise GiteeSyncError(f"非法的 Release 标签名：{tag!r}")

    title = str(meta.get("name") or "").strip() or tag
    body = str(meta.get("body") or "").strip() or tag
    prerelease = meta.get("isPrerelease") is True

    raw_assets = meta.get("assets")
    if not isinstance(raw_assets, list):
        raise GiteeSyncError("GitHub Release 元数据缺少 assets 列表")

    uploaded_assets = [
        item
        for item in raw_assets
        if isinstance(item, dict) and item.get("state", "uploaded") == "uploaded"
    ]
    if not uploaded_assets:
        raise GiteeSyncError(f"GitHub Release {tag} 没有已上传完成的构建产物")

    verified_files: list[Path] = []
    for asset in sorted(uploaded_assets, key=lambda item: str(item.get("name") or "")):
        name = str(asset.get("name") or "").strip()
        expected_size = asset.get("size")
        if not name or "/" in name or "\\" in name:
            raise GiteeSyncError(f"GitHub Release 包含非法资产文件名：{name!r}")
        local_file = assets_dir / name
        if not local_file.is_file():
            raise GiteeSyncError(f"本地未找到已下载的构建产物：{local_file}")
        actual_size = local_file.stat().st_size
        if actual_size <= 0:
            raise GiteeSyncError(f"下载的构建产物为空文件：{local_file}")
        if isinstance(expected_size, int) and expected_size > 0 and actual_size != expected_size:
            raise GiteeSyncError(
                f"构建产物 {name} 大小不匹配：预期 {expected_size} 字节，实际 {actual_size} 字节"
            )
        verified_files.append(local_file)

    return tag, title, body, prerelease, verified_files


def _is_positive_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def _get_release_by_tag(
    owner: str, repo: str, tag: str, token: str
) -> dict[str, object] | None:
    encoded_tag = quote(tag, safe="")
    data = _request_json(
        f"/repos/{owner}/{repo}/releases/tags/{encoded_tag}",
        token,
        allow_not_found=True,
    )
    if isinstance(data, dict) and _is_positive_int(data.get("id")):
        return data
    return None


def _ensure_gitee_release(
    owner: str,
    repo: str,
    tag: str,
    title: str,
    body: str,
    prerelease: bool,
    target_commitish: str,
    token: str,
) -> tuple[int, set[str]]:
    existing = _get_release_by_tag(owner, repo, tag, token)
    if existing is None:
        print(f"正在 Gitee 创建 Release {tag}（prerelease={prerelease}）...")
        created = _request_json(
            f"/repos/{owner}/{repo}/releases",
            token,
            method="POST",
            payload={
                "tag_name": tag,
                "name": title,
                "body": body,
                "prerelease": prerelease,
                "target_commitish": target_commitish,
            },
        )
        if not isinstance(created, dict) or not _is_positive_int(created.get("id")):
            raise GiteeSyncError(f"创建 Gitee Release {tag} 失败：未返回有效 Release ID")
        release_id = int(created["id"])
        release_obj = created
    else:
        release_id = int(existing["id"])
        print(f"Gitee Release {tag} 已存在（id={release_id}），正在同步标题与发布说明...")
        updated = _request_json(
            f"/repos/{owner}/{repo}/releases/{release_id}",
            token,
            method="PATCH",
            payload={
                "tag_name": tag,
                "name": title,
                "body": body,
                "prerelease": prerelease,
            },
        )
        release_obj = updated if isinstance(updated, dict) else existing

    asset_names = _list_release_asset_names(owner, repo, release_id, release_obj, token)
    return release_id, asset_names


def _list_release_asset_names(
    owner: str,
    repo: str,
    release_id: int,
    release_obj: dict[str, object] | None,
    token: str,
) -> set[str]:
    names: set[str] = set()
    if isinstance(release_obj, dict):
        raw_assets = release_obj.get("assets")
        if isinstance(raw_assets, list):
            for item in raw_assets:
                if isinstance(item, dict) and isinstance(item.get("name"), str):
                    name = item["name"].strip()
                    if name:
                        names.add(name)

    attach_files = _request_json(
        f"/repos/{owner}/{repo}/releases/{release_id}/attach_files",
        token,
        query={"per_page": "100"},
    )
    if isinstance(attach_files, list):
        for item in attach_files:
            if isinstance(item, dict) and isinstance(item.get("name"), str):
                name = item["name"].strip()
                if name:
                    names.add(name)
    return names


def _escape_curl_config_value(value: str) -> str:
    return value.replace("\\", "\\\\").replace('"', '\\"')


def _upload_single_asset(
    owner: str,
    repo: str,
    release_id: int,
    file_path: Path,
    token: str,
    *,
    retries: int = 3,
) -> None:
    url = f"{GITEE_API_BASE}/repos/{owner}/{repo}/releases/{release_id}/attach_files"
    escaped_token = _escape_curl_config_value(token)
    if any(ch in file_path.name for ch in (',', ';', '"')):
        form_file_spec = f'file=@"{_escape_curl_config_value(file_path.name)}"'
    else:
        form_file_spec = f"file=@{file_path.name}"
    # Gitee 会解码 multipart 文件名，未转义的加号会变成空格。
    if "+" in file_path.name or "%" in file_path.name:
        form_file_spec += f";filename={quote(file_path.name, safe='')}"
    curl_config = f'form = "access_token={escaped_token}"\n'

    last_error = ""
    for attempt in range(1, retries + 1):
        if attempt > 1:
            current_names = _list_release_asset_names(owner, repo, release_id, None, token)
            if file_path.name in current_names:
                print(f"重试前确认远端已存在 {file_path.name}，视为上传成功。")
                return

        result = subprocess.run(
            [
                "curl",
                "--silent",
                "--show-error",
                "--connect-timeout",
                "30",
                "--max-time",
                "600",
                "--request",
                "POST",
                "--config",
                "-",
                "--form",
                form_file_spec,
                "--write-out",
                "\n%{http_code}",
                url,
            ],
            cwd=file_path.parent,
            input=curl_config,
            text=True,
            capture_output=True,
            check=False,
        )

        stdout = _redact(result.stdout or "", token)
        stderr = _redact(result.stderr or "", token).strip()
        lines = stdout.rsplit("\n", 1)
        body_text = lines[0].strip() if len(lines) == 2 else stdout.strip()
        status_text = lines[1].strip() if len(lines) == 2 else ""
        status_code = int(status_text) if status_text.isdigit() else 0

        if result.returncode == 0 and 200 <= status_code < 300:
            try:
                parsed = json.loads(body_text) if body_text else None
            except json.JSONDecodeError:
                parsed = None
            if isinstance(parsed, dict) and (parsed.get("id") or parsed.get("name")):
                return
            last_error = f"HTTP {status_code} 但未返回附件元数据：{body_text[:200]}"
        else:
            detail = body_text[:240] or stderr[:240] or f"curl 退出码 {result.returncode}"
            last_error = f"HTTP {status_code or 'ERR'}：{detail}"
            if 400 <= status_code < 500 and status_code != 429:
                if status_code not in {401, 403}:
                    current_names = _list_release_asset_names(
                        owner, repo, release_id, None, token
                    )
                    if file_path.name in current_names:
                        print(f"远端已存在 {file_path.name}，视为上传成功。")
                        return
                raise GiteeSyncError(f"上传附件 {file_path.name} 失败（{last_error}）")

        if attempt < retries:
            wait_seconds = attempt * 6
            print(
                f"上传 {file_path.name} 第 {attempt}/{retries} 次未成功（{last_error}），"
                f"{wait_seconds} 秒后重试...",
                file=sys.stderr,
            )
            time.sleep(wait_seconds)

    raise GiteeSyncError(f"上传附件 {file_path.name} 连续 {retries} 次失败：{last_error}")


def sync_release(args: argparse.Namespace) -> None:
    token = _required_token()
    target_commitish = args.target_commitish.strip()
    if not target_commitish:
        raise GiteeSyncError("target_commitish 不能为空")

    tag, title, body, prerelease, files = _load_github_release_metadata(
        Path(args.release_json), Path(args.assets_dir)
    )
    release_id, existing_names = _ensure_gitee_release(
        args.owner,
        args.repo,
        tag,
        title,
        body,
        prerelease,
        target_commitish,
        token,
    )

    expected_names: list[str] = []
    upload_errors: list[str] = []

    for file_path in files:
        size_bytes = file_path.stat().st_size
        size_mib = size_bytes / (1024 * 1024)
        if file_path.name in existing_names:
            print(f"Gitee Release 已存在 {file_path.name}，跳过重复上传。")
            expected_names.append(file_path.name)
            continue

        if size_bytes > GITEE_MAX_ASSET_BYTES:
            print(
                f"::warning::附件 {file_path.name}（{size_mib:.1f} MiB）超过 Gitee 单文件 "
                "100 MiB 限制，跳过该文件。"
            )
            continue

        print(f"正在上传 {file_path.name}（{size_mib:.1f} MiB）到 Gitee Release...")
        expected_names.append(file_path.name)
        try:
            _upload_single_asset(args.owner, args.repo, release_id, file_path, token)
        except GiteeSyncError as error:
            upload_errors.append(str(error))

    if not expected_names:
        raise GiteeSyncError("所有构建产物均超过 Gitee 单文件大小限制，未能上传任何附件")

    if upload_errors:
        raise GiteeSyncError("；".join(upload_errors))

    refreshed_release = _get_release_by_tag(args.owner, args.repo, tag, token)
    final_names = _list_release_asset_names(
        args.owner, args.repo, release_id, refreshed_release, token
    )
    missing = [name for name in expected_names if name not in final_names]
    if missing:
        raise GiteeSyncError(
            f"Gitee Release {tag} 上传后回查缺失以下附件：{', '.join(missing)}"
        )

    print(
        f"已成功将 {tag}（共 {len(expected_names)} 个附件）同步至 "
        f"https://gitee.com/{args.owner}/{args.repo}/releases/tag/{tag}"
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--print-login",
        action="store_true",
        help="仅校验 GITEE_TOKEN 并输出对应 Gitee 账号名",
    )
    parser.add_argument("--owner", default="venera-works")
    parser.add_argument("--repo", default="Venera-Plus")
    parser.add_argument("--release-json", help="gh release view 导出的 JSON 文件路径")
    parser.add_argument("--assets-dir", help="已下载的构建产物目录")
    parser.add_argument("--target-commitish", default="main", help="Tag 对应的提交 SHA 或分支")
    args = parser.parse_args()

    try:
        if args.print_login:
            print(fetch_authenticated_login(_required_token()))
            return
        if not args.release_json or not args.assets_dir:
            raise GiteeSyncError("同步 Release 时必须同时提供 --release-json 与 --assets-dir")
        sync_release(args)
    except GiteeSyncError as error:
        print(f"::error::{error}", file=sys.stderr)
        raise SystemExit(1)


if __name__ == "__main__":
    main()
