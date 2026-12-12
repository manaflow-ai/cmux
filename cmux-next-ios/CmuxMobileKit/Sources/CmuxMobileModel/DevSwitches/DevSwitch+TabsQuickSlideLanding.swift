import Foundation

extension DevSwitch {
    /// How the dock's preview card becomes the page at the lift (CmuxTabsKit
    /// `TabsKitQuickSlideLanding`; WorkspaceScreen reads it).
    public static let tabsQuickSlideLanding = DevSwitch("tabs.quickSlideLanding", title: "Quick Slide Landing", default: "snapshot", [
        "snapshot": "Frozen picture, opens at the end", "early": "Frozen picture, opens at the lift",
        "live": "Live card, opens at the end",
    ])
}
