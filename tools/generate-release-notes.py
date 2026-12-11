#!/usr/bin/env python3
"""
根据统一发版标签（`v*`）自动生成精炼可读的 GitHub Release 中文更新说明。

设计原则：
1. 优先采用仓库中显式维护的手工说明文档 `docs/release/release-notes-<version>.md`；
2. 否则自动查找上一 `v*` 标签并整理非合并提交为「新增功能 / 性能优化 / 问题修复 / 其他改进」；
3. 过滤纯发版号递增、单测调整、纯 CI 配置等对终端用户无感知的噪音提交；
4. 正文去除冗长套话与哈希代码块（校验由随附 `SHA256SUMS` 资产文件自动完成）。
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

COMMIT_RE = re.compile(r"^(?P<type>[a-zA-Z]+)(?:\((?P<scope>[^)]+)\))?!?:\s*(?P<desc>.+)$")
NOISE_DESC_RE = re.compile(r"(升级(?:应用|macOS|Android|服务端)?版本|bump\s+version|release\s+v?\d)", re.IGNORECASE)

PLATFORM_SCOPES: dict[str, set[str]] = {
    "macOS": {"app", "anshotui", "anshotcapture", "anshotcore", "anshotautomation", "macos"},
    "Android": {"android", "mobile"},
    "服务端": {"sync-server", "server"},
}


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


def resolve_previous_tag(repo_root: Path, current_tag: str, target_ref: str) -> str | None:
    tags_raw = run_git(["tag", "--merged", target_ref, "--sort=-v:refname", "v*"], repo_root)
    for tag in tags_raw.splitlines():
        candidate = tag.strip()
        if candidate and candidate != current_tag:
            return candidate
    return None


def platform_badge(scope: str) -> str:
    if not scope:
        return ""
    parts = [p.strip().lower() for p in scope.split(",") if p.strip()]
    tags = [label for label, scopes in PLATFORM_SCOPES.items() if any(p in scopes for p in parts)]
    return f"[{' / '.join(tags)}] " if tags else ""


def is_noise_commit(commit_type: str, scope: str, desc: str) -> bool:
    if commit_type.lower() in {"test", "style"}:
        return True
    if NOISE_DESC_RE.search(desc):
        return True
    scopes = [s.strip().lower() for s in scope.split(",") if s.strip()]
    return bool(scopes) and all(s in {"ci", "project", "build", "deps"} for s in scopes)


def collect_categorized_notes(
    repo_root: Path,
    current_tag: str,
    target_ref: str,
    prev_tag: str | None,
) -> str:
    effective_prev = prev_tag or resolve_previous_tag(repo_root, current_tag, target_ref)
    rev_range = f"{effective_prev}..{target_ref}" if effective_prev else target_ref
    log_args = ["log", "--no-merges", "--pretty=format:%s"]
    if not effective_prev:
        log_args.extend(["-n", "20"])
    log_args.append(rev_range)

    raw_subjects = run_git(log_args, repo_root)
    subjects = [line.strip() for line in raw_subjects.splitlines() if line.strip()]

    buckets: dict[str, list[str]] = {"feat": [], "perf": [], "fix": [], "other": []}
    seen: set[str] = set()

    for subject in subjects:
        match = COMMIT_RE.match(subject)
        if match:
            ctype = match.group("type").lower()
            scope = (match.group("scope") or "").strip()
            desc = match.group("desc").strip().rstrip("。.")
            if is_noise_commit(ctype, scope, desc):
                continue
            item = f"- {platform_badge(scope)}{desc}"
            if item in seen:
                continue
            seen.add(item)
            buckets[ctype if ctype in {"feat", "perf", "fix"} else "other"].append(item)
        else:
            cleaned = subject.strip().rstrip("。.")
            if not cleaned or NOISE_DESC_RE.search(cleaned):
                continue
            item = f"- {cleaned}"
            if item not in seen:
                seen.add(item)
                buckets["other"].append(item)

    sections = [
        heading + "\n" + "\n".join(buckets[key])
        for key, heading in (
            ("feat", "### 新增功能"),
            ("perf", "### 性能优化"),
            ("fix", "### 问题修复"),
            ("other", "### 其他改进"),
        )
        if buckets[key]
    ]
    if not sections:
        sections.append("### 更新内容\n- 常规维护与稳定性优化")
    return "\n\n".join(sections)


def build_release_body(
    repo_root: Path,
    tag: str,
    version: str,
    target_ref: str,
    prev_tag: str | None,
) -> str:
    manual_notes = repo_root / "docs" / "release" / f"release-notes-{version}.md"
    if manual_notes.is_file():
        custom = manual_notes.read_text(encoding="utf-8").strip()
        if custom:
            return custom + "\n"

    notes_body = collect_categorized_notes(repo_root, tag, target_ref, prev_tag)
    footer = (
        "---\n"
        f"> **下载指引**：macOS 安装 `anShot-{version}.dmg`；Android 安装 `anShot-Sync-Android.apk`；"
        "Linux 服务端下载 `anshot-sync-server-linux-amd64` / `arm64`。  \n"
        "> macOS 首次打开如遇未公证拦截，终端执行：`xattr -dr com.apple.quarantine /Applications/anShot.app`"
    )
    return f"{notes_body}\n\n{footer}\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="生成精炼的 GitHub Release 更新说明")
    parser.add_argument("--tag", required=True, help="当前发布标签，例如 v1.1.8")
    parser.add_argument("--version", required=True, help="版本号，例如 1.1.8")
    parser.add_argument("--target-ref", default="HEAD", help="目标提交或标签（默认 HEAD）")
    parser.add_argument("--prev-tag", default=None, help="显式指定上一版本标签（可选）")
    parser.add_argument("--out", default=None, help="输出文件路径（留空打印到 stdout）")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    body = build_release_body(
        repo_root=repo_root,
        tag=args.tag,
        version=args.version,
        target_ref=args.target_ref,
        prev_tag=args.prev_tag,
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
