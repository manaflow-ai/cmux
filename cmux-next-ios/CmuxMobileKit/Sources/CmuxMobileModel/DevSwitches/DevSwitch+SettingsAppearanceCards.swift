import Foundation

extension DevSwitch {
    /// Settings > Appearance's Light / Dark / System cards (AppearanceCardStyle, I39): today's, or one of
    /// cmux's own directions; release builds ignore the switch and draw today's.
    public static let settingsAppearanceCards = DevSwitch("settings.appearanceCards", title: "Appearance Cards", default: "current", [
        "current": "Current", "prompt": "Prompt", "workspace": "Workspace", "chevron": "Chevron",
        "type": "Type", "glass": "Glass",
    ])
}
