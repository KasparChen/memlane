import Darwin
import Foundation

// Suspend readiness notifications until the actor has consumed the event.
private final class ReadWatch: @unchecked Sendable {
  let stream: UnixStream
  private let source: DispatchSourceRead
  init(_ stream: UnixStream, ready: @escaping @Sendable () async -> Void) {
    self.stream = stream
    source = DispatchSource.makeReadSource(fileDescriptor: stream.fd, queue: .global())
    source.setCancelHandler { _ = stream }
    source.setEventHandler { [weak self] in
      guard let self else { return }
      self.source.suspend()
      Task {
        await ready()
        self.source.resume()
      }
    }
    source.resume()
  }
  func cancel() { source.cancel() }
  deinit { cancel() }
}

public actor BrokerServer {
  private final class Peer {
    let watch: ReadWatch
    let writer = DispatchQueue(label: "MemLane.reply")
    var buffer = Data()
    init(_ watch: ReadWatch) { self.watch = watch }
    func send(_ response: BrokerResponse) {
      writer.async { [stream = watch.stream] in
        do { try stream.write(response) } catch { shutdown(stream.fd, SHUT_RDWR) }
      }
    }
  }
  private struct Job {
    let owner: UUID
    let requestId: String
    var info: BrokerJobInfo
  }
  private let paths: MemLanePaths
  private let store: StateStore
  private let controller: any ProcessSignalControlling
  private var listener: ReadWatch?
  private var reaper: Task<Void, Never>?
  private var peers = [UUID: Peer]()
  private var running = [Job]()
  private var waiting = [Job]()
  private let profileWriter = DispatchQueue(label: "MemLane.profiles")
  private var profiles: [String: JobProfileRecord]
  private var config: MemLaneConfig
  private var memory: SystemMemoryMetrics?
  private var evaluation: PolicyEvaluation?
  private var suspended = 0
  private var hibernated = 0
  private var recover: (@Sendable () async -> RecoveryOutcome)?

  public init(
    paths: MemLanePaths = .default, store: StateStore,
    signalController: any ProcessSignalControlling = DarwinProcessSignalController()
  ) {
    self.paths = paths
    self.store = store
    self.controller = signalController
    config = store.loadConfig()
    profiles = store.loadJobProfiles()
  }

  public func start() throws {
    guard listener == nil else { return }
    try paths.ensureDirectories()
    let path = paths.socketPath
    let socket = try UnixStream()
    var meta = stat()
    if lstat(path, &meta) == 0 {
      guard meta.st_mode & S_IFMT == S_IFSOCK, meta.st_uid == geteuid() else {
        throw POSIXError(.EEXIST)
      }
      let probe = try UnixStream()
      do {
        try withAddress(path) { Darwin.connect(probe.fd, $0, $1) }
        throw POSIXError(.EADDRINUSE)
      } catch let error as POSIXError where error.code == .ECONNREFUSED {
        guard unlink(path) == 0 else { throw socketError() }
      }
    }
    try withAddress(path) { Darwin.bind(socket.fd, $0, $1) }
    guard chmod(path, 0o600) == 0, fcntl(socket.fd, F_SETFL, O_NONBLOCK) == 0,
      listen(socket.fd, 128) == 0
    else {
      let error = socketError()
      unlink(path)
      throw error
    }
    listener = ReadWatch(socket) { [weak self] in await self?.acceptReady(socket) }
    reaper = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
        await self?.reapDeadHolders()
      }
    }
  }

  private func acceptReady(_ socket: UnixStream) {
    guard listener?.stream === socket else { return }
    let fd = Darwin.accept(socket.fd, nil, nil)
    guard fd >= 0, let stream = try? UnixStream(fd) else { return }
    attach(stream)
  }

  func attach(_ stream: UnixStream) {
    let fd = stream.fd
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(), fcntl(fd, F_SETFL, 0) == 0 else {
      return
    }
    guard (try? stream.timeout(5)) != nil else { return }
    let id = UUID()
    peers[id] = Peer(ReadWatch(stream) { [weak self] in await self?.readReady(id) })
  }

  private func readReady(_ id: UUID) async {
    guard let peer = peers[id] else { return }
    do {
      try peer.watch.stream.read(into: &peer.buffer, blocking: false)
      while peers[id] != nil, let request = try nextFrame(BrokerRequest.self, buffer: &peer.buffer)
      {
        await handle(request, from: id)
      }
    } catch {
      peers.removeValue(forKey: id)?.watch.cancel()
      running.removeAll { $0.owner == id }
      waiting.removeAll { $0.owner == id }
      advance()
    }
  }

  public func stop() {
    reaper?.cancel()
    reaper = nil
    if let listener {
      listener.cancel()
      unlink(paths.socketPath)
      self.listener = nil
    }
    for peer in peers.values {
      peer.watch.cancel()
      shutdown(peer.watch.stream.fd, SHUT_RDWR)
    }
    peers.removeAll()
    running.removeAll()
    waiting.removeAll()
  }

  public func updateRuntimeContext(
    config: MemLaneConfig, memory: SystemMemoryMetrics, evaluation: PolicyEvaluation,
    suspendedCount: Int, hibernatedCount: Int
  ) {
    self.config = config
    self.memory = memory
    self.evaluation = evaluation
    suspended = suspendedCount
    hibernated = hibernatedCount
    advance()
  }

  public func snapshot() -> (running: [BrokerJobInfo], queued: [BrokerJobInfo]) {
    (
      running.map(\.info),
      waiting.enumerated().map { index, job in
        var info = job.info
        info.queuePosition = index + 1
        return info
      }
    )
  }

  public func promote(jobId: String) -> Bool {
    guard let index = waiting.firstIndex(where: { $0.info.id == jobId }) else { return false }
    let job = waiting.remove(at: index)
    waiting.insert(job, at: 0)
    advance()
    return true
  }

  public func cancel(jobId: String) -> Bool {
    guard let index = waiting.firstIndex(where: { $0.info.id == jobId }) else { return false }
    notify(waiting.remove(at: index), "cancelled")
    advance()
    return true
  }

  public func terminateRunning(jobId: String) -> Bool {
    guard let index = running.firstIndex(where: { $0.info.id == jobId }),
      !controller.currentBootUUID().isEmpty else { return false }
    let info = running[index].info
    guard alive(info) else {
      running.remove(at: index)
      advance()
      return true
    }
    guard info.holderPid > 1, info.holderPid != getpid() else { return false }
    return controller.sendSignal(SIGTERM, to: info.holderPid) == 0
  }

  private func alive(_ info: BrokerJobInfo) -> Bool {
    controller.matches(
      ProcessIdentity(
        pid: info.holderPid, startTimeSec: info.holderStartSec, startTimeUsec: info.holderStartUsec,
        bootUUID: controller.currentBootUUID()))
  }

  public func reapDeadHolders() {
    guard !(running.isEmpty && waiting.isEmpty), !controller.currentBootUUID().isEmpty else { return }
    running.removeAll { !alive($0.info) }
    let dead = waiting.filter { !alive($0.info) }
    let ids = Set(dead.map { $0.info.id })
    waiting.removeAll { ids.contains($0.info.id) }
    for job in dead { notify(job, "cancelled") }
    advance()
  }

  public func setRecoverHandler(_ handler: @escaping @Sendable () async -> RecoveryOutcome) {
    recover = handler
  }

  private func notify(_ job: Job, _ state: String, position: Int? = nil) {
    peers[job.owner]?.send(
      .init(
        requestId: job.requestId, ok: true, state: state, jobId: job.info.id,
        queuePosition: position))
  }

  private func advance() {
    guard evaluation?.redlineActive != true else { return }
    let maxSlots = evaluation?.isAboveCeiling == true ? 1 : config.effectiveBrokerConcurrency
    while running.count < maxSlots, let first = waiting.first {
      if !alive(first.info) {
        notify(waiting.removeFirst(), "cancelled")
        continue
      }
      if let evaluation, !running.isEmpty {
        let remaining = running.reduce(evaluation.availableTaskBudgetBytes) {
          $0 - min($0, $1.info.estimatedBytes)
        }
        guard first.info.estimatedBytes <= remaining else { return }
      }
      var job = waiting.removeFirst()
      job.info.status = .running
      job.info.startedAt = Date()
      running.append(job)
      notify(job, "granted")
    }
  }

  private func handle(_ request: BrokerRequest, from owner: UUID) async {
    guard let peer = peers[owner] else { return }
    func reply(_ state: String, _ message: String? = nil, status: BrokerStatusPayload? = nil) {
      peer.send(
        .init(
          requestId: request.requestId, ok: state != "error", state: state, jobId: request.jobId,
          message: message, statusPayload: status))
    }
    let id = request.jobId ?? ""
    switch request.op {
    case "ping": reply("pong")
    case "status":
      let jobs = snapshot()
      reply(
        "ok",
        status: .init(
          mode: config.mode, usedPercent: memory?.usedPercent ?? 0,
          effectiveCeilingPercent: config.effectiveCeilingPercent,
          swapUsedBytes: memory?.swapUsedBytes ?? 0, swapTotalBytes: memory?.swapTotalBytes ?? 0,
          diskAvailableGB: memory?.diskAvailableGB ?? 0,
          redlineActive: evaluation?.redlineActive ?? false, runningJobs: jobs.running,
          queuedJobs: jobs.queued, suspendedCount: suspended, hibernatedCount: hibernated))
    case "recover":
      guard let recover else {
        reply("error", "未设置恢复处理器")
        return
      }
      let outcome = await recover()
      reply(
        outcome.failedPids.isEmpty ? "ok" : "error",
        "已恢复 \(outcome.recoveredPids.count)，跳过 \(outcome.skippedStalePids.count)，失败 \(outcome.failedPids.count)"
      )
    case "promote": reply(promote(jobId: id) ? "ok" : "error")
    case "cancel": reply(cancel(jobId: id) ? "cancelled" : "error")
    case "heartbeat": reply(running.contains { $0.info.id == id } ? "ok" : "error")
    case "acquire":
      guard !id.isEmpty,
        !running.contains(where: { $0.info.id == id || $0.owner == owner }),
        !waiting.contains(where: { $0.info.id == id || $0.owner == owner }),
        let pid = request.holderPid, let sec = request.holderStartSec,
        let usec = request.holderStartUsec,
        let mb = UInt64(exactly: request.estimatedMB ?? 0), mb <= UInt64.max >> 20
      else {
        reply("error")
        return
      }
      let key = request.commandKey ?? id
      let estimate = mb == 0 ? profiles[key]?.peakFootprintBytes ?? 0 : mb << 20
      let info = BrokerJobInfo(
        id: id, label: request.label ?? id, commandKey: key, estimatedBytes: estimate,
        holderPid: pid, holderStartSec: sec, holderStartUsec: usec, status: .queued)
      guard alive(info) else {
        reply("error", "持有进程身份无效")
        return
      }
      let job = Job(owner: owner, requestId: request.requestId, info: info)
      waiting.append(job)
      advance()
      if let index = waiting.firstIndex(where: { $0.info.id == id }) {
        notify(job, "queued", position: index + 1)
      }
    case "release":
      guard let index = running.firstIndex(where: { $0.info.id == id && $0.owner == owner }) else {
        reply("error")
        return
      }
      let key = running.remove(at: index).info.commandKey
      advance()
      if let peak = request.peakFootprintBytes {
        let old = profiles[key]
        profiles[key] = .init(
          commandKey: key, peakFootprintBytes: max(peak, old?.peakFootprintBytes ?? 0),
          sampleCount: (old?.sampleCount ?? 0) + 1)
        let saved = await withCheckedContinuation { continuation in
          profileWriter.async { [store, profiles] in
            do {
              try store.saveJobProfiles(profiles)
              continuation.resume(returning: true)
            } catch { continuation.resume(returning: false) }
          }
        }
        if !saved {
          reply("error", "无法保存任务峰值")
          return
        }
      }
      reply("released")
    default: reply("error", "未知操作")
    }
  }
}
