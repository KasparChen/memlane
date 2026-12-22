import Foundation

// MARK: - Paths

public struct MemLanePaths: Sendable, Equatable {
    public let configDir: URL
    public let stateDir: URL

    public init(configDir: URL? = nil, stateDir: URL? = nil) {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser

        if let configDir {
            self.configDir = configDir
        } else if let override = env["MEMLANE_CONFIG_DIR"], !override.isEmpty {
            self.configDir = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            self.configDir = home.appendingPathComponent(".config/memlane", isDirectory: true)
        }

        if let stateDir {
            self.stateDir = stateDir
        } else if let override = env["MEMLANE_STATE_DIR"], !override.isEmpty {
            self.stateDir = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            self.stateDir = home.appendingPathComponent(".local/state/memlane", isDirectory: true)
        }
    }

    public static var `default`: MemLanePaths { MemLanePaths() }

    public var configFile: URL { configDir.appendingPathComponent("config.json") }
    public var pinsFile: URL { configDir.appendingPathComponent("pins.json") }
    public var suspendedFile: URL { stateDir.appendingPathComponent("suspended.json") }
    public var hibernatedFile: URL { stateDir.appendingPathComponent("hibernated.json") }
    public var jobProfilesFile: URL { stateDir.appendingPathComponent("job_profiles.json") }
    public var socketPath: String { stateDir.appendingPathComponent("memlane.sock").path }

    public func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
}

// MARK: - Process Identity & Telemetry

public struct ProcessIdentity: Codable, Hashable, Sendable {
    public let pid: Int32
    public let startTimeSec: Int64
    public let startTimeUsec: Int32
    public let bootUUID: String

    public init(pid: Int32, startTimeSec: Int64, startTimeUsec: Int32, bootUUID: String) {
        self.pid = pid
        self.startTimeSec = startTimeSec
        self.startTimeUsec = startTimeUsec
        self.bootUUID = bootUUID
    }

    public var stableKey: String {
        "\(bootUUID):\(pid):\(startTimeSec).\(startTimeUsec)"
    }
}

public enum MemoryPressureLevel: String, Codable, Sendable, Equatable {
    case normal
    case warning
    case critical

    public var displayText: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "偏紧"
        case .critical: return "告急"
        }
    }
}

public enum ProcessRunStatus: String, Codable, Sendable, Equatable {
    case running
    case sleeping
    case stopped
    case zombie
    case unknown
}

public struct SystemMemoryMetrics: Codable, Sendable, Equatable {
    public let totalPhysicalBytes: UInt64
    public let activeBytes: UInt64
    public let wiredBytes: UInt64
    public let compressedBytes: UInt64
    public let inactiveBytes: UInt64
    public let freeBytes: UInt64
    public let purgeableBytes: UInt64
    public let effectiveUsedBytes: UInt64
    public let swapTotalBytes: UInt64
    public let swapUsedBytes: UInt64
    public let swapFreeBytes: UInt64
    public let diskDataAvailableBytes: UInt64
    public let diskDataTotalBytes: UInt64
    public let pressureLevel: MemoryPressureLevel
    public let pageSize: UInt64

    public init(
        totalPhysicalBytes: UInt64,
        activeBytes: UInt64,
        wiredBytes: UInt64,
        compressedBytes: UInt64,
        inactiveBytes: UInt64,
        freeBytes: UInt64,
        purgeableBytes: UInt64,
        effectiveUsedBytes: UInt64,
        swapTotalBytes: UInt64,
        swapUsedBytes: UInt64,
        swapFreeBytes: UInt64,
        diskDataAvailableBytes: UInt64,
        diskDataTotalBytes: UInt64,
        pressureLevel: MemoryPressureLevel,
        pageSize: UInt64
    ) {
        self.totalPhysicalBytes = totalPhysicalBytes
        self.activeBytes = activeBytes
        self.wiredBytes = wiredBytes
        self.compressedBytes = compressedBytes
        self.inactiveBytes = inactiveBytes
        self.freeBytes = freeBytes
        self.purgeableBytes = purgeableBytes
        self.effectiveUsedBytes = effectiveUsedBytes
        self.swapTotalBytes = swapTotalBytes
        self.swapUsedBytes = swapUsedBytes
        self.swapFreeBytes = swapFreeBytes
        self.diskDataAvailableBytes = diskDataAvailableBytes
        self.diskDataTotalBytes = diskDataTotalBytes
        self.pressureLevel = pressureLevel
        self.pageSize = pageSize
    }

