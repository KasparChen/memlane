import MemLaneCore
import SwiftUI

struct MemoryBarView: View {
    @Binding var appearance: PanelAppearance
    @Binding var showAppearance: Bool
    @Binding var draftCeiling: Double?
    let snapshot: InterpretedSnapshot?
    let scheduler: SchedulerSnapshot
    let config: MemLaneConfig
    let onModeSelected: (OperatingMode) -> Void
    let onCeilingChanged: (Double?) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var showControls = false
    @State private var hoveredMode: OperatingMode?
    private var displayedCeiling: Double { draftCeiling ?? config.effectiveCeilingPercent }
    private var palette: PinePalette { scheme.pine }

    var body: some View {
        VStack(spacing: 9) {
            if let snap = snapshot {
                summary(snap)
                RailView(segments: snap.segments, ceiling: displayedCeiling, redline: scheduler.redlineActive)
                    .frame(height: 38)
                    .accessibilityElement()
                    .accessibilityLabel("内存分布，调度上限 \(Int(displayedCeiling))%")
            } else {
                ProgressView("采集中…").controlSize(.small).frame(height: 170)
            }
            if scheduler.redlineActive {
                Label("硬刹车已暂停新任务放行 · " + scheduler.redlineReasons.joined(separator: "，"), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.text).font(.caption.weight(.semibold))
                    .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                    .background(MemLaneTheme.redline.opacity(0.24), in: RoundedRectangle(cornerRadius: 6))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showAppearance {
                appearancePicker
            } else {
                modeControls
            }
            if showControls && !showAppearance {
                HStack(spacing: 8) {
                    Text("调度上限")
                    Slider(value: Binding(get: { displayedCeiling }, set: { draftCeiling = $0.rounded() }),
                           in: 45...98, step: 1, onEditingChanged: { editing in
                        if !editing, let value = draftCeiling {
                            onCeilingChanged(value)
                            draftCeiling = nil
                        }
                    })
                    .accessibilityLabel("调度上限").tint(palette.accent)
                    Text("\(Int(displayedCeiling))%").monospacedDigit().frame(width: 34)
                    Button("恢复默认") {
                        draftCeiling = nil
                        onCeilingChanged(nil)
                    }
                    .buttonStyle(.borderless).foregroundStyle(palette.accent)
                    .disabled(config.customCeilingPercent == nil && draftCeiling == nil)
                }
                .font(.caption).padding(.horizontal, 9).frame(height: 32).pineSurface()
            }
        }
        .foregroundStyle(palette.text)
    }

    private var appearancePicker: some View {
        HStack(spacing: 3) {
            ForEach(PanelAppearance.allCases, id: \.self) { option in
                let isOn = appearance == option
                Button {
                    appearance = option
                    showAppearance = false
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: option.symbol)
                        Text(option.title)
                        if isOn { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)) }
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isOn ? palette.base : palette.text)
                    .frame(maxWidth: .infinity, minHeight: 29)
                    .background(isOn ? palette.accent : Color.clear, in: Capsule())
                }.buttonStyle(PinePress()).accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }.padding(3).pineSurface(radius: 17)
    }

    private var modeControls: some View {
        HStack(spacing: 9) {
            HStack(spacing: 0) {
                ForEach(OperatingMode.allCases, id: \.self) { mode in
                    let active = config.mode == mode
                    Button {
                        draftCeiling = nil
                        onModeSelected(mode)
                    } label: {
                        Text(mode.displayName).font(.system(size: 12, weight: active ? .bold : .medium))
                            .frame(maxWidth: .infinity, minHeight: 29)
                            .foregroundStyle(active ? palette.base : palette.text)
                            .background {
                                if active {
                                    Capsule().fill(palette.accent)
                                } else if hoveredMode == mode {
                                    Capsule().fill(palette.accent.opacity(0.12))
                                }
                            }
                    }
                    .buttonStyle(PinePress())
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .onHover { inside in
                        if inside { hoveredMode = mode } else if hoveredMode == mode { hoveredMode = nil }
                    }
                    .help(mode.shortDescription)
                }
            }
            .padding(3).pineSurface(radius: 18)
            Button {
                showControls.toggle()
            } label: {
                HStack(spacing: 6) {
                    Text("上限 \(Int(displayedCeiling))%").monospacedDigit()
                    Image(systemName: showControls ? "chevron.up" : "chevron.down").font(.system(size: 10, weight: .semibold))
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(config.customCeilingPercent == nil ? palette.text : palette.accent)
                .frame(width: 101, height: 35).pineSurface(radius: 18)
            }
            .buttonStyle(PinePress()).help("微调调度上限")
        }
    }

    private func summary(_ snap: InterpretedSnapshot) -> some View {
        let mem = snap.memory
        let seg = snap.segments
        let warning = mem.pressureLevel == .warning || mem.usedPercent >= displayedCeiling
        let signal = scheduler.redlineActive ? MemLaneTheme.redline : warning ? palette.waiting : palette.accent
        return HStack(spacing: 20) {
            ZStack {
                GaugeArc(fraction: mem.usedPercent / 100, color: signal)
                VStack(spacing: 0) {
                    Text(String(format: "%.0f%%", mem.usedPercent))
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .monospacedDigit().tracking(-1)
                    Text(PanelSize.string(mem.effectiveUsedBytes) + " / " + PanelSize.string(mem.totalPhysicalBytes))
                        .font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: 114)
                        .foregroundStyle(palette.secondary)
                }
                .offset(y: -1)
                Label(scheduler.redlineActive ? "硬刹车红线" : warning && mem.pressureLevel == .normal ? "已达调度上限" : "压力" + mem.pressureLevel.displayText,
                      systemImage: scheduler.redlineActive || warning ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(signal)
                    .offset(y: 49)
            }
            .frame(width: 166, height: 128)
            .accessibilityElement(children: .combine)
            VStack(spacing: 4) {
                entry("系统", seg.fixedBytes, palette.fixed)
                entry("已 Pin · 折算", seg.pinnedBytes, palette.pinned)
                entry("任务", seg.managedBytes, scheduler.redlineActive ? .red : palette.accent)
                entry("总余量", seg.reserveBytes, palette.reserve, hollow: true)
                Divider()
                HStack {
                    Text("Swap")
                    Spacer()
                    Text(PanelSize.string(mem.swapUsedBytes) + " / " + PanelSize.string(mem.swapTotalBytes))
                        .foregroundStyle(PolicyEngine.isSwapRedline(mem, config: config) ? MemLaneTheme.redline :
                            mem.swapUsedPercent >= max(65, config.swapRedlinePercent - 15) ? palette.waiting : palette.secondary)
                }
                HStack {
                    Text("SSD 剩余")
                    Spacer()
                    Text(PanelSize.string(mem.diskDataAvailableBytes))
                        .foregroundStyle(mem.diskAvailableGB < config.diskRedlineGB ? MemLaneTheme.redline :
                            mem.diskAvailableGB < config.diskRedlineGB + 5 ? palette.waiting : palette.secondary)
                }
            }
            .font(.system(size: 11, weight: .medium)).monospacedDigit()
            .foregroundStyle(palette.secondary)
            .help("四段按物理工作集折算，进程列表显示原始足迹。总余量按整机容量计算。")
        }
    }

    private func entry(_ title: String, _ bytes: UInt64, _ color: Color, hollow: Bool = false) -> some View {
        HStack(spacing: 8) {
            Circle().fill(hollow ? Color.clear : color).overlay(Circle().strokeBorder(color, lineWidth: 1.5))
                .frame(width: 8, height: 8)
            Text(title)
            Spacer()
            Text(PanelSize.string(bytes)).fontWeight(.semibold)
        }
        .font(.system(size: 13, weight: .medium)).foregroundStyle(palette.text)
    }
}

