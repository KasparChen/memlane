import Darwin
import os
import XCTest

@testable import MemLaneCore

private final class Fixture {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("ml-\(UUID().uuidString.prefix(12))")
  let store: StateStore
  init() throws {
    store = StateStore(
      paths: MemLanePaths(configDir: root.appendingPathComponent("cfg"), stateDir: root))
    try store.paths.ensureDirectories()
  }
  deinit { try? FileManager.default.removeItem(at: root) }
}

private struct Signals: ProcessSignalControlling {
  var boot = "boot"
  var verify: @Sendable (ProcessIdentity) -> Bool = { $0.startTimeUsec == 42 }
  var send: @Sendable (Int32, Int32) -> Int32 = { _, _ in 0 }
  func currentBootUUID() -> String { boot }
  func verifyIdentity(_ identity: ProcessIdentity) -> Bool { verify(identity) }
  func sendSignal(_ signal: Int32, to pid: Int32) -> Int32 { send(signal, pid) }
}

private func identity(_ pid: Int32, boot: String = "boot", usec: Int32 = 42) -> ProcessIdentity {
  ProcessIdentity(pid: pid, startTimeSec: 100, startTimeUsec: usec, bootUUID: boot)
}

final class SchedulerAndRecoveryTests: XCTestCase, @unchecked Sendable {
  func testStore() throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let store = fixture.store
    let paths = store.paths
    let pins = [
      PinRule(
        kind: .herdrPane, matchValue: "a", displayName: "pane",
        createdAt: Date(timeIntervalSince1970: 0))
    ]
    try Data(#"{"protectedProcessNames":["example-vpn"]}"#.utf8).write(to: paths.configFile)
    XCTAssertEqual(store.loadConfig().protectedProcessNames, ["example-vpn"])
    try store.saveConfig(.init())
    let before = try FileManager.default.attributesOfItem(atPath: paths.configFile.path)
    try store.saveConfig(.init(mode: .focusCoexist))
    XCTAssertNotEqual(
      before[.systemFileNumber] as? NSNumber,
      try FileManager.default.attributesOfItem(atPath: paths.configFile.path)[.systemFileNumber]
        as? NSNumber)
    try store.savePins(pins)
    try store.saveSuspended([])
    try store.saveHibernated([])
    try store.saveJobProfiles([:])
    XCTAssertEqual(store.loadConfig().mode, .focusCoexist)
    XCTAssertEqual(store.loadPins(), pins)
    XCTAssertTrue(
      try String(contentsOf: paths.pinsFile, encoding: .utf8).contains("1970-01-01T00:00:00Z"))
    for file in [
      paths.configFile, paths.pinsFile, paths.suspendedFile, paths.hibernatedFile,
      paths.jobProfilesFile,
    ] {
      XCTAssertEqual(
        try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int,
        0o600)
    }
  }

