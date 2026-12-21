import Foundation

public struct ProcessGraph: Sendable {
    public let byPid: [Int32: RawProcessInfo]
    public let childrenByPid: [Int32: [Int32]]

    public init(processes: [RawProcessInfo]) {
        byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { _, last in last })
        childrenByPid = Dictionary(grouping: byPid.values.filter { $0.pid != $0.ppid }, by: \.ppid)
            .mapValues { $0.map(\.pid).sorted() }
    }

    public func descendants(of rootPid: Int32) -> [Int32] {
        var queue = [rootPid]
        var seen: Set = [rootPid]
        var i = 0
        while i < queue.count {
            for child in childrenByPid[queue[i], default: []] where seen.insert(child).inserted {
                queue.append(child)
            }
            i += 1
        }
        return Array(queue.dropFirst())
    }

    public func ancestors(of pid: Int32) -> [Int32] {
        var result: [Int32] = []
        var seen: Set = [pid]
        var current = pid
        while let parent = byPid[current]?.ppid, byPid[parent] != nil, seen.insert(parent).inserted {
            result.append(parent)
            current = parent
        }
        return result
    }
}

struct ProcessRuleBook {
    struct Label {
        let name: String
        let subtitle: String
        let badge: SafetyBadge
        var category: ProcessCategory = .managed
        var bundle: String? = nil
    }

    private static let fixedExactNames: Set<String> = [
        "kernel_task", "launchd", "windowserver", "loginwindow", "mds", "mds_stores",
        "coreaudiod", "bluetoothd", "memlaneapp", "herdr-daemon",
    ]
    private static let fixedPrefixes = ["example-vpn", "example-edr"]
    private static let zenMainNames: Set<String> = ["zen", "zen browser", "zen-bin"]
    private static let buildTools: Set<String> = [
        "swift", "swiftc", "swift-frontend", "xcodebuild", "pytest", "pnpm", "cargo", "vite",
    ]

    static func fixed(_ p: RawProcessInfo) -> Bool {
        if p.pid <= 1 { return true }
        let name = p.name.lowercased()
        // 保护系统常驻、MemLane/herdr 自身及企业安全/VPN 守护进程
        return fixedExactNames.contains(name)
            || fixedPrefixes.contains(where: { name.hasPrefix($0) })
            || p.executablePath.localizedCaseInsensitiveContains("/ExampleVPN.app/")
            || (name == "herdr" && (p.argv.count <= 1 || p.argv.contains("server") || p.argv.contains("daemon") || p.argv.contains("--daemon")))
    }

    static func zenMain(_ p: RawProcessInfo) -> Bool {
        zenMainNames.contains(p.name.lowercased())
            && !p.argv.contains("-contentproc") && !headless(p)
    }

    static func headless(_ p: RawProcessInfo) -> Bool {
        let name = p.name.lowercased()
        return name.contains("playwright") || name.contains("headless")
            || p.argv.contains { $0.hasPrefix("--headless") || $0.localizedCaseInsensitiveContains("playwright") }
    }

    static func describe(_ p: RawProcessInfo, graph: ProcessGraph) -> Label {
        let name = p.name.lowercased()
        let path = p.executablePath.lowercased()
        let display = p.name.isEmpty ? "进程 \(p.pid)" : p.name
        if name.hasPrefix("chatapp") || path.contains("/chatapp.app/") || name.hasPrefix("chatapp")
            || path.contains("/chatapp.app/")
        {
            let args = p.argv.map { $0.lowercased() }
            let main = args.contains("--scene=main-window")
            let explorer = args.contains("--scene=doc-tab")
            let renderer = args.contains("--type=renderer") || (args.count > 1 && name.contains("renderer"))
            if !main && (explorer || renderer) {
                return Label(name: "桌面文档页", subtitle: "协作客户端 · 后台云文档页（可安全清理）", badge: .safeToClean)
            }
            if main || ["chatapp", "chatapp"].contains(name) {
                return Label(name: "协作客户端", subtitle: "协作客户端 · 主聊天窗口", badge: .suggestPin, bundle: "ChatApp:main")
            }
            return Label(name: display, subtitle: "协作客户端 · 辅助进程", badge: .suggestPin)
        }
        if zenMain(p) {
            return Label(name: "Zen", subtitle: "Zen 浏览器 · 主窗口与网页", badge: .suggestPin, bundle: "Zen")
        }
        if path.contains("/zen.app/") || name.hasPrefix("zen ") {
            return Label(name: display, subtitle: "Zen 浏览器 · GPU/媒体辅助", badge: .suggestPin, bundle: "Zen")
        }
        if name.contains("virtualization") || path.contains("com.apple.virtualization") {
            return Label(name: "虚拟机引擎", subtitle: "Docker / OrbStack 虚拟化进程", badge: .suggestPin, bundle: "Virtualization")
        }
        if name.contains("mcp") || p.argv.contains(where: { $0.localizedCaseInsensitiveContains("mcp") }) {
            return Label(name: display, subtitle: "MCP 工具服务器", badge: .safeToFreeze)
        }
        if headless(p) {
            return Label(name: display, subtitle: "无头浏览器 · 自动化任务", badge: .safeToFreeze)
        }
        if buildTools.contains(name) {
            return Label(name: name, subtitle: "构建或测试任务 · \(name)", badge: .safeToFreeze)
        }
        if let tool = p.argv.lazy.map({ ($0 as NSString).lastPathComponent.lowercased() }).first(where: buildTools.contains) {
            return Label(name: tool, subtitle: "构建或测试任务 · \(tool)", badge: .safeToFreeze)
        }
        let python = name.hasPrefix("python")
        if python || name == "node" || name == "nodejs" {
            let extensions = python ? ["py"] : ["js", "mjs", "cjs", "ts"]
            let file = p.argv.dropFirst().first { extensions.contains(($0 as NSString).pathExtension) }
            let parent = file.map { ($0 as NSString).deletingLastPathComponent } ?? ""
            let folder = ((parent.isEmpty || parent == "." ? p.cwd ?? "" : parent) as NSString).lastPathComponent
            let kind = python ? "Python 脚本" : "Node 脚本"
            return Label(
                name: file.map { ($0 as NSString).lastPathComponent } ?? display,
                subtitle: folder.isEmpty ? kind : "\(kind) · \(folder)", badge: .safeToFreeze)
        }
        let detached = p.ppid == 1 || (p.ppid > 1 && graph.byPid[p.ppid] == nil)
        let large = p.physFootprintBytes >= 512 * 1024 * 1024 && p.cpuPercent < 1
        if (detached || large) && !path.contains(".app/") {
            return Label(
                name: display, subtitle: large ? "后台进程 · 内存占用较高" : "孤儿进程 · 父进程已退出或不可见",
                badge: .safeToFreeze, category: .orphan)
        }
        return Label(name: display, subtitle: "应用或后台服务", badge: .suggestPin)
    }
}
