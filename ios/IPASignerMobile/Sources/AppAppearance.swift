import Foundation

// Preference values are independent of the server, account, and signing stores.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    static let key = "ipaSigner.appearance.v1"
    var id: String { rawValue }
    static func resolve(_ value: String) -> Self { Self(rawValue: value) ?? .system }
    var title: String {
        switch self { case .system: return "跟随系统"; case .light: return "浅色"; case .dark: return "深色" }
    }
    var symbol: String {
        switch self { case .system: return "circle.lefthalf.filled"; case .light: return "sun.max"; case .dark: return "moon.stars" }
    }
}

enum AppAccent: String, CaseIterable, Identifiable {
    case mint, blue, sky, teal, green, indigo, purple, pink, rose, orange, graphite
    static let key = "ipaSigner.accent.v1"
    var id: String { rawValue }
    static func resolve(_ value: String) -> Self { Self(rawValue: value) ?? .mint }
    var title: String {
        switch self {
        case .mint: return "薄荷色"; case .blue: return "经典蓝"; case .sky: return "天蓝色"
        case .teal: return "青绿色"; case .green: return "绿色"; case .indigo: return "靛蓝色"
        case .purple: return "紫色"; case .pink: return "粉色"; case .rose: return "玫瑰色"
        case .orange: return "琥珀色"; case .graphite: return "石墨色"
        }
    }
    // Separate light/dark label accents; light variants are intentionally darker for readability.
    var lightRGB: UInt32 {
        switch self {
        case .mint: return 0x007A69; case .blue: return 0x175DC4; case .sky: return 0x006E9D
        case .teal: return 0x00777C; case .green: return 0x237A40; case .indigo: return 0x4E55B8
        case .purple: return 0x803BB1; case .pink: return 0xA72D68; case .rose: return 0xB33751
        case .orange: return 0x9A5200; case .graphite: return 0x465669
        }
    }
    var darkRGB: UInt32 {
        switch self {
        case .mint: return 0x5DE0C8; case .blue: return 0x78AEFF; case .sky: return 0x64C8F2
        case .teal: return 0x4DD8E1; case .green: return 0x77DA91; case .indigo: return 0xACB0FF
        case .purple: return 0xD2A0FA; case .pink: return 0xFF9BCC; case .rose: return 0xFF9BAA
        case .orange: return 0xFFC172; case .graphite: return 0xB7C5D6
        }
    }
    static func components(_ rgb: UInt32) -> (Double, Double, Double) {
        (Double((rgb >> 16) & 255) / 255, Double((rgb >> 8) & 255) / 255, Double(rgb & 255) / 255)
    }
}

enum WorkspaceTab: String, CaseIterable, Identifiable {
    case apps, files, manage, settings
    static let serverKey = "ipaSigner.ui.serverTab.v1"
    static let standaloneKey = "ipaSigner.ui.standaloneTab.v1"
    static func resolve(_ value: String) -> Self { Self(rawValue: value) ?? .apps }
    var id: String { rawValue }
    var title: String {
        switch self { case .apps: return "应用"; case .files: return "文件"; case .manage: return "管理"; case .settings: return "设置" }
    }
    var symbol: String {
        switch self { case .apps: return "square.grid.2x2.fill"; case .files: return "folder.fill"; case .manage: return "square.stack.3d.up.fill"; case .settings: return "gearshape.fill" }
    }
}
