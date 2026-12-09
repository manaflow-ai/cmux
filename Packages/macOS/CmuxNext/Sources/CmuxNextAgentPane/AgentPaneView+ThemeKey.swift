public import AppKit
public import CmuxNextDesign

extension AgentPaneView {
    /// The theme a page of `surface` draws in inside `host` (``AgentPageEvent/theme(_:surface:)``'s `key`). Pictures
    /// of a page are kept with it (``AgentPagePicture/theme``), and a parked page moved under another theme shows
    /// none of them and is re-themed before it shows (``coverMove(in:size:limit:mark:)``). Leo, 2026-12-09: "opening
    /// new workspaces it shifts the composer a little bit and flickers and there's the same unthemed flicker".
    @MainActor public static func themeKey(in host: NSView, surface: SurfaceKind) -> String? {
        host.performWithTheme { AgentPageEvent.theme(host.themeTokens, surface: surface)?.value["key"]?.stringValue }
    }

    /// The theme this page draws in where it is now.
    @MainActor public var pageThemeKey: String? { Self.themeKey(in: self, surface: surfaceKind) }
}
