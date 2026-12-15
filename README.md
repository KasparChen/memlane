# MemLane

原生 macOS（Apple Silicon / macOS 14+）顶部菜单栏内存治理、进程人话解释与双层工程排队调度工具。

## 核心能力

- **真实物理足迹与四段式内存条**：基于 macOS 内核 `libproc` (`proc_pid_rusage`)、`host_statistics64`、`vm.swapusage`、`DispatchSource` 内存压力源与 `/System/Volumes/Data` 剩余空间，以 `[系统常驻 | Pin 固定 | 受管任务 | 交互余量]` 闭合展示，杜绝单一百分比失真。
- **三档使用姿态与上限滑块**：专注共存（68%）、日常平衡（80%，保底 20% 交互余量）、离桌挂机（95% 红线兜底），支持 45%–98% 滑块实时微调。
- **进程人话解释与 `herdr` 会话绑定**：精确区分协作客户端主聊天与后台云文档页、Zen 浏览器、无头 Playwright、MCP 服务器、Python/Node 脚本及构建工具；自动关联 `herdr` 活跃 Agent 会话标题、状态、上下文占比与子树总内存。
- **双层工程排队**：
  1. **事前 Broker 队列**：通过 `~/.local/state/memlane/memlane.sock`（`0600` + `getpeereid` 同 UID 鉴权）接管 `memlane run -- <cmd>` 与 Claude Code / Codex `PreToolUse` Hook，按并发槽位、水位与历史峰值排队放行，支持插队与取消。
  2. **事中 OS 调度队列**：针对游离高内存未 Pin 进程，基于 PID/PPID/PGID/SID 进程图安全过滤（排除系统/Pin/前景/shell/herdr/working Agent），逐 PID 校验 `(bootUUID, startSec, startUsec)` 发 `SIGSTOP / SIGCONT`，配最小运行席位与轮转防死锁。
- **崩溃安全（WAL）**：暂停意图先原子落盘 `~/.local/state/memlane/suspended.json` 再发信号；App 启动/退出及 `memlane recover` 均可自动核验并恢复所有遗留暂停进程。
- **空闲 Agent 会话休眠**：对具备可恢复 `session_id` 的空闲 `herdr` Claude 会话保存记录并支持一键 `--resume`。

## 构建与安装

```bash
./scripts/build-app.sh --install-app
open /Applications/MemLane.app
```

可选开机自启：

```bash
./scripts/build-app.sh --install-app --install-launch-agent
```

## CLI 用法

```bash
memlane status [--json]
memlane processes --top 15
memlane run --label pytest -- pytest -q
memlane queue [list | promote <jobId> | cancel <jobId>]
memlane recover
```

## 接入 Claude Code / Codex PreToolUse Hook（可选）

将 `hooks/claude-heavy-cmd-gate.py` 注册到 `PreToolUse` 的 `Bash` 匹配项中即可对重型命令透明包装为 `memlane run`；未启动 `MemLane.app` 或已在租约内时自动零阻塞直通。
