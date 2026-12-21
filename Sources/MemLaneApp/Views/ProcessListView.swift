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
    let onTerminate: (InterpretedGroup) -> Void
    @State private var confirming: String?
    let onResume: (String) -> Void
    let onHibernate: (InterpretedGroup) -> Void
    let onCleanup: (Set<String>) -> Void

    @Environment(\.colorScheme) private var scheme
    private var palette: PinePalette { scheme.pine }
    @State private var searchText: String = ""
    @State private var filter: ProcessFilterTab = .all
    @State private var expandedGroupId: String?
    @State private var displayLimit: Int = 60
    @State private var showingCleanupDrawer: Bool = false
    @State private var previewCandidateIds: [String] = []
    @State private var selectedCleanupIds: Set<String> = []

    private func computeFilteredGroups() -> [InterpretedGroup] {
        guard let groups = snapshot?.groups else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return groups.filter { group in
            switch filter {
            case .all:
                break
            case .agent:
                guard group.category == .agent else { return false }
            case .pinned:
                guard group.isPinned else { return false }
            case .cleanable:
                guard group.isCleanupCandidate else { return false }
            }
            if query.isEmpty { return true }
            return group.displayName.localizedStandardContains(query)
                || group.subtitle.localizedStandardContains(query)
                || group.commandLinePreview.localizedStandardContains(query)
                || (group.cwd?.localizedStandardContains(query) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            if showingCleanupDrawer {
                cleanupConfirmationView
            } else {
                let groups = computeFilteredGroups()
                let cleanupAll = snapshot?.cleanupCandidates ?? []
                let defaultCleanup = cleanupAll.filter(\.defaultSelectedForCleanup)
                let defaultBytes = defaultCleanup.reduce(UInt64(0)) { $0 + $1.totalFootprintBytes }

                // 单行紧凑工具栏：搜索（带清空按钮）+ 原生筛选菜单 + 计数
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("", text: $searchText)
                            .accessibilityLabel("搜索进程、会话或脚本")
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .background(alignment: .leading) {
                                if searchText.isEmpty {
                                    Text("搜索进程、会话或脚本").font(.system(size: 12))
                                        .foregroundStyle(palette.secondary).allowsHitTesting(false)
                                }
                            }
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("清空搜索")
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 29)
                    .background(MemLaneTheme.subtleSurface, in: Capsule())
                    .overlay { Capsule().strokeBorder(palette.accent.opacity(0.19), lineWidth: 0.7) }

                    Menu {
                        ForEach(ProcessFilterTab.allCases, id: \.self) { tab in
                            Button {
                                filter = tab
                                displayLimit = 60
                            } label: {
                                if filter == tab {
                                    Label(tab.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(tab.rawValue)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(filter.rawValue + "  " + String(groups.count))
                                .font(.system(size: 12, weight: .medium)).monospacedDigit()
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 29)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(filter == .all ? MemLaneTheme.subtleSurface : palette.accent.opacity(0.14))
                        )
                        .foregroundStyle(filter == .all ? Color.primary : palette.accent)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                // 进程列表（原生细分隔线行 + 完整空态/加载态/分页展开）
                if snapshot == nil {
                    emptyStateBox(
                        icon: "memorychip",
                        title: "正在采集系统物理内存…",
                        subtitle: "首次采样约需 1–2 秒。"
                    )
                } else if groups.isEmpty {
                    emptyStateBox(
                        icon: filter == .cleanable ? "checkmark.shield" : "magnifyingglass",
                        title: emptyTitle,
                        subtitle: emptySubtitle,
                        actionTitle: (!searchText.isEmpty || filter != .all) ? "显示全部进程" : nil,
                        action: {
                            searchText = ""
                            filter = .all
                            displayLimit = 60
                        }
                    )
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            let visible = Array(groups.prefix(displayLimit))
                            ForEach(Array(visible.enumerated()), id: \.element.id) { index, group in
                                ProcessRowView(
                                    group: group,
                                    expanded: expandedGroupId == group.id,
                                    confirming: $confirming,
                                    onToggleExpand: { expandedGroupId = expandedGroupId == group.id ? nil : group.id },
                                    onTogglePin: { onTogglePin(group) },
                                    onFreeze: { onFreeze(group) },
                                    onTerminate: { onTerminate(group) },
                                    onResume: { onResume(group.id) },
                                    onHibernate: { onHibernate(group) }
                                )
                                if index < visible.count - 1 {
                                    Divider()
                                        .overlay(MemLaneTheme.hairline)
                                        .padding(.leading, 53)
                                }
                            }

                            if groups.count > displayLimit {
                                let remaining = groups.count - displayLimit
                                Button {
                                    displayLimit += 60
                                } label: {
                                    Text("显示其余 \(remaining) 项（共 \(groups.count) 项）")
                                        .font(.caption)
                                        .foregroundStyle(palette.accent)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                // 底部清晰清理预览入口（明确说明不受当前搜索/筛选限制）
                HStack(spacing: 8) {
                    Button {
                        previewCandidateIds = cleanupAll.map(\.id)
                        selectedCleanupIds = Set(defaultCleanup.map(\.id))
                        showingCleanupDrawer = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checklist")
                                .foregroundStyle(palette.accent)
                            Text("预览全部可清理项")
                                .font(.system(size: 12.5, weight: .semibold))
                            Spacer()
                            if defaultBytes > 0 {
                                Text("默认 \(defaultCleanup.count) 组 · \(PanelSize.string(defaultBytes))")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.secondary)
                            } else {
                                Text("共 \(cleanupAll.count) 组")
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right").font(.caption2)
                        }
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(PinePress())
                    .pineSurface(radius: 13)
                    .disabled(cleanupAll.isEmpty)
                }
            }
        }
    }

    private var emptyTitle: String {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "没有匹配的进程"
        }
        switch filter {
        case .all: return "暂无进程数据"
        case .agent: return "当前无活跃 Agent 会话"
        case .pinned: return "尚未 Pin 固定任何项"
        case .cleanable: return "当前没有可安全清理项"
        }
    }

    private var emptySubtitle: String {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "换个关键词，或清空筛选查看全部进程。"
        }
        switch filter {
        case .all: return "点击右上角刷新重新采样。"
        case .agent:
            return (snapshot?.herdrAvailable ?? false)
                ? "herdr 已连接，开启 Claude / Codex 等 Agent 会话后会自动显示标题。"
                : "未检测到 herdr 守护进程，Agent 会话标题可能缺失。"
        case .pinned: return "点击任意进程行右侧的图钉按钮，即可长期保护不误清理。"
        case .cleanable: return "所有系统常驻、已 Pin 与当前前景窗口均已自动保护。"
        }
    }

    private var cleanupConfirmationView: some View {
        let liveCandidates = snapshot?.cleanupCandidates ?? []
        let liveById = Dictionary(uniqueKeysWithValues: liveCandidates.map { ($0.id, $0) })
        let allGroupsById = Dictionary(uniqueKeysWithValues: (snapshot?.groups ?? []).map { ($0.id, $0) })

        // 保留预览打开时的名单顺序，并补充新出现的候选项；实时核验是否仍有效
        let previewIdSet = Set(previewCandidateIds)
        let orderedIds = previewCandidateIds + liveCandidates.map(\.id).filter { !previewIdSet.contains($0) }
        let validSelected = liveCandidates.filter { selectedCleanupIds.contains($0.id) }
        let validSelectedIds = Set(validSelected.map(\.id))
        let selectedBytes = validSelected.reduce(UInt64(0)) { $0 + $1.totalFootprintBytes }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    showingCleanupDrawer = false
                } label: {
                    Label("返回", systemImage: "chevron.left")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)

                Text("全部可清理项（不受搜索限制）")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)

                Spacer()

                Button(validSelectedIds.isEmpty ? "全选默认" : "清空") {
                    if validSelectedIds.isEmpty {
                        selectedCleanupIds = Set(liveCandidates.filter(\.defaultSelectedForCleanup).map(\.id))
                    } else {
                        selectedCleanupIds.removeAll()
                    }
                }
                .buttonStyle(.borderless)
                .font(.caption2)
                .foregroundStyle(palette.accent)
            }

            Text("已自动排除系统常驻、已 Pin 与当前前景窗口。未保存的工作可能丢失，终止后无法撤销。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(orderedIds, id: \.self) { id in
                        if let item = liveById[id] {
                            let checked = validSelectedIds.contains(item.id)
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
                                Text(PanelSize.string(item.totalFootprintBytes))
                                    .font(.caption.weight(.semibold))
                                    .monospacedDigit()
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 6)
                            Divider().overlay(MemLaneTheme.hairline)
                        } else if let stale = allGroupsById[id] {
                            HStack(spacing: 8) {
                                Image(systemName: "shield.lefthalf.filled")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(stale.displayName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Text(stale.isFocused ? "已转为前景活跃，自动排除" : "状态已变化，自动排除")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 6)
                            Divider().overlay(MemLaneTheme.hairline)
                        }
                    }
                }
            }

            HStack {
                Text("有效 \(validSelectedIds.count) 组 · 估算 \(PanelSize.string(selectedBytes))")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Button(validSelectedIds.isEmpty ? "请选择条目" : "终止所选 \(validSelectedIds.count) 组") {
                    let ids = validSelectedIds
                    showingCleanupDrawer = false
                    onCleanup(ids)
                }
                .buttonStyle(.borderedProminent)
                .tint(MemLaneTheme.redline)
                .controlSize(.small)
                .disabled(validSelectedIds.isEmpty)
            }
        }
    }

    private func emptyStateBox(
        icon: String,
        title: String,
        subtitle: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ProcessRowView: View {
    let group: InterpretedGroup
    let expanded: Bool
    @Binding var confirming: String?
    let onToggleExpand: () -> Void
    let onTogglePin: () -> Void
    let onFreeze: () -> Void
    let onTerminate: () -> Void
    let onResume: () -> Void
    let onHibernate: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false
    private var palette: PinePalette { scheme.pine }

    private var canHibernate: Bool {
        guard !group.isSuspendedByMemLane,
              !group.isPinned,
              !group.isFocused,
              group.category != .fixed,
              let session = group.agentSession
        else { return false }
        return session.canAutoResume && session.isIdleOrDone
    }

    private var statusLine: String {
        var parts: [String] = []
        if group.isSuspendedByMemLane {
            parts.append("已暂停")
        } else if group.isFocused {
            parts.append("前景活跃")
        } else if group.isPinned {
            parts.append("已 Pin")
        } else if group.category == .fixed {
            parts.append("系统常驻")
        }
        if !group.subtitle.isEmpty {
            let subtitle = group.subtitle
                .replacingOccurrences(of: "Zen 浏览器 · ", with: "")
                .replacingOccurrences(of: "协作客户端 · ", with: "")
                .replacingOccurrences(of: "（可安全清理）", with: " · 可安全清理")
            parts.append(subtitle)
        }
        return parts.joined(separator: " · ")
    }

    private var closeConfirmId: String {
        group.id + "|" + group.memberIdentities.map(\.stableKey).joined(separator: ",")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                Button(action: onToggleExpand) {
                    HStack(alignment: .center, spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.secondary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .frame(width: 12, height: 16)

                        if group.agentSession == nil {
                            ProcessGlyph(group: group)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                if group.isSuspendedByMemLane {
                                    Image(systemName: "pause.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(palette.waiting)
                                }
                                if group.category == .agent {
                                    Text((group.agentSession?.agent ?? "AGENT").uppercased())
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 1)
                                        .background(
                                            RoundedRectangle(cornerRadius: 3.5)
                                                .fill(palette.accent.opacity(0.14))
                                        )
                                        .foregroundStyle(palette.accent)
                                }
                                Text(group.agentSession?.title ?? group.displayName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.text)
                                    .lineLimit(1)
                            }

                            HStack(spacing: 5) {
                                Text(statusLine)
                                    .font(.system(size: 11))
                                    .foregroundStyle(group.isSuspendedByMemLane ? palette.waiting : palette.secondary)
                                    .lineLimit(1)
                                if group.childCount > 0 && group.agentSession == nil {
                                    Text("· \(group.childCount) 个子进程")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.secondary)
                                        .monospacedDigit()
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Text(PanelSize.string(group.totalFootprintBytes))
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .frame(minWidth: 56, alignment: .trailing)

                if group.isSuspendedByMemLane {
                    Button("恢复") {
                        confirming = nil
                        onResume()
                    }
                    .buttonStyle(PineAction())
                } else if group.category != .fixed {
                    Button {
                        confirming = nil
                        onTogglePin()
                    } label: {
                        Image(systemName: group.isPinned ? "pin.fill" : "pin")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(group.isPinned ? palette.pinned : palette.secondary)
                            .frame(width: MemLaneTheme.hitTarget, height: MemLaneTheme.hitTarget)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(group.isPinned ? palette.pinned.opacity(0.12) : .clear)
                            )
                    }
                    .buttonStyle(PinePress())
                    .accessibilityLabel(group.isPinned ? "取消 Pin 固定" : "Pin 固定保护")
                    .help(group.isPinned ? "取消 Pin 固定" : "Pin 固定保护")
                } else {
                    Color.clear.frame(width: MemLaneTheme.hitTarget, height: MemLaneTheme.hitTarget)
                }

                if group.category == .fixed {
                    Color.clear.frame(width: MemLaneTheme.hitTarget, height: MemLaneTheme.hitTarget)
                } else {
                    let protection = group.isPinned ? "已 Pin 固定，取消 Pin 后可关闭"
                        : (group.isFocused ? "当前前景窗口已保护" : nil)
                    RowCloseButton(id: closeConfirmId, confirming: $confirming,
                                   help: protection ?? "结束此进程组", disabled: protection != nil,
                                   action: onTerminate)
                }
            }

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.displayName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("PID \(String(group.rootPid)) · PGID \(group.pgids.map { String($0) }.joined(separator: ", ")) · CPU \(String(format: "%.1f%%", group.cpuPercent))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)

                    if let cwd = group.cwd, !cwd.isEmpty {
                        Text("目录：\(cwd)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Text("命令：\(group.commandLinePreview)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .textSelection(.enabled)

                    HStack(spacing: 8) {
                        if !group.isSuspendedByMemLane && group.canFreeze && !group.isPinned && !group.isFocused {
                            Button {
                                confirming = nil
                                onFreeze()
                            } label: {
                                Label("可逆暂停 (SIGSTOP)", systemImage: "pause.fill")
                                    .font(.caption2)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }

                        if canHibernate {
                            Button {
                                confirming = nil
                                onHibernate()
                            } label: {
                                Label("休眠会话", systemImage: "moon.zzz")
                                    .font(.caption2)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        } else if let session = group.agentSession, !group.isPinned, !group.isFocused, !group.isSuspendedByMemLane {
                            Text(session.canAutoResume ? "会话活跃中，空闲后可休眠" : "无 session_id，不支持自动休眠")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                    }
                    .padding(.top, 2)
                }
                .padding(.leading, 18)
                .padding(.trailing, 4)
                .padding(.top, 2)
                .padding(.bottom, 4)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    group.isSuspendedByMemLane ? MemLaneTheme.queueTint
                    : (hovered || expanded ? MemLaneTheme.hoverSurface : Color.clear)
                )
        )
        .simultaneousGesture(TapGesture().onEnded {
            if confirming != closeConfirmId { confirming = nil }
        })
        .onHover { hovered = $0 }
    }
}

struct RowCloseButton: View {
    let id: String
    @Binding var confirming: String?
    let help: String
    var disabled = false
    var immediate = false
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var armed: Bool { !disabled && !immediate && confirming == id }

    var body: some View {
        Button {
            if immediate || armed {
                confirming = nil
                action()
            } else {
                confirming = id
            }
        } label: {
            ZStack {
                if armed {
                    Text("结束").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 20)
                        .background(MemLaneTheme.redline, in: Capsule())
                } else {
                    Image(systemName: "xmark.circle").font(.system(size: 14, weight: .medium))
                        .foregroundStyle(PinePalette(dark: scheme == .dark).secondary)
                }
            }
            .frame(width: MemLaneTheme.hitTarget, height: MemLaneTheme.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(PinePress())
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .help(armed ? "再次点击确认结束" : help)
        .accessibilityLabel(armed ? "确认结束" : help)
        .task(id: armed) {
            guard armed else { return }
            do { try await Task.sleep(for: .milliseconds(3500)) } catch { return }
            if confirming == id { confirming = nil }
        }
        .onChange(of: disabled) { _, value in if value && confirming == id { confirming = nil } }
        .onDisappear { if confirming == id { confirming = nil } }
    }
}
