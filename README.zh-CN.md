<p align="center">
  <img width="104" src="assets/logo.svg" alt="MemLane">
</p>

<h1 align="center">MemLane</h1>

<p align="center">
  macOS 菜单栏内存管理工具。看清是哪些应用和脚本在占内存，给前台工作留出余量，并在编译、测试等重任务把系统拖卡前自动排队。
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-00654B?style=flat-square" alt="macOS 14+ Apple Silicon">
  <img src="https://img.shields.io/badge/Swift-Native%20SwiftUI-185FAD?style=flat-square" alt="Native Swift">
  <img src="https://img.shields.io/badge/Dependencies-Zero-3D6056?style=flat-square" alt="零第三方依赖">
  <img src="https://img.shields.io/badge/License-MIT-61786C?style=flat-square" alt="MIT License">
</p>

<p align="center">
  <a href="README.md">English</a> | <strong>简体中文</strong>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/screenshots/hero-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/screenshots/hero-light.png">
    <img width="840" src="assets/screenshots/hero-light.png" alt="MemLane 主面板与排队视图总览">
  </picture>
</p>

## 为什么做 MemLane

macOS 自带的「活动监视器」只列出一长串原始进程，既看不出哪些可以放心关掉，也不会帮你的日常应用留出内存余量。一旦同时跑几个编译、测试套件或无头浏览器，整台机器很快就会掉进 Swap 卡顿。

- **把内存占用说明白**：自动识别浏览器、无头浏览器（Playwright 等）、MCP 服务、虚拟机引擎、Python/Node 脚本和编译测试任务，按组归类显示。顶部用**系统、已固定、任务、剩余空间**四段进度条直观展示真实占用，哪些能安全清理一目了然。
- **按场景设定内存上限**：内置三种模式，也可以用滑块在 45% 到 98% 之间微调。接近上限时主动限制新任务并发，优先保证打字和切换窗口不卡顿。
- **给重任务自动排队，必要时可逆暂停**：通过 `memlane run` 或 AI 编程工具的 Hook，让吃内存的命令按预算排队执行。对于绕过队列直接跑起来的后台重进程，超线时会先用 `SIGSTOP` 暂停，等内存回落再自动恢复，既不直接杀进程，也不让前台卡死。
- **原生、轻量、纯本地**：使用 Swift 6 和 SwiftUI 原生开发，不套 Electron，不引入第三方依赖，全部逻辑在本机完成。常驻菜单栏只占 `74%` 或 `74% | 3` 一小段空间。

| 模式 | 默认内存上限 | 同时放行的排队任务 | 适合场景 |
| --- | :---: | :---: | --- |
| **专注共存** | `68%` | `1` | 写作、开会、多窗口顺滑切换 |
| **日常平衡**（默认） | `80%` | `2` | 日常开发，默认保留 20% 交互余量 |
| **离桌挂机** | `95%` | `3` | 离开电脑批量跑编译、测试或渲染 |

## 界面截图

| 进程分组与清理 | 任务排队与暂停恢复 |
| :---: | :---: |
| <img src="assets/screenshots/panel-processes.png" alt="MemLane 进程分组与清理面板"> | <img src="assets/screenshots/panel-queues.png" alt="MemLane 任务排队与暂停恢复面板"> |

<p align="center">
  <img width="560" src="assets/screenshots/menubar-compact.png" alt="MemLane 菜单栏三种状态：正常、排队中、红线告警">
</p>

## 构建与安装

环境要求：**macOS 14.0+**（Apple Silicon）和 **Swift 6+ / Xcode Command Line Tools**。

```sh
git clone https://github.com/KasparChen/memlane.git
cd memlane
./scripts/build-app.sh --install-app
open /Applications/MemLane.app
```

- **开机自启（可选）**：构建时加上 `--install-launch-agent`，会在 `~/Library/LaunchAgents/` 写入自启配置 `com.kasparchen.memlane.plist`。
- **签名与命令行**：构建脚本会对 `/Applications/MemLane.app` 做本地 ad-hoc 签名，并把 `memlane` 命令软链到 `~/.local/bin/memlane`（请确保 `~/.local/bin` 已加入 `PATH`）。

### 30 秒上手

1. 点击菜单栏里的内存百分比，按当下需要选择 **专注共存**、**日常平衡** 或 **离桌挂机**。
2. 给正在用的主力工具（如 IDE、主浏览器）点亮图钉图标，固定保护起来。
3. 在终端试两条命令，确认 CLI 与排队正常工作：

```sh
memlane status
memlane run --label swift-build -- swift build -c release
```

### 完整卸载

```sh
memlane recover 2>/dev/null || true
osascript -e 'tell application "MemLane" to quit' 2>/dev/null || true
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.kasparchen.memlane.plist" 2>/dev/null || true
rm -rf /Applications/MemLane.app "$HOME/.local/bin/memlane" "$HOME/Library/LaunchAgents/com.kasparchen.memlane.plist"
# 如需一并清除本地配置与历史状态，再执行下面这行
rm -rf "$HOME/.config/memlane" "$HOME/.local/state/memlane"
```

