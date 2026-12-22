# Architecture & Safety Design

MemLane is structured as three zero-dependency Swift 6 targets (`MemLaneCore`, `MemLaneApp`, `MemLaneCLI`) targeting macOS 14+ on Apple Silicon.

```text
┌─────────────────────────────────────────────────────────────────────────┐
│                             MemLaneApp (Menu Bar)                       │
│  SwiftUI Panel  ◀──▶  MemLaneCoordinator (2s cycle + flock single-inst) │
└───────────────┬──────────────────────┬───────────────────────┬──────────┘
                │                      │                       │
                ▼                      ▼                       ▼
     ┌────────────────────┐ ┌────────────────────┐ ┌────────────────────┐
     │ Telemetry & Rules  │ │  BrokerServer      │ │ OSSupervisorQueue  │
     │ - host_statistics64│ │  (Unix Socket 0600 │ │ - ProcessGraph     │
     │ - proc_pid_rusage  │ │   + getpeereid)    │ │ - SIGSTOP/SIGCONT  │
     │ - ProcessRuleBook  │ │  ◀── memlane run   │ │ - RecoveryJournal  │
     └────────────────────┘ └────────────────────┘ └────────────────────┘
                                    ▲                         │
                                    │                         ▼
                         PreToolUse Hook / CLI     ~/.local/state/memlane/
                                                     suspended.json (WAL)
```

## 1. Kernel Telemetry & Four-Segment Breakdown

`MacMemorySampler` (`Sources/MemLaneCore/Telemetry/MacMemorySampler.swift`) reads live kernel counters directly with no shelling out to `vm_stat` or `top`:

- **Physical usage**: `host_statistics64(..., HOST_VM_INFO64, ...)` computes `effectiveUsedBytes = min(total, active + wired + compressed)`. Inactive and purgeable file-cache pages are excluded from the headline percentage so the gauge reflects true working-set pressure rather than harmless macOS disk cache.
- **Swap & SSD headroom**: `sysctlbyname("vm.swapusage")` and `statfs("/System/Volumes/Data")` track swap saturation and APFS free space.
- **Memory pressure**: `DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical])` receives kernel pressure transitions, with `kern.memorystatus_vm_pressure_level` as a one-shot fallback for CLI invocations.
- **Per-process footprint**: `ProcessSampler` uses `libproc` (`proc_pid_rusage` physical footprint `ri_phys_footprint`, `proc_pidinfo`, `KERN_PROCARGS2`) to attribute memory accurately to each process group.

The memory rail reconciles all four segments to 100% of physical RAM (`fixed + pinned + managed + reserve = totalPhysicalBytes`) by proportionally normalizing working-set groups against `effectiveUsedBytes`, while the process list shows each group's raw physical footprint.

## 2. Process Interpretation & Protection Boundaries

`ProcessRuleBook` and `ProcessInterpreter` build a `ProcessGraph` (PID / PPID / PGID / SID) to group related trees and classify them:

- **Fixed (untouchable)**: `pid <= 1`, core macOS daemons (`kernel_task`, `launchd`, `WindowServer`, `loginwindow`, `securityd`, `tccd`, `coreaudiod`, `bluetoothd`, etc.), `MemLaneApp`, `herdr-daemon`, and any user-defined entries in `config.json` (`protectedProcessNames`, case-insensitive exact process name match).
- **Protected at action time**: Even outside the fixed list, MemLane refuses to freeze, close, or bulk-clean:
  - Pinned groups (`pins.json`)
  - The current frontmost application (`NSWorkspace.shared.frontmostApplication`)
  - Interactive shells (`zsh`, `bash`, `fish`, `sh`), `herdr`, and terminal foreground process groups (`tpgid == pgid`)
  - Active `working` AI Agent foreground processes
  - Browser / Electron renderer processes are excluded from default cleanup selection (`defaultSelectedForCleanup = false`).
- **Preview redaction**: Command-line previews are redacted for sensitive token/credential patterns before truncation or UI display.

## 3. Dual-Layer Scheduling

### Layer 1: Proactive Broker Queue (`BrokerServer` / `BrokerClient`)

- Listens on `~/.local/state/memlane/memlane.sock` (`chmod 0600`).
- Verifies every peer via `getpeereid(fd, &uid, &gid)` and rejects any connection where `uid != geteuid()`.
- Speaks framed NDJSON (`acquire`, `release`, `heartbeat`, `status`, `promote`, `cancel`, `recover`, `ping`).
- Enforces mode concurrency (`Focus = 1`, `Balanced = 2`, `Away = 3`, dropped to `1` while above ceiling) and checks each job's estimated memory footprint (explicit `--est-mb` or historical peak from `job_profiles.json`) against `availableTaskBudgetBytes`.
- Runs a 1-second dead-holder reaper checking each holder's `(pid, startTimeSec, startTimeUsec, bootUUID)` so crashed CLI callers release their slots automatically.

### Layer 2: Reactive OS Supervisor Queue (`OSSupervisorQueue`)

- Handles unmanaged heavy processes that bypass the Broker.
- Requires two consecutive high-water ticks before suspending, always preserves at least `minRunningManagedSlots` (default `1`) active managed group to prevent starvation, and rotates after `maxOSFreezeSeconds` (default `120s`) to prevent deadlock.
- Resumes paused groups once usage stays below `ceiling - hysteresisDropPercent` for `hysteresisStableSeconds` (default `5%` drop for `5s`), or immediately on user request.

## 4. Redline Hard Brake (`PolicyEngine`)

New Broker grants halt and the menu bar switches to a redline alert when any hard threshold is crossed:

- Kernel memory pressure reaches `.critical`
- `/System/Volumes/Data` free space drops below `diskRedlineGB` (default `15 GB`)
- Swap usage simultaneously exceeds 85% of physical RAM and reaches `swapRedlinePercent` (default `92%`)

## 5. Crash-Safe WAL Recovery (`RecoveryJournal`)

Before sending `SIGSTOP` to any PID, MemLane executes a strict three-phase commit against `~/.local/state/memlane/suspended.json`:

1. **Write `pendingStop` atomically** to disk with each target's full `ProcessIdentity` (`bootUUID`, `pid`, `startTimeSec`, `startTimeUsec`).
2. **Verify identity & send `SIGSTOP`** per PID; PIDs whose `(bootUUID, startTimeSec, startTimeUsec)` no longer match are skipped so recycled PIDs are never signaled.
3. **Commit `stopped`** with only the PIDs actually stopped (or roll back the entry if none were stopped).

Recovery runs automatically on app startup, clean app exit (`SIGINT`/`SIGTERM`/Quit menu), and on-demand via `memlane recover`. If a process exited or the machine rebooted (`kern.bootsessionuuid` changed), stale entries are safely discarded without sending signals.

## 6. Resident Memory Discipline

To keep MemLane itself lightweight while staying in the menu bar all day:

- `Info.plist` and the optional LaunchAgent set `MallocMaxMagazines=1`, `MallocNanoZone=0`, `MallocSpaceEfficient=1` for `MemLaneApp` only (cleared from `LSEnvironment` on launch so child commands never inherit them).
- `PanelHost` drops the SwiftUI observation graph whenever the popover is closed.
- When the panel is hidden and resident footprint exceeds 31 MiB, `MemLaneCoordinator` invokes `malloc_zone_pressure_relief(nil, 0)`.