    public var usedPercent: Double {
        guard totalPhysicalBytes > 0 else { return 0 }
        return min(100.0, (Double(effectiveUsedBytes) / Double(totalPhysicalBytes)) * 100.0)
    }

    public var swapUsedPercent: Double {
        guard swapTotalBytes > 0 else { return 0 }
        return min(100.0, (Double(swapUsedBytes) / Double(swapTotalBytes)) * 100.0)
    }

    public var diskAvailableGB: Double {
        Double(diskDataAvailableBytes) / 1_073_741_824.0
    }
}

public struct RawProcessInfo: Codable, Sendable, Identifiable, Equatable {
    public var id: Int32 { pid }
    public let pid: Int32
    public let ppid: Int32
    public let pgid: Int32
    public let sid: Int32
    public let tpgid: Int32
    public let uid: UInt32
    public let startTimeSec: Int64
    public let startTimeUsec: Int32
    public let name: String
    public let executablePath: String
    public let argv: [String]
    public let cwd: String?
    public let physFootprintBytes: UInt64
    public let residentBytes: UInt64
    public let cpuTimeNs: UInt64
    public let cpuPercent: Double
    public let status: ProcessRunStatus
    public let rusageReadable: Bool

    public init(
        pid: Int32,
        ppid: Int32,
        pgid: Int32,
        sid: Int32,
        tpgid: Int32,
        uid: UInt32,
        startTimeSec: Int64,
        startTimeUsec: Int32,
        name: String,
        executablePath: String,
        argv: [String],
        cwd: String?,
        physFootprintBytes: UInt64,
        residentBytes: UInt64,
        cpuTimeNs: UInt64,
        cpuPercent: Double,
        status: ProcessRunStatus,
        rusageReadable: Bool
    ) {
        self.pid = pid
        self.ppid = ppid
        self.pgid = pgid
        self.sid = sid
        self.tpgid = tpgid
        self.uid = uid
        self.startTimeSec = startTimeSec
        self.startTimeUsec = startTimeUsec
        self.name = name
        self.executablePath = executablePath
        self.argv = argv
        self.cwd = cwd
        self.physFootprintBytes = physFootprintBytes
        self.residentBytes = residentBytes
        self.cpuTimeNs = cpuTimeNs
        self.cpuPercent = cpuPercent
        self.status = status
        self.rusageReadable = rusageReadable
    }

    public func identity(bootUUID: String) -> ProcessIdentity {
        ProcessIdentity(
            pid: pid,
            startTimeSec: startTimeSec,
            startTimeUsec: startTimeUsec,
            bootUUID: bootUUID
        )
    }

    public var commandLine: String {
        if !argv.isEmpty {
            return argv.joined(separator: " ")
        }
        return executablePath.isEmpty ? name : executablePath
    }

    // Match against the original argv for pin rules. Only this filtered view goes to the UI.
    private static let credentials = try! NSRegularExpression(
        pattern: #"(?i)\b([a-z][a-z0-9+.-]*://)[^/\s?#]+@|(?:\b|_)(?:token|api[-_]?key|password|passwd|secret|authorization)\b["']?(?:\s*[:=]\s*|\s+|$)"#)

    var commandLinePreview: String {
        let line = commandLine
        // Hide the tail at the first sensitive option, including quoted or multi-word values.
        var preview = ""
        var start = line.startIndex
        for match in Self.credentials.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
            guard let range = Range(match.range, in: line) else { return "[redacted]" }
            preview += line[start..<range.lowerBound]
            if let scheme = Range(match.range(at: 1), in: line) {
                preview += line[scheme] + "[redacted]@"
                start = range.upperBound
            } else {
                preview += line[range] + "[redacted]"
                return String(preview.prefix(240))
            }
        }
        preview += line[start...]
        return String(preview.prefix(240))
    }
}

public struct SystemSnapshot: Codable, Sendable, Equatable {
    public let timestamp: Date
    public let bootUUID: String
    public let memory: SystemMemoryMetrics
    public let processes: [RawProcessInfo]
    public let frontmostAppPID: Int32?

