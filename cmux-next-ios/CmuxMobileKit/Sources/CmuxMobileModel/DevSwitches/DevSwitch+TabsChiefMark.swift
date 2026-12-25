import Foundation

extension DevSwitch {
    /// Draws the Chief tab as if Chief's avatar were this (CmuxMobileShell `ChiefTabMark` reads it), to see
    /// each look without changing the Mac's Chief: `live` is the Mac's avatar as the app has it.
    public static let tabsChiefMark = DevSwitch("tabs.chiefMark", title: "Chief Tab Mark", default: "live", [
        "live": "Chief's avatar (live)", "unset": "No avatar (house)", "letter": "One letter (L)",
        "letters": "Two letters (AZ)", "emoji": "Emoji (🦊)", "symbolic": "Non-Latin (字)",
    ])
}
