import SwiftUI
import UIKit

extension AppAppearance {
    var colorScheme: ColorScheme? {
        switch self { case .system: return nil; case .light: return .light; case .dark: return .dark }
    }
}

extension AppAccent {
    private static func uiColor(_ rgb: UInt32) -> UIColor {
        let (r,g,b) = components(rgb)
        return UIColor(red: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: 1)
    }
    var color: Color {
        Color(uiColor: UIColor { traits in
            Self.uiColor(traits.userInterfaceStyle == .dark ? self.darkRGB : self.lightRGB)
        })
    }
}

// Use adaptive system surfaces and a restrained accent wash instead of hard-coded dark gradients.
extension View {
    func signerHero() -> some View {
        self.background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                .overlay {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(LinearGradient(colors: [Color.accentColor.opacity(0.14), .clear], startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                .overlay { RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Color.accentColor.opacity(0.15), lineWidth: 1) }
        }
    }
}

struct SignerIcon: View {
    let symbol: String
    var color: Color = .accentColor
    var size: CGFloat = 40
    var body: some View {
        Image(SignerActionIcon.forSymbol(symbol)).renderingMode(.template).resizable().scaledToFit()
            .frame(width: size * 0.46, height: size * 0.46)
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.29, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct SignerSettingsRow: View {
    let title: String
    let symbol: String
    var color: Color = .accentColor
    var value: String? = nil
    var subtitle: String? = nil
    var body: some View {
        HStack(spacing: 13) {
            SignerIcon(symbol: symbol, color: color)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            if let value { Text(value).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
        }
        .padding(.vertical, 4)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct SignerMetric: View {
    let title: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit().foregroundStyle(.primary)
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(uiColor: .tertiarySystemGroupedBackground).opacity(0.85), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

struct AppearanceSettingsView: View {
    @AppStorage(AppAppearance.key) private var appearanceRaw = AppAppearance.system.rawValue
    @AppStorage(AppAccent.key) private var accentRaw = AppAccent.mint.rawValue
    @Environment(\.colorScheme) private var currentScheme
    @Environment(\.dynamicTypeSize) private var dynamicType
    private var appearance: AppAppearance { .resolve(appearanceRaw) }
    private var accent: AppAccent { .resolve(accentRaw) }
    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(minimum: 60), spacing: 10), count: dynamicType.isAccessibilitySize ? 2 : 3) }
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        SignerIcon(symbol: "paintpalette", size: 46)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("外观与主题").font(.title2.bold())
                            Text("立即生效 · 自动保存").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 12) {
                        SignerMetric(title: "外观", value: currentScheme == .dark ? "深色" : "浅色")
                        SignerMetric(title: "主题色", value: accent.title)
                    }
                }.padding(17).signerHero().listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("显示模式") {
                ForEach(AppAppearance.allCases) { choice in
                    Button {
                        appearanceRaw = choice.rawValue
                    } label: {
                        HStack {
                            SignerSettingsRow(title: choice.title, symbol: choice.symbol,
                                              subtitle: choice == .system ? "自动跟随 iOS 系统外观" : nil)
                            SignerGlyph(icon: choice == appearance ? "ActionCheck" : "ActionUnselected")
                                .foregroundStyle(choice == appearance ? Color.accentColor : Color.secondary)
                        }
                    }.buttonStyle(.plain).accessibilityAddTraits(choice == appearance ? .isSelected : [])
                }
            }
            Section {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(AppAccent.allCases) { choice in
                        Button {
                            accentRaw = choice.rawValue
                        } label: {
                            VStack(spacing: 7) {
                                ZStack {
                                    Circle().fill(choice.color).frame(width: 36, height: 36)
                                    if choice == accent {
                                        Circle().strokeBorder(choice.color, lineWidth: 2).frame(width: 46, height: 46)
                                        Image(systemName: "checkmark").font(.system(size: 15, weight: .bold))
                                            .foregroundStyle(currentScheme == .dark ? Color.black : Color.white)
                                    }
                                }.frame(height: 46)
                                Text(choice.title).font(.caption).foregroundStyle(.primary).multilineTextAlignment(.center)
                            }.frame(maxWidth: .infinity, minHeight: 68)
                        }.buttonStyle(.plain).accessibilityLabel(choice.title).accessibilityAddTraits(choice == accent ? .isSelected : [])
                    }
                }.padding(.vertical, 12)
                Button(signerTitle: "恢复默认外观") { appearanceRaw = AppAppearance.system.rawValue; accentRaw = AppAccent.mint.rawValue }
            } header: { Text("主题色") } footer: {
                Text("应用、文件、管理和设置使用同一原生主题。主题不会更改账户、证书、IPA 或续期记录。")
            }
        }.listStyle(.insetGrouped).navigationTitle("外观与主题").navigationBarTitleDisplayMode(.inline)
    }
}
