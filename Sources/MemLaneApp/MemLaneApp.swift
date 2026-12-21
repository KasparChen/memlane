import AppKit
import MemLaneCore
import SwiftUI

enum PopoverTab: String, CaseIterable {
    case processes = "进程与清理"
    case queues = "排队与休眠"
}

enum BrandAssets {
    @MainActor static let trayTemplateImage: NSImage? = {
        if let url = Bundle.main.url(forResource: "TrayIconTemplate@2x", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            img.size = NSSize(width: 17, height: 17)
            img.isTemplate = true
            return img
        }
        if let url = Bundle.main.url(forResource: "TrayIconTemplate", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            img.size = NSSize(width: 17, height: 17)
            img.isTemplate = true
            return img
        }
        return nil
    }()
}

struct MemLanePopoverView: View {
    let coordinator: MemLaneCoordinator
    @AppStorage("panelAppearance") private var appearance: PanelAppearance = .system
    @State private var showAppearance = false
    @State private var draftCeiling: Double?
    @State private var selectedTab: PopoverTab = .processes
    @State private var didApplyInitialTab: Bool = false

    @Environment(\.colorScheme) private var scheme
    private var palette: PinePalette { appearance.resolve(scheme).pine }

    private var headroom: Double {
        (draftCeiling ?? coordinator.config.effectiveCeilingPercent) - (coordinator.snapshot?.memory.usedPercent ?? 0)
    }

    private var distance: String {
        guard let memory = coordinator.snapshot?.memory else { return "" }
        let diff = headroom
        let bytes = UInt64(Double(memory.totalPhysicalBytes) * (abs(diff) / 100))
        return (diff < 0 ? "已超上限 " : "距上限 ") + PanelSize.string(bytes)
    }

    var body: some View {
        panel.environment(\.colorScheme, appearance.resolve(scheme))
    }

