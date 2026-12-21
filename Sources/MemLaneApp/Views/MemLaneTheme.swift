import AppKit
import MemLaneCore
import SwiftUI

// Binary units match MemLaneCore. Keep the compact suffixes confined to the panel.
enum PanelSize {
    static func string(_ bytes: UInt64) -> String {
        let mib = Double(bytes) / 1_048_576
        if mib >= 1024 { return String(format: "%.1f G", mib / 1024) }
        if mib >= 1 { return String(format: "%.1f M", mib) }
        if bytes == 0 { return "0.0 G" }
        if bytes < 1024 { return String(format: "%.1f B", Double(bytes)) }
        return String(format: "%.1f K", mib * 1024)
    }
}

extension Color {
    init(pine rgb: Int) {
        self.init(.sRGB, red: Double(rgb >> 16) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

struct PinePalette {
    let dark: Bool
    var accent: Color { Color(pine: dark ? 0x75F1CB : 0x00654B) }
    var text: Color { Color(pine: dark ? 0xF5F7ED : 0x0E3B2E) }
    var secondary: Color { Color(pine: dark ? 0xB0CEC4 : 0x3D6056) }
    var fixed: Color { Color(pine: dark ? 0xABC6BD : 0x61786C) }
    var pinned: Color { Color(pine: dark ? 0x85CCFF : 0x185FAD) }
    var reserve: Color { Color(pine: dark ? 0x6C9287 : 0x6F887A) }
    var waiting: Color { Color(pine: dark ? 0xFFD078 : 0x8A4A00) }
    var base: Color { Color(pine: dark ? 0x0B1917 : 0xF8FBF6) }
    var panel: Color { Color(pine: dark ? 0x0E3B2E : 0xE0F1E8) }
}

extension ColorScheme {
    var pine: PinePalette { PinePalette(dark: self == .dark) }
}

struct PineSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var radius: CGFloat

    func body(content: Content) -> some View {
        content.background(Color(pine: scheme == .dark ? 0x24443A : 0xD2E8DC),
                           in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

extension View {
    func pineSurface(radius: CGFloat = 10) -> some View {
        modifier(PineSurface(radius: radius))
    }
}

struct PinePress: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.5 : configuration.isPressed ? 0.78 : 1)
    }
}

struct PineAction: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(PinePalette(dark: scheme == .dark).accent)
            .padding(.horizontal, 9).frame(minHeight: 25)
            .pineSurface(radius: 13)
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

enum MemLaneTheme {
    static let redline = Color.red
    static let queueTint = Color(pine: 0xE0A43A).opacity(0.15)
    static let hairline = Color.primary.opacity(0.085)
    static let subtleSurface = Color.primary.opacity(0.04)
    static let hoverSurface = Color.primary.opacity(0.055)
    static let hitTarget: CGFloat = 24
}

struct ProcessGlyph: View {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 24
        return cache
    }()
    static func clearCache() { cache.removeAllObjects() }

    let group: InterpretedGroup
    private var glyph: NSImage? {
        let path = group.executablePath
        guard let suffix = path.range(of: ".app/") else { return nil }
        let bundle = String(path[..<suffix.upperBound].dropLast())
        let cache = Self.cache
        if let image = cache.object(forKey: bundle as NSString) { return image }
        let original = NSWorkspace.shared.icon(forFile: bundle)
        var bounds = NSRect(x: 0, y: 0, width: 54, height: 54)
        guard let bitmap = original.cgImage(forProposedRect: &bounds, context: nil, hints: nil) else { return nil }
        let icon = NSImage(cgImage: bitmap, size: NSSize(width: 27, height: 27))
        cache.setObject(icon, forKey: bundle as NSString)
        return icon
    }
    var body: some View {
        Group {
            if let glyph { Image(nsImage: glyph).resizable() }
            else {
                Image(systemName: group.category == .fixed ? "shield" : "cpu")
                    .font(.system(size: 15)).foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(MemLaneTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(width: 27, height: 27).accessibilityHidden(true)
    }
}

enum PanelAppearance: String, CaseIterable {
    case system, dark, light

    var title: String {
        switch self {
        case .system: return "跟随本机"
        case .dark: return "固定深色"
        case .light: return "固定浅色"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .dark: return "moon.fill"
        case .light: return "sun.max.fill"
        }
    }

    func resolve(_ system: ColorScheme) -> ColorScheme {
        switch self {
        case .system: return system
        case .dark: return .dark
        case .light: return .light
        }
    }
}
