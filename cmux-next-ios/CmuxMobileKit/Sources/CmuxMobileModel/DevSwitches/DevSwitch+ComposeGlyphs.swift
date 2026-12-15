import Foundation

extension DevSwitch {
    /// Which glyphs the New Workspace panel's rows draw (CmuxMobileWorkspaces `ComposeGlyphFamily` reads
    /// it): today's SF Symbols, or one of five custom families (Aziz, 2026-12-14: the stock icons are
    /// "too generic"). A custom family sits on the soft tile unless New Workspace Icons picks another.
    public static let composeGlyphs = DevSwitch("compose.glyphs", title: "New Workspace Glyphs", default: "symbols", [
        "symbols": "SF Symbols (today)", "sidebar": "1 · Sidebar", "orbit": "2 · Orbit",
        "pixel": "3 · Pixel", "duotone": "4 · Duotone", "prompt": "5 · Prompt",
    ])
}
