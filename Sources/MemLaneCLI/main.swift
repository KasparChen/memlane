import Darwin
import Foundation
import MemLaneCore

@main
struct MemLaneCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            printUsage()
            exit(0)
        }

        let rest = Array(args.dropFirst())
        switch subcommand {
        case "run":
            let code = await runCommand(args: rest)
            exit(code)
        case "status":
            let jsonOutput = rest.contains("--json")
            await statusCommand(jsonOutput: jsonOutput)
        case "queue":
            await queueCommand(args: rest)
        case "recover":
            await recoverCommand()
        case "processes":
            await processesCommand(args: rest)
        case "-h", "--help", "help":
            printUsage()
        default:
            fputs("memlane: 未知子命令 '\(subcommand)'\n", stderr)
            printUsage()
            exit(2)
        }
    }

    // MARK: - Subcommands

    static func runCommand(args: [String]) async -> Int32 {
        var label: String?
        var estimatedMB = 512
        var bypassQueue = false
        var commandArgs: [String] = []

        var i = 0
        while i < args.count {
            let token = args[i]
            if token == "--" {
                commandArgs = Array(args[(i + 1)...])
                break
            } else if token == "--label", i + 1 < args.count {
                label = args[i + 1]
                i += 2
            } else if token == "--est-mb", i + 1 < args.count {
                estimatedMB = max(64, Int(args[i + 1]) ?? 512)
                i += 2
            } else if token == "--no-queue" {
                bypassQueue = true
                i += 1
            } else {
                commandArgs = Array(args[i...])
                break
            }
        }

        guard !commandArgs.isEmpty else {
            fputs("用法: memlane run [--label <名称>] [--est-mb <MB>] -- <命令...>\n", stderr)
            return 2
        }

        let resolvedLabel = label ?? deriveLabel(from: commandArgs)
        let commandKey = deriveCommandKey(from: commandArgs)

        // 防止嵌套死锁：若已在 MemLane 租约内直接透传
        if let existingLease = ProcessInfo.processInfo.environment["MEMLANE_LEASE_ID"], !existingLease.isEmpty {
            return executeChildProcess(commandArgs: commandArgs, leaseId: existingLease).exitCode
        }

        var leaseSession: BrokerLeaseSession?
        let jobId = UUID().uuidString

        if !bypassQueue {
            let client = BrokerClient()
            if client.isServerAvailable() {
                let sampler = ProcessSampler()
                let bootUUID = MacMemorySampler().currentBootUUID()
                let selfIdentity = sampler.probeProcessIdentity(pid: getpid(), bootUUID: bootUUID)
                let startSec = selfIdentity?.startTimeSec ?? 0
                let startUsec = selfIdentity?.startTimeUsec ?? 0

                do {
                    leaseSession = try client.acquireLease(
                        jobId: jobId,
                        label: resolvedLabel,
                        commandKey: commandKey,
                        estimatedMB: estimatedMB,
                        holderPid: getpid(),
                        holderStartSec: startSec,
                        holderStartUsec: startUsec,
                        onQueued: { pos in
                            fputs("[memlane] 排队等待内存槽位（第 \(pos) 位）：\(resolvedLabel)\n", stderr)
                        }
                    )
                } catch let error as POSIXError where error.code == .ECANCELED {
                    fputs("[memlane] 任务已在队列中被取消，终止执行：\(resolvedLabel)\n", stderr)
                    return 130
                } catch {
                    fputs("[memlane] Broker 连接异常，降级直通执行：\(error.localizedDescription)\n", stderr)
                }
            }
        }

        let execResult = executeChildProcess(
            commandArgs: commandArgs,
            leaseId: leaseSession?.jobId ?? jobId
        )

        if let leaseSession {
            leaseSession.release(peakFootprintBytes: execResult.peakFootprintBytes)
            leaseSession.close()
        }

        return execResult.exitCode
    }

    private static func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    static func statusCommand(jsonOutput: Bool) async {
        let client = BrokerClient()
        if client.isServerAvailable(),
           let resp = try? client.sendOneShot(BrokerRequest(op: "status"), timeoutSeconds: 3.0),
           resp.ok,
           let payload = resp.statusPayload {
            if jsonOutput {
                printJSON(payload)
                return
            }

            print("MemLane 状态（Broker 在线）")
            print("  当前模式 : \(payload.mode.displayName)（上限 \(Int(payload.effectiveCeilingPercent))%）")
            print("  有效水位 : \(String(format: "%.1f%%", payload.usedPercent))")
            print("  Swap     : \(ByteFormatter.format(payload.swapUsedBytes)) / \(ByteFormatter.format(payload.swapTotalBytes))")
            print("  磁盘剩余 : \(String(format: "%.1f GB", payload.diskAvailableGB))\(payload.redlineActive ? " [红线告警]" : "")")
            print("  Broker   : 运行中 \(payload.runningJobs.count) / 排队中 \(payload.queuedJobs.count)")
            print("  OS 暂停  : \(payload.suspendedCount) 组 | 已休眠会话: \(payload.hibernatedCount)")
            return
        }

        // Broker 未运行时回退本地轻量内存采样（不扫描全机进程，红线口径与 PolicyEngine 一致）
        let memory = MacMemorySampler().sampleMemory()
        let store = StateStore()
        let config = store.loadConfig()
        let suspended = store.loadSuspended()
        let hibernated = store.loadHibernated()
        let emptySegments = MemorySegmentBreakdown(
            totalPhysicalBytes: memory.totalPhysicalBytes, effectiveUsedBytes: memory.effectiveUsedBytes,
            fixedBytes: 0, pinnedBytes: 0, managedBytes: 0, reserveBytes: 0, unattributedResidualBytes: 0)
        let eval = PolicyEngine.evaluate(memory: memory, segments: emptySegments, config: config)

        if jsonOutput {
            let payload = BrokerStatusPayload(
                mode: config.mode,
                usedPercent: memory.usedPercent,
                effectiveCeilingPercent: eval.effectiveCeilingPercent,
                swapUsedBytes: memory.swapUsedBytes,
                swapTotalBytes: memory.swapTotalBytes,
                diskAvailableGB: memory.diskAvailableGB,
                redlineActive: eval.redlineActive,
                runningJobs: [],
                queuedJobs: [],
                suspendedCount: suspended.count,
                hibernatedCount: hibernated.count
            )
            printJSON(payload)
            return
        }

        print("MemLane 状态（App 未运行，本地只读采样）")
        print("  配置模式 : \(config.mode.displayName)（上限 \(Int(eval.effectiveCeilingPercent))%）")
        print("  有效水位 : \(String(format: "%.1f%%", memory.usedPercent)) (\(ByteFormatter.format(memory.effectiveUsedBytes)) / \(ByteFormatter.format(memory.totalPhysicalBytes)))")
        print("  Swap     : \(ByteFormatter.format(memory.swapUsedBytes)) / \(ByteFormatter.format(memory.swapTotalBytes))")
        print("  磁盘剩余 : \(String(format: "%.1f GB", memory.diskAvailableGB))\(eval.redlineActive ? " [红线告警]" : "")")
        print("  滞留暂停 : \(suspended.count) 组 | 已休眠会话: \(hibernated.count)")
    }

    static func queueCommand(args: [String]) async {
        let client = BrokerClient()
        guard client.isServerAvailable() else {
            fputs("MemLane Broker 未运行。\n", stderr)
            exit(1)
        }

        let action = args.first ?? "list"
        switch action {
        case "list":
            guard let resp = try? client.sendOneShot(BrokerRequest(op: "status")),
                  resp.ok,
                  let payload = resp.statusPayload else {
                fputs("获取队列状态失败。\n", stderr)
                exit(1)
            }
            print("Running (\(payload.runningJobs.count)):")
            for job in payload.runningJobs {
                print("  [\(job.id.prefix(8))] \(job.label)  pid=\(job.holderPid)  est=\(ByteFormatter.format(job.estimatedBytes))")
            }
            print("Queued (\(payload.queuedJobs.count)):")
            for job in payload.queuedJobs {
                print("  #\(job.queuePosition) [\(job.id)] \(job.label)  pid=\(job.holderPid)  est=\(ByteFormatter.format(job.estimatedBytes))")
            }
        case "promote":
            guard args.count >= 2 else {
                fputs("用法: memlane queue promote <jobId>\n", stderr)
                exit(2)
            }
            let resp = try? client.sendOneShot(BrokerRequest(op: "promote", jobId: args[1]))
            if resp?.ok == true {
                print("已插队放行: \(args[1])")
            } else {
                fputs("插队失败: \(resp?.message ?? "未知错误")\n", stderr)
                exit(1)
            }
        case "cancel":
            guard args.count >= 2 else {
                fputs("用法: memlane queue cancel <jobId>\n", stderr)
                exit(2)
            }
            let resp = try? client.sendOneShot(BrokerRequest(op: "cancel", jobId: args[1]))
            if resp?.ok == true {
                print("已取消任务: \(args[1])")
            } else {
                fputs("取消失败: \(resp?.message ?? "未知错误")\n", stderr)
                exit(1)
            }
        default:
            fputs("用法: memlane queue [list | promote <jobId> | cancel <jobId>]\n", stderr)
            exit(2)
        }
    }

    static func recoverCommand() async {
        // 先尝试通知在线 Broker，同时直接执行本地 WAL 恢复确保 100% 救回
        let client = BrokerClient()
        if client.isServerAvailable() {
            _ = try? client.sendOneShot(BrokerRequest(op: "recover"), timeoutSeconds: 3.0)
        }

        let store = StateStore()
        let journal = RecoveryJournal(store: store)
        do {
            let outcome = try await journal.recoverAll()
            print("恢复完成：已恢复 \(outcome.recoveredPids.count) 个进程，跳过已失效 \(outcome.skippedStalePids.count) 个，失败 \(outcome.failedPids.count) 个。")
            if !outcome.recoveredPids.isEmpty {
                print("  已发送 SIGCONT 的 PID: \(outcome.recoveredPids.map(String.init).joined(separator: ", "))")
            }
        } catch {
            fputs("恢复失败: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func processesCommand(args: [String]) async {
        var topN = 15
        if let idx = args.firstIndex(of: "--top"), idx + 1 < args.count, let parsed = Int(args[idx + 1]) {
            topN = max(1, parsed)
        }

        let engine = TelemetryEngine()
        let herdr = HerdrAdapter()
        let store = StateStore()
        let interpreter = ProcessInterpreter(protectedProcessNames: store.loadConfig().protectedProcessNames ?? [])

        let snap = engine.captureSnapshot()
        let herdrRes = await herdr.poll(force: true)
        let interpreted = interpreter.interpret(
            snapshot: snap,
            herdr: herdrRes,
            pinRules: store.loadPins(),
            suspendedGroupIds: Set(store.loadSuspended().map(\.id))
        )

        print("系统内存: \(ByteFormatter.format(snap.memory.effectiveUsedBytes)) / \(ByteFormatter.format(snap.memory.totalPhysicalBytes)) (\(String(format: "%.1f%%", snap.memory.usedPercent))) | herdr=\(herdrRes.available ? "已连接(\(herdrRes.sessions.count)会话)" : "未检测")")
        print("分段占比: Fixed=\(ByteFormatter.format(interpreted.segments.fixedBytes)) | Pin=\(ByteFormatter.format(interpreted.segments.pinnedBytes)) | Managed=\(ByteFormatter.format(interpreted.segments.managedBytes)) | Reserve=\(ByteFormatter.format(interpreted.segments.reserveBytes))")
        print("")

        for group in interpreted.groups.prefix(topN) {
            let memText = ByteFormatter.format(group.totalFootprintBytes)
            let paddedMem = String(repeating: " ", count: max(0, 9 - memText.count)) + memText
            let pinTag = group.isPinned ? "[PIN] " : ""
            print("\(paddedMem)  [\(group.safetyBadge.displayText)]  \(pinTag)\(group.displayName)  (\(group.subtitle))")
        }
    }

    // MARK: - Child Execution & Peak Memory Tracking

    private static func executeChildProcess(commandArgs: [String], leaseId: String) -> (exitCode: Int32, peakFootprintBytes: UInt64) {
        let process = Process()
        let executable = commandArgs[0]
        if executable.contains("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = Array(commandArgs.dropFirst())
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = commandArgs
        }

        var env = ProcessInfo.processInfo.environment
        env["MEMLANE_LEASE_ID"] = leaseId
        process.environment = env
        process.standardInput = FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError

        do {
            try process.run()
        } catch {
            fputs("[memlane] 启动命令失败: \(error.localizedDescription)\n", stderr)
            return (127, 0)
        }

        let childPid = process.processIdentifier
        let sampler = ProcessSampler()
        var peakBytes: UInt64 = 0

        // 转发 SIGINT / SIGTERM 给子进程及其后代树（覆盖 /bin/sh -c 包装的后台命令）
        func signalTree(_ sig: Int32) {
            let graph = ProcessGraph(processes: sampler.sampleProcesses())
            let targets = graph.descendants(of: childPid).reversed() + [childPid]
            for pid in targets where pid > 1 && pid != getpid() {
                _ = Darwin.kill(pid, sig)
            }
        }

        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let sigintSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        sigintSrc.setEventHandler { signalTree(SIGINT) }
        sigintSrc.resume()

        let sigtermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        sigtermSrc.setEventHandler { signalTree(SIGTERM) }
        sigtermSrc.resume()

        while process.isRunning {
            if let fp = sampler.readProcessFootprint(pid: childPid), fp > peakBytes {
                peakBytes = fp
            }
            usleep(250_000)
        }
        process.waitUntilExit()

        sigintSrc.cancel()
        sigtermSrc.cancel()

        return (process.terminationStatus, peakBytes)
    }

    private static func deriveLabel(from args: [String]) -> String {
        let joined = args.joined(separator: " ")
        if joined.count <= 40 { return joined }
        return String(joined.prefix(37)) + "..."
    }

    private static func deriveCommandKey(from args: [String]) -> String {
        let base = URL(fileURLWithPath: args[0]).lastPathComponent
        if args.count >= 2 {
            let second = URL(fileURLWithPath: args[1]).lastPathComponent
            if !second.hasPrefix("-") {
                return "\(base):\(second)"
            }
        }
        return base
    }

    private static func printUsage() {
        print("""
        memlane — MemLane 原生内存治理与工程排队 CLI

        用法:
          memlane run [--label <名>] [--est-mb <MB>] [--no-queue] -- <命令...>
          memlane status [--json]
          memlane queue [list | promote <jobId> | cancel <jobId>]
          memlane processes [--top <N>]
          memlane recover
        """)
    }
}