    public init(
        timestamp: Date,
        bootUUID: String,
        memory: SystemMemoryMetrics,
        processes: [RawProcessInfo],
        frontmostAppPID: Int32? = nil
    ) {
        self.timestamp = timestamp
        self.bootUUID = bootUUID
        self.memory = memory
        self.processes = processes
        self.frontmostAppPID = frontmostAppPID
    }
}

// MARK: - Herdr & Interpreter Models

public struct HerdrAgentSession: Codable, Sendable, Equatable, Identifiable {
    public var id: String { paneId }
    public let paneId: String
    public let workspaceId: String
    public let tabId: String
    public let terminalId: String?
    public let agent: String
    public let status: String
    public let title: String
    public let cwd: String
    public let focused: Bool
    public let sessionId: String?
    public let sessionSource: String?
    public let contextSummary: String?
    public let shellPid: Int32?
    public let foregroundPids: [Int32]
    public let foregroundPgid: Int32?
    public let lastStateChangeSeq: Int64?
    public let observedIdleSince: Date?

    public init(
        paneId: String,
        workspaceId: String,
        tabId: String,
        terminalId: String? = nil,
        agent: String,
        status: String,
        title: String,
        cwd: String,
        focused: Bool,
        sessionId: String? = nil,
        sessionSource: String? = nil,
        contextSummary: String? = nil,
        shellPid: Int32? = nil,
        foregroundPids: [Int32] = [],
        foregroundPgid: Int32? = nil,
        lastStateChangeSeq: Int64? = nil,
        observedIdleSince: Date? = nil
    ) {
        self.paneId = paneId
        self.workspaceId = workspaceId
        self.tabId = tabId
        self.terminalId = terminalId
        self.agent = agent
        self.status = status
        self.title = title
        self.cwd = cwd
        self.focused = focused
        self.sessionId = sessionId
        self.sessionSource = sessionSource
        self.contextSummary = contextSummary
        self.shellPid = shellPid
        self.foregroundPids = foregroundPids
        self.foregroundPgid = foregroundPgid
        self.lastStateChangeSeq = lastStateChangeSeq
        self.observedIdleSince = observedIdleSince
    }

    public var canAutoResume: Bool {
        agent.lowercased() == "claude" && (sessionId?.isEmpty == false)
    }

    public var isIdleOrDone: Bool {
        let s = status.lowercased()
        return s == "idle" || s == "done"
    }
}

public enum PinRuleKind: String, Codable, Sendable, Equatable {
    case appBundle
    case commandOrPath
    case processInstance
    case herdrPane
}

public struct PinRule: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let kind: PinRuleKind
    public let matchValue: String
    public let displayName: String
    public let createdAt: Date
    public let isTemporary: Bool

    public init(
        id: String = UUID().uuidString,
        kind: PinRuleKind,
        matchValue: String,
        displayName: String,
        createdAt: Date = Date(),
        isTemporary: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.matchValue = matchValue
        self.displayName = displayName
        self.createdAt = createdAt
        self.isTemporary = isTemporary
    }
}

public enum ProcessCategory: String, Codable, Sendable, Equatable, CaseIterable {
    case fixed
    case pinned
    case agent
    case managed
    case orphan

    public var displayName: String {
        switch self {
        case .fixed: return "系统常驻"
        case .pinned: return "已 Pin 固定"
        case .agent: return "AI Agent"
        case .managed: return "受管任务"
        case .orphan: return "孤儿/后台"
        }
    }
}

public enum SafetyBadge: String, Codable, Sendable, Equatable {
    case untouchable
    case suggestPin
    case safeToFreeze
    case safeToClean

    public var displayText: String {
        switch self {
        case .untouchable: return "不可动"
        case .suggestPin: return "建议 Pin"
        case .safeToFreeze: return "可安全冻结"
        case .safeToClean: return "可安全清理"
        }
    }
}

