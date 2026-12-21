import Darwin
import Foundation

public struct HerdrPollResult: Sendable {
    public let available: Bool
    public let sessions: [HerdrAgentSession]

    public init(available: Bool, sessions: [HerdrAgentSession]) {
        self.available = available
        self.sessions = sessions
    }
}

public actor HerdrAdapter {
    private let binary: String?
    private var cached: (time: ContinuousClock.Instant, result: HerdrPollResult)?
    private var pending: Task<HerdrPollResult, Never>?
    private struct Idle {
        let session: String?
        let agent: String
        let since: Date
    }
    private var idle: [String: Idle] = [:]

    public static func resolveBinaryPath(override: String? = nil) -> String? {
        if let override { return override }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let dirs =
            [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"] + path.split(separator: ":").map(String.init)
        return dirs.map { $0 + "/herdr" }.first(where: FileManager.default.isExecutableFile)
    }

    public init(herdrBinaryPath: String? = nil) {
        binary = Self.resolveBinaryPath(override: herdrBinaryPath)
    }

    public func poll(force: Bool = false) async -> HerdrPollResult {
        if let pending { return await pending.value }
        if !force, let cached {
            let ttl: Duration = cached.result.available ? .seconds(3) : .seconds(15)
            if cached.time.duration(to: .now) < ttl { return cached.result }
        }
        let task = Task { await refresh() }
        pending = task
        let result = await task.value
        cached = (.now, result)
        pending = nil
        return result
    }

    private struct Agent: Sendable {
        let pane, workspace, tab, name, status, title, cwd: String
        let terminal, session, source, context: String?
        let focused: Bool
        let seq: Int64?
    }

    private typealias Object = [String: Any]

    private static func result(_ data: Data?) -> Object? {
        guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? Object else { return nil }
        return json["result"] as? Object ?? json
    }

    private static func agents(_ data: Data?) -> [Agent]? {
        guard let result = result(data),
            let rows = ((result["snapshot"] as? Object) ?? result)["agents"] as? [Object]
        else { return nil }
        return rows.compactMap { row in
            func string(_ key: String) -> String? {
                row[key] as? String ?? (row[key] as? NSNumber)?.stringValue
            }
            guard let pane = string("pane_id"), !pane.isEmpty else { return nil }
            let tokens = row["tokens"] as? Object
            let agentSession = row["agent_session"] as? Object
            let candidates = [tokens?["title"] as? String, string("terminal_title_stripped"), string("name")]
            let title =
                candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty && !$0.allSatisfy(\.isNumber) } ?? pane
            let resolvedStatus = string("agent_status") ?? string("status") ?? "unknown"
            let resolvedSession = (agentSession?["value"] as? String) ?? string("session_id")
            let resolvedSource = (agentSession?["source"] as? String) ?? string("session_source")
            let resolvedSeq = (string("state_change_seq") ?? string("last_state_change_seq")).flatMap(Int64.init)
            return Agent(
                pane: pane, workspace: string("workspace_id") ?? "", tab: string("tab_id") ?? "",
                name: string("agent") ?? "Agent", status: resolvedStatus, title: title,
                cwd: string("cwd") ?? "", terminal: string("terminal_id"), session: resolvedSession,
                source: resolvedSource, context: string("context_summary") ?? tokens?["context"] as? String,
                focused: row["focused"] as? Bool ?? false, seq: resolvedSeq)
        }
    }

    private static func session(_ agent: Agent, data: Data?, since: Date?) -> HerdrAgentSession? {
        guard let result = result(data) else { return nil }
        let info = result["process_info"] as? Object ?? result
        let foreground = info["foreground_processes"] as? [Object] ?? []
        let pids = foreground.compactMap { ($0["pid"] as? NSNumber)?.int32Value }.filter { $0 > 1 }
        let shell = (info["shell_pid"] as? NSNumber)?.int32Value
        let pgid = (info["foreground_process_group_id"] as? NSNumber)?.int32Value
        guard shell != nil || !pids.isEmpty else { return nil }
        return HerdrAgentSession(
            paneId: agent.pane, workspaceId: agent.workspace, tabId: agent.tab,
            terminalId: agent.terminal, agent: agent.name, status: agent.status, title: agent.title,
            cwd: agent.cwd, focused: agent.focused, sessionId: agent.session, sessionSource: agent.source,
            contextSummary: agent.context, shellPid: shell, foregroundPids: pids,
            foregroundPgid: pgid,
            lastStateChangeSeq: agent.seq, observedIdleSince: since)
    }

    private func refresh() async -> HerdrPollResult {
        let unavailable = HerdrPollResult(available: false, sessions: [])
        guard let binary else { return unavailable }
        var agents = Self.agents(await Self.run(binary, ["api", "snapshot"]))
        if agents == nil { agents = Self.agents(await Self.run(binary, ["agent", "list"])) }
        guard let agents else {
            idle.removeAll()
            return unavailable
        }
        let now = Date()
        var next: [String: Idle] = [:]
        for agent in agents where ["idle", "done"].contains(agent.status.lowercased()) {
            if let prior = idle[agent.pane], prior.session == agent.session, prior.agent == agent.name {
                next[agent.pane] = prior
            } else {
                next[agent.pane] = Idle(session: agent.session, agent: agent.name, since: now)
            }
        }
        idle = next
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        let sessions = await withTaskGroup(of: (Int, HerdrAgentSession?).self) { group in
            var rows: [Int: HerdrAgentSession] = [:]
            for (index, agent) in agents.enumerated() {
                if index >= 8, let (i, row) = await group.next() { rows[i] = row }
                let since = next[agent.pane]?.since
                group.addTask {
                    let data = await Self.run(
                        binary, ["pane", "process-info", "--pane", agent.pane], deadline: deadline)
                    return (index, Self.session(agent, data: data, since: since))
                }
            }
            for await (i, row) in group { rows[i] = row }
            return agents.indices.compactMap { rows[$0] }
        }
        return HerdrPollResult(available: agents.isEmpty || !sessions.isEmpty, sessions: sessions)
    }

    // Drain while the command runs. Never wait for EOF from inherited pipe descriptors.
    private static func run(
        _ path: String, _ args: [String],
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(1))
    ) async -> Data? {
        guard ContinuousClock.now < deadline else { return nil }
        let command = Process()
        command.executableURL = URL(fileURLWithPath: path)
        command.arguments = args
        command.standardError = FileHandle.nullDevice
        command.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        command.standardOutput = pipe
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        do { try command.run() } catch { return nil }
        defer { if command.isRunning { command.terminate() } }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while !Task.isCancelled && ContinuousClock.now < deadline && output.count <= 16 * 1024 * 1024 {
            let running = command.isRunning
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                output.append(contentsOf: buffer.prefix(n))
            } else if !running {
                return command.terminationStatus == 0 ? output : nil
            } else {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        return nil
    }
}
