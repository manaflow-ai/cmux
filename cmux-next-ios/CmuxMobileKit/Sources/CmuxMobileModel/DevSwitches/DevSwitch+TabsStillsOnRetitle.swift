import Foundation

extension DevSwitch {
    /// What the dock's still of a tab does when the tab is retitled (or its address or loading state
    /// changes) while its page is not on screen: drawn again half a second after its last drawing, or
    /// kept for a minute and until the tabs are next used. Read at launch by CmuxTabsKit.
    public static let tabsStillsOnRetitle = DevSwitch("tabs.stillsOnRetitle", title: "Tab Stills on Retitle", default: "redraw", [
        "redraw": "Drawn again at once (about 100 ms of the main thread)", "hold": "Kept for a minute or until the tabs are used (next launch)",
    ])
}