public struct InterpretedGroup: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let displayName: String
    public let subtitle: String
    public let category: ProcessCategory
    public let safetyBadge: SafetyBadge
    public let totalFootprintBytes: UInt64
    public let cpuPercent: Double
    public let rootPid: Int32
    public let memberPids: [Int32]
    public let memberIdentities: [ProcessIdentity]
    public let pgids: [Int32]
    public let isPinned: Bool
    public let matchedPinRuleId: String?
    public let isFocused: Bool
    public let isSuspendedByMemLane: Bool
    public let canFreeze: Bool
    public let canTerminate: Bool
    public let defaultSelectedForCleanup: Bool
    public let agentSession: HerdrAgentSession?
    public let executablePath: String
    public let commandLinePreview: String
    public let cwd: String?
    public let suggestedPinRule: PinRule?
    public let childCount: Int

    public init(
        id: String,
        displayName: String,
        subtitle: String,
        category: ProcessCategory,
        safetyBadge: SafetyBadge,
        totalFootprintBytes: UInt64,
        cpuPercent: Double,
        rootPid: Int32,
        memberPids: [Int32],
        memberIdentities: [ProcessIdentity],
        pgids: [Int32],
        isPinned: Bool,
        matchedPinRuleId: String?,
        isFocused: Bool,
        isSuspendedByMemLane: Bool,
        canFreeze: Bool,
        canTerminate: Bool,
        defaultSelectedForCleanup: Bool,
        agentSession: HerdrAgentSession?,
        executablePath: String,
        commandLinePreview: String,
        cwd: String?,
        suggestedPinRule: PinRule?,
        childCount: Int
    ) {
        self.id = id
        self.displayName = displayName
        self.subtitle = subtitle
        self.category = category
        self.safetyBadge = safetyBadge
        self.totalFootprintBytes = totalFootprintBytes
        self.cpuPercent = cpuPercent
        self.rootPid = rootPid
        self.memberPids = memberPids
        self.memberIdentities = memberIdentities
        self.pgids = pgids
        self.isPinned = isPinned
        self.matchedPinRuleId = matchedPinRuleId
        self.isFocused = isFocused
        self.isSuspendedByMemLane = isSuspendedByMemLane
        self.canFreeze = canFreeze
        self.canTerminate = canTerminate
        self.defaultSelectedForCleanup = defaultSelectedForCleanup
        self.agentSession = agentSession
        self.executablePath = executablePath
        self.commandLinePreview = commandLinePreview
        self.cwd = cwd
        self.suggestedPinRule = suggestedPinRule
        self.childCount = childCount
    }

    public var isCleanupCandidate: Bool {
        category != .fixed && !isPinned && !isFocused && canTerminate
    }
}

public struct MemorySegmentBreakdown: Codable, Sendable, Equatable {
    public let totalPhysicalBytes: UInt64
    public let effectiveUsedBytes: UInt64
    public let fixedBytes: UInt64
    public let pinnedBytes: UInt64
    public let managedBytes: UInt64
    public let reserveBytes: UInt64
    public let unattributedResidualBytes: Int64

    public init(
        totalPhysicalBytes: UInt64,
        effectiveUsedBytes: UInt64,
        fixedBytes: UInt64,
        pinnedBytes: UInt64,
        managedBytes: UInt64,
        reserveBytes: UInt64,
        unattributedResidualBytes: Int64
    ) {
        self.totalPhysicalBytes = totalPhysicalBytes
        self.effectiveUsedBytes = effectiveUsedBytes
        self.fixedBytes = fixedBytes
        self.pinnedBytes = pinnedBytes
        self.managedBytes = managedBytes
        self.reserveBytes = reserveBytes
        self.unattributedResidualBytes = unattributedResidualBytes
    }

    public var fixedRatio: Double { ratio(fixedBytes) }
    public var pinnedRatio: Double { ratio(pinnedBytes) }
    public var managedRatio: Double { ratio(managedBytes) }
    public var reserveRatio: Double { ratio(reserveBytes) }

    private func ratio(_ value: UInt64) -> Double {
        let sum = fixedBytes + pinnedBytes + managedBytes + reserveBytes
        guard sum > 0 else { return 0 }
        return Double(value) / Double(sum)
    }
}

public struct InterpretedSnapshot: Codable, Sendable, Equatable {
    public let timestamp: Date
    public let bootUUID: String
    public let memory: SystemMemoryMetrics
    public let segments: MemorySegmentBreakdown
    public let groups: [InterpretedGroup]
    public let herdrAvailable: Bool

