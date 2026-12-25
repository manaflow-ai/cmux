import Foundation

extension DevSwitch {
    /// How the New Workspace panel draws its row icons (CmuxMobileWorkspaces `ComposeIconStyle` reads
    /// it): today's bordered tile, or one of five cleaner treatments to try by hand (Aziz, 2026-12-14:
    /// the tiles "look sloppy").
    public static let composeIcons = DevSwitch("compose.icons", title: "New Workspace Icons", default: "tile", [
        "tile": "Bordered tile (today)", "bare": "A · Bare glyph", "soft": "B · Soft tile",
        "circle": "C · Circle", "baseline": "D · Title-aligned glyph", "filled": "E · Filled glyph",
    ])
}
