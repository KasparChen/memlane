<p align="center">
  <img width="104" src="assets/logo.svg" alt="MemLane">
</p>

<h1 align="center">MemLane</h1>

<p align="center">
  A native macOS menu bar app that explains what is eating your RAM, protects foreground headroom, and queues heavy commands before they thrash swap.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-00654B?style=flat-square" alt="macOS 14+ Apple Silicon">
  <img src="https://img.shields.io/badge/Swift-Native%20SwiftUI-185FAD?style=flat-square" alt="Native Swift">
  <img src="https://img.shields.io/badge/Dependencies-Zero-3D6056?style=flat-square" alt="Zero Dependencies">
  <img src="https://img.shields.io/badge/License-MIT-61786C?style=flat-square" alt="MIT License">
</p>

<p align="center">
  <strong>English</strong> | <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/screenshots/hero-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/screenshots/hero-light.png">
    <img width="840" src="assets/screenshots/hero-light.png" alt="MemLane overview showing process cleanup and dual-layer task queues">
  </picture>
</p>

## Why MemLane

Activity Monitor dumps raw process tables without telling you what is safe to close, does nothing to reserve headroom for your active apps, and lets parallel builds or test suites hammer your Mac into swap thrashing.

- **Plain-language process breakdown**: Translates opaque process trees (browsers, headless Playwright, MCP servers, Docker/VM engines, Python/Node scripts, build tools) into readable groups with a four-segment physical memory rail (**System / Pinned / Tasks / Headroom**).
- **Headroom modes, not passive numbers**: Switch between **Focus** (68% ceiling), **Balanced** (80%, reserving 20% for smooth typing and window switching), and **Away** (95% batch mode), or fine-tune from 45% to 98%.
- **Dual-layer task queueing**: Queue heavy local commands up front through `memlane run` or an AI coding agent `PreToolUse` hook; when unmanaged background jobs spike past your ceiling, pause them reversibly with `SIGSTOP/SIGCONT` instead of letting the system freeze.
- **Native Swift, zero bloat**: Built purely in Swift 6 and SwiftUI (not Electron), with zero third-party dependencies, a compact menu bar readout (`74%` or `74% | 3`), and 100% local execution.

| Mode | Default Ceiling | Broker Concurrency | Best For |
| --- | :---: | :---: | --- |
| **Focus** | `68%` | `1` | Writing, calls, and lag-free multitasking |
| **Balanced** *(default)* | `80%` | `2` | Daily development with a 20% headroom floor |
| **Away** | `95%` | `3` | Unattended batch builds, tests, or renders |

## Screenshots

| Processes & Cleanup | Queues & Recovery |
| :---: | :---: |
| <img src="assets/screenshots/panel-processes.png" alt="MemLane process breakdown and cleanup panel"> | <img src="assets/screenshots/panel-queues.png" alt="MemLane Broker queue and OS suspended jobs panel"> |

<p align="center">
  <img width="560" src="assets/screenshots/menubar-compact.png" alt="MemLane compact menu bar states: normal, queued, and redline alert">
</p>

> The menu bar popover UI is currently in Simplified Chinese; the CLI, configuration, and documentation are available in both English and Chinese.

## Build & Install

Requires **macOS 14.0+** (Apple Silicon) and **Swift 6+ / Xcode Command Line Tools**.

```sh
git clone https://github.com/KasparChen/memlane.git
cd memlane
./scripts/build-app.sh --install-app
open /Applications/MemLane.app
```

- **Start at login (optional)**: pass `--install-launch-agent` to write `~/Library/LaunchAgents/com.kasparchen.memlane.plist`.
- **Signing & CLI**: the build script ad-hoc signs `/Applications/MemLane.app` and symlinks the `memlane` CLI to `~/.local/bin/memlane` (ensure `~/.local/bin` is in your `PATH`).

### 30-second quick start

1. Click the percentage in the top menu bar and pick your headroom mode (**Focus**, **Balanced**, or **Away**).
2. Click the pin icon next to workspaces you never want touched (your IDE, main browser, or active tools).
3. Test the CLI or queue a heavy build:

```sh
memlane status
memlane run --label swift-build -- swift build -c release
```

### Clean uninstall