/// Plain vector paths avoid retaining a per-window graphics pool between openings.
private struct GaugeArc: View {
    let fraction: Double
    let color: Color
    private let center = CGPoint(x: 83, y: 73)
    private let stroke = StrokeStyle(lineWidth: 7, lineCap: .round)

    private func point(_ value: Double, radius: Double) -> CGPoint {
        let angle = (144 + 252 * value) * Double.pi / 180
        return CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
    }

    private func arc(_ end: Double) -> Path {
        Path { path in
            path.addArc(center: center, radius: 63, startAngle: .degrees(144),
                        endAngle: .degrees(144 + 252 * end), clockwise: false)
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            arc(1).stroke(color.opacity(0.2), style: stroke)
            if fraction > 0 {
                arc(fraction).stroke(color, style: stroke)
                Circle().fill(.white).frame(width: 4, height: 4)
                    .position(point(fraction, radius: 63))
            }
            Path { path in
                for n in 0...60 {
                    let value = Double(n) / 60
                    path.move(to: point(value, radius: 70))
                    path.addLine(to: point(value, radius: n.isMultiple(of: 6) ? 75 : 72))
                }
            }
            .stroke(color.opacity(0.72), lineWidth: 1)
        }
        .frame(width: 166, height: 128)
        .accessibilityHidden(true)
    }
}

