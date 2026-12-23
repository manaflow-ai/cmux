import AppKit
import CmuxNextDesign
import CmuxRemoteLayerWire
import CmuxTheme

/// What the helper is told of cmux's look, and the ground its picture is drawn on.
extension RemoteLayerPaneView {
    /// The appearance the helper is sent: its place's background (the sidebar's or the content's), text and accent.
    func currentAppearance() -> RemoteLayerMessage.Appearance {
        let tokens = themeScope.tokens
        return .init(dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
                     background: Self.hex(sitsInSidebar ? tokens.sidebarBackground : tokens.contentBackground), foreground: Self.hex(tokens.textPrimary),
                     accent: Self.hex(tokens.accent))
    }

    /// What `helper shot` draws under the helper's picture: the pane's background, opaque. Under a running helper the
    /// pane's own layers are clear and the content area behind them paints the ground (or, in a see-through window, the
    /// window's glass or picture shows), which the helper's clear canvas lets show through.
    var pictureGround: CGColor {
        let tokens = themeScope.tokens
        return (sitsInSidebar ? tokens.sidebarBackground : tokens.contentBackground).withAlpha(1).cgColor
    }

    /// `#rrggbb` (a theme color's description, without its alpha suffix).
    static func hex(_ color: ThemeRGB) -> String { String(color.description.prefix(7)) }
}
