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
}