private struct RailView: View {
    let segments: MemorySegmentBreakdown
    let ceiling: Double
    let redline: Bool
    @Environment(\.colorScheme) private var scheme

    // Both tracks use x as their shared 0…100% scale. The bend has no data value.
    private func rise(_ t: Double) -> Double {
        let v = min(1, max(0, (t - 0.35) / 0.115))
        return 12 * v * v * (3 - 2 * v)
    }

    private func ribs(_ start: Double, _ end: Double, width: CGFloat) -> Path {
        Path { path in
            for n in 0..<100 {
                let t = Double(n) / 100
                let left = max(t, start), right = min(t + 0.01, end)
                guard right > left else { continue }
                let span = (right - left) * width
                path.addRoundedRect(in: CGRect(x: 1 + left * width, y: 15 - rise(t),
                                               width: max(span * 0.6, span - 1), height: 15),
                                    cornerSize: CGSize(width: 0.85, height: 0.85))
            }
        }
    }

    private func rail(_ end: Double, width: CGFloat) -> Path {
        Path { path in
            path.move(to: CGPoint(x: 1, y: 36))
            for n in 1...100 {
                let t = min(Double(n) / 100, end)
                path.addLine(to: CGPoint(x: 1 + width * t, y: 36 - rise(t)))
                if t == end { break }
            }
        }
    }

    var body: some View {
        let p = scheme.pine
        let fixedEnd = segments.fixedRatio
        let pinEnd = min(1, fixedEnd + segments.pinnedRatio)
        let taskEnd = min(1, pinEnd + segments.managedRatio)
        let limit = max(0, min(1, ceiling / 100))
        GeometryReader { proxy in
            let w = max(1, proxy.size.width - 2)
            let marker = CGRect(x: limit * w, y: 12 - rise(limit), width: 2, height: 27)
            ZStack(alignment: .topLeading) {
                ribs(0, fixedEnd, width: w).fill(p.fixed)
                ribs(fixedEnd, pinEnd, width: w).fill(p.pinned)
                ribs(pinEnd, taskEnd, width: w).fill(redline ? .red : p.accent)
                ribs(taskEnd, 1, width: w).fill(p.reserve)
                rail(1, width: w).stroke(p.reserve, lineWidth: 2.5)
                rail(limit, width: w).stroke(p.text, lineWidth: 2.5)
                Path(marker.insetBy(dx: -1, dy: 0)).fill(p.panel)
                Path(marker).fill(p.text)
            }
        }
    }
}
