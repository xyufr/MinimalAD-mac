import SwiftUI
import AppKit
import MinimalADCore

public struct ThemePalette: Sendable {
    public let bgPrimary: Color
    public let bgCard: Color
    public let borderSubtle: Color
    public let textPrimary: Color
    public let textSecondary: Color
    public let textMuted: Color

    public let accentPrimary: Color
    public let accentText: Color
    public let onAccent: Color
    public let secondaryButtonBg: Color
    public let secondaryButtonFg: Color

    public let selectedBg: Color
    public let selectedFg: Color
    public let inputBg: Color
    public let inputBorder: Color

    public let badgeOkBg: Color
    public let badgeOkFg: Color
    public let badgeWarnBg: Color
    public let badgeWarnFg: Color
    public let badgeInfoBg: Color
    public let badgeInfoFg: Color
    public let badgeNeutralBg: Color
    public let badgeNeutralFg: Color

    // Performance Flyout
    public let flyBg: Color
    public let flyCard: Color
    public let flyBorder: Color
    public let flyText: Color
    public let flySubText: Color
    public let flyPillBg: Color
    public let flyTrack: Color

    public let isDark: Bool

    public static func palette(for theme: AppTheme) -> ThemePalette {
        switch theme {
        case .light: return .light
        case .sunny: return .sunny
        case .dark: return .dark
        }
    }

    public static let light = ThemePalette(
        bgPrimary: Color(hex: "#F3F6FA"),
        bgCard: Color(hex: "#FFFFFF"),
        borderSubtle: Color(hex: "#E2E8F0"),
        textPrimary: Color(hex: "#0F172A"),
        textSecondary: Color(hex: "#475569"),
        textMuted: Color(hex: "#94A3B8"),
        accentPrimary: Color(hex: "#255ADA"),
        accentText: Color(hex: "#255ADA"),
        onAccent: Color(hex: "#FFFFFF"),
        secondaryButtonBg: Color(hex: "#EAF0FA"),
        secondaryButtonFg: Color(hex: "#254578"),
        selectedBg: Color(hex: "#DCE8FF"),
        selectedFg: Color(hex: "#174FC3"),
        inputBg: Color(hex: "#FFFFFF"),
        inputBorder: Color(hex: "#C6D3E5"),
        badgeOkBg: Color(hex: "#D1FAE5"),
        badgeOkFg: Color(hex: "#065F46"),
        badgeWarnBg: Color(hex: "#FEF3C7"),
        badgeWarnFg: Color(hex: "#92400E"),
        badgeInfoBg: Color(hex: "#E0F2FE"),
        badgeInfoFg: Color(hex: "#0369A1"),
        badgeNeutralBg: Color(hex: "#E2E8F0"),
        badgeNeutralFg: Color(hex: "#475569"),
        flyBg: Color(hex: "#F4F7FB"),
        flyCard: Color(hex: "#FFFFFF"),
        flyBorder: Color(hex: "#E2E8F0"),
        flyText: Color(hex: "#0F172A"),
        flySubText: Color(hex: "#475569"),
        flyPillBg: Color(hex: "#E2E8F0"),
        flyTrack: Color(hex: "#E2E8F0"),
        isDark: false
    )

