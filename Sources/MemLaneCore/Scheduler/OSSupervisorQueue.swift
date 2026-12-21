import Darwin
import Foundation

extension InterpretedGroup {
  var protectedGroup: Bool {
    category == .fixed || category == .pinned || isPinned || matchedPinRuleId != nil || isFocused
      || agentSession?.focused == true || safetyBadge == .untouchable
  }
}

func protectedExecutable(_ name: String) -> Bool {
  let base = (name as NSString).lastPathComponent.lowercased().trimmingCharacters(
    in: CharacterSet(charactersIn: "-"))
  return ["zsh", "bash", "fish", "sh", "herdr"].contains(base)
}

private struct Targets {
  let raw: [Int32: RawProcessInfo]
  var excluded = Set<Int32>()
  init(_ processes: [RawProcessInfo], selfPid: Int32, groups: [InterpretedGroup]) {
    raw = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
    for start in [selfPid, getpid()] {
      var pid = start
      while pid > 1 && excluded.insert(pid).inserted { pid = raw[pid]?.ppid ?? 0 }
    }
    for group in groups where group.protectedGroup { excluded.formUnion(group.memberPids) }
  }

  func members(
    _ group: InterpretedGroup, suspended: Bool = false, allowWorkingAgent: Bool = false
  ) -> [ProcessIdentity] {
    guard !group.protectedGroup, suspended || !group.isSuspendedByMemLane else { return [] }
    let session = group.agentSession
    let working = !allowWorkingAgent && session?.status.lowercased() == "working"
    let members = Set(group.memberPids)
    return group.memberIdentities.filter { id in
      guard id.pid > 1, members.contains(id.pid), !excluded.contains(id.pid),
        id.pid != session?.shellPid,
        let p = raw[id.pid], id.startTimeSec == p.startTimeSec, id.startTimeUsec == p.startTimeUsec,
        suspended ? p.status == .stopped : (p.status == .running || p.status == .sleeping),
        !protectedExecutable(p.name), !protectedExecutable(p.executablePath),
        !protectedExecutable(p.argv.first ?? ""),
        allowWorkingAgent || !(p.tpgid > 0 && p.pgid == p.tpgid)
      else { return false }
      if working
        && (p.pid == group.rootPid || session?.foregroundPids.contains(p.pid) == true
          || (p.pgid > 0 && session?.foregroundPgid == p.pgid)
          || p.name.lowercased() == session?.agent.lowercased())
      {
        return false
      }
      return true
    }
  }
}

