import Foundation

/// Runtime switches for the paged strip (`devswitch.<name>` in `UserDefaults.standard`, a String,
/// read with `@AppStorage`; a launch argument `-devswitch.<name> off` sets one for a run). Off is
/// the behavior before them, kept to compare; each one's default is its `…Default` below.
public struct TabsKitDevSwitch {
    public init() {}
    /// `on`: the tabs beside the one on screen are live pages, laid out before the strip reaches
    /// them, so landing on one changes nothing. `off`: they slide in as their cards and the live
    /// page is built at the landing.
    public static let liveNeighborsKey = "devswitch.tabs.liveNeighbors"
    /// Live neighbours ship off: with them on, cmux INTERNAL 20261204020635 through
    /// 20261204115518 froze on every launch into a workspace (the main thread spent 90 s of CPU in
    /// `TabsScreen`'s body and SwiftUI's graph updates within two minutes, then the scene-update
    /// watchdog killed it, 0x8BADF00D). The same build with `-devswitch.tabs.liveNeighbors off`
    /// stayed responsive. On again only once the live pages' update loop is found and fixed.
    public static let liveNeighborsDefault = off
    /// `on`: a swipe past the last tab rolls the strip onto the New Tab chip and the chip opens a
    /// menu of the new-tab kinds; the tab on screen stays where it is. `off`: a swipe stops at the
    /// last tab and the New Tab chip makes an agent chat at once.
    static let newTabMenuKey = "devswitch.tabs.newTabMenu"

    public static let on = "on"
    public static let off = "off"

    /// Anything but `off` is on.
    static func isOn(_ value: String) -> Bool { value != off }
}
