import XCTest

@testable import MemLaneCore

final class TelemetryAndInterpreterTests: XCTestCase {
    func testNativeSampling() throws {
        let engine = TelemetryEngine()
        engine.start()
        defer { engine.stop() }
        let snapshot = engine.captureSnapshot(frontmostAppPID: getpid())
        XCTAssertFalse(snapshot.bootUUID.isEmpty)
        XCTAssertGreaterThan(snapshot.memory.pageSize, 0)
        XCTAssertGreaterThan(snapshot.memory.totalPhysicalBytes, 0)
        XCTAssertGreaterThan(snapshot.memory.effectiveUsedBytes, 0)
        XCTAssertGreaterThan(snapshot.memory.diskDataTotalBytes, 0)
        XCTAssertEqual(snapshot.frontmostAppPID, getpid())
        let sampler = engine.processSampler
        let row = try XCTUnwrap(snapshot.processes.first { $0.pid == getpid() })
        XCTAssertTrue(row.rusageReadable)
        XCTAssertGreaterThan(row.physFootprintBytes, 0)
        XCTAssertGreaterThan(row.residentBytes, 0)
        XCTAssertGreaterThan(sampler.readProcessFootprint(pid: getpid()) ?? 0, 0)
        let identity = row.identity(bootUUID: snapshot.bootUUID)
        XCTAssertEqual(sampler.probeProcessIdentity(pid: getpid(), bootUUID: snapshot.bootUUID), identity)
        XCTAssertTrue(sampler.isProcessAlive(identity: identity, currentBootUUID: snapshot.bootUUID))
        XCTAssertFalse(sampler.isProcessAlive(identity: identity, currentBootUUID: "different"))
        let second = try XCTUnwrap(
            sampler.sampleProcesses(now: snapshot.timestamp.addingTimeInterval(1)).first { $0.pid == getpid() })
        XCTAssertGreaterThan(second.cpuPercent, 0)
        XCTAssertEqual(second.cpuPercent, Double(second.cpuTimeNs - row.cpuTimeNs) / 1e7, accuracy: 0.001)
    }

    func testArgumentBoundary() {
        func parse(_ argc: Int32, _ tail: String) -> [String] {
            let data = withUnsafeBytes(of: argc) { Array($0) } + Array(tail.utf8)
            return data.withUnsafeBytes(ProcessSampler.parseArguments)
        }
        XCTAssertEqual(parse(3, "/bin/x\0\0x\0\0last\0ENV=sentinel\0"), ["x", "", "last"])
        XCTAssertEqual(parse(1, "/bin/x\0x\0ENV=sentinel\0"), ["x"])
        XCTAssertTrue(parse(1, "/x\0\0ENV=sentinel\0").isEmpty)
        XCTAssertTrue(parse(2, "/x\0\0arg\0ENV=sentinel\0").isEmpty)
        XCTAssertTrue(parse(0, "/x\0ENV=test\0").isEmpty)
        XCTAssertTrue(parse(2, "/x\0x\0broken").isEmpty)
        XCTAssertTrue(parse(.max, "/x\0").isEmpty)
    }
}

