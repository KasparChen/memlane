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
    var brokerErrorMessage: String?
    var statusBanner: String?
    var isRunning: Bool = false
    var menuBarTitle: String = "--%"
    var menuBarIconName: String = "memorychip"
    var isRedlineActive: Bool = false

    let paths: MemLanePaths
    let store: StateStore
    let telemetry: TelemetryEngine
    let herdrAdapter: HerdrAdapter
    let interpreter: ProcessInterpreter
    let journal: RecoveryJournal
    let broker: BrokerServer
    let supervisor: OSSupervisorQueue
    let hibernator: SessionHibernator

    @ObservationIgnored var panelVisible = false
    @ObservationIgnored private var isCycling = false
    @ObservationIgnored private var pendingCycle = false
    @ObservationIgnored private var pendingForceHerdr = false
    @ObservationIgnored private var cycleWaiters: [CheckedContinuation<Void, Never>] = []
    private var loopTask: Task<Void, Never>?
    private var sampledPins: [PinRule] = []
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
        self.interpreter = ProcessInterpreter(protectedProcessNames: initialConfig.protectedProcessNames ?? [])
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
                self.brokerErrorMessage = nil
            } catch {
                self.brokerErrorMessage = "新任务排队不可用（OS 监控与暂停仍生效）：\(error.localizedDescription)"
            }

            // 2. 崩溃恢复：启动即校验并恢复遗留 SIGSTOP 进程
            if let outcome = try? await self.journal.recoverAll(), !outcome.recoveredPids.isEmpty {
                self.statusBanner = "启动自愈：已恢复 \(outcome.recoveredPids.count) 个遗留暂停进程"
            }

            // 3. 周期采样与调度主循环
            while !Task.isCancelled {
                await self.runSingleCycle()
                // Return unused sampling and UI arenas only near the resident budget.
                if !self.panelVisible,
                   let bytes = self.telemetry.processSampler.readProcessFootprint(pid: getpid()),
                   bytes > 31 * 1_048_576 {
                    malloc_zone_pressure_relief(nil, 0)
                }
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
        if isCycling {
            pendingCycle = true
            if forceHerdr { pendingForceHerdr = true }
            await withCheckedContinuation { cycleWaiters.append($0) }
            return
        }
        isCycling = true
        var nextForce = forceHerdr
        var batchWaiters: [CheckedContinuation<Void, Never>] = []
        while true {
            await performCycle(forceHerdr: nextForce)
            for waiter in batchWaiters { waiter.resume() }
            batchWaiters.removeAll()
            if pendingCycle {
                pendingCycle = false
                nextForce = pendingForceHerdr
                pendingForceHerdr = false
                batchWaiters = cycleWaiters
                cycleWaiters.removeAll()
            } else {
                break
            }
        }
        isCycling = false
        let remaining = cycleWaiters
        cycleWaiters.removeAll()
        for waiter in remaining { waiter.resume() }
    }

    private func performCycle(forceHerdr: Bool) async {
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let rawSnapshot = await Task.detached(priority: .utility) { [telemetry = self.telemetry] in
            telemetry.captureSnapshot(frontmostAppPID: frontmostPID)
        }.value

        let herdrResult = await herdrAdapter.poll(force: forceHerdr)
        let suspendedRecords = await journal.records()
        let suspendedGroupIds = Set(suspendedRecords.map(\.id))
        let suspendedPids = Set(suspendedRecords.flatMap { $0.members.map(\.pid) })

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

        // 更新 Broker 运行态（Broker 自带 1s 死租约回收器）
        let hibernatedRecords = await hibernator.hibernatedRecords()
        await broker.updateRuntimeContext(
            config: currentConfig,
            memory: interpreted.memory,
            evaluation: evaluation,
            suspendedCount: suspendedRecords.count,
            hibernatedCount: hibernatedRecords.count
        )

        // 执行 OS 级事中排队调度（内含 pruneExitedRecords）+ 空闲会话休眠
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

        self.sampledPins = currentPins
        self.lastRawProcesses = rawSnapshot.processes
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
        self.syncMenuBarState()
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
        syncMenuBarState()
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
            let newRule: PinRule
            if let suggested = group.suggestedPinRule {
                newRule = suggested
            } else if let stableKey = group.memberIdentities.first?.stableKey {
                newRule = PinRule(
                    kind: .processInstance,
                    matchValue: stableKey,
                    displayName: group.displayName,
                    isTemporary: true
                )
            } else {
                return
            }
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
            await self.runSingleCycle()
            if !ok {
                self.statusBanner = "任务已离开排队队列"
            } else if self.scheduler.brokerRunning.contains(where: { $0.id == jobId }) {
                self.statusBanner = "已移至队首并开始运行"
            } else if self.scheduler.brokerQueued.contains(where: { $0.id == jobId }) {
                self.statusBanner = "已移至队首（等待水位与槽位放行）"
            } else {
                self.statusBanner = "已更新队列位置"
            }
        }
    }

    func cancelBrokerJob(jobId: String) {
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.broker.cancel(jobId: jobId)
            self.statusBanner = ok ? "已取消排队任务" : "任务已开始运行或已离队，无法取消排队"
            await self.runSingleCycle()
        }
    }

    func hibernateGroup(_ group: InterpretedGroup) {
        Task { [weak self] in
            guard let self else { return }
            if let rec = await self.hibernator.hibernate(group: group) {
                self.statusBanner = "已休眠会话：\(rec.title)（可随时唤醒）"
            } else if group.isSuspendedByMemLane {
                self.statusBanner = "请先恢复已暂停进程后再执行休眠"
            } else if let session = group.agentSession, !session.isIdleOrDone {
                self.statusBanner = "该会话仍在活跃运行，空闲后再休眠"
            } else {
                self.statusBanner = "该会话不支持无损休眠（缺少可恢复 session_id）"
            }
            await self.runSingleCycle(forceHerdr: true)
        }
    }

    func resumeHibernated(sessionId: String) {
        Task { [weak self] in
            guard let self else { return }
            let herdrRes = await self.herdrAdapter.poll(force: true)
            let ok = await self.hibernator.resume(sessionId: sessionId, activeSessions: herdrRes.sessions)
            self.statusBanner = ok ? "已发送唤醒请求，会话将在原窗格恢复" : "唤醒失败，记录已保留以便重试"
            await self.runSingleCycle(forceHerdr: true)
        }
    }

    private func isProtectedNow(_ group: InterpretedGroup) -> Bool {
        sampledPins != pins || group.category == .fixed || group.isPinned || group.isFocused
            || NSWorkspace.shared.frontmostApplication.map { group.memberPids.contains($0.processIdentifier) } == true
    }

    func terminateGroup(_ group: InterpretedGroup) {
        if group.isSuspendedByMemLane {
            terminateSuspendedGroup(groupId: group.id)
            return
        }
        Task {
            guard let current = snapshot?.groups.first(where: { $0.id == group.id }),
                  current.memberIdentities == group.memberIdentities,
                  !current.isSuspendedByMemLane, !isProtectedNow(current) else {
                await runSingleCycle()
                statusBanner = "进程组已变化或受保护，未结束"
                return
            }
            let raw = lastRawProcesses
            let result = await supervisor.manualClose(group: current, rawProcesses: raw)
            await reportTermination(result)
        }
    }

    func terminateSuspendedGroup(groupId: String) {
        Task {
            guard let group = snapshot?.groups.first(where: { $0.id == groupId }),
                  !isProtectedNow(group) else {
                await runSingleCycle()
                statusBanner = "暂停组已变化或受保护，未结束"
                return
            }
            let result = await supervisor.manualTerminateSuspended(groupId: groupId)
            await reportTermination(result)
        }
    }

    private func reportTermination(_ result: (terminatedPids: [Int32], skippedCount: Int)) async {
        await runSingleCycle()
        statusBanner = result.terminatedPids.isEmpty && result.skippedCount == 0
            ? "进程组已退出或已恢复"
            : "已结束 \(result.terminatedPids.count) 个进程，跳过或未退出 \(result.skippedCount) 个"
    }

    func terminateRunningBrokerJob(jobId: String) {
        Task {
            if let job = scheduler.brokerRunning.first(where: { $0.id == jobId }),
               let group = snapshot?.groups.first(where: { $0.memberPids.contains(job.holderPid) }),
               isProtectedNow(group) {
                await runSingleCycle()
                statusBanner = "任务进程受保护，未结束"
                return
            }
            let ok = await broker.terminateRunning(jobId: jobId)
            await runSingleCycle()
            statusBanner = ok ? "已请求结束任务或清理失效记录" : "任务已离队或无法发送结束信号"
        }
    }

    func dismissHibernated(sessionId: String) {
        Task {
            let ok = await hibernator.dismiss(sessionId: sessionId)
            await runSingleCycle()
            statusBanner = ok ? "已移除休眠记录" : "无法移除休眠记录，请检查会话状态后重试"
        }
    }

    func executeCleanup(selectedGroupIds: Set<String>) {
        guard let snap = snapshot else { return }
        if sampledPins != pins {
            statusBanner = "Pin 规则刚发生变更，请刷新后再确认清理"
            refreshNow()
            return
        }
        let targets = snap.cleanupCandidates.filter { selectedGroupIds.contains($0.id) && !isProtectedNow($0) }
        guard !targets.isEmpty else {
            self.statusBanner = "所选条目已转为受保护或已退出，未执行清理"
            return
        }
        let estimatedBytes = targets.reduce(UInt64(0)) { $0 + $1.totalFootprintBytes }
        let raw = lastRawProcesses

        Task { [weak self] in
            guard let self else { return }
            let res = await self.supervisor.manualTerminate(groups: targets, rawProcesses: raw)
            if res.skippedCount > 0 {
                self.statusBanner = "已终止 \(res.terminatedPids.count) 个进程，跳过 \(res.skippedCount) 个受保护或未退出项"
            } else {
                self.statusBanner = "清理完成：已终止 \(res.terminatedPids.count) 个进程（约释放 \(PanelSize.string(estimatedBytes))）"
            }
            await self.runSingleCycle(forceHerdr: true)
        }
    }

    // MARK: - Menu Bar State

    var waitingQueueCount: Int {
        scheduler.brokerQueued.count + scheduler.osSuspended.count
    }

    private func syncMenuBarState() {
        let nextRedline = scheduler.redlineActive
        if isRedlineActive != nextRedline { isRedlineActive = nextRedline }

        let nextTitle: String
        if let snap = snapshot {
            let pct = Int(snap.memory.usedPercent.rounded())
            let qCount = waitingQueueCount
            nextTitle = qCount > 0 ? "\(pct)% | \(qCount)" : "\(pct)%"
        } else {
            nextTitle = "--%"
        }
        if menuBarTitle != nextTitle { menuBarTitle = nextTitle }

        let nextIcon: String
        if nextRedline {
            nextIcon = "exclamationmark.triangle.fill"
        } else if let snap = snapshot, snap.memory.usedPercent >= config.effectiveCeilingPercent {
            nextIcon = "gauge.with.dots.needle.100percent"
        } else {
            nextIcon = "memorychip"
        }
        if menuBarIconName != nextIcon { menuBarIconName = nextIcon }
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