    public init(
        timestamp: Date,
        bootUUID: String,
        memory: SystemMemoryMetrics,
        segments: MemorySegmentBreakdown,
        groups: [InterpretedGroup],
        herdrAvailable: Bool
    ) {
        self.timestamp = timestamp
        self.bootUUID = bootUUID
        self.memory = memory
        self.segments = segments
        self.groups = groups
        self.herdrAvailable = herdrAvailable
    }

    public var cleanupCandidates: [InterpretedGroup] {
        groups.filter(\.isCleanupCandidate)
    }
}

// MARK: - Policy & Config

public enum OperatingMode: String, Codable, Sendable, Equatable, CaseIterable {
    case focusCoexist
    case dailyBalanced
    case awayUnleashed

    public var displayName: String {
        switch self {
        case .focusCoexist: return "专注共存"
        case .dailyBalanced: return "日常平衡"
        case .awayUnleashed: return "离桌挂机"
        }
    }

    public var shortDescription: String {
        switch self {
        case .focusCoexist: return "任务限流，优先保证打字与切窗口顺滑"
        case .dailyBalanced: return "默认保底 20% 交互余量，空闲会话自动休眠"
        case .awayUnleashed: return "拉满至防死机红线，适合离桌批跑"
        }
    }

    public var defaultCeilingPercent: Double {
        switch self {
        case .focusCoexist: return 68.0
        case .dailyBalanced: return 80.0
        case .awayUnleashed: return 95.0
        }
    }

    public var defaultBrokerConcurrency: Int {
        switch self {
        case .focusCoexist: return 1
        case .dailyBalanced: return 2
        case .awayUnleashed: return 3
        }
    }
}

public struct MemLaneConfig: Codable, Sendable, Equatable {
    public var mode: OperatingMode
    public var protectedProcessNames: [String]?
    public var customCeilingPercent: Double?
    public var maxBrokerConcurrencyOverride: Int?
    public var autoOSSupervisorEnabled: Bool
    public var autoHibernateIdleSessionsEnabled: Bool
    public var idleHibernateMinutes: Int
    public var diskRedlineGB: Double
    public var swapRedlinePercent: Double
    public var hysteresisDropPercent: Double
    public var hysteresisStableSeconds: TimeInterval
    public var maxOSFreezeSeconds: TimeInterval
    public var minRunningManagedSlots: Int
    public var sampleIntervalSeconds: TimeInterval

    public init(
        mode: OperatingMode = .dailyBalanced,
        customCeilingPercent: Double? = nil,
        maxBrokerConcurrencyOverride: Int? = nil,
        autoOSSupervisorEnabled: Bool = true,
        autoHibernateIdleSessionsEnabled: Bool = true,
        idleHibernateMinutes: Int = 15,
        diskRedlineGB: Double = 15.0,
        swapRedlinePercent: Double = 92.0,
        hysteresisDropPercent: Double = 5.0,
        hysteresisStableSeconds: TimeInterval = 5.0,
        maxOSFreezeSeconds: TimeInterval = 120.0,
        minRunningManagedSlots: Int = 1,
        sampleIntervalSeconds: TimeInterval = 2.0
    ) {
        self.mode = mode
        self.customCeilingPercent = customCeilingPercent
        self.maxBrokerConcurrencyOverride = maxBrokerConcurrencyOverride
        self.autoOSSupervisorEnabled = autoOSSupervisorEnabled
        self.autoHibernateIdleSessionsEnabled = autoHibernateIdleSessionsEnabled
        self.idleHibernateMinutes = idleHibernateMinutes
        self.diskRedlineGB = diskRedlineGB
        self.swapRedlinePercent = swapRedlinePercent
        self.hysteresisDropPercent = hysteresisDropPercent
        self.hysteresisStableSeconds = hysteresisStableSeconds
        self.maxOSFreezeSeconds = maxOSFreezeSeconds
        self.minRunningManagedSlots = minRunningManagedSlots
        self.sampleIntervalSeconds = sampleIntervalSeconds
    }

    public var effectiveCeilingPercent: Double {
        let raw = customCeilingPercent ?? mode.defaultCeilingPercent
        return min(98.0, max(45.0, raw))
    }

    public var effectiveBrokerConcurrency: Int {
        max(1, maxBrokerConcurrencyOverride ?? mode.defaultBrokerConcurrency)
    }
}

