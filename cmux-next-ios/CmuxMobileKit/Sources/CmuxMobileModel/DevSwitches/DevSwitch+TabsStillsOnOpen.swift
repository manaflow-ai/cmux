import Foundation

extension DevSwitch {
    /// When the dock's frozen previews are drawn after a workspace page opens (CmuxTabsKit
    /// `TabsKitDevSwitch.stillsOnOpenKey`): each is a whole page laid out and drawn on the main thread.
    public static let tabsStillsOnOpen = DevSwitch("tabs.stillsOnOpen", title: "Dock Stills After Open", default: "now", [
        "now": "At once, one a frame", "settled": "After the open settles, spaced, never under a keyboard",
    ])
}
