import AppKit
import Darwin
import Foundation
import MemLaneCore
import Observation
import SwiftUI

@MainActor
@Observable
final class MemLaneCoordinator {
    var config: MemLaneConfig
    var pins: [PinRule]
    var snapshot: InterpretedSnapshot?
    var scheduler: SchedulerSnapshot
    var statusBanner: String?
    var isRunning: Bool = false

    let paths: MemLanePaths
    let store: StateStore
    let telemetry: TelemetryEngine
    let herdrAdapter: HerdrAdapter
    let interpreter: ProcessInterpreter
    let journal: RecoveryJournal
    let broker: BrokerServer
    let supervisor: OSSupervisorQueue
    let hibernator: SessionHibernator

    private var loopTask: Task<Void, Never>?
    private var lastRawProcesses: [RawProcessInfo] = []
    private var sigintSource: DispatchSourceSignal?
    private var sigtermSource: DispatchSourceSignal?
    private var lockFileDescriptor: Int32 = -1

    init(paths: MemLanePaths = .default) {
        self.paths = paths
        let store = StateStore(paths: paths)
        self.store = store
        let initialConfig = store.loadConfig()
        self.config = initialConfig
        self.pins = store.loadPins()
        self.telemetry = TelemetryEngine()
        self.herdrAdapter = HerdrAdapter()
        self.interpreter = ProcessInterpreter()
        let journal = RecoveryJournal(store: store)
        self.journal = journal
        self.broker = BrokerServer(paths: paths, store: store)
        self.supervisor = OSSupervisorQueue(journal: journal)
        self.hibernator = SessionHibernator(store: store)
        self.scheduler = SchedulerSnapshot(effectiveCeilingPercent: initialConfig.effectiveCeilingPercent)
    }