// MARK: - Persistence & Recovery WAL Models

public enum SuspendedRecordState: String, Codable, Sendable, Equatable {
    case pendingStop
    case stopped
    case pendingCont
}

public struct SuspendedProcessRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let groupName: String
    public var state: SuspendedRecordState
    public let members: [ProcessIdentity]
    public let suspendedAt: Date
    public let reason: String
    public let footprintAtStopBytes: UInt64

    public init(
        id: String,
        groupName: String,
        state: SuspendedRecordState,
        members: [ProcessIdentity],
        suspendedAt: Date = Date(),
        reason: String,
        footprintAtStopBytes: UInt64
    ) {
        self.id = id
        self.groupName = groupName
        self.state = state
        self.members = members
        self.suspendedAt = suspendedAt
        self.reason = reason
        self.footprintAtStopBytes = footprintAtStopBytes
    }
}

public struct HibernatedSessionRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let paneId: String
    public let agent: String
    public let sessionId: String
    public let title: String
    public let cwd: String
    public let freedBytesEstimate: UInt64

    public init(
        id: String? = nil,
        paneId: String,
        agent: String,
        sessionId: String,
        title: String,
        cwd: String,
        freedBytesEstimate: UInt64
    ) {
        self.id = id ?? sessionId
        self.paneId = paneId
        self.agent = agent
        self.sessionId = sessionId
        self.title = title
        self.cwd = cwd
        self.freedBytesEstimate = freedBytesEstimate
    }
}

public struct JobProfileRecord: Codable, Sendable, Equatable {
    public let commandKey: String
    public var peakFootprintBytes: UInt64
    public var sampleCount: Int
    public var lastSeenAt: Date

    public init(commandKey: String, peakFootprintBytes: UInt64, sampleCount: Int = 1, lastSeenAt: Date = Date()) {
        self.commandKey = commandKey
        self.peakFootprintBytes = peakFootprintBytes
        self.sampleCount = sampleCount
        self.lastSeenAt = lastSeenAt
    }
}

// MARK: - Broker NDJSON Protocol & Scheduler Snapshot

public enum BrokerJobStatus: String, Codable, Sendable, Equatable {
    case queued
    case running
    case completed
    case cancelled
}

public struct BrokerJobInfo: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let label: String
    public let commandKey: String
    public let estimatedBytes: UInt64
    public let holderPid: Int32
    public let holderStartSec: Int64
    public let holderStartUsec: Int32
    public var status: BrokerJobStatus
    public let enqueuedAt: Date
    public var startedAt: Date?
    public var queuePosition: Int

    public init(
        id: String,
        label: String,
        commandKey: String,
        estimatedBytes: UInt64,
        holderPid: Int32,
        holderStartSec: Int64,
        holderStartUsec: Int32,
        status: BrokerJobStatus,
        enqueuedAt: Date = Date(),
        startedAt: Date? = nil,
        queuePosition: Int = 0
    ) {
        self.id = id
        self.label = label
        self.commandKey = commandKey
        self.estimatedBytes = estimatedBytes
        self.holderPid = holderPid
        self.holderStartSec = holderStartSec
        self.holderStartUsec = holderStartUsec
        self.status = status
        self.enqueuedAt = enqueuedAt
        self.startedAt = startedAt
        self.queuePosition = queuePosition
    }
}

public struct BrokerRequest: Codable, Sendable, Equatable {
    public let requestId: String
    public let op: String // acquire | release | heartbeat | status | promote | cancel | recover | ping
    public let jobId: String?
    public let label: String?
    public let commandKey: String?
    public let estimatedMB: Int?
    public let holderPid: Int32?
    public let holderStartSec: Int64?
    public let holderStartUsec: Int32?
    public let peakFootprintBytes: UInt64?

    public init(
        requestId: String = UUID().uuidString,
        op: String,
        jobId: String? = nil,
        label: String? = nil,
        commandKey: String? = nil,
        estimatedMB: Int? = nil,
        holderPid: Int32? = nil,
        holderStartSec: Int64? = nil,
        holderStartUsec: Int32? = nil,
        peakFootprintBytes: UInt64? = nil
    ) {
        self.requestId = requestId
        self.op = op
        self.jobId = jobId
        self.label = label
        self.commandKey = commandKey
        self.estimatedMB = estimatedMB
        self.holderPid = holderPid
        self.holderStartSec = holderStartSec
        self.holderStartUsec = holderStartUsec
        self.peakFootprintBytes = peakFootprintBytes
    }
}