  func testWAL() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let store = fixture.store
    let controller = Signals { id in
      id.startTimeUsec == 42
    } send: { signal, pid in
      XCTAssertEqual(pid, 10)
      if signal == SIGSTOP { XCTAssertEqual(store.loadSuspended().first?.state, .pendingStop) }
      return signal == SIGCONT ? -1 : 0
    }
    let journal = RecoveryJournal(store: store, signalController: controller)
    _ = try await journal.suspendGroup(
      id: "a", groupName: "a", members: [identity(10)], reason: "", footprintBytes: 1)
    XCTAssertEqual(store.loadSuspended().first?.state, .stopped)
    try await journal.recordPendingStop(
      .init(
        id: "b", groupName: "b", state: .pendingStop,
        members: [identity(11, boot: "previous"), identity(12, usec: 43)], reason: "",
        footprintAtStopBytes: 1))
    let outcome = try await RecoveryJournal(store: store, signalController: controller).recoverAll()
    XCTAssertEqual(outcome.skippedStalePids, [11, 12])
    XCTAssertEqual(outcome.failedPids, [10])
    XCTAssertEqual(store.loadSuspended().map(\.state), [.pendingCont])
    let retry = try await RecoveryJournal(store: store, signalController: Signals()).recoverAll()
    XCTAssertEqual(retry.recoveredPids, [10])
    XCTAssertTrue(store.loadSuspended().isEmpty)
  }

  func testChildStopAndContinue() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let file = fixture.root.appendingPathComponent("output")
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sh")
    child.arguments = [
      "-c", #"i=0; while [ "$i" -lt 30 ]; do echo "$i"; i=$((i+1)); sleep 0.03; done > "$1""#,
      "writer", file.path,
    ]
    try child.run()
    let pid = child.processIdentifier
    defer {
      if child.isRunning {
        _ = Darwin.kill(pid, SIGCONT)
        child.terminate()
      }
    }
    let darwin = DarwinProcessSignalController()
    let info = try XCTUnwrap(DarwinProcessSignalController.info(pid))
    let uuid = darwin.currentBootUUID()
    // A sandbox may deny kern.bootsessionuuid. Only the spawned child can receive signals here.
    let controller: any ProcessSignalControlling =
      uuid.isEmpty
      ? Signals(
        verify: { id in
          guard id.pid == pid, let current = DarwinProcessSignalController.info(pid) else {
            return false
          }
          return current.pbi_start_tvsec == id.startTimeSec
            && current.pbi_start_tvusec == id.startTimeUsec
        }, send: { signal, target in target == pid ? darwin.sendSignal(signal, to: target) : -1 })
      : darwin
    let member = ProcessIdentity(
      pid: pid, startTimeSec: Int64(info.pbi_start_tvsec),
      startTimeUsec: Int32(info.pbi_start_tvusec), bootUUID: controller.currentBootUUID())
    let journal = RecoveryJournal(store: fixture.store, signalController: controller)
    try await Task.sleep(for: .milliseconds(150))
    _ = try await journal.suspendGroup(
      id: "child", groupName: "writer", members: [member], reason: "", footprintBytes: 0)
    try await Task.sleep(for: .milliseconds(60))
    let partial = try Data(contentsOf: file)
    XCTAssertFalse(partial.isEmpty)
    XCTAssertEqual(DarwinProcessSignalController.info(pid)?.pbi_status, UInt32(SSTOP))
    try await Task.sleep(for: .milliseconds(120))
    XCTAssertEqual(try Data(contentsOf: file), partial)
    let result = try await RecoveryJournal(store: fixture.store, signalController: controller)
      .recoverAll()
    XCTAssertEqual(result.recoveredPids, [pid])
    for _ in 0..<100 where child.isRunning { try await Task.sleep(for: .milliseconds(50)) }
    XCTAssertFalse(child.isRunning)
    XCTAssertEqual(
      try String(contentsOf: file, encoding: .utf8), (0..<30).map { "\($0)\n" }.joined())
  }
}

private func background<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
  try await withCheckedThrowingContinuation { continuation in
    DispatchQueue.global().async { continuation.resume(with: Result { try body() }) }
  }
}

private func pairedClient(_ server: BrokerServer) async throws -> BrokerClient {
  var fd: [Int32] = [-1, -1]
  guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fd) == 0 else { throw socketError() }
  let client = try UnixStream(fd[0])
  try client.timeout(6)
  await server.attach(try UnixStream(fd[1]))
  return BrokerClient(connect: { client })
}

extension SchedulerAndRecoveryTests {
  func testBrokerListener() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    try fixture.store.saveConfig(.init(maxBrokerConcurrencyOverride: 1))
    let server = BrokerServer(
      paths: fixture.store.paths, store: fixture.store, signalController: Signals())
    do { try await server.start() } catch let error as POSIXError where error.code == .EPERM {
      throw XCTSkip("沙箱禁止 bind(AF_UNIX)，连接后的协议另用 socketpair 实测")
    }
    let path = fixture.store.paths.socketPath
    XCTAssertEqual(
      try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
    let client = BrokerClient(socketPath: path)
    let available = try await background { client.isServerAvailable() }
    XCTAssertTrue(available)
    try await exerciseQueue(server, fixture, path: path)
    await server.stop()
    XCTAssertFalse(FileManager.default.fileExists(atPath: path))
  }

