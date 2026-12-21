import MemLaneCore
import SwiftUI

struct QueuePanelView: View {
    let scheduler: SchedulerSnapshot
    let config: MemLaneConfig
    let onPromote: (String) -> Void
    let onTerminateSuspended: (String) -> Void
    let onTerminateRunning: (String) -> Void
    let onDismissHibernated: (String) -> Void
    @State private var confirming: String?
    let onCancel: (String) -> Void
    let onResumeSuspended: (String) -> Void
    let onRecoverAll: () -> Void
    let onResumeHibernated: (String) -> Void
    let onToggleAutoSupervisor: (Bool) -> Void
    let onToggleAutoHibernate: (Bool) -> Void

    @Environment(\.colorScheme) private var scheme
    private var palette: PinePalette { scheme.pine }
    @State private var showRunning: Bool = true
    @State private var showHibernated: Bool = true
    @State private var showAutomation: Bool = false

    private var allEmpty: Bool {
        scheduler.brokerQueued.isEmpty
            && scheduler.osSuspended.isEmpty
            && scheduler.brokerRunning.isEmpty
            && scheduler.hibernatedSessions.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                if allEmpty {
                    // 全部空闲时合并为一条清晰接入说明，避免三段灰字占位
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(palette.accent)
                            Text("当前没有排队或被暂停的任务")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        Text("通过 `memlane run -- <命令>` 或 Agent Hook 提交重任务时，会在此按内存预算有序排队；绕过 Broker 的游离高内存进程超线时也会由 OS 队列可逆暂停。")
                            .font(.caption2)
                            .foregroundStyle(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(MemLaneTheme.subtleSurface)
                    )
                } else {
                    // 1. 最优先：等待放行的 Broker 任务（用户点 79% | N 第一眼要找的对象）
                    if !scheduler.brokerQueued.isEmpty {
                        sectionHeader(title: "等待放行", count: scheduler.brokerQueued.count, accent: palette.waiting, icon: "hourglass")
                        dividedRows(scheduler.brokerQueued, keepConfirmId: { _ in nil }) { job in
                            waitingBrokerRow(job: job)
                        }
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(MemLaneTheme.queueTint.opacity(0.55)))
                    }

                    // 2. 紧随其后：OS 级已暂停进程组（SIGSTOP）
                    if !scheduler.osSuspended.isEmpty {
                        HStack {
                            sectionHeader(title: "OS 暂停", count: scheduler.osSuspended.count, accent: palette.waiting, icon: "pause.circle")
                            Spacer()
                            Button("全部恢复") {
                                confirming = nil
                                onRecoverAll()
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(palette.accent)
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(minHeight: 24)
                        }
                        dividedRows(scheduler.osSuspended, keepConfirmId: suspendedConfirmId) { record in
                            suspendedRow(record: record)
                        }
                    }

                    // 3. 运行中 Broker 任务
                    if !scheduler.brokerRunning.isEmpty {
                        DisclosureGroup(isExpanded: $showRunning) {
                            dividedRows(scheduler.brokerRunning, keepConfirmId: runningConfirmId) { job in
                                runningBrokerRow(job: job)
                            }
                            .padding(.top, 1)
                        } label: {
                            sectionHeader(title: "运行中", count: scheduler.brokerRunning.count, accent: palette.accent)
                        }
                    }

                    // 4. 已休眠 herdr 会话
                    if !scheduler.hibernatedSessions.isEmpty {
                        DisclosureGroup(isExpanded: $showHibernated) {
                            dividedRows(scheduler.hibernatedSessions, keepConfirmId: { _ in nil }) { rec in
                                hibernatedRow(rec: rec)
                            }
                            .padding(.top, 1)
                        } label: {
                            sectionHeader(title: "已休眠会话", count: scheduler.hibernatedSessions.count, accent: .secondary)
                        }
                    }
                }

                // 自动治理策略收在队列下方，不抢首屏实时任务焦点
                DisclosureGroup(isExpanded: $showAutomation) {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("超线自动暂停游离重进程（SIGSTOP）", isOn: Binding(
                            get: { config.autoOSSupervisorEnabled },
                            set: { onToggleAutoSupervisor($0) }
                        ))
                        Toggle("Claude 空闲超过 \(config.idleHibernateMinutes) 分钟自动休眠", isOn: Binding(
                            get: { config.autoHibernateIdleSessionsEnabled },
                            set: { onToggleAutoHibernate($0) }
                        ))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                    .padding(.top, 6)
                } label: {
                    HStack(spacing: 6) {
                        Text("自动调度策略")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.secondary)
                        Text(automationSummary)
                            .font(.caption2)
                            .foregroundStyle(palette.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(MemLaneTheme.subtleSurface)
                )
            }
            .padding(.vertical, 2)
        }
    }

    private var automationSummary: String {
        switch (config.autoOSSupervisorEnabled, config.autoHibernateIdleSessionsEnabled) {
        case (true, true): return "OS 暂停 + 空闲休眠已开"
        case (true, false): return "仅 OS 暂停已开"
        case (false, true): return "仅空闲休眠已开"
        case (false, false): return "全手动"
        }
    }

    private func waitingBrokerRow(job: BrokerJobInfo) -> some View {
        HStack(spacing: 8) {
            Text("\(job.queuePosition)")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(palette.waiting)
                .frame(width: 21, height: 21)
                .background(palette.waiting.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(job.label)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text("PID \(String(job.holderPid)) · 预估 \(PanelSize.string(job.estimatedBytes))")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 4)
            if job.queuePosition > 1 {
                Button("移到队首") {
                    confirming = nil
                    onPromote(job.id)
                }
                .buttonStyle(PineAction())
            } else {
                Text("队首")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.waiting)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(palette.waiting.opacity(0.14)))
            }
            RowCloseButton(id: "wait:" + job.id, confirming: $confirming, help: "取消排队", immediate: true) {
                onCancel(job.id)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private func runningConfirmId(_ job: BrokerJobInfo) -> String {
        "run:\(job.id)|\(job.holderPid):\(job.holderStartSec).\(job.holderStartUsec)"
    }

    private func suspendedConfirmId(_ record: SuspendedProcessRecord) -> String {
        "stop:\(record.id)|" + record.members.map(\.stableKey).joined(separator: ",")
    }

    private func runningBrokerRow(job: BrokerJobInfo) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(palette.accent)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.label)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text("PID \(String(job.holderPid)) · 预估 \(PanelSize.string(job.estimatedBytes))")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.secondary)
                    .monospacedDigit()
            }
            Spacer()
            RowCloseButton(id: runningConfirmId(job), confirming: $confirming, help: "结束运行中任务") {
                onTerminateRunning(job.id)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }

    private func suspendedRow(record: SuspendedProcessRecord) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(record.groupName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text("\(record.reason) · \(record.members.count) 个进程 · 暂停前 \(PanelSize.string(record.footprintAtStopBytes))")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("恢复") {
                confirming = nil
                onResumeSuspended(record.id)
            }
            .buttonStyle(PineAction())
            RowCloseButton(id: suspendedConfirmId(record), confirming: $confirming, help: "结束此暂停进程组") {
                onTerminateSuspended(record.id)
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
    }

    private func hibernatedRow(rec: HibernatedSessionRecord) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "moon.zzz.fill")
                .font(.caption)
                .foregroundStyle(palette.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(rec.agent.uppercased()) · \(rec.title)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text("\(rec.cwd) · 释放约 \(PanelSize.string(rec.freedBytesEstimate))")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("唤醒会话") {
                onResumeHibernated(rec.sessionId)
            }
            .buttonStyle(PineAction())
            .help("通过 herdr 恢复原会话")
            RowCloseButton(id: "sleep:" + rec.sessionId, confirming: $confirming, help: "关闭并移除此休眠项", immediate: true) {
                onDismissHibernated(rec.sessionId)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }

    private func dividedRows<Item: Identifiable, Row: View>(
        _ items: [Item],
        keepConfirmId: @escaping (Item) -> String?,
        @ViewBuilder row: @escaping (Item) -> Row
    ) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                row(item)
                    .simultaneousGesture(TapGesture().onEnded {
                        if confirming != keepConfirmId(item) { confirming = nil }
                    })
                if idx < items.count - 1 {
                    Divider().overlay(MemLaneTheme.hairline)
                }
            }
        }
    }

    private func sectionHeader(title: String, count: Int, accent: Color, icon: String? = nil) -> some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .foregroundStyle(accent)
            }
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(accent)
            Text("\(count)")
                .font(.system(size: 10.5, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(accent)
        }
    }
}
