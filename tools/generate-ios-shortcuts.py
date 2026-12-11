#!/usr/bin/env python3
"""
生成并签名 anShot 通用 iOS 快捷指令模板（`sync-server/web/shortcuts/anShot-Sync.shortcut`）。

单一真相源位于 `Packages/AnShotUI/Sources/AnShotUI/IOSShortcutGenerator.swift`：
本脚本仅作为轻量命令入口调用 Swift 生成器，彻底消除 Python 与 Swift 双语重复维护工作流 plist。
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    pkg_dir = repo_root / "Packages" / "AnShotUI"
    out_dir = repo_root / "sync-server" / "web" / "shortcuts"
    cmd = [
        "swift",
        "run",
        "--package-path",
        str(pkg_dir),
        "anShotShortcutGenerator",
        "--out",
        str(out_dir),
    ]
    return subprocess.run(cmd, check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