  func testBrokerQueue() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    try fixture.store.saveConfig(.init(maxBrokerConcurrencyOverride: 1))
    let server = BrokerServer(
      paths: fixture.store.paths, store: fixture.store, signalController: Signals())
    try await exerciseQueue(server, fixture, path: nil)
    await server.stop()
  }

  private func exerciseQueue(_ server: BrokerServer, _ fixture: Fixture, path: String?) async throws
  {
    func connect() async throws -> BrokerClient {
      if let path { return BrokerClient(socketPath: path) }
      return try await pairedClient(server)
    }
    func acquire(_ id: String, _ position: Int) async throws -> Task<BrokerLeaseSession, Error> {
      let client = try await connect()
      let task = Task {
        try await background {
          try client.acquireLease(
            jobId: id, label: id, commandKey: "build", estimatedMB: 1, holderPid: 10,
            holderStartSec: 100, holderStartUsec: 42
          ) { XCTAssertEqual($0, position) }
        }
      }
      for _ in 0..<200 {
        let jobs = await server.snapshot()
        if (jobs.running + jobs.queued).contains(where: { $0.id == id }) {
          XCTAssertEqual(jobs.running.count, 1)
          return task
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTFail("任务未进入队列 \(id)")
      return task
    }
    func request(_ op: String, _ id: String? = nil) async throws -> BrokerResponse {
      let client = try await connect()
      return try await background { try client.sendOneShot(.init(op: op, jobId: id)) }
    }
    var fifo = [Task<BrokerLeaseSession, Error>]()
    for position in 0..<4 {
      fifo.append(try await acquire("fifo-\(position)", position))
    }
    for (position, task) in fifo.enumerated() {
      let lease = try await task.value
      let jobs = await server.snapshot()
      XCTAssertEqual(jobs.running.map(\.id), ["fifo-\(position)"])
      XCTAssertEqual(jobs.queued.count, 3 - position)
      try await background { lease.release(peakFootprintBytes: nil) }
    }

    let a = try await acquire("a", 0).value
    let b = try await acquire("b", 1)
    let c = try await acquire("c", 2)
    let d = try await acquire("d", 3)
    let status = try await request("status")
    XCTAssertEqual(status.statusPayload?.queuedJobs.map(\.id), ["b", "c", "d"])
    let foreign = try await request("release", "a")
    XCTAssertFalse(foreign.ok)
    let promoted = try await request("promote", "d")
    XCTAssertTrue(promoted.ok)
    let after = await server.snapshot()
    XCTAssertEqual(after.queued.map(\.id), ["d", "b", "c"])
    let cancelled = try await request("cancel", "c")
    XCTAssertTrue(cancelled.ok)
    do {
      _ = try await c.value
      XCTFail("已取消任务获得租约")
    } catch let error as POSIXError { XCTAssertEqual(error.code, .ECANCELED) }
    a.close()
    let next = try await d.value
    let heartbeat = try await request("heartbeat", "d")
    XCTAssertTrue(heartbeat.ok)
    try await background { next.release(peakFootprintBytes: 123) }
    let last = try await b.value
    XCTAssertEqual(fixture.store.loadJobProfiles()["build"]?.peakFootprintBytes, 123)
    try await background { last.release(peakFootprintBytes: nil) }
    let final = await server.snapshot()
    XCTAssertTrue(final.running.isEmpty && final.queued.isEmpty)
    await server.setRecoverHandler {
      .init(recoveredPids: [10], skippedStalePids: [], failedPids: [])
    }
    let recovery = try await request("recover")
    XCTAssertTrue(recovery.ok)
  }
}

private func snapshot(_ groups: [InterpretedGroup], used: UInt64 = 90, red: Bool = false)
  -> InterpretedSnapshot
{
  let memory = SystemMemoryMetrics(
    totalPhysicalBytes: 100, activeBytes: 0, wiredBytes: 0, compressedBytes: 0, inactiveBytes: 0,
    freeBytes: 0, purgeableBytes: 0, effectiveUsedBytes: used, swapTotalBytes: 100,
    swapUsedBytes: red ? 92 : 0, swapFreeBytes: 0, diskDataAvailableBytes: (red ? 14 : 15) << 30,
    diskDataTotalBytes: 100 << 30, pressureLevel: red ? .critical : .normal, pageSize: 4096)
  return InterpretedSnapshot(
    timestamp: Date(), bootUUID: "boot", memory: memory,
    segments: .init(
      totalPhysicalBytes: 100, effectiveUsedBytes: used, fixedBytes: 10, pinnedBytes: 5,
      managedBytes: 50, reserveBytes: 20, unattributedResidualBytes: 0), groups: groups,
    herdrAvailable: true)
}

private func group(
  _ pid: Int32, session: HerdrAgentSession? = nil, members: [Int32]? = nil, pinned: Bool = false
) -> InterpretedGroup {
  let ids = members ?? [pid]
  return InterpretedGroup(
    id: String(pid), displayName: "task", subtitle: "",
    category: session == nil ? .managed : .agent, safetyBadge: .safeToFreeze,
    totalFootprintBytes: UInt64(pid), cpuPercent: 0, rootPid: pid, memberPids: ids,
    memberIdentities: ids.map { identity($0) }, pgids: [], isPinned: pinned, matchedPinRuleId: nil,
    isFocused: false, isSuspendedByMemLane: false, canFreeze: true, canTerminate: true,
    defaultSelectedForCleanup: false, agentSession: session, executablePath: "/bin/worker",
    commandLinePreview: "worker", cwd: nil, suggestedPinRule: nil, childCount: 0)
}

private func raw(
  _ pid: Int32, parent: Int32 = 1, name: String = "worker", foreground: Bool = false,
  status: ProcessRunStatus = .running
) -> RawProcessInfo {
  RawProcessInfo(
    pid: pid, ppid: parent, pgid: pid, sid: pid, tpgid: foreground ? pid : -1, uid: geteuid(),
    startTimeSec: 100, startTimeUsec: 42, name: name, executablePath: name, argv: [], cwd: nil,
    physFootprintBytes: 1, residentBytes: 1, cpuTimeNs: 0, cpuPercent: 0, status: status,
    rusageReadable: true)
}

private func session(
  agent: String = "claude", focused: Bool = false, status: String = "idle", idle: Double = 900
) -> HerdrAgentSession {
  HerdrAgentSession(
    paneId: "pane1", workspaceId: "w", tabId: "t", agent: agent, status: status, title: "session",
    cwd: "/", focused: focused, sessionId: "abc", shellPid: 992002,
    observedIdleSince: Date(timeIntervalSince1970: 1000 - idle))
}

extension SchedulerAndRecoveryTests {
  func testPolicyAndRotation() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let journal = RecoveryJournal(store: fixture.store, signalController: Signals())
    let queue = OSSupervisorQueue(journal: journal, signalController: Signals())
    let config = MemLaneConfig(
      hysteresisStableSeconds: 5, maxOSFreezeSeconds: 20, minRunningManagedSlots: 1)
    func tick(_ time: Double, _ used: UInt64 = 90, red: Bool = false) async -> Set<String> {
      let s = snapshot([group(101), group(102)], used: used, red: red)
      let e = PolicyEngine.evaluate(memory: s.memory, segments: s.segments, config: config)
      XCTAssertEqual(e.redlineReasons.count, red ? 3 : 0)
      XCTAssertEqual(e.availableTaskBudgetBytes, 65)
      _ = await queue.tick(
        snapshot: s, rawProcesses: [raw(101), raw(102)], config: config, evaluation: e, selfPid: 99,
        now: Date(timeIntervalSince1970: time))
      return await journal.suspendedGroupIds()
    }
    let first = await tick(0)
    XCTAssertTrue(first.isEmpty)
    let second = await tick(1)
    XCTAssertEqual(second, ["102"])
    let minSlots = await tick(2)
    XCTAssertEqual(minSlots, ["102"])
    _ = await tick(3, 70)
    let unstable = await tick(7, 70)
    XCTAssertEqual(unstable, ["102"])
    _ = await tick(8, 75)
    let reset = await tick(10, 70)
    XCTAssertEqual(reset, ["102"])
    let stable = await tick(15, 70)
    XCTAssertTrue(stable.isEmpty)
    _ = await tick(16, 70, red: true)
    let red = await tick(17, 70, red: true)
    XCTAssertEqual(red, ["101"])
    let rotated = await tick(37)
    XCTAssertTrue(rotated.isEmpty)
    let next = await tick(38)
    XCTAssertEqual(next, ["102"])
  }

  func testTargetSafety() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let journal = RecoveryJournal(store: fixture.store, signalController: Signals())
    let queue = OSSupervisorQueue(journal: journal, signalController: Signals())
    let rawProcesses = [
      raw(1), raw(90, parent: 91), raw(91), raw(92, name: "-zsh"), raw(93, name: "herdr"),
      raw(94, foreground: true), raw(95, status: .stopped), raw(96), raw(97),
    ]
    let g = group(96, session: session(status: "working"), members: rawProcesses.map(\.pid))
    let stopped = await queue.manualFreeze(group: g, rawProcesses: rawProcesses, selfPid: 90)
    XCTAssertTrue(stopped)
    let pids = await journal.suspendedPids()
    XCTAssertEqual(pids, [97])
    let skipped = await queue.manualTerminate(
      groups: [group(96, pinned: true)], rawProcesses: rawProcesses, selfPid: 90)
    XCTAssertEqual(skipped.skippedCount, 1)
  }

  func testHibernation() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let store = fixture.store
    let signals = Signals(send: { signal, pid in
      XCTAssertEqual(signal, SIGTERM)
      XCTAssertEqual(pid, 992001)
      XCTAssertEqual(store.loadHibernated().first?.sessionId, "abc")
      return 0
    })
    let h = SessionHibernator(
      store: store, signalController: signals, herdrBinaryPath: "/usr/bin/false")
    func tick(_ s: HerdrAgentSession, pinned: Bool = false) async -> String? {
      let snap = snapshot([group(992001, session: s, members: [992001, 992002], pinned: pinned)])
      return await h.tick(
        snapshot: snap, config: .init(),
        evaluation: PolicyEngine.evaluate(
          memory: snap.memory, segments: snap.segments, config: .init()),
        now: Date(timeIntervalSince1970: 1000))
    }
    for s in [
      session(agent: "unknown"), session(focused: true), session(status: "working"),
      session(idle: 899),
    ] {
      let result = await tick(s)
      XCTAssertNil(result)
    }
    let pinned = await tick(session(), pinned: true)
    XCTAssertNil(pinned)
    let result = await tick(session())
    XCTAssertNotNil(result)
    let failure = await h.resume(sessionId: "abc", activeSessions: [])
    XCTAssertFalse(failure)
    XCTAssertEqual(store.loadHibernated().count, 1)
    let script = fixture.root.appendingPathComponent("herdr")
    try "#!/bin/sh\n[ \"$*\" = 'pane run pane1 claude --resume abc' ]\n".write(
      to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    var old = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.paths.hibernatedFile)) as? [[String: Any]])
    old[0]["cmdline"] = "legacy"
    try JSONSerialization.data(withJSONObject: old).write(to: store.paths.hibernatedFile)
    let restart = SessionHibernator(
      store: store, signalController: signals, herdrBinaryPath: script.path)
    XCTAssertFalse(try String(contentsOf: store.paths.hibernatedFile, encoding: .utf8).contains("cmdline"))
    let duplicate = await restart.resume(sessionId: "abc", activeSessions: [session()])
    XCTAssertFalse(duplicate)
    let success = await restart.resume(sessionId: "abc", activeSessions: [])
    XCTAssertTrue(success)
    XCTAssertTrue(store.loadHibernated().isEmpty)
  }
}

