# MemLane

原生 macOS（Apple Silicon / macOS 14+）顶部菜单栏内存治理、进程人话解释与双层工程排队调度工具。零第三方依赖，100% 本机运行（无联网、无遥测、Unix Socket 同 UID 鉴权）。

## 核心能力

- **真实物理足迹与四段式阶梯轨**：基于 macOS 内核 `libproc` (`proc_pid_rusage`)、`host_statistics64`、`vm.swapusage`、`DispatchSource` 内存压力源与 `/System/Volumes/Data` 剩余空间，以 `系统 / 已 Pin · 折算 / 任务 / 总余量` 四段闭合展示，配合圆弧仪表、紧凑菜单栏格式（`79%` / `79% | N`）及跟随本机 / 固定深色 / 固定浅色三态外观切换。
- **三档使用姿态与上限滑块**：专注共存（68%）、日常平衡（80%，保底 20% 交互余量）、离桌挂机（95% 红线兜底），支持 45%–98% 滑块实时微调。
- **进程人话解释、单行关闭与批量清理**：自动识别浏览器、桌面应用渲染进程、虚拟机引擎、无头 Playwright、MCP 服务器、Python/Node 脚本及构建工具；每一行支持 Pin 固定保护与原位二次确认关闭（自动排除系统常驻、已 Pin、前景窗口与终端 shell），同时提供「预览全部可清理项」勾选抽屉。
- **双层工程排队**：
  1. **事前 Broker 队列**：通过 `~/.local/state/memlane/memlane.sock`（`0600` + `getpeereid` 同 UID 鉴权）接管 `memlane run -- <cmd>` 与 Claude Code / Codex `PreToolUse` Hook，按并发槽位、水位与历史峰值排队放行，支持移到队首、一键取消排队与直接结束运行中任务。
  2. **事中 OS 调度队列**：针对游离高内存未 Pin 进程，基于 PID/PPID/PGID/SID 进程图安全过滤（排除系统/Pin/前景/shell/herdr/working Agent），逐 PID 校验 `(bootUUID, startSec, startUsec)` 发 `SIGSTOP / SIGCONT`，配最小运行席位与轮转防死锁，支持一键恢复或直接结束已暂停进程组。
- **崩溃安全（WAL）**：暂停意图先原子落盘 `~/.local/state/memlane/suspended.json` 再发信号；App 启动/退出及 `memlane recover` 均可自动核验并恢复所有遗留暂停进程。
- **可选 `herdr` 会话增强**：检测到 `herdr` 守护进程时自动关联活跃 Agent 会话标题、状态、上下文占比与子树总内存，并支持对带 `session_id` 的空闲 Claude 会话进行无损休眠、一键唤醒或移除休眠记录；未安装 `herdr` 时其余功能全部独立可用。

渲染进程默认不勾选清理。要额外保护常驻进程，请退出应用，在 `~/.config/memlane/config.json` 中加入 `"protectedProcessNames": ["example-vpn", "example-edr"]`，再启动应用。文件不存在时可新建包含该字段的 JSON 对象。按完整进程名匹配，忽略大小写。设置了 `MEMLANE_CONFIG_DIR` 时请编辑该目录中的配置。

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
memlane processes [--top 15]
memlane run [--label <名称>] [--est-mb <MB>] [--no-queue] -- <命令...>
memlane queue [list | promote <jobId> | cancel <jobId>]
memlane recover
```

## 接入 Claude Code / Codex PreToolUse Hook（可选）

将 `hooks/claude-heavy-cmd-gate.py` 注册到 `PreToolUse` 的 `Bash` 匹配项中即可对重型命令透明包装为 `memlane run`；未启动 `MemLane.app` 或已在租约内时自动零阻塞直通。

## 验证

```bash
./scripts/verify-e2e.sh
```

## License

MIT
