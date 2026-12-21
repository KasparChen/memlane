import Darwin
import Foundation

public final class MacMemorySampler: @unchecked Sendable {
    private let lock = NSLock()
    private var monitor: DispatchSourceMemoryPressure?
    private var pressure = MemoryPressureLevel.normal
    private var generation = UUID()

    public init() {}

    public func startMemoryPressureMonitor(onChange: (@Sendable (MemoryPressureLevel) -> Void)? = nil) {
        lock.withLock {
            monitor?.cancel()
            let token = UUID()
            generation = token
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical])
            monitor = source
            source.setEventHandler { [weak self] in
                guard let self else { return }
                let level = lock.withLock { () -> MemoryPressureLevel? in
                    guard generation == token, let event = monitor?.data else { return nil }
                    pressure = event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal
                    return pressure
                }
                if let level { onChange?(level) }
            }
            source.activate()
        }
    }

    public func stopMemoryPressureMonitor() {
        lock.withLock {
            monitor?.cancel()
            monitor = nil
        }
    }

    deinit { stopMemoryPressureMonitor() }

    // A sandbox may deny the boot UUID. Never reuse persisted identities
    // across launches when neither kernel identifier is accessible.
    private static let resolvedBootUUID: String = {
        var bytes = [UInt8](repeating: 0, count: 128)
        var size = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0, bytes[0] != 0 else {
            var boot = timeval()
            size = MemoryLayout.size(ofValue: boot)
            guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else {
                return "local-" + UUID().uuidString
            }
            return "boot-\(boot.tv_sec).\(boot.tv_usec)"
        }
        return String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
    }()

    public func currentBootUUID() -> String { Self.resolvedBootUUID }

    public func sampleMemory() -> SystemMemoryMetrics {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var page: vm_size_t = 0
        if host_page_size(host, &page) != KERN_SUCCESS { page = vm_size_t(getpagesize()) }
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.size)
        withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                _ = host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        func bytes(_ pages: UInt32) -> UInt64 { UInt64(pages) * UInt64(page) }
        var total = ProcessInfo.processInfo.physicalMemory
        var size = MemoryLayout.size(ofValue: total)
        sysctlbyname("hw.memsize", &total, &size, nil, 0)
        var swap = xsw_usage()
        size = MemoryLayout.size(ofValue: swap)
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        var disk = statfs()
        statfs("/System/Volumes/Data", &disk)
        let active = bytes(vm.active_count)
        let wired = bytes(vm.wire_count)
        let compressed = bytes(vm.compressor_page_count)
        let currentPressure = lock.withLock { () -> MemoryPressureLevel in
            if monitor != nil { return pressure }
            var rawLevel: Int32 = 1
            var levelSize = MemoryLayout.size(ofValue: rawLevel)
            guard sysctlbyname("kern.memorystatus_vm_pressure_level", &rawLevel, &levelSize, nil, 0) == 0 else {
                return pressure
            }
            if rawLevel >= 4 { return .critical }
            if rawLevel >= 2 { return .warning }
            return .normal
        }
        return SystemMemoryMetrics(
            totalPhysicalBytes: total, activeBytes: active, wiredBytes: wired,
            compressedBytes: compressed, inactiveBytes: bytes(vm.inactive_count), freeBytes: bytes(vm.free_count),
            purgeableBytes: bytes(vm.purgeable_count), effectiveUsedBytes: min(total, active + wired + compressed),
            swapTotalBytes: swap.xsu_total, swapUsedBytes: swap.xsu_used, swapFreeBytes: swap.xsu_avail,
            diskDataAvailableBytes: disk.f_bavail * UInt64(disk.f_bsize),
            diskDataTotalBytes: disk.f_blocks * UInt64(disk.f_bsize),
            pressureLevel: currentPressure, pageSize: UInt64(page))
    }
}
