import MemLaneCore
import SwiftUI

enum ProcessFilterTab: String, CaseIterable {
    case all = "全部"
    case agent = "Agent"
    case pinned = "已 Pin"
    case cleanable = "可清理"
}

struct ProcessListView: View {
    let snapshot: InterpretedSnapshot?
    let onTogglePin: (InterpretedGroup) -> Void
    let onFreeze: (InterpretedGroup) -> Void
    let onResume: (String) -> Void
    let onHibernate: (InterpretedGroup) -> Void
    let onCleanup: (Set<String>) -> Void

    @State private var searchText: String = ""
    @State private var filter: ProcessFilterTab = .all
    @State private var expandedGroupId: String?
    @State private var showingCleanupDrawer: Bool = false
    @State private var selectedCleanupIds: Set<String> = []

    private var filteredGroups: [InterpretedGroup] {
        guard let groups = snapshot?.groups else { return [] }
        return groups.filter { group in
            switch filter {
            case .all:
                break
            case .agent:
                guard group.category == .agent else { return false }
            case .pinned:
                guard group.isPinned else { return false }
            case .cleanable:
                guard group.category != .fixed && !group.isPinned && !group.isFocused && group.canTerminate else { return false }
            }

            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if q.isEmpty { return true }
            return group.displayName.lowercased().contains(q)
                || group.subtitle.lowercased().contains(q)
                || group.commandLinePreview.lowercased().contains(q)
                || (group.cwd?.lowercased().contains(q) ?? false)
        }
    }

    private var defaultCleanupBytes: UInt64 {
        (snapshot?.cleanupCandidates ?? [])
            .filter(\.defaultSelectedForCleanup)
            .reduce(0) { $0 + $1.totalFootprintBytes }
    }

    var body: some View {
        VStack(spacing: 8) {
            if showingCleanupDrawer {
                cleanupConfirmationView
            } else {
                // 搜索 + 过滤胶囊
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("搜索进程、Agent 标题或脚本…", text: $searchText)
                            .textFieldStyle(.plain)
                            .font(.caption)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                }

                HStack(spacing: 6) {
                    ForEach(ProcessFilterTab.allCases, id: \.self) { tab in
                        Button {
                            filter = tab
                        } label: {
                            Text(tab.rawValue)
                                .font(.caption2.weight(filter == tab ? .semibold : .regular))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule().fill(filter == tab ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
                                )
                                .foregroundStyle(filter == tab ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    if let snap = snapshot {
                        Text("\(filteredGroups.count) 项")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        if snap.herdrAvailable {
                            Text("herdr 已连")
                                .font(.caption2)
                                .foregroundStyle(.green)
                        }
                    }
                }

                // 进程人话卡片列表
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(filteredGroups.prefix(60)) { group in
                            processRow(group)
                        }
                    }
                    .padding(.vertical, 2)
                }

                // 底部一键清理入口
                HStack {
                    Button {
                        let defaults = Set(
                            (snapshot?.cleanupCandidates ?? [])
                                .filter(\.defaultSelectedForCleanup)
                                .map(\.id)
                        )
                        selectedCleanupIds = defaults
                        showingCleanupDrawer = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles")
                            Text(defaultCleanupBytes > 0
                                 ? "一键清理未 Pin 项（默认可释 \(ByteFormatter.format(defaultCleanupBytes))）"
                                 : "查看可清理未 Pin 项")
                        }
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled((snapshot?.cleanupCandidates ?? []).isEmpty)
                }
            }
        }
    }

