import Foundation

extension DevSwitch {
    /// A pick in the New Tab menu opens its tab here at once and the Mac's tab takes it over,
    /// or waits for the Mac's tab (WorkspaceTabsSource.newTabNowKey; paged strip lane).
    public static let tabsNewTabNow = DevSwitch("tabs.newTabNow", title: "Instant New Tab", default: "on", [
        "on": "Open at once", "off": "Wait for the Mac",
    ])
}
