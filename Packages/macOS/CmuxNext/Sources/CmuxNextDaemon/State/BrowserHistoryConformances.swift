public import CmuxNextCompat

extension TabModel: BrowserRecordTabSource {}

extension ClosedItem: ClosedBrowserHistoryItem {
    public var closedBrowserURLs: [String] {
        tabs.compactMap { $0.kind == "browser" ? $0.url : nil }
    }
    public var closedTabURLs: [String] {
        tabs.compactMap(\.url)
    }
}