extension SchedulerAndRecoveryTests {
  func testRecoveryUnavailableBootAndFailedHead() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let store = fixture.store
    let pending = [101, 102].map { pid in
      SuspendedProcessRecord(
        id: String(pid), groupName: "test", state: .stopped, members: [identity(Int32(pid))],
        suspendedAt: Date(timeIntervalSince1970: Double(pid)), reason: "", footprintAtStopBytes: 1)
    }
    try store.saveSuspended(pending)
    let unavailable = RecoveryJournal(store: store, signalController: Signals(boot: ""))
    try await unavailable.pruneExitedRecords()
    let retry = try await unavailable.recoverAll()
    XCTAssertEqual(retry.failedPids, [101, 102])
    XCTAssertEqual(store.loadSuspended().count, 2)
    let signals = Signals(send: { _, pid in pid == 101 ? -1 : 0 })
    let journal = RecoveryJournal(store: store, signalController: signals)
    let queue = OSSupervisorQueue(journal: journal, signalController: signals)
    let s = snapshot([])
    _ = await queue.tick(
      snapshot: s, rawProcesses: [], config: .init(),
      evaluation: PolicyEngine.evaluate(memory: s.memory, segments: s.segments, config: .init()),
      now: Date(timeIntervalSince1970: 500))
    XCTAssertEqual(store.loadSuspended().map(\.id), ["101"])
  }

  func testFailedHibernationCanRetry() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let h = SessionHibernator(store: fixture.store, signalController: Signals(send: { _, _ in -1 }))
    let result = await h.hibernate(group: group(992001, session: session()))
    XCTAssertNil(result)
    XCTAssertTrue(fixture.store.loadHibernated().isEmpty)
  }

  func testReapDeadHolder() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let marker = fixture.root.appendingPathComponent("dead")
    try fixture.store.saveConfig(.init(maxBrokerConcurrencyOverride: 1))
    let server = BrokerServer(
      paths: fixture.store.paths, store: fixture.store,
      signalController: Signals(verify: { id in
        id.pid != 10 || !FileManager.default.fileExists(atPath: marker.path)
      }))
    let client = try await pairedClient(server)
    let lease = try await background {
      try client.acquireLease(
        jobId: "a", label: "a", commandKey: "a", estimatedMB: 1, holderPid: 10, holderStartSec: 100,
        holderStartUsec: 42)
    }
    let second = try await pairedClient(server)
    let task = Task {
      try await background {
        try second.acquireLease(
          jobId: "b", label: "b", commandKey: "b", estimatedMB: 1, holderPid: 11,
          holderStartSec: 100, holderStartUsec: 42)
      }
    }
    for _ in 0..<100 {
      if await !server.snapshot().queued.isEmpty { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let queued = await server.snapshot()
    XCTAssertEqual(queued.queued.map(\.id), ["b"])
    try Data().write(to: marker)
    await server.reapDeadHolders()
    let granted = try await task.value
    XCTAssertEqual(granted.jobId, "b")
    lease.close()
    granted.close()
    await server.stop()
  }
}