    private func processRow(_ group: InterpretedGroup) -> some View {
        let expanded = expandedGroupId == group.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        if group.isSuspendedByMemLane {
                            Image(systemName: "pause.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                        if group.category == .agent {
                            Text((group.agentSession?.agent ?? "AGENT").uppercased())
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Color.purple.opacity(0.18)))
                                .foregroundStyle(.purple)
                        }
                        Text(group.displayName)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }

                    HStack(spacing: 6) {
                        Text(group.subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if group.childCount > 0 {
                            Text("· +\(group.childCount) 子进程")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    expandedGroupId = expanded ? nil : group.id
                }

                Spacer(minLength: 4)

                // 足迹 + 安全标签
                VStack(alignment: .trailing, spacing: 2) {
                    Text(ByteFormatter.format(group.totalFootprintBytes))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                    Text(group.isFocused ? "前景活跃" : group.safetyBadge.displayText)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(badgeColor(for: group))
                }

                // 快捷操作按钮
                HStack(spacing: 4) {
                    if group.category != .fixed {
                        Button {
                            onTogglePin(group)
                        } label: {
                            Image(systemName: group.isPinned ? "pin.fill" : "pin")
                                .font(.caption)
                                .foregroundStyle(group.isPinned ? .blue : .secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(group.isPinned ? "取消 Pin" : "Pin 固定保护")
                    }

                    if group.isSuspendedByMemLane {
                        Button {
                            onResume(group.id)
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                        .buttonStyle(.borderless)
                        .help("恢复运行 (SIGCONT)")
                    } else if group.canFreeze && !group.isPinned && !group.isFocused {
                        Button {
                            onFreeze(group)
                        } label: {
                            Image(systemName: "pause.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("可逆暂停 (SIGSTOP)")
                    }

                    if let session = group.agentSession, session.canAutoResume, !group.isPinned, !group.isFocused {
                        Button {
                            onHibernate(group)
                        } label: {
                            Image(systemName: "moon.zzz")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("休眠会话并保存 --resume ID")
                    }
                }
            }

            if expanded {
                VStack(alignment: .leading, spacing: 3) {
                    Divider()
                    Text("PID \(group.rootPid) · PGID \(group.pgids.map(String.init).joined(separator: ",")) · CPU \(String(format: "%.1f%%", group.cpuPercent))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if let cwd = group.cwd, !cwd.isEmpty {
                        Text("目录：\(cwd)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text("命令：\(group.commandLinePreview)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(group.isSuspendedByMemLane ? Color.orange.opacity(0.08) : Color.primary.opacity(0.035))
        )
    }

    private var cleanupConfirmationView: some View {
        let candidates = snapshot?.cleanupCandidates ?? []
        let selectedBytes = candidates
            .filter { selectedCleanupIds.contains($0.id) }
            .reduce(UInt64(0)) { $0 + $1.totalFootprintBytes }

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("一键清理预览")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("返回") {
                    showingCleanupDrawer = false
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }

            Text("已自动排除全部系统常驻、已 Pin 与当前前景窗口。默认仅勾选孤儿进程与可安全清理后台项。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            ScrollView {
                VStack(spacing: 5) {
                    ForEach(candidates) { item in
                        let checked = selectedCleanupIds.contains(item.id)
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(
                                get: { checked },
                                set: { isOn in
                                    if isOn { selectedCleanupIds.insert(item.id) }
                                    else { selectedCleanupIds.remove(item.id) }
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .labelsHidden()

                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.displayName)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                Text(item.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(ByteFormatter.format(item.totalFootprintBytes))
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                        }
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.035)))
                    }
                }
            }

            HStack {
                Text("已选 \(selectedCleanupIds.count) 项 · 约释放 \(ByteFormatter.format(selectedBytes))")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                Spacer()
                Button("确认清理") {
                    let ids = selectedCleanupIds
                    showingCleanupDrawer = false
                    onCleanup(ids)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
                .disabled(selectedCleanupIds.isEmpty)
            }
        }
    }

    private func badgeColor(for group: InterpretedGroup) -> Color {
        if group.isFocused { return .blue }
        switch group.safetyBadge {
        case .untouchable: return .secondary
        case .suggestPin: return .blue
        case .safeToFreeze: return .orange
        case .safeToClean: return .green
        }
    }
}
