import Foundation

extension DevSwitch {
    /// Whether a workspace's grid of tab cards, while it is hidden under the page on screen, follows
    /// the tabs (each change of any tab re-runs the hidden grid) or stays as it was until it shows.
    /// Read at launch by CmuxTabsKit.
    public static let tabsOverviewRest = DevSwitch("tabs.overviewRest", title: "Tabs Grid While Hidden", default: "live", [
        "live": "Follows the tabs while hidden", "frozen": "As it was until it shows (next launch)",
    ])
}
