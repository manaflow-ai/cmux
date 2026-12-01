#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// Engine screens read the cmux design tokens through these names, so the
/// imported views keep their call sites while the colors follow cmux (accent,
/// Mac theme, Increase Contrast). Tokens with no cmux role keep local values.
enum EngineColors {
    private static var tokens: CmuxMobileColors { CmuxMobileTheme.standard.colors }

    // UIKit variants let recycled collection and terminal surfaces participate
    // in the same system appearance changes as SwiftUI views.
    static var uiBackground: UIColor { tokens.bg.uiColor }
    static var uiTextPrimary: UIColor { tokens.label.uiColor }
    static var uiTextSecondary: UIColor { tokens.label2.uiColor }
    static var uiSurfaceRaised: UIColor { tokens.surfaceRaised.uiColor }
    static var uiAccent: UIColor { tokens.accent.uiColor }

    static var background: Color { tokens.bg.color }
    static var sheet: Color { tokens.sheet.color }
    static var surface: Color { tokens.surface.color }
    static var surfaceRaised: Color { tokens.surfaceRaised.color }
    static var input: Color { tokens.surface.color }
    static var border: Color { tokens.cardStroke.color }
    static var inputBorder: Color { tokens.separator.color }
    static var separator: Color { tokens.separator.color }
    static var subtle: Color { tokens.fill.color }
    static var subtleStrong: Color { tokens.fillPressed.color }
    static let shadow = color(light: rgb(0x000000, alpha: 0.18), dark: rgb(0x000000, alpha: 0.32))

    static var textPrimary: Color { tokens.label.color }
    static var textSecondary: Color { tokens.label2.color }
    static var textTertiary: Color { tokens.label3.color }
    static var placeholder: Color { tokens.label3.color }

    static var primaryAction: Color { tokens.label.color }
    static var primaryActionForeground: Color { tokens.bg.color }
    static var accent: Color { tokens.accent.color }
    static let statusRunning = color(light: rgb(0x0284C7), dark: rgb(0x22D3EE))
    static var statusInput: Color { tokens.needsYou.color }
    static var success: Color { tokens.success.color }
    static var warning: Color { tokens.warning.color }
    static var danger: Color { tokens.danger.color }

    static let syntaxKeyword = color(light: rgb(0x7C3AED), dark: rgb(0xC78EFF))
    static let syntaxLiteral = color(light: rgb(0x2563EB), dark: rgb(0x8CC7FF))
    static let syntaxNumber = color(light: rgb(0xB45309), dark: rgb(0xEBAA6B))
    static let syntaxProperty = color(light: rgb(0x0F766E), dark: rgb(0x6BD1C2))

    private static func color(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: adaptive(light: light, dark: dark))
    }

    private static func adaptive(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        }
    }

    private static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> UIColor {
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
enum EngineTypography {
    static let homeTitle = Font.system(.body, design: .default, weight: .semibold)
    static var homeMetadata: Font { CmuxMobileTheme.standard.type.meta }

    static let navigationTitle = Font.system(.headline, design: .default, weight: .semibold)
    static var navigationMetadata: Font { CmuxMobileTheme.standard.type.meta }
    static let status = Font.system(.footnote, design: .default, weight: .semibold)

    static var threadBody: Font { CmuxMobileTheme.standard.type.body }
    static let threadHeading1 = Font.system(.title2, design: .default, weight: .bold)
    static let threadHeading3 = Font.system(.headline, design: .default, weight: .bold)
    static let code = Font.system(.callout, design: .monospaced)
    static let tool = Font.system(.footnote, design: .monospaced)

    static var composer: Font { CmuxMobileTheme.standard.type.body }
    static let control = Font.system(.callout, design: .default, weight: .medium)
    static var supporting: Font { CmuxMobileTheme.standard.type.meta }
    static let supportingStrong = Font.system(.footnote, design: .default, weight: .semibold)
    static let eyebrow = Font.system(.footnote, design: .default, weight: .bold)
}

enum EngineMetrics {
    static var minimumTapTarget: CGFloat { CmuxMobileTheme.standard.metrics.glassButton }
    static let maximumToolFailureMessageHeight: CGFloat = 144
    static let sidebarWidth: CGFloat = 320
    static let minimumSidebarWidth: CGFloat = 280
    static let maximumSidebarWidth: CGFloat = 380
    static let readingWidth: CGFloat = 760
}

extension View {
    func engineNavigationChrome() -> some View {
        toolbarBackground(EngineColors.sheet, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
    }
}

#endif