    func start() {
        guard !isRunning else { return }
        guard acquireSingleInstanceLock() else {
            fputs("[MemLane] 检测到已有实例在运行，当前重复实例退出以防冲突。\n", stderr)
            NSApplication.shared.terminate(nil)
            return
        }
        isRunning = true

        installExitSignalHandlers()
        telemetry.start()

        loopTask = Task { [weak self] in
            guard let self else { return }

            // 1. 先尝试绑定 Unix Socket Broker 排他所有权，再执行启动自愈
            await self.broker.setRecoverHandler { [journal = self.journal] in
                (try? await journal.recoverAll()) ?? RecoveryOutcome(recoveredPids: [], skippedStalePids: [], failedPids: [])
            }
            do {
                try await self.broker.start()
            } catch {
                self.statusBanner = "Broker 未启动（已切至只读监控模式）：\(error.localizedDescription)"
            }

            // 2. 崩溃恢复：启动即校验并恢复遗留 SIGSTOP 进程
            if let outcome = try? await self.journal.recoverAll(), !outcome.recoveredPids.isEmpty {
                self.statusBanner = "启动自愈：已恢复 \(outcome.recoveredPids.count) 个遗留暂停进程"
            }

            // 3. 周期采样与调度主循环
            while !Task.isCancelled {
                await self.runSingleCycle()
                let interval = max(1.0, self.config.sampleIntervalSeconds)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    func shutdownSynchronously() {
        guard isRunning else { return }
        loopTask?.cancel()
        loopTask = nil
        telemetry.stop()
        isRunning = false

        let sem = DispatchSemaphore(value: 0)
        let brokerRef = self.broker
        let journalRef = self.journal
        Task.detached {
            await brokerRef.stop()
            _ = try? await journalRef.recoverAll()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.5)
        releaseSingleInstanceLock()
    }

    func refreshNow() {
        Task { [weak self] in
            await self?.runSingleCycle(forceHerdr: true)
        }
    }

    private func runSingleCycle(forceHerdr: Bool = false) async {
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let rawSnapshot = await Task.detached(priority: .utility) { [telemetry = self.telemetry] in
            telemetry.captureSnapshot(frontmostAppPID: frontmostPID)
        }.value

        self.lastRawProcesses = rawSnapshot.processes
        let herdrResult = await herdrAdapter.poll(force: forceHerdr)
        try? await journal.pruneExitedRecords()
        let suspendedGroupIds = await journal.suspendedGroupIds()
        let suspendedPids = await journal.suspendedPids()

        let currentPins = self.pins
        let interpreted = await Task.detached(priority: .utility) { [interpreter = self.interpreter] in
            interpreter.interpret(
                snapshot: rawSnapshot,
                herdr: herdrResult,
                pinRules: currentPins,
                suspendedGroupIds: suspendedGroupIds,
                suspendedPids: suspendedPids
            )
        }.value

        let currentConfig = self.config
        let evaluation = PolicyEngine.evaluate(
            memory: interpreted.memory,
            segments: interpreted.segments,
            config: currentConfig
        )

        // 更新 Broker 运行态并回收死租约
        let suspendedRecords = await journal.records()
        let hibernatedRecords = await hibernator.hibernatedRecords()
        await broker.updateRuntimeContext(
            config: currentConfig,
            memory: interpreted.memory,
            evaluation: evaluation,
            suspendedCount: suspendedRecords.count,
            hibernatedCount: hibernatedRecords.count
        )
        await broker.reapDeadHolders()

        // 执行 OS 级事中排队调度 + 空闲会话休眠
        var actionSummary: String?
        if let osMsg = await supervisor.tick(
            snapshot: interpreted,
            rawProcesses: rawSnapshot.processes,
            config: currentConfig,
            evaluation: evaluation
        ) {
            actionSummary = osMsg
        }
        if let hibMsg = await hibernator.tick(
            snapshot: interpreted,
            config: currentConfig,
            evaluation: evaluation
        ) {
            actionSummary = hibMsg
        }

        let brokerState = await broker.snapshot()
        let finalSuspended = await journal.records()
        let finalHibernated = await hibernator.hibernatedRecords()

        self.snapshot = interpreted
        self.scheduler = SchedulerSnapshot(
            brokerRunning: brokerState.running,
            brokerQueued: brokerState.queued,
            osSuspended: finalSuspended,
            hibernatedSessions: finalHibernated,
            redlineActive: evaluation.redlineActive,
            redlineReasons: evaluation.redlineReasons,
            effectiveCeilingPercent: evaluation.effectiveCeilingPercent,
            lastActionSummary: actionSummary ?? self.scheduler.lastActionSummary
        )
        if let actionSummary {
            self.statusBanner = actionSummary
        }
    }

    // MARK: - User Actions

    func setMode(_ mode: OperatingMode) {
        config.mode = mode
        config.customCeilingPercent = nil
        persistConfig()
        refreshNow()
    }

    func setCustomCeiling(_ value: Double?) {
        config.customCeilingPercent = value
        persistConfig()
    }

    func toggleAutoSupervisor(_ enabled: Bool) {
        config.autoOSSupervisorEnabled = enabled
        persistConfig()
    }

    func toggleAutoHibernate(_ enabled: Bool) {
        config.autoHibernateIdleSessionsEnabled = enabled
        persistConfig()
    }

    func togglePin(for group: InterpretedGroup) {
        if let matchedId = group.matchedPinRuleId {
            pins.removeAll { $0.id == matchedId }
            persistPins()
            statusBanner = "已取消 Pin：\(group.displayName)"
        } else {
            let newRule = group.suggestedPinRule ?? PinRule(
                kind: .processInstance,
                matchValue: "pid:\(group.rootPid)",
                displayName: group.displayName,
                isTemporary: true
            )
            pins.append(newRule)
            persistPins()
            statusBanner = "已 Pin 固定：\(group.displayName)"
        }
        refreshNow()
    }

    func freezeGroup(_ group: InterpretedGroup) {
        let raw = lastRawProcesses
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.supervisor.manualFreeze(group: group, rawProcesses: raw)
            self.statusBanner = ok ? "已暂停进程组：\(group.displayName)" : "无法暂停（受保护或已退出）：\(group.displayName)"
            await self.runSingleCycle()
        }
    }

    func resumeGroup(groupId: String) {
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.supervisor.manualResume(groupId: groupId)
            self.statusBanner = "已恢复 \(outcome.recoveredPids.count) 个进程"
            await self.runSingleCycle()
        }
    }

    func recoverAllSuspended() {
        Task { [weak self] in
            guard let self else { return }
            if let outcome = try? await self.journal.recoverAll() {
                self.statusBanner = "全部恢复完成：已唤醒 \(outcome.recoveredPids.count) 个进程"
            }
            await self.runSingleCycle()
        }
    }

    func promoteBrokerJob(jobId: String) {
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.broker.promote(jobId: jobId)
            self.statusBanner = ok ? "已插队放行任务" : "任务已不在队列中"
            await self.runSingleCycle()
        }
    }

