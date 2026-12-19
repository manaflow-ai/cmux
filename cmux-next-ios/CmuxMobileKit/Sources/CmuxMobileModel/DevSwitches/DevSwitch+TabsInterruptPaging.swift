import Foundation

extension DevSwitch {
    /// A swipe that comes while the last page swipe's landing runs catches the page where it is and
    /// moves it at once, so quick swipes each move a tab (TabsKit `PageSettle`), or waits for the
    /// landing to end as before.
    public static let tabsInterruptPaging = DevSwitch("tabs.interruptPaging", title: "Interrupt Page Landings", default: "on", [
        "on": "On (quick swipes catch the page)", "off": "Off (wait for each landing)",
    ])
}
