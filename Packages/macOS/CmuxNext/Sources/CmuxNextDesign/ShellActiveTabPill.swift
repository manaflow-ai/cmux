public import AppKit

/// Shared fill, hairline border, and lift shadow for active tab pills and compact omnibar pills in Shell
/// and Connected Tab Sheet.
public struct ShellActiveTabPill: Sendable {
    public let fill: NSColor
    public let border: NSColor
    public let borderWidth: CGFloat
    public let shadowRadius: CGFloat
    public let shadowOpacity: Float

    @MainActor
    public static func current(highlighted: Bool = true, hovering: Bool = false) -> ShellActiveTabPill {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let dark = tokens.isDark
        let frosted = !WindowBackdrop.current(tokens, reduceTransparency: ReduceTransparency.shared.isEnabled).panesPaintBackground
            && !ReduceTransparency.shared.isEnabled
        let fg = tokens.textPrimary.withAlpha(1).nsColor
        let fill: NSColor
        if hovering && DesignSettings.shared.showsHoverFills {
            fill = dark
                ? fg.withAlphaComponent(highlighted ? (frosted ? 0.145 : 0.115) : (frosted ? 0.095 : 0.08)).onByteAlpha
                : tokens.surfaceBackground.withAlpha(highlighted ? 0.98 : 0.82).nsColor
        } else {
            fill = Palette.shellActiveTabFill(highlighted: highlighted)
        }
        let border = dark
            ? fg.withAlphaComponent(highlighted ? (frosted ? 0.12 : 0.09) : 0.05)
            : fg.withAlphaComponent(highlighted ? 0.08 : 0.05)
        let shadowRadius: CGFloat = dark ? 2 : 1.5
        let shadowOpacity = Float(dark ? (highlighted ? 0.24 : 0.10) : (highlighted ? 0.07 : 0.035))
        return ShellActiveTabPill(fill: fill, border: border, borderWidth: Metrics.lineWidth(0.5),
                                  shadowRadius: shadowRadius, shadowOpacity: shadowOpacity)
    }

    /// Compact omnibar pill matching the active tab's surface and hairline rim in both Shell and Connected Tab Sheet.
    @MainActor
    public static func compactOmnibar(highlighted: Bool = true, hovering: Bool = false) -> ShellActiveTabPill {
        guard TabLayoutStyle.current == .connectedSheet else {
            return current(highlighted: highlighted, hovering: hovering)
        }
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let dark = tokens.isDark
        let frosted = !WindowBackdrop.current(tokens, reduceTransparency: ReduceTransparency.shared.isEnabled).panesPaintBackground
            && !ReduceTransparency.shared.isEnabled
        let fg = tokens.textPrimary.withAlpha(1).nsColor
        let fill: NSColor
        if frosted {
            let hoverLift = hovering && DesignSettings.shared.showsHoverFills
            fill = dark
                ? fg.withAlphaComponent(hoverLift ? 0.09 : 0.055).onByteAlpha
                : tokens.surfaceBackground.withAlpha(hoverLift ? 0.65 : 0.48).nsColor
        } else {
            let base = Palette.folderTabFill ?? Palette.surfaceBackground
            if hovering && DesignSettings.shared.showsHoverFills {
                fill = base.blended(withFraction: dark ? 0.05 : 0.04, of: fg) ?? base
            } else {
                fill = base
            }
        }
        let border = fg.withAlphaComponent(TabLayoutStyle.connectedSheet.rimAlpha(isDark: dark, frosted: frosted))
        return ShellActiveTabPill(fill: fill, border: border, borderWidth: Metrics.lineWidth(0.5),
                                  shadowRadius: 0, shadowOpacity: 0)
    }
}