```sh
memlane recover 2>/dev/null || true
osascript -e 'tell application "MemLane" to quit' 2>/dev/null || true
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.kasparchen.memlane.plist" 2>/dev/null || true
rm -rf /Applications/MemLane.app "$HOME/.local/bin/memlane" "$HOME/Library/LaunchAgents/com.kasparchen.memlane.plist"
# Optional: remove local config and state
rm -rf "$HOME/.config/memlane" "$HOME/.local/state/memlane"
```

## Safety & Privacy

MemLane is designed around four hard boundaries so memory governance never becomes a footgun:

1. **Protected by default**: Core macOS daemons, your current frontmost window, pinned apps, interactive shells, and active foreground terminal groups are never suspended or selected for cleanup. Browser/app renderers are unchecked by default. Add extra resident daemons under `protectedProcessNames` in `~/.config/memlane/config.json`.
2. **Crash-safe WAL recovery**: Before sending `SIGSTOP`, MemLane atomically writes every target's `(bootUUID, pid, startTimeSec, startTimeUsec)` to `~/.local/state/memlane/suspended.json`. Launching or quitting the app, or running `memlane recover`, verifies identities and sends `SIGCONT` automatically without ever signaling a recycled PID.
3. **100% local & same-UID socket auth**: Zero network calls, zero telemetry, zero external packages. The Broker listens on `~/.local/state/memlane/memlane.sock` (`0600`) and verifies every peer via `getpeereid()`.
4. **Zero system residue**: No kernel extensions, no root privileges, and no system file edits. See [PRIVACY_POLICY.md](PRIVACY_POLICY.md) for the exact files read and written.

## CLI & Agent Hooks

```sh
memlane status [--json]
memlane processes [--top 15]
memlane run [--label <name>] [--est-mb <MB>] [--no-queue] -- <command...>
memlane queue [list | promote <jobId> | cancel <jobId>]
memlane recover
```

- **Claude Code / Codex `PreToolUse` Hook**: Register [`hooks/claude-heavy-cmd-gate.py`](hooks/claude-heavy-cmd-gate.py) to transparently route heavy test suites, builds, and headless browsers into `memlane run`, passing through with zero blocking whenever `MemLane.app` is closed or a lease is already active.
- **Optional `herdr` enhancement**: Automatically displays live Agent session titles and supports lossless idle-session hibernation when `herdr` is installed; standalone without it.
- **Deep dives**:
  - [docs/cli-and-hooks.md](docs/cli-and-hooks.md): full CLI flags, environment variables, `config.json`, hook setup, and `herdr` integration.
  - [docs/architecture.md](docs/architecture.md): kernel telemetry (`libproc` / `host_statistics64`), four-segment math, process-graph filtering, Broker protocol, and WAL state machine.

## FAQ

<details>
<summary><strong>Why does MemLane's percentage differ from Activity Monitor?</strong></summary>

MemLane computes physical working-set usage as `active + wired + compressed` via `host_statistics64`, excluding reclaimable inactive file cache so the bar reflects real contention rather than macOS caching files in spare RAM. Details are in [docs/architecture.md](docs/architecture.md).

</details>

<details>
<summary><strong>What happens to paused processes if MemLane crashes or quits?</strong></summary>

Every `SIGSTOP` is journaled first in `~/.local/state/memlane/suspended.json`. Clean exit recovers them immediately; after an unexpected crash, relaunching `MemLane.app` or running `memlane recover` resumes every surviving process after verifying its kernel start timestamp and boot UUID.

</details>

<details>
<summary><strong>Can I use MemLane without <code>herdr</code>?</strong></summary>

Yes. Memory telemetry, four-segment visualization, process explanation and cleanup, Broker CLI/hook queueing, and OS-level `SIGSTOP/SIGCONT` supervision all work standalone with no extra tools installed.

</details>

<details>
<summary><strong>How do I permanently protect extra background daemons (VPN, backup, etc.)?</strong></summary>

Quit MemLane, add `"protectedProcessNames": ["example-vpn", "example-backup"]` to `~/.config/memlane/config.json` (matching full process names, case-insensitive), and relaunch. See [docs/cli-and-hooks.md](docs/cli-and-hooks.md) for the full schema.

</details>

## Contributing & License

- **Verify locally**: run `swift test` or `./scripts/verify-e2e.sh`.
- **Contributing**: see [CONTRIBUTING.md](CONTRIBUTING.md).
- **License**: [MIT](LICENSE).
