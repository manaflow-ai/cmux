import Foundation

extension DevSwitch {
    /// A sideways swipe on a workspace's page moves to the tab beside it, as the strip's drag does
    /// (TabsKit `ContentPaging`, T33), or only the strip, the bar and the grid switch tabs.
    public static let tabsContentPaging = DevSwitch("tabs.contentPaging", title: "Swipe Between Tabs", default: "on", [
        "on": "On", "off": "Off (strip and grid only)",
    ])
}