public struct BrokerResponse: Codable, Sendable, Equatable {
    public let requestId: String
    public let ok: Bool
    public let state: String // granted | queued | released | cancelled | ok | error | pong
    public let jobId: String?
    public let queuePosition: Int?
    public let message: String?
    public let statusPayload: BrokerStatusPayload?

    public init(
        requestId: String,
        ok: Bool,
        state: String,
        jobId: String? = nil,
        queuePosition: Int? = nil,
        message: String? = nil,
        statusPayload: BrokerStatusPayload? = nil
    ) {
        self.requestId = requestId
        self.ok = ok
        self.state = state
        self.jobId = jobId
        self.queuePosition = queuePosition
        self.message = message
        self.statusPayload = statusPayload
    }
}

public struct BrokerStatusPayload: Codable, Sendable, Equatable {
    public let mode: OperatingMode
    public let usedPercent: Double
    public let effectiveCeilingPercent: Double
    public let swapUsedBytes: UInt64
    public let swapTotalBytes: UInt64
    public let diskAvailableGB: Double
    public let redlineActive: Bool
    public let runningJobs: [BrokerJobInfo]
    public let queuedJobs: [BrokerJobInfo]
    public let suspendedCount: Int
    public let hibernatedCount: Int

    public init(
        mode: OperatingMode,
        usedPercent: Double,
        effectiveCeilingPercent: Double,
        swapUsedBytes: UInt64,
        swapTotalBytes: UInt64,
        diskAvailableGB: Double,
        redlineActive: Bool,
        runningJobs: [BrokerJobInfo],
        queuedJobs: [BrokerJobInfo],
        suspendedCount: Int,
        hibernatedCount: Int
    ) {
        self.mode = mode
        self.usedPercent = usedPercent
        self.effectiveCeilingPercent = effectiveCeilingPercent
        self.swapUsedBytes = swapUsedBytes
        self.swapTotalBytes = swapTotalBytes
        self.diskAvailableGB = diskAvailableGB
        self.redlineActive = redlineActive
        self.runningJobs = runningJobs
        self.queuedJobs = queuedJobs
        self.suspendedCount = suspendedCount
        self.hibernatedCount = hibernatedCount
    }
}

public struct SchedulerSnapshot: Codable, Sendable, Equatable {
    public let brokerRunning: [BrokerJobInfo]
    public let brokerQueued: [BrokerJobInfo]
    public let osSuspended: [SuspendedProcessRecord]
    public let hibernatedSessions: [HibernatedSessionRecord]
    public let redlineActive: Bool
    public let redlineReasons: [String]
    public let effectiveCeilingPercent: Double
    public let lastActionSummary: String?

    public init(
        brokerRunning: [BrokerJobInfo] = [],
        brokerQueued: [BrokerJobInfo] = [],
        osSuspended: [SuspendedProcessRecord] = [],
        hibernatedSessions: [HibernatedSessionRecord] = [],
        redlineActive: Bool = false,
        redlineReasons: [String] = [],
        effectiveCeilingPercent: Double = 80.0,
        lastActionSummary: String? = nil
    ) {
        self.brokerRunning = brokerRunning
        self.brokerQueued = brokerQueued
        self.osSuspended = osSuspended
        self.hibernatedSessions = hibernatedSessions
        self.redlineActive = redlineActive
        self.redlineReasons = redlineReasons
        self.effectiveCeilingPercent = effectiveCeilingPercent
        self.lastActionSummary = lastActionSummary
    }
}

// MARK: - Formatting Helpers

public enum ByteFormatter {
    public static func format(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 10.0 {
            return String(format: "%.1f GB", gb)
        } else if gb >= 1.0 {
            return String(format: "%.2f GB", gb)
        }
        let mb = Double(bytes) / 1_048_576.0
        if mb >= 10.0 {
            return String(format: "%.0f MB", mb)
        } else if mb >= 1.0 {
            return String(format: "%.1f MB", mb)
        }
        let kb = Double(bytes) / 1024.0
        return String(format: "%.0f KB", kb)
    }
}
