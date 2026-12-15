import AppKit
import MemLaneCore
import SwiftUI

enum PopoverTab: String, CaseIterable {
    case processes = "进程与清理"
    case queues = "排队与休眠"
}

enum BrandAssets {
    static func trayTemplateImage() -> NSImage? {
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
    }
}

struct MemLanePopoverView: View {
    @Bindable var coordinator: MemLaneCoordinator
    @State private var selectedTab: PopoverTab = .processes

    var body: some View {
        VStack(spacing: 12) {
            // 顶部品牌与快捷工具栏
            HStack {
                HStack(spacing: 6) {
                    if let trayImg = BrandAssets.trayTemplateImage(), !coordinator.scheduler.redlineActive {
                        Image(nsImage: trayImg)
                            .renderingMode(.template)
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Image(systemName: coordinator.menuBarIconName)
                            .foregroundStyle(coordinator.scheduler.redlineActive ? .red : .accentColor)
                    }
                    Text("MemLane")
                        .font(.headline)
                }
                Spacer()
                Button {
                    coordinator.refreshNow()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("立即刷新采样")

                Button {
                    coordinator.shutdownSynchronously()
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("安全退出（自动恢复全部暂停进程）")
            }

            // 分段内存条 + 三档模式 + 上限滑块
            MemoryBarView(
                snapshot: coordinator.snapshot,
                scheduler: coordinator.scheduler,
                config: $coordinator.config,
                onModeSelected: { coordinator.setMode($0) },
                onCeilingChanged: { coordinator.setCustomCeiling($0) }
            )

            // 状态回执条（有操作反馈时出现，点一下可关闭）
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
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.045)))
            }

            // 主内容双标签切换
            HStack(spacing: 6) {
                tabButton(.processes, badge: 0)
                tabButton(.queues, badge: coordinator.totalQueueBadgeCount)
            }

            Group {
                switch selectedTab {
                case .processes:
                    ProcessListView(
                        snapshot: coordinator.snapshot,
                        onTogglePin: { coordinator.togglePin(for: $0) },
                        onFreeze: { coordinator.freezeGroup($0) },
                        onResume: { coordinator.resumeGroup(groupId: $0) },
                        onHibernate: { coordinator.hibernateGroup($0) },
                        onCleanup: { coordinator.executeCleanup(selectedGroupIds: $0) }
                    )
                case .queues:
                    QueuePanelView(
                        scheduler: coordinator.scheduler,
                        config: coordinator.config,
                        onPromote: { coordinator.promoteBrokerJob(jobId: $0) },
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
        .padding(14)
        .frame(width: 430, height: 610)
    }

    private func tabButton(_ tab: PopoverTab, badge: Int) -> some View {
        let active = selectedTab == tab
        return Button {
            selectedTab = tab
        } label: {
            HStack(spacing: 5) {
                Text(tab.rawValue)
                    .font(.caption.weight(active ? .semibold : .medium))
                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 10, weight: .bold))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(active ? Color.accentColor : Color.orange))
                        .foregroundStyle(.white)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(active ? Color.primary.opacity(0.09) : Color.primary.opacity(0.03))
            )
        }
        .buttonStyle(.plain)
    }
}

@MainActor
enum SharedCoordinator {
    static let instance = MemLaneCoordinator()
}

@MainActor
final class MemLaneAppDelegate: NSObject, NSApplicationDelegate {
    private var snapshotWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let coordinator = SharedCoordinator.instance
        coordinator.start()

        if CommandLine.arguments.contains("--snapshot-window") {
            NSApp.setActivationPolicy(.regular)
            let hosting = NSHostingController(rootView: MemLanePopoverView(coordinator: coordinator))
            let win = NSWindow(contentViewController: hosting)
            win.title = "MemLane"
            win.styleMask = [.titled, .closable, .fullSizeContentView]
            win.setContentSize(NSSize(width: 430, height: 610))
            win.center()
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            self.snapshotWindow = win
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        SharedCoordinator.instance.shutdownSynchronously()
    }
}

@main
struct MemLaneAppMain: App {
    @NSApplicationDelegateAdaptor(MemLaneAppDelegate.self) var appDelegate
    @State private var coordinator = SharedCoordinator.instance

    var body: some Scene {
        MenuBarExtra {
            MemLanePopoverView(coordinator: coordinator)
        } label: {
            HStack(spacing: 4) {
                if !coordinator.scheduler.redlineActive, let trayImg = BrandAssets.trayTemplateImage() {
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
