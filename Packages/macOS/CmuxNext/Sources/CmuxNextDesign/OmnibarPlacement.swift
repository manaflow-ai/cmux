public import CoreGraphics

/// Where a pane draws the browser's address field: `browser.addressBarLayout` (Lucas 2026-12-04: "a right click to
/// change look of the omnibar as a global setting"). The tab bar's right-click menu, Settings, the palette, the CLI and
/// MCP set it; ``DesignSettings/browserAddressBarLayout`` holds it.
public nonisolated enum OmnibarPlacement: String, Sendable, CaseIterable {
    /// Its own row under the tabs (the default).
    case separate
    /// In the tab row on every tab, after Back, Forward and Reload (``PaneTabRowFieldRow``).
    case compact

    /// The placement in effect now (Observation-tracked).
    @MainActor public static var current: OmnibarPlacement { DesignSettings.shared.browserAddressBarLayout }

    /// How much of the toolbar band's trail shows (``TitlebarBandTrail``: Back, Forward, the apps' items), from the
    /// band's presence and the sidebar's on-screen share. With the field in the tab row the trail shows with the sidebar
    /// alone, as its + does: open, sliding, or floating over the content. The corner's hover over a hidden sidebar
    /// then opens the band to the sidebar toggle, so no arrows stand beside the field (Lucas 2026-12-05: "hide the
    /// buttons here when the sidebar is collapsed and only show it on the sidebar toggle/peek"). With the field in
    /// its own row the trail shows with the band.
    @MainActor public static func bandTrailPresence(band: CGFloat, sidebar: CGFloat) -> CGFloat { current == .compact ? sidebar : band }
}
