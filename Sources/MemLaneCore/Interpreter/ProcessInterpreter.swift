import Foundation

public final class ProcessInterpreter: Sendable {
    private let protectedNames: Set<String>

    public init(protectedProcessNames: [String] = []) {
        protectedNames = Set(protectedProcessNames.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    public func interpret(
        snapshot: SystemSnapshot, herdr: HerdrPollResult, pinRules: [PinRule],
        suspendedGroupIds: Set<String> = [], suspendedPids: Set<Int32> = [],
        selfPid: Int32 = getpid()
    ) -> InterpretedSnapshot {
        let graph = ProcessGraph(processes: snapshot.processes)
        let protected = Set(graph.ancestors(of: selfPid) + [selfPid])
        let rows = graph.byPid.values.sorted { $0.pid < $1.pid }
        var assigned = Set<Int32>()
        var groups: [InterpretedGroup] = []

        func add(_ candidates: [Int32], session: HerdrAgentSession? = nil, fixed: Bool = false) {
            let members = candidates.compactMap { graph.byPid[$0] }.filter { assigned.insert($0.pid).inserted }
            guard let root = members.first else { return }
            let label: ProcessRuleBook.Label
            if fixed {
                label = .init(name: root.name, subtitle: "受保护进程或当前进程链", badge: .untouchable, category: .fixed)
            } else if let session {
                let context = session.contextSummary ?? "未知"
                label = .init(
                    name: "\(session.agent) · \(session.title)",
                    subtitle: "\(session.status) · 上下文 \(context) · \(members.count - 1) 个子进程",
                    badge: .safeToFreeze, category: .agent)
            } else {
                label = ProcessRuleBook.describe(root, graph: graph)
            }

            let identities = members.map { $0.identity(bootUUID: snapshot.bootUUID) }
            let id = session.map { "herdr:\($0.paneId)" } ?? identities[0].stableKey
            let pids = members.map(\.pid)
            let focused = session?.focused == true || snapshot.frontmostAppPID.map(pids.contains) == true
            let match =
                fixed
                ? nil
                : pinRules.first { rule in
                    let value = rule.matchValue
                    guard !value.isEmpty else { return false }
                    switch rule.kind {
                    case .herdrPane: return value == session?.paneId
                    case .processInstance: return identities.contains { $0.stableKey == value }
                    case .commandOrPath:
                        return members.contains { $0.commandLine.contains(value) || $0.executablePath.contains(value) }
                    case .appBundle:
                        return value == label.bundle
                            || members.contains {
                                $0.executablePath.split(separator: "/").contains { $0 == value || $0 == value + ".app" }
                            }
                    }
                }
            let pinned = match != nil
            let badge: SafetyBadge = pinned ? .untouchable : label.badge
            let actionable = !focused && (badge == .safeToFreeze || badge == .safeToClean)
            let suggestion =
                fixed
                ? nil
                : PinRule(
                    id: "suggest:\(id)",
                    kind: session != nil ? .herdrPane : label.bundle != nil ? .appBundle : .processInstance,
                    matchValue: session?.paneId ?? label.bundle ?? identities[0].stableKey,
                    displayName: label.name, createdAt: snapshot.timestamp,
                    isTemporary: session == nil && label.bundle == nil)
            groups.append(
                InterpretedGroup(
                    id: id, displayName: label.name, subtitle: label.subtitle,
                    category: pinned ? .pinned : label.category, safetyBadge: badge,
                    totalFootprintBytes: members.reduce(0) { $0 + min(UInt64.max - $0, $1.physFootprintBytes) },
                    cpuPercent: members.reduce(0) { $0 + $1.cpuPercent }, rootPid: root.pid, memberPids: pids,
                    memberIdentities: identities, pgids: Set(members.map(\.pgid).filter { $0 > 1 }).sorted(),
                    isPinned: pinned, matchedPinRuleId: match?.id, isFocused: focused,
                    isSuspendedByMemLane: suspendedGroupIds.contains(id) || !suspendedPids.isDisjoint(with: pids),
                    canFreeze: actionable,
                    canTerminate: actionable && label.category != .agent && (badge == .safeToClean || label.category == .managed || label.category == .orphan),
                    defaultSelectedForCleanup: actionable && badge == .safeToClean,
                    agentSession: session, executablePath: root.executablePath,
                    commandLinePreview: root.commandLinePreview,
                    cwd: root.cwd ?? session?.cwd, suggestedPinRule: suggestion, childCount: members.count - 1))
        }

        // Claim protected processes first, then whole panes, then browser helpers.
        for row in rows where protected.contains(row.pid) || ProcessRuleBook.fixed(row) || protectedNames.contains(row.name.lowercased()) {
            add([row.pid], fixed: true)
        }
        // A pane can launch a desktop app. Keep its renderers out of automatic session termination.
        for row in rows where !assigned.contains(row.pid) && ProcessRuleBook.renderer(row) {
            add([row.pid])
        }
        for session in herdr.sessions {
            let roots = [session.shellPid].compactMap { $0 } + session.foregroundPids
            var candidates: [Int32] = []
            for root in roots where root > 1 && graph.byPid[root] != nil {
                candidates += [root] + graph.descendants(of: root)
            }
            add(candidates, session: session)
        }
        for row in rows where !assigned.contains(row.pid) && ProcessRuleBook.zenMain(row) {
            let helpers = graph.descendants(of: row.pid).filter {
                guard let child = graph.byPid[$0] else { return false }
                return child.name.lowercased().contains("plugin-container") || child.argv.contains("-contentproc")
            }
            add([row.pid] + helpers)
        }
        for row in rows where !assigned.contains(row.pid) { add([row.pid]) }
        let sortedGroups = groups.sorted {
            if $0.totalFootprintBytes != $1.totalFootprintBytes {
                return $0.totalFootprintBytes > $1.totalFootprintBytes
            }
            return $0.rootPid < $1.rootPid
        }
        return InterpretedSnapshot(
            timestamp: snapshot.timestamp, bootUUID: snapshot.bootUUID, memory: snapshot.memory,
            segments: breakdown(snapshot.memory, groups: sortedGroups), groups: sortedGroups, herdrAvailable: herdr.available)
    }

    private func breakdown(_ memory: SystemMemoryMetrics, groups: [InterpretedGroup]) -> MemorySegmentBreakdown {
        let total = memory.totalPhysicalBytes
        let used = min(total, memory.effectiveUsedBytes)
        var fixedProcs: Decimal = 0
        var pinned: Decimal = 0
        var managed: Decimal = 0
        for group in groups {
            let bytes = Decimal(group.totalFootprintBytes)
            switch group.category {
            case .fixed: fixedProcs += bytes
            case .pinned: pinned += bytes
            default: managed += bytes
            }
        }
        var fixed = max(fixedProcs, Decimal(min(used, memory.wiredBytes)))
        let sum = fixed + pinned + managed
        let budget = Decimal(used)
        let difference = sum > budget ? sum - budget : budget - sum
        // Round cumulative boundaries, keeping all rounding within the used budget.
        func boundary(_ amount: Decimal) -> UInt64 {
            guard sum > budget else { return NSDecimalNumber(decimal: amount).uint64Value }
            if amount >= sum { return used }
            var ratio = amount * budget / sum
            var rounded = Decimal()
            NSDecimalRound(&rounded, &ratio, 0, .plain)
            return min(used, NSDecimalNumber(decimal: rounded).uint64Value)
        }
        if sum <= budget { fixed += difference }
        let first = boundary(fixed)
        let second = max(first, boundary(fixed + pinned))
        return MemorySegmentBreakdown(
            totalPhysicalBytes: total, effectiveUsedBytes: used,
            fixedBytes: first, pinnedBytes: second - first, managedBytes: used - second,
            reserveBytes: total - used,
            unattributedResidualBytes: NSDecimalNumber(decimal: min(difference, Decimal(Int64.max))).int64Value)
    }
}
