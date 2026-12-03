#!/usr/bin/env python3
"""
根据 Git 标签区间自动生成精炼可读的 GitHub Release 中文更新说明（支持分端独立发布）。

设计原则：
1. 优先采用仓库中显式维护的手工说明文档：
   - 分端发布：`docs/release/release-notes-<platform>-<version>.md`；
   - 全端发布：`docs/release/release-notes-<version>.md`；
2. 否则按平台自动查找上一对应前缀标签（如 `macos-v*` / `android-v*` / `server-v*`，
   首次分端时自动回退至历史 `v*` 标签），并按该端源码路径过滤出真正涉及本端的非合并提交，
   整理为「新增功能 / 性能优化 / 问题修复 / 其他改进」；
3. 过滤纯发版号递增、单测调整、纯 CI 配置等对终端用户无感知的噪音提交；
4. 正文彻底去除冗长套话与 SHA-256 哈希代码块（校验仍由随附 `SHA256SUMS` 资产文件自动完成）。
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

COMMIT_RE = re.compile(r"^(?P<type>[a-zA-Z]+)(?:\((?P<scope>[^)]+)\))?!?:\s*(?P<desc>.+)$")
NOISE_DESC_RE = re.compile(r"(升级(?:应用|macOS|Android|服务端)?版本|bump\s+version|release\s+v?\d)", re.IGNORECASE)

PLATFORM_TAG_PATTERNS: dict[str, list[str]] = {
    "all": ["v*"],
    "macos": ["macos-v*", "v*"],
    "android": ["android-v*", "v*"],
    "server": ["server-v*", "v*"],
}

PLATFORM_PATHS: dict[str, list[str]] = {
    "all": [],
    "macos": ["App", "Packages", "project.yml", "tools/make-release.sh"],
    "android": ["mobile/android"],
    "server": ["sync-server"],
}

PLATFORM_SCOPES: dict[str, set[str]] = {
    "macos": {"app", "anshotui", "anshotcapture", "anshotcore", "anshotautomation", "macos"},
    "android": {"android", "mobile"},
    "server": {"sync-server", "server"},
}

IGNORED_ROLLING_TAGS = {"android-latest", "macos-latest", "server-latest"}


def run_git(args: list[str], cwd: Path) -> str:
    proc = subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return ""
    return proc.stdout.strip()


def resolve_previous_tag(repo_root: Path, current_tag: str, target_ref: str, platform: str) -> str | None:
    patterns = PLATFORM_TAG_PATTERNS.get(platform, ["v*"])
    for pattern in patterns:
        tags_raw = run_git(["tag", "--merged", target_ref, "--sort=-v:refname", pattern], repo_root)
        if not tags_raw:
            continue
        for tag in tags_raw.splitlines():
            candidate = tag.strip()
            if not candidate or candidate == current_tag or candidate in IGNORED_ROLLING_TAGS:
                continue
            return candidate
    return None


def platform_badge(scope: str) -> str:
    if not scope:
        return ""
    parts = [p.strip().lower() for p in scope.split(",") if p.strip()]
    tags: list[str] = []
    if any(p in PLATFORM_SCOPES["macos"] for p in parts):
        tags.append("macOS")
    if any(p in PLATFORM_SCOPES["android"] for p in parts):
        tags.append("Android")
    if any(p in PLATFORM_SCOPES["server"] for p in parts):
        tags.append("服务端")
    if not tags:
        return ""
    return "[" + " / ".join(tags) + "] "


def is_noise_commit(commit_type: str, scope: str, desc: str) -> bool:
    ctype = commit_type.lower()
    if ctype in {"test", "style"}:
        return True
    if NOISE_DESC_RE.search(desc):
        return True
    scopes = [s.strip().lower() for s in scope.split(",") if s.strip()]
    # 纯 CI / 纯工程配置杂项不展示给终端用户；若同时包含业务 scope 则保留。
    if scopes and all(s in {"ci", "project", "build", "deps"} for s in scopes):
        return True
    return False


def belongs_to_other_platform_only(scope: str, platform: str) -> bool:
    """若单端发布时提交的 scope 明确只属于其他端，则过滤避免混入说明。"""
    if platform == "all" or not scope:
        return False
    scopes = [s.strip().lower() for s in scope.split(",") if s.strip()]
    if not scopes:
        return False
    own_scopes = PLATFORM_SCOPES.get(platform, set())
    if any(s in own_scopes for s in scopes):
        return False
    other_scopes = set().union(*(v for k, v in PLATFORM_SCOPES.items() if k != platform))
    return any(s in other_scopes for s in scopes)


def collect_categorized_notes(
    repo_root: Path,
    current_tag: str,
    target_ref: str,
    prev_tag: str | None,
    platform: str,
) -> str:
    effective_prev = prev_tag or resolve_previous_tag(repo_root, current_tag, target_ref, platform)
    rev_range = f"{effective_prev}..{target_ref}" if effective_prev else target_ref
    log_args = ["log", "--no-merges", "--pretty=format:%s"]
    if not effective_prev:
        log_args.extend(["-n", "20"])
    log_args.append(rev_range)
    platform_paths = PLATFORM_PATHS.get(platform, [])
    if platform_paths:
        log_args.append("--")
        log_args.extend(platform_paths)

    raw_subjects = run_git(log_args, repo_root)
    subjects = [line.strip() for line in raw_subjects.splitlines() if line.strip()]

    buckets: dict[str, list[str]] = {
        "feat": [],
        "perf": [],
        "fix": [],
        "other": [],
    }
    seen: set[str] = set()

    for subject in subjects:
        match = COMMIT_RE.match(subject)
        if match:
            ctype = match.group("type").lower()
            scope = (match.group("scope") or "").strip()
            desc = match.group("desc").strip().rstrip("。.")
            if is_noise_commit(ctype, scope, desc) or belongs_to_other_platform_only(scope, platform):
                continue
            badge = platform_badge(scope) if platform == "all" else ""
            item = f"- {badge}{desc}"
            if item in seen:
                continue
            seen.add(item)
            if ctype == "feat":
                buckets["feat"].append(item)
            elif ctype == "perf":
                buckets["perf"].append(item)
            elif ctype == "fix":
                buckets["fix"].append(item)
            else:
                buckets["other"].append(item)
        else:
            cleaned = subject.strip().rstrip("。.")
            if not cleaned or NOISE_DESC_RE.search(cleaned):
                continue
            item = f"- {cleaned}"
            if item not in seen:
                seen.add(item)
                buckets["other"].append(item)

    sections: list[str] = []
    section_defs = [
        ("feat", "### 新增功能"),
        ("perf", "### 性能优化"),
        ("fix", "### 问题修复"),
        ("other", "### 其他改进"),
    ]
    for key, heading in section_defs:
        if buckets[key]:
            sections.append(heading + "\n" + "\n".join(buckets[key]))

    if not sections:
        sections.append("### 更新内容\n- 常规维护与稳定性优化")

    return "\n\n".join(sections)


def build_footer(platform: str, tag: str, version: str) -> str:
    if platform == "macos":
        return (
            "---\n"
            f"> **macOS 安装指引**：下载 `anShot-{version}.dmg` 拖入「应用程序」，或直接在应用内点「检查更新」自动升级。  \n"
            "> 首次打开如遇未公证拦截，终端执行：`xattr -dr com.apple.quarantine /Applications/anShot.app`"
        )
    if platform == "android":
        return (
            "---\n"
            "> **Android 安装指引**：下载附件 `anShot-Sync-Android.apk` 安装，或在已安装的 App 侧栏内直接检查更新覆盖升级。  \n"
            "> 固定最新直链已自动同步至 `android-latest` 标签。"
        )
    if platform == "server":
        return (
            "---\n"
            "> **同步服务端部署指引**：下载对应架构静态二进制 `anshot-sync-server-linux-amd64` / `arm64`，"
            f"或拉取 Docker 镜像 `ghcr.io/zzhang-al/anshot-sync-server:{tag}`（已同步更新 `:latest`）。"
        )
    return (
        "---\n"
        f"> **下载指引**：macOS 安装 `anShot-{version}.dmg`；Android 安装 `anShot-Sync-Android.apk`；"
        "Linux 服务端下载 `anshot-sync-server-linux-amd64` / `arm64`。  \n"
        "> macOS 首次打开如遇未公证拦截，终端执行：`xattr -dr com.apple.quarantine /Applications/anShot.app`"
    )


def build_release_body(
    repo_root: Path,
    tag: str,
    version: str,
    build_num: str,
    target_ref: str,
    prev_tag: str | None,
    platform: str = "all",
) -> str:
    manual_candidates: list[Path] = []
    if platform != "all":
        manual_candidates.append(repo_root / "docs" / "release" / f"release-notes-{platform}-{version}.md")
    else:
        manual_candidates.append(repo_root / "docs" / "release" / f"release-notes-{version}.md")

    for manual_notes in manual_candidates:
        if manual_notes.is_file():
            custom = manual_notes.read_text(encoding="utf-8").strip()
            if custom:
                return custom + "\n"

    notes_body = collect_categorized_notes(repo_root, tag, target_ref, prev_tag, platform)
    footer = build_footer(platform, tag, version)
    return f"{notes_body}\n\n{footer}\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="生成精炼的 GitHub Release 更新说明（支持分端独立发布）")
    parser.add_argument("--tag", required=True, help="当前发布标签，例如 macos-v1.1.4 / android-v1.1.4 / server-v1.1.4")
    parser.add_argument("--version", required=True, help="版本号，例如 1.1.4")
    parser.add_argument("--build", default="", help="构建号，例如 69")
    parser.add_argument(
        "--platform",
        choices=["all", "macos", "android", "server"],
        default="all",
        help="发布平台（默认 all；分端发布传入 macos / android / server）",
    )
    parser.add_argument("--target-ref", default="HEAD", help="目标提交或标签（默认 HEAD）")
    parser.add_argument("--prev-tag", default=None, help="显式指定上一版本标签（可选）")
    parser.add_argument("--out", default=None, help="输出文件路径（留空打印到 stdout）")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    body = build_release_body(
        repo_root=repo_root,
        tag=args.tag,
        version=args.version,
        build_num=args.build,
        target_ref=args.target_ref,
        prev_tag=args.prev_tag,
        platform=args.platform,
    )

    if args.out:
        out_path = Path(args.out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(body, encoding="utf-8")
    else:
        sys.stdout.write(body)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
