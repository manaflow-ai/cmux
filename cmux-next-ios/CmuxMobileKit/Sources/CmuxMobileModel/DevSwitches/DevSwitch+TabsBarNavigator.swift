import Foundation

extension DevSwitch {
    /// The bottom bar's own ways to another tab besides a swipe (TabsKit `BarNavigator`), on every
    /// tab kind's bar.
    public static let tabsBarNavigator = DevSwitch("tabs.barNav", title: "Bottom Bar Tab Controls", default: "scrub", [
        "scrub": "Hold and Slide (no chrome)", "dots": "Page Dots (tap, scrub)", "counter": "Counter (menu of tabs)",
        "chevrons": "Edge Chevrons", "off": "Off",
    ])
}
