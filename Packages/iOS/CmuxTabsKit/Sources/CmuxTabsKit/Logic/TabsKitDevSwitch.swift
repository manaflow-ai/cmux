import Foundation

/// Runtime switches for the paged strip (`devswitch.<name>` in `UserDefaults.standard`, a String,
/// read with `@AppStorage`; a launch argument `-devswitch.<name> off` sets one for a run). All
/// default to on; off is the behavior before them, kept to compare.
enum TabsKitDevSwitch {
    /// `on`: the tabs beside the one on screen are live pages, laid out before the strip reaches
    /// them, so landing on one changes nothing. `off`: they slide in as their cards and the live
    /// page is built at the landing.
    static let liveNeighborsKey = "devswitch.tabs.liveNeighbors"
    /// `on`: a swipe past the last tab rolls the strip onto the New Tab chip and the chip opens a
    /// menu of the new-tab kinds; the tab on screen stays where it is. `off`: a swipe stops at the
    /// last tab and the New Tab chip makes an agent chat at once.
    static let newTabMenuKey = "devswitch.tabs.newTabMenu"
    /// `on`: a sideways swipe on the page itself moves to the tab beside it (`ContentPaging`), as
    /// the strip's drag does. `off`: only the strip, the bar and the grid switch tabs.
    static let contentPagingKey = "devswitch.tabs.contentPaging"

    static let on = "on"
    static let off = "off"

    /// Anything but `off` is on.
    static func isOn(_ value: String) -> Bool { value != off }
}
