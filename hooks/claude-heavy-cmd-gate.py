#!/usr/bin/env python3
"""MemLane PreToolUse Hook for Claude Code / Codex / Codex.

作用：在 Agent 执行重型本地命令（测试套件、构建、无头浏览器/Playwright、批量脚本）前，
透明地将其改写为 `memlane run --label <short> -- sh -c <quoted_cmd>` 接入本机 Broker 队列。

安全与降级保证：
  1. 若已在 MemLane 租约内（环境变量 MEMLANE_LEASE_ID 非空），直接放行，杜绝嵌套死锁。
  2. 若命令已包含 `memlane `，直接放行。
  3. 若本机未安装 `memlane` 或 `~/.local/state/memlane/memlane.sock` 未监听，直接放行，零阻塞。
  4. 仅针对明确的离线重型命令生效，绝不拦截日常短命令（ls / git status / cat / rg 等）。
"""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import socket
import sys
from pathlib import Path

SHELL_TOOLS = {"Bash", "shell", "local_shell", "exec_command", "exec"}

# 仅匹配明确的高内存/高并发重型本地命令
HEAVY_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("playwright", re.compile(r"\b(?:playwright|puppeteer|chromium|chrome)\b.*(?:--headless|test|screenshot|capture|pdf)", re.I)),
    ("swift-build", re.compile(r"\b(?:swift\s+(?:build|test)|xcodebuild)\b")),
    ("js-build-test", re.compile(r"\b(?:pnpm|npm|yarn|bun)\s+(?:run\s+)?(?:build|test|e2e|typecheck|lint:all)\b|\b(?:vitest|jest|cypress|next\s+build|vite\s+build|tsc\b)")),
    ("py-test-batch", re.compile(r"\b(?:pytest|unittest|tox|nox)\b|\bpython3?\b.*\b(?:batch|capture|crawl|scrape|benchmark|eval|render)\b", re.I)),
    ("rust-go-build", re.compile(r"\b(?:cargo\s+(?:build|test|clippy)|go\s+test\s+\.\.\.)\b")),
    ("docker-build", re.compile(r"\b(?:docker|podman)\s+(?:build|buildx|compose\s+build)\b")),
    ("media-render", re.compile(r"\b(?:ffmpeg|remotion|blender)\b")),
]


def socket_is_alive() -> bool:
    state_dir = os.environ.get("MEMLANE_STATE_DIR")
    if state_dir:
        sock_path = Path(state_dir) / "memlane.sock"
    else:
        sock_path = Path.home() / ".local" / "state" / "memlane" / "memlane.sock"
    if not sock_path.exists():
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(0.25)
    try:
        s.connect(str(sock_path))
        return True
    except OSError:
        return False
    finally:
        s.close()


def find_memlane_cli() -> str | None:
    found = shutil.which("memlane")
    if found:
        return found
    candidate = Path.home() / ".local" / "bin" / "memlane"
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return str(candidate)
    return None


def detect_heavy_label(cmd: str) -> str | None:
    for label, pattern in HEAVY_PATTERNS:
        if pattern.search(cmd):
            return label
    return None


def main() -> None:
    # 1. 嵌套防死锁：已在租约中则直接放行
    if os.environ.get("MEMLANE_LEASE_ID"):
        sys.exit(0)

    try:
        payload = json.load(sys.stdin)
    except Exception:
        sys.exit(0)

    if payload.get("tool_name") not in SHELL_TOOLS:
        sys.exit(0)

    tool_input = payload.get("tool_input") or {}
    cmd = tool_input.get("command")
    if not isinstance(cmd, str) or not cmd.strip():
        sys.exit(0)

    # 2. 已经通过 memlane 运行的命令直接放行
    stripped = cmd.lstrip()
    if stripped.startswith("memlane ") or " memlane run " in f" {cmd} ":
        sys.exit(0)

    # 3. 命中重型命令特征才介入
    label = detect_heavy_label(cmd)
    if not label:
        sys.exit(0)

    # 4. 本机未安装 memlane 或守护进程未运行时静默降级直通
    cli_path = find_memlane_cli()
    if not cli_path or not socket_is_alive():
        sys.exit(0)

    wrapped = f"{shlex.quote(cli_path)} run --label {shlex.quote(label)} -- /bin/sh -c {shlex.quote(cmd)}"
    updated_input = dict(tool_input)
    updated_input["command"] = wrapped

    response = {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "updatedInput": updated_input,
        }
    }
    print(json.dumps(response, ensure_ascii=False))
    sys.exit(0)


if __name__ == "__main__":
    main()
