#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_BASE="$(mktemp -d /tmp/memlane-e2e.XXXXXX)"
trap 'rm -rf "$TMP_BASE"' EXIT

echo "=== MemLane E2E Verification ==="
echo "Temp dir: $TMP_BASE"

echo ""
echo "[1/2] Testing PreToolUse Hook (claude-heavy-cmd-gate.py)..."
python3 - <<PY
import json, os, subprocess, tempfile, socket, pathlib

hook = "${ROOT_DIR}/hooks/claude-heavy-cmd-gate.py"
state_dir = pathlib.Path("${TMP_BASE}") / "state"
state_dir.mkdir(parents=True, exist_ok=True)
sock_path = state_dir / "memlane.sock"

# 建一个临时监听 socket 模拟 Broker 在线
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(str(sock_path))
srv.listen(5)

env = os.environ.copy()
env["MEMLANE_STATE_DIR"] = str(state_dir)
env.pop("MEMLANE_LEASE_ID", None)

def run_hook(cmd, extra_env=None):
    e = env.copy()
    if extra_env:
        e.update(extra_env)
    payload = {"tool_name": "Bash", "tool_input": {"command": cmd}}
    p = subprocess.run(["python3", hook], input=json.dumps(payload), text=True, capture_output=True, env=e)
    assert p.returncode == 0, p.stderr
    return p.stdout.strip()

# 日常短命令不拦截
assert run_hook("git status") == "", "short command should pass through"

# 重命令应自动改写为 memlane run（若本机已安装 memlane）
if os.path.exists(os.path.expanduser("~/.local/bin/memlane")):
    out = run_hook("pytest tests/ -q")
    assert out != "", "heavy command should be wrapped"
    obj = json.loads(out)
    wrapped = obj["hookSpecificOutput"]["updatedInput"]["command"]
    assert "memlane" in wrapped and "run --label py-test-batch" in wrapped, wrapped
    print("  Hook rewrite verified:", wrapped)

    # 嵌套租约不重复改写（防死锁）
    assert run_hook("pytest tests/ -q", {"MEMLANE_LEASE_ID": "lease-123"}) == "", "nested lease must pass through"
    print("  Nested lease pass-through verified.")

srv.close()
PY

echo ""
echo "[2/2] Running Swift full test suite (including live libproc, SIGSTOP/SIGCONT, WAL crash recovery & Broker socket stress)..."
cd "$ROOT_DIR"
swift test

echo ""
echo "=== E2E Verification Passed ==="
