import Foundation

extension DevSwitch {
    /// The new-tab chip opens a menu, or the old chip that stops at the last tab.
    public static let tabsNewTabMenu = DevSwitch("tabs.newTabMenu", title: "New Tab Menu", default: "on", [
        "on": "Chip menu", "off": "Old chip (stops at last tab)",
    ])
}
