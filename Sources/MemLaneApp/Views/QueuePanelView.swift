import MemLaneCore
import SwiftUI

struct QueuePanelView: View {
    let scheduler: SchedulerSnapshot
    let config: MemLaneConfig
    let onPromote: (String) -> Void
    let onCancel: (String) -> Void
    let onResumeSuspended: (String) -> Void
    let onRecoverAll: () -> Void
    let onResumeHibernated: (String) -> Void
    let onToggleAutoSupervisor: (Bool) -> Void
    let onToggleAutoHibernate: (Bool) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 自动治理开关条
                HStack(spacing: 14) {
                    Toggle("自动冻结游离重进程", isOn: Binding(
                        get: { config.autoOSSupervisorEnabled },
                        set: { onToggleAutoSupervisor($0) }
                    ))
                    Toggle("空闲会话休眠", isOn: Binding(
                        get: { config.autoHibernateIdleSessionsEnabled },
                        set: { onToggleAutoHibernate($0) }
                    ))
                }
                .toggleStyle(.checkbox)
                .font(.caption)

                // 1. 事前 Broker 准入队列
                sectionHeader(
                    title: "Broker 工程排队",
                    meta: "运行 \(scheduler.brokerRunning.count) · 等待 \(scheduler.brokerQueued.count)"
                )

                if scheduler.brokerRunning.isEmpty && scheduler.brokerQueued.isEmpty {
                    emptyHint("当前无排队任务。使用 memlane run -- <命令> 或启用 Hook 自动接管重任务。")
                } else {
                    VStack(spacing: 6) {
                        ForEach(scheduler.brokerRunning) { job in
                            brokerRow(job: job, isRunning: true)
                        }
                        ForEach(scheduler.brokerQueued) { job in
                            brokerRow(job: job, isRunning: false)
                        }
                    }
                }

                // 2. 事中 OS 暂停队列
                HStack {
                    sectionHeader(
                        title: "OS 级暂停队列（SIGSTOP）",
                        meta: "\(scheduler.osSuspended.count) 组"
                    )
                    Spacer()
                    if !scheduler.osSuspended.isEmpty {
                        Button("全部恢复") {
                            onRecoverAll()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                if scheduler.osSuspended.isEmpty {
                    emptyHint("当前无被暂停的进程组。")
                } else {
                    VStack(spacing: 6) {
                        ForEach(scheduler.osSuspended) { record in
                            HStack(spacing: 8) {
                                Image(systemName: "pause.circle.fill")
                                    .foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.groupName)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Text("\(record.reason) · \(record.members.count) 个进程 · 原占 \(ByteFormatter.format(record.footprintAtStopBytes))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("恢复") {
                                    onResumeSuspended(record.id)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04)))
                        }
                    }
                }

                // 3. 已休眠 herdr 会话
                sectionHeader(
                    title: "已休眠 Agent 会话",
                    meta: "\(scheduler.hibernatedSessions.count) 个"
                )

                if scheduler.hibernatedSessions.isEmpty {
                    emptyHint("暂无休眠会话。Claude 空闲超过 \(config.idleHibernateMinutes) 分钟且水位偏紧时将自动保存 session_id 休眠。")
                } else {
                    VStack(spacing: 6) {
                        ForEach(scheduler.hibernatedSessions) { rec in
                            HStack(spacing: 8) {
                                Image(systemName: "moon.zzz.fill")
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(rec.agent.uppercased()) · \(rec.title)")
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Text("\(rec.cwd) · 释放约 \(ByteFormatter.format(rec.freedBytesEstimate))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("--resume") {
                                    onResumeHibernated(rec.sessionId)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04)))
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func brokerRow(job: BrokerJobInfo, isRunning: Bool) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(isRunning ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(isRunning
                     ? "运行中 · PID \(job.holderPid) · 预估 \(ByteFormatter.format(job.estimatedBytes))"
                     : "排队第 \(job.queuePosition) 位 · PID \(job.holderPid) · 预估 \(ByteFormatter.format(job.estimatedBytes))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            if !isRunning {
                Button("插队") {
                    onPromote(job.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            Button("取消") {
                onCancel(job.id)
            }
            .buttonStyle(.borderless)
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04)))
    }

    private func sectionHeader(title: String, meta: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
            Text(meta)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func emptyHint(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
    }
}
