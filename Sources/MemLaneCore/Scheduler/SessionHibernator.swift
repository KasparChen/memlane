import Darwin
import Foundation

public actor SessionHibernator {
  private let store: StateStore
  private let controller: any ProcessSignalControlling
  private let binary: String?
  private var records: [HibernatedSessionRecord]
  private var resuming = Set<String>()

  public init(
    store: StateStore,
    signalController: any ProcessSignalControlling = DarwinProcessSignalController(),
    herdrBinaryPath: String? = nil
  ) {
    self.store = store
    controller = signalController
    binary = HerdrAdapter.resolveBinaryPath(override: herdrBinaryPath)
    records = store.loadHibernated()
    // Only migrate a successfully decoded legacy file. Never replace unreadable data with [].
    if !records.isEmpty, let data = try? Data(contentsOf: store.paths.hibernatedFile),
      let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
      rows.contains(where: { $0["cmdline"] != nil })
    {
      try? store.saveHibernated(records)
    }
  }

  public func hibernatedRecords() -> [HibernatedSessionRecord] { records }

  public func tick(
    snapshot: InterpretedSnapshot, config: MemLaneConfig, evaluation: PolicyEvaluation,
    now: Date = Date()
  ) async -> String? {
    guard config.autoHibernateIdleSessionsEnabled, snapshot.herdrAvailable else { return nil }
    for group in snapshot.groups {
      guard let since = group.agentSession?.observedIdleSince,
        now.timeIntervalSince(since) >= Double(config.idleHibernateMinutes) * 60
      else { continue }
      if let record = saveAndTerminate(group) { return "已休眠 \(record.title)" }
    }
    return nil
  }

  public func hibernate(group: InterpretedGroup) async -> HibernatedSessionRecord? {
    saveAndTerminate(group)
  }

  private func saveAndTerminate(_ group: InterpretedGroup) -> HibernatedSessionRecord? {
    guard !group.protectedGroup, !group.isSuspendedByMemLane, let session = group.agentSession,
      session.canAutoResume, session.isIdleOrDone, let id = session.sessionId,
      !records.contains(where: { $0.sessionId == id })
    else { return nil }
    let targets = group.memberIdentities.filter { member in
      guard member.pid > 1, member.pid != getpid(), member.pid != session.shellPid,
        group.memberPids.contains(member.pid), controller.matches(member)
      else { return false }
      if member.pid == group.rootPid && protectedExecutable(group.executablePath) { return false }
      var name = [CChar](repeating: 0, count: 1024)
      if proc_name(member.pid, &name, UInt32(name.count)) > 0 {
        return !name.withUnsafeBufferPointer {
          protectedExecutable(String(cString: $0.baseAddress!))
        }
      }
      return !(controller is DarwinProcessSignalController)
    }
    guard !targets.isEmpty else { return nil }
    let record = HibernatedSessionRecord(
      paneId: session.paneId,
      agent: session.agent, sessionId: id, title: session.title, cwd: session.cwd,
      freedBytesEstimate: group.totalFootprintBytes)
    do { try store.saveHibernated(records + [record]) } catch { return nil }
    records.append(record)
    var delivered = false
    for member in targets where controller.matches(member) {
      if controller.sendSignal(SIGTERM, to: member.pid) == 0 { delivered = true }
    }
    guard delivered else {
      let previous = Array(records.dropLast())
      do {
        try store.saveHibernated(previous)
        records = previous
      } catch { return nil }
      return nil
    }
    return record
  }

  public func dismiss(sessionId: String) -> Bool {
    guard !resuming.contains(sessionId), records.contains(where: { $0.sessionId == sessionId })
    else { return false }
    let next = records.filter { $0.sessionId != sessionId }
    do { try store.saveHibernated(next) } catch { return false }
    records = next
    return true
  }

  public func resume(sessionId: String, activeSessions: [HerdrAgentSession]) async -> Bool {
    guard !activeSessions.contains(where: { $0.sessionId == sessionId }),
      let record = records.first(where: { $0.sessionId == sessionId }),
      record.agent.lowercased() == "claude",
      resuming.insert(sessionId).inserted
    else { return false }
    defer { resuming.remove(sessionId) }
    let binary = self.binary
    let success = await Task.detached {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: binary ?? "/usr/bin/env")
      process.arguments =
        (binary == nil ? ["herdr"] : []) + [
          "pane", "run", record.paneId, "claude", "--resume", sessionId,
        ]
      do { try process.run() } catch { return false }
      process.waitUntilExit()
      return process.terminationReason == .exit && process.terminationStatus == 0
    }.value
    guard success else { return false }
    let remaining = records.filter { $0.sessionId != sessionId }
    do { try store.saveHibernated(remaining) } catch { return false }
    records = remaining
    return true
  }
}
