import Darwin
import Foundation

public struct RecoveryOutcome: Sendable, Equatable {
  public let recoveredPids: [Int32]
  public let skippedStalePids: [Int32]
  public let failedPids: [Int32]
  public init(recoveredPids: [Int32], skippedStalePids: [Int32], failedPids: [Int32]) {
    self.recoveredPids = recoveredPids
    self.skippedStalePids = skippedStalePids
    self.failedPids = failedPids
  }
}

public protocol ProcessSignalControlling: Sendable {
  func currentBootUUID() -> String
  func verifyIdentity(_ identity: ProcessIdentity) -> Bool
  func sendSignal(_ signal: Int32, to pid: Int32) -> Int32
}

extension ProcessSignalControlling {
  func matches(_ identity: ProcessIdentity) -> Bool {
    identity.pid > 1 && !identity.bootUUID.isEmpty && identity.bootUUID == currentBootUUID()
      && verifyIdentity(identity)
  }
}

public struct DarwinProcessSignalController: ProcessSignalControlling {
  public init() {}

  private static let resolvedBootUUID: String = {
    var buffer = [CChar](repeating: 0, count: 128)
    var size = buffer.count
    guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "" }
    return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
  }()

  public func currentBootUUID() -> String { Self.resolvedBootUUID }

  static func info(_ pid: Int32) -> proc_bsdinfo? { ProcessSampler.bsdInfo(pid) }

  public func verifyIdentity(_ identity: ProcessIdentity) -> Bool {
    guard !identity.bootUUID.isEmpty, currentBootUUID() == identity.bootUUID,
      let info = Self.info(identity.pid)
    else { return false }
    return info.pbi_start_tvsec == identity.startTimeSec
      && info.pbi_start_tvusec == identity.startTimeUsec
      && info.pbi_status != SZOMB
  }

  public func sendSignal(_ signal: Int32, to pid: Int32) -> Int32 {
    guard pid > 1, pid != getpid() else { return -1 }
    return Darwin.kill(pid, signal)
  }
}

extension SuspendedProcessRecord {
  fileprivate func keeping(_ subset: [ProcessIdentity], state: SuspendedRecordState) -> Self {
    Self(
      id: id, groupName: groupName, state: state, members: subset, suspendedAt: suspendedAt,
      reason: reason, footprintAtStopBytes: footprintAtStopBytes)
  }
}