extension SchedulerAndRecoveryTests {
  func testTerminateSuspendedClearsJournal() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let events = OSAllocatedUnfairLock(initialState: [Int32]())
    let signals = Signals(
      verify: { _ in events.withLock { $0.last != SIGCONT } },
      send: { signal, pid in
        XCTAssertEqual(pid, 992001)
        events.withLock { $0.append(signal) }
        return 0
      })
    let journal = RecoveryJournal(store: fixture.store, signalController: signals)
    let queue = OSSupervisorQueue(journal: journal, signalController: signals)
    let frozen = await queue.manualFreeze(group: group(992001), rawProcesses: [raw(992001)])
    XCTAssertTrue(frozen)
    let result = await queue.manualTerminateSuspended(groupId: "992001")
    XCTAssertEqual(events.withLock { $0 }, [SIGSTOP, SIGTERM, SIGCONT])
    XCTAssertEqual(result.terminatedPids, [992001])
    XCTAssertEqual(result.skippedCount, 0)
    let remaining = await journal.records()
    XCTAssertTrue(remaining.isEmpty)
    XCTAssertTrue(fixture.store.loadSuspended().isEmpty)
  }

  func testTerminateSuspendedPartialExit() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let events = OSAllocatedUnfairLock(initialState: [Int32]())
    let signals = Signals(
      verify: { id in id.pid != 901 || !events.withLock { $0.contains(SIGCONT) } },
      send: { signal, pid in
        events.withLock { $0.append(signal) }
        return pid == 903 && signal == SIGCONT ? -1 : 0
      })
    let journal = RecoveryJournal(store: fixture.store, signalController: signals)
    let queue = OSSupervisorQueue(journal: journal, signalController: signals)
    let frozen = await queue.manualFreeze(
      group: group(901, members: [901, 902, 903]), rawProcesses: [raw(901), raw(902), raw(903)])
    XCTAssertTrue(frozen)
    let result = await queue.manualTerminateSuspended(groupId: "901")
    XCTAssertEqual(events.withLock { $0 }, [SIGSTOP, SIGSTOP, SIGSTOP, SIGTERM, SIGCONT,
                                            SIGTERM, SIGCONT, SIGTERM, SIGCONT])
    XCTAssertEqual(result.terminatedPids, [901])
    XCTAssertEqual(result.skippedCount, 2)
    let records = await journal.records()
    XCTAssertEqual(records.first?.members, [identity(903)])
    XCTAssertEqual(fixture.store.loadSuspended().first?.members, [identity(903)])
  }

  func testDismissHibernated() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let h = SessionHibernator(store: fixture.store, signalController: Signals())
    let saved = await h.hibernate(group: group(992001, session: session()))
    let id = try XCTUnwrap(saved?.sessionId)
    XCTAssertEqual(fixture.store.loadHibernated().count, 1)
    let data = try Data(contentsOf: fixture.store.paths.hibernatedFile)
    let recordsOnDisk = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    XCTAssertNil(recordsOnDisk.first?["cmdline"])
    let removed = await h.dismiss(sessionId: id)
    let again = await h.dismiss(sessionId: id)
    let records = await h.hibernatedRecords()
    XCTAssertTrue(removed)
    XCTAssertFalse(again)
    XCTAssertTrue(records.isEmpty)
    XCTAssertTrue(fixture.store.loadHibernated().isEmpty)
  }

  func testTerminateRunning() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let sent = OSAllocatedUnfairLock(initialState: [Int32]())
    let server = BrokerServer(paths: fixture.store.paths, store: fixture.store,
      signalController: Signals(send: { signal, pid in
        XCTAssertEqual(signal, SIGTERM)
        sent.withLock { $0.append(pid) }
        return 0
      }))
    let client = try await pairedClient(server)
    let lease = try await background {
      try client.acquireLease(jobId: "job", label: "job", commandKey: "job", estimatedMB: 1,
                              holderPid: 901, holderStartSec: 100, holderStartUsec: 42)
    }
    let ok = await server.terminateRunning(jobId: "job")
    XCTAssertTrue(ok)
    XCTAssertEqual(sent.withLock { $0 }, [901])
    let state = await server.snapshot()
    XCTAssertEqual(state.running.count, 1)
    lease.close()
    await server.stop()
  }

  func testManualCloseAllowsAppAndAgentWhileRespectingProtection() async throws {
    let fixture = try Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let sent = OSAllocatedUnfairLock(initialState: [Int32]())
    let signals = Signals(
      verify: { id in !sent.withLock { $0.contains(id.pid) } },
      send: { signal, pid in
        XCTAssertEqual(signal, SIGTERM)
        sent.withLock { $0.append(pid) }
        return 0
      })
    let journal = RecoveryJournal(store: fixture.store, signalController: signals)
    let queue = OSSupervisorQueue(journal: journal, signalController: signals)

    // 1. 普通 suggestPin 应用（canTerminate == false）允许单行手动关闭
    let appGroup = InterpretedGroup(
      id: "app-501", displayName: "Zen", subtitle: "主窗口",
      category: .managed, safetyBadge: .suggestPin,
      totalFootprintBytes: 500, cpuPercent: 0, rootPid: 501, memberPids: [501],
      memberIdentities: [identity(501)], pgids: [], isPinned: false, matchedPinRuleId: nil,
      isFocused: false, isSuspendedByMemLane: false, canFreeze: false, canTerminate: false,
      defaultSelectedForCleanup: false, agentSession: nil, executablePath: "/Applications/Zen.app/Contents/MacOS/zen",
      commandLinePreview: "zen", cwd: nil, suggestedPinRule: nil, childCount: 0)
    let appRes = await queue.manualClose(group: appGroup, rawProcesses: [raw(501, name: "zen")])
    XCTAssertEqual(appRes.terminatedPids, [501])
    XCTAssertEqual(appRes.skippedCount, 0)

    // 2. Agent 会话允许关闭 agent 进程但保留 shellPid
    let agentSess = HerdrAgentSession(
      paneId: "p1", workspaceId: "w1", tabId: "t1", agent: "claude", status: "working",
      title: "coding", cwd: "/tmp", focused: false, sessionId: "s1", shellPid: 600,
      foregroundPids: [601], foregroundPgid: 601)
    let agentGroup = InterpretedGroup(
      id: "herdr:p1", displayName: "claude · coding", subtitle: "working",
      category: .agent, safetyBadge: .safeToFreeze,
      totalFootprintBytes: 600, cpuPercent: 0, rootPid: 600, memberPids: [600, 601],
      memberIdentities: [identity(600), identity(601)], pgids: [601], isPinned: false, matchedPinRuleId: nil,
      isFocused: false, isSuspendedByMemLane: false, canFreeze: true, canTerminate: false,
      defaultSelectedForCleanup: false, agentSession: agentSess, executablePath: "/bin/zsh",
      commandLinePreview: "claude", cwd: "/tmp", suggestedPinRule: nil, childCount: 1)
    let agentRes = await queue.manualClose(
      group: agentGroup,
      rawProcesses: [raw(600, name: "zsh"), raw(601, parent: 600, name: "claude", foreground: true)])
    XCTAssertEqual(agentRes.terminatedPids, [601])
    XCTAssertEqual(agentRes.skippedCount, 1)

    // 3. 已 Pin 项受保护不被关闭
    let pinnedRes = await queue.manualClose(group: group(701, pinned: true), rawProcesses: [raw(701)])
    XCTAssertTrue(pinnedRes.terminatedPids.isEmpty)
    XCTAssertEqual(pinnedRes.skippedCount, 1)
  }
}
