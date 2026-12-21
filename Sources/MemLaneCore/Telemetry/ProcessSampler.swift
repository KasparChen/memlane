import Darwin
import Foundation

public final class ProcessSampler: @unchecked Sendable {
    private struct Entry {
        let row: RawProcessInfo
        let time: Date
        let argvNegativeUntil: Date?
        let cwdNegativeUntil: Date?
    }
    private static let negativeCacheTTL: TimeInterval = 30

    private let lock = NSLock()
    private var previous: [Int32: Entry] = [:]
    private let nanosPerTick: Double

    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        nanosPerTick = Double(info.numer) / Double(info.denom)
    }

    static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private func bsd(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    public func probeProcessIdentity(pid: Int32, bootUUID: String) -> ProcessIdentity? {
        guard let info = bsd(pid) else { return nil }
        return ProcessIdentity(
            pid: pid, startTimeSec: Int64(info.pbi_start_tvsec),
            startTimeUsec: Int32(info.pbi_start_tvusec), bootUUID: bootUUID)
    }

    public func isProcessAlive(identity: ProcessIdentity, currentBootUUID: String) -> Bool {
        guard !currentBootUUID.isEmpty, currentBootUUID == identity.bootUUID,
            let info = bsd(identity.pid), info.pbi_status != SZOMB
        else { return false }
        return identity.startTimeSec == info.pbi_start_tvsec && identity.startTimeUsec == info.pbi_start_tvusec
    }

    private func usage(_ pid: Int32) -> rusage_info_v4? {
        var value = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &value) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? value : nil
    }

    public func readProcessFootprint(pid: Int32) -> UInt64? { usage(pid)?.ri_phys_footprint }

    private func cwd(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = cString(info.pvi_cdir.vip_path)
        return path.isEmpty ? nil : path
    }

    private func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }

    // KERN_PROCARGS2: native Int32 argc, exec path, NUL padding, argv, envp.
    // Only skip padding once. Empty arguments inside argv consume one slot each.
    static func parseArguments(_ bytes: UnsafeRawBufferPointer) -> [String] {
        guard bytes.count > 4 else { return [] }
        let argc = Int(bytes.loadUnaligned(as: Int32.self))
        guard argc > 0, argc <= bytes.count - 4,
            let end = bytes[4...].firstIndex(of: 0)
        else { return [] }
        var cursor = end
        while cursor < bytes.count && bytes[cursor] == 0 { cursor += 1 }
        let ambiguous = cursor > end + 1
        var result: [String] = []
        for _ in 0..<argc {
            guard cursor < bytes.count, let next = bytes[cursor...].firstIndex(of: 0) else { return [] }
            // An empty argv[0] is indistinguishable from extra path padding.
            // Fail closed if shifting past it would admit an environment assignment.
            let argument = bytes[cursor..<next]
            if ambiguous, argument.first != UInt8(ascii: "-"), argument.contains(UInt8(ascii: "=")) {
                return []
            }
            result.append(String(decoding: argument, as: UTF8.self))
            cursor = next + 1
        }
        return result
    }

    private func arguments(_ pid: Int32, buffer: inout [UInt8]) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        return buffer.withUnsafeMutableBytes { raw in
            var length = raw.count
            guard sysctl(&mib, 3, raw.baseAddress, &length, nil, 0) == 0, length <= raw.count else { return [] }
            return Self.parseArguments(UnsafeRawBufferPointer(rebasing: raw[..<length]))
        }
    }

    private func status(_ code: UInt32) -> ProcessRunStatus {
        switch Int32(code) {
        case SRUN: .running
        case SSLEEP: .sleeping
        case SSTOP: .stopped
        case SZOMB: .zombie
        default: .unknown
        }
    }

    public func sampleProcesses(now: Date = Date()) -> [RawProcessInfo] {
        lock.withLock {
            let estimate = proc_listallpids(nil, 0)
            var pids = [Int32](repeating: 0, count: max(128, Int(estimate) + 128))
            let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.stride))
            guard count > 0 else { return [] }
            var next: [Int32: Entry] = [:]
            next.reserveCapacity(Int(count))
            var argsBuffer: [UInt8]? = nil
            var pathBuffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            for pid in pids.prefix(Int(count)) {
                guard let info = bsd(pid) else { continue }
                let sec = Int64(info.pbi_start_tvsec)
                let usec = Int32(info.pbi_start_tvusec)
                let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
                let path = String(decoding: pathBuffer.prefix(max(0, Int(length))), as: UTF8.self)
                let cached = previous[pid].flatMap { entry in
                    entry.row.startTimeSec == sec && entry.row.startTimeUsec == usec && entry.row.executablePath == path
                        ? entry : nil
                }
                let r = usage(pid)
                let cpu = UInt64(Double((r?.ri_user_time ?? 0) + (r?.ri_system_time ?? 0)) * nanosPerTick)
                var percent = 0.0
                if let cached, cached.row.rusageReadable, r != nil, cpu >= cached.row.cpuTimeNs,
                    now > cached.time
                {
                    percent = Double(cpu - cached.row.cpuTimeNs) / now.timeIntervalSince(cached.time) / 1e7
                }
                let resolvedArgv: [String]
                let argvNegativeUntil: Date?
                if let cached, !cached.row.argv.isEmpty {
                    resolvedArgv = cached.row.argv
                    argvNegativeUntil = nil
                } else if let until = cached?.argvNegativeUntil, now < until {
                    resolvedArgv = []
                    argvNegativeUntil = until
                } else {
                    if argsBuffer == nil {
                        argsBuffer = [UInt8](repeating: 0, count: Int(ARG_MAX))
                    }
                    resolvedArgv = arguments(pid, buffer: &argsBuffer!)
                    argvNegativeUntil = resolvedArgv.isEmpty ? now.addingTimeInterval(Self.negativeCacheTTL) : nil
                }
                let resolvedCwd: String?
                let cwdNegativeUntil: Date?
                if let cached, cached.row.cwd != nil {
                    resolvedCwd = cached.row.cwd
                    cwdNegativeUntil = nil
                } else if let until = cached?.cwdNegativeUntil, now < until {
                    resolvedCwd = nil
                    cwdNegativeUntil = until
                } else {
                    resolvedCwd = cwd(pid)
                    cwdNegativeUntil = resolvedCwd == nil ? now.addingTimeInterval(Self.negativeCacheTTL) : nil
                }
                let name = cString(info.pbi_name)
                let row = RawProcessInfo(
                    pid: pid, ppid: Int32(bitPattern: info.pbi_ppid),
                    pgid: Int32(bitPattern: info.pbi_pgid), sid: getsid(pid), tpgid: Int32(bitPattern: info.e_tpgid),
                    uid: info.pbi_uid, startTimeSec: sec, startTimeUsec: usec,
                    name: name.isEmpty ? cString(info.pbi_comm) : name, executablePath: path,
                    argv: resolvedArgv,
                    cwd: resolvedCwd,
                    physFootprintBytes: r?.ri_phys_footprint ?? 0, residentBytes: r?.ri_resident_size ?? 0,
                    cpuTimeNs: cpu, cpuPercent: percent, status: status(info.pbi_status), rusageReadable: r != nil)
                next[pid] = Entry(
                    row: row, time: now, argvNegativeUntil: argvNegativeUntil, cwdNegativeUntil: cwdNegativeUntil)
            }
            previous = next
            return next.values.map(\.row).sorted { $0.pid < $1.pid }
        }
    }
}

public final class TelemetryEngine: @unchecked Sendable {
    public let memorySampler: MacMemorySampler
    public let processSampler: ProcessSampler

    public init(memorySampler: MacMemorySampler = MacMemorySampler(), processSampler: ProcessSampler = ProcessSampler())
    {
        self.memorySampler = memorySampler
        self.processSampler = processSampler
    }

    public func start() { memorySampler.startMemoryPressureMonitor() }
    public func stop() { memorySampler.stopMemoryPressureMonitor() }

    public func captureSnapshot(frontmostAppPID: Int32? = nil) -> SystemSnapshot {
        let now = Date()
        return SystemSnapshot(
            timestamp: now, bootUUID: memorySampler.currentBootUUID(),
            memory: memorySampler.sampleMemory(), processes: processSampler.sampleProcesses(now: now),
            frontmostAppPID: frontmostAppPID)
    }
}