extension TelemetryAndInterpreterTests {
    @MainActor
    func testHerdrCLI() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        func install(_ script: String) throws {
            try ("#!/bin/sh\n" + script).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        let adapter = HerdrAdapter(herdrBinaryPath: url.path)
        try install(
            """
            case "$*" in
            "api snapshot") exit 1 ;;
            "agent list") echo '{"result":{"agents":[{"pane_id":"a","agent":"Claude","tokens":{"title":"1"},"terminal_title_stripped":"Project","status":"idle"}]}}' ;;
            "pane process-info --pane a") echo '{"result":{"shell_pid":22,"foreground_process_group_id":23,"foreground_processes":[{"pid":24}]}}' ;;
            esac
            """)
        let first = await adapter.poll()
        let session = try XCTUnwrap(first.sessions.first)
        XCTAssertEqual(session.title, "Project")
        XCTAssertEqual(session.shellPid, 22)
        XCTAssertEqual(session.foregroundPids, [24])
        XCTAssertEqual(session.foregroundPgid, 23)
        XCTAssertNotNil(session.observedIdleSince)
        try install(
            """
            case "$*" in
            "api snapshot") echo '{"result":{"snapshot":{"agents":[{"pane_id":"a","agent":"Claude","tokens":{"title":"New"},"status":"done"}]}}}' ;;
            "pane process-info --pane a") echo '{"result":{"shell_pid":22}}' ;;
            esac
            """)
        let cached = await adapter.poll()
        XCTAssertEqual(cached.sessions, first.sessions)
        let updated = await adapter.poll(force: true)
        XCTAssertEqual(updated.sessions.first?.observedIdleSince, session.observedIdleSince)
        XCTAssertEqual(updated.sessions.first?.title, "New")
        try install(
            """
            case "$*" in
            "api snapshot") echo '{"result":{"snapshot":{"agents":[{"pane_id":"a","agent":"Claude","session_id":"other","status":"idle"}]}}}' ;;
            "pane process-info --pane a") echo '{"result":{"shell_pid":22}}' ;;
            esac
            """)
        let changed = await adapter.poll(force: true)
        XCTAssertGreaterThan(
            try XCTUnwrap(changed.sessions.first?.observedIdleSince), try XCTUnwrap(session.observedIdleSince))
        try install("exec /bin/sleep 8")
        let start = ContinuousClock.now
        let failed = await adapter.poll(force: true)
        XCTAssertFalse(failed.available)
        XCTAssertTrue(failed.sessions.isEmpty)
        XCTAssertLessThan(start.duration(to: .now), .seconds(5))
    }
}

extension TelemetryAndInterpreterTests {
    private func process(_ pid: Int32, _ parent: Int32, _ name: String, _ args: [String]? = [], bytes: UInt64 = 100)
        -> RawProcessInfo
    {
        RawProcessInfo(
            pid: pid, ppid: parent, pgid: pid, sid: 2, tpgid: 2, uid: 501,
            startTimeSec: 12, startTimeUsec: 3, name: name, executablePath: "/bin/" + name,
            argv: args.map { [name] + $0 } ?? [], cwd: "/work", physFootprintBytes: bytes, residentBytes: 10,
            cpuTimeNs: 2, cpuPercent: 0, status: .running, rusageReadable: true)
    }

    private func snapshot(_ processes: [RawProcessInfo], total: UInt64 = 1000, used: UInt64 = 600) -> SystemSnapshot {
        SystemSnapshot(
            timestamp: Date(), bootUUID: "boot",
            memory: SystemMemoryMetrics(
                totalPhysicalBytes: total, activeBytes: 0, wiredBytes: 0, compressedBytes: 0, inactiveBytes: 0,
                freeBytes: 0, purgeableBytes: 0, effectiveUsedBytes: used, swapTotalBytes: 0, swapUsedBytes: 0,
                swapFreeBytes: 0, diskDataAvailableBytes: 0, diskDataTotalBytes: 0, pressureLevel: .normal,
                pageSize: 16384), processes: processes)
    }

    private var offline: HerdrPollResult { .init(available: false, sessions: []) }

    func testRendererAndPins() throws {
        let rows = [
            process(10, 1, "Browser", ["--type=renderer"]),
            process(11, 10, "Example Helper (Renderer)", nil),
        ]
        let input = snapshot(rows)
        let interpreter = ProcessInterpreter()
        let groups = interpreter.interpret(snapshot: input, herdr: offline, pinRules: [], selfPid: 99).groups
        XCTAssertEqual(groups.count, 2)
        for group in groups {
            XCTAssertEqual(group.safetyBadge, .suggestPin)
            XCTAssertFalse(group.defaultSelectedForCleanup)
            XCTAssertFalse(group.canTerminate)
        }
        let rules = [
            PinRule(kind: .commandOrPath, matchValue: "--type=renderer", displayName: "renderer"),
            try XCTUnwrap(groups.last?.suggestedPinRule),
        ]
        let pinned = interpreter.interpret(snapshot: input, herdr: offline, pinRules: rules, selfPid: 99).groups
        XCTAssertEqual(pinned.map(\.matchedPinRuleId), rules.map(\.id))
        XCTAssertTrue(pinned.allSatisfy { $0.isPinned && !$0.canTerminate && !$0.defaultSelectedForCleanup })
    }

