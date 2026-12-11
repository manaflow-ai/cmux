import Foundation

extension DevSwitch {
    /// The insets a workspace's tab page is built with as it opens. `follow` (today): each value the
    /// safe area passes through on the way in, so the page is laid out for several (the open bench,
    /// 2026-12-11: five in one open, the page's body run 11 times). `settled`: the window's own top
    /// inset is read when the screen is made, and nothing is built at a size of zero. Read once a
    /// launch (`TabsKitDevSwitch.settlesPageInsets`).
    public static let tabsPageInsets = DevSwitch("tabs.pageInsets", title: "Tab Page Insets on Open", default: "follow", [
        "follow": "Each value on the way in", "settled": "The resting insets from the first build",
    ])
}
