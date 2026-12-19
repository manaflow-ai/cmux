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
    /// `on`: a swipe that comes while a page swipe's landing runs catches the page where it is and
    /// moves it at once (`PageSettle`). `off`: the swipe is refused until the landing ends.
    static let interruptPagingKey = "devswitch.tabs.interruptPaging"
    /// Where a page swipe starts (`ContentPaging.Surface`): `page` anywhere on the tab, `bar` only
    /// on its bottom bar (Safari's address bar swipe).
    static let pagingSurfaceKey = "devswitch.tabs.pagingSurface"
    /// The bottom bar's own tab controls (`BarNavigator.Style`): `off`, `dots`, `counter`,
    /// `chevrons` or `scrub`.
    static let barNavigatorKey = "devswitch.tabs.barNav"

    /// `on`: a live page beside the one on screen stops following its stream change by change
    /// (`TabsKitContentContext.isOffScreen`), and a tab's dock still keeps its wait when the tab's
    /// title changes (`QuickSlidePreviewStore.sync`). `off` (the default, and always in a release
    /// build): both are as they were before the switch.
    static let hiddenPauseKey = "devswitch.tabs.hiddenPause"

    static let on = "on"
    static let off = "off"

    /// Only an explicit `on` in a Debug or Demo build.
    static var pausesHiddenPages: Bool {
        #if DEBUG
        UserDefaults.standard.string(forKey: hiddenPauseKey) == on
        #else
        false
        #endif
    }

    /// Anything but `off` is on.
    static func isOn(_ value: String) -> Bool { value != off }
}
