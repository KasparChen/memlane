# CLI, Configuration & Agent Hooks

## CLI Reference

Installing via `./scripts/build-app.sh --install-app` symlinks the `memlane` binary to `~/.local/bin/memlane`. Make sure `~/.local/bin` is on your `PATH`.

### `memlane status [--json]`

Shows current operating mode, memory usage percentage, effective ceiling, swap, SSD headroom, redline state, and Broker queue counts. Pass `--json` for machine-readable output.

```sh
memlane status
memlane status --json
```

### `memlane processes [--top <N>]`

Samples live processes via `libproc`, runs the rule interpreter, and prints the top `N` memory-consuming groups (default `15`) with safety badges and segment breakdown.

```sh
memlane processes --top 20
```

### `memlane run [options] -- <command...>`

Requests a memory-budgeted lease from the local MemLane Broker before launching `<command...>`. While running, tracks peak physical footprint and updates `job_profiles.json` on exit.

| Option | Description |
| --- | --- |
| `--label <name>` | Human-readable label shown in the queue panel. |
| `--est-mb <MB>` | Override estimated peak memory in MiB (otherwise uses historical peak for the command key). |
| `--no-queue` | Run directly without waiting in the Broker queue. |

Graceful degradation:
- If `MemLane.app` is not running (socket unavailable), `memlane run` passes through directly with zero blocking.
- If `MEMLANE_LEASE_ID` is already set in the environment (nested command), it passes through directly to avoid self-deadlock.
- Forwards `SIGINT` and `SIGTERM` to the entire child process tree.

```sh
memlane run --label swift-release --est-mb 2500 -- swift build -c release
memlane run -- pytest tests/ -q
```

### `memlane queue [list | promote <jobId> | cancel <jobId>]`

Inspects or manages the live Broker queue from the terminal:

```sh
memlane queue list
memlane queue promote <jobId>
memlane queue cancel <jobId>
```

### `memlane recover`

Verifies `~/.local/state/memlane/suspended.json` and sends `SIGCONT` to every verified paused process. Works whether `MemLane.app` is running (via Broker) or offline (direct WAL recovery).

```sh
memlane recover
```

---

## Configuration & Environment Variables

### Environment overrides

| Variable | Default | Purpose |
| --- | --- | --- |
| `MEMLANE_CONFIG_DIR` | `~/.config/memlane` | Directory for `config.json` and `pins.json`. |
| `MEMLANE_STATE_DIR` | `~/.local/state/memlane` | Directory for `memlane.sock`, `suspended.json`, `job_profiles.json`, `hibernated.json`. |
| `MEMLANE_LEASE_ID` | *(set automatically)* | Marks an active Broker lease; prevents nested hook re-wrapping. |

### `config.json` fields

Quit `MemLane.app` before editing `~/.config/memlane/config.json` manually, then relaunch.

```json
{
  "mode": "dailyBalanced",
  "protectedProcessNames": ["example-vpn", "example-backup-daemon"],
  "customCeilingPercent": null,
  "maxBrokerConcurrencyOverride": null,
  "autoOSSupervisorEnabled": true,
  "autoHibernateIdleSessionsEnabled": true,
  "idleHibernateMinutes": 15,
  "diskRedlineGB": 15.0,
  "swapRedlinePercent": 92.0,
  "hysteresisDropPercent": 5.0,
  "hysteresisStableSeconds": 5.0,
  "maxOSFreezeSeconds": 120.0,
  "minRunningManagedSlots": 1,
  "sampleIntervalSeconds": 2.0
}
```

- `mode`: `"focusCoexist"` (68%), `"dailyBalanced"` (80%), or `"awayUnleashed"` (95%).
- `protectedProcessNames`: Case-insensitive exact process names added to the untouchable set (never suspended, closed, or listed for cleanup). If the file does not exist yet, a minimal file containing only `{"protectedProcessNames": ["..."]}` is valid.

---

## Claude Code / Codex `PreToolUse` Hook

`hooks/claude-heavy-cmd-gate.py` transparently wraps heavy shell commands issued by AI coding agents into `memlane run`, preventing parallel builds, test suites, or headless browsers from exhausting RAM.

### Matched heavy command families

- Headless browsers: `playwright`, `puppeteer`, `chromium` / `chrome` with `--headless` / `test` / `screenshot` / `capture` / `pdf`
- Swift / Xcode: `swift build`, `swift test`, `xcodebuild`
- JS / TS toolchains: `pnpm`/`npm`/`yarn`/`bun` build/test/e2e/typecheck, `vitest`, `jest`, `cypress`, `next build`, `vite build`, `tsc`
- Python batches: `pytest`, `unittest`, `tox`, `nox`, and heavy `python` batch/eval/crawl/render jobs
- Rust / Go / Containers / Media: `cargo build`/`test`/`clippy`, `go test ./...`, `docker`/`podman build`, `ffmpeg`, `remotion`, `blender`

Short everyday commands (`git status`, `ls`, `rg`, `cat`, etc.) always pass through untouched. If `memlane` is not installed, `MemLane.app` is not running, or `MEMLANE_LEASE_ID` is already active, the hook exits `0` silently with zero overhead.

### Registering in Claude Code

Add to `~/.claude/settings.json` (replace `<path-to-memlane>` with your clone path):

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "python3 <path-to-memlane>/hooks/claude-heavy-cmd-gate.py"
          }
        ]
      }
    ]
  }
}
```

### Verifying the hook

Run the bundled end-to-end check:

```sh
./scripts/verify-e2e.sh
```

---

## Optional `herdr` Integration

If you run the local [`herdr`](https://github.com/KasparChen/herdr) session manager, MemLane automatically detects it and adds:

- Live Agent session titles, status (`working` / `idle`), and subtree memory attribution in the process list.
- Lossless hibernation for idle Claude sessions that expose a resumable `session_id`, with one-click wake or dismiss in the **Queues & Hibernation** tab.

When `herdr` is not installed, MemLane operates standalone with all telemetry, process controls, Broker queueing, and OS supervision fully functional.
