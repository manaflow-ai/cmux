import Foundation

extension DevSwitch {
    /// How often the dock's still of a tab that is not on screen is drawn again while its card keeps
    /// changing and nobody uses the tabs: every 8 s (each drawing is the whole card laid out and
    /// rendered on the main thread), or at most once a minute and when the tabs are next used.
    /// Read at launch by CmuxTabsKit.
    public static let tabsStillsAtRest = DevSwitch("tabs.stillsAtRest", title: "Tab Stills at Rest", default: "redraw", [
        "redraw": "Drawn again every 8 s while the card changes", "hold": "At most once a minute, and when the tabs are used (next launch)",
    ])
}
