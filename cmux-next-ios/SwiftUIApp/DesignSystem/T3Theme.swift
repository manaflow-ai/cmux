import Foundation
import Observation
import SwiftUI
import UIKit

/// User-selectable accent matching cmux's Settings > Appearance > Accent color.
/// `.neutral` ("Default") is the monochrome look: white in dark, black in light.
enum CmuxAccent: String, CaseIterable, Identifiable, Sendable, Codable {
    case neutral, blue, magenta, cyan, green, yellow, red

    var id: String { rawValue }

    var title: String {
        switch self {
        case .neutral: "Default"
        case .blue: "Blue"
        case .magenta: "Magenta"
        case .cyan: "Cyan"
        case .green: "Green"
        case .yellow: "Yellow"
        case .red: "Red"
        }
    }

    var darkHex: UInt32 {
        switch self {
        case .neutral: 0xFFFFFF
        case .blue: 0x409CFF
        case .magenta: 0xFF6FD8
        case .cyan: 0x5AC8FA
        case .green: 0x30D158
        case .yellow: 0xFFD60A
        case .red: 0xFF6961
        }
    }

    var lightHex: UInt32 {
        switch self {
        case .neutral: 0x000000
        case .blue: 0x0064D1
        case .magenta: 0xB5237F
        case .cyan: 0x00718F
        case .green: 0x1E7A34
        case .yellow: 0x8A6500
        case .red: 0xC4251B
        }
    }

    var uiColor: UIColor {
        T3Colors.adaptive(light: T3Colors.rgb(lightHex), dark: T3Colors.rgb(darkHex))
    }

    var color: Color { Color(uiColor: uiColor) }

    /// Inverted ink on an accent fill: black in dark, white in light.
    var onAccentUIColor: UIColor {
        T3Colors.adaptive(light: T3Colors.rgb(0xFFFFFF), dark: T3Colors.rgb(0x000000))
    }

    var onAccentColor: Color { Color(uiColor: onAccentUIColor) }
}

@Observable
final class CmuxAccentTheme: @unchecked Sendable {
    static let shared = CmuxAccentTheme()
    static let settingKey = "cmuxMobile.settings.accent"

    @ObservationIgnored private let defaults: UserDefaults

