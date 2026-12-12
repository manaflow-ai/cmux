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
    /// When the dock's stills are drawn after a page opens (`QuickSlidePreviewStore`; a still is a
    /// whole page laid out and drawn on the main thread, 50 to 100 ms). `now`: from the first frame
    /// after the page opens or a card changes (the pop that closes the page and a keyboard's rise
    /// or fall change every card's insets), one a frame, under the push. `settled`: none until the
    /// page has kept its size and its cards what they show for `QuickSlidePreviewStore.openHold`
    /// (the push or the keyboard is over; a page that is closing is gone by then), then one at a
    /// time with frames between them (`spacing`), none while a keyboard is up, and none at all for
    /// the tab on screen whose page the dock copies when it opens (its still is drawn once the tab
    /// is left).
    static let stillsOnOpenKey = "devswitch.tabs.stillsOnOpen"
    static let stillsNow = "now"
    static let stillsSettled = "settled"

    /// `on`: a live page beside the one on screen stops following its stream change by change
    /// (`TabsKitContentContext.isOffScreen`), and a tab's dock still keeps its wait when the tab's
    /// title changes (`QuickSlidePreviewStore.sync`). `off` (the default, and always in a release
    /// build): both are as they were before the switch.
    static let hiddenPauseKey = "devswitch.tabs.hiddenPause"

    /// `settled` (read once a launch; `follow`, today's, by default): the tabs screen is given the
    /// insets it will rest at from its first build. The window's own top inset is read from the
    /// window when the screen is made (today it arrives a main-queue turn after the screen is in
    /// its window, so a page under a host bar is first laid out a navigation bar's height too low:
    /// 174 pt then 120 pt on an iPhone 17 Pro, the open bench 2026-12-11), and nothing is built at
    /// a size of zero. `placed`: that, and no screen is built before the view is in its window
    /// (there it has no safe area yet: a page built at a top of 78 pt, then again at its own 120 pt).
    static let pageInsetsKey = "devswitch.tabs.pageInsets"
    private static let pageInsets: String = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_TABS_PAGE_INSETS"] { return asked }
        #endif
        return UserDefaults.standard.string(forKey: pageInsetsKey) ?? ""
    }()
    static let settlesPageInsets = pageInsets == "settled" || pageInsets == "placed"
    static let waitsForWindow = pageInsets == "placed"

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