    public static let sunny = ThemePalette(
        bgPrimary: Color(hex: "#F5EAC8"),
        bgCard: Color(hex: "#FDF5E2"),
        borderSubtle: Color(hex: "#E6D5A0"),
        textPrimary: Color(hex: "#2B2109"),
        textSecondary: Color(hex: "#6B5930"),
        textMuted: Color(hex: "#A8935C"),
        accentPrimary: Color(hex: "#8B6719"),
        accentText: Color(hex: "#8B6719"),
        onAccent: Color(hex: "#FFFDF6"),
        secondaryButtonBg: Color(hex: "#EFDFB0"),
        secondaryButtonFg: Color(hex: "#5A430E"),
        selectedBg: Color(hex: "#E6D08C"),
        selectedFg: Color(hex: "#5A430E"),
        inputBg: Color(hex: "#FFFBF1"),
        inputBorder: Color(hex: "#E0CB8E"),
        badgeOkBg: Color(hex: "#DDE8B8"),
        badgeOkFg: Color(hex: "#3D5412"),
        badgeWarnBg: Color(hex: "#FBE3A8"),
        badgeWarnFg: Color(hex: "#8A3D0A"),
        badgeInfoBg: Color(hex: "#DCE8E0"),
        badgeInfoFg: Color(hex: "#1F5A63"),
        badgeNeutralBg: Color(hex: "#EADBB0"),
        badgeNeutralFg: Color(hex: "#6B5930"),
        flyBg: Color(hex: "#F8EDCF"),
        flyCard: Color(hex: "#FFFAEC"),
        flyBorder: Color(hex: "#E6D5A0"),
        flyText: Color(hex: "#2B2109"),
        flySubText: Color(hex: "#6B5930"),
        flyPillBg: Color(hex: "#EEDFB2"),
        flyTrack: Color(hex: "#E6D5A0"),
        isDark: false
    )

    public static let dark = ThemePalette(
        bgPrimary: Color(hex: "#14171D"),
        bgCard: Color(hex: "#1E232C"),
        borderSubtle: Color(hex: "#2E3542"),
        textPrimary: Color(hex: "#E8EDF5"),
        textSecondary: Color(hex: "#A9B5C7"),
        textMuted: Color(hex: "#6B778A"),
        accentPrimary: Color(hex: "#3B6FE0"),
        accentText: Color(hex: "#8AB0FF"),
        onAccent: Color(hex: "#FFFFFF"),
        secondaryButtonBg: Color(hex: "#2A3240"),
        secondaryButtonFg: Color(hex: "#C9D8F0"),
        selectedBg: Color(hex: "#26375C"),
        selectedFg: Color(hex: "#A9C5FF"),
        inputBg: Color(hex: "#171B23"),
        inputBorder: Color(hex: "#3B4556"),
        badgeOkBg: Color(hex: "#10392E"),
        badgeOkFg: Color(hex: "#7FE3BF"),
        badgeWarnBg: Color(hex: "#45330F"),
        badgeWarnFg: Color(hex: "#FCD97A"),
        badgeInfoBg: Color(hex: "#12344A"),
        badgeInfoFg: Color(hex: "#8BD0F7"),
        badgeNeutralBg: Color(hex: "#303846"),
        badgeNeutralFg: Color(hex: "#B4C2D6"),
        flyBg: Color(hex: "#181A20"),
        flyCard: Color(hex: "#22252E"),
        flyBorder: Color(hex: "#363C4A"),
        flyText: Color(hex: "#F1F5F9"),
        flySubText: Color(hex: "#BDC9DA"),
        flyPillBg: Color(hex: "#303542"),
        flyTrack: Color(hex: "#363C4A"),
        isDark: true
    )
}

public extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        var rgb: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&rgb)
        if cleaned.count == 6 {
            let r = Double((rgb >> 16) & 0xFF) / 255.0
            let g = Double((rgb >> 8) & 0xFF) / 255.0
            let b = Double(rgb & 0xFF) / 255.0
            self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
        } else {
            self.init(.sRGB, red: 0.06, green: 0.73, blue: 0.51, opacity: 1.0)
        }
    }
}

public extension NSColor {
    static func fromHex(_ hex: String, darkenForLightBackground: Bool = false) -> NSColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        var rgb: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&rgb)
        guard cleaned.count == 6 else {
            return darkenForLightBackground
                ? NSColor(srgbRed: 15/255, green: 118/255, blue: 110/255, alpha: 1)
                : NSColor(srgbRed: 16/255, green: 185/255, blue: 129/255, alpha: 1)
        }
        var r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        var g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        var b = CGFloat(rgb & 0xFF) / 255.0
        if darkenForLightBackground {
            let luminance = 0.299 * r + 0.587 * g + 0.114 * b
            if luminance > 0.55 {
                r *= 0.76
                g *= 0.70
                b *= 0.70
            }
        }
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}