## 安全与隐私

管理本机进程最重要的是绝不误伤正常软件，也不留后遗症。MemLane 遵循四条底线：

1. **核心进程与正在用的窗口默认受保护**：macOS 系统服务、当前前台窗口、已 Pin 固定的应用、交互式 Shell 和正在运行的前台终端任务，都不会被暂停或放进清理范围；浏览器和桌面应用的渲染进程默认不勾选。如果有其他常驻后台程序（比如 VPN 或备份服务）希望永久保护，可以在 `~/.config/memlane/config.json` 中加入 `protectedProcessNames`。
2. **暂停前先记账，崩溃也能安全恢复**：每次发送 `SIGSTOP` 暂停进程之前，MemLane 会先把目标进程的身份信息（PID、启动时间和本次开机标识）写入本地恢复日志 `~/.local/state/memlane/suspended.json`。正常退出或重新启动 App 时会自动唤醒这些进程；即使程序意外崩溃，在终端执行 `memlane recover` 也会先核对进程身份再发 `SIGCONT`，不会误发信号给已被系统复用的旧 PID。
3. **纯本地运行，本机通信严格鉴权**：零联网、零遥测、零第三方依赖。CLI 和 Hook 通过本地 Unix Socket（`~/.local/state/memlane/memlane.sock`）与 App 通信，文件权限锁定为 `0600`，且每次连接都通过 `getpeereid()` 校验，只允许当前用户自己的进程接入。
4. **不改系统文件，卸载无残留**：无需 root 权限，不安装任何内核扩展。所有本地读写路径与说明见 [PRIVACY_POLICY.md](PRIVACY_POLICY.md)。

## 命令行与 Agent 接入

```sh
memlane status [--json]
memlane processes [--top 15]
memlane run [--label <名称>] [--est-mb <MB>] [--no-queue] -- <命令...>
memlane queue [list | promote <jobId> | cancel <jobId>]
memlane recover
```

- **接入 Claude Code / Codex（可选）**：把 [`hooks/claude-heavy-cmd-gate.py`](hooks/claude-heavy-cmd-gate.py) 配置为 `PreToolUse` Hook 后，Agent 执行大型测试、编译或无头浏览器任务时会自动转为 `memlane run` 排队，日常的 `git status`、`ls` 等短命令完全不受影响。如果 `MemLane.app` 未启动，或者当前命令已经由 MemLane 接管运行，脚本会直接放行，不会卡住工作流。
- **配合 `herdr` 使用（可选）**：检测到本机运行着 `herdr` 时，MemLane 会自动关联显示各个 Agent 会话的标题，并支持把空闲的 Claude 会话休眠以释放内存，需要时再一键唤醒。不装 `herdr` 也能完整使用其余全部功能。
- **详细文档**：
  - [docs/cli-and-hooks.md](docs/cli-and-hooks.md)：全部 CLI 参数、环境变量、`config.json` 配置项、Hook 接入步骤与 `herdr` 说明。
  - [docs/architecture.md](docs/architecture.md)：内核内存采样口径（`libproc` / `host_statistics64`）、四段计算逻辑、进程树安全过滤、Broker 协议与恢复日志机制。

## 常见问题

<details>
<summary><strong>为什么 MemLane 显示的百分比和「活动监视器」略有差异？</strong></summary>

MemLane 通过 `host_statistics64` 统计活跃内存、联动内存和压缩内存之和（`active + wired + compressed`），不把 macOS 利用空闲内存做的可回收文件缓存算作负担，因此数字更贴近系统实际会不会卡顿。具体算法见 [docs/architecture.md](docs/architecture.md)。

</details>

<details>
<summary><strong>如果 App 突然崩溃，被暂停的进程会一直卡死吗？</strong></summary>

不会。发出暂停信号之前，所有目标进程的信息已经写入 `~/.local/state/memlane/suspended.json`。重新打开 `MemLane.app`，或在终端运行 `memlane recover`，都会在核对启动时间戳和开机标识后自动发送 `SIGCONT` 恢复这些进程。

</details>

<details>
<summary><strong>没装 <code>herdr</code> 可以单独用吗？</strong></summary>

可以。内存监控、进程解释与清理、`memlane run` 队列、Agent Hook 以及后台重进程可逆暂停都是独立运行的，不依赖 `herdr` 或其他工具。

</details>

<details>
<summary><strong>怎么把自己的常驻后台程序加进白名单？</strong></summary>

先退出 MemLane，在 `~/.config/memlane/config.json` 中加上 `"protectedProcessNames": ["example-vpn", "example-backup"]`（按完整进程名匹配，不区分大小写），然后重新启动即可。完整配置格式见 [docs/cli-and-hooks.md](docs/cli-and-hooks.md)。

</details>

## 参与贡献与许可

- **本地验证**：运行 `swift test` 或 `./scripts/verify-e2e.sh`。
- **参与贡献**：见 [CONTRIBUTING.md](CONTRIBUTING.md)。
- **开源协议**：[MIT](LICENSE)。
