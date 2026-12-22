# MemLane Privacy Policy

MemLane runs entirely on your Mac. It makes no network connections, sends no analytics or telemetry, and has zero third-party package dependencies.

## What MemLane reads

To display physical memory usage and protect foreground responsiveness, MemLane queries local macOS kernel APIs on demand and during periodic polling:

- System memory, swap, memory pressure, and `/System/Volumes/Data` free-space counters (`host_statistics64`, `vm.swapusage`, `DispatchSourceMemoryPressure`, `statfs`).
- Running process metadata (PID, parent/group IDs, start timestamps, physical memory footprint, executable path, working directory, and arguments) via `libproc` and `sysctl`. Command-line previews are redacted before display and before any UI preview truncation.
- Active frontmost application PID via AppKit `NSWorkspace` so your active window is never suspended or selected for cleanup.
- Optional local session metadata if the `herdr` daemon is installed and running on your machine. If `herdr` is absent, MemLane skips it with no network fallback.

## What MemLane writes locally

MemLane stores configuration and crash-recovery state exclusively in user-owned local directories created with `0700` permissions:

- `~/.config/memlane/` (or `$MEMLANE_CONFIG_DIR`):
  - `config.json`: operating mode, ceiling percentage, scheduling thresholds, and optional `protectedProcessNames`.
  - `pins.json`: user-pinned apps and process groups.
- `~/.local/state/memlane/` (or `$MEMLANE_STATE_DIR`):
  - `memlane.sock`: local Unix domain socket (`0600`) for the CLI and PreToolUse hook. Every incoming peer connection is verified with `getpeereid()` so only processes running under your UID can connect.
  - `memlane.lock`: single-instance lock file (`0600`).
  - `suspended.json`: write-ahead log (WAL) of `SIGSTOP`-suspended process identities so MemLane can automatically send `SIGCONT` on launch, exit, or `memlane recover`.
  - `job_profiles.json`: historical peak memory footprint per command key to improve queue budgeting.
  - `hibernated.json`: minimal resume records for optional `herdr` idle sessions.

Nothing is uploaded, synced, or shared outside your machine.

## Data removal

Quit MemLane, run `memlane recover` if any processes were paused, and remove `~/.config/memlane` and `~/.local/state/memlane` to delete all local state.

Report privacy or security issues at [MemLane on GitHub](https://github.com/KasparChen/memlane/issues). Check any screenshots or logs for sensitive process names or paths before sharing them publicly.
