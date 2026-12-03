import Foundation

/// Runtime switches for the paged strip (`devswitch.<name>` in `UserDefaults.standard`, a String,
/// read with `@AppStorage`; a launch argument `-devswitch.<name> off` sets one for a run). Both
/// default to on; off is the behavior before them, kept to compare.
enum TabsKitDevSwitch {
    /// `on`: the tabs beside the one on screen are live pages, laid out before the strip reaches
    /// them, so landing on one changes nothing. `off`: they slide in as their cards and the live
    /// page is built at the landing.
    static let liveNeighborsKey = "devswitch.tabs.liveNeighbors"
    /// `on`: New Tab after the last tab is a page of its own, drawn while the strip shows, and a
    /// swipe reaches it. `off`: a swipe stops at the last tab and the New Tab chip makes a tab.
    static let newTabWarmKey = "devswitch.tabs.newTabWarm"

    static let on = "on"
    static let off = "off"

    /// Anything but `off` is on.
    static func isOn(_ value: String) -> Bool { value != off }
}