    func cancelBrokerJob(jobId: String) {
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.broker.cancel(jobId: jobId)
            self.statusBanner = ok ? "已取消排队任务" : "取消失败"
            await self.runSingleCycle()
        }
    }

    func hibernateGroup(_ group: InterpretedGroup) {
        Task { [weak self] in
            guard let self else { return }
            if let rec = await self.hibernator.hibernate(group: group) {
                self.statusBanner = "已休眠会话：\(rec.title)（可一键 --resume）"
            } else {
                self.statusBanner = "该会话不支持无损自动休眠（缺少可恢复 session_id）"
            }
            await self.runSingleCycle(forceHerdr: true)
        }
    }

    func resumeHibernated(sessionId: String) {
        Task { [weak self] in
            guard let self else { return }
            let herdrRes = await self.herdrAdapter.poll(force: true)
            let ok = await self.hibernator.resume(sessionId: sessionId, activeSessions: herdrRes.sessions)
            self.statusBanner = ok ? "已发送 --resume 恢复会话" : "恢复失败，记录已保留以便重试"
            await self.runSingleCycle(forceHerdr: true)
        }
    }

    func executeCleanup(selectedGroupIds: Set<String>) {
        guard let snap = snapshot else { return }
        let targets = snap.cleanupCandidates.filter { selectedGroupIds.contains($0.id) }
        guard !targets.isEmpty else { return }
        let estimatedBytes = targets.reduce(UInt64(0)) { $0 + $1.totalFootprintBytes }
        let raw = lastRawProcesses

        Task { [weak self] in
            guard let self else { return }
            let res = await self.supervisor.manualTerminate(groups: targets, rawProcesses: raw)
            self.statusBanner = "清理完成：已终止 \(res.terminatedPids.count) 个进程（估算释放 \(ByteFormatter.format(estimatedBytes))）"
            await self.runSingleCycle(forceHerdr: true)
        }
    }

    // MARK: - Computed Menu Bar Label

    var menuBarTitle: String {
        guard let snap = snapshot else { return "--%" }
        let pct = Int(snap.memory.usedPercent.rounded())
        let qCount = scheduler.brokerQueued.count + scheduler.osSuspended.count
        if qCount > 0 {
            return "\(pct)% · Q\(qCount)"
        }
        return "\(pct)%"
    }

    var menuBarIconName: String {
        if scheduler.redlineActive {
            return "exclamationmark.triangle.fill"
        }
        if let snap = snapshot, snap.memory.usedPercent >= config.effectiveCeilingPercent {
            return "gauge.with.dots.needle.100percent"
        }
        return "memorychip"
    }

    var totalQueueBadgeCount: Int {
        scheduler.brokerRunning.count
            + scheduler.brokerQueued.count
            + scheduler.osSuspended.count
            + scheduler.hibernatedSessions.count
    }

    // MARK: - Helpers

    private func persistConfig() {
        try? store.saveConfig(config)
    }

    private func persistPins() {
        try? store.savePins(pins)
    }

    private func acquireSingleInstanceLock() -> Bool {
        try? paths.ensureDirectories()
        let lockPath = paths.stateDir.appendingPathComponent("memlane.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return false }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        lockFileDescriptor = fd
        return true
    }

    private func releaseSingleInstanceLock() {
        guard lockFileDescriptor >= 0 else { return }
        _ = flock(lockFileDescriptor, LOCK_UN)
        close(lockFileDescriptor)
        lockFileDescriptor = -1
    }

    private func installExitSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.shutdownSynchronously()
            NSApplication.shared.terminate(nil)
        }
        intSrc.resume()
        sigintSource = intSrc

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.shutdownSynchronously()
            NSApplication.shared.terminate(nil)
        }
        termSrc.resume()
        sigtermSource = termSrc
    }
}