public actor RecoveryJournal {
  private let store: StateStore
  private let controller: any ProcessSignalControlling
  private var entries: [SuspendedProcessRecord]

  public init(
    store: StateStore,
    signalController: any ProcessSignalControlling = DarwinProcessSignalController()
  ) {
    self.store = store
    controller = signalController
    entries = store.loadSuspended()
  }

  public func records() -> [SuspendedProcessRecord] { entries }
  public func suspendedGroupIds() -> Set<String> { Set(entries.map(\.id)) }
  public func suspendedPids() -> Set<Int32> { Set(entries.flatMap { $0.members.map(\.pid) }) }

  private func commit(_ next: [SuspendedProcessRecord]) throws {
    try store.saveSuspended(next)
    entries = next
  }

  public func recordPendingStop(_ record: SuspendedProcessRecord) throws {
    guard !suspendedGroupIds().contains(record.id),
      suspendedPids().isDisjoint(with: record.members.map(\.pid))
    else { throw POSIXError(.EALREADY) }
    try commit(entries + [record.keeping(record.members, state: .pendingStop)])
  }

  public func suspendGroup(
    id: String, groupName: String, members: [ProcessIdentity], reason: String,
    footprintBytes: UInt64
  ) throws -> SuspendedProcessRecord? {
    try suspendGroup(
      id: id, groupName: groupName, members: members, reason: reason,
      footprintBytes: footprintBytes, at: Date())
  }

  func suspendGroup(
    id: String, groupName: String, members: [ProcessIdentity], reason: String,
    footprintBytes: UInt64, at date: Date
  ) throws -> SuspendedProcessRecord? {
    guard !members.isEmpty, !suspendedGroupIds().contains(id) else { return nil }
    let record = SuspendedProcessRecord(
      id: id, groupName: groupName, state: .pendingStop, members: members,
      suspendedAt: date, reason: reason, footprintAtStopBytes: footprintBytes)
    try recordPendingStop(record)
    var stopped = [ProcessIdentity]()
    var seen = Set<Int32>()
    for member in members where controller.matches(member) && seen.insert(member.pid).inserted {
      if controller.sendSignal(SIGSTOP, to: member.pid) == 0 { stopped.append(member) }
    }
    let rest = Array(entries.dropLast())
    guard !stopped.isEmpty else {
      try commit(rest)
      return nil
    }
    let result = record.keeping(stopped, state: .stopped)
    try commit(rest + [result])
    return result
  }

  // A failed proc_pidinfo read alone is insufficient evidence that a stopped PID exited.
  private func confirmedGone(_ member: ProcessIdentity) -> Bool {
    guard !controller.currentBootUUID().isEmpty, !controller.matches(member) else { return false }
    guard controller is DarwinProcessSignalController, member.pid > 1,
      member.bootUUID == controller.currentBootUUID() else { return true }
    if let info = DarwinProcessSignalController.info(member.pid) {
      return info.pbi_status == SZOMB || info.pbi_start_tvsec != member.startTimeSec
        || info.pbi_start_tvusec != member.startTimeUsec
    }
    return Darwin.kill(member.pid, 0) == -1 && errno == ESRCH
  }

  func terminateSuspended(id: String, allowed: Set<ProcessIdentity>) async throws
    -> (terminatedPids: [Int32], skippedCount: Int)
  {
    guard let index = entries.firstIndex(where: { $0.id == id }) else { return ([], 0) }
    let record = entries[index]
    var retry = [ProcessIdentity]()
    var sent = [ProcessIdentity]()
    for member in record.members {
      guard controller.matches(member) else {
        if !confirmedGone(member) { retry.append(member) }
        continue
      }
      guard member.pid != getpid(), allowed.contains(member),
        controller.sendSignal(SIGTERM, to: member.pid) == 0
      else { retry.append(member); continue }
      sent.append(member)
      if !controller.matches(member) || controller.sendSignal(SIGCONT, to: member.pid) != 0 {
        retry.append(member)
      }
    }
    // Commit before yielding. A resumed survivor is no longer suspended, and a later
    // freeze of the same group must never be removed by this operation.
    var next = entries
    if retry.isEmpty { next.remove(at: index) }
    else { next[index] = record.keeping(retry, state: record.state) }
    if next != entries { try commit(next) }
    if !sent.isEmpty { try? await Task.sleep(for: .milliseconds(1200)) }
    guard !controller.currentBootUUID().isEmpty else { return ([], record.members.count) }
    let exited = sent.filter(confirmedGone).map(\.pid)
    if !retry.isEmpty { try pruneExitedRecords() }
    return (exited, record.members.count - exited.count)
  }

  public func resumeGroup(id: String) throws -> RecoveryOutcome { try recover(id) }
  public func recoverAll() throws -> RecoveryOutcome { try recover(nil) }

  private func recover(_ id: String?) throws -> RecoveryOutcome {
    var done = [Int32]()
    var stale = [Int32]()
    var failed = [Int32]()
    var next = [SuspendedProcessRecord]()
    for record in entries {
      guard id == nil || record.id == id else {
        next.append(record)
        continue
      }
      var retry = [ProcessIdentity]()
      for member in record.members {
        if controller.currentBootUUID().isEmpty {
          failed.append(member.pid)
          retry.append(member)
        } else if !controller.matches(member) {
          stale.append(member.pid)
        } else if controller.sendSignal(SIGCONT, to: member.pid) == 0 {
          done.append(member.pid)
        } else {
          failed.append(member.pid)
          retry.append(member)
        }
      }
      if !retry.isEmpty { next.append(record.keeping(retry, state: .pendingCont)) }
    }
    if next != entries { try commit(next) }
    return RecoveryOutcome(recoveredPids: done, skippedStalePids: stale, failedPids: failed)
  }

  public func pruneExitedRecords() throws {
    guard !entries.isEmpty, !controller.currentBootUUID().isEmpty else { return }
    let next = entries.compactMap { record -> SuspendedProcessRecord? in
      let alive = record.members.filter { !confirmedGone($0) }
      return alive.isEmpty ? nil : record.keeping(alive, state: record.state)
    }
    if next != entries { try commit(next) }
  }
}