public actor OSSupervisorQueue {
  private let journal: RecoveryJournal
  private let controller: any ProcessSignalControlling
  private var previousHigh = false
  private var lowSince: Date?
  private var suspendedTargets = Set<ProcessIdentity>()
  private var ticking = false
  private var lastResumed: String?

  public init(
    journal: RecoveryJournal,
    signalController: any ProcessSignalControlling = DarwinProcessSignalController()
  ) {
    self.journal = journal
    controller = signalController
  }

  public func tick(
    snapshot: InterpretedSnapshot, rawProcesses: [RawProcessInfo], config: MemLaneConfig,
    evaluation: PolicyEvaluation, selfPid: Int32 = getpid(), now: Date = Date()
  ) async -> String? {
    let targets = Targets(rawProcesses, selfPid: selfPid, groups: snapshot.groups)
    suspendedTargets = Set(snapshot.groups.filter(\.isSuspendedByMemLane).flatMap {
      targets.members($0, suspended: true)
    })
    guard !ticking else { return nil }
    ticking = true
    defer { ticking = false }
    let high = evaluation.isAboveCeiling || evaluation.redlineActive
    let sustained = previousHigh && high
    previousHigh = high && config.autoOSSupervisorEnabled
    if !high && evaluation.isBelowResumeThreshold {
      lowSince = lowSince ?? now
    } else {
      lowSince = nil
    }
    do {
      try await journal.pruneExitedRecords()
      let records = await journal.records()
      let frozen = Set(records.map(\.id))
      let stable =
        lowSince.map { now.timeIntervalSince($0) >= config.hysteresisStableSeconds } ?? false
      var failed = false
      for record in records.sorted(by: { $0.suspendedAt < $1.suspendedAt }) {
        guard stable || now.timeIntervalSince(record.suspendedAt) >= config.maxOSFreezeSeconds
        else { break }
        let result = try await journal.resumeGroup(id: record.id)
        failed = failed || !result.failedPids.isEmpty
        if !result.recoveredPids.isEmpty {
          lowSince = nil
          lastResumed = record.id
          return failed ? "部分进程恢复失败，稍后重试" : "已恢复 \(record.groupName)"
        }
      }
      if failed { return "进程恢复失败，稍后重试" }
      guard config.autoOSSupervisorEnabled, sustained else { return nil }
      let candidates = snapshot.groups.filter {
        $0.category == .managed && $0.canFreeze && !frozen.contains($0.id)
          && targets.members($0).contains(where: { controller.matches($0) })
      }
      guard candidates.count > max(0, config.minRunningManagedSlots) else { return nil }
      let sorted = candidates.sorted { a, b in
        if (a.id == lastResumed) != (b.id == lastResumed) { return b.id == lastResumed }
        return a.totalFootprintBytes > b.totalFootprintBytes
      }
      for group in sorted {
        if let stopped = try await journal.suspendGroup(
          id: group.id, groupName: group.displayName, members: targets.members(group),
          reason: evaluation.redlineActive ? "触发红线" : "内存超限",
          footprintBytes: group.totalFootprintBytes, at: now) {
          suspendedTargets.formUnion(stopped.members)
          return "已暂停 \(group.displayName)"
        }
      }
    } catch { return "暂停队列更新失败：\(error.localizedDescription)" }
    return nil
  }

  public func manualFreeze(
    group: InterpretedGroup, rawProcesses: [RawProcessInfo], selfPid: Int32 = getpid()
  ) async -> Bool {
    guard group.canFreeze else { return false }
    let members = Targets(rawProcesses, selfPid: selfPid, groups: [group]).members(group)
    let stopped = try? await journal.suspendGroup(
      id: group.id, groupName: group.displayName, members: members, reason: "手动暂停",
      footprintBytes: group.totalFootprintBytes)
    if let stopped { suspendedTargets.formUnion(stopped.members) }
    return stopped != nil
  }

  public func manualResume(groupId: String) async -> RecoveryOutcome {
    let members = await journal.records().first { $0.id == groupId }?.members ?? []
    return (try? await journal.resumeGroup(id: groupId))
      ?? RecoveryOutcome(recoveredPids: [], skippedStalePids: [], failedPids: members.map(\.pid))
  }

  public func manualTerminateSuspended(groupId: String) async
    -> (terminatedPids: [Int32], skippedCount: Int)
  {
    do { return try await journal.terminateSuspended(id: groupId, allowed: suspendedTargets) }
    catch { return ([], await journal.records().first { $0.id == groupId }?.members.count ?? 0) }
  }

  public func manualClose(
    group: InterpretedGroup, rawProcesses: [RawProcessInfo], selfPid: Int32 = getpid()
  ) async -> (terminatedPids: [Int32], skippedCount: Int) {
    guard !group.protectedGroup else { return ([], Set(group.memberPids).count) }
    return await terminateGroups([group], rawProcesses: rawProcesses, selfPid: selfPid, allowWorkingAgent: true)
  }

  public func manualTerminate(
    groups: [InterpretedGroup], rawProcesses: [RawProcessInfo], selfPid: Int32 = getpid()
  ) async -> (terminatedPids: [Int32], skippedCount: Int) {
    let eligible = groups.filter(\.canTerminate)
    let result = await terminateGroups(eligible, rawProcesses: rawProcesses, selfPid: selfPid, allowWorkingAgent: false)
    return (result.terminatedPids, Set(groups.flatMap(\.memberPids)).count - result.terminatedPids.count)
  }

  private func terminateGroups(
    _ groups: [InterpretedGroup], rawProcesses: [RawProcessInfo], selfPid: Int32, allowWorkingAgent: Bool
  ) async -> (terminatedPids: [Int32], skippedCount: Int) {
    let targets = Targets(rawProcesses, selfPid: selfPid, groups: groups)
    let suspended = await journal.suspendedPids()
    var sent = [ProcessIdentity]()
    var seen = Set<Int32>()
    for group in groups {
      for member in targets.members(group, allowWorkingAgent: allowWorkingAgent)
      where !suspended.contains(member.pid) && seen.insert(member.pid).inserted {
        if controller.matches(member), controller.sendSignal(SIGTERM, to: member.pid) == 0 {
          sent.append(member)
        }
      }
    }
    if !sent.isEmpty { try? await Task.sleep(for: .milliseconds(1500)) }
    // Focus and pin state may have changed during the grace period. Never escalate from a stale snapshot.
    let exited = sent.filter { !controller.matches($0) }.map(\.pid)
    return (exited, Set(groups.flatMap(\.memberPids)).count - exited.count)
  }
}