    var accent: CmuxAccent {
        didSet {
            defaults.set(accent.rawValue, forKey: Self.settingKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.string(forKey: Self.settingKey)
        accent = stored.flatMap(CmuxAccent.init(rawValue:)) ?? .neutral
    }

    var uiAccent: UIColor {
        UIColor { traits in
            self.accent.uiColor.resolvedColor(with: traits)
        }
    }

    var accentColor: Color { accent.color }
    var onAccentColor: Color { accent.onAccentColor }

    /// Send button uses cmux blue (#409CFF / #0064D1) when on monochrome Default,
    /// or the user's selected hue otherwise.
    var sendColor: Color {
        accent == .neutral ? CmuxAccent.blue.color : accent.color
    }

    var onSendColor: Color {
        accent == .neutral ? CmuxAccent.blue.onAccentColor : accent.onAccentColor
    }
}

enum T3Colors {
    // UIKit variants let recycled collection and terminal surfaces participate
    // in the same system appearance changes as SwiftUI views.
    static let uiBackground = adaptive(light: rgb(0xFFFFFF), dark: rgb(0x000000))
    static let uiBackgroundGrouped = adaptive(light: rgb(0xF2F2F7), dark: rgb(0x000000))
    static let uiTextPrimary = adaptive(light: rgb(0x000000), dark: rgb(0xFFFFFF))
    static let uiTextSecondary = adaptive(
        light: rgb(0x3C3C43, alpha: 0.6), dark: rgb(0xEBEBF5, alpha: 0.6))
    static let uiSurfaceRaised = adaptive(light: rgb(0xF2F2F7), dark: rgb(0x2C2C2E))
    static var uiAccent: UIColor { CmuxAccentTheme.shared.uiAccent }

    static let background = Color(uiColor: uiBackground)
    static let backgroundGrouped = Color(uiColor: uiBackgroundGrouped)
    static let sheet = color(light: rgb(0xFFFFFF), dark: rgb(0x1C1C1E))
    static let surface = color(light: rgb(0xFFFFFF), dark: rgb(0x1C1C1E))
    static let surfaceRaised = Color(uiColor: uiSurfaceRaised)
    static let bubble = color(light: rgb(0xEDEDED), dark: rgb(0x2C2C2E))
    static let codeBg = color(light: rgb(0xF5F5F7), dark: rgb(0x1C1C1E))
    static let input = color(light: rgb(0xF2F2F7), dark: rgb(0x1C1C1E))
    static let border = color(light: rgb(0x000000, alpha: 0.08), dark: rgb(0xFFFFFF, alpha: 0.10))
    static let inputBorder = color(
        light: rgb(0x000000, alpha: 0.10), dark: rgb(0xFFFFFF, alpha: 0.12))
    static let separator = color(light: rgb(0xC6C6C8), dark: rgb(0x38383A))
    static let subtle = color(light: rgb(0x000000, alpha: 0.05), dark: rgb(0xFFFFFF, alpha: 0.08))
    static let subtleStrong = color(
        light: rgb(0x000000, alpha: 0.09), dark: rgb(0xFFFFFF, alpha: 0.16))
    static let shadow = color(light: rgb(0x000000, alpha: 0.18), dark: rgb(0x000000, alpha: 0.30))

    static let textPrimary = Color(uiColor: uiTextPrimary)
    static let textSecondary = Color(uiColor: uiTextSecondary)
    static let textTertiary = color(
        light: rgb(0x3C3C43, alpha: 0.3), dark: rgb(0xEBEBF5, alpha: 0.3))
    static let placeholder = color(
        light: rgb(0x3C3C43, alpha: 0.3), dark: rgb(0xEBEBF5, alpha: 0.3))

    static var primaryAction: Color { CmuxAccentTheme.shared.accentColor }
    static var primaryActionForeground: Color { CmuxAccentTheme.shared.onAccentColor }
    static var accent: Color { CmuxAccentTheme.shared.accentColor }
    static var onAccent: Color { CmuxAccentTheme.shared.onAccentColor }
    static var send: Color { CmuxAccentTheme.shared.sendColor }
    static var onSend: Color { CmuxAccentTheme.shared.onSendColor }

    static let statusRunning = color(light: rgb(0x0064D1), dark: rgb(0x409CFF))
    static let statusInput = color(light: rgb(0xC93400), dark: rgb(0xFF9F0A))
    static let success = color(light: rgb(0x34C759), dark: rgb(0x30D158))
    static let warning = color(light: rgb(0xFFCC00), dark: rgb(0xFFD60A))
    static let needsYou = color(light: rgb(0xC93400), dark: rgb(0xFF9F0A))
    static let danger = color(light: rgb(0xFF3B30), dark: rgb(0xFF453A))

    // Diff tokens (cmux SPEC 2.1)
    static let diffAddText = color(light: rgb(0x1A7F37), dark: rgb(0x3FB950))
    static let diffDelText = color(light: rgb(0xCF222E), dark: rgb(0xF85149))
    static let diffAddRow = color(light: rgb(0xDAFBE1), dark: rgb(0x2EA043, alpha: 0.15))
    static let diffDelRow = color(light: rgb(0xFFEBE9), dark: rgb(0xF85149, alpha: 0.15))
    static let diffAddWord = color(light: rgb(0xACEEBB), dark: rgb(0x2EA043, alpha: 0.40))
    static let diffDelWord = color(light: rgb(0xFFCECB), dark: rgb(0xF85149, alpha: 0.40))
    static let diffHunkBg = color(
        light: rgb(0xDDF4FF, alpha: 0.50), dark: rgb(0xFFFFFF, alpha: 0.04))

    // Syntax palette (cmux SPEC 2.1)
    static let syntaxKeyword = color(light: rgb(0xAD3DA4), dark: rgb(0xFF7AB2))
    static let syntaxLiteral = color(light: rgb(0xD12F1B), dark: rgb(0xFC6A5D))
    static let syntaxNumber = color(light: rgb(0x272AD8), dark: rgb(0xD9C97C))
    static let syntaxProperty = color(light: rgb(0x326D74), dark: rgb(0x67B7A4))
    static let syntaxType = color(light: rgb(0x0B4F79), dark: rgb(0x5DD8FF))
    static let syntaxComment = color(light: rgb(0x707F8C), dark: rgb(0x7F8C98))

    private static func color(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: adaptive(light: light, dark: dark))
    }

    static func adaptive(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        }
    }

    static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

/// The native client uses semantic fonts so every surface follows Dynamic Type.
/// Keep roles here instead of introducing one-off point sizes in feature views.
enum T3Typography {
    static let homeTitle = Font.system(.body, design: .default, weight: .semibold)
    static let homeMetadata = Font.system(.footnote, design: .default)

    static let navigationTitle = Font.system(.headline, design: .default, weight: .semibold)
    static let navigationMetadata = Font.system(.footnote, design: .default)
    static let status = Font.system(.footnote, design: .default, weight: .semibold)

    static let threadBody = Font.system(.body, design: .default)
    static let threadHeading1 = Font.system(.title2, design: .default, weight: .bold)
    static let threadHeading3 = Font.system(.headline, design: .default, weight: .bold)
    static let code = Font.system(.footnote, design: .monospaced)
    static let tool = Font.system(.footnote, design: .monospaced)

    static let composer = Font.system(.body, design: .default)
    static let control = Font.system(.callout, design: .default, weight: .medium)
    static let supporting = Font.system(.footnote, design: .default)
    static let supportingStrong = Font.system(.footnote, design: .default, weight: .semibold)
    static let eyebrow = Font.system(.footnote, design: .default, weight: .bold)
}

/// Spacing, sizes, and radii aligned to cmux's 4pt grid.
enum T3Metrics {
    static let minimumTapTarget: CGFloat = 44
    static let glassButton: CGFloat = 44
    static let smallCircle: CGFloat = 36
    static let sideMargin: CGFloat = 20
    static let cardRadius: CGFloat = 20
    static let composerRadius: CGFloat = 24
    static let groupRadius: CGFloat = 26
    static let inputRadius: CGFloat = 14
    static let codeBoxRadius: CGFloat = 12
    static let maximumToolFailureMessageHeight: CGFloat = 144
    static let sidebarWidth: CGFloat = 320
    static let minimumSidebarWidth: CGFloat = 280
    static let maximumSidebarWidth: CGFloat = 380
    static let readingWidth: CGFloat = 760
}

extension View {
    func t3NavigationChrome() -> some View {
        toolbarBackground(T3Colors.background, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
    }
}
