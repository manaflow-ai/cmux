import Foundation

extension DevSwitch {
    /// How the command palette is drawn on the phone (CmuxMobileWorkspaces `PaletteStyle` reads it):
    /// today's sheet, or one of four prototypes to try by hand. Every style opens from the page
    /// menu's Command Palette…, Cmd-K and Cmd-Shift-P; Thumb adds a ⌘ button to the agent composer,
    /// Grid a two-finger pull down anywhere on a workspace.
    public static let paletteStyle = DevSwitch("palette.style", title: "Command Palette Style", default: "sheet", [
        "sheet": "Sheet (today)", "spotlight": "A · Spotlight drop", "thumb": "B · Thumb palette",
        "grid": "C · Command grid", "detent": "D · Detent sheet",
    ])
}