    func testRedactionBeforePreviewLimit() throws {
        for args in [[#"{"password":"private"}"#], ["--token=private"], ["--api-key", "private value"], ["--password", "private"],
                     ["-H", "Authorization: Bearer private"], ["API_KEY=private"], ["--access-token", "private"],
                     ["https://private:" + String(repeating: "x", count: 300) + "@example.com/path"]] {
            let row = process(10, 1, "tool", args)
            let result = ProcessInterpreter().interpret(snapshot: snapshot([row]), herdr: offline, pinRules: [])
            let preview = try XCTUnwrap(result.groups.first?.commandLinePreview)
            XCTAssertFalse(preview.contains("private"))
            XCTAssertTrue(preview.contains("[redacted]"))
            XCTAssertTrue(row.commandLine.contains("private"))
        }
        XCTAssertEqual(process(10, 1, "tool", ["--help"]).commandLinePreview, "tool --help")
    }

    func testPaneTreeAndFixedPrecedence() throws {
        let rows = [
            process(10, 1, "zsh"), process(11, 10, "claude"), process(12, 11, "node", ["mcp"]),
            process(13, 1, "python"), process(14, 13, "child"), process(15, 10, "example-edr"),
            process(16, 10, "Browser", ["--type=renderer"], bytes: 0),
        ]
        let session = HerdrAgentSession(
            paneId: "p", workspaceId: "w", tabId: "t", agent: "Claude",
            status: "idle", title: "Project", cwd: "/", focused: false, contextSummary: "35%",
            shellPid: 10, foregroundPids: [11, 13])
        let herdr = HerdrPollResult(available: true, sessions: [session])
        let interpreter = ProcessInterpreter(protectedProcessNames: ["Example-EDR"])
        let result = interpreter.interpret(
            snapshot: snapshot(rows), herdr: herdr, pinRules: [], suspendedPids: [12], selfPid: 99)
        let group = try XCTUnwrap(result.groups.first { $0.category == .agent })
        XCTAssertEqual(group.memberPids.sorted(), [10, 11, 12, 13, 14])
        XCTAssertEqual(group.displayName, "Claude · Project")
        XCTAssertTrue(["idle", "35%", "4 个子进程"].allSatisfy(group.subtitle.contains))
        XCTAssertTrue(group.canFreeze)
        XCTAssertFalse(group.canTerminate)
        XCTAssertEqual(group.totalFootprintBytes, 500)
        XCTAssertTrue(group.isSuspendedByMemLane)
        XCTAssertEqual(result.groups.first { $0.rootPid == 15 }?.category, .fixed)
        let pin = try XCTUnwrap(group.suggestedPinRule)
        XCTAssertEqual(pin.kind, .herdrPane)
        let pinned = interpreter.interpret(snapshot: snapshot(rows), herdr: herdr, pinRules: [pin], selfPid: 99)
        XCTAssertEqual(pinned.segments.pinnedBytes, 500)
        let protected = interpreter.interpret(snapshot: snapshot(rows), herdr: herdr, pinRules: [pin], selfPid: 12)
        XCTAssertEqual(Set(protected.groups.filter { $0.category == .fixed }.map(\.rootPid)), [10, 11, 12, 15])
    }

    func testGraphCycleAndRules() {
        let cycle = ProcessGraph(processes: [process(10, 11, "a"), process(11, 10, "b")])
        XCTAssertEqual(cycle.descendants(of: 10), [11])
        XCTAssertEqual(cycle.ancestors(of: 10), [11])
        let rows = [
            process(10, 1, "zen"), process(11, 10, "plugin-container"), process(12, 1, "chromium", ["--headless=new"]),
            process(13, 1, "python3", ["/src/project/test.py"]), process(14, 1, "node", ["mcp-server"]),
            process(15, 1, "cargo"), process(16, 1, "helper"), process(17, 1, "node", ["main.js"]),
        ]
        let groups = ProcessInterpreter().interpret(snapshot: snapshot(rows), herdr: offline, pinRules: [], selfPid: 99)
            .groups
        XCTAssertEqual(groups.first?.memberPids, [10, 11])
        XCTAssertEqual(groups.first?.safetyBadge, .suggestPin)
        XCTAssertTrue(groups.contains { $0.rootPid == 12 && $0.canFreeze })
        XCTAssertTrue(groups.contains { $0.displayName == "test.py" && $0.subtitle.contains("project") })
        XCTAssertTrue(groups.contains { $0.subtitle.contains("MCP") })
        XCTAssertTrue(groups.contains { $0.subtitle.contains("构建") })
        XCTAssertTrue(groups.contains { $0.category == .orphan })
        XCTAssertTrue(groups.contains { $0.displayName == "main.js" })
    }

    func testProtectedProcessesAndMissingArguments() {
        let names = [
            "kernel_task", "launchd", "WindowServer", "loginwindow", "mds", "mds_stores",
            "example-vpn", "example-edr", "configd", "securityd", "coreaudiod", "bluetoothd", "MemLaneApp",
        ]
        var rows = names.enumerated().map { process(Int32($0.offset + 20), 1, $0.element) }
        rows.append(process(50, 1, "herdr", ["daemon"]))
        rows.append(process(51, 1, "Example Helper (Renderer)", nil))
        let interpreter = ProcessInterpreter(protectedProcessNames: ["example-vpn", "example-edr"])
        let result = interpreter.interpret(snapshot: snapshot(rows), herdr: offline, pinRules: [], selfPid: 99)
        XCTAssertEqual(result.groups.filter { $0.category == .fixed }.count, names.count + 1)
        XCTAssertTrue(result.cleanupCandidates.isEmpty)
        XCTAssertTrue(result.groups.allSatisfy { !$0.canFreeze && !$0.defaultSelectedForCleanup })
    }

    func testMemoryClosure() {
        let pin = PinRule(kind: .commandOrPath, matchValue: "pinned", displayName: "P")
        func segments(_ total: UInt64, _ used: UInt64, _ bytes: UInt64) -> MemorySegmentBreakdown {
            let rows = [
                process(1, 0, "launchd", bytes: bytes), process(2, 1, "pinned", bytes: bytes),
                process(3, 1, "node", bytes: bytes),
            ]
            return ProcessInterpreter().interpret(
                snapshot: snapshot(rows, total: total, used: used),
                herdr: offline, pinRules: [pin], selfPid: 99
            ).segments
        }
        let scaled = segments(500, 150, 100)
        XCTAssertEqual(
            [scaled.fixedBytes, scaled.pinnedBytes, scaled.managedBytes, scaled.reserveBytes], [50, 50, 50, 350])
        XCTAssertEqual(scaled.unattributedResidualBytes, 150)
        for total: UInt64 in [0, 1, 500, .max] {
            for used: UInt64 in [0, 1, 200, 700, .max] {
                for size: UInt64 in [0, 1, 100, .max] {
                    let bar = segments(total, used, size)
                    XCTAssertEqual(bar.fixedBytes + bar.pinnedBytes + bar.managedBytes + bar.reserveBytes, total)
                    XCTAssertEqual(bar.reserveBytes, total - min(total, used))
                    XCTAssertGreaterThanOrEqual(bar.unattributedResidualBytes, 0)
                }
            }
        }
    }
}
