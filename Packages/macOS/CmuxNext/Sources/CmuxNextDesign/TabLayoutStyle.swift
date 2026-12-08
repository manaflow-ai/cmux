public import CmuxNextDesignTokens
public import CoreGraphics

public extension ChromeStyle {
    /// Whether this window style wraps content cards in the recessed four-sided outer shell (`shell`, `connected-tab-sheet`).
    var drawsShell: Bool { self == .shell || self == .connectedTabSheet }
}

/// The window chrome and tab strip layout derived from ``ChromeStyle`` (`appearance.chromeStyle`):
/// Shell (a quiet recessed outer shell wrapping all four sides of rounded content cards with
/// floating pill tabs) or Connected Tab Sheet (the active tab flows into the rounded content card
/// with concave fillets).
public nonisolated enum TabLayoutStyle: String, Sendable, CaseIterable, Codable {
    /// Quiet recessed outer shell wrapping all four sides of rounded content cards, with detached pill tabs.
    case shell
    /// Active tab connects down into the rounded content card with concave fillets and a continuous rim.
    case connectedSheet

    /// The layout in effect now (Observation-tracked from `appearance.chromeStyle`).
    @MainActor public static var current: TabLayoutStyle {
        switch DesignSettings.shared.chromeStyle {
        case .connectedTabSheet: .connectedSheet
        case .shell, .flat, .flatNoBorder: .shell
        }
    }

    /// Whether the active tab runs down into the content card as a connected sheet.
    public var connectsActiveTab: Bool { self == .connectedSheet }

    /// The outer bezel inset around each rounded island card (5 pt across both layouts, matching the 5 pt
    /// vertical tab spacing and concentric 11 pt corner radius inside macOS 26's 16 pt window).
    @MainActor public var bezelInset: CGFloat {
        switch self {
        case .shell: Metrics.scale(5)
        case .connectedSheet: Metrics.scale(5)
        }
    }

    /// The rounded card's corner radius in a window with `windowCornerRadius`: concentric with
    /// macOS 26's 16 pt window (11 pt), kept across fullscreen so toggling fullscreen reshapes nothing.
    @MainActor public func cardCornerRadius(windowCornerRadius: CGFloat) -> CGFloat {
        let base: CGFloat = windowCornerRadius > 0 ? max(0, windowCornerRadius - Metrics.scale(5)) : Metrics.scale(11)
        return max(Metrics.scale(6), base)
    }

    /// Concave fillet radius where the active tab meets the content card in Connected Tab Sheet.
    @MainActor public var feetRadius: CGFloat {
        switch self {
        case .shell: 0
        case .connectedSheet: Metrics.scale(6)
        }
    }

    /// Subtle outer shell recess alpha (quiet black recess on dark themes so cards stay true to the theme's
    /// surfaceBackground with only a small tonal step, and soft theme-ink tint on light themes).
    public func shellShade(isDark: Bool, frosted: Bool) -> CGFloat {
        switch (self, isDark, frosted) {
        case (.shell, true, false): 0.22
        case (.shell, false, false): 0.035
        case (.shell, true, true): 0.14
        case (.shell, false, true): 0.040
        case (.connectedSheet, true, false): 0.20
        case (.connectedSheet, false, false): 0.032
        case (.connectedSheet, true, true): 0.13
        case (.connectedSheet, false, true): 0.038
        }
    }

    /// Hairline rim alpha around each rounded island card (and around the active folder tab in Connected Tab Sheet).
    public func rimAlpha(isDark: Bool, frosted: Bool) -> CGFloat {
        switch (isDark, frosted) {
        case (true, false): 0.13
        case (true, true): 0.14
        case (false, false): 0.09
        case (false, true): 0.11
        }
    }
}
