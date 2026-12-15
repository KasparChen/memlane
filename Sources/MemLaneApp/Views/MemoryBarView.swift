import MemLaneCore
import SwiftUI

struct MemoryBarView: View {
    let snapshot: InterpretedSnapshot?
    let scheduler: SchedulerSnapshot
    @Binding var config: MemLaneConfig
    let onModeSelected: (OperatingMode) -> Void
    let onCeilingChanged: (Double?) -> Void

    private var memory: SystemMemoryMetrics? { snapshot?.memory }
    private var segments: MemorySegmentBreakdown? { snapshot?.segments }

    private var headlineColor: Color {
        if scheduler.redlineActive { return .red }
        guard let mem = memory else { return .primary }
        if mem.usedPercent >= config.effectiveCeilingPercent { return .orange }
        if mem.pressureLevel == .warning { return .orange }
        return .primary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 第一眼单一视觉入口：有效内存占用大数字 + 压力态
            HStack(alignment: .firstTextBaseline) {
                if let mem = memory {
                    Text(String(format: "%.0f%%", mem.usedPercent))
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(headlineColor)

                    Text("\(ByteFormatter.format(mem.effectiveUsedBytes)) / \(ByteFormatter.format(mem.totalPhysicalBytes))")
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Text("采集中…")
                        .font(.title2.bold())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let mem = memory {
                    Text(scheduler.redlineActive ? "防死机红线" : "压力：\(mem.pressureLevel.displayText)")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(
                                scheduler.redlineActive ? Color.red.opacity(0.16)
                                : mem.pressureLevel == .warning ? Color.orange.opacity(0.16)
                                : Color.green.opacity(0.14)
                            )
                        )
                        .foregroundStyle(
                            scheduler.redlineActive ? .red
                            : mem.pressureLevel == .warning ? .orange
                            : .green
                        )
                }
            }

            // 四段式内存条 + 阈值刻度线
            if let seg = segments {
                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    let ceilingX = w * CGFloat(config.effectiveCeilingPercent / 100.0)
                    ZStack(alignment: .leading) {
                        HStack(spacing: 1) {
                            Rectangle()
                                .fill(Color.secondary.opacity(0.5))
                                .frame(width: max(0, w * seg.fixedRatio))
                            Rectangle()
                                .fill(Color.blue)
                                .frame(width: max(0, w * seg.pinnedRatio))
                            Rectangle()
                                .fill(scheduler.redlineActive ? Color.red : Color.orange)
                                .frame(width: max(0, w * seg.managedRatio))
                            Rectangle()
                                .fill(Color.green.opacity(0.24))
                                .frame(minWidth: 0, maxWidth: .infinity)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                        // 阈值刻度线
                        Rectangle()
                            .fill(Color.primary.opacity(0.85))
                            .frame(width: 2, height: 18)
                            .offset(x: min(max(0, ceilingX - 1), w - 2))
                    }
                }
                .frame(height: 14)

                // 四段读数图例
                HStack(spacing: 10) {
                    legendDot(color: .secondary.opacity(0.6), label: "系统", bytes: seg.fixedBytes)
                    legendDot(color: .blue, label: "Pin", bytes: seg.pinnedBytes)
                    legendDot(color: scheduler.redlineActive ? .red : .orange, label: "任务", bytes: seg.managedBytes)
                    Spacer(minLength: 0)
                    legendDot(color: .green, label: "余量", bytes: seg.reserveBytes)
                }
                .font(.caption2)
                .monospacedDigit()
            }

            // Swap & SSD 剩余空间双读数
            if let mem = memory {
                HStack(spacing: 12) {
                    HStack(spacing: 4) {
                        Text("Swap")
                            .foregroundStyle(.secondary)
                        Text("\(ByteFormatter.format(mem.swapUsedBytes)) / \(ByteFormatter.format(mem.swapTotalBytes))")
                            .monospacedDigit()
                            .foregroundStyle(mem.swapUsedPercent >= config.swapRedlinePercent ? .red : .primary)
                    }

                    Spacer()

                    HStack(spacing: 4) {
                        Text("SSD 可用")
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.1f GB", mem.diskAvailableGB))
                            .monospacedDigit()
                            .foregroundStyle(mem.diskAvailableGB < config.diskRedlineGB ? .red : .primary)
                    }
                }
                .font(.caption)
            }

            // 红线警示条（仅触及红线时出现）
            if scheduler.redlineActive, !scheduler.redlineReasons.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text("硬刹车已激活：" + scheduler.redlineReasons.joined(separator: "；"))
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.1)))
            }

            // 三档姿态切换
            Picker("运行模式", selection: Binding(
                get: { config.mode },
                set: { onModeSelected($0) }
            )) {
                ForEach(OperatingMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            // 阈值微调滑块
            HStack(spacing: 8) {
                Text("调度上限")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Slider(
                    value: Binding(
                        get: { config.effectiveCeilingPercent },
                        set: { onCeilingChanged($0.rounded()) }
                    ),
                    in: 45...98,
                    step: 1
                )

                Text("\(Int(config.effectiveCeilingPercent))%")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .frame(width: 34, alignment: .trailing)

                if config.customCeilingPercent != nil {
                    Button("默认") {
                        onCeilingChanged(nil)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }
            }
        }
    }

    private func legendDot(color: Color, label: String, bytes: UInt64) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text("\(label) \(ByteFormatter.format(bytes))")
                .foregroundStyle(.secondary)
        }
    }
}
