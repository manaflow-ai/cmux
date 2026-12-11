import Foundation

extension DevSwitch {
    /// The insets a workspace's tab page is built with as it opens. `follow` (today): each value the
    /// safe area passes through on the way in, so the page is laid out for several (the open bench,
    /// 2026-12-11: five in one open, the page's body run 11 times). `settled`: the window's own top
    /// inset is read when the screen is made, nothing is built at a size of zero, and the page's body
    /// runs when its inputs change, not each time the tabs screen's does. `placed`: that, nothing is
    /// built before the view is in its window, and while the root tab bar is on its way out the page
    /// has the bottom inset it will rest at. Read once a launch
    /// (`TabsKitDevSwitch.settlesPageInsets`, `WorkspaceTabPage.runsOnChange`).
    public static let tabsPageInsets = DevSwitch("tabs.pageInsets", title: "Tab Page Insets on Open", default: "follow", [
        "follow": "Each value on the way in", "settled": "The window's top from the first build",
        "placed": "Settled, and built once in its window",
    ])

    /// `tabs.pageInsets` at `placed`, read once a launch (`CMUX_MOBILE_TABS_PAGE_INSETS` says it for one DEBUG
    /// launch): the tab page also gets the bottom inset it will rest at while the root tab bar is on its way
    /// out (`cmuxRootTabBarHidden`), so the bar's hide lays the page out for nothing new.
    public static let tabsPagePlaced: Bool = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_TABS_PAGE_INSETS"] { return asked == "placed" }
        #endif
        return tabsPageInsets.current() == "placed"
    }()
}