    private var panel: some View {
        VStack(spacing: 8) {
            VStack(spacing: 5) {
                // 顶部品牌栏：松绿标志 + herdr 状态点 + 刷新 + 更多菜单（退出移入菜单防误触）
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        if let trayImg = BrandAssets.trayTemplateImage, !coordinator.scheduler.redlineActive {
                            Image(nsImage: trayImg)
                                .renderingMode(.template)
                                .foregroundStyle(palette.accent)
                        } else {
                            Image(systemName: coordinator.menuBarIconName)
                                .foregroundStyle(coordinator.scheduler.redlineActive ? MemLaneTheme.redline : palette.accent)
                        }
                        Text("MemLane")
                            .font(.system(size: 15, weight: .bold))
                    }

                    if let snap = coordinator.snapshot {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(snap.herdrAvailable ? palette.accent : Color.secondary.opacity(0.45))
                                .frame(width: 5.5, height: 5.5)
                            Text(snap.herdrAvailable ? "herdr" : "无 herdr")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(palette.secondary)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .help(snap.herdrAvailable ? "已关联 herdr 会话标题" : "未检测到 herdr 守护进程，Agent 标题可能缺失")
                    }

                    Spacer(minLength: 1)
                    Text(distance)
                        .font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(headroom <= 0 ? palette.waiting : palette.accent)
                        .lineLimit(1).minimumScaleFactor(0.82)

                    Button { showAppearance.toggle() } label: {
                        Image(systemName: appearance.symbol)
                            .font(.system(size: 14,weight: .medium))
                            .foregroundStyle(showAppearance ? palette.accent : palette.secondary)
                            .frame(width: 24,height: 24)
                    }
                    .buttonStyle(PinePress())
                    .accessibilityLabel("外观 · " + appearance.title)
                    .help("外观 · " + appearance.title)
                    Button {
                        coordinator.refreshNow()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.secondary)
                            .frame(width: MemLaneTheme.hitTarget, height: MemLaneTheme.hitTarget)
                    }
                    .buttonStyle(PinePress())
                    .help("立即刷新采样")

                    Menu {
                        Toggle("自动冻结游离重进程", isOn: Binding(
                            get: { coordinator.config.autoOSSupervisorEnabled },
                            set: { coordinator.toggleAutoSupervisor($0) }
                        ))
                        Toggle("空闲 Agent 会话休眠", isOn: Binding(
                            get: { coordinator.config.autoHibernateIdleSessionsEnabled },
                            set: { coordinator.toggleAutoHibernate($0) }
                        ))
                        if !coordinator.scheduler.osSuspended.isEmpty {
                            Divider()
                            Button("恢复全部暂停进程（\(coordinator.scheduler.osSuspended.count) 组）") {
                                coordinator.recoverAllSuspended()
                            }
                        }
                        Divider()
                        Button("安全退出（自动恢复暂停进程）", role: .destructive) {
                            coordinator.shutdownSynchronously()
                            NSApplication.shared.terminate(nil)
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.secondary)
                            .frame(width: MemLaneTheme.hitTarget, height: MemLaneTheme.hitTarget)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("更多选项与安全退出")
                }

                // 核心内存仪表与三档控制
                MemoryBarView(
                    appearance: $appearance,
                    showAppearance: $showAppearance,
                    draftCeiling: $draftCeiling,
                    snapshot: coordinator.snapshot,
                    scheduler: coordinator.scheduler,
                    config: coordinator.config,
                    onModeSelected: { coordinator.setMode($0) },
                    onCeilingChanged: { coordinator.setCustomCeiling($0) }
                )
            }
            .padding(.horizontal, 17).padding(.vertical, 10)
            .foregroundStyle(palette.text)
            .background(palette.panel)
            .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                // 独立持久服务故障条（不会被普通操作回执覆盖）
                if let brokerErr = coordinator.brokerErrorMessage {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "bolt.slash.fill")
                            .font(.caption2)
                            .foregroundStyle(palette.waiting)
                        Text(brokerErr)
                            .font(.caption2)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(MemLaneTheme.queueTint))
                }

                // 短暂操作回执条
                if let banner = coordinator.statusBanner {
                    HStack(spacing: 6) {
                        Text(banner)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            coordinator.statusBanner = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6).fill(MemLaneTheme.subtleSurface))
                }

                HStack(spacing: 24) {
                    tabButton(.processes, badge: 0)
                    tabButton(.queues, badge: coordinator.waitingQueueCount)
                    Spacer(minLength: 2)
                    if coordinator.waitingQueueCount > 0 {
                        Text("\(coordinator.scheduler.brokerQueued.count) 项待放行 · \(coordinator.scheduler.osSuspended.count) 组暂停")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.waiting).lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                .overlay(alignment: .bottom) { Divider() }
                Group {
                    switch selectedTab {
                    case .processes:
                        ProcessListView(
                            snapshot: coordinator.snapshot,
                            onTogglePin: { coordinator.togglePin(for: $0) },
                            onFreeze: { coordinator.freezeGroup($0) },
                            onTerminate: coordinator.terminateGroup,
                            onResume: { coordinator.resumeGroup(groupId: $0) },
                            onHibernate: { coordinator.hibernateGroup($0) },
                            onCleanup: { coordinator.executeCleanup(selectedGroupIds: $0) }
                        )
                    case .queues:
                        QueuePanelView(
                            scheduler: coordinator.scheduler,
                            config: coordinator.config,
                            onPromote: { coordinator.promoteBrokerJob(jobId: $0) },
                            onTerminateSuspended: coordinator.terminateSuspendedGroup,
                            onTerminateRunning: coordinator.terminateRunningBrokerJob,
                            onDismissHibernated: coordinator.dismissHibernated,
                            onCancel: { coordinator.cancelBrokerJob(jobId: $0) },
                            onResumeSuspended: { coordinator.resumeGroup(groupId: $0) },
                            onRecoverAll: { coordinator.recoverAllSuspended() },
                            onResumeHibernated: { coordinator.resumeHibernated(sessionId: $0) },
                            onToggleAutoSupervisor: { coordinator.toggleAutoSupervisor($0) },
                            onToggleAutoHibernate: { coordinator.toggleAutoHibernate($0) }
                        )
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, selectedTab == .processes ? 12 : 0)
        }
        .background(palette.base)
        .frame(width: 430, height: 610)
        .onDisappear { showAppearance = false }
        .onAppear {
            if !didApplyInitialTab {
                didApplyInitialTab = true
                if coordinator.waitingQueueCount > 0 {
                    selectedTab = .queues
                }
            }
        }
    }

    private func tabButton(_ tab: PopoverTab, badge: Int) -> some View {
        let active = selectedTab == tab
        return Button {
            selectedTab = tab
        } label: {
            HStack(spacing: 5) {
                Text(tab.rawValue)
                    .font(.system(size: 14, weight: active ? .bold : .medium))
                if badge > 0 {
                    Text("\(badge)").font(.system(size: 11, weight: .bold)).monospacedDigit()
                        .padding(.horizontal, 6).frame(minHeight: 18)
                        .foregroundStyle(palette.base)
                        .background(palette.waiting, in: Capsule())
                }
            }
            .foregroundStyle(active ? palette.text : palette.secondary)
            .frame(height: 32)
            .overlay(alignment: .bottom) {
                Capsule().fill(active ? palette.accent : Color.clear).frame(height: 2.5)
            }
        }
        .buttonStyle(PinePress())
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

@MainActor
enum SharedCoordinator {
    static let instance = MemLaneCoordinator()
}

@MainActor
final class MemLaneAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // libmalloc reads these at launch. The settings must not reach herdr or its jobs.
        if let options = Bundle.main.object(forInfoDictionaryKey: "LSEnvironment") as? [String: String] {
            for key in options.keys where key.hasPrefix("Malloc") { unsetenv(key) }
        }
        SharedCoordinator.instance.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        SharedCoordinator.instance.shutdownSynchronously()
    }
}

/// MenuBarExtra retains the window between presentations. Drop its observation graph
/// while hidden so sampling does not rebuild process rows in the background.
private struct PanelHost: View {
    let coordinator: MemLaneCoordinator
    @State private var visible = false

    var body: some View {
        ZStack {
            if visible { MemLanePopoverView(coordinator: coordinator) }
        }
        .frame(width: 430, height: 610)
        .onAppear {
            coordinator.panelVisible = true
            visible = true
        }
        .onDisappear {
            coordinator.panelVisible = false
            visible = false
            ProcessGlyph.clearCache()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                if !visible { malloc_zone_pressure_relief(nil, 0) }
            }
        }
    }
}

@main
struct MemLaneAppMain: App {
    @NSApplicationDelegateAdaptor(MemLaneAppDelegate.self) var appDelegate
    @State private var coordinator = SharedCoordinator.instance

    var body: some Scene {
        MenuBarExtra {
            PanelHost(coordinator: coordinator)
        } label: {
            HStack(spacing: 4) {
                if !coordinator.isRedlineActive, let trayImg = BrandAssets.trayTemplateImage {
                    Image(nsImage: trayImg)
                        .renderingMode(.template)
                } else {
                    Image(systemName: coordinator.menuBarIconName)
                }
                Text(coordinator.menuBarTitle)
                    .monospacedDigit()
            }
        }
        .menuBarExtraStyle(.window)
    }
}
